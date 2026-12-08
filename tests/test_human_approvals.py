from __future__ import annotations

import json
import os
import socket
import subprocess
import sys
import tempfile
import time
import unittest
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path
from unittest import mock

REPO_ROOT = Path(__file__).resolve().parents[1]
if str(REPO_ROOT) not in sys.path:
    sys.path.insert(0, str(REPO_ROOT))

import cli_bridge
import grokbot_bridge
import herdr_bridge
import openbot_bridge
import peers_client

BROKER_PATH = REPO_ROOT / "broker.remote-hub.ts"
TOKEN = "test-human-approvals-token"


def _free_port() -> int:
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        return int(sock.getsockname()[1])


def _wait_for(predicate, timeout: float = 8.0, interval: float = 0.05, description: str = "condition"):
    deadline = time.time() + timeout
    while time.time() < deadline:
        try:
            result = predicate()
            if result:
                return result
        except Exception:
            pass
        time.sleep(interval)
    raise AssertionError(f"timed out waiting for {description}")


class LiveBrokerTestCase(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name).resolve()
        self.port = _free_port()
        self.base = f"http://127.0.0.1:{self.port}"
        env = os.environ.copy()
        env.update(
            {
                "CLAUDE_PEERS_PORT": str(self.port),
                "CLAUDE_PEERS_HOST": "127.0.0.1",
                "CLAUDE_PEERS_DB": str(self.root / "peers.db"),
                "CLAUDE_PEERS_HUB_TOKEN": TOKEN,
            }
        )
        self.broker = subprocess.Popen(
            ["bun", str(BROKER_PATH)],
            cwd=REPO_ROOT,
            env=env,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        _wait_for(self._health_ok, timeout=8.0, description="broker health")
        self.ids = {
            "human": self._create_peer("Owner", "human"),
            "bot_a": self._create_peer("BotA", "bot"),
            "bot_b": self._create_peer("BotB", "bot"),
        }

    def tearDown(self) -> None:
        if self.broker.poll() is None:
            self.broker.terminate()
            try:
                self.broker.wait(timeout=4)
            except subprocess.TimeoutExpired:
                self.broker.kill()
                self.broker.wait(timeout=2)
        self.tmp.cleanup()

    def _health_ok(self) -> bool:
        try:
            with urllib.request.urlopen(f"{self.base}/health", timeout=0.4) as resp:
                return resp.status == 200
        except Exception:
            return False

    def _req(
        self,
        method: str,
        path: str,
        body: dict | None = None,
        expected: int | None = None,
        headers: dict[str, str] | None = None,
    ) -> tuple[int, dict]:
        req_headers = {"Authorization": f"Bearer {TOKEN}"}
        if headers:
            req_headers.update(headers)
        data = None
        if body is not None:
            req_headers["Content-Type"] = "application/json"
            data = json.dumps(body).encode("utf-8")
        req = urllib.request.Request(f"{self.base}{path}", data=data, headers=req_headers, method=method)
        try:
            with urllib.request.urlopen(req, timeout=7) as resp:
                payload = json.loads(resp.read().decode("utf-8") or "{}")
                status = resp.status
        except urllib.error.HTTPError as exc:
            payload = json.loads(exc.read().decode("utf-8") or "{}")
            status = exc.code
        if expected is not None:
            self.assertEqual(status, expected, payload)
        return status, payload

    def _create_peer(self, alias: str, role: str) -> str:
        _, payload = self._req(
            "POST",
            "/api/peers",
            {"alias": alias, "kind": "peer", "role": role, "summary": f"{alias} test peer"},
            expected=201,
        )
        return str(payload["id"])

    def _create_approval(self, title: str = "배포 진행해도 될까요?", summary: str = "검수 완료", room: str = "") -> dict:
        body: dict[str, object] = {
            "requester_id": self.ids["bot_a"],
            "title": title,
            "summary": summary,
        }
        if room:
            body["source_room_id"] = room
        _, payload = self._req("POST", "/api/approvals", body, expected=201)
        return payload["approval"]

    def _messages(self) -> list[dict]:
        _, payload = self._req("GET", "/api/messages?limit=200", expected=200)
        return payload.get("messages", [])

    def _send_peer_message(self, text: str, room_id: str, to_id: str | None = None) -> dict:
        return self._req(
            "POST",
            "/send-message",
            {
                "from_id": self.ids["bot_a"],
                "to_id": to_id or self.ids["bot_b"],
                "text": text,
                "room_id": room_id,
            },
            expected=200,
        )[1]

    def test_rest_create_list_snapshot_and_exact_relay_text(self) -> None:
        approval = self._create_approval(room="peer:rest-source")
        self.assertEqual(approval["status"], "pending")
        self.assertEqual(approval["requester_id"], self.ids["bot_a"])
        self.assertEqual(approval["target_human_id"], self.ids["human"])
        self.assertIsInstance(approval["relay_message_id"], int)

        _, listing = self._req("GET", "/api/approvals?status=pending&limit=50", expected=200)
        self.assertTrue(listing["ok"])
        self.assertEqual(listing["pending_count"], 1)
        self.assertEqual([row["id"] for row in listing["approvals"]], [approval["id"]])

        _, snap = self._req("GET", "/api/snapshot", expected=200)
        self.assertIn("approvals", snap)
        self.assertEqual(snap["pending_approvals_count"], 1)
        self.assertEqual(snap["approvals"][0]["id"], approval["id"])

        relay = next(m for m in self._messages() if m["id"] == approval["relay_message_id"])
        expected = (
            f"[승인요청 #{approval['id']}] 배포 진행해도 될까요?\n"
            "검수 완료\n\n"
            "[선택지]\n"
            "- ✅ 승인\n"
            "- ❌ 거절"
        )
        self.assertEqual(relay["text"], expected)
        self.assertEqual(relay["from_id"], self.ids["bot_a"])
        self.assertEqual(relay["to_id"], self.ids["human"])
        self.assertEqual(relay["room_id"], f"direct:{self.ids['bot_a']}")

    def test_decide_approved_rejected_revised_and_one_way_transition(self) -> None:
        approved = self._create_approval(title="승인 케이스")
        _, payload = self._req(
            "POST",
            f"/api/approvals/{approved['id']}/decide",
            {"decision": "approved", "note": "진행하세요", "decided_by": self.ids["human"]},
            expected=200,
        )
        self.assertEqual(payload["approval"]["status"], "approved")
        self.assertEqual(payload["approval"]["decision_note"], "진행하세요")
        self.assertEqual(payload["approval"]["decided_by"], self.ids["human"])
        reply = next(m for m in self._messages() if m["id"] == payload["message_id"])
        self.assertEqual(reply["text"], f"✅ [승인 완료 #{approved['id']}] 승인 케이스\n진행하세요")
        self.assertEqual(reply["to_id"], self.ids["bot_a"])
        self.assertEqual(reply["room_id"], f"direct:{self.ids['bot_a']}")
        self.assertEqual(reply["reply_to_id"], approved["relay_message_id"])

        _, repeat = self._req(
            "POST",
            f"/api/approvals/{approved['id']}/decide",
            {"decision": "rejected", "decided_by": self.ids["human"]},
            expected=409,
        )
        self.assertEqual(repeat["error"], "already_decided")

        rejected = self._create_approval(title="거절 케이스")
        _, payload = self._req(
            "POST",
            f"/api/approvals/{rejected['id']}/decide",
            {"decision": "rejected", "decided_by": self.ids["human"]},
            expected=200,
        )
        self.assertEqual(payload["approval"]["status"], "rejected")
        reply = next(m for m in self._messages() if m["id"] == payload["message_id"])
        self.assertEqual(reply["text"], f"❌ [거절됨 #{rejected['id']}] 거절 케이스")

        revised = self._create_approval(title="수정 케이스")
        self._req(
            "POST",
            f"/api/approvals/{revised['id']}/decide",
            {"decision": "revised", "decided_by": self.ids["human"]},
            expected=400,
        )
        _, payload = self._req(
            "POST",
            f"/api/approvals/{revised['id']}/decide",
            {"decision": "revised", "note": "범위를 줄여서 다시 요청", "decided_by": self.ids["human"]},
            expected=200,
        )
        self.assertEqual(payload["approval"]["status"], "revised")
        reply = next(m for m in self._messages() if m["id"] == payload["message_id"])
        self.assertEqual(reply["text"], f"💬 [수정 지시 #{revised['id']}] 수정 케이스\n범위를 줄여서 다시 요청")

    def test_decide_rejects_bot_spoofing_in_body_and_headers(self) -> None:
        approval = self._create_approval(title="스푸핑 방지")
        for body, headers in [
            ({"decision": "approved", "decided_by": self.ids["bot_a"]}, None),
            (
                {"decision": "approved", "decided_by": self.ids["human"]},
                {"X-Peers-Id": self.ids["bot_a"]},
            ),
            (
                {"decision": "approved", "decided_by": self.ids["human"]},
                {"X-Peer-Id": self.ids["bot_a"]},
            ),
        ]:
            _, payload = self._req(
                "POST",
                f"/api/approvals/{approval['id']}/decide",
                body,
                expected=403,
                headers=headers,
            )
            self.assertEqual(payload["error"], "human_only")

        _, listing = self._req("GET", "/api/approvals?status=pending", expected=200)
        self.assertEqual(listing["approvals"][0]["id"], approval["id"])
        _, payload = self._req(
            "POST",
            f"/api/approvals/{approval['id']}/decide",
            {"decision": "approved", "decided_by": self.ids["human"]},
            expected=200,
        )
        self.assertEqual(payload["approval"]["status"], "approved")

    def test_mcp_request_approval_uses_bound_peer(self) -> None:
        rpc = {
            "jsonrpc": "2.0",
            "id": 1,
            "method": "tools/list",
            "params": {},
        }
        _, tools_payload = self._req("POST", f"/mcp?peer={self.ids['bot_a']}", rpc, expected=200)
        tool_names = [tool["name"] for tool in tools_payload["result"]["tools"]]
        self.assertIn("request_approval", tool_names)

        rpc = {
            "jsonrpc": "2.0",
            "id": 2,
            "method": "tools/call",
            "params": {
                "name": "request_approval",
                "arguments": {
                    "title": "MCP 승인 요청",
                    "summary": "MCP 경유 생성",
                    "source_room_id": "peer:mcp-source",
                },
            },
        }
        _, payload = self._req("POST", f"/mcp?peer={self.ids['bot_a']}", rpc, expected=200)
        self.assertFalse(payload["result"]["isError"])
        data = json.loads(payload["result"]["content"][0]["text"])
        approval = data["approval"]
        self.assertEqual(approval["requester_id"], self.ids["bot_a"])
        self.assertEqual(approval["source_room_id"], "peer:mcp-source")
        self.assertEqual(approval["status"], "pending")

    def test_peer_escalation_positive_negative_dedupe_and_direct_link(self) -> None:
        positive_one = "파일 확인 완료했고 지금은 대표님 승인 대기 중이야."
        positive_two = "지금은 발행하지 않고, 37호처럼 공개 등록할지 대표님 확인 중이야."
        self._send_peer_message(positive_one, "peer:approval-case-one")
        self._send_peer_message(positive_one, "peer:approval-case-one")
        self._send_peer_message(positive_two, "peer:approval-case-two")

        _, listing = self._req("GET", "/api/approvals?status=pending", expected=200)
        self.assertEqual(len(listing["approvals"]), 2)
        by_room = {row["source_room_id"]: row for row in listing["approvals"]}
        self.assertIn("peer:approval-case-one", by_room)
        self.assertIn("peer:approval-case-two", by_room)
        self.assertNotEqual(
            by_room["peer:approval-case-one"]["source_message_id"],
            by_room["peer:approval-case-one"]["relay_message_id"],
        )

        for idx, negative in enumerate(
            [
                "대표님 승인 났어. 공개 등록 시작했어.",
                "대표님 확인 받았어. 이제 진행할게.",
                "CEO님이 지시하신 건이라 바로 진행해.",
            ]
        ):
            self._send_peer_message(negative, f"peer:approval-negative-{idx}")
        _, listing = self._req("GET", "/api/approvals?status=pending", expected=200)
        self.assertEqual(len(listing["approvals"]), 2)

        direct_text = "[승인요청] 외부 공개 배포를 진행해도 될까요?\n세부 내용입니다."
        self._send_peer_message(direct_text, "", to_id="human")
        _, listing = self._req("GET", "/api/approvals?status=pending", expected=200)
        self.assertEqual(len(listing["approvals"]), 3)
        direct = next(row for row in listing["approvals"] if row["title"].startswith("외부 공개 배포"))
        self.assertEqual(direct["source_message_id"], direct["relay_message_id"])
        matching_texts = [m for m in self._messages() if m["text"] == direct_text]
        self.assertEqual(len(matching_texts), 1, "direct [승인요청] must not be duplicated")

    def test_link_safety_static_verdicts_and_clean_url(self) -> None:
        def inspect(raw: str, label: str = "") -> dict:
            query = urllib.parse.urlencode({"url": raw, "label": label})
            _, payload = self._req("GET", f"/api/link-safety?{query}", expected=200)
            return payload

        def codes(payload: dict) -> set[str]:
            return {reason["code"] for reason in payload["reasons"]}

        js = inspect("javascript:alert(1)")
        self.assertEqual(js["risk"], "danger")
        self.assertIn("unsafe_scheme", codes(js))

        creds = inspect("https://user:pass@example.com/")
        self.assertEqual(creds["risk"], "danger")
        self.assertIn("embedded_credentials", codes(creds))

        for raw in ("http://127.0.0.1/admin", "http://169.254.169.254/latest/meta-data"):
            private = inspect(raw)
            self.assertEqual(private["risk"], "danger")
            self.assertIn("private_host", codes(private))
            self.assertEqual(private["probe_status"], "not_probed")

        punycode = inspect("https://xn--nxasmq6b.example/")
        self.assertEqual(punycode["risk"], "caution")
        self.assertIn("punycode_domain", codes(punycode))

        for raw in ("https://example.com/app.apk", "https://example.com/setup.exe"):
            executable = inspect(raw)
            self.assertEqual(executable["risk"], "danger")
            self.assertIn("executable_download", codes(executable))

        insecure = inspect("http://example.com/")
        self.assertEqual(insecure["risk"], "caution")
        self.assertIn("insecure_http", codes(insecure))

        shortener = inspect("https://bit.ly/example")
        self.assertEqual(shortener["risk"], "caution")
        self.assertIn("url_shortener", codes(shortener))

        mismatch = inspect("https://example.com/", label="https://evil.example/login")
        self.assertEqual(mismatch["risk"], "danger")
        self.assertIn("label_mismatch", codes(mismatch))

        clean = inspect("https://example.com/")
        self.assertEqual(clean["risk"], "safe")
        self.assertEqual(clean["reasons"], [])
        for key in (
            "ok",
            "url",
            "final_url",
            "host",
            "final_host",
            "scheme",
            "risk",
            "reasons",
            "redirect_count",
            "http_status",
            "content_type",
            "probe_status",
            "checked_at",
        ):
            self.assertIn(key, clean)

        # Trailing-dot private hosts must still classify as danger + not_probed
        for raw in ("http://localhost./", "https://printer.local./", "https://metadata.google.internal./"):
            trailing = inspect(raw)
            self.assertEqual(trailing["risk"], "danger")
            self.assertIn("private_host", codes(trailing))
            self.assertEqual(trailing["probe_status"], "not_probed")

        # Raw public IPv4 must be caution (raw_ip_host), not private_host
        raw_ip = inspect("https://1.2.3.4/path")
        self.assertIn("raw_ip_host", codes(raw_ip))
        self.assertNotIn("private_host", codes(raw_ip))

        # Unauthenticated requests to /api/approvals and /api/link-safety must be rejected (401)
        for unauth_path in ("/api/approvals", "/api/link-safety?url=https%3A%2F%2Fexample.com"):
            req = urllib.request.Request(f"{self.base}{unauth_path}", method="GET")
            with self.assertRaises(urllib.error.HTTPError) as ctx:
                urllib.request.urlopen(req, timeout=5.0)
            self.assertEqual(ctx.exception.code, 401)

    def test_unknown_header_rejected_and_dashboard_decider_allowed_and_system_note_suppressed(self) -> None:
        _, bot_a = self._req("POST", "/api/peers", {"alias": "BotAlpha", "role": "openbot"}, expected=201)
        _, bot_b = self._req("POST", "/api/peers", {"alias": "BotBeta", "role": "openbot"}, expected=201)
        _, human = self._req("POST", "/api/peers", {"alias": "CEO", "role": "human"}, expected=201)

        # system_note=true in peer:* must NOT trigger auto-escalation
        self._req(
            "POST",
            "/send-message",
            {
                "from_id": bot_b["id"],
                "to_id": bot_a["id"],
                "room_id": f"peer:{min(bot_a['id'], bot_b['id'])}:{max(bot_a['id'], bot_b['id'])}",
                "text": "지금 대표님 확인 중이야.",
                "system_note": True,
            },
            expected=200,
        )
        _, listed = self._req("GET", "/api/approvals", expected=200)
        self.assertEqual(listed["pending_count"], 0)

        # 3-minute direct-human-message dedupe suppresses redundant peer:* auto-escalation
        self._req(
            "POST",
            "/send-message",
            {
                "from_id": bot_b["id"],
                "to_id": human["id"],
                "room_id": f"direct:{bot_b['id']}",
                "text": "대표님, 39호 공개 등록할까요?",
            },
            expected=200,
        )
        self._req(
            "POST",
            "/send-message",
            {
                "from_id": bot_b["id"],
                "to_id": bot_a["id"],
                "room_id": f"peer:{min(bot_a['id'], bot_b['id'])}:{max(bot_a['id'], bot_b['id'])}",
                "text": "대표님 확인 중이야.",
            },
            expected=200,
        )
        _, listed2 = self._req("GET", "/api/approvals", expected=200)
        self.assertEqual(listed2["pending_count"], 0)

        # Create explicit approval; unknown X-Peers-Id header must 403, dashboard decider must 200
        _, created = self._req(
            "POST",
            "/api/approvals",
            {"requester_id": bot_a["id"], "title": "배포 승인", "summary": "확인 부탁"},
            expected=201,
        )
        ap_id = created["approval"]["id"]
        _, bad_hdr = self._req(
            "POST",
            f"/api/approvals/{ap_id}/decide",
            {"decision": "approved"},
            headers={"X-Peers-Id": "deleted-ghost-bot"},
            expected=403,
        )
        self.assertEqual(bad_hdr["error"], "human_only")

        _, ok_dash = self._req(
            "POST",
            f"/api/approvals/{ap_id}/decide",
            {"decision": "approved", "decided_by": "dashboard"},
            expected=200,
        )
        self.assertEqual(ok_dash["approval"]["status"], "approved")


class BridgeAndClientUnitTests(unittest.TestCase):
    def test_openbot_format_task_includes_escalation_hint_for_bot_peer_message(self) -> None:
        prompt = openbot_bridge._format_task(
            {
                "from_id": "bot-a",
                "from_alias": "BotA",
                "from_kind": "peer",
                "from_role": "bot",
                "sent_at": "2026-01-01T00:00:00Z",
                "room_id": "peer:bot-a:bot-b",
                "text": "확인 부탁",
            }
        )
        self.assertIn("request_approval", prompt)
        self.assertIn("approval-request", prompt)
        self.assertIn("[승인요청]", prompt)

    def test_cli_persona_and_compose_prompt_include_escalation_hint(self) -> None:
        persona = cli_bridge.build_agent_persona("BotA", "claude")
        self.assertIn("request_approval", persona)
        prompt = cli_bridge.BotAgent._compose_prompt(
            object(),
            {
                "from_alias": "BotA",
                "from_role": "bot",
                "room_id": "peer:bot-a:bot-b",
                "text": "대표님 승인이 필요해",
            },
            [],
        )
        self.assertIn("request_approval", prompt)
        self.assertIn("approval-request", prompt)

    def test_herdr_format_prompt_includes_escalation_hint(self) -> None:
        prompt, _marker = herdr_bridge.format_herdr_prompt(
            {
                "from_alias": "BotA",
                "from_role": "bot",
                "room_id": "peer:bot-a:bot-b",
                "text": "승인 대기 중",
            }
        )
        self.assertIn("request_approval", prompt)
        self.assertIn("approval-request", prompt)

    def test_grokbot_peer_dm_prompt_and_cold_start_human_fallback(self) -> None:
        class FakeHub:
            def __init__(self) -> None:
                self.sent: list[dict] = []
                self.prompt_message = {
                    "id": 1,
                    "from_id": "bot-a",
                    "from_alias": "BotA",
                    "from_kind": "service",
                    "from_role": "bot",
                    "to_id": "host-1",
                    "room_id": "peer:bot-a:host-1",
                    "text": "대표님 승인 대기 중이야.",
                }

            def post_json(self, path: str, payload: dict, timeout: float = 15.0) -> dict:
                if path == "/poll-messages":
                    return {"messages": [dict(self.prompt_message)]}
                if path == "/list-peers":
                    return {"peers": []}
                if path == "/send-message":
                    self.sent.append(dict(payload))
                return {"ok": True}

        class FakeCdp:
            last_reply_was_reaction = False
            last_before_keys: list[str] = []
            last_delivered_keys: list[str] = []

            def __init__(self) -> None:
                self.prompts: list[str] = []

            def list_bots(self) -> list[dict[str, str]]:
                return []

            def send_and_wait(self, bot_name, prompt, **kwargs):
                self.prompts.append(prompt)
                return "완료했습니다", []

            def close(self) -> None:
                return None

        with tempfile.TemporaryDirectory() as td:
            state_dir = Path(td).resolve()
            hub = FakeHub()
            cdp = FakeCdp()
            daemon = grokbot_bridge.GrokBotBridgeDaemon(hub, cdp, state_dir=state_dir)
            daemon.host_id = "host-1"
            daemon._last_agent_refresh = time.monotonic()
            self.assertEqual(daemon.poll_once(), 1)

        self.assertTrue(cdp.prompts)
        self.assertIn("이 대화창의 답장은 사용자(대시보드)에게 전달됩니다", cdp.prompts[0])
        self.assertTrue(hub.sent)
        final = hub.sent[-1]
        self.assertEqual(final["to_id"], "human")
        self.assertEqual(final["room_id"], "direct:host-1")
        self.assertNotIn("reply_to_id", final)

    def test_peers_client_approval_request_method_and_parser(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            client = peers_client.PeersClient(
                broker_url="http://127.0.0.1:1",
                broker_auth="token",
                name="ClientBot",
                state_dir=Path(td).resolve(),
            )
            with (
                mock.patch.object(client, "ensure_online", return_value="self-peer"),
                mock.patch.object(client, "request_json", return_value={"ok": True}) as request_json,
            ):
                result = client.approval_request(
                    title="승인해주세요",
                    summary="세부사항",
                    room_id="peer:room",
                    requester_id="override-peer",
                )
        self.assertEqual(result, {"ok": True})
        request_json.assert_called_once_with(
            "POST",
            "/api/approvals",
            {
                "requester_id": "override-peer",
                "title": "승인해주세요",
                "summary": "세부사항",
                "source_room_id": "peer:room",
            },
        )

        args = peers_client.build_parser().parse_args(
            [
                "approval-request",
                "--title",
                "승인해주세요",
                "--summary",
                "세부사항",
                "--room",
                "peer:room",
                "--from",
                "BotA",
            ]
        )
        self.assertEqual(args.cmd, "approval-request")
        self.assertEqual(args.title, "승인해주세요")
        self.assertEqual(args.summary, "세부사항")
        self.assertEqual(args.room, "peer:room")
        self.assertEqual(args.from_id, "BotA")


if __name__ == "__main__":
    unittest.main()
