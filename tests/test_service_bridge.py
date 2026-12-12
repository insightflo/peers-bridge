"""Unit and live-broker integration tests for service_bridge.py and service_adapters/."""

from __future__ import annotations

import http.server
import json
import os
import shutil
import socketserver
import sqlite3
import subprocess
import tempfile
import threading
import time
import unittest
import urllib.request
from pathlib import Path
from typing import Any

REPO_ROOT = Path(__file__).resolve().parent.parent
BROKER_PATH = REPO_ROOT / "broker.remote-hub.ts"

import sys

if str(REPO_ROOT) not in sys.path:
    sys.path.insert(0, str(REPO_ROOT))

from service_adapters.api_chat import ApiChatAdapter
from service_adapters.base import IncomingTurn, NeedsLoginError
from service_adapters.web_session import WebSessionAdapter, load_web_preset
from service_adapters.webhook import WebhookAdapter
from service_bridge import HubClient, ServiceBridgeDaemon


def _free_port() -> int:
    import socket

    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
        s.bind(("127.0.0.1", 0))
        return int(s.getsockname()[1])


class _FakeLocator:
    def __init__(self, texts: list[str] | None = None, visible: bool = True, on_fill=None, on_click=None, on_press=None) -> None:
        self._texts = list(texts or [])
        self._visible = visible
        self._on_fill = on_fill
        self._on_click = on_click
        self._on_press = on_press

    @property
    def first(self) -> "_FakeLocator":
        return self

    def count(self) -> int:
        return len(self._texts) if self._texts else (1 if self._visible else 0)

    def is_visible(self) -> bool:
        return self._visible and self.count() > 0

    def nth(self, idx: int) -> "_FakeLocator":
        return _FakeLocator([self._texts[idx]], visible=True)

    def inner_text(self) -> str:
        return self._texts[0] if self._texts else ""

    def click(self) -> None:
        if self._on_click:
            self._on_click()

    def fill(self, value: str) -> None:
        if self._on_fill:
            self._on_fill(value)

    def press(self, key: str) -> None:
        if self._on_press:
            self._on_press(key)

    def set_input_files(self, files: list[str]) -> None:
        pass


class _FakePage:
    def __init__(self, url: str = "https://www.meta.ai/", body_text: str = "Chat ready") -> None:
        self.url = url
        self.body_text = body_text
        self.responses: list[str] = ["Welcome to Muse!"]
        self.composer_visible = True
        self.login_visible = False
        self.busy = False
        self.filled: list[str] = []
        self.submitted = False
        self._closed = False
        self._stream_step = 0
        self.stream_sequence: list[str] = []

    def is_closed(self) -> bool:
        return self._closed

    def goto(self, url: str, **_kwargs: Any) -> None:
        self.url = url

    def evaluate(self, _script: str) -> str:
        return self.body_text

    def locator(self, selector: str) -> _FakeLocator:
        if "textarea" in selector or "contenteditable" in selector:
            return _FakeLocator(
                visible=self.composer_visible,
                on_fill=lambda v: self.filled.append(v),
                on_press=lambda _k: self._trigger_submit(),
            )
        if "Send" in selector or "submit" in selector:
            return _FakeLocator(visible=False)
        if "Stop" in selector or "aria-busy" in selector:
            return _FakeLocator(visible=self.busy)
        if "Log in" in selector or "password" in selector or "로그인" in selector:
            return _FakeLocator(visible=self.login_visible)
        if "assistant" in selector or "article" in selector:
            if self.submitted and self.stream_sequence:
                idx = min(self._stream_step, len(self.stream_sequence) - 1)
                self._stream_step += 1
                self.busy = self._stream_step < len(self.stream_sequence)
                return _FakeLocator(self.responses + [self.stream_sequence[idx]], visible=True)
            return _FakeLocator(self.responses, visible=True)
        return _FakeLocator(visible=False)

    def _trigger_submit(self) -> None:
        self.submitted = True


class TestWebSessionAndPresets(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp(prefix="peers-web-test-"))

    def tearDown(self) -> None:
        shutil.rmtree(self.tmp, ignore_errors=True)

    def test_muse_and_generic_presets_load(self) -> None:
        muse = load_web_preset("muse")
        self.assertEqual(muse["preset"], "muse")
        self.assertEqual(muse["url"], "https://muse.ai/")
        self.assertEqual(muse["driver"], "auto")
        self.assertIn("kauth.kakao.com", muse["login_url_patterns"])
        grokbot = load_web_preset("grokbot")
        self.assertEqual(grokbot["preset"], "grokbot")
        self.assertEqual(grokbot["url"], "https://grok.com/product/bot")
        pickle = load_web_preset("pickle")
        self.assertEqual(pickle["preset"], "pickle")
        self.assertEqual(pickle["url"], "https://pickle.com/")
        generic = load_web_preset("generic-web")
        self.assertEqual(generic["preset"], "generic-web")

    def test_missing_profile_requests_login(self) -> None:
        adapter = WebSessionAdapter("Muse", self.tmp / "muse", {"preset": "muse", "driver": "playwright"})
        ok, detail = adapter.check_auth()
        self.assertFalse(ok)
        self.assertIn("--login", detail)

    def test_login_redirect_and_captcha_raise_needs_login(self) -> None:
        adapter = WebSessionAdapter("Muse", self.tmp / "muse", {"preset": "muse", "driver": "playwright", "stable_ms": 50})
        fake_kakao = _FakePage(url="https://kauth.kakao.com/oauth/authorize?client_id=123")
        self.assertIn("kauth.kakao.com", adapter._detect_auth_or_gate_block(fake_kakao) or "")

        fake_captcha = _FakePage(url="https://muse.ai/", body_text="Please verify you are human to continue")
        block = adapter._detect_auth_or_gate_block(fake_captcha)
        self.assertIsNotNone(block)
        self.assertIn("verification", (block or "").lower())

    def test_web_session_streams_and_stabilizes_reply(self) -> None:
        adapter = WebSessionAdapter("Muse", self.tmp / "muse", {"preset": "muse", "driver": "playwright", "stable_ms": 150})
        fake = _FakePage(url="https://muse.ai/")
        fake.stream_sequence = ["초안 작성 중", "최종 Muse 분석 결과입니다."]
        adapter._page = fake

        progress_updates: list[str] = []
        reply = adapter.handle_turn(
            IncomingTurn(message_id=1, from_id="ceo", from_alias="CEO", text="오늘 시장 요약해줘"),
            on_progress=progress_updates.append,
        )
        self.assertEqual(reply.text, "최종 Muse 분석 결과입니다.")
        self.assertEqual(fake.filled, ["오늘 시장 요약해줘"])
        self.assertTrue(progress_updates)
        meta = json.loads((self.tmp / "muse" / "session.json").read_text(encoding="utf-8"))
        self.assertEqual(meta["status"], "ok")

    def test_ego_driver_login_turn_and_needs_login(self) -> None:
        adapter = WebSessionAdapter("Muse", self.tmp / "muse-ego", {"preset": "muse", "driver": "ego"})
        adapter.ego_bin = "/usr/local/bin/ego-browser"
        adapter._run_ego_script = lambda _s, timeout=0: {"ok": False, "spaceId": 7, "reason": "Sign in to https://muse.ai/ in Ego Lite"}
        ok, detail = adapter.check_auth()
        self.assertFalse(ok)
        self.assertIn("Ego Lite", detail)
        self.assertEqual(adapter._load_ego_space_id(), 7)

        # Mock interactive login saving space_id
        adapter._run_ego_script = lambda _s, timeout=0: {"ok": True, "spaceId": 11, "url": "https://muse.ai/"}
        adapter.login_interactive()
        self.assertEqual(adapter._load_ego_space_id(), 11)
        adapter._run_ego_script = lambda _s, timeout=0: {"ok": True, "spaceId": 11, "reason": "authenticated @ https://muse.ai/"}
        ok2, _ = adapter.check_auth()
        self.assertTrue(ok2)

        # Mock successful turn
        adapter._run_ego_script = lambda _s, timeout=0: {"ok": True, "spaceId": 11, "reply": "Muse via default browser reply!"}
        reply = adapter.handle_turn(IncomingTurn(message_id=2, from_id="ceo", from_alias="CEO", text="hello muse"))
        self.assertEqual(reply.text, "Muse via default browser reply!")

        # Mock session expired -> NeedsLoginError
        adapter._run_ego_script = lambda _s, timeout=0: {"ok": False, "needsLogin": True, "reason": "Redirected to Google OAuth"}
        with self.assertRaises(NeedsLoginError):
            adapter.handle_turn(IncomingTurn(message_id=3, from_id="ceo", from_alias="CEO", text="second msg"))


class TestServiceBridgeLiveBroker(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp(prefix="peers-svc-live-"))
        self.port = _free_port()
        self.base = f"http://127.0.0.1:{self.port}"
        self.token = "svc-test-token"

        env = os.environ.copy()
        env["CLAUDE_PEERS_HUB_TOKEN"] = self.token
        env["CLAUDE_PEERS_PORT"] = str(self.port)
        env["CLAUDE_PEERS_DB"] = str(self.tmp / "peers.db")
        env["CLAUDE_PEERS_ATTACHMENT_DIR"] = str(self.tmp / "attachments")
        env["CLAUDE_PEERS_ALLOW_LOCAL_PUSH"] = "1"
        env["CLAUDE_PEERS_ALLOW_LOCAL_WAKE"] = "1"
        self.broker = subprocess.Popen(
            ["bun", str(BROKER_PATH)],
            cwd=str(REPO_ROOT),
            env=env,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
        )
        for _ in range(40):
            try:
                req = urllib.request.Request(f"{self.base}/health", headers={"Authorization": f"Bearer {self.token}"})
                with urllib.request.urlopen(req, timeout=2) as resp:
                    if json.loads(resp.read().decode()).get("status") == "ok":
                        break
            except Exception:
                time.sleep(0.15)
        else:
            raise RuntimeError("Broker failed to start")

        self.hub = HubClient(self.base, self.token)

    def tearDown(self) -> None:
        self.broker.terminate()
        try:
            self.broker.wait(timeout=3)
        except Exception:
            self.broker.kill()
        shutil.rmtree(self.tmp, ignore_errors=True)

    def _start_mock_server(self, handler_cls: type[http.server.BaseHTTPRequestHandler]):
        httpd = socketserver.TCPServer(("127.0.0.1", 0), handler_cls)
        port = httpd.server_address[1]
        th = threading.Thread(target=httpd.serve_forever, daemon=True)
        th.start()
        return httpd, f"http://127.0.0.1:{port}"

    def _patch_peer(self, peer_id: str, payload: dict[str, Any]) -> dict[str, Any]:
        req = urllib.request.Request(
            f"{self.base}/api/peers/{urllib.parse.quote(peer_id, safe='')}",
            data=json.dumps(payload).encode("utf-8"),
            method="PATCH",
            headers={"Authorization": f"Bearer {self.token}", "Content-Type": "application/json"},
        )
        with urllib.request.urlopen(req, timeout=5) as resp:
            return json.loads(resp.read().decode("utf-8"))

    def _peer_db_row(self, peer_id: str) -> dict[str, Any]:
        with sqlite3.connect(self.tmp / "peers.db") as conn:
            row = conn.execute(
                "SELECT id, alias, alias_key, alias_history, managed, status, summary FROM peers WHERE id = ?",
                (peer_id,),
            ).fetchone()
        self.assertIsNotNone(row)
        return {
            "id": row[0],
            "alias": row[1],
            "alias_key": row[2],
            "alias_history": json.loads(row[3] or "[]"),
            "managed": row[4],
            "status": row[5],
            "summary": row[6],
        }

    def _peer_count(self) -> int:
        with sqlite3.connect(self.tmp / "peers.db") as conn:
            return int(conn.execute("SELECT COUNT(*) FROM peers").fetchone()[0])

    def test_api_adapter_roundtrip_memory_and_401_waiting(self) -> None:
        seen_payloads: list[dict[str, Any]] = []
        fail_auth = {"flag": False}

        class MockGrokHandler(http.server.BaseHTTPRequestHandler):
            def log_message(self, *_args: Any) -> None:
                pass

            def do_POST(self) -> None:
                length = int(self.headers.get("Content-Length", "0"))
                body = json.loads(self.rfile.read(length).decode("utf-8"))
                seen_payloads.append(body)
                if fail_auth["flag"]:
                    self.send_response(401)
                    self.end_headers()
                    self.wfile.write(b'{"error":"invalid_api_key"}')
                    return
                last_msg = body["messages"][-1]["content"]
                reply = f"Grok ACK ({len(body['messages'])} msgs): {last_msg[:60]}"
                out = json.dumps({"choices": [{"message": {"role": "assistant", "content": reply}}]}).encode("utf-8")
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(out)))
                self.end_headers()
                self.wfile.write(out)

        httpd, mock_url = self._start_mock_server(MockGrokHandler)
        try:
            # Register human operator
            op = self.hub.post_json("/api/peers", {"alias": "CEO", "role": "human"})
            op_id = op.get("id") or op["peer"]["id"]

            state_dir = self.tmp / "grok-state"
            adapter = ApiChatAdapter(
                "GrokBot",
                state_dir,
                {"provider": "grok", "base_url": mock_url, "model": "grok-4", "api_key": "test-key"},
            )
            daemon = ServiceBridgeDaemon(
                hub=self.hub,
                adapter=adapter,
                alias="GrokBot",
                state_dir=state_dir,
                attachment_dir=str(self.tmp / "dl"),
            )
            bot_id = daemon.register()

            # Upload a text attachment and send a group message
            note = self.tmp / "notes.txt"
            note.write_text("Disk free: 75GB", encoding="utf-8")
            att_id = self.hub.upload_attachment(note, op_id)
            sent = self.hub.post_json("/api/messages", {
                "from_id": op_id,
                "to_id": bot_id,
                "room_id": "grp:release",
                "text": "첨부 확인해줘",
                "attachments": [att_id],
            })
            sent_id = sent.get("id") or (sent.get("messages") or [{}])[0].get("id")

            # Daemon polls and replies
            self.assertEqual(daemon.poll_once(), 1)
            self.assertIn("Disk free: 75GB", seen_payloads[0]["messages"][-1]["content"])

            # Verify reply landed in same room with reply_to_id
            req = urllib.request.Request(f"{self.base}/api/messages", headers={"Authorization": f"Bearer {self.token}"})
            with urllib.request.urlopen(req, timeout=5) as resp:
                msgs = json.loads(resp.read().decode())["messages"]
            bot_replies = [m for m in msgs if m["from_id"] == bot_id]
            self.assertEqual(len(bot_replies), 1)
            self.assertEqual(bot_replies[0]["room_id"], "grp:release")
            self.assertEqual(bot_replies[0]["reply_to_id"], sent_id)
            self.assertIn("Grok ACK", bot_replies[0]["text"])

            # Simulate restart/update: new adapter instance loads persisted room memory!
            adapter2 = ApiChatAdapter(
                "GrokBot",
                state_dir,
                {"provider": "grok", "base_url": mock_url, "model": "grok-4", "api_key": "test-key"},
            )
            self.assertEqual(len(adapter2.memory.get("grp:release")), 2)

            # Simulate 401 auth expiry -> peer switches to `waiting` + notifies chat
            fail_auth["flag"] = True
            self.hub.post_json("/api/messages", {
                "from_id": op_id,
                "to_id": bot_id,
                "room_id": "grp:release",
                "text": "두번째 질문",
            })
            daemon.poll_once()
            req_peers = urllib.request.Request(f"{self.base}/api/peers", headers={"Authorization": f"Bearer {self.token}"})
            with urllib.request.urlopen(req_peers, timeout=5) as resp:
                peers_list = json.loads(resp.read().decode())["peers"]
            grok_peer = next(p for p in peers_list if p["id"] == bot_id)
            self.assertEqual(grok_peer["activity"], "waiting")
            self.assertIn("재로그인 필요", grok_peer["activity_detail"])
            daemon.stop()
        finally:
            httpd.shutdown()
            httpd.server_close()

    def test_webhook_adapter_reply_with_file_upload(self) -> None:
        out_file = self.tmp / "summary.txt"
        out_file.write_text("Webhook generated report", encoding="utf-8")

        class MockWebhookHandler(http.server.BaseHTTPRequestHandler):
            def log_message(self, *_args: Any) -> None:
                pass

            def do_POST(self) -> None:
                length = int(self.headers.get("Content-Length", "0"))
                body = json.loads(self.rfile.read(length).decode("utf-8"))
                out = json.dumps({
                    "reply": f"Pickle received: {body['text']}",
                    "files": [str(out_file)],
                }).encode("utf-8")
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(out)))
                self.end_headers()
                self.wfile.write(out)

        httpd, mock_url = self._start_mock_server(MockWebhookHandler)
        try:
            op = self.hub.post_json("/api/peers", {"alias": "CEO", "role": "human"})
            op_id = op.get("id") or op["peer"]["id"]
            adapter = WebhookAdapter("PickleBot", self.tmp / "pickle-state", {"url": mock_url})
            daemon = ServiceBridgeDaemon(hub=self.hub, adapter=adapter, alias="PickleBot", state_dir=self.tmp / "pickle-state")
            bot_id = daemon.register()
            self.hub.post_json("/api/messages", {"from_id": op_id, "to_id": bot_id, "text": "리포트 줘"})
            self.assertEqual(daemon.poll_once(), 1)

            req = urllib.request.Request(f"{self.base}/api/messages", headers={"Authorization": f"Bearer {self.token}"})
            with urllib.request.urlopen(req, timeout=5) as resp:
                msgs = json.loads(resp.read().decode())["messages"]
            reply = next(m for m in msgs if m["from_id"] == bot_id)
            self.assertIn("Pickle received: 리포트 줘", reply["text"])
            self.assertEqual(len(reply["attachments"]), 1)
            self.assertEqual(reply["attachments"][0]["name"], "summary.txt")
            daemon.stop()
        finally:
            httpd.shutdown()
            httpd.server_close()

    def test_hub_hosted_service_bots_crud_dispatch_and_test_endpoint(self) -> None:
        fail_auth = {"flag": False}
        seen_auth: list[str] = []

        class MockHubApiHandler(http.server.BaseHTTPRequestHandler):
            def log_message(self, *_args: Any) -> None:
                pass

            def do_POST(self) -> None:
                length = int(self.headers.get("Content-Length", "0"))
                body = json.loads(self.rfile.read(length).decode("utf-8"))
                seen_auth.append(self.headers.get("Authorization", ""))
                if fail_auth["flag"]:
                    self.send_response(401)
                    self.end_headers()
                    self.wfile.write(b'{"error":"bad_key"}')
                    return
                if self.path.endswith("/webhook"):
                    out = json.dumps({"reply": f"HubWebhook: {body.get('text', '')}"}).encode("utf-8")
                else:
                    last = body["messages"][-1]["content"]
                    out = json.dumps({"choices": [{"message": {"role": "assistant", "content": f"HubGrok: {last}"}}]}).encode("utf-8")
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(out)))
                self.end_headers()
                self.wfile.write(out)

        httpd, mock_url = self._start_mock_server(MockHubApiHandler)
        try:
            op = self.hub.post_json("/api/peers", {"alias": "CEO", "role": "human"})
            op_id = op["id"]

            # 1) Create hub-hosted Grok API bot
            grok = self.hub.post_json("/api/peers", {
                "kind": "service",
                "alias": "HubGrok",
                "role": "grok",
                "summary": "Hub hosted Grok",
                "service_config": {
                    "adapter": "api",
                    "provider": "grok",
                    "endpoint": mock_url,
                    "model": "grok-4",
                    "api_key": "secret-xai-key",
                    "system_prompt": "Be terse",
                },
            })
            self.assertEqual(grok["kind"], "service")
            self.assertEqual(grok["status"], "online")
            self.assertTrue(grok["service_config"]["has_api_key"])
            self.assertNotIn("api_key", grok["service_config"])

            # Verify api_key is never leaked in GET /api/peers
            req = urllib.request.Request(f"{self.base}/api/peers", headers={"Authorization": f"Bearer {self.token}"})
            with urllib.request.urlopen(req, timeout=5) as resp:
                raw_peers = resp.read().decode("utf-8")
            self.assertNotIn("secret-xai-key", raw_peers)

            # 2) Test Connection endpoint
            test_res = self.hub.post_json(f"/api/peers/{grok['id']}/test", {})
            self.assertTrue(test_res["ok"])
            self.assertIn("grok-4", test_res["detail"])

            # 3) Send message -> hub dispatches natively without any external daemon!
            sent = self.hub.post_json("/api/messages", {
                "from_id": op_id,
                "to_id": grok["id"],
                "room_id": "grp:board",
                "text": "분기 요약해줘",
            })
            sent_id = sent["id"]
            deadline = time.time() + 6.0
            bot_reply = None
            while time.time() < deadline:
                req = urllib.request.Request(f"{self.base}/api/messages", headers={"Authorization": f"Bearer {self.token}"})
                with urllib.request.urlopen(req, timeout=5) as resp:
                    msgs = json.loads(resp.read().decode())["messages"]
                replies = [m for m in msgs if m["from_id"] == grok["id"]]
                if replies:
                    bot_reply = replies[0]
                    break
                time.sleep(0.1)
            self.assertIsNotNone(bot_reply)
            self.assertEqual(bot_reply["room_id"], "grp:board")
            self.assertEqual(bot_reply["reply_to_id"], sent_id)
            self.assertIn("HubGrok: ", bot_reply["text"])
            self.assertIn("분기 요약해줘", bot_reply["text"])
            self.assertTrue(any(h == "Bearer secret-xai-key" for h in seen_auth))

            # 4) PATCH preserving api_key when omitted
            patch_req = urllib.request.Request(
                f"{self.base}/api/peers/{grok['id']}",
                data=json.dumps({
                    "alias": "HubGrok",
                    "role": "grok",
                    "service_config": {
                        "adapter": "api",
                        "provider": "grok",
                        "endpoint": mock_url,
                        "model": "grok-4-fast",
                    },
                }).encode("utf-8"),
                method="PATCH",
                headers={"Authorization": f"Bearer {self.token}", "Content-Type": "application/json"},
            )
            with urllib.request.urlopen(patch_req, timeout=5) as resp:
                patched = json.loads(resp.read().decode())
            self.assertTrue(patched["service_config"]["has_api_key"])
            self.assertEqual(patched["service_config"]["model"], "grok-4-fast")

            # 5) 401 -> activity becomes waiting
            fail_auth["flag"] = True
            fail_test = self.hub.post_json(f"/api/peers/{grok['id']}/test", {})
            self.assertFalse(fail_test["ok"])
            req = urllib.request.Request(f"{self.base}/api/peers", headers={"Authorization": f"Bearer {self.token}"})
            with urllib.request.urlopen(req, timeout=5) as resp:
                peers_after = json.loads(resp.read().decode())["peers"]
            grok_after = next(p for p in peers_after if p["id"] == grok["id"])
            self.assertEqual(grok_after["activity"], "waiting")

            # 6) Create Muse web bot (muse.ai · default browser) -> managed offline peer awaiting local bridge
            muse = self.hub.post_json("/api/peers", {
                "kind": "service",
                "alias": "Muse",
                "role": "muse",
                "service_config": {
                    "adapter": "web",
                    "provider": "muse",
                    "endpoint": "https://muse.ai/",
                    "driver": "auto",
                },
            })
            self.assertEqual(muse["kind"], "peer")
            self.assertEqual(muse["status"], "offline")
            self.assertEqual(muse["service_config"]["endpoint"], "https://muse.ai/")
            self.assertEqual(muse["service_config"]["driver"], "auto")
            muse_test = self.hub.post_json(f"/api/peers/{muse['id']}/test", {})
            self.assertFalse(muse_test["ok"])
            self.assertIn("setup prompt", muse_test["detail"])
        finally:
            httpd.shutdown()
            httpd.server_close()

    def test_managed_cloud_bot_rename_alias_history_adoption(self) -> None:
        muse = self.hub.post_json("/api/peers", {
            "kind": "service",
            "alias": "뮤즈",
            "role": "muse",
            "summary": "Managed Muse cloud bot",
            "service_config": {"adapter": "web", "provider": "muse", "endpoint": "https://muse.ai/", "driver": "auto"},
        })
        self.assertEqual(muse["status"], "offline")

        renamed = self._patch_peer(muse["id"], {"alias": "뮤즈2"})
        self.assertEqual(renamed["alias"], "뮤즈2")
        row = self._peer_db_row(muse["id"])
        self.assertEqual(row["alias_history"], ["뮤즈"])

        stateless_payload = {
            "logical_name": "뮤즈",
            "pid": 9101,
            "cwd": "/tmp/stateless-cron",
            "summary": "ephemeral container summary",
            "bridge_mode": "cloud",
        }
        adopted_offline = self.hub.post_json("/register", stateless_payload)
        self.assertEqual(adopted_offline["id"], muse["id"])
        self.assertEqual(adopted_offline["alias"], "뮤즈2")
        self.assertEqual(self._peer_count(), 1)
        row = self._peer_db_row(muse["id"])
        self.assertEqual(row["alias"], "뮤즈2")
        self.assertEqual(row["summary"], "Managed Muse cloud bot")
        self.assertEqual(row["status"], "online")

        adopted_online = self.hub.post_json("/register", {
            **stateless_payload,
            "pid": 9102,
            "cwd": "/tmp/stateless-cron-reset",
        })
        self.assertEqual(adopted_online["id"], muse["id"])
        self.assertEqual(adopted_online["alias"], "뮤즈2")
        self.assertEqual(self._peer_count(), 1)
        self.assertEqual(self._peer_db_row(muse["id"])["alias_history"], ["뮤즈"])

        renamed_back = self.hub.post_json("/set-alias", {"id": muse["id"], "alias": "뮤즈"})
        self.assertEqual(renamed_back["alias"], "뮤즈")
        row = self._peer_db_row(muse["id"])
        self.assertEqual(row["alias_history"], ["뮤즈2"])
        self.assertNotIn(row["alias_key"], row["alias_history"])

    def test_alias_history_ambiguity_does_not_adopt_a_managed_peer(self) -> None:
        first = self.hub.post_json("/api/peers", {
            "kind": "service",
            "alias": "SharedOld",
            "role": "muse",
            "service_config": {"adapter": "web", "provider": "muse", "endpoint": "https://muse.ai/", "driver": "auto"},
        })
        self._patch_peer(first["id"], {"alias": "SharedNewA"})
        second = self.hub.post_json("/api/peers", {
            "kind": "service",
            "alias": "SharedOld",
            "role": "muse",
            "service_config": {"adapter": "web", "provider": "muse", "endpoint": "https://muse.ai/", "driver": "auto"},
        })
        self._patch_peer(second["id"], {"alias": "SharedNewB"})
        self.assertEqual(self._peer_db_row(first["id"])["alias_history"], ["sharedold"])
        self.assertEqual(self._peer_db_row(second["id"])["alias_history"], ["sharedold"])

        registered = self.hub.post_json("/register", {
            "logical_name": "SharedOld",
            "pid": 9201,
            "cwd": "/tmp/ambiguous-stateless",
            "bridge_mode": "cloud",
        })
        self.assertNotIn(registered["id"], {first["id"], second["id"]})
        self.assertEqual(registered["alias"], "SharedOld")
        self.assertEqual(self._peer_db_row(registered["id"])["managed"], 0)
        self.assertEqual(self._peer_count(), 3)

    def test_online_non_cloud_alias_conflict_still_returns_409(self) -> None:
        bot = self.hub.post_json("/api/peers", {
            "kind": "service",
            "alias": "OnlineConflictBot",
            "role": "muse",
            "service_config": {"adapter": "web", "provider": "muse", "endpoint": "https://muse.ai/", "driver": "auto"},
        })
        adopted = self.hub.post_json("/register", {
            "logical_name": "OnlineConflictBot",
            "pid": 9301,
            "cwd": "/tmp/cloud-online",
            "bridge_mode": "cloud",
        })
        self.assertEqual(adopted["id"], bot["id"])
        self.assertEqual(self._peer_db_row(bot["id"])["status"], "online")

        with self.assertRaises(urllib.error.HTTPError) as raised:
            self.hub.post_json("/register", {
                "logical_name": "OnlineConflictBot",
                "pid": 9302,
                "cwd": "/tmp/local-other-process",
            })
        self.assertEqual(raised.exception.code, 409)
        self.assertEqual(self._peer_count(), 1)

    def test_peers_client_env_peer_id_fallback_seeds_stateless_register(self) -> None:
        from unittest import mock

        import peers_client

        state_dir = self.tmp / "empty-state"
        with mock.patch.dict(os.environ, {"PEERS_BRIDGE_PEER_ID": "la63xwiw"}):
            client = peers_client.PeersClient(self.base, self.token, name="뮤즈", state_dir=state_dir)
        self.assertEqual(client.peer_id, "la63xwiw")
        sent_payloads: list[dict[str, Any]] = []
        client.request_json = lambda _method, _path, payload=None: (sent_payloads.append(payload or {}) or {"id": "la63xwiw"})
        self.assertEqual(client.register(), "la63xwiw")
        self.assertEqual(sent_payloads[0]["peer_id"], "la63xwiw")

        args = peers_client.build_parser().parse_args([
            "--name", "뮤즈",
            "--state-dir", str(state_dir),
            "--peer-id", "clipeer1",
            "register",
        ])
        self.assertEqual(args.peer_id, "clipeer1")

    def test_cloud_agent_peers_client_inbox_reply_attachments_and_reclaim(self) -> None:
        from peers_client import PeersClient

        op = self.hub.post_json("/api/peers", {"alias": "CEO", "role": "human"})
        op_id = op["id"]
        # Pre-register managed Muse web peer (as created from /dashboard)
        muse_peer = self.hub.post_json("/api/peers", {
            "kind": "service",
            "alias": "MuseCloud",
            "role": "muse",
            "service_config": {"adapter": "web", "provider": "muse", "endpoint": "https://muse.ai/", "driver": "auto"},
        })

        state_dir = self.tmp / "muse-cloud-state"
        client = PeersClient(self.base, self.token, name="MuseCloud", state_dir=state_dir)
        pid = client.register()
        self.assertEqual(pid, muse_peer["id"])

        # CEO sends a message with an attachment into a group room
        att_src = self.tmp / "brief.txt"
        att_src.write_text("Q4 Launch Plan", encoding="utf-8")
        att_id = self.hub.upload_attachment(att_src, op_id)
        sent = self.hub.post_json("/api/messages", {
            "from_id": op_id,
            "to_id": pid,
            "room_id": "grp:cloud",
            "text": "브리핑 확인해줘",
            "attachments": [att_id],
        })
        sent_id = sent["id"]

        # Cloud agent polls inbox (downloads attachment + indexes route)
        inbox = client.poll_inbox()
        self.assertEqual(len(inbox), 1)
        self.assertEqual(inbox[0]["id"], sent_id)
        self.assertEqual(len(inbox[0]["local_files"]), 1)
        self.assertEqual(Path(inbox[0]["local_files"][0]).read_text(encoding="utf-8"), "Q4 Launch Plan")

        # Cloud agent replies by msg_id with a file -> preserves room_id & reply_to_id
        out_doc = self.tmp / "report.md"
        out_doc.write_text("# Done", encoding="utf-8")
        client.reply_to(sent_id, "클라우드에서 확인 완료!", files=[str(out_doc)])

        req = urllib.request.Request(f"{self.base}/api/messages", headers={"Authorization": f"Bearer {self.token}"})
        with urllib.request.urlopen(req, timeout=5) as resp:
            msgs = json.loads(resp.read().decode())["messages"]
        reply = next(m for m in msgs if m["from_id"] == pid)
        self.assertEqual(reply["room_id"], "grp:cloud")
        self.assertEqual(reply["reply_to_id"], sent_id)
        self.assertEqual(reply["text"], "클라우드에서 확인 완료!")
        self.assertEqual(reply["attachments"][0]["name"], "report.md")

        # Cloud-connected bot passes /test with "Cloud connected" and stays online even if local bridge unregisters
        self.hub.post_json("/unregister", {"id": pid})
        test_res = self.hub.post_json(f"/api/peers/{pid}/test", {})
        self.assertTrue(test_res["ok"])
        self.assertIn("Cloud connected", test_res["detail"])

        # Simulate container reset/restart with a brand-new PeersClient pointing at persisted state_dir
        client2 = PeersClient(self.base, self.token, name="MuseCloud", state_dir=state_dir)
        # Force register() (not heartbeat) to verify 409 reclaim works
        pid2 = client2.register()
        self.assertEqual(pid2, pid)

        # Verify 1-time cloud bootstrap endpoint: auth required, single-use, never leaks HUB_TOKEN in chat text
        try:
            urllib.request.urlopen(urllib.request.Request(
                f"{self.base}/api/peers/{pid}/cloud-bootstrap",
                data=b"{}",
                headers={"Content-Type": "application/json"},
                method="POST",
            ), timeout=5)
            self.fail("Expected 401 without auth")
        except urllib.error.HTTPError as exc:
            self.assertEqual(exc.code, 401)

        boot = self.hub.post_json(f"/api/peers/{pid}/cloud-bootstrap", {"send": True})
        self.assertTrue(boot["ok"])
        self.assertTrue(boot["sent"])
        self.assertNotIn(self.token, boot["prompt"])
        self.assertNotIn("| sh", boot["prompt"])
        self.assertIn("heartbeat", boot["prompt"])
        self.assertIn("SKILL.md", boot["prompt"])
        self.assertIn("skills/peers/SKILL.md", boot["skill_url"])
        self.assertIn("/bootstrap/", boot["install_url"])

        # Public hub skill endpoint serves SKILL.md without auth
        with urllib.request.urlopen(f"{self.base}/skills/peers/SKILL.md", timeout=5) as resp:
            self.assertEqual(resp.status, 200)
            skill_md = resp.read().decode("utf-8")
        self.assertIn("name: peers", skill_md)
        self.assertIn("peers_client.py", skill_md)

        # First fetch returns transparent auditable JSON config (no curl|sh!)
        with urllib.request.urlopen(boot["install_url"], timeout=5) as resp:
            self.assertEqual(resp.status, 200)
            cfg_json = json.loads(resp.read().decode("utf-8"))
        self.assertTrue(cfg_json["ok"])
        self.assertEqual(cfg_json["alias"], "MuseCloud")
        self.assertEqual(cfg_json["broker_auth"], self.token)
        self.assertIn("peers_client.py", cfg_json["client_url"])
        self.assertIn("skills/peers/SKILL.md", cfg_json["skill_url"])

        # Second fetch is rejected with 410 Gone (strictly single-use)
        try:
            urllib.request.urlopen(boot["install_url"], timeout=5)
            self.fail("Expected 410 on second bootstrap fetch")
        except urllib.error.HTTPError as exc:
            self.assertEqual(exc.code, 410)

        # GrokBot multi-agent host creation + PeersClient --host adoption brings children online
        gb = self.hub.post_json("/api/peers", {
            "kind": "service",
            "alias": "GrokBot",
            "role": "grokbot",
            "service_config": {
                "adapter": "web",
                "provider": "grokbot",
                "endpoint": "https://grok.com/product/bot",
                "driver": "auto",
                "sub_agents": ["Sales", "Research"],
            },
        })
        self.assertEqual(gb["kind"], "openbot-host")
        self.assertEqual(gb["status"], "offline")
        self.assertEqual(len(gb["agents"]), 2)
        self.assertEqual(gb["service_config"]["sub_agents"], ["Sales", "Research"])

        # Child peers were automatically created under GrokBot host
        req_p = urllib.request.Request(f"{self.base}/api/peers", headers={"Authorization": f"Bearer {self.token}"})
        all_peers = json.loads(urllib.request.urlopen(req_p, timeout=5).read().decode())["peers"]
        children = [p for p in all_peers if p.get("host_id") == gb["id"]]
        self.assertEqual(len(children), 2)
        self.assertTrue(all(c["status"] == "offline" for c in children))

        # GrokBot cloud client registers with --host --agents -> adopts host & brings children online!
        gb_client = PeersClient(
            self.base, self.token, name="GrokBot",
            state_dir=self.tmp / "grokbot-host-state",
            is_host=True, agents=["Sales", "Research"],
        )
        gb_pid = gb_client.register()
        self.assertEqual(gb_pid, gb["id"])
        all_peers2 = json.loads(urllib.request.urlopen(req_p, timeout=5).read().decode())["peers"]
        children2 = [p for p in all_peers2 if p.get("host_id") == gb["id"]]
        self.assertTrue(all(c["status"] == "online" for c in children2))

        # Persistent server-side group chat rooms: POST / GET / snapshot / PATCH / DELETE
        created = self.hub.post_json("/api/rooms", {
            "id": "grp:testroom1",
            "name": "Dev Squad",
            "members": [children2[0]["id"], children2[1]["id"]],
        })
        self.assertEqual(created["id"], "grp:testroom1")
        self.assertEqual(created["name"], "Dev Squad")
        self.assertEqual(len(created["members"]), 2)

        req_snap = urllib.request.Request(f"{self.base}/api/snapshot", headers={"Authorization": f"Bearer {self.token}"})
        snap_rooms = json.loads(urllib.request.urlopen(req_snap, timeout=5).read().decode())["rooms"]
        self.assertTrue(any(r["id"] == "grp:testroom1" and r["name"] == "Dev Squad" for r in snap_rooms))

        req_patch = urllib.request.Request(
            f"{self.base}/api/rooms/{urllib.parse.quote('grp:testroom1', safe='')}",
            data=json.dumps({"name": "Core Team"}).encode("utf-8"),
            headers={"Authorization": f"Bearer {self.token}", "Content-Type": "application/json"},
            method="PATCH",
        )
        patched = json.loads(urllib.request.urlopen(req_patch, timeout=5).read().decode())
        self.assertEqual(patched["name"], "Core Team")

        req_del = urllib.request.Request(
            f"{self.base}/api/rooms/{urllib.parse.quote('grp:testroom1', safe='')}",
            headers={"Authorization": f"Bearer {self.token}"},
            method="DELETE",
        )
        deleted = json.loads(urllib.request.urlopen(req_del, timeout=5).read().decode())
        self.assertTrue(deleted["ok"])
        req_rooms = urllib.request.Request(f"{self.base}/api/rooms", headers={"Authorization": f"Bearer {self.token}"})
        remaining = json.loads(urllib.request.urlopen(req_rooms, timeout=5).read().decode())["rooms"]
        self.assertFalse(any(r["id"] == "grp:testroom1" for r in remaining))

        # Auto room_id inheritance when a bot/host replies to a human without passing --room
        human = self.hub.post_json("/api/peers", {"alias": "Operator", "role": "human", "summary": "Human"})
        self.hub.post_json("/api/messages", {
            "from_id": human["id"],
            "to_id": children2[0]["id"],
            "room_id": "grp:inherit01",
            "text": "Group ping",
        })
        # Even if the host sends the reply without room_id, the hub inherits grp:inherit01
        self.hub.post_json("/send-message", {
            "from_id": gb["id"],
            "to_id": human["id"],
            "text": "Host reply without --room",
        })
        req_msgs = urllib.request.Request(f"{self.base}/api/messages?limit=10", headers={"Authorization": f"Bearer {self.token}"})
        recent = json.loads(urllib.request.urlopen(req_msgs, timeout=5).read().decode())["messages"]
        inherited = next((m for m in recent if m.get("text") == "Host reply without --room"), None)
        self.assertIsNotNone(inherited)
        self.assertEqual(inherited["room_id"], "grp:inherit01")

        # Bot-to-bot ping-pong loop circuit breaker (duplicate echo suppressed, human never blocked)
        b_a = children2[0]["id"]
        b_b = children2[1]["id"]
        r1 = self.hub.post_json("/send-message", {"from_id": b_a, "to_id": b_b, "text": "You've reached your usage limit."})
        self.assertTrue(r1["ok"])
        r2 = self.hub.post_json("/send-message", {"from_id": b_b, "to_id": b_a, "text": "같은 알림이에요."})
        self.assertTrue(r2["ok"])
        r3 = self.hub.post_json("/send-message", {"from_id": b_a, "to_id": b_b, "text": "You've reached your usage limit."})
        self.assertFalse(r3["ok"])
        self.assertIn("bot_loop_detected", r3.get("error", ""))

        # 1-click peer pause/mute: drains undelivered queue, blocks bot/dashboard sends, skips in fan-out, resumes cleanly
        self.hub.post_json("/api/messages", {"from_id": human["id"], "to_id": b_a, "text": "Queued before mute"})
        req_mute = urllib.request.Request(
            f"{self.base}/api/peers/{b_a}",
            data=json.dumps({"muted": True}).encode("utf-8"),
            headers={"Authorization": f"Bearer {self.token}", "Content-Type": "application/json"},
            method="PATCH",
        )
        muted_peer = json.loads(urllib.request.urlopen(req_mute, timeout=5).read().decode())
        self.assertTrue(muted_peer["muted"])
        self.assertEqual(muted_peer["undelivered_count"], 0)
        # Bot-to-bot send blocked while muted
        blocked = self.hub.post_json("/send-message", {"from_id": b_a, "to_id": b_b, "text": "Should be blocked"})
        self.assertFalse(blocked["ok"])
        self.assertIn("peer_muted", blocked.get("error", ""))
        # Group fan-out skips muted b_a and delivers only to active b_b
        fanout = self.hub.post_json("/api/messages", {"from_id": human["id"], "to_ids": [b_a, b_b], "text": "Active only"})
        self.assertEqual(fanout["count"], 1)
        self.assertEqual(fanout["sent"][0]["to_id"], b_b)
        # Resume peer -> traffic works again
        req_unmute = urllib.request.Request(
            f"{self.base}/api/peers/{b_a}",
            data=json.dumps({"muted": False}).encode("utf-8"),
            headers={"Authorization": f"Bearer {self.token}", "Content-Type": "application/json"},
            method="PATCH",
        )
        resumed_peer = json.loads(urllib.request.urlopen(req_unmute, timeout=5).read().decode())
        self.assertFalse(resumed_peer["muted"])
        resumed_send = self.hub.post_json("/send-message", {"from_id": b_a, "to_id": b_b, "text": "Back online"})
        self.assertTrue(resumed_send["ok"])

        # Localized / Korean agent names exposed in /list-peers (display_name, agent_name, summary) & addressable directly in /send-message
        ob_host = self.hub.post_json("/register", {
            "logical_name": "OpenBot-Desk",
            "pid": 2020,
            "cwd": "/tmp",
            "kind": "openbot-host",
            "agents": [
                {"id": "agent-uuid-1", "name": "리서처"},
                {"id": "agent-uuid-2", "name": "도우미"},
            ],
        })
        hunter = self.hub.post_json("/api/peers", {
            "kind": "openbot",
            "alias": "OpenBot-Desk-agent-uuid-1",
            "host_id": ob_host["id"],
            "agent_id": "agent-uuid-1",
        })
        self.assertIn("리서처", hunter["summary"])
        listed = self.hub.post_json("/list-peers", {})
        h_entry = next(p for p in listed if p["id"] == hunter["id"])
        self.assertEqual(h_entry["agent_name"], "리서처")
        self.assertEqual(h_entry["display_name"], "리서처")
        self.assertEqual(h_entry["host_alias"], "OpenBot-Desk")
        # Direct Korean-name addressing in /send-message resolves to hunter's peer ID
        ko_send = self.hub.post_json("/send-message", {"from_id": b_a, "to_id": "리서처", "text": "리서처에게 직접 전송"})
        self.assertTrue(ko_send["ok"])
        self.assertEqual(ko_send["to_id"], hunter["id"])
        # Polling reply from hunter includes from_display_name='리서처' & from_host_alias='OpenBot-Desk'
        self.hub.post_json("/send-message", {"from_id": hunter["id"], "to_id": b_a, "text": "리서처 답변입니다"})
        polled = self.hub.post_json("/poll-messages", {"id": gb["id"]})["messages"]
        from_hunter = next((m for m in polled if m.get("from_id") == hunter["id"]), None)
        self.assertIsNotNone(from_hunter)
        self.assertEqual(from_hunter["from_display_name"], "리서처")
        self.assertEqual(from_hunter["from_host_alias"], "OpenBot-Desk")
        import grokbot_bridge
        gbd = grokbot_bridge.GrokBotBridgeDaemon(hub=None, cdp=None)  # type: ignore[arg-type]
        formatted_bot = gbd._format_prompt(from_hunter)
        self.assertTrue(formatted_bot.startswith("[발신: 리서처 · OpenBot-Desk (ID: "))
        formatted_human = gbd._format_prompt({"from_id": human["id"], "from_role": "human", "from_display_name": "Operator", "room_id": "direct:x", "text": "안녕"})
        self.assertEqual(formatted_human, "안녕")

        # User-edited alias on a child agent peer takes precedence over host-reported agent_name
        # and survives subsequent host heartbeats.
        sub_peer = self.hub.post_json("/api/peers", {
            "kind": "openbot",
            "alias": "OpenBot-Desk-agent-uuid-2",
            "host_id": ob_host["id"],
            "agent_id": "agent-uuid-2",
        })
        req_patch = urllib.request.Request(
            f"{self.base}/api/peers/{sub_peer['id']}",
            data=json.dumps({"alias": "도우미-커스텀"}).encode("utf-8"),
            headers={"Authorization": f"Bearer {self.token}", "Content-Type": "application/json"},
            method="PATCH",
        )
        patched_sub = json.loads(urllib.request.urlopen(req_patch, timeout=5).read().decode())
        self.assertEqual(patched_sub["alias"], "도우미-커스텀")
        self.assertEqual(patched_sub["display_name"], "도우미-커스텀")
        self.assertTrue(patched_sub["alias_custom"])
        # Host heartbeat re-reporting original agent name must not revert custom alias display_name
        self.hub.post_json("/heartbeat", {
            "id": ob_host["id"],
            "agents": [
                {"id": "agent-uuid-1", "name": "리서처"},
                {"id": "agent-uuid-2", "name": "도우미"},
            ],
        })
        listed_after_hb = self.hub.post_json("/list-peers", {})
        sub_listed = next(p for p in listed_after_hb if p["id"] == sub_peer["id"])
        self.assertEqual(sub_listed["display_name"], "도우미-커스텀")
        self.assertTrue(sub_listed["alias_custom"])
        req_state = urllib.request.Request(f"{self.base}/api/snapshot", headers={"Authorization": f"Bearer {self.token}"})
        state_after_hb = json.loads(urllib.request.urlopen(req_state, timeout=5).read().decode())
        sub_dash = next(p for p in state_after_hb["peers"] if p["id"] == sub_peer["id"])
        self.assertEqual(sub_dash["display_name"], "도우미-커스텀")
        self.assertTrue(sub_dash["alias_custom"])

        # Room-scoped history via GET /api/messages?room_id=... survives >100 newer messages in other rooms
        self.hub.post_json("/api/messages", {
            "from_id": human["id"],
            "to_id": b_a,
            "room_id": "grp:historytest",
            "text": "오래된 단톡방 첫 메시지",
        })
        self.hub.post_json("/api/messages", {
            "from_id": b_a,
            "to_id": human["id"],
            "room_id": "grp:historytest",
            "text": "오래된 단톡방 첫 답장",
        })
        # Push 105 newer 1:1 messages in another room so snapshot.recent_messages (limit 100) drops the group room
        for i in range(105):
            self.hub.post_json("/api/messages", {
                "from_id": human["id"],
                "to_id": b_b,
                "room_id": f"direct:{b_b}",
                "text": f"1:1 noise {i}",
            })
        snap_req = urllib.request.Request(f"{self.base}/api/snapshot", headers={"Authorization": f"Bearer {self.token}"})
        snap_data = json.loads(urllib.request.urlopen(snap_req, timeout=5).read().decode())
        self.assertEqual(len([m for m in snap_data["recent_messages"] if m.get("room_id") == "grp:historytest"]), 0)
        grp_req = urllib.request.Request(
            f"{self.base}/api/messages?room_id=grp:historytest&limit=500",
            headers={"Authorization": f"Bearer {self.token}"},
        )
        grp_data = json.loads(urllib.request.urlopen(grp_req, timeout=5).read().decode())
        grp_texts = [m["text"] for m in grp_data["messages"]]
        self.assertIn("오래된 단톡방 첫 메시지", grp_texts)
        self.assertIn("오래된 단톡방 첫 답장", grp_texts)
        direct_req = urllib.request.Request(
            f"{self.base}/api/messages?room_id=direct:{b_b}&limit=50",
            headers={"Authorization": f"Bearer {self.token}"},
        )
        page1 = json.loads(urllib.request.urlopen(direct_req, timeout=5).read().decode())
        self.assertEqual(len(page1["messages"]), 50)
        self.assertTrue(page1["has_more"])
        self.assertIsNotNone(page1["next_before_id"])

        page2_req = urllib.request.Request(
            f"{self.base}/api/messages?room_id=direct:{b_b}&limit=50&before_id={page1['next_before_id']}",
            headers={"Authorization": f"Bearer {self.token}"},
        )
        page2 = json.loads(urllib.request.urlopen(page2_req, timeout=5).read().decode())
        self.assertEqual(len(page2["messages"]), 50)
        self.assertTrue(page2["has_more"])
        # Zero overlap between pages and strictly decreasing IDs
        ids1 = {m["id"] for m in page1["messages"]}
        ids2 = {m["id"] for m in page2["messages"]}
        self.assertEqual(ids1 & ids2, set())
        self.assertLess(max(ids2), min(ids1))

        page3_req = urllib.request.Request(
            f"{self.base}/api/messages?room_id=direct:{b_b}&limit=50&before_id={page2['next_before_id']}",
            headers={"Authorization": f"Bearer {self.token}"},
        )
        page3 = json.loads(urllib.request.urlopen(page3_req, timeout=5).read().decode())
        self.assertGreaterEqual(len(page3["messages"]), 5)
        self.assertFalse(page3["has_more"])

        # Task Board: auto-registration skips trivial chat, merges group fan-out into 1 card,
        # auto-advances queued -> in_progress (delivery/activity/replies) and NEVER auto-flips to
        # review/done: completion is human-owned through an explicit PATCH /api/tasks/:id.
        # Clear any earlier auto-tasks first for clean assertions
        t_init = json.loads(urllib.request.urlopen(
            urllib.request.Request(f"{self.base}/api/tasks", headers={"Authorization": f"Bearer {self.token}"}),
            timeout=5,
        ).read().decode())
        for old_t in t_init["tasks"]:
            urllib.request.urlopen(urllib.request.Request(
                f"{self.base}/api/tasks/{old_t['id']}",
                headers={"Authorization": f"Bearer {self.token}"},
                method="DELETE",
            ), timeout=5)

        # Normal chat message does NOT auto-create a task by default (explicit trigger mode)
        self.hub.post_json("/api/messages", {"from_id": human["id"], "to_id": b_a, "room_id": f"direct:{b_a}", "text": "그냥 일반적인 질문이에요"})
        t_after_normal = json.loads(urllib.request.urlopen(
            urllib.request.Request(f"{self.base}/api/tasks", headers={"Authorization": f"Bearer {self.token}"}),
            timeout=5,
        ).read().decode())
        self.assertEqual(len(t_after_normal["tasks"]), 0)
        self.assertFalse(t_after_normal["auto_task_enabled"])

        # Explicit trigger (/일 ...) on group fan-out to 2 bots creates ONE unified task card with stripped title
        grp_sent = self.hub.post_json("/api/messages", {
            "from_id": human["id"],
            "to_ids": [b_a, b_b],
            "room_id": "grp:taskroom",
            "text": "/일 이번 주 배포 일정 점검하고 보고해줘",
        })
        t_after_fanout = json.loads(urllib.request.urlopen(
            urllib.request.Request(f"{self.base}/api/tasks", headers={"Authorization": f"Bearer {self.token}"}),
            timeout=5,
        ).read().decode())
        self.assertEqual(len(t_after_fanout["tasks"]), 1)
        tk = t_after_fanout["tasks"][0]
        self.assertEqual(tk["title"], "이번 주 배포 일정 점검하고 보고해줘")
        self.assertEqual(tk["status"], "queued")
        self.assertEqual(set(tk["assignees"]), {b_a, b_b})
        self.assertFalse(tk["auto_created"])

        # Bot polls message -> transitions queued -> in_progress
        self.hub.post_json("/mark-message-delivered", {"id": grp_sent["sent"][0]["id"]})
        # First bot replies -> stays in_progress (1/2 replied)
        self.hub.post_json("/send-message", {"from_id": b_a, "to_id": human["id"], "room_id": "grp:taskroom", "text": "1차 점검 완료했습니다."})
        t_mid = json.loads(urllib.request.urlopen(
            urllib.request.Request(f"{self.base}/api/tasks", headers={"Authorization": f"Bearer {self.token}"}),
            timeout=5,
        ).read().decode())["tasks"][0]
        self.assertEqual(t_mid["status"], "in_progress")
        self.assertEqual(t_mid["responded"], [b_a])

        # Second bot replies -> all 2/2 replied, but the task STAYS in_progress (human-owned completion)
        self.hub.post_json("/send-message", {"from_id": b_b, "to_id": human["id"], "room_id": "grp:taskroom", "text": "2차 점검도 완료!"})
        t_rev = json.loads(urllib.request.urlopen(
            urllib.request.Request(f"{self.base}/api/tasks", headers={"Authorization": f"Bearer {self.token}"}),
            timeout=5,
        ).read().decode())["tasks"][0]
        self.assertEqual(t_rev["status"], "in_progress")
        self.assertEqual(set(t_rev["responded"]), {b_a, b_b})
        self.assertIn("2차 점검도 완료", t_rev["latest_update"])
        self.assertIsNone(t_rev["completed_at"])
        self.assertEqual(t_rev["updates"][-1]["kind"], "reply")

        # Bot CLI /create-task and /update-task endpoints work directly
        cli_created = self.hub.post_json("/create-task", {
            "from_id": b_a,
            "title": "화요일 게시 예약",
            "assignees": [b_a],
            "status": "in_progress",
            "latest_update": "루틴 등록 완료",
        })
        cli_tid = cli_created["task"]["id"]
        # Interim progress reply keeps task in_progress (does NOT prematurely jump to review) and appends to updates timeline
        self.hub.post_json("/send-message", {"from_id": b_a, "to_id": human["id"], "room_id": f"direct:{b_a}", "text": "먼저 확인할게요. 답변 오면 바로 알려드릴게요."})
        t_interim = next(t for t in json.loads(urllib.request.urlopen(
            urllib.request.Request(f"{self.base}/api/tasks", headers={"Authorization": f"Bearer {self.token}"}),
            timeout=5,
        ).read().decode())["tasks"] if t["id"] == cli_tid)
        self.assertEqual(t_interim["status"], "in_progress")
        self.assertGreaterEqual(len(t_interim["updates"]), 2)

        # Final completion reply keeps the task in_progress and accumulates the timeline
        self.hub.post_json("/send-message", {"from_id": b_a, "to_id": human["id"], "room_id": f"direct:{b_a}", "text": "최종 게시 완료했습니다!"})
        t_review = next(t for t in json.loads(urllib.request.urlopen(
            urllib.request.Request(f"{self.base}/api/tasks", headers={"Authorization": f"Bearer {self.token}"}),
            timeout=5,
        ).read().decode())["tasks"] if t["id"] == cli_tid)
        self.assertEqual(t_review["status"], "in_progress")
        self.assertIsNone(t_review["completed_at"])
        self.assertIn("최종 게시 완료했습니다", t_review["latest_update"])
        self.assertGreaterEqual(len(t_review["updates"]), 3)

        # Explicit human PATCH still owns review/done transitions
        def patch_task(payload: dict[str, Any]) -> dict[str, Any]:
            patch_req = urllib.request.Request(
                f"{self.base}/api/tasks/{cli_tid}",
                data=json.dumps(payload).encode("utf-8"),
                headers={"Authorization": f"Bearer {self.token}", "Content-Type": "application/json"},
                method="PATCH",
            )
            return json.loads(urllib.request.urlopen(patch_req, timeout=5).read().decode())

        p_review = patch_task({"status": "review", "by": human["id"]})
        self.assertEqual(p_review["status"], "review")
        p_done = patch_task({"status": "done", "by": human["id"]})
        self.assertEqual(p_done["status"], "done")
        self.assertIsNotNone(p_done["completed_at"])
        # Explicitly reopen so the follow-up + explicit done assertions below stay meaningful
        p_reopen = patch_task({"status": "in_progress", "by": human["id"]})
        self.assertEqual(p_reopen["status"], "in_progress")
        self.assertIsNone(p_reopen["completed_at"])

        # Follow-up from board flips back to in_progress and appends followup log
        fu_res = self.hub.post_json(f"/api/tasks/{cli_tid}/followup", {"from_id": human["id"], "text": "링크도 같이 정리해줘"})
        self.assertTrue(fu_res["ok"])
        self.assertEqual(fu_res["task"]["status"], "in_progress")
        self.assertEqual(fu_res["task"]["updates"][-1]["kind"], "followup")

        cli_upd = self.hub.post_json("/update-task", {"id": cli_tid, "status": "done", "latest_update": "링크 정리까지 게시 완료"})
        self.assertEqual(cli_upd["task"]["status"], "done")
        self.assertEqual(cli_upd["task"]["latest_update"], "링크 정리까지 게시 완료")

        # Remote Streamable HTTP MCP endpoint (/mcp?peer=<id>): auth, initialize, tools/list, tools/call
        with self.assertRaises(urllib.error.HTTPError) as unauth:
            urllib.request.urlopen(urllib.request.Request(
                f"{self.base}/mcp",
                data=json.dumps({"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {}}).encode(),
                headers={"Content-Type": "application/json"},
                method="POST",
            ), timeout=5)
        self.assertEqual(unauth.exception.code, 401)

        def mcp_call(peer_id: str, payload: dict[str, Any]):
            req = urllib.request.Request(
                f"{self.base}/mcp?peer={urllib.parse.quote(peer_id)}",
                data=json.dumps(payload).encode(),
                headers={"Authorization": f"Bearer {self.token}", "Content-Type": "application/json"},
                method="POST",
            )
            with urllib.request.urlopen(req, timeout=5) as resp:
                raw = resp.read().decode()
                return resp.status, dict(resp.headers), (json.loads(raw) if raw.strip() else None)

        st_init, hdrs_init, res_init = mcp_call(b_a, {"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2025-03-26"}})
        self.assertEqual(st_init, 200)
        self.assertEqual(res_init["result"]["serverInfo"]["name"], "peers-bridge")
        self.assertTrue(any(k.lower() == "mcp-session-id" for k in hdrs_init))

        st_notif, _, _ = mcp_call(b_a, {"jsonrpc": "2.0", "method": "notifications/initialized"})
        self.assertEqual(st_notif, 202)

        _, _, res_tools = mcp_call(b_a, {"jsonrpc": "2.0", "id": 2, "method": "tools/list", "params": {}})
        tool_names = {t["name"] for t in res_tools["result"]["tools"]}
        self.assertEqual(tool_names, {"list_peers", "send_message", "notify_human", "request_approval", "check_inbox", "reply_message", "list_tasks", "create_task", "update_task", "list_rooms", "create_room"})

        # Call list_peers & send_message to Korean name "리서처" via MCP, then check_inbox & reply_message as hunter
        _, _, res_lp = mcp_call(b_a, {"jsonrpc": "2.0", "id": 3, "method": "tools/call", "params": {"name": "list_peers", "arguments": {}}})
        lp_data = json.loads(res_lp["result"]["content"][0]["text"])
        self.assertTrue(any(p["display_name"] == "리서처" for p in lp_data["peers"]))

        _, _, res_send = mcp_call(b_a, {"jsonrpc": "2.0", "id": 4, "method": "tools/call", "params": {"name": "send_message", "arguments": {"to": "리서처", "text": "MCP로 인사합니다"}}})
        self.assertFalse(res_send["result"]["isError"])
        send_data = json.loads(res_send["result"]["content"][0]["text"])
        self.assertTrue(send_data["ok"])
        self.assertEqual(send_data["to_id"], hunter["id"])

        _, _, res_inb = mcp_call(hunter["id"], {"jsonrpc": "2.0", "id": 5, "method": "tools/call", "params": {"name": "check_inbox", "arguments": {}}})
        inb_msgs = json.loads(res_inb["result"]["content"][0]["text"])["messages"]
        mcp_msg = next(m for m in inb_msgs if m["text"] == "MCP로 인사합니다")
        _, _, res_rep = mcp_call(hunter["id"], {"jsonrpc": "2.0", "id": 6, "method": "tools/call", "params": {"name": "reply_message", "arguments": {"message_id": mcp_msg["id"], "text": "MCP 답장 완료"}}})
        self.assertFalse(res_rep["result"]["isError"])

        # Task Board via MCP create_task + update_task + list_tasks
        _, _, res_ct = mcp_call(b_a, {"jsonrpc": "2.0", "id": 7, "method": "tools/call", "params": {"name": "create_task", "arguments": {"title": "MCP 자동 업무", "assignees": ["리서처"], "latest_update": "시작함"}}})
        mcp_tid = json.loads(res_ct["result"]["content"][0]["text"])["task"]["id"]
        _, _, res_ut = mcp_call(hunter["id"], {"jsonrpc": "2.0", "id": 8, "method": "tools/call", "params": {"name": "update_task", "arguments": {"task_id": mcp_tid, "status": "done", "latest_update": "MCP로 완료 보고"}}})
        ut_data = json.loads(res_ut["result"]["content"][0]["text"])
        self.assertEqual(ut_data["task"]["status"], "done")
        self.assertEqual(len(ut_data["task"]["updates"]), 2)

        # Korean peer alias + adapter='mcp' + delete -> trash archive -> 1-click restore with original ID
        ko_pickle = self.hub.post_json("/api/peers", {
            "kind": "service",
            "alias": "피클",
            "role": "pickle",
            "summary": "피클 MCP",
            "service_config": {"adapter": "mcp", "provider": "pickle"},
        })
        self.assertEqual(ko_pickle["alias"], "피클")
        ko_pid = ko_pickle["id"]
        urllib.request.urlopen(urllib.request.Request(
            f"{self.base}/api/peers/{ko_pid}?force=1",
            headers={"Authorization": f"Bearer {self.token}"},
            method="DELETE",
        ), timeout=5)
        del_list = json.loads(urllib.request.urlopen(urllib.request.Request(
            f"{self.base}/api/peers/deleted",
            headers={"Authorization": f"Bearer {self.token}"},
        ), timeout=5).read().decode())["deleted_peers"]
        self.assertTrue(any(d["id"] == ko_pid and d["alias"] == "피클" for d in del_list))
        restored = self.hub.post_json(f"/api/peers/deleted/{ko_pid}/restore", {})
        self.assertEqual(restored["id"], ko_pid)
        self.assertEqual(restored["alias"], "피클")

        # Public PWA manifest + PNG/SVG icons + HEAD health probe endpoints work without auth
        manifest = json.loads(urllib.request.urlopen(f"{self.base}/manifest.webmanifest", timeout=5).read().decode())
        self.assertEqual(manifest["start_url"], "/dashboard")
        self.assertEqual(manifest["display"], "standalone")
        self.assertEqual(manifest["id"], "/dashboard")
        icon_srcs = [ic["src"] for ic in manifest.get("icons", [])]
        for expected_png in ("/icon-192.png", "/icon-512.png", "/icon-maskable-512.png"):
            self.assertIn(expected_png, icon_srcs)
        for png_path in ("/apple-touch-icon.png", "/icon-192.png", "/icon-512.png", "/icon-maskable-512.png"):
            with urllib.request.urlopen(f"{self.base}{png_path}", timeout=5) as png_resp:
                self.assertEqual(png_resp.status, 200)
                self.assertEqual(png_resp.headers.get("Content-Type"), "image/png")
                self.assertTrue(png_resp.read(8).startswith(b"\x89PNG\r\n\x1a\n"))
        icon_svg = urllib.request.urlopen(f"{self.base}/icon.svg", timeout=5).read().decode()
        self.assertIn("<svg", icon_svg)
        with urllib.request.urlopen(urllib.request.Request(f"{self.base}/health", method="HEAD"), timeout=5) as head_health:
            self.assertEqual(head_health.status, 200)
        with urllib.request.urlopen(urllib.request.Request(f"{self.base}/icon.svg", method="HEAD"), timeout=5) as head_icon:
            self.assertEqual(head_icon.status, 200)
        dash_html = urllib.request.urlopen(f"{self.base}/dashboard", timeout=5).read().decode()
        self.assertIn('href="/manifest.webmanifest"', dash_html)
        self.assertIn('href="/apple-touch-icon.png"', dash_html)
        self.assertIn('viewport-fit=cover', dash_html)
        self.assertIn('id="pushToggle"', dash_html)
        self.assertIn('id="pwaFilePreviewDialog"', dash_html)
        self.assertIn('id="offlineBanner"', dash_html)
        self.assertIn('setAppBadge', dash_html)

        # Service Worker (/sw.js) GET + HEAD + Service-Worker-Allowed header
        with urllib.request.urlopen(f"{self.base}/sw.js", timeout=5) as sw_resp:
            self.assertEqual(sw_resp.status, 200)
            self.assertEqual(sw_resp.headers.get("Service-Worker-Allowed"), "/")
            sw_body = sw_resp.read().decode()
            self.assertIn("showNotification", sw_body)
            self.assertIn("SHELL_CACHE", sw_body)
            self.assertIn("/icon-192.png", sw_body)
            self.assertIn("setAppBadge", sw_body)
            self.assertIn("pushsubscriptionchange", sw_body)
        with urllib.request.urlopen(urllib.request.Request(f"{self.base}/sw.js", method="HEAD"), timeout=5) as sw_head:
            self.assertEqual(sw_head.status, 200)

        # Web Push E2E: VAPID key generation, subscribe, encrypted test push, bot->human auto-push, 410 pruning
        import base64
        pub_info = json.loads(urllib.request.urlopen(
            urllib.request.Request(f"{self.base}/api/push/public-key", headers={"Authorization": f"Bearer {self.token}"}),
            timeout=5,
        ).read().decode())
        vapid_pub = pub_info["publicKey"]
        pad = "=" * ((4 - len(vapid_pub) % 4) % 4)
        vapid_raw = base64.urlsafe_b64decode(vapid_pub + pad)
        self.assertEqual(len(vapid_raw), 65)
        self.assertEqual(vapid_raw[0], 0x04)

        push_received: list[dict[str, Any]] = []
        push_status = {"code": 201}

        class MockPushHandler(http.server.BaseHTTPRequestHandler):
            def log_message(self, format: str, *args: Any) -> None:
                pass

            def do_POST(self) -> None:
                length = int(self.headers.get("Content-Length", "0"))
                body = self.rfile.read(length)
                push_received.append({
                    "auth": self.headers.get("Authorization", ""),
                    "encoding": self.headers.get("Content-Encoding", ""),
                    "body_len": len(body),
                })
                self.send_response(push_status["code"])
                self.end_headers()

        push_srv, push_url = self._start_mock_server(MockPushHandler)
        try:
            # Valid uncompressed NIST P-256 generator point G (65 bytes) + 16-byte auth secret
            p256_g = bytes.fromhex(
                "04"
                "6b17d1f2e12c4247f8bce6e563a440f277037d812deb33a0f4a13945d898c296"
                "4fe342e2fe1a7f9b8ee7eb4a7c0f9e162bce33576b315ececbb6406837bf51f5"
            )
            p256dh_b64 = base64.urlsafe_b64encode(p256_g).decode().rstrip("=")
            auth_b64 = base64.urlsafe_b64encode(b"0123456789abcdef").decode().rstrip("=")

            sub_res = self.hub.post_json("/api/push/subscribe", {
                "subscription": {
                    "endpoint": f"{push_url}/push/dev1",
                    "keys": {"p256dh": p256dh_b64, "auth": auth_b64},
                },
                "label": "TestPhone",
            })
            self.assertEqual(sub_res["count"], 1)

            test_push = self.hub.post_json("/api/push/test", {"title": "Test", "body": "Hello PWA"})
            self.assertEqual(test_push["sent"], 1)
            self.assertEqual(len(push_received), 1)
            self.assertEqual(push_received[0]["encoding"], "aes128gcm")
            self.assertTrue(push_received[0]["auth"].startswith("vapid t="))
            self.assertIn(f", k={vapid_pub}", push_received[0]["auth"])
            self.assertGreater(push_received[0]["body_len"], 86)

            # Bot -> Human message automatically triggers encrypted background push
            self.hub.post_json("/send-message", {"from_id": b_a, "to_id": human["id"], "text": "백그라운드 푸시 확인!"})
            deadline = time.time() + 3.0
            while len(push_received) < 2 and time.time() < deadline:
                time.sleep(0.05)
            self.assertGreaterEqual(len(push_received), 2)

            # 410 Gone prunes expired subscription cleanly
            push_status["code"] = 410
            pruned_res = self.hub.post_json("/api/push/test", {"title": "Prune", "body": "Gone"})
            self.assertEqual(pruned_res["pruned"], 1)
            after_pub = json.loads(urllib.request.urlopen(
                urllib.request.Request(f"{self.base}/api/push/public-key", headers={"Authorization": f"Bearer {self.token}"}),
                timeout=5,
            ).read().decode())
            self.assertEqual(after_pub["count"], 0)
        finally:
            push_srv.shutdown()
            push_srv.server_close()

    def test_wake_on_message_hook_inheritance_and_cooldown_retry(self) -> None:
        from datetime import datetime, timedelta, timezone

        wake_calls: list[dict[str, Any]] = []
        wake_mode = {"status": 200, "body": "ok"}

        class MockWakeHandler(http.server.BaseHTTPRequestHandler):
            def log_message(self, *_args: Any) -> None:
                pass

            def do_POST(self) -> None:
                length = int(self.headers.get("Content-Length", "0"))
                body = json.loads(self.rfile.read(length).decode("utf-8"))
                wake_calls.append(body)
                out = wake_mode["body"].encode("utf-8")
                self.send_response(wake_mode["status"])
                self.send_header("Content-Type", "text/plain; charset=utf-8")
                self.send_header("Content-Length", str(len(out)))
                self.end_headers()
                self.wfile.write(out)

        httpd, wake_url = self._start_mock_server(MockWakeHandler)
        try:
            human = self.hub.post_json("/api/peers", {"alias": "CEO", "role": "human"})
            # Create offline multi-agent host + offline child peer
            host = self.hub.post_json("/api/peers", {
                "kind": "service",
                "alias": "SleepyBox",
                "role": "grokbot",
                "service_config": {
                    "adapter": "web",
                    "provider": "grokbot",
                    "endpoint": "https://grok.com/product/bot",
                    "driver": "auto",
                    "sub_agents": ["Rep"],
                },
            })
            self.assertEqual(host["status"], "offline")
            req_p = urllib.request.Request(f"{self.base}/api/peers", headers={"Authorization": f"Bearer {self.token}"})
            all_peers = json.loads(urllib.request.urlopen(req_p, timeout=5).read().decode())["peers"]
            child = next(p for p in all_peers if p.get("host_id") == host["id"])
            self.assertEqual(child["status"], "offline")

            # 1) Configure HTTP wake hook on host via PUT; verify secret target is never leaked on GET
            secret_wake_url = f"{wake_url}/wake?secret=never-leak-token"
            put_req = urllib.request.Request(
                f"{self.base}/api/peers/{host['id']}/wake",
                data=json.dumps({"kind": "http", "target": secret_wake_url}).encode("utf-8"),
                headers={"Authorization": f"Bearer {self.token}", "Content-Type": "application/json"},
                method="PUT",
            )
            saved = json.loads(urllib.request.urlopen(put_req, timeout=5).read().decode())
            self.assertTrue(saved["configured"])
            self.assertTrue(saved["has_target"])
            self.assertNotIn("never-leak-token", json.dumps(saved))

            # Child inherits wake hook metadata cleanly
            get_child = urllib.request.Request(
                f"{self.base}/api/peers/{child['id']}/wake",
                headers={"Authorization": f"Bearer {self.token}"},
            )
            child_hook = json.loads(urllib.request.urlopen(get_child, timeout=5).read().decode())
            self.assertTrue(child_hook["configured"])
            self.assertEqual(child_hook["inherited_from"], host["id"])
            self.assertNotIn("never-leak-token", json.dumps(child_hook))

            # 2) Sending a human message to offline child automatically wakes the host
            self.hub.post_json("/api/messages", {
                "from_id": human["id"],
                "to_id": child["id"],
                "room_id": f"direct:{child['id']}",
                "text": "일어나서 작업해줘",
            })
            deadline = time.time() + 4.0
            while len(wake_calls) < 1 and time.time() < deadline:
                time.sleep(0.05)
            self.assertEqual(len(wake_calls), 1)
            self.assertEqual(wake_calls[0]["peer_id"], host["id"])

            # Wait briefly for broker to record last_status == 'ok'
            deadline = time.time() + 3.0
            hook_ok = {}
            while time.time() < deadline:
                get_host = urllib.request.Request(
                    f"{self.base}/api/peers/{host['id']}/wake",
                    headers={"Authorization": f"Bearer {self.token}"},
                )
                hook_ok = json.loads(urllib.request.urlopen(get_host, timeout=5).read().decode())
                if hook_ok.get("last_status") == "ok":
                    break
                time.sleep(0.05)
            self.assertEqual(hook_ok.get("last_status"), "ok")

            # 3) Cooldown parsing + automatic notice without hammering wake during cooldown
            future_iso = (datetime.now(timezone.utc) + timedelta(minutes=30)).replace(microsecond=0).isoformat().replace("+00:00", "Z")
            wake_mode["status"] = 503
            wake_mode["body"] = f"administratively prohibited: free plan cooling down; it can wake again at {future_iso}"
            cd_res = self.hub.post_json(f"/api/peers/{host['id']}/wake", {})
            self.assertFalse(cd_res["ok"])
            self.assertEqual(cd_res["status"], "cooldown")
            self.assertTrue((cd_res.get("cooldown_until") or "").startswith(future_iso[:19]))
            calls_after_cd = len(wake_calls)

            # Sending 2 messages during cooldown does NOT re-call wake endpoint and posts 1 deduped Korean notice
            for idx in range(2):
                self.hub.post_json("/api/messages", {
                    "from_id": human["id"],
                    "to_id": child["id"],
                    "room_id": f"direct:{child['id']}",
                    "text": f"쿨다운 중 메시지 {idx}",
                })
            time.sleep(0.25)
            self.assertEqual(len(wake_calls), calls_after_cd)

            req_msgs = urllib.request.Request(
                f"{self.base}/api/messages?room_id={urllib.parse.quote('direct:' + child['id'], safe='')}",
                headers={"Authorization": f"Bearer {self.token}"},
            )
            room_msgs = json.loads(urllib.request.urlopen(req_msgs, timeout=5).read().decode())["messages"]
            notices = [m for m in room_msgs if "쿨다운 중입니다" in (m.get("text") or "")]
            self.assertEqual(len(notices), 1)
            self.assertEqual(notices[0]["from_id"], child["id"])

            # 4) DELETE removes wake hook cleanly
            del_req = urllib.request.Request(
                f"{self.base}/api/peers/{host['id']}/wake",
                headers={"Authorization": f"Bearer {self.token}"},
                method="DELETE",
            )
            del_res = json.loads(urllib.request.urlopen(del_req, timeout=5).read().decode())
            self.assertTrue(del_res["ok"])
            get_after = urllib.request.Request(
                f"{self.base}/api/peers/{host['id']}/wake",
                headers={"Authorization": f"Bearer {self.token}"},
            )
            after_hook = json.loads(urllib.request.urlopen(get_after, timeout=5).read().decode())
            self.assertFalse(after_hook["configured"])
        finally:
            httpd.shutdown()
            httpd.server_close()

    def test_version_api_cache_fail_open_and_self_update_guard(self) -> None:
        release_calls = {"count": 0}
        release_state = {
            "status": 200,
            "payload": {
                "tag_name": "v0.3.0",
                "html_url": "https://github.com/insightflo/peers-bridge/releases/tag/v0.3.0",
                "published_at": "2026-12-05T12:00:00Z",
                "body": "App & server sync release",
                "assets": [
                    {
                        "name": "peers-bridge-android.apk",
                        "browser_download_url": "https://github.com/insightflo/peers-bridge/releases/download/v0.3.0/peers-bridge-android.apk",
                    }
                ],
            },
        }

        class MockGitHubHandler(http.server.BaseHTTPRequestHandler):
            def log_message(self, *_args: Any) -> None:
                pass

            def do_GET(self) -> None:
                release_calls["count"] += 1
                self.send_response(release_state["status"])
                self.send_header("Content-Type", "application/json")
                out = json.dumps(release_state["payload"]).encode("utf-8")
                self.send_header("Content-Length", str(len(out)))
                self.end_headers()
                self.wfile.write(out)

        gh_srv, gh_url = self._start_mock_server(MockGitHubHandler)
        port2 = _free_port()
        base2 = f"http://127.0.0.1:{port2}"
        env2 = os.environ.copy()
        env2["CLAUDE_PEERS_HUB_TOKEN"] = self.token
        env2["CLAUDE_PEERS_PORT"] = str(port2)
        env2["CLAUDE_PEERS_DB"] = str(self.tmp / "peers-ver.db")
        env2["CLAUDE_PEERS_ATTACHMENT_DIR"] = str(self.tmp / "att-ver")
        env2["CLAUDE_PEERS_VERSION"] = "0.2.0"
        env2["CLAUDE_PEERS_RELEASES_API_URL"] = f"{gh_url}/releases/latest"
        env2.pop("CLAUDE_PEERS_ALLOW_SELF_UPDATE", None)
        broker2 = subprocess.Popen(
            ["bun", str(BROKER_PATH)],
            cwd=str(REPO_ROOT),
            env=env2,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
        )
        try:
            for _ in range(40):
                try:
                    with urllib.request.urlopen(f"{base2}/health", timeout=2) as resp:
                        h = json.loads(resp.read().decode())
                        if h.get("status") == "ok":
                            self.assertEqual(h.get("version"), "0.2.0")
                            break
                except Exception:
                    time.sleep(0.1)
            else:
                self.fail("Version test broker failed to start")

            # 1) Outdated server (0.2.0) & outdated app (0.1.5) vs latest 0.3.0 -> both true + mismatch true
            req1 = urllib.request.Request(
                f"{base2}/api/version?app_version=0.1.5",
                headers={"Authorization": f"Bearer {self.token}"},
            )
            v1 = json.loads(urllib.request.urlopen(req1, timeout=5).read().decode())
            self.assertEqual(v1["server_version"], "0.2.0")
            self.assertEqual(v1["app_version"], "0.1.5")
            self.assertEqual(v1["latest_release"]["version"], "0.3.0")
            self.assertTrue(v1["latest_release"]["apk_url"].endswith("peers-bridge-android.apk"))
            self.assertTrue(v1["server_update_available"])
            self.assertTrue(v1["app_update_available"])
            self.assertFalse(v1["version_mismatch"])
            self.assertTrue(v1["update_available"])
            self.assertFalse(v1["self_update_enabled"])
            self.assertEqual(release_calls["count"], 1)

            # 2) Second call uses 6h cache (no extra GitHub hit); matching app_version=0.3.0 has app_update_available=False
            #    and never reports a mismatch against server_version=0.2.0.
            req2 = urllib.request.Request(
                f"{base2}/api/version?app_version=0.3.0",
                headers={"Authorization": f"Bearer {self.token}"},
            )
            v2 = json.loads(urllib.request.urlopen(req2, timeout=5).read().decode())
            self.assertEqual(release_calls["count"], 1)
            self.assertFalse(v2["app_update_available"])
            self.assertFalse(v2["version_mismatch"])
            self.assertTrue(v2["server_update_available"])

            # 3) refresh=1 bypasses cache; app newer than server (0.5.0 vs 0.2.0) with latest=0.2.0 -> all update flags False
            release_state["payload"] = {
                "tag_name": "v0.2.0",
                "html_url": "https://github.com/insightflo/peers-bridge/releases/tag/v0.2.0",
                "assets": [],
            }
            req3 = urllib.request.Request(
                f"{base2}/api/version?app_version=0.5.0&refresh=1",
                headers={"Authorization": f"Bearer {self.token}"},
            )
            v3 = json.loads(urllib.request.urlopen(req3, timeout=5).read().decode())
            self.assertEqual(release_calls["count"], 2)
            self.assertFalse(v3["server_update_available"])
            self.assertFalse(v3["app_update_available"])
            self.assertFalse(v3["version_mismatch"])
            self.assertFalse(v3["update_available"])

            # 4) Offline/error fail-open -> HTTP 200 with latest_release=None & check_error set
            release_state["status"] = 503
            req4 = urllib.request.Request(
                f"{base2}/api/version?app_version=0.2.0&refresh=1",
                headers={"Authorization": f"Bearer {self.token}"},
            )
            v4 = json.loads(urllib.request.urlopen(req4, timeout=5).read().decode())
            self.assertIsNone(v4["latest_release"])
            self.assertEqual(v4["check_error"], "github_http_503")
            self.assertFalse(v4["update_available"])

            # 5) POST /api/system/update blocked with 403 when CLAUDE_PEERS_ALLOW_SELF_UPDATE != 1
            upd_req = urllib.request.Request(
                f"{base2}/api/system/update",
                data=b"{}",
                headers={"Authorization": f"Bearer {self.token}", "Content-Type": "application/json"},
                method="POST",
            )
            with self.assertRaises(urllib.error.HTTPError) as ctx:
                urllib.request.urlopen(upd_req, timeout=5)
            self.assertEqual(ctx.exception.code, 403)
            err_body = json.loads(ctx.exception.read().decode())
            self.assertEqual(err_body["error"], "self_update_disabled")
            self.assertTrue(bool(err_body.get("update_command")))
        finally:
            broker2.terminate()
            try:
                broker2.wait(timeout=3)
            except Exception:
                broker2.kill()
            gh_srv.shutdown()
            gh_srv.server_close()

        # 6) Opt-in CLAUDE_PEERS_ALLOW_SELF_UPDATE=1 executes configured server update command safely
        port3 = _free_port()
        base3 = f"http://127.0.0.1:{port3}"
        env3 = os.environ.copy()
        env3["CLAUDE_PEERS_HUB_TOKEN"] = self.token
        env3["CLAUDE_PEERS_PORT"] = str(port3)
        env3["CLAUDE_PEERS_DB"] = str(self.tmp / "peers-upd.db")
        env3["CLAUDE_PEERS_ATTACHMENT_DIR"] = str(self.tmp / "att-upd")
        env3["CLAUDE_PEERS_ALLOW_SELF_UPDATE"] = "1"
        env3["CLAUDE_PEERS_SELF_UPDATE_CMD"] = "echo simulated-self-update-ok"
        broker3 = subprocess.Popen(
            ["bun", str(BROKER_PATH)],
            cwd=str(REPO_ROOT),
            env=env3,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
        )
        try:
            for _ in range(40):
                try:
                    with urllib.request.urlopen(f"{base3}/health", timeout=2) as resp:
                        if json.loads(resp.read().decode()).get("status") == "ok":
                            break
                except Exception:
                    time.sleep(0.1)
            else:
                self.fail("Self-update broker failed to start")
            upd_ok_req = urllib.request.Request(
                f"{base3}/api/system/update",
                data=b"{}",
                headers={"Authorization": f"Bearer {self.token}", "Content-Type": "application/json"},
                method="POST",
            )
            upd_ok = json.loads(urllib.request.urlopen(upd_ok_req, timeout=5).read().decode())
            self.assertTrue(upd_ok["ok"])
            self.assertIn("simulated-self-update-ok", upd_ok["output"])
        finally:
            broker3.terminate()
            try:
                broker3.wait(timeout=3)
            except Exception:
                broker3.kill()

    def test_public_privacy_policy_route(self) -> None:
        # Unauthenticated GET /privacy must be publicly accessible even when HUB_TOKEN is set.
        with urllib.request.urlopen(f"{self.base}/privacy", timeout=5) as resp:
            self.assertEqual(resp.status, 200)
            self.assertTrue(resp.headers.get("Content-Type", "").startswith("text/html"))
            body = resp.read().decode("utf-8")
            self.assertIn("Privacy Policy", body)
            self.assertIn("개인정보처리방침", body)

        head_req = urllib.request.Request(f"{self.base}/privacy", method="HEAD")
        with urllib.request.urlopen(head_req, timeout=5) as head_resp:
            self.assertEqual(head_resp.status, 200)
            self.assertTrue(head_resp.headers.get("Content-Type", "").startswith("text/html"))


class TestGrokBotBridgeAndClientFallback(unittest.TestCase):
    def test_grokbot_waits_past_interim_bubble_while_activity_mark_busy(self):
        import grokbot_bridge

        class _FakeLocator:
            @property
            def first(self):
                return self

            def click(self, timeout=5000):
                pass

        class _FakeKeyboard:
            def insert_text(self, text):
                pass

            def press(self, key):
                pass

        class _FakePage:
            def __init__(self):
                self.keyboard = _FakeKeyboard()

            def locator(self, sel):
                return _FakeLocator()

        client = grokbot_bridge.GrokBotCdpClient(stable_ms=100, response_timeout_sec=15.0)
        client._get_page = lambda: _FakePage()
        client.select_bot = lambda name: None

        snaps = [
            (10, [{"idx": 10, "key": "old", "text": "prev"}], False, ""),
            (11, [{"idx": 10, "key": "old", "text": "prev"}, {"idx": 11, "key": "m1", "text": "먼저 확인할게요."}], True, "터미널 명령어 실행 중"),
            (11, [{"idx": 10, "key": "old", "text": "prev"}, {"idx": 11, "key": "m1", "text": "먼저 확인할게요."}], True, "명령어 실행 중"),
            (12, [{"idx": 10, "key": "old", "text": "prev"}, {"idx": 11, "key": "m1", "text": "먼저 확인할게요."}, {"idx": 12, "key": "m2", "text": "최종 결과: 완료!"}], False, ""),
        ]
        idx = {"n": 0}

        def fake_snap():
            res = snaps[min(idx["n"], len(snaps) - 1)]
            idx["n"] += 1
            return res

        client._snapshot_transcript = fake_snap
        progress: list[str] = []
        reply, media = client.send_and_wait("Grok Bot", "test", on_progress=progress.append)
        self.assertIn("먼저 확인할게요.", reply)
        self.assertIn("최종 결과: 완료!", reply)
        self.assertEqual(media, [])
        self.assertFalse(client.last_reply_was_reaction)
        self.assertTrue(any("터미널 명령어 실행 중" in p for p in progress))

    def test_grokbot_detects_reaction_only_ack_without_timeout(self):
        import grokbot_bridge

        class _FakeLocator:
            @property
            def first(self):
                return self

            def click(self, timeout=5000):
                pass

        class _FakeKeyboard:
            def insert_text(self, text):
                pass

            def press(self, key):
                pass

        class _FakePage:
            def __init__(self):
                self.keyboard = _FakeKeyboard()

            def locator(self, sel):
                return _FakeLocator()

        client = grokbot_bridge.GrokBotCdpClient(stable_ms=100, response_timeout_sec=15.0)
        client._get_page = lambda: _FakePage()
        client.select_bot = lambda name: None

        snaps = [
            (20, [{"idx": 19, "key": "old", "text": "prev"}], False, "", []),
            (21, [{"idx": 19, "key": "old", "text": "prev"}], True, "", []),
            (21, [{"idx": 19, "key": "old", "text": "prev"}], False, "", [{"idx": 21, "key": "u21", "emojis": ["👍"]}]),
        ]
        idx = {"n": 0}

        def fake_snap():
            res = snaps[min(idx["n"], len(snaps) - 1)]
            idx["n"] += 1
            return res

        client._snapshot_transcript = fake_snap
        reply, media = client.send_and_wait("Grok Bot", "수신 확인했습니다.")
        self.assertEqual(reply, "👍")
        self.assertEqual(media, [])
        self.assertTrue(client.last_reply_was_reaction)

    def test_grokbot_streams_multi_bubbles_routes_bot_dm_to_human_and_polls_followups(self):
        import grokbot_bridge

        class _FakeLocator:
            @property
            def first(self):
                return self

            def click(self, timeout=5000):
                pass

        class _FakeKeyboard:
            def insert_text(self, text):
                pass

            def press(self, key):
                pass

        class _FakePage:
            def __init__(self):
                self.keyboard = _FakeKeyboard()

            def locator(self, sel):
                return _FakeLocator()

        # 1) Multi-bubble real-time streaming inside send_and_wait()
        client = grokbot_bridge.GrokBotCdpClient(stable_ms=100, response_timeout_sec=20.0)
        client._get_page = lambda: _FakePage()
        client.select_bot = lambda name: None

        snaps = [
            (10, [{"idx": 10, "key": "old", "text": "prev"}], False, "", []),
            (11, [{"idx": 10, "key": "old", "text": "prev"}, {"idx": 11, "key": "m1", "text": "1단계 확인 중"}], True, "명령어 실행 중", []),
            (11, [{"idx": 10, "key": "old", "text": "prev"}, {"idx": 11, "key": "m1", "text": "1단계 확인 중"}], True, "명령어 실행 중", []),
            (11, [{"idx": 10, "key": "old", "text": "prev"}, {"idx": 11, "key": "m1", "text": "1단계 확인 중"}], True, "명령어 실행 중", []),
            (11, [{"idx": 10, "key": "old", "text": "prev"}, {"idx": 11, "key": "m1", "text": "1단계 확인 중"}], True, "명령어 실행 중", []),
            (12, [{"idx": 10, "key": "old", "text": "prev"}, {"idx": 11, "key": "m1", "text": "1단계 확인 중"}, {"idx": 12, "key": "m2", "text": "2단계 최종 완료"}], False, "", []),
        ]
        idx = {"n": 0}

        def fake_snap():
            res = snaps[min(idx["n"], len(snaps) - 1)]
            idx["n"] += 1
            return res

        client._snapshot_transcript = fake_snap
        streamed: list[tuple[str, str, list[dict[str, Any]]]] = []
        reply, media = client.send_and_wait(
            "Grok Bot",
            "다단계 작업",
            on_bubble=lambda k, t, m: streamed.append((k, t, m)),
        )
        self.assertEqual(streamed, [("m1", "1단계 확인 중", []), ("m2", "2단계 최종 완료", [])])
        self.assertEqual(media, [])
        self.assertEqual(client.last_delivered_keys, ["m1", "m2"])
        self.assertIn("1단계 확인 중", reply)
        self.assertIn("2단계 최종 완료", reply)

        # 2) Bot-to-bot DM reply routes to human owner's active room (not echoed back to sender bot)
        #    AND background poll_followups() seeds existing rows without replay, then streams delayed bubbles once.
        with tempfile.TemporaryDirectory() as td:
            posted: list[tuple[str, dict[str, Any]]] = []
            pending_msgs: list[dict[str, Any]] = [
                {
                    "id": 501,
                    "from_id": "human-1",
                    "from_alias": "CEO",
                    "from_role": "human",
                    "from_kind": "peer",
                    "to_id": "gb-child",
                    "room_id": "direct:gb-child",
                    "text": "운영봇한테 일정 바꿔달라고 해줘",
                },
                {
                    "id": 502,
                    "from_id": "mac-rep",
                    "from_alias": "OpenBot-Mac-Rep",
                    "from_display_name": "운영봇",
                    "from_host_alias": "OpenBot-Mac",
                    "from_role": "agent",
                    "from_kind": "openbot",
                    "to_id": "gb-child",
                    "room_id": None,
                    "text": "12/8(화)로 루틴 예약 완료했어.",
                },
            ]

            class _FakeHub:
                def post_json(self, path: str, payload: dict[str, Any], timeout: float = 15.0) -> dict[str, Any]:
                    posted.append((path, payload))
                    if path == "/poll-messages":
                        batch = list(pending_msgs)
                        pending_msgs.clear()
                        return {"messages": batch}
                    return {"ok": True}

            class _FakeCdp:
                def __init__(self) -> None:
                    self.last_reply_was_reaction = False
                    self.last_delivered_keys: list[str] = []
                    self.last_before_keys: list[str] = []
                    self.prompts: list[str] = []
                    self.active_rows: list[dict[str, Any]] = [
                        {"idx": 1, "key": "hist-1", "text": "오래된 메시지"},
                    ]
                    self.active_busy = False

                def list_bots(self) -> list[dict[str, str]]:
                    return [{"id": "grokbot-Grok-Bot", "name": "Grok Bot"}]

                def snapshot_active_bot(self):
                    return ("Grok Bot", list(self.active_rows), self.active_busy, "작업 중" if self.active_busy else "")

                def send_and_wait(self, bot_name, prompt_text, on_progress=None, on_bubble=None, file_paths=None, interrupt_event=None):
                    self.prompts.append(prompt_text)
                    self.last_before_keys = [r["key"] for r in self.active_rows]
                    if len(self.prompts) == 1:
                        bubbles = [("b1", "운영봇한테 전달했어요."), ("b2", "답변 오면 바로 알려드릴게요.")]
                    else:
                        bubbles = [("b3", "운영봇가 화요일 예약을 완료했다고 해요.")]
                    for k, t in bubbles:
                        self.active_rows.append({"idx": len(self.active_rows) + 1, "key": k, "text": t})
                        if on_bubble:
                            on_bubble(k, t, [])
                    self.last_delivered_keys = [k for k, _ in bubbles]
                    return "\n\n".join(t for _, t in bubbles), []

            cdp = _FakeCdp()
            daemon = grokbot_bridge.GrokBotBridgeDaemon(
                hub=_FakeHub(),  # type: ignore[arg-type]
                cdp=cdp,  # type: ignore[arg-type]
                alias="GrokBot",
                state_dir=Path(td),
            )
            daemon.host_id = "gb-host"
            daemon._agents = cdp.list_bots()
            daemon._served_peers = {"gb-child": {"id": "gb-child", "alias": "GrokBot-Grok Bot", "agent_id": "grokbot-Grok-Bot"}}
            daemon._last_agent_refresh = time.monotonic()

            # Seed existing history without sending anything
            daemon.seed_active_bot()
            self.assertEqual([p for p, _ in posted if p == "/send-message"], [])

            # Process human message (2 streamed bubbles) + bot DM (1 bubble routed to human)
            self.assertEqual(daemon.poll_once(), 2)
            sent_msgs = [b for p, b in posted if p == "/send-message"]
            self.assertEqual(len(sent_msgs), 3)
            # First bubble keeps reply_to_id=501; second bubble omits reply_to_id
            self.assertEqual(sent_msgs[0]["to_id"], "human-1")
            self.assertEqual(sent_msgs[0]["room_id"], "direct:gb-child")
            self.assertEqual(sent_msgs[0]["reply_to_id"], 501)
            self.assertEqual(sent_msgs[0]["text"], "운영봇한테 전달했어요.")
            self.assertEqual(sent_msgs[1]["to_id"], "human-1")
            self.assertNotIn("reply_to_id", sent_msgs[1])
            self.assertEqual(sent_msgs[1]["text"], "답변 오면 바로 알려드릴게요.")
            # Third bubble (response to mac-rep DM) is routed to human-1 in direct:gb-child, NOT mac-rep!
            self.assertEqual(sent_msgs[2]["to_id"], "human-1")
            self.assertEqual(sent_msgs[2]["room_id"], "direct:gb-child")
            self.assertNotIn("reply_to_id", sent_msgs[2])
            self.assertIn("운영봇가 화요일 예약을 완료", sent_msgs[2]["text"])
            self.assertIn("사용자(대시보드)에게 전달됩니다", cdp.prompts[1])

            # Background follow-up watcher: delayed 4th bubble appears asynchronously after turn ended
            cdp.active_rows.append({"idx": 5, "key": "b4-async", "text": "추가 진행상황: 확인 완료!"})
            self.assertEqual(daemon.poll_followups(stable_sec=0.05), 0)  # first sight starts stability timer
            time.sleep(0.08)
            self.assertEqual(daemon.poll_followups(stable_sec=0.05), 1)  # delivered once stable
            self.assertEqual(daemon.poll_followups(stable_sec=0.05), 0)  # never duplicated
            sent_after = [b for p, b in posted if p == "/send-message"]
            self.assertEqual(len(sent_after), 4)
            self.assertEqual(sent_after[3]["to_id"], "human-1")
            self.assertEqual(sent_after[3]["room_id"], "direct:gb-child")
            self.assertEqual(sent_after[3]["text"], "추가 진행상황: 확인 완료!")

    def test_peers_client_shared_state_fallback_and_409_adoption(self):
        from unittest import mock
        from peers_client import PeersClient

        with tempfile.TemporaryDirectory() as td:
            home = Path(td)
            shared = home / ".peers-bridge" / "state.json"
            shared.parent.mkdir(parents=True, exist_ok=True)
            shared.write_text(json.dumps({"peer_id": "abc12345", "alias": "TestBot"}), encoding="utf-8")
            with mock.patch.object(Path, "home", return_value=home):
                c = PeersClient("https://example.test", "tok", "TestBot")
                self.assertEqual(c.peer_id, "abc12345")

            shared.unlink()
            with mock.patch.object(Path, "home", return_value=home):
                c2 = PeersClient("https://example.test", "tok", "TestBot")
                self.assertEqual(c2.peer_id, "")

                def fake_req(method, path, payload=None):
                    if path == "/register":
                        raise urllib.error.HTTPError("https://example.test/register", 409, "Conflict", {}, None)
                    if path == "/list-peers":
                        return [{"id": "70gey445", "alias": "TestBot"}]
                    if path == "/heartbeat":
                        return {"ok": True}
                    raise AssertionError(path)

                c2.request_json = fake_req
                self.assertEqual(c2.register(), "70gey445")

    def test_openbot_bridge_reports_failed_delivery_to_room(self):
        import openbot_bridge

        class _FakeClient:
            def __init__(self):
                self.last_delivery_id = "deliv-fail-1"
                self.last_delivery_error = "The free OpenCode models reached their usage limit."

            def send(self, agent_ref, text, client_message_id, env, timeout):
                return "agent-1", None

            def delivery_status(self, agent_id, delivery_id, timeout=5.0):
                return "failed", None

            def read_delivery_error(self, delivery_id):
                return ""

            def read_active_agents(self):
                return {}

            def has_pending(self, agent_id, timeout=5.0):
                return False

        bridge = openbot_bridge.OpenBotPeersDaemon(
            broker_url="http://127.0.0.1:7899",
            broker_auth="tok",
            alias="OpenBot-Cloud",
            summary="OpenBot host",
            agent=None,
            client=_FakeClient(),
        )
        bridge.peer_id = "host-1"
        bridge.served = {"child-1": "agent-1"}
        bridge.served_alias = {"child-1": "OpenBot-Cloud-Rep"}
        posted = []
        bridge._post_json = lambda path, body, timeout=10.0: (posted.append((path, body)) or {"ok": True})

        ok = bridge.dispatch_to_openbot({
            "id": 900,
            "from_id": "human-1",
            "from_alias": "CEO",
            "from_kind": "peer",
            "to_id": "child-1",
            "room_id": "grp:mx90x5nz",
            "text": "테스트",
        })
        self.assertTrue(ok)
        bridge.poll_activity()
        fail_posts = [b for p, b in posted if p == "/send-message"]
        self.assertEqual(len(fail_posts), 1)
        self.assertEqual(fail_posts[0]["from_id"], "child-1")
        self.assertEqual(fail_posts[0]["to_id"], "human-1")
        self.assertEqual(fail_posts[0]["room_id"], "grp:mx90x5nz")
        self.assertEqual(fail_posts[0]["reply_to_id"], 900)
        self.assertIn("usage limit", fail_posts[0]["text"])


class TestMidWorkCoalescingAndInterrupt(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp(prefix="peers-midwork-test-"))

    def tearDown(self) -> None:
        shutil.rmtree(self.tmp, ignore_errors=True)

    def test_grokbot_message_coalescing_and_interrupt_cmd(self) -> None:
        import grokbot_bridge

        # 1) Direct coalesce helper check: merges consecutive matching (to_id, from_id, room_id),
        #    keeps !중단 standalone, keeps different sender separate.
        raw_batch = [
            {
                "id": 101,
                "to_id": "gb-child",
                "from_id": "human-1",
                "from_role": "human",
                "room_id": "direct:gb-child",
                "text": "첫 번째 요청",
                "attachments": [{"id": "att-1", "name": "a.txt"}],
            },
            {
                "id": 102,
                "to_id": "gb-child",
                "from_id": "human-1",
                "from_role": "human",
                "room_id": "direct:gb-child",
                "text": "두 번째 추가 지시",
                "attachments": [{"id": "att-2", "name": "b.txt"}],
            },
            {
                "id": 103,
                "to_id": "gb-child",
                "from_id": "human-1",
                "from_role": "human",
                "room_id": "direct:gb-child",
                "text": "!중단",
            },
            {
                "id": 104,
                "to_id": "gb-child",
                "from_id": "human-2",
                "from_role": "human",
                "room_id": "grp:other",
                "text": "다른 방 메시지",
            },
        ]
        coalesced = grokbot_bridge.coalesce_grokbot_messages(raw_batch, default_to_id="gb-host")
        self.assertEqual(len(coalesced), 3)
        self.assertEqual(coalesced[0]["id"], 102)
        self.assertEqual(coalesced[0]["text"], "첫 번째 요청\n\n두 번째 추가 지시")
        self.assertEqual([a["id"] for a in coalesced[0]["attachments"]], ["att-1", "att-2"])
        self.assertEqual(coalesced[1]["id"], 103)
        self.assertEqual(coalesced[1]["text"], "!중단")
        self.assertEqual(coalesced[2]["id"], 104)

        # 2) End-to-end poll_once(): coalesces 101+102 into ONE send_and_wait call,
        #    handles !중단 without typing into Grok, calls interrupt(), reports idle, sends stop notice.
        posted: list[tuple[str, dict[str, Any]]] = []
        pending = list(raw_batch[:3])

        class _FakeHub:
            def post_json(self, path: str, payload: dict[str, Any], timeout: float = 15.0) -> dict[str, Any]:
                posted.append((path, payload))
                if path == "/poll-messages":
                    batch = list(pending)
                    pending.clear()
                    return {"messages": batch}
                return {"ok": True}

            def download_attachment(self, attachment_id: str, dest_path: Path, timeout: float = 120.0) -> int:
                dest_path.parent.mkdir(parents=True, exist_ok=True)
                data = f"content-{attachment_id}".encode("utf-8")
                dest_path.write_bytes(data)
                return len(data)

        class _FakeCdp:
            def __init__(self) -> None:
                self.last_reply_was_reaction = False
                self.last_interrupted = False
                self.last_delivered_keys: list[str] = []
                self.last_before_keys: list[str] = []
                self.prompts: list[str] = []
                self.file_batches: list[list[str]] = []
                self.interrupt_calls = 0

            def list_bots(self) -> list[dict[str, str]]:
                return [{"id": "grokbot-Grok-Bot", "name": "Grok Bot"}]

            def interrupt(self) -> bool:
                self.interrupt_calls += 1
                return True

            def send_and_wait(
                self,
                bot_name: str,
                prompt_text: str,
                on_progress=None,
                on_bubble=None,
                file_paths=None,
                interrupt_event=None,
            ):
                self.prompts.append(prompt_text)
                self.file_batches.append(list(file_paths or []))
                return "통합 처리 완료", []

        cdp = _FakeCdp()
        daemon = grokbot_bridge.GrokBotBridgeDaemon(
            hub=_FakeHub(),  # type: ignore[arg-type]
            cdp=cdp,  # type: ignore[arg-type]
            alias="GrokBot",
            state_dir=self.tmp / "gb-state",
        )
        daemon._attachment_dir = self.tmp / "gb-att"
        daemon.host_id = "gb-host"
        daemon._agents = cdp.list_bots()
        daemon._served_peers = {"gb-child": {"id": "gb-child", "alias": "GrokBot-Grok Bot", "agent_id": "grokbot-Grok-Bot"}}
        daemon._last_agent_refresh = time.monotonic()

        handled = daemon.poll_once()
        self.assertEqual(handled, 2)  # 1 coalesced turn + 1 interrupt command
        self.assertEqual(len(cdp.prompts), 1)
        self.assertIn("첫 번째 요청\n\n두 번째 추가 지시", cdp.prompts[0])
        self.assertNotIn("!중단", cdp.prompts[0])
        self.assertEqual(len(cdp.file_batches[0]), 2)
        self.assertEqual(cdp.interrupt_calls, 1)
        self.assertFalse(daemon._interrupt_event.is_set())

        sent_msgs = [b for p, b in posted if p == "/send-message"]
        self.assertEqual(len(sent_msgs), 2)
        self.assertEqual(sent_msgs[0]["reply_to_id"], 102)
        self.assertEqual(sent_msgs[0]["text"], "통합 처리 완료")
        self.assertEqual(sent_msgs[1]["reply_to_id"], 103)
        self.assertEqual(sent_msgs[1]["text"], "⏹ [Grok Bot] 현재 작업을 중단했습니다.")

        activities = [b for p, b in posted if p == "/activity"]
        self.assertEqual(activities[-1]["activity"], "idle")

    def test_grokbot_interrupt_event_aborts_send_and_wait_and_sse_wake(self) -> None:
        import grokbot_bridge

        clicked_stops: list[str] = []
        pressed_keys: list[str] = []

        class _BtnLocator:
            def __init__(self, visible: bool, sel: str) -> None:
                self._visible = visible
                self._sel = sel

            @property
            def first(self):
                return self

            @property
            def last(self):
                return self

            def count(self) -> int:
                return 1 if self._visible else 0

            def is_visible(self) -> bool:
                return self._visible

            def click(self, timeout: int = 5000) -> None:
                clicked_stops.append(self._sel)

        class _FakeKeyboard:
            def insert_text(self, _text: str) -> None:
                pass

            def press(self, key: str) -> None:
                pressed_keys.append(key)

        class _FakeGrokPage:
            def __init__(self, has_stop_btn: bool = True) -> None:
                self.has_stop_btn = has_stop_btn
                self.keyboard = _FakeKeyboard()

            def locator(self, sel: str):
                if "Stop" in sel or "Cancel" in sel or "중지" in sel or "중단" in sel:
                    return _BtnLocator(self.has_stop_btn, sel)
                return _BtnLocator(True, sel)

        # 1) interrupt() clicks Stop button when visible, or falls back to Escape when not visible
        cdp = grokbot_bridge.GrokBotCdpClient(stable_ms=100, response_timeout_sec=30.0)
        page = _FakeGrokPage(has_stop_btn=True)
        cdp._get_page = lambda: page
        cdp.select_bot = lambda _name: None
        self.assertTrue(cdp.interrupt())
        self.assertEqual(len(clicked_stops), 1)
        self.assertEqual(pressed_keys, [])

        page.has_stop_btn = False
        self.assertTrue(cdp.interrupt())
        self.assertIn("Escape", pressed_keys)

        # 2) SSE wake interrupt sets daemon._interrupt_event and aborts send_and_wait cleanly
        daemon = grokbot_bridge.GrokBotBridgeDaemon(
            hub=None,  # type: ignore[arg-type]
            cdp=cdp,
            alias="GrokBot",
            state_dir=self.tmp / "gb-sse",
        )
        daemon.host_id = "gb-host"

        page.has_stop_btn = True
        clicked_stops.clear()
        snap_calls = {"n": 0}

        def fake_snap():
            snap_calls["n"] += 1
            if snap_calls["n"] == 1:
                return (10, [{"idx": 10, "key": "old", "text": "prev"}], False, "", [])
            return (
                11,
                [
                    {"idx": 10, "key": "old", "text": "prev"},
                    {"idx": 11, "key": "m-part", "text": "부분 응답 작성 중..."},
                ],
                True,
                "작업 중",
                [],
            )

        cdp._snapshot_transcript = fake_snap

        def _fire_sse_interrupt() -> None:
            time.sleep(0.15)
            daemon._handle_sse_event(
                "wake",
                json.dumps({"type": "interrupt", "peer_id": "gb-host", "seq": 1, "room_id": "direct:gb"}),
            )

        t0 = time.monotonic()
        th = threading.Thread(target=_fire_sse_interrupt, daemon=True)
        th.start()
        reply_text, reply_media = cdp.send_and_wait(
            "Grok Bot",
            "긴 작업 해줘",
            interrupt_event=daemon._interrupt_event,
        )
        elapsed = time.monotonic() - t0
        th.join(timeout=2.0)

        self.assertTrue(cdp.last_interrupted)
        self.assertTrue(daemon._interrupt_event.is_set())
        self.assertTrue(daemon._wake.is_set())
        self.assertLess(elapsed, 3.0)
        self.assertEqual(reply_media, [])
        self.assertTrue(len(clicked_stops) >= 1)

    def test_service_bridge_coalescing_and_web_muse_interrupt(self) -> None:
        import service_bridge

        # Fake Playwright page supporting Stop button click + Escape + slow streaming
        stop_clicks: list[str] = []
        escape_presses: list[str] = []

        class _FakeKeyboard:
            def press(self, key: str) -> None:
                escape_presses.append(key)

            def insert_text(self, _text: str) -> None:
                pass

        class _InterruptibleWebPage(_FakePage):
            def __init__(self) -> None:
                super().__init__(url="https://muse.ai/")
                self.keyboard = _FakeKeyboard()
                self.stop_visible = True
                self.stay_busy = False

            def locator(self, selector: str) -> _FakeLocator:
                if "Stop" in selector or "Cancel" in selector or "중지" in selector or "중단" in selector:
                    return _FakeLocator(
                        visible=self.stop_visible,
                        on_click=lambda: stop_clicks.append(selector),
                    )
                if self.stay_busy and ("assistant" in selector or "article" in selector):
                    return _FakeLocator(self.responses + ["스트리밍 중..."], visible=True)
                return super().locator(selector)

        adapter = WebSessionAdapter(
            "Muse",
            self.tmp / "muse-int",
            {"preset": "muse", "driver": "playwright", "stable_ms": 100, "response_timeout_seconds": 15},
        )
        fake_page = _InterruptibleWebPage()
        fake_page.stream_sequence = ["합쳐진 요청에 대한 Muse 답변입니다."]
        adapter._page = fake_page

        posted: list[tuple[str, dict[str, Any]]] = []
        poll_queue: list[dict[str, Any]] = [
            {
                "messages": [
                    {
                        "id": 201,
                        "from_id": "human-1",
                        "from_alias": "CEO",
                        "room_id": "grp:muse",
                        "text": "1번 안건 정리해줘",
                        "attachments": [{"id": "a1", "name": "doc1.txt"}],
                    },
                    {
                        "id": 202,
                        "from_id": "human-1",
                        "from_alias": "CEO",
                        "room_id": "grp:muse",
                        "text": "2번 안건도 같이 넣어줘",
                        "attachments": [{"id": "a2", "name": "doc2.txt"}],
                    },
                    {
                        "id": 203,
                        "from_id": "human-1",
                        "from_alias": "CEO",
                        "room_id": "grp:muse",
                        "text": "!중단",
                    },
                ]
            }
        ]

        class _FakeHub:
            def post_json(self, path: str, payload: dict[str, Any], timeout: float = 15.0) -> dict[str, Any]:
                posted.append((path, payload))
                if path == "/poll-messages":
                    return poll_queue.pop(0) if poll_queue else {"messages": []}
                return {"ok": True}

            def download_attachment(self, att_id: str, dest_path: Path) -> Path:
                dest_path.parent.mkdir(parents=True, exist_ok=True)
                dest_path.write_text(f"att-{att_id}", encoding="utf-8")
                return dest_path

        daemon = ServiceBridgeDaemon(
            hub=_FakeHub(),  # type: ignore[arg-type]
            adapter=adapter,
            alias="Muse",
            state_dir=self.tmp / "muse-daemon",
            attachment_dir=str(self.tmp / "muse-att"),
        )
        daemon.peer_id = "peer-muse-1"

        # 1) Poll coalesces 201+202 into ONE web prompt, then handles !중단 without typing it
        self.assertEqual(daemon.poll_once(), 3)
        self.assertEqual(len(fake_page.filled), 1)
        self.assertEqual(fake_page.filled[0], "1번 안건 정리해줘\n\n2번 안건도 같이 넣어줘")
        self.assertTrue(len(stop_clicks) >= 1)

        sent = [b for p, b in posted if p == "/send-message"]
        self.assertEqual(len(sent), 2)
        self.assertEqual(sent[0]["reply_to_id"], 202)
        self.assertEqual(sent[0]["text"], "합쳐진 요청에 대한 Muse 답변입니다.")
        self.assertEqual(sent[1]["reply_to_id"], 203)
        self.assertEqual(sent[1]["text"], "⏹ [Muse] 현재 작업을 중단했습니다.")

        # 2) Mid-flight SSE interrupt aborts active Web _wait_for_reply immediately + falls back to Escape
        posted.clear()
        stop_clicks.clear()
        escape_presses.clear()
        fake_page.stop_visible = False
        fake_page.stay_busy = True
        fake_page.busy = True
        poll_queue.append(
            {
                "messages": [
                    {
                        "id": 204,
                        "from_id": "human-1",
                        "from_alias": "CEO",
                        "room_id": "grp:muse",
                        "text": "아주 오래 걸리는 분석",
                    }
                ]
            }
        )

        def _send_sse_stop() -> None:
            time.sleep(0.15)
            daemon._handle_sse_event(
                "wake",
                json.dumps({"type": "interrupt", "peer_id": "peer-muse-1", "seq": 2, "room_id": "grp:muse"}),
            )

        t0 = time.monotonic()
        th = threading.Thread(target=_send_sse_stop, daemon=True)
        th.start()
        daemon.poll_once()
        elapsed = time.monotonic() - t0
        th.join(timeout=2.0)

        self.assertLess(elapsed, 3.0)
        self.assertIn("Escape", escape_presses)
        sent2 = [b for p, b in posted if p == "/send-message"]
        self.assertEqual(len(sent2), 1)
        self.assertEqual(sent2[0]["text"], "⏹ [Muse] 현재 작업을 중단했습니다.")
        acts2 = [b for p, b in posted if p == "/activity"]
        self.assertEqual(acts2[-1]["activity"], "idle")

        # 3) Hub poll interrupt_seq triggers adapter interrupt and reports idle
        posted.clear()
        escape_presses.clear()
        poll_queue.append({"messages": [], "interrupt_seq": 7})
        self.assertEqual(daemon.poll_once(), 0)
        self.assertIn("Escape", escape_presses)
        self.assertTrue(adapter.cancel_event.is_set())
        acts3 = [b for p, b in posted if p == "/activity"]
        self.assertTrue(any(a["activity"] == "idle" for a in acts3))
        self.assertEqual(service_bridge.INTERRUPT_CMD_RE.match("/stop").group(0), "/stop")

    def test_service_bridge_webhook_pickle_coalescing_and_interrupt(self) -> None:
        received_requests: list[dict[str, Any]] = []
        slow_mode = {"enabled": False}
        unblock_slow = threading.Event()

        class _MockPickleHandler(http.server.BaseHTTPRequestHandler):
            def log_message(self, *_args: Any) -> None:
                pass

            def do_POST(self) -> None:
                length = int(self.headers.get("Content-Length", "0"))
                body = json.loads(self.rfile.read(length).decode("utf-8"))
                received_requests.append(body)
                if body.get("type") == "interrupt":
                    # Even if webhook rejects interrupt with 500, bridge must not fail!
                    self.send_response(500)
                    self.end_headers()
                    self.wfile.write(b'{"error":"unsupported"}')
                    return
                if slow_mode["enabled"]:
                    unblock_slow.wait(timeout=5.0)
                out = json.dumps({"reply": f"Pickle OK: {body.get('text', '')}"}).encode("utf-8")
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(out)))
                self.end_headers()
                self.wfile.write(out)

        httpd = socketserver.ThreadingTCPServer(("127.0.0.1", 0), _MockPickleHandler)
        port = httpd.server_address[1]
        srv_th = threading.Thread(target=httpd.serve_forever, daemon=True)
        srv_th.start()
        mock_url = f"http://127.0.0.1:{port}/webhook"
        try:
            adapter = WebhookAdapter("PickleBot", self.tmp / "pickle-int", {"url": mock_url})
            posted: list[tuple[str, dict[str, Any]]] = []
            poll_queue: list[dict[str, Any]] = [
                {
                    "messages": [
                        {
                            "id": 301,
                            "from_id": "human-1",
                            "from_alias": "CEO",
                            "room_id": "grp:p1",
                            "text": "피클 1차 요청",
                            "attachments": [{"id": "pa1", "name": "f1.txt"}],
                        },
                        {
                            "id": 302,
                            "from_id": "human-1",
                            "from_alias": "CEO",
                            "room_id": "grp:p1",
                            "text": "피클 2차 보충",
                            "attachments": [{"id": "pa2", "name": "f2.txt"}],
                        },
                    ]
                }
            ]

            class _FakeHub:
                def post_json(self, path: str, payload: dict[str, Any], timeout: float = 15.0) -> dict[str, Any]:
                    posted.append((path, payload))
                    if path == "/poll-messages":
                        return poll_queue.pop(0) if poll_queue else {"messages": []}
                    return {"ok": True}

                def download_attachment(self, att_id: str, dest_path: Path) -> Path:
                    dest_path.parent.mkdir(parents=True, exist_ok=True)
                    dest_path.write_text(att_id, encoding="utf-8")
                    return dest_path

            daemon = ServiceBridgeDaemon(
                hub=_FakeHub(),  # type: ignore[arg-type]
                adapter=adapter,
                alias="PickleBot",
                state_dir=self.tmp / "pickle-daemon",
                attachment_dir=str(self.tmp / "pickle-att"),
            )
            daemon.peer_id = "peer-pickle-1"

            # 1) Coalesced turn sends ONE webhook POST with combined text & attachments
            self.assertEqual(daemon.poll_once(), 2)
            self.assertEqual(len(received_requests), 1)
            self.assertEqual(received_requests[0]["text"], "피클 1차 요청\n\n피클 2차 보충")
            self.assertEqual(len(received_requests[0]["attachments"]), 2)
            sent = [b for p, b in posted if p == "/send-message"]
            self.assertEqual(len(sent), 1)
            self.assertEqual(sent[0]["reply_to_id"], 302)
            self.assertIn("피클 1차 요청\n\n피클 2차 보충", sent[0]["text"])

            # 2) Mid-flight slow webhook turn aborted immediately by SSE interrupt + best-effort interrupt POST
            posted.clear()
            received_requests.clear()
            slow_mode["enabled"] = True
            poll_queue.append(
                {
                    "messages": [
                        {
                            "id": 303,
                            "from_id": "human-1",
                            "from_alias": "CEO",
                            "room_id": "grp:p1",
                            "text": "오래 걸리는 피클 작업",
                        }
                    ]
                }
            )

            def _trigger_sse() -> None:
                time.sleep(0.15)
                daemon._handle_sse_event(
                    "wake",
                    json.dumps({"type": "interrupt", "peer_id": "peer-pickle-1", "seq": 3, "room_id": "grp:p1"}),
                )

            t0 = time.monotonic()
            th = threading.Thread(target=_trigger_sse, daemon=True)
            th.start()
            daemon.poll_once()
            elapsed = time.monotonic() - t0
            th.join(timeout=2.0)

            self.assertLess(elapsed, 2.5)
            interrupt_posts = [r for r in received_requests if r.get("type") == "interrupt"]
            self.assertEqual(len(interrupt_posts), 1)
            self.assertEqual(interrupt_posts[0]["peer_id"], "peer-pickle-1")
            self.assertEqual(interrupt_posts[0]["room_id"], "grp:p1")
            sent2 = [b for p, b in posted if p == "/send-message"]
            self.assertEqual(len(sent2), 1)
            self.assertEqual(sent2[0]["text"], "⏹ [PickleBot] 현재 작업을 중단했습니다.")
            acts = [b for p, b in posted if p == "/activity"]
            self.assertEqual(acts[-1]["activity"], "idle")
        finally:
            unblock_slow.set()
            httpd.shutdown()
            httpd.server_close()

    def test_peers_client_coalesce_poll_meta_and_interrupt_subcommand(self) -> None:
        import io
        from contextlib import redirect_stdout
        from unittest import mock

        import peers_client

        # 1) Direct coalesce_messages helper test
        raw_msgs = [
            {
                "id": 10,
                "from_id": "human-1",
                "from_alias": "CEO",
                "room_id": "grp:a",
                "text": "메시지 A",
                "attachments": [{"id": "att1"}],
                "local_files": ["/tmp/1.txt"],
            },
            {
                "id": 11,
                "from_id": "human-1",
                "from_alias": "CEO",
                "room_id": "grp:a",
                "text": "메시지 B",
                "attachments": [{"id": "att2"}],
                "local_files": ["/tmp/2.txt"],
            },
            {
                "id": 12,
                "from_id": "human-1",
                "from_alias": "CEO",
                "room_id": "grp:a",
                "text": "!stop",
            },
            {
                "id": 13,
                "from_id": "human-1",
                "from_alias": "CEO",
                "room_id": "grp:b",
                "text": "다른 방",
            },
        ]
        merged = peers_client.coalesce_messages(raw_msgs)
        self.assertEqual(len(merged), 3)
        self.assertEqual(merged[0]["id"], 11)
        self.assertEqual(merged[0]["text"], "메시지 A\n\n메시지 B")
        self.assertEqual([a["id"] for a in merged[0]["attachments"]], ["att1", "att2"])
        self.assertEqual(merged[0]["local_files"], ["/tmp/1.txt", "/tmp/2.txt"])
        self.assertEqual(merged[0]["coalesced_ids"], [10, 11])
        self.assertEqual(merged[1]["text"], "!stop")
        self.assertEqual(merged[2]["room_id"], "grp:b")

        # 2) CLI `poll --coalesce --json` & text output preserve interrupt_seq / interrupt_requested_at,
        #    and CLI `interrupt <target>` resolves alias via /list-peers and POSTs /api/peers/<id>/interrupt
        calls: list[tuple[str, str, dict[str, Any] | None]] = []

        def fake_request_json(self_client, method: str, path: str, payload: dict[str, Any] | None = None):
            calls.append((method, path, payload))
            if path == "/register":
                return {"id": "p-muse"}
            if path == "/heartbeat":
                return {"ok": True}
            if path == "/poll-messages":
                return {
                    "messages": [
                        {
                            "id": 21,
                            "from_id": "human-1",
                            "from_alias": "CEO",
                            "room_id": "grp:x",
                            "text": "첫 줄",
                            "attachments": [{"id": "x1", "name": "x1.txt"}],
                        },
                        {
                            "id": 22,
                            "from_id": "human-1",
                            "from_alias": "CEO",
                            "room_id": "grp:x",
                            "text": "둘째 줄",
                            "attachments": [{"id": "x2", "name": "x2.txt"}],
                        },
                    ],
                    "interrupt_seq": 4,
                    "interrupt_requested_at": "2026-12-07T01:30:00Z",
                }
            if path == "/list-peers":
                return {
                    "peers": [
                        {"id": "peer-muse-42", "alias": "Muse"},
                        {"id": "peer-pickle-99", "alias": "Pickle"},
                    ]
                }
            if path == "/peers/peer-muse-42/interrupt":
                return {"ok": True, "peer_id": "peer-muse-42", "seq": 5}
            raise AssertionError(f"Unexpected call: {method} {path}")

        state_dir = str(self.tmp / "cli-state")
        with mock.patch.object(peers_client.PeersClient, "request_json", fake_request_json):
            buf_json = io.StringIO()
            with redirect_stdout(buf_json):
                rc = peers_client.main([
                    "--broker-url", "http://127.0.0.1:7899",
                    "--name", "Muse",
                    "--state-dir", state_dir,
                    "poll", "--coalesce", "--no-download", "--json",
                ])
            self.assertEqual(rc, 0)
            parsed_json = json.loads(buf_json.getvalue())
            self.assertEqual(parsed_json["interrupt_seq"], 4)
            self.assertEqual(parsed_json["interrupt_requested_at"], "2026-12-07T01:30:00Z")
            self.assertEqual(len(parsed_json["messages"]), 1)
            self.assertEqual(parsed_json["messages"][0]["id"], 22)
            self.assertEqual(parsed_json["messages"][0]["text"], "첫 줄\n\n둘째 줄")
            self.assertEqual(len(parsed_json["messages"][0]["attachments"]), 2)

            buf_txt = io.StringIO()
            with redirect_stdout(buf_txt):
                rc_txt = peers_client.main([
                    "--broker-url", "http://127.0.0.1:7899",
                    "--name", "Muse",
                    "--state-dir", state_dir,
                    "poll", "--coalesce", "--no-download",
                ])
            self.assertEqual(rc_txt, 0)
            txt_out = buf_txt.getvalue()
            self.assertIn("interrupt_seq=4", txt_out)
            self.assertIn("interrupt_requested_at=2026-12-07T01:30:00Z", txt_out)
            self.assertIn("첫 줄\n\n둘째 줄", txt_out)

            buf_int = io.StringIO()
            with redirect_stdout(buf_int):
                rc_int = peers_client.main([
                    "--broker-url", "http://127.0.0.1:7899",
                    "--state-dir", state_dir,
                    "interrupt", "Muse", "--room", "grp:x",
                ])
            self.assertEqual(rc_int, 0)
            int_out = json.loads(buf_int.getvalue())
            self.assertTrue(int_out["ok"])
            self.assertEqual(int_out["peer_id"], "peer-muse-42")
            int_calls = [c for c in calls if c[1] == "/peers/peer-muse-42/interrupt"]
            self.assertEqual(len(int_calls), 1)
            self.assertEqual(int_calls[0][0], "POST")
            self.assertEqual(int_calls[0][2], {"reason": "user_stop", "room_id": "grp:x"})


if __name__ == "__main__":
    unittest.main()
