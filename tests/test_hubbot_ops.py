"""Offline end-to-end tests for HubBot proactive ops (Track H1).

Covers the needs-you briefing, deterministic stall watchdog, shared decision
memory CRUD + auto-injection, conductor missions and the additive snapshot
contract. Everything runs against a real local broker subprocess; no external
network access is used and the background watchdog timer is disabled.
"""

from __future__ import annotations

import json
import os
from datetime import datetime, timedelta, timezone
import socket
import sqlite3
import subprocess
import tempfile
import threading
import time
import unittest
import urllib.error
import urllib.parse
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Any, Callable

REPO_ROOT = Path(__file__).resolve().parents[1]
BROKER_PATH = REPO_ROOT / "broker.remote-hub.ts"
OPS_PATH = REPO_ROOT / "hubbot_ops.ts"
TOKEN = "test-hubbot-ops-token"

# The broker idempotently auto-seeds the public default operating guidelines once
# at startup (`hub_settings.hubbot_default_guidelines_seeded_v3`).
# v3 = the 8 v2 guidelines + 3 COO guidelines (room evidence first, routine
# ownership, fleet audit & decision loop).
SEEDED_DEFAULT_GUIDELINE_COUNT = 11

MOCK_CLI_STATUS_JSON = json.dumps(
    {
        "codex": {"installed": False, "logged_in": False, "detail": "CLI 미설치"},
        "claude": {"installed": False, "logged_in": False, "detail": "CLI 미설치"},
        "grok": {"installed": False, "logged_in": False, "detail": "CLI 미설치"},
    }
)

SNAPSHOT_HUBBOT_KEYS = {
    "id",
    "name",
    "display_name",
    "kind",
    "is_builtin",
    "status",
    "online",
    "room_id",
    "activity",
    "activity_detail",
    "summary",
    "mode",
    "provider",
    "auth_type",
    "model",
    "configured",
    "confirm_before_action",
    "auto_welcome",
    "avatar_id",
    "avatar_color",
    "pending_action",
    "last_message",
    "proactive_watchdog",
    "stall_threshold_minutes",
    "needs_you_count",
    "active_memories_count",
    "running_missions_count",
}


def _free_port() -> int:
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        return int(sock.getsockname()[1])


def _wait_for(predicate: Callable[[], Any], timeout: float = 10.0, interval: float = 0.05, description: str = "condition"):
    deadline = time.time() + timeout
    last_error: Exception | None = None
    while time.time() < deadline:
        try:
            result = predicate()
            if result:
                return result
        except Exception as exc:  # noqa: BLE001 - retry loop
            last_error = exc
        time.sleep(interval)
    raise AssertionError(f"timed out waiting for {description}: {last_error}")


def _run_bun_script(script: str, *, timeout: float = 60.0) -> dict[str, Any]:
    with tempfile.NamedTemporaryFile("w", suffix=".ts", encoding="utf-8", delete=True) as fh:
        fh.write(script)
        fh.flush()
        proc = subprocess.run(
            ["bun", fh.name],
            capture_output=True,
            text=True,
            check=False,
            timeout=timeout,
            cwd=REPO_ROOT,
        )
    if proc.returncode != 0:
        raise AssertionError(f"bun execution failed (rc={proc.returncode}):\n{proc.stderr}\n{proc.stdout}")
    out = proc.stdout.strip().splitlines()
    if not out:
        raise AssertionError(f"bun script produced no output:\n{proc.stderr}")
    return json.loads(out[-1])


def _openai_tool_call(call_id: str, name: str, arguments: dict[str, Any]) -> dict[str, Any]:
    return {
        "choices": [
            {
                "message": {
                    "role": "assistant",
                    "content": None,
                    "tool_calls": [
                        {
                            "id": call_id,
                            "type": "function",
                            "function": {"name": name, "arguments": json.dumps(arguments)},
                        }
                    ],
                }
            }
        ]
    }


def _openai_tool_calls(calls: list[tuple[str, str, dict[str, Any]]]) -> dict[str, Any]:
    """One assistant turn emitting MULTIPLE parallel tool calls."""
    return {
        "choices": [
            {
                "message": {
                    "role": "assistant",
                    "content": None,
                    "tool_calls": [
                        {
                            "id": call_id,
                            "type": "function",
                            "function": {"name": name, "arguments": json.dumps(arguments)},
                        }
                        for call_id, name, arguments in calls
                    ],
                }
            }
        ]
    }


def _openai_text(text: str) -> dict[str, Any]:
    return {"choices": [{"message": {"role": "assistant", "content": text}}]}


class MockLLMServer:
    """Minimal OpenAI-compatible server for deterministic autonomous turns."""

    def __init__(self, responses: list[dict[str, Any]] | None = None) -> None:
        self.responses = list(responses or [])
        self.requests: list[dict[str, Any]] = []
        self.lock = threading.Lock()
        outer = self

        class Handler(BaseHTTPRequestHandler):
            def log_message(self, _fmt: str, *args: Any) -> None:
                return

            def do_POST(self) -> None:
                length = int(self.headers.get("Content-Length") or "0")
                raw = self.rfile.read(length) if length else b"{}"
                try:
                    body = json.loads(raw.decode("utf-8"))
                except json.JSONDecodeError:
                    body = {}
                with outer.lock:
                    outer.requests.append(body)
                    payload = outer.responses.pop(0) if outer.responses else _openai_text("확인했습니다.")
                encoded = json.dumps(payload).encode("utf-8")
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(encoded)))
                self.end_headers()
                self.wfile.write(encoded)

        self.httpd = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.thread = threading.Thread(target=self.httpd.serve_forever, daemon=True)
        self.thread.start()
        host, port = self.httpd.server_address[:2]
        self.base_url = f"http://127.0.0.1:{port}/v1"

    def close(self) -> None:
        self.httpd.shutdown()
        self.httpd.server_close()
        self.thread.join(timeout=2)


class HubBotOpsTestCase(unittest.TestCase):
    env_overrides: dict[str, str] = {}

    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name).resolve()
        self.db_path = self.root / "peers.db"
        self.port = _free_port()
        self.base = f"http://127.0.0.1:{self.port}"
        self.env = os.environ.copy()
        self.env.update(
            {
                "CLAUDE_PEERS_PORT": str(self.port),
                "CLAUDE_PEERS_HOST": "127.0.0.1",
                "CLAUDE_PEERS_DB": str(self.db_path),
                "CLAUDE_PEERS_HUB_TOKEN": TOKEN,
                "PEERS_UNANSWERED_THRESHOLD_MS": "1",
                "HUBBOT_CLI_PROBE_MOCK": MOCK_CLI_STATUS_JSON,
                "HUBBOT_WATCHDOG_INTERVAL_MS": "0",
            }
        )
        for key in ("HUBBOT_PROVIDER", "HUBBOT_AUTH_TYPE", "HUBBOT_MODEL", "HUBBOT_BASE_URL", "HUBBOT_API_KEY"):
            self.env.pop(key, None)
        self.env.update(self.env_overrides)
        self.broker = subprocess.Popen(
            ["bun", str(BROKER_PATH)],
            cwd=REPO_ROOT,
            env=self.env,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        self.mock_servers: list[MockLLMServer] = []
        try:
            _wait_for(self._health_ok, timeout=10.0, description="broker health")
        except Exception:
            self._stop_broker()
            raise

    def tearDown(self) -> None:
        self._stop_broker()
        for server in self.mock_servers:
            server.close()
        self.tmp.cleanup()

    def _stop_broker(self) -> None:
        if getattr(self, "broker", None) is not None and self.broker.poll() is None:
            self.broker.terminate()
            try:
                self.broker.wait(timeout=4)
            except subprocess.TimeoutExpired:
                self.broker.kill()
                self.broker.wait(timeout=2)

    def _health_ok(self) -> bool:
        try:
            with urllib.request.urlopen(f"{self.base}/health", timeout=0.4) as resp:
                return resp.status == 200
        except Exception:
            return False

    def request(
        self,
        method: str,
        path: str,
        body: dict[str, Any] | None = None,
        *,
        token: str | None = TOKEN,
    ) -> tuple[int, dict[str, Any]]:
        headers: dict[str, str] = {}
        if token is not None:
            headers["Authorization"] = f"Bearer {token}"
        data = None
        if body is not None:
            headers["Content-Type"] = "application/json"
            data = json.dumps(body).encode("utf-8")
        req = urllib.request.Request(f"{self.base}{path}", data=data, headers=headers, method=method)
        try:
            with urllib.request.urlopen(req, timeout=10) as resp:
                raw = resp.read().decode("utf-8", errors="replace")
                status = resp.status
        except urllib.error.HTTPError as exc:
            raw = exc.read().decode("utf-8", errors="replace")
            status = exc.code
        try:
            payload = json.loads(raw or "{}")
        except json.JSONDecodeError:
            payload = {"raw": raw}
        return status, payload

    def create_peer(self, alias: str, role: str = "bot", **extra: Any) -> str:
        status, payload = self.request(
            "POST",
            "/api/peers",
            {"alias": alias, "kind": "peer", "role": role, "summary": f"{alias} test peer", **extra},
        )
        self.assertEqual(status, 201, payload)
        peer_id = str(payload["id"])
        if role != "human":
            self.sqlite_exec("UPDATE peers SET status = 'online' WHERE id = ?", (peer_id,))
        return peer_id

    # -- OpenBot host + child agent fixtures -------------------------------
    # A server·host runtime (`kind: "openbot-host"`) with two child agent bots
    # whose aliases are raw `*-agent-<uuid>` codes and whose real names live in
    # `host_agents` (exactly how a real deployment looks).
    HOST_AGENTS = [{"id": "e7d1e4c4", "name": "헌터"}, {"id": "b2c3d4e5", "name": "비서"}]

    def register_host(self, alias: str = "OpenBot-Mac", agents: list[dict[str, Any]] | None = None) -> str:
        status, payload = self.request(
            "POST",
            "/register",
            {
                "pid": os.getpid(),
                "parent_pid": 1,
                "logical_name": alias,
                "cwd": f"/host/{alias}",
                "git_root": None,
                "tty": None,
                "summary": "OpenBot host runtime",
                "kind": "openbot-host",
                "agents": self.HOST_AGENTS if agents is None else agents,
            },
        )
        self.assertEqual(status, 200, payload)
        return str(payload["id"])

    def create_host_agent(self, host_id: str, agent_id: str, host_alias: str = "OpenBot-Mac") -> str:
        status, payload = self.request(
            "POST",
            "/api/peers",
            {
                "alias": f"{host_alias}-agent-{agent_id}",
                "kind": "openbot",
                "host_id": host_id,
                "agent_id": agent_id,
                "summary": f"managed openbot agent {agent_id}",
            },
        )
        self.assertEqual(status, 201, payload)
        return str(payload["id"])

    def host_fleet(self, host_alias: str = "OpenBot-Mac") -> dict[str, str]:
        """Host runtime + its two child agent bots (헌터 online, 비서 online)."""
        host_id = self.register_host(host_alias)
        hunter = self.create_host_agent(host_id, "e7d1e4c4", host_alias)
        assistant = self.create_host_agent(host_id, "b2c3d4e5", host_alias)
        return {"host": host_id, "hunter": hunter, "assistant": assistant}

    def peer_label(self, peer_id: str) -> str:
        for peer in self.request("GET", "/api/peers")[1]["peers"]:
            if peer["id"] == peer_id:
                return str(peer.get("display_name") or peer.get("alias") or peer_id)
        return peer_id

    def sqlite_exec(self, sql: str, params: tuple[Any, ...] = ()) -> None:
        conn = sqlite3.connect(self.db_path, timeout=5)
        try:
            conn.execute("PRAGMA busy_timeout=3000")
            conn.execute(sql, params)
            conn.commit()
        finally:
            conn.close()

    def sqlite_one(self, sql: str, params: tuple[Any, ...] = ()) -> Any:
        conn = sqlite3.connect(self.db_path, timeout=5)
        try:
            conn.execute("PRAGMA busy_timeout=3000")
            return conn.execute(sql, params).fetchone()
        finally:
            conn.close()

    def snapshot(self) -> dict[str, Any]:
        status, payload = self.request("GET", "/api/snapshot")
        self.assertEqual(status, 200, payload)
        return payload

    def memories(self, *, active_only: bool = False) -> list[dict[str, Any]]:
        query = "?active_only=1" if active_only else ""
        status, payload = self.request("GET", f"/api/hubbot/memories{query}")
        self.assertEqual(status, 200, payload)
        return list(payload.get("memories") or [])

    def user_memories(self, *, active_only: bool = False) -> list[dict[str, Any]]:
        """Operator-created memories only (startup auto-seeded defaults filtered out)."""
        return [m for m in self.memories(active_only=active_only) if m.get("source_bot") != "hubbot-default"]

    def messages(self, room_id: str = "direct:hubbot") -> list[dict[str, Any]]:
        status, payload = self.request("GET", f"/api/messages?room_id={urllib.parse.quote(room_id)}&limit=200")
        self.assertEqual(status, 200, payload)
        return list(payload.get("messages") or [])

    def send_to_hubbot(self, human_id: str, text: str) -> int:
        status, payload = self.request(
            "POST",
            "/api/messages",
            {"from_id": human_id, "to_id": "hubbot", "room_id": "direct:hubbot", "text": text},
        )
        self.assertEqual(status, 201, payload)
        return int(payload["id"])

    def wait_hub_reply(self, user_message_id: int, timeout: float = 10.0) -> dict[str, Any]:
        def find() -> dict[str, Any] | None:
            for message in self.messages():
                if message.get("from_id") == "hubbot" and message.get("reply_to_id") == user_message_id:
                    return message
            return None

        return _wait_for(find, timeout=timeout, description=f"HubBot reply to message {user_message_id}")

    def ask_hubbot(self, human_id: str, text: str, timeout: float = 10.0) -> dict[str, Any]:
        message_id = self.send_to_hubbot(human_id, text)
        return self.wait_hub_reply(message_id, timeout=timeout)

    def put_config(self, payload: dict[str, Any]) -> tuple[int, dict[str, Any]]:
        return self.request("PUT", "/api/hubbot/config", payload)

    def create_task(self, title: str, assignees: list[str], **extra: Any) -> dict[str, Any]:
        status, payload = self.request(
            "POST",
            "/api/tasks",
            {"title": title, "assignees": assignees, **extra},
        )
        self.assertEqual(status, 201, payload)
        return payload["task"]

    def create_memory(self, title: str, rule: str, **extra: Any) -> dict[str, Any]:
        status, payload = self.request(
            "POST",
            "/api/hubbot/memories",
            {"title": title, "rule": rule, **extra},
        )
        self.assertEqual(status, 201, payload)
        return payload["memory"]

    def scan(self, body: dict[str, Any] | None = None) -> dict[str, Any]:
        status, payload = self.request("POST", "/api/hubbot/watchdog/scan", body or {})
        self.assertEqual(status, 200, payload)
        return payload


class SnapshotAndConfigTests(HubBotOpsTestCase):
    def test_snapshot_carries_all_27_fields_and_ops_counts(self) -> None:
        snap = self.snapshot()
        hubbot = snap["hubbot"]
        self.assertEqual(set(hubbot.keys()), SNAPSHOT_HUBBOT_KEYS)
        self.assertEqual(len(hubbot.keys()), 27)
        self.assertTrue(hubbot["proactive_watchdog"])
        self.assertEqual(hubbot["stall_threshold_minutes"], 15)
        self.assertEqual(hubbot["needs_you_count"], 0)
        self.assertEqual(hubbot["active_memories_count"], SEEDED_DEFAULT_GUIDELINE_COUNT)
        self.assertEqual(hubbot["running_missions_count"], 0)
        # Existing contracts stay untouched.
        self.assertEqual(snap["peers"], [])
        self.assertEqual(snap["stats"]["peers_online"], 0)
        self.assertEqual(snap["stats"]["messages_total"], 0)

        human = self.create_peer("Owner", "human")
        bot = self.create_peer("OpsBot")
        self.create_memory("배포 규칙", "금요일 18시 이후 배포하지 않는다")
        self.create_task("진행 업무", [bot], status="in_progress", dispatch=False)
        self.sqlite_exec("UPDATE peers SET backend_status = 'degraded' WHERE id = ?", (bot,))
        status, payload = self.request(
            "POST",
            "/api/approvals",
            {"requester_id": bot, "title": "배포 승인", "summary": "확인 부탁드립니다"},
        )
        self.assertEqual(status, 201, payload)
        self.create_task("멈춘 업무", [bot], status="in_progress", dispatch=False)
        self.sqlite_exec("UPDATE tasks SET updated_at = '2020-01-01T00:00:00.000Z' WHERE title = '멈춘 업무'")

        snap = self.snapshot()
        hubbot = snap["hubbot"]
        self.assertEqual(hubbot["active_memories_count"], SEEDED_DEFAULT_GUIDELINE_COUNT + 1)
        self.assertGreaterEqual(hubbot["needs_you_count"], 2)
        self.assertIsNotNone(human)

    def test_config_round_trip_and_clamp(self) -> None:
        status, payload = self.put_config({"proactive_watchdog": False, "stall_threshold_minutes": 60})
        self.assertEqual(status, 200, payload)
        self.assertFalse(payload["config"]["proactive_watchdog"])
        self.assertEqual(payload["config"]["stall_threshold_minutes"], 60)

        status, payload = self.put_config({"stall_threshold_minutes": 500})
        self.assertEqual(status, 200, payload)
        self.assertEqual(payload["config"]["stall_threshold_minutes"], 240)
        status, payload = self.put_config({"stall_threshold_minutes": 1})
        self.assertEqual(status, 200, payload)
        self.assertEqual(payload["config"]["stall_threshold_minutes"], 5)

        snap = self.snapshot()
        self.assertFalse(snap["hubbot"]["proactive_watchdog"])
        self.assertEqual(snap["hubbot"]["stall_threshold_minutes"], 5)

    def test_dockerfile_copies_hubbot_ops_module(self) -> None:
        lines = (REPO_ROOT / "Dockerfile").read_text(encoding="utf-8").splitlines()
        self.assertIn("hubbot_ops.ts", lines[4])


class BriefingTests(HubBotOpsTestCase):
    def _fixture(self) -> dict[str, str]:
        human = self.create_peer("Owner", "human")
        bot = self.create_peer("StallBot")
        self.create_task("멈춘 업무", [bot], status="in_progress", dispatch=False)
        self.sqlite_exec("UPDATE tasks SET updated_at = '2020-01-01T00:00:00.000Z' WHERE id = 1")
        self.sqlite_exec(
            "UPDATE peers SET backend_status = 'degraded', backend_error = 'upstream 503' WHERE id = ?",
            (bot,),
        )
        status, payload = self.request(
            "POST",
            "/api/approvals",
            {"requester_id": bot, "title": "릴리스 승인", "summary": "확인 필요"},
        )
        self.assertEqual(status, 201, payload)
        status, payload = self.request(
            "POST",
            "/api/messages",
            {"from_id": human, "to_id": bot, "room_id": f"direct:{bot}", "text": "상태 알려줘"},
        )
        self.assertEqual(status, 201, payload)
        message_id = int(payload["id"])
        self.sqlite_exec(
            "UPDATE messages SET delivered = 1, from_kind = 'peer', sent_at = '2020-01-01T00:00:00.000Z' WHERE id = ?",
            (message_id,),
        )
        return {"human": human, "bot": bot}

    def test_briefing_reports_every_needs_you_signal(self) -> None:
        ids = self._fixture()
        status, payload = self.request("GET", "/api/hubbot/briefing")
        self.assertEqual(status, 200, payload)
        briefing = payload["briefing"]
        self.assertTrue(briefing["summary"].startswith("지금 확인 필요"))
        self.assertGreaterEqual(briefing["needs_you_count"], 4)

        self.assertEqual(len(briefing["pending_approvals"]), 1)
        approval = briefing["pending_approvals"][0]
        self.assertEqual(approval["peer_id"], ids["bot"])
        self.assertEqual(approval["title"], "릴리스 승인")

        self.assertEqual(len(briefing["stalled_tasks"]), 1)
        stalled = briefing["stalled_tasks"][0]
        self.assertEqual(stalled["title"], "멈춘 업무")
        self.assertEqual(stalled["assignees"], [ids["bot"]])
        self.assertGreaterEqual(stalled["idle_minutes"], 15)
        self.assertEqual(stalled["room_id"], "task:1")

        self.assertEqual(len(briefing["degraded_bots"]), 1)
        self.assertEqual(briefing["degraded_bots"][0]["backend_error"], "upstream 503")

        self.assertEqual(len(briefing["unanswered_rooms"]), 1)
        unanswered = briefing["unanswered_rooms"][0]
        self.assertEqual(unanswered["peer_id"], ids["bot"])
        self.assertEqual(unanswered["count"], 1)
        self.assertEqual(unanswered["room_id"], f"direct:{ids['bot']}")

        self.assertEqual(briefing["idle_bots"], [])

    def test_briefing_respects_stall_threshold_config(self) -> None:
        bot = self.create_peer("ThresholdBot")
        self.create_task("최근 업무", [bot], status="in_progress", dispatch=False)
        stale = (datetime.now(timezone.utc) - timedelta(minutes=60)).isoformat().replace("+00:00", "Z")
        self.sqlite_exec("UPDATE tasks SET updated_at = ? WHERE id = 1", (stale,))
        self.put_config({"stall_threshold_minutes": 240})
        status, payload = self.request("GET", "/api/hubbot/briefing")
        self.assertEqual(status, 200, payload)
        self.assertEqual(payload["briefing"]["stalled_tasks"], [])
        self.put_config({"stall_threshold_minutes": 5})
        status, payload = self.request("GET", "/api/hubbot/briefing")
        self.assertEqual(status, 200, payload)
        self.assertEqual(len(payload["briefing"]["stalled_tasks"]), 1)

    def test_empty_hub_briefing_is_quiet(self) -> None:
        status, payload = self.request("GET", "/api/hubbot/briefing")
        self.assertEqual(status, 200, payload)
        briefing = payload["briefing"]
        self.assertEqual(briefing["needs_you_count"], 0)
        self.assertEqual(briefing["pending_approvals"], [])
        self.assertEqual(briefing["stalled_tasks"], [])
        self.assertEqual(briefing["degraded_bots"], [])
        self.assertEqual(briefing["unanswered_rooms"], [])
        scan = self.scan()
        self.assertFalse(scan["posted"])
        self.assertEqual(scan["new_alerts_count"], 0)
        self.assertIsNone(scan["message"])
        self.assertEqual(self.messages(), [])


class WatchdogScanTests(HubBotOpsTestCase):
    def _degraded_hub(self) -> dict[str, str]:
        human = self.create_peer("Owner", "human")
        bot = self.create_peer("BrokenBot")
        self.sqlite_exec(
            "UPDATE peers SET backend_status = 'degraded', backend_error = 'socket hang up' WHERE id = ?",
            (bot,),
        )
        return {"human": human, "bot": bot}

    def test_scan_posts_once_then_cooldown_suppresses_duplicates(self) -> None:
        self._degraded_hub()
        first = self.scan()
        self.assertTrue(first["posted"])
        self.assertEqual(first["new_alerts_count"], 1)
        self.assertIsNotNone(first["message"])
        self.assertEqual(first["message"]["from_id"], "hubbot")
        self.assertIn("[선택지]", first["message"]["text"])
        self.assertIn("끊긴 봇 복구", first["message"]["text"])
        self.assertEqual(len(self.messages()), 1)

        second = self.scan()
        self.assertFalse(second["posted"])
        self.assertEqual(second["new_alerts_count"], 0)
        self.assertIsNone(second["message"])
        self.assertEqual(len(self.messages()), 1)

        forced = self.scan({"force": True})
        self.assertTrue(forced["posted"])
        self.assertGreaterEqual(forced["new_alerts_count"], 1)
        self.assertEqual(len(self.messages()), 2)

    def test_scan_without_post_never_writes_chat(self) -> None:
        self._degraded_hub()
        result = self.scan({"post_to_chat": False})
        self.assertFalse(result["posted"])
        self.assertEqual(result["new_alerts_count"], 1)
        self.assertIsNone(result["message"])
        self.assertEqual(self.messages(), [])

    def test_disabled_watchdog_stays_silent_until_forced(self) -> None:
        self._degraded_hub()
        self.put_config({"proactive_watchdog": False})
        result = self.scan()
        self.assertFalse(result["posted"])
        self.assertEqual(result["new_alerts_count"], 1)
        self.assertEqual(self.messages(), [])
        forced = self.scan({"force": True})
        self.assertTrue(forced["posted"])
        self.assertEqual(len(self.messages()), 1)

    def test_scan_uses_stalled_task_and_approval_signals(self) -> None:
        human = self.create_peer("Owner", "human")
        bot = self.create_peer("SlowBot")
        self.create_task("멈춘 업무", [bot], status="in_progress", dispatch=False)
        self.sqlite_exec("UPDATE tasks SET updated_at = '2020-01-01T00:00:00.000Z' WHERE id = 1")
        status, payload = self.request(
            "POST",
            "/api/approvals",
            {"requester_id": bot, "title": "검토 승인", "summary": "확인"},
        )
        self.assertEqual(status, 201, payload)
        result = self.scan()
        self.assertTrue(result["posted"])
        self.assertEqual(result["new_alerts_count"], 2)
        text = result["message"]["text"]
        self.assertIn("멈춤 의심", text)
        self.assertIn("승인 대기", text)
        snap = self.snapshot()
        self.assertGreaterEqual(snap["hubbot"]["needs_you_count"], 2)
        self.assertIsNotNone(human)


class SharedMemoryTests(HubBotOpsTestCase):
    def test_memory_crud_both_prefixes_and_parity_401(self) -> None:
        memory = self.create_memory("배포 규칙", "금요일 18시 이후 배포 금지", tags=["deploy"], source_bot="hubbot")
        self.assertEqual(memory["title"], "배포 규칙")
        self.assertEqual(memory["tags"], ["deploy"])
        self.assertTrue(memory["active"])

        status, payload = self.request("GET", "/api/hubbot/memories")
        self.assertEqual(status, 200, payload)
        self.assertEqual(len(self.memories()), SEEDED_DEFAULT_GUIDELINE_COUNT + 1)
        self.assertEqual(len(self.user_memories()), 1)

        status, payload = self.request("GET", "/hubbot/memories")
        self.assertEqual(status, 200, payload)
        self.assertEqual(payload["memories"][0]["id"], memory["id"])

        status, payload = self.request("PATCH", f"/api/hubbot/memories/{memory['id']}", {"active": False})
        self.assertEqual(status, 200, payload)
        self.assertFalse(payload["memory"]["active"])
        status, payload = self.request("GET", "/api/hubbot/memories?active_only=1")
        self.assertEqual(status, 200, payload)
        self.assertEqual(self.user_memories(active_only=True), [])
        self.assertEqual(len(payload["memories"]), SEEDED_DEFAULT_GUIDELINE_COUNT)

        status, payload = self.request("DELETE", f"/hubbot/memories/{memory['id']}")
        self.assertEqual(status, 200, payload)
        self.assertEqual(payload, {"ok": True, "deleted": True, "id": memory["id"]})
        status, payload = self.request("DELETE", f"/api/hubbot/memories/{memory['id']}")
        self.assertEqual(status, 404, payload)

        status, payload = self.request("POST", "/api/hubbot/memories", {"title": "", "rule": "x"})
        self.assertEqual(status, 400, payload)
        status, payload = self.request("POST", "/api/hubbot/memories", {"title": "t", "rule": "x" * 1001})
        self.assertEqual(status, 400, payload)

        for method, path in (
            ("GET", "/hubbot/memories"),
            ("GET", "/hubbot/briefing"),
            ("POST", "/hubbot/watchdog/scan"),
            ("GET", "/hubbot/missions"),
            ("POST", "/hubbot/missions/1/launch"),
            ("PATCH", "/hubbot/memories/1"),
            ("DELETE", "/hubbot/memories/1"),
        ):
            with self.subTest(path=path, method=method):
                status, payload = self.request(method, path, {} if method in ("POST", "PATCH") else None, token=None)
                self.assertEqual(status, 401, payload)
                self.assertEqual(payload.get("error"), "unauthorized")

    def test_stage1_rule_save_command_stores_memory(self) -> None:
        human = self.create_peer("Owner", "human")
        reply = self.ask_hubbot(human, "규칙 저장: 배포 규칙 | 금요일 18시 이후에는 배포하지 않는다")
        self.assertIn("공유 규칙을 저장", reply["text"])
        status, payload = self.request("GET", "/api/hubbot/memories")
        self.assertEqual(status, 200, payload)
        self.assertEqual(len(self.memories()), SEEDED_DEFAULT_GUIDELINE_COUNT + 1)
        memory = next(m for m in payload["memories"] if m["title"] == "배포 규칙")
        self.assertEqual(memory["title"], "배포 규칙")
        self.assertIn("금요일 18시 이후", memory["rule"])
        listed = self.ask_hubbot(human, "공유 규칙 보여줘")
        self.assertIn("배포 규칙", listed["text"])

    def test_memory_injected_once_into_hubbot_created_task(self) -> None:
        human = self.create_peer("Owner", "human")
        bot = self.create_peer("IdleBot")
        self.put_config({"confirm_before_action": False})
        memory = self.create_memory("배포 규칙", "금요일 18시 이후 배포 금지")
        self.ask_hubbot(human, "유휴 봇에 업무 배분")
        snap = self.snapshot()
        tasks = [task for task in snap["tasks"] if bot in (task.get("assignees") or [])]
        self.assertTrue(tasks, snap["tasks"])
        description = tasks[0]["description"]
        self.assertIn("[공유 운영 규칙]", description)
        self.assertIn(f"{memory['title']}: {memory['rule']}", description)
        self.assertEqual(description.count(memory["rule"]), 1)

    def test_memory_injected_into_autonomous_bot_message(self) -> None:
        human = self.create_peer("Owner", "human")
        bot = self.create_peer("PingBot")
        memory = self.create_memory("보고 규칙", "모든 완료 보고에는 변경 파일 목록을 포함한다")
        mock = MockLLMServer(
            responses=[
                _openai_tool_call("call_msg", "send_message_to_bot", {"bot_id": bot, "text": "상태 확인해줘"}),
                _openai_text("메시지를 보냈습니다."),
            ]
        )
        self.mock_servers.append(mock)
        status, payload = self.put_config(
            {
                "provider": "openai",
                "api_key": "sk-test-hubbot-ops-123456",
                "base_url": mock.base_url,
                "model": "gpt-test",
                "confirm_before_action": False,
            }
        )
        self.assertEqual(status, 200, payload)
        self.ask_hubbot(human, "핑봇에게 상태 확인 메시지를 보내줘", timeout=15.0)
        room_messages = self.messages(f"direct:{bot}")
        self.assertTrue(room_messages)
        text = room_messages[-1]["text"]
        self.assertIn("[공유 운영 규칙]", text)
        self.assertIn(memory["rule"], text)
        self.assertEqual(text.count(memory["rule"]), 1)


class MissionTests(HubBotOpsTestCase):
    def _mission_fixture(self) -> dict[str, Any]:
        human = self.create_peer("Owner", "human")
        first = self.create_peer("MissionBotA")
        second = self.create_peer("MissionBotB")
        memory = self.create_memory("검증 규칙", "변경 후에는 반드시 테스트를 실행한다")
        return {"human": human, "bots": [first, second], "memory": memory}

    def _create_mission(self, goal: str, **extra: Any) -> dict[str, Any]:
        status, payload = self.request("POST", "/api/hubbot/missions", {"goal": goal, **extra})
        self.assertEqual(status, 201, payload)
        return payload["mission"]

    def test_auto_plan_assigns_round_robin_bots(self) -> None:
        ids = self._mission_fixture()
        mission = self._create_mission("결제 화면 개선, 알림 문구 정리")
        self.assertEqual(mission["status"], "draft")
        self.assertEqual(len(mission["steps"]), 2)
        self.assertEqual(mission["steps"][0]["assignee_id"], ids["bots"][0])
        self.assertEqual(mission["steps"][1]["assignee_id"], ids["bots"][1])
        self.assertEqual(mission["progress"]["pending"], 2)
        self.assertTrue(all(step["task_id"] is None for step in mission["steps"]))

        status, payload = self.request("GET", "/hubbot/missions")
        self.assertEqual(status, 200, payload)
        self.assertEqual(payload["missions"][0]["id"], mission["id"])

    def test_mission_launch_creates_real_tasks_and_completes(self) -> None:
        ids = self._mission_fixture()
        mission = self._create_mission("결제 화면 개선, 알림 문구 정리")
        status, payload = self.request("POST", f"/api/hubbot/missions/{mission['id']}/launch", {})
        self.assertEqual(status, 200, payload)
        launched = payload["mission"]
        self.assertEqual(launched["status"], "running")
        self.assertEqual(launched["progress"]["in_progress"], 2)
        for step in launched["steps"]:
            self.assertIsNotNone(step["task_id"])
            self.assertEqual(step["room_id"], f"task:{step['task_id']}")

        snap = self.snapshot()
        self.assertEqual(snap["hubbot"]["running_missions_count"], 1)
        self.assertEqual(snap["hubbot"]["active_memories_count"], SEEDED_DEFAULT_GUIDELINE_COUNT + 1)
        task_ids = [step["task_id"] for step in launched["steps"]]
        tasks = {task["id"]: task for task in snap["tasks"]}
        rooms = {room["id"]: room for room in snap["rooms"]}
        for task_id in task_ids:
            self.assertIn(task_id, tasks)
            self.assertEqual(tasks[task_id]["status"], "in_progress")
            self.assertIn("[공유 운영 규칙]", tasks[task_id]["description"])
            self.assertIn(ids["memory"]["rule"], tasks[task_id]["description"])
            self.assertIn(f"task:{task_id}", rooms)

        for task_id in task_ids:
            status, payload = self.request("PATCH", f"/api/tasks/{task_id}", {"status": "done"})
            self.assertEqual(status, 200, payload)

        status, payload = self.request("GET", "/api/hubbot/missions")
        self.assertEqual(status, 200, payload)
        final = payload["missions"][0]
        self.assertEqual(final["status"], "completed")
        self.assertEqual(final["progress"]["done"], 2)
        self.assertIn("미션 완료", final["summary"])
        snap = self.snapshot()
        self.assertEqual(snap["hubbot"]["running_missions_count"], 0)
        reports = [message for message in self.messages() if "미션 완료" in message["text"]]
        self.assertEqual(len(reports), 1)
        self.assertIn("MissionBotA", reports[0]["text"])
        self.assertIn("MissionBotB", reports[0]["text"])
        self.assertIn("요약: 2/2 단계 완료", reports[0]["text"])
        self.assertIn("[선택지]", reports[0]["text"])

    def test_mission_cancel_marks_pending_steps(self) -> None:
        self._mission_fixture()
        mission = self._create_mission("문서 정리, 링크 점검")
        status, payload = self.request("POST", f"/api/hubbot/missions/{mission['id']}/cancel", {})
        self.assertEqual(status, 200, payload)
        self.assertEqual(payload["mission"]["status"], "cancelled")
        self.assertTrue(all(step["status"] == "cancelled" for step in payload["mission"]["steps"]))
        status, payload = self.request("POST", f"/api/hubbot/missions/{mission['id']}/launch", {})
        self.assertEqual(status, 400, payload)

    def test_stage1_mission_command_stages_then_launches(self) -> None:
        ids = self._mission_fixture()
        human = ids["human"]
        reply = self.ask_hubbot(human, "미션 시작: 랜딩페이지 리뉴얼")
        self.assertIn("미션 드래프트", reply["text"])
        self.assertIn("✅ 확인 · 바로 실행", reply["text"])
        status, payload = self.request("GET", "/api/hubbot/missions")
        self.assertEqual(status, 200, payload)
        mission = payload["missions"][0]
        self.assertEqual(mission["status"], "draft")

        confirmed = self.ask_hubbot(human, "✅ 확인 · 바로 실행")
        self.assertIn("실행", confirmed["text"])
        status, payload = self.request("GET", "/api/hubbot/missions")
        self.assertEqual(status, 200, payload)
        self.assertEqual(payload["missions"][0]["status"], "running")
        status, snapshot = self.request("GET", "/api/snapshot")
        self.assertEqual(status, 200, snapshot)
        self.assertEqual(snapshot["hubbot"]["running_missions_count"], 1)

        status, payload = self.request("POST", f"/api/hubbot/missions/{mission['id']}/cancel", {})
        self.assertEqual(status, 200, payload)


HOST_VS_AGENT_SCRIPT = """
import {{
  autoPlanMission,
  buildPeerLabelMap,
  listIdleBots,
  recommendIdleBot,
}} from {ops_path};
import {{
  classifyHubBotPeerCategory,
  hostAssignmentRejectionMessage,
  isAssignableWorkerBot,
  peerLabel,
}} from {engine_path};

const host = {{
  id: "host-mac",
  alias: "OpenBot-Mac",
  display_name: "OpenBot-Mac",
  name: "OpenBot-Mac",
  kind: "openbot-host",
  role: "openbot",
  status: "online",
  activity: "idle",
  summary: "OpenBot host runtime",
  active_tasks: 0,
  unanswered_count: 0,
}};
const hunter = {{
  id: "peer-hunter",
  alias: "OpenBot-Mac-agent-e7d1e4c4",
  agent_name: "헌터",
  display_name: "헌터",
  name: "헌터",
  kind: "openbot",
  role: "openbot",
  host_id: "host-mac",
  host_name: "OpenBot-Mac",
  status: "online",
  activity: "idle",
  summary: "Representative agent 헌터 on OpenBot-Mac",
  active_tasks: 0,
  unanswered_count: 0,
}};
const assistant = {{ ...hunter, id: "peer-assistant", alias: "OpenBot-Mac-agent-b2c3d4e5", agent_name: "비서", display_name: "비서", name: "비서", summary: "Representative agent 비서 on OpenBot-Mac" }};
const busy = {{ ...hunter, id: "peer-busy", alias: "BusyBot", agent_name: null, display_name: "BusyBot", name: "BusyBot", host_id: null, host_name: null, summary: "BusyBot test peer", active_tasks: 2 }};
const peers = [host, hunter, assistant, busy];
const labels = buildPeerLabelMap(peers);
const plan = autoPlanMission("결제 화면 개선, 알림 문구 정리, 배포 점검", peers);
console.log(JSON.stringify({{
  categories: peers.map((p) => classifyHubBotPeerCategory(p)),
  assignable: peers.filter(isAssignableWorkerBot).map((p) => p.id),
  labels: Object.fromEntries(labels),
  peerLabels: peers.map((p) => peerLabel(p)),
  idle: listIdleBots(peers).map((p) => p.id),
  idleWithCounts: listIdleBots(peers, new Map([["peer-hunter", 1]])).map((p) => p.id),
  recommended: recommendIdleBot(peers)?.id ?? null,
  recommendedAvoidingBusy: recommendIdleBot([host, busy])?.id ?? null,
  planAssignees: plan.map((s) => s.assignee_id),
  planNames: plan.map((s) => s.assignee_name),
  planTitles: plan.map((s) => s.title),
  rejection: hostAssignmentRejectionMessage(host, peers),
}}));
"""


class HostVsAgentBotTests(HubBotOpsTestCase):
    """Server·host runtimes must never look like assignable agent bots."""

    def _bun(self) -> dict[str, Any]:
        script = HOST_VS_AGENT_SCRIPT.format(
            ops_path=json.dumps(str(OPS_PATH)),
            engine_path=json.dumps(str(REPO_ROOT / "hubbot_engine.ts")),
        )
        return _run_bun_script(script)

    def test_pure_helpers_classify_and_plan_only_agent_bots(self) -> None:
        out = self._bun()
        self.assertEqual(out["categories"], ["host", "agent_bot", "agent_bot", "agent_bot"])
        self.assertNotIn("host-mac", out["assignable"])
        self.assertEqual(out["assignable"], ["peer-hunter", "peer-assistant", "peer-busy"])
        # Friendly labels only: the raw `*-agent-<uuid>` alias must never surface.
        self.assertEqual(out["peerLabels"][0], "OpenBot-Mac")
        self.assertEqual(out["peerLabels"][1], "헌터 (OpenBot-Mac)")
        self.assertNotIn("agent-e7d1e4c4", json.dumps(out))
        self.assertNotIn("agent-b2c3d4e5", json.dumps(out))
        self.assertIn(out["recommended"], {"peer-hunter", "peer-assistant"})
        # Only a host is left: no recommendation at all (never a host fallback).
        self.assertIsNone(out["recommendedAvoidingBusy"])
        self.assertNotIn("host-mac", out["idle"])
        self.assertNotIn("peer-busy", out["idle"])
        self.assertNotIn("peer-hunter", out["idleWithCounts"])
        self.assertNotIn("host-mac", out["planAssignees"])
        self.assertEqual(len(out["planAssignees"]), 3)
        self.assertTrue(all("agent-" not in name for name in out["planNames"]), out["planNames"])
        self.assertTrue(any("헌터" in name for name in out["planNames"]), out["planNames"])
        self.assertIn("서버·호스트", out["rejection"])
        self.assertIn("헌터", out["rejection"])
        self.assertIn("비서", out["rejection"])

    def test_briefing_idle_bots_exclude_host_runtimes(self) -> None:
        fleet = self.host_fleet()
        self.create_peer("PlainIdleBot")
        status, payload = self.request("GET", "/api/hubbot/briefing")
        self.assertEqual(status, 200, payload)
        briefing = payload["briefing"]
        idle_ids = {bot["id"] for bot in briefing["idle_bots"]}
        self.assertNotIn(fleet["host"], idle_ids)
        self.assertIn(fleet["hunter"], idle_ids)
        self.assertIn(fleet["assistant"], idle_ids)
        idle_names = {bot["name"] for bot in briefing["idle_bots"]}
        self.assertNotIn("OpenBot-Mac", idle_names)
        self.assertNotIn("OpenBot-Mac-agent-e7d1e4c4", idle_names)
        self.assertTrue(any("헌터" in name for name in idle_names), idle_names)

    def test_mission_auto_plan_never_assigns_a_host(self) -> None:
        fleet = self.host_fleet()
        status, payload = self.request("POST", "/api/hubbot/missions", {"goal": "결제 화면 개선, 알림 문구 정리"})
        self.assertEqual(status, 201, payload)
        mission = payload["mission"]
        assignees = [step["assignee_id"] for step in mission["steps"]]
        self.assertNotIn(fleet["host"], assignees)
        self.assertEqual(set(assignees), {fleet["hunter"], fleet["assistant"]})
        self.assertEqual(len(assignees), 2)
        names = [step["assignee_name"] for step in mission["steps"]]
        self.assertTrue(all("agent-" not in name for name in names), names)
        self.assertTrue(any("헌터" in name for name in names), names)

    def test_mission_rejects_explicit_host_assignee_with_child_bots(self) -> None:
        fleet = self.host_fleet()
        status, payload = self.request(
            "POST",
            "/api/hubbot/missions",
            {"goal": "결제 화면 개선", "steps": [{"title": "결제 화면 개선", "assignee_id": fleet["host"]}]},
        )
        self.assertEqual(status, 400, payload)
        message = str(payload.get("message") or payload.get("error") or "")
        self.assertIn("OpenBot-Mac", message)
        self.assertIn("서버·호스트", message)
        self.assertIn("헌터", message)
        self.assertIn("비서", message)
        self.assertIn("배정", message)
        self.assertNotIn("OpenBot-Mac-agent-e7d1e4c4", message)
        # Nothing was persisted.
        status, listed = self.request("GET", "/api/hubbot/missions")
        self.assertEqual(status, 200, listed)
        self.assertEqual(listed["missions"], [])

    def test_mission_launch_rejects_a_host_assignee(self) -> None:
        fleet = self.host_fleet()
        status, payload = self.request("POST", "/api/hubbot/missions", {"goal": "결제 화면 개선"})
        self.assertEqual(status, 201, payload)
        mission = payload["mission"]
        # Simulate a mission draft that was persisted with a host assignee.
        self.sqlite_exec(
            "UPDATE hubbot_missions SET steps_json = ? WHERE id = ?",
            (
                json.dumps([
                    {
                        "index": 1,
                        "title": "결제 화면 개선",
                        "instruction": "화면 개선",
                        "assignee_id": fleet["host"],
                        "assignee_name": "OpenBot-Mac",
                        "task_id": None,
                        "room_id": "",
                        "status": "pending",
                        "latest_update": "",
                    }
                ]),
                mission["id"],
            ),
        )
        status, payload = self.request("POST", f"/api/hubbot/missions/{mission['id']}/launch", {})
        self.assertEqual(status, 400, payload)
        self.assertIn("헌터", str(payload.get("message") or ""))
        status, tasks = self.request("GET", "/api/tasks")
        self.assertEqual(status, 200, tasks)
        self.assertEqual(tasks["tasks"], [])


class WorkingBotWatchdogTests(HubBotOpsTestCase):
    """Gate: an actively working bot must never be flagged as 미응답 / 멈춤."""

    def _pending_message(self, human: str, bot: str, text: str = "상태 알려줘") -> int:
        status, payload = self.request(
            "POST",
            "/api/messages",
            {"from_id": human, "to_id": bot, "room_id": f"direct:{bot}", "text": text},
        )
        self.assertEqual(status, 201, payload)
        message_id = int(payload["id"])
        self.sqlite_exec(
            "UPDATE messages SET delivered = 1, from_kind = 'peer', "
            "sent_at = '2020-01-01T00:00:00.000Z' WHERE id = ?",
            (message_id,),
        )
        return message_id

    def _briefing(self) -> dict[str, Any]:
        status, payload = self.request("GET", "/api/hubbot/briefing")
        self.assertEqual(status, 200, payload)
        return payload["briefing"]

    def _set_activity(self, peer_id: str, activity: str, updated_at: str | None) -> None:
        self.sqlite_exec(
            "UPDATE peers SET activity = ?, activity_updated_at = ? WHERE id = ?",
            (activity, updated_at, peer_id),
        )

    def test_working_peer_with_fresh_heartbeat_is_not_unanswered(self) -> None:
        human = self.create_peer("Owner", "human")
        bot = self.create_peer("BusyBot")
        self._pending_message(human, bot)
        now_iso = datetime.now(timezone.utc).isoformat().replace("+00:00", "Z")
        self._set_activity(bot, "working", now_iso)

        briefing = self._briefing()
        self.assertEqual(briefing["unanswered_rooms"], [])
        scan = self.scan({"post_to_chat": False})
        self.assertEqual(scan["new_alerts_count"], 0)

        # Idle again -> the same pending message must surface.
        self._set_activity(bot, "idle", None)
        briefing = self._briefing()
        self.assertEqual(len(briefing["unanswered_rooms"]), 1)
        self.assertEqual(briefing["unanswered_rooms"][0]["peer_id"], bot)

    def test_stale_working_heartbeat_is_unanswered_again(self) -> None:
        human = self.create_peer("Owner", "human")
        bot = self.create_peer("DeadBusyBot")
        self._pending_message(human, bot)
        # `working` but the heartbeat is far older than stall_threshold_minutes.
        self._set_activity(bot, "working", "2020-01-01T00:00:00.000Z")
        briefing = self._briefing()
        self.assertEqual([room["peer_id"] for room in briefing["unanswered_rooms"]], [bot])

    def test_working_peer_without_activity_timestamp_is_not_excluded_forever(self) -> None:
        human = self.create_peer("Owner", "human")
        bot = self.create_peer("LegacyBusyBot")
        self._pending_message(human, bot)
        # Legacy rows have activity='working' but no activity_updated_at: the
        # freshness fallback must be last_seen so a dead bot still surfaces.
        self.sqlite_exec(
            "UPDATE peers SET activity = 'working', activity_updated_at = NULL, "
            "last_seen = '2020-01-01T00:00:00.000Z' WHERE id = ?",
            (bot,),
        )
        briefing = self._briefing()
        self.assertEqual([room["peer_id"] for room in briefing["unanswered_rooms"]], [bot])

    def test_bot_to_bot_peer_rooms_are_excluded_from_unanswered(self) -> None:
        bot_a = self.create_peer("ChatterBotA")
        bot_b = self.create_peer("ChatterBotB")
        status, sent = self.request(
            "POST",
            "/send-message",
            {"from_id": bot_a, "to_id": bot_b, "text": "봇끼리 상태 공유"},
        )
        self.assertEqual(status, 200, sent)
        self.sqlite_exec(
            "UPDATE messages SET delivered = 1, sent_at = '2020-01-01T00:00:00.000Z' "
            "WHERE to_id = ? AND COALESCE(room_id, '') LIKE 'peer:%'",
            (bot_b,),
        )
        briefing = self._briefing()
        self.assertEqual(briefing["unanswered_rooms"], [])
        self.assertEqual(self.scan({"post_to_chat": False})["new_alerts_count"], 0)

    def test_working_peer_on_in_progress_task_is_not_stalled(self) -> None:
        bot = self.create_peer("LongRunner")
        self.create_task("장시간 실행 업무", [bot], status="in_progress", dispatch=False)
        self.sqlite_exec("UPDATE tasks SET updated_at = '2020-01-01T00:00:00.000Z' WHERE id = 1")
        now_iso = datetime.now(timezone.utc).isoformat().replace("+00:00", "Z")
        self._set_activity(bot, "working", now_iso)

        briefing = self._briefing()
        self.assertEqual(briefing["stalled_tasks"], [])

        # Stale working heartbeat -> the task is genuinely stalled again.
        self._set_activity(bot, "working", "2020-01-01T00:00:00.000Z")
        briefing = self._briefing()
        self.assertEqual(len(briefing["stalled_tasks"]), 1)
        self.assertEqual(briefing["stalled_tasks"][0]["id"], 1)

    def test_stalled_freshness_falls_back_to_last_seen_without_activity_timestamp(self) -> None:
        # Exercised directly against the ops module: the live broker's presence
        # sweep rewrites `working` -> `idle` when activity_updated_at is absent,
        # so the last_seen fallback can only be proven at the unit boundary.
        script = f"""
import {{ Database }} from "bun:sqlite";
import {{ HubBotOps, ensureHubBotOpsSchema }} from "{OPS_PATH.resolve().as_uri()}";

const now = Date.now();
const fresh = new Date(now - 60_000).toISOString();
const stale = "2020-01-01T00:00:00.000Z";
const task = {{
  id: 7,
  title: "긴 작업",
  status: "in_progress",
  assignees: ["bot1"],
  room_id: "task:7",
  latest_update: "",
  updated_at: stale,
}};
const basePeer = {{
  id: "bot1",
  alias: "Bot",
  name: "Bot",
  kind: "peer",
  role: "bot",
  status: "online",
  activity: "working",
  active_tasks: 1,
  unanswered_count: 0,
  is_host_container: false,
}};
function briefingFor(peer) {{
  const host = {{
    listPeers() {{ return [peer]; }},
    listTasks() {{ return [task]; }},
    listPendingApprovals() {{ return []; }},
    listUnansweredRooms() {{ return []; }},
    postToHubChat() {{ return {{ id: 1, from_id: "hubbot", text: "", created_at: "" }}; }},
    broadcastSnapshot() {{}},
    getWatchdogConfig() {{ return {{ proactive_watchdog: true, stall_threshold_minutes: 15, watchdog_cooldown_minutes: 30 }}; }},
    createMissionTask() {{ return {{ task_id: 1, room_id: "task:1" }}; }},
  }};
  const db = new Database(":memory:");
  ensureHubBotOpsSchema(db);
  return new HubBotOps(db, host).computeBriefing(now).stalled_tasks.length;
}}
console.log(JSON.stringify({{
  freshLastSeenOnly: briefingFor({{ ...basePeer, activity_updated_at: null, last_seen: fresh }}),
  staleLastSeenOnly: briefingFor({{ ...basePeer, activity_updated_at: null, last_seen: stale }}),
  freshActivityStamp: briefingFor({{ ...basePeer, activity_updated_at: fresh, last_seen: stale }}),
  staleActivityStamp: briefingFor({{ ...basePeer, activity_updated_at: stale, last_seen: fresh }}),
  idlePeer: briefingFor({{ ...basePeer, activity: "idle", activity_updated_at: fresh, last_seen: fresh }}),
}}));
"""
        result = _run_bun_script(script)
        self.assertEqual(result["freshLastSeenOnly"], 0, result)
        self.assertEqual(result["staleLastSeenOnly"], 1, result)
        self.assertEqual(result["freshActivityStamp"], 0, result)
        self.assertEqual(result["staleActivityStamp"], 1, result)
        self.assertEqual(result["idlePeer"], 1, result)


class AnsweredOngoingTaskNotStalledTests(HubBotOpsTestCase):
    """Ongoing `in_progress` tasks the bot ALREADY answered are not 멈춤 의심.

    Humans own task completion, so an answered task stays `in_progress` until the
    human closes it. That must never light the 확인 필요 banner forever.
    """

    def _briefing(self) -> dict[str, Any]:
        status, payload = self.request("GET", "/api/hubbot/briefing")
        self.assertEqual(status, 200, payload)
        return payload["briefing"]

    def _fixture(self) -> dict[str, Any]:
        human = self.create_peer("Owner", "human")
        bot = self.create_peer("GrokBot")
        task = self.create_task("peers-bridge 홍보", [bot], status="in_progress", dispatch=False)
        return {"human": human, "bot": bot, "task_id": int(task["id"])}

    def _bot_reply(self, bot: str, human: str, task_id: int, text: str = "홍보 문구 초안 완료했습니다.") -> int:
        status, payload = self.request(
            "POST",
            "/api/messages",
            {"from_id": bot, "to_id": human, "room_id": f"task:{task_id}", "text": text},
        )
        self.assertEqual(status, 201, payload)
        return int(payload["id"])

    def _idle_bot(self, bot: str) -> None:
        self.sqlite_exec(
            "UPDATE peers SET status = 'online', activity = 'idle', activity_updated_at = NULL WHERE id = ?",
            (bot,),
        )

    def _make_task_stale(self, task_id: int, minutes: int = 74) -> str:
        stale = (datetime.now(timezone.utc) - timedelta(minutes=minutes)).isoformat().replace("+00:00", "Z")
        self.sqlite_exec("UPDATE tasks SET updated_at = ? WHERE id = ?", (stale, task_id))
        return stale

    def _last_update(self, task_id: int) -> dict[str, Any]:
        raw = self.sqlite_one("SELECT updates_json, responded_json, status FROM tasks WHERE id = ?", (task_id,))
        self.assertIsNotNone(raw)
        updates = json.loads(raw[0] or "[]")
        self.assertTrue(updates, raw)
        return updates[-1]

    def test_already_answered_ongoing_task_is_not_flagged_as_stalled(self) -> None:
        ids = self._fixture()
        self._bot_reply(ids["bot"], ids["human"], ids["task_id"])
        self._idle_bot(ids["bot"])
        self._make_task_stale(ids["task_id"])

        last = self._last_update(ids["task_id"])
        self.assertEqual(last["kind"], "reply")
        self.assertEqual(last["by"], ids["bot"])
        # The task intentionally stays open until the human closes it.
        self.assertEqual(self.sqlite_one("SELECT status FROM tasks WHERE id = ?", (ids["task_id"],))[0], "in_progress")

        briefing = self._briefing()
        self.assertEqual(briefing["stalled_tasks"], [], briefing)
        self.assertEqual(briefing["needs_you_count"], 0, briefing)
        self.assertEqual(briefing["unanswered_rooms"], [], briefing)
        scan = self.scan({"post_to_chat": False})
        self.assertEqual(scan["new_alerts_count"], 0, scan)

    def test_human_followup_without_reply_is_flagged_again(self) -> None:
        ids = self._fixture()
        self._bot_reply(ids["bot"], ids["human"], ids["task_id"])
        self._idle_bot(ids["bot"])
        self._make_task_stale(ids["task_id"])
        self.assertEqual(self._briefing()["stalled_tasks"], [])

        status, payload = self.request(
            "POST",
            f"/api/tasks/{ids['task_id']}/followup",
            {"from_id": ids["human"], "text": "그 카피 좀 더 짧게 다시 써주세요"},
        )
        self.assertEqual(status, 201, payload)
        # The follow-up is dispatched but the bot does not answer for >15m.
        self.sqlite_exec(
            "UPDATE messages SET delivered = 1, from_kind = 'peer', sent_at = '2020-01-01T00:00:00.000Z' "
            "WHERE room_id = ? AND from_id = ?",
            (f"task:{ids['task_id']}", ids["human"]),
        )
        self._make_task_stale(ids["task_id"])

        last = self._last_update(ids["task_id"])
        self.assertEqual(last["kind"], "followup")

        briefing = self._briefing()
        self.assertEqual(len(briefing["stalled_tasks"]), 1, briefing)
        self.assertEqual(briefing["stalled_tasks"][0]["id"], ids["task_id"])
        self.assertEqual(briefing["stalled_tasks"][0]["room_id"], f"task:{ids['task_id']}")
        self.assertGreaterEqual(briefing["needs_you_count"], 1, briefing)

    def test_replied_task_with_stale_working_bot_is_still_flagged(self) -> None:
        # A genuinely hung mid-turn bot (`working` with a heartbeat older than the
        # stall threshold) stays stalled even after an earlier reply. Proven at the
        # ops-module boundary: the live broker's presence sweep rewrites stale
        # `working` to `idle` before the next briefing.
        script = f"""
import {{ Database }} from "bun:sqlite";
import {{ HubBotOps, ensureHubBotOpsSchema }} from "{OPS_PATH.resolve().as_uri()}";

const now = Date.now();
const stale = "2020-01-01T00:00:00.000Z";
const fresh = new Date(now - 60_000).toISOString();
const baseTask = {{
  id: 3,
  title: "peers-bridge 홍보",
  status: "in_progress",
  assignees: ["bot1"],
  room_id: "task:3",
  latest_update: "홍보 문구 초안 완료했습니다.",
  updated_at: stale,
}};
const repliedTask = {{
  ...baseTask,
  last_update_kind: "reply",
  last_update_by: "bot1",
  responded: ["bot1"],
  has_unanswered_human_message: false,
}};
const basePeer = {{
  id: "bot1",
  alias: "Grok Bot",
  name: "Grok Bot",
  kind: "peer",
  role: "bot",
  status: "online",
  activity: "idle",
  active_tasks: 0,
  unanswered_count: 0,
  is_host_container: false,
}};
function stalled(task, peer) {{
  const host = {{
    listPeers() {{ return [peer]; }},
    listTasks() {{ return [task]; }},
    listPendingApprovals() {{ return []; }},
    listUnansweredRooms() {{ return []; }},
    postToHubChat() {{ return {{ id: 1, from_id: "hubbot", text: "", created_at: "" }}; }},
    broadcastSnapshot() {{}},
    getWatchdogConfig() {{ return {{ proactive_watchdog: true, stall_threshold_minutes: 15, watchdog_cooldown_minutes: 30 }}; }},
    createMissionTask() {{ return {{ task_id: 1, room_id: "task:1" }}; }},
  }};
  const db = new Database(":memory:");
  ensureHubBotOpsSchema(db);
  return new HubBotOps(db, host).computeBriefing(now).stalled_tasks.length;
}}
console.log(JSON.stringify({{
  answeredReply: stalled(repliedTask, {{ ...basePeer }}),
  answeredAdminNote: stalled(
    {{ ...baseTask, last_update_kind: "note", last_update_by: "dashboard", responded: ["bot1"], has_unanswered_human_message: false }},
    {{ ...basePeer }},
  ),
  humanFollowup: stalled(
    {{ ...baseTask, last_update_kind: "followup", last_update_by: "human1", responded: [], has_unanswered_human_message: true }},
    {{ ...basePeer }},
  ),
  answeredButUnansweredHumanMessage: stalled(
    {{ ...repliedTask, has_unanswered_human_message: true }},
    {{ ...basePeer }},
  ),
  answeredButStaleWorking: stalled(
    repliedTask,
    {{ ...basePeer, activity: "working", activity_updated_at: stale, last_seen: stale }},
  ),
  answeredButFreshWorking: stalled(
    repliedTask,
    {{ ...basePeer, activity: "working", activity_updated_at: fresh, last_seen: fresh }},
  ),
  noReplyYet: stalled(
    {{ ...baseTask, last_update_kind: "created", last_update_by: "human1", responded: [] }},
    {{ ...basePeer }},
  ),
}}));
"""
        result = _run_bun_script(script)
        self.assertEqual(result["answeredReply"], 0, result)
        self.assertEqual(result["answeredAdminNote"], 0, result)
        self.assertEqual(result["humanFollowup"], 1, result)
        self.assertEqual(result["answeredButUnansweredHumanMessage"], 1, result)
        self.assertEqual(result["answeredButStaleWorking"], 1, result)
        self.assertEqual(result["answeredButFreshWorking"], 0, result)
        self.assertEqual(result["noReplyYet"], 1, result)


class WatchdogGlobalQuietTests(HubBotOpsTestCase):
    """Global quiet window: a burst of *brand-new* signals still cannot page
    the CEO more often than HUBBOT_WATCHDOG_GLOBAL_COOLDOWN_MINUTES."""

    env_overrides = {
        "HUBBOT_WATCHDOG_GLOBAL_COOLDOWN_MINUTES": "30",
        "HUBBOT_WATCHDOG_COOLDOWN_MINUTES": "240",
    }

    def test_brand_new_alert_within_global_quiet_window_is_held_until_forced(self) -> None:
        bot = self.create_peer("QuietBot")
        self.sqlite_exec(
            "UPDATE peers SET backend_status = 'degraded', backend_error = 'socket hang up' WHERE id = ?",
            (bot,),
        )
        first = self.scan()
        self.assertTrue(first["posted"])
        self.assertEqual(first["new_alerts_count"], 1)
        self.assertEqual(len(self.messages()), 1)

        # A brand-new, never-seen signal (fresh approval) lands inside the window.
        status, payload = self.request(
            "POST",
            "/api/approvals",
            {"requester_id": bot, "title": "새 승인", "summary": "확인 필요"},
        )
        self.assertEqual(status, 201, payload)

        held = self.scan()
        self.assertFalse(held["posted"], held)
        self.assertGreaterEqual(held["new_alerts_count"], 1)
        self.assertIsNone(held["message"])
        # Suppression must NOT consume the alert: exactly one chat post exists.
        self.assertEqual(len(self.messages()), 1)

        forced = self.scan({"force": True})
        self.assertTrue(forced["posted"], forced)
        self.assertGreaterEqual(forced["new_alerts_count"], 1)
        self.assertEqual(len(self.messages()), 2)


class WatchdogHeaderCountTests(HubBotOpsTestCase):
    """The header count must match the bullets below it.

    This gate is about the *per-alert* cooldown differential (one cooled-down
    alert + one fresh alert in the same scan), so the global quiet window is
    disabled here; `WatchdogGlobalQuietTests` covers the window itself.
    """

    env_overrides = {"HUBBOT_WATCHDOG_GLOBAL_COOLDOWN_MINUTES": "0"}

    def test_watchdog_header_count_matches_displayed_fresh_alerts(self) -> None:
        bot = self.create_peer("HeaderBot")
        self.sqlite_exec(
            "UPDATE peers SET backend_status = 'degraded', backend_error = 'socket hang up' WHERE id = ?",
            (bot,),
        )
        first = self.scan()
        self.assertTrue(first["posted"])
        self.assertEqual(first["new_alerts_count"], 1)

        # A second, brand-new signal while the first is still cooling down.
        status, payload = self.request(
            "POST",
            "/api/approvals",
            {"requester_id": bot, "title": "새 승인", "summary": "확인 필요"},
        )
        self.assertEqual(status, 201, payload)

        second = self.scan()
        self.assertTrue(second["posted"])
        self.assertEqual(second["new_alerts_count"], 1)
        # needs_you_count still counts BOTH signals for snapshot/briefing callers.
        self.assertEqual(second["briefing"]["needs_you_count"], 2)
        text = second["message"]["text"]
        header = next(line for line in text.splitlines() if line.startswith("🐝"))
        bullets = [line for line in text.splitlines() if line.startswith("• ") and "그 외" not in line]
        self.assertIn("1건이에요", header)
        self.assertEqual(len(bullets), 1, text)


DONE_TASK_HISTORY_ENGINE_SCRIPT = """
import {{
  HubBotEngine,
  actionFromToolCallForTest,
  clampHubBotTaskListLimit,
  evaluateHubBotAction,
  normalizeHubBotTaskStatusFilter,
}} from {engine_path};

const tasks = [
  {{ id: 1, title: "배포 점검", status: "in_progress", assignees: ["peer-a"] }},
  {{ id: 2, title: "문서 정리", status: "done", assignees: ["peer-a"] }},
  {{ id: 3, title: "리뷰 대기", status: "review", assignees: [] }},
  {{ id: 4, title: "이전 완료", status: "done", assignees: ["peer-b"] }},
];
const host = {{
  listPeers: () => [],
  listTasks: () => tasks,
  getHiddenTaskRoomIds: () => ["task:2"],
}};
const engine = new HubBotEngine(host as any);
const format = (botId: string | null, status: any, limit: any) =>
  (engine as any).formatTasks(botId, status, limit) as string;
console.log(JSON.stringify({{
  active: format(null, "active", 12),
  done: format(null, "done", 12),
  all: format(null, "all", 12),
  review: format(null, "review", 12),
  limitOne: format(null, "done", 1),
  botFiltered: format("peer-a", "done", 12),
  unknownStatus: format(null, "nonsense", 12),
  parsedDone: actionFromToolCallForTest("list_tasks", JSON.stringify({{ status: "done", limit: 3 }})),
  parsedDefault: actionFromToolCallForTest("list_tasks", "{{}}"),
  parsedHide: actionFromToolCallForTest("hide_task_room", JSON.stringify({{ task_id: 2 }})),
  parsedHideDone: actionFromToolCallForTest("hide_done_task_rooms", "{{}}"),
  clamped: [clampHubBotTaskListLimit(0), clampHubBotTaskListLimit(999), clampHubBotTaskListLimit(undefined)],
  normalized: [normalizeHubBotTaskStatusFilter("DONE"), normalizeHubBotTaskStatusFilter("bogus")],
  gate: {{
    bulkStage: evaluateHubBotAction({{ type: "hide_done_task_rooms" }}, true, false, host as any),
    bulkExec: evaluateHubBotAction({{ type: "hide_done_task_rooms" }}, true, true, host as any),
    bulkNoGate: evaluateHubBotAction({{ type: "hide_done_task_rooms" }}, false, false, host as any),
    doneExec: evaluateHubBotAction({{ type: "hide_task_room", task_id: 2 }}, true, true, host as any),
    activeDenied: evaluateHubBotAction({{ type: "hide_task_room", task_id: 1 }}, true, true, host as any),
    missingDenied: evaluateHubBotAction({{ type: "hide_task_room", task_id: 999 }}, false, false, host as any),
  }},
}}));
"""


class DoneTaskHistoryAndHideToolsTests(HubBotOpsTestCase):
    """HubBot must see done-task history and be able to hide finished task rooms."""

    def _use_mock_llm(self, mock: MockLLMServer, *, confirm_before_action: bool) -> None:
        status, payload = self.put_config(
            {
                "provider": "openai",
                "api_key": "sk-test-hubbot-done-tasks-123456",
                "base_url": mock.base_url,
                "model": "gpt-test",
                "confirm_before_action": confirm_before_action,
            }
        )
        self.assertEqual(status, 200, payload)

    def _mock(self, responses: list[dict[str, Any]]) -> MockLLMServer:
        mock = MockLLMServer(responses=responses)
        self.mock_servers.append(mock)
        return mock

    def _hidden_room_ids(self) -> list[str]:
        status, payload = self.request("GET", "/api/rooms/hidden")
        self.assertEqual(status, 200, payload)
        return list(payload.get("hidden_room_ids") or [])

    def _tool_result(self, mock: MockLLMServer, index: int) -> str:
        body = mock.requests[index]
        messages = body.get("messages") or []
        tool_messages = [msg for msg in messages if msg.get("role") == "tool"]
        self.assertTrue(tool_messages, body)
        return str(tool_messages[-1].get("content") or "")

    def test_engine_status_filter_limit_and_hidden_annotation(self) -> None:
        script = DONE_TASK_HISTORY_ENGINE_SCRIPT.format(
            engine_path=json.dumps(str(REPO_ROOT / "hubbot_engine.ts")),
        )
        out = _run_bun_script(script)

        active = out["active"]
        self.assertIn("진행 중 업무 2건", active)
        self.assertIn("#1 [in_progress]", active)
        self.assertIn("#3 [review]", active)
        self.assertNotIn("#2", active)
        self.assertNotIn("#4", active)

        done = out["done"]
        self.assertIn("완료 업무 2건", done)
        self.assertIn("#2 [done] (숨김됨) 문서 정리", done)
        self.assertIn("#4 [done] 이전 완료", done)
        self.assertNotIn("#1", done)
        self.assertNotIn("#3", done)

        all_tasks = out["all"]
        for task_id in ("#1", "#2", "#3", "#4"):
            self.assertIn(task_id, all_tasks)
        self.assertIn("전체 업무 4건", all_tasks)

        review = out["review"]
        self.assertIn("#3 [review]", review)
        self.assertNotIn("#1", review)
        self.assertNotIn("#2", review)

        limit_one = out["limitOne"]
        self.assertIn("#2 [done]", limit_one)
        self.assertNotIn("#4", limit_one)
        self.assertIn("… 외 1건 (limit 1)", limit_one)

        bot_filtered = out["botFiltered"]
        self.assertIn("#2 [done]", bot_filtered)
        self.assertNotIn("#4", bot_filtered)

        # Unknown model-supplied status degrades to the backward-compatible default.
        self.assertEqual(out["unknownStatus"], active)
        self.assertEqual(out["normalized"], ["done", "active"])
        self.assertEqual(out["clamped"], [12, 50, 12])
        self.assertEqual(
            out["parsedDone"],
            {"type": "list_tasks", "bot_id": None, "status": "done", "limit": 3},
        )
        self.assertEqual(
            out["parsedDefault"],
            {"type": "list_tasks", "bot_id": None, "status": "active", "limit": 12},
        )
        self.assertEqual(out["parsedHide"], {"type": "hide_task_room", "task_id": 2})
        self.assertEqual(out["parsedHideDone"], {"type": "hide_done_task_rooms"})

        gate = out["gate"]
        self.assertEqual(gate["bulkStage"], "require_confirmation")
        self.assertEqual(gate["bulkExec"], "allow")
        self.assertEqual(gate["bulkNoGate"], "allow")
        self.assertEqual(gate["doneExec"], "allow")
        self.assertEqual(gate["activeDenied"], "deny")
        self.assertEqual(gate["missingDenied"], "deny")

    def test_list_tasks_done_history_default_and_all_over_http(self) -> None:
        human = self.create_peer("Owner", "human")
        bot = self.create_peer("HistoryBot")
        done = self.create_task("완료된 문서 정리", [bot], status="done")
        active = self.create_task("진행 중 배포 점검", [bot], status="in_progress")
        mock = self._mock(
            responses=[
                _openai_tool_call("c1", "list_tasks", {}),
                _openai_text("기본 목록입니다."),
                _openai_tool_call("c2", "list_tasks", {"status": "done"}),
                _openai_text("완료 목록입니다."),
                _openai_tool_call("c3", "list_tasks", {"status": "all", "limit": 1}),
                _openai_text("전체 목록입니다."),
                _openai_tool_call("c4", "list_tasks", {"status": "done"}),
                _openai_text("완료 목록입니다."),
            ]
        )
        self._use_mock_llm(mock, confirm_before_action=False)

        self.ask_hubbot(human, "업무 목록 보여줘", timeout=15.0)
        self.ask_hubbot(human, "완료된 업무 이력 보여줘", timeout=15.0)
        self.ask_hubbot(human, "전체 업무 보여줘", timeout=15.0)

        # Default (`active`) stays 100% backward-compatible: done rooms are hidden.
        default_tool = self._tool_result(mock, 1)
        self.assertIn(active["title"], default_tool)
        self.assertNotIn(done["title"], default_tool)

        done_tool = self._tool_result(mock, 3)
        self.assertIn("완료 업무", done_tool)
        self.assertIn(done["title"], done_tool)
        self.assertNotIn(active["title"], done_tool)

        all_tool = self._tool_result(mock, 5)
        self.assertIn("전체 업무 2건", all_tool)
        self.assertIn("limit 1", all_tool)

        # Hidden room annotation flows from the hub's room preferences into the listing.
        status, payload = self.request(
            "PUT",
            "/api/rooms/hidden",
            {"hidden_room_ids": [f"task:{done['id']}"]},
        )
        self.assertEqual(status, 200, payload)
        self.ask_hubbot(human, "완료된 업무 이력 다시 보여줘", timeout=15.0)
        annotated = self._tool_result(mock, 7)
        self.assertIn(f"#{done['id']} [done] (숨김됨)", annotated)

    def test_hide_task_room_requires_confirmation_then_hides_done_room(self) -> None:
        human = self.create_peer("Owner", "human")
        bot = self.create_peer("DoneBot")
        done = self.create_task("완료된 배포 보고", [bot], status="done")
        active = self.create_task("진행 중 작업", [bot], status="in_progress")
        mock = self._mock(
            responses=[
                _openai_tool_call("c1", "hide_task_room", {"task_id": done["id"]}),
            ]
        )
        self._use_mock_llm(mock, confirm_before_action=True)

        preview = self.ask_hubbot(human, "완료된 업무방 숨겨줘", timeout=15.0)
        self.assertIn("실행 전 확인", preview["text"])
        self.assertIn("완료된 배포 보고", preview["text"])
        self.assertIn(f"task:{done['id']}", preview["text"])
        self.assertEqual(self._hidden_room_ids(), [])

        confirmed = self.ask_hubbot(human, "✅ 확인 · 바로 실행", timeout=15.0)
        self.assertIn("숨겼습니다", confirmed["text"])
        hidden = self._hidden_room_ids()
        self.assertEqual(hidden, [f"task:{done['id']}"])
        self.assertNotIn(f"task:{active['id']}", hidden)

        # Idempotent: hiding the same done room again still needs the gate and adds nothing.
        mock.responses = [
            _openai_tool_call("c2", "hide_task_room", {"task_id": done["id"]}),
        ]
        re_preview = self.ask_hubbot(human, "완료된 업무방 다시 숨겨줘", timeout=15.0)
        self.assertIn("실행 전 확인", re_preview["text"])
        again = self.ask_hubbot(human, "✅ 확인 · 바로 실행", timeout=15.0)
        self.assertIn("이미 숨김 상태", again["text"])
        self.assertEqual(self._hidden_room_ids(), [f"task:{done['id']}"])

    def test_hide_task_room_refuses_unfinished_or_missing_task(self) -> None:
        human = self.create_peer("Owner", "human")
        bot = self.create_peer("ActiveBot")
        active = self.create_task("아직 진행 중인 작업", [bot], status="in_progress")
        mock = self._mock(
            responses=[
                _openai_tool_call("c1", "hide_task_room", {"task_id": active["id"]}),
                _openai_text("숨길 수 없습니다."),
                _openai_tool_call("c2", "hide_task_room", {"task_id": 999}),
                _openai_text("업무를 찾을 수 없습니다."),
            ]
        )
        self._use_mock_llm(mock, confirm_before_action=False)

        self.ask_hubbot(human, "진행 중 업무방 숨겨줘", timeout=15.0)
        unfinished_result = self._tool_result(mock, 1)
        self.assertIn("완료(done) 상태가 아니어서", unfinished_result)
        self.assertIn("in_progress", unfinished_result)
        self.assertEqual(self._hidden_room_ids(), [])

        self.ask_hubbot(human, "없는 업무방 숨겨줘", timeout=15.0)
        missing_result = self._tool_result(mock, 3)
        self.assertIn("찾을 수 없습니다", missing_result)
        self.assertEqual(self._hidden_room_ids(), [])

        status, payload = self.request("GET", "/api/tasks")
        self.assertEqual(status, 200, payload)
        self.assertIn(active["id"], {task["id"] for task in payload["tasks"]})

    def test_hide_done_task_rooms_bulk_hides_only_completed_rooms(self) -> None:
        human = self.create_peer("Owner", "human")
        bot = self.create_peer("BulkBot")
        done_a = self.create_task("완료 A", [bot], status="done")
        done_b = self.create_task("완료 B", [bot], status="done")
        active = self.create_task("진행 중 C", [bot], status="in_progress")
        mock = self._mock(
            responses=[
                _openai_tool_call("c1", "hide_done_task_rooms", {}),
                _openai_text("완료 업무방을 숨겼습니다."),
                _openai_tool_call("c2", "hide_done_task_rooms", {}),
                _openai_text("숨길 완료 업무방이 없습니다."),
            ]
        )
        self._use_mock_llm(mock, confirm_before_action=False)

        self.ask_hubbot(human, "완료된 업무방 전부 숨겨줘", timeout=15.0)
        hidden = self._hidden_room_ids()
        self.assertEqual(
            sorted(hidden),
            sorted([f"task:{done_a['id']}", f"task:{done_b['id']}"]),
        )
        self.assertNotIn(f"task:{active['id']}", hidden)

        # Bulk hide is idempotent and never hides the active room.
        self.ask_hubbot(human, "완료된 업무방 또 숨겨줘", timeout=15.0)
        self.assertEqual(sorted(self._hidden_room_ids()), sorted(hidden))
        second_tool = self._tool_result(mock, 3)
        self.assertIn("새로 숨길 완료 업무방이 없습니다", second_tool)


BROADCAST_AND_CARD_ENGINE_SCRIPT = """
import {
  HUBBOT_TOOLS,
  actionFromToolCallForTest,
  coalesceHubBotToolActions,
  evaluateHubBotAction,
  formatHubBotCardBlock,
  parseHubBotCardBlock,
  resolveHubBotBroadcast,
} from __ENGINE_PATH__;

const peers = [
  { id: "hubbot", kind: "hubbot", role: "assistant", status: "online", active_tasks: 0, unanswered_count: 0 },
  { id: "human-1", kind: "peer", role: "human", status: "online", active_tasks: 0, unanswered_count: 0 },
  { id: "host-1", kind: "openbot-host", status: "online", active_tasks: 0, unanswered_count: 0 },
  { id: "bot-online-a", kind: "openbot", host_id: "host-1", status: "online", active_tasks: 0, unanswered_count: 0, display_name: "헌터" },
  { id: "bot-online-b", kind: "peer", status: "online", active_tasks: 0, unanswered_count: 0, display_name: "부이" },
  { id: "bot-offline-c", kind: "peer", status: "offline", active_tasks: 0, unanswered_count: 0, display_name: "피클" },
];
const host = { listPeers: () => peers, listTasks: () => [], listPendingApprovals: () => [] };

const repeated = [
  { type: "send_message_to_bot", bot_id: "bot-online-a", text: "  상태 보고 부탁해요  " },
  { type: "send_message_to_bot", bot_id: "bot-online-b", text: "상태 보고 부탁해요" },
  { type: "send_message_to_bot", bot_id: "bot-online-a", text: "상태 보고 부탁해요" },
];

const mixed = coalesceHubBotToolActions([
  { type: "get_fleet_status" },
  { type: "send_message_to_bot", bot_id: "bot-online-a", text: "점검 시작" },
  { type: "send_message_to_bot", bot_id: "bot-online-b", text: "다른 내용" },
  { type: "send_message_to_bot", bot_id: "bot-online-b", text: "점검 시작" },
]);

const card = {
  title: "업무 분배",
  subtitle: "3대에 배정",
  items: [
    { title: "배포 점검", meta: "부이", badge: "진행", tone: "review" },
    { title: "" },
  ],
  callout: { tone: "warn", title: "확인 필요", body: "승인 2건 대기" },
  actions: [{ label: "현황 보기", prompt: "봇 현황 보여줘", action: "send", primary: true }],
};
const block = formatHubBotCardBlock(card as any);
const roundTrip = parseHubBotCardBlock("요약입니다.\\n\\n" + block + "\\n\\n[선택지]\\n확인");
const broken = parseHubBotCardBlock("```hubbot-card\\n{not json}\\n```\\n남은 텍스트");
const noCard = parseHubBotCardBlock("그냥 텍스트입니다.");

console.log(JSON.stringify({
  coalesced: coalesceHubBotToolActions(repeated as any),
  mixed,
  resolveDefault: resolveHubBotBroadcast({}, peers as any),
  resolveAll: resolveHubBotBroadcast({ target: "all_bots" }, peers as any),
  resolveRoomAll: resolveHubBotBroadcast({ target: "room_all" }, peers as any),
  resolveExplicit: resolveHubBotBroadcast(
    { bot_ids: ["bot-online-a", "host-1", "hubbot", "human-1", "bot-online-a", "ghost"] },
    peers as any,
  ),
  gate: {
    stage: evaluateHubBotAction({ type: "broadcast_message", text: "안녕" }, true, false, host as any),
    exec: evaluateHubBotAction({ type: "broadcast_message", text: "안녕" }, true, true, host as any),
    noGate: evaluateHubBotAction({ type: "broadcast_message", text: "안녕" }, false, false, host as any),
    emptyText: evaluateHubBotAction({ type: "broadcast_message", text: "  " }, true, false, host as any),
    hostOnlyDenied: evaluateHubBotAction(
      { type: "broadcast_message", text: "안녕", bot_ids: ["host-1"] },
      false,
      false,
      host as any,
    ),
  },
  parsed: actionFromToolCallForTest(
    "broadcast_message",
    JSON.stringify({ text: " 안녕 ", target: "all_bots", bot_ids: [" bot-online-a ", "bot-online-b", 7] }),
  ),
  parsedDefault: actionFromToolCallForTest("broadcast_message", JSON.stringify({ text: "안녕" })),
  toolNames: HUBBOT_TOOLS.map((tool: any) => tool.name),
  cardBlock: block,
  roundTrip,
  broken,
  noCard,
}));
"""


class BroadcastAndCardTests(HubBotOpsTestCase):
    """`broadcast_message` bulk send, multi-send coalescing and card output."""

    def _use_mock_llm(self, mock: MockLLMServer, *, confirm_before_action: bool) -> None:
        status, payload = self.put_config(
            {
                "provider": "openai",
                "api_key": "sk-test-hubbot-broadcast-123456",
                "base_url": mock.base_url,
                "model": "gpt-test",
                "confirm_before_action": confirm_before_action,
            }
        )
        self.assertEqual(status, 200, payload)

    def _mock(self, responses: list[dict[str, Any]]) -> MockLLMServer:
        mock = MockLLMServer(responses=responses)
        self.mock_servers.append(mock)
        return mock

    def _tool_result(self, mock: MockLLMServer, index: int) -> str:
        body = mock.requests[index]
        messages = body.get("messages") or []
        tool_messages = [msg for msg in messages if msg.get("role") == "tool"]
        self.assertTrue(tool_messages, body)
        return str(tool_messages[-1].get("content") or "")

    def _room_texts(self, room_id: str) -> list[str]:
        return [str(message.get("text") or "") for message in self.messages(room_id)]

    def test_engine_coalescing_cards_and_safety_gate(self) -> None:
        script = BROADCAST_AND_CARD_ENGINE_SCRIPT.replace(
            "__ENGINE_PATH__",
            json.dumps(str(REPO_ROOT / "hubbot_engine.ts")),
        )
        out = _run_bun_script(script)

        # (1) 3 repeated sends with the same text collapse into ONE broadcast.
        coalesced = out["coalesced"]
        self.assertEqual(len(coalesced), 1, coalesced)
        self.assertEqual(coalesced[0]["type"], "broadcast_message")
        self.assertEqual(coalesced[0]["text"], "상태 보고 부탁해요")
        self.assertEqual(coalesced[0]["bot_ids"], ["bot-online-a", "bot-online-b"])

        # Distinct texts stay separate single-recipient sends.
        mixed = out["mixed"]
        self.assertEqual(mixed[0], {"type": "get_fleet_status"})
        self.assertEqual([a["type"] for a in mixed[1:]], ["broadcast_message", "send_message_to_bot"])
        self.assertEqual(mixed[1]["bot_ids"], ["bot-online-a", "bot-online-b"])
        self.assertEqual(mixed[2]["bot_id"], "bot-online-b")
        self.assertEqual(mixed[2]["text"], "다른 내용")

        # (2) Target resolution never includes hosts/humans/HubBot itself.
        self.assertEqual(out["resolveDefault"]["bot_ids"], ["bot-online-a", "bot-online-b"])
        self.assertFalse(out["resolveDefault"]["room_all"])
        self.assertEqual(out["resolveAll"]["bot_ids"], ["bot-online-a", "bot-online-b", "bot-offline-c"])
        self.assertTrue(out["resolveRoomAll"]["room_all"])
        self.assertEqual(out["resolveRoomAll"]["bot_ids"], [])
        self.assertEqual(out["resolveExplicit"]["bot_ids"], ["bot-online-a"])

        # (3) Governance gate: mutating + confirmation, empty/host-only denied.
        gate = out["gate"]
        self.assertEqual(gate["stage"], "require_confirmation")
        self.assertEqual(gate["exec"], "allow")
        self.assertEqual(gate["noGate"], "allow")
        self.assertEqual(gate["emptyText"], "deny")
        self.assertEqual(gate["hostOnlyDenied"], "deny")

        # (4) Tool registration + argument parsing (invalid ids dropped).
        self.assertIn("broadcast_message", out["toolNames"])
        self.assertEqual(
            out["parsed"],
            {"type": "broadcast_message", "text": "안녕", "target": "all_bots", "bot_ids": ["bot-online-a", "bot-online-b"]},
        )
        self.assertEqual(
            out["parsedDefault"],
            {"type": "broadcast_message", "text": "안녕", "target": "online_bots"},
        )

        # (5) Card block round-trip + malformed-JSON safe fallback.
        self.assertIn("```hubbot-card", out["cardBlock"])
        round_trip = out["roundTrip"]
        self.assertEqual(round_trip["card"]["title"], "업무 분배")
        self.assertEqual(round_trip["card"]["subtitle"], "3대에 배정")
        self.assertEqual(len(round_trip["card"]["items"]), 1)
        self.assertEqual(round_trip["card"]["items"][0]["tone"], "review")
        self.assertEqual(round_trip["card"]["callout"]["tone"], "warn")
        self.assertEqual(round_trip["card"]["actions"][0]["label"], "현황 보기")
        self.assertIn("요약입니다", round_trip["remainingText"])
        self.assertIn("[선택지]", round_trip["remainingText"])
        self.assertNotIn("hubbot-card", round_trip["remainingText"])
        self.assertIsNone(out["broken"]["card"])
        self.assertEqual(out["broken"]["remainingText"], "남은 텍스트")
        self.assertIsNone(out["noCard"]["card"])
        self.assertEqual(out["noCard"]["remainingText"], "그냥 텍스트입니다.")

    def test_broadcast_stages_one_preview_for_all_online_agent_bots_then_delivers(self) -> None:
        human = self.create_peer("Owner", "human")
        first = self.create_peer("PingBot")
        second = self.create_peer("BuiBot")
        third = self.create_peer("PickleBot")
        offline = self.create_peer("SleepBot")
        self.sqlite_exec("UPDATE peers SET status = 'offline' WHERE id = ?", (offline,))
        fleet = self.host_fleet()
        for peer_id in (fleet["host"], fleet["hunter"], fleet["assistant"]):
            self.sqlite_exec("UPDATE peers SET status = 'online' WHERE id = ?", (peer_id,))

        mock = self._mock(
            responses=[
                _openai_tool_call("c1", "broadcast_message", {"text": "전체 점검 시작합니다"}),
            ]
        )
        self._use_mock_llm(mock, confirm_before_action=True)

        preview = self.ask_hubbot(human, "전체한테 다 보내라고", timeout=15.0)
        self.assertIn("실행 전 확인", preview["text"])
        # 3 standalone bots + the host's 2 child agent bots; the host runtime,
        # the offline bot and HubBot itself are excluded.
        self.assertIn("총 5대", preview["text"])
        self.assertIn("전체 점검 시작합니다", preview["text"])
        for bot_id in (first, second, third):
            self.assertIn(self.peer_label(bot_id), preview["text"])
        self.assertIn("헌터", preview["text"])
        self.assertIn("비서", preview["text"])
        self.assertNotIn("OpenBot-Mac-agent-", preview["text"])
        # Host runtime and offline bots are never staged.
        self.assertNotIn(self.peer_label(offline), preview["text"])
        recipients_line = next(line for line in preview["text"].splitlines() if line.startswith("• 수신:"))
        recipients = [part.strip() for part in recipients_line.split(":", 1)[1].split(",")]
        self.assertNotIn(self.peer_label(fleet["host"]), recipients)
        for bot_id in (first, second, third, offline, fleet["host"], fleet["hunter"], fleet["assistant"]):
            self.assertEqual(self._room_texts(f"direct:{bot_id}"), [])

        confirmed = self.ask_hubbot(human, "✅ 확인 · 바로 실행", timeout=15.0)
        self.assertIn("일괄 발송했습니다", confirmed["text"])
        for bot_id in (first, second, third, fleet["hunter"], fleet["assistant"]):
            self.assertIn("전체 점검 시작합니다", "\n".join(self._room_texts(f"direct:{bot_id}")))
        self.assertEqual(self._room_texts(f"direct:{offline}"), [])
        self.assertEqual(self._room_texts(f"direct:{fleet['host']}"), [])

    def test_coalesced_parallel_sends_never_drop_bots_2_and_3(self) -> None:
        human = self.create_peer("Owner", "human")
        bots = [self.create_peer("FleetBotA"), self.create_peer("FleetBotB"), self.create_peer("FleetBotC")]
        mock = self._mock(
            responses=[
                _openai_tool_calls(
                    [
                        ("c1", "send_message_to_bot", {"bot_id": bots[0], "text": "같은 공지입니다"}),
                        ("c2", "send_message_to_bot", {"bot_id": bots[1], "text": "같은 공지입니다"}),
                        ("c3", "send_message_to_bot", {"bot_id": bots[2], "text": "같은 공지입니다"}),
                    ]
                ),
            ]
        )
        self._use_mock_llm(mock, confirm_before_action=True)

        preview = self.ask_hubbot(human, "세 봇 모두에게 같은 공지 보내줘", timeout=15.0)
        self.assertIn("실행 전 확인", preview["text"])
        self.assertIn("일괄 메시지 발송", preview["text"])
        self.assertIn("총 3대", preview["text"])
        for bot_id in bots:
            self.assertIn(self.peer_label(bot_id), preview["text"])
        for bot_id in bots:
            self.assertEqual(self._room_texts(f"direct:{bot_id}"), [])

        self.ask_hubbot(human, "✅ 확인 · 바로 실행", timeout=15.0)
        for bot_id in bots:
            self.assertIn("같은 공지입니다", "\n".join(self._room_texts(f"direct:{bot_id}")))

    def test_broadcast_supports_explicit_bot_ids_and_rejects_host_only(self) -> None:
        human = self.create_peer("Owner", "human")
        target = self.create_peer("ExplicitBot")
        other = self.create_peer("BystanderBot")
        fleet = self.host_fleet()
        self.sqlite_exec("UPDATE peers SET status = 'online' WHERE id = ?", (target,))

        mock = self._mock(
            responses=[
                _openai_tool_call(
                    "c1",
                    "broadcast_message",
                    {
                        "text": "지정 봇만 받습니다",
                        "target": "all_bots",
                        "bot_ids": [target, target, fleet["host"], "hubbot", human],
                    },
                ),
                _openai_text("전달했습니다."),
                _openai_tool_call(
                    "c2",
                    "broadcast_message",
                    {"text": "호스트에게만", "bot_ids": [fleet["host"]]},
                ),
                _openai_text("대상이 없습니다."),
            ]
        )
        self._use_mock_llm(mock, confirm_before_action=False)

        self.ask_hubbot(human, "지정한 봇에게만 알려줘", timeout=15.0)
        self.assertIn("지정 봇 1대에게 일괄 발송했습니다", self._tool_result(mock, 1))
        self.assertIn("지정 봇만 받습니다", "\n".join(self._room_texts(f"direct:{target}")))
        self.assertEqual(self._room_texts(f"direct:{other}"), [])
        self.assertEqual(self._room_texts(f"direct:{fleet['hunter']}"), [])

        # Host-only explicit target list is a clear denial, never a silent no-op.
        self.ask_hubbot(human, "호스트에게만 보내줘", timeout=15.0)
        denied = self._tool_result(mock, 3)
        self.assertIn("일괄 발송할 유효한 에이전트 봇이 없습니다", denied)
        self.assertEqual(self._room_texts(f"direct:{fleet['host']}"), [])
        self.assertEqual(self._room_texts("all"), [])

    def test_broadcast_room_all_posts_once_into_shared_room(self) -> None:
        human = self.create_peer("Owner", "human")
        bot = self.create_peer("RoomBot")
        mock = self._mock(
            responses=[
                _openai_tool_call("c1", "broadcast_message", {"target": "room_all", "text": "전체 방 공지"}),
                _openai_text("게시했습니다."),
            ]
        )
        self._use_mock_llm(mock, confirm_before_action=False)

        self.ask_hubbot(human, "전체 방에 공지 올려줘", timeout=15.0)
        self.assertIn("전체 방(all)에 메시지 1건을 게시했습니다", self._tool_result(mock, 1))
        all_room = self._room_texts("all")
        self.assertEqual(len(all_room), 1, all_room)
        self.assertIn("전체 방 공지", all_room[0])
        self.assertEqual(self._room_texts(f"direct:{bot}"), [])


class LLMTimeoutDefaultsTests(unittest.TestCase):
    """Static contracts for the HubBot LLM timeout budget and fallback notice.

    Raising the default to 120s must not touch the 20s connectivity probe, and a
    timeout must never be reported as a broken AI connection. These are source
    contracts because the behaviour lives in TypeScript.
    """

    @classmethod
    def setUpClass(cls) -> None:
        cls.auth_source = (REPO_ROOT / "hubbot_auth.ts").read_text(encoding="utf-8")
        cls.engine_source = (REPO_ROOT / "hubbot_engine.ts").read_text(encoding="utf-8")

    def test_default_llm_timeout_constant_is_120_seconds(self) -> None:
        self.assertIn("export const HUBBOT_LLM_TIMEOUT_DEFAULT_MS = 120_000;", self.auth_source)
        self.assertIn(
            "const timeoutMs = opts.timeoutMs ?? HUBBOT_LLM_TIMEOUT_DEFAULT_MS;",
            self.auth_source,
        )
        self.assertNotIn("opts.timeoutMs ?? 45_000", self.auth_source)

    def test_voice_calls_use_a_brisk_30_second_budget(self) -> None:
        self.assertIn("export const HUBBOT_VOICE_LLM_TIMEOUT_MS = 30_000;", self.auth_source)
        self.assertIn("HUBBOT_VOICE_LLM_TIMEOUT_MS", self.engine_source)
        self.assertIn("voiceCall ? HUBBOT_VOICE_LLM_TIMEOUT_MS", self.engine_source)

    def test_connection_probe_keeps_its_own_20_second_budget(self) -> None:
        self.assertIn("{ timeoutMs: 20_000, ...opts }", self.auth_source)
        probe_index = self.auth_source.index("export async function testHubBotConnection")
        probe_body = self.auth_source[probe_index:]
        self.assertIn("timeoutMs: 20_000", probe_body)
        self.assertNotIn("HUBBOT_LLM_TIMEOUT_DEFAULT_MS", probe_body.split("return {", 1)[0])

    def test_fetch_abort_becomes_an_explicit_timeout_error(self) -> None:
        self.assertIn("name === \"AbortError\"", self.auth_source)
        self.assertIn("/aborted/i.test(message)", self.auth_source)
        self.assertIn("(timeout)`", self.auth_source)

    def test_timeout_fallback_notice_says_connection_is_healthy(self) -> None:
        self.assertIn("const timedOut = /timed out|timeout|aborted/i.test(redacted);", self.engine_source)
        timeout_lines = [
            line for line in self.engine_source.splitlines()
            if "제한 시간을 초과해" in line
        ]
        self.assertEqual(len(timeout_lines), 1, timeout_lines)
        timeout_notice = timeout_lines[0]
        self.assertIn("AI 연결은 정상입니다", timeout_notice)
        self.assertIn("긴 생성 요청은 나눠 보내거나 다시 시도해 주세요", timeout_notice)
        self.assertNotIn("연결에 실패해", timeout_notice)

    def test_non_timeout_fallback_notice_keeps_connection_failure_wording(self) -> None:
        self.assertIn(
            "⚠️ AI 두뇌 연결에 실패해 1단계 기본 모드로 응답합니다.",
            self.engine_source,
        )
        # The failure wording must be behind the non-timeout branch, not the timeout one.
        failure_index = self.engine_source.index("AI 두뇌 연결에 실패해")
        self.assertGreater(failure_index, self.engine_source.index("const timedOut ="))


# ---------------------------------------------------------------------------
# Background autonomous watchdog triage (mechanical template must never post)
# ---------------------------------------------------------------------------

WATCHDOG_BACKGROUND_VERDICT_SCRIPT = """
import { parseWatchdogBackgroundVerdict } from __ENGINE_PATH__;

const cases = [
  "",
  "   \\n ",
  "[SILENT]",
  "silent",
  "  NO_ALERT  ",
  "[no_alert]",
  "[SILENT] — 이미 최근 대화에서 다룬 내용입니다",
  "결제봇 API가 503으로 끊겼어요. 재시작이 필요합니다.",
  "확인이 필요한 항목이 하나 있어요: 결제봇 API 끊김",
];
console.log(JSON.stringify(cases.map((raw) => parseWatchdogBackgroundVerdict(raw))));
"""


WATCHDOG_BACKGROUND_OPS_SCRIPT = """
import { Database } from "bun:sqlite";
import { HubBotOps, ensureHubBotOpsSchema } from __OPS_PATH__;

const db = new Database(":memory:");
ensureHubBotOpsSchema(db);

const peer = {
  id: "bot1",
  alias: "BrokenBot",
  name: "BrokenBot",
  kind: "peer",
  role: "bot",
  status: "online",
  activity: "idle",
  backend_status: "degraded",
  backend_error: "socket hang up",
  active_tasks: 0,
  unanswered_count: 0,
};

function stateRef(initial) {
  let current = initial;
  return { get: () => current, set: (value) => { current = value; } };
}

function makeOps(ref, chat) {
  const host = {
    listPeers: () => [peer],
    listTasks: () => [],
    listPendingApprovals: () => [],
    listUnansweredRooms: () => [],
    postToHubChat: (text) => {
      chat.push(text);
      return { id: chat.length, from_id: "hubbot", text, created_at: "" };
    },
    broadcastSnapshot: () => {},
    getWatchdogConfig: () => ({
      proactive_watchdog: true,
      stall_threshold_minutes: 15,
      watchdog_cooldown_minutes: 240,
      watchdog_global_cooldown_minutes: 0,
    }),
    createMissionTask: () => ({ task_id: 1, room_id: "task:1" }),
    getWatchdogState: () => ref.get(),
    saveWatchdogState: (state) => ref.set(state),
  };
  return new HubBotOps(db, host);
}

// (1) A non-posting scan returns the fresh signals but writes nothing to chat.
const refA = stateRef({ cooldowns: {}, last_post_at: 0 });
const chatA = [];
const opsA = makeOps(refA, chatA);
const scanNoPost = opsA.runWatchdogScan({ post_to_chat: false, force: false });
const handled = opsA.markWatchdogAlertsHandled(scanNoPost.fresh_alerts.map((alert) => alert.key));
const savedAfterHandled = refA.get();
const scanAfterHandled = opsA.runWatchdogScan({ post_to_chat: false, force: false });

// (2) A brand-new instance (broker restart) hydrates the persisted cooldowns.
const refB = stateRef(savedAfterHandled);
const chatB = [];
const opsB = makeOps(refB, chatB);
const scanAfterRestart = opsB.runWatchdogScan({ post_to_chat: false, force: false });
const postAfterRestart = opsB.runWatchdogScan({ post_to_chat: true, force: false });

// (3) Explicit `record_cooldowns` stamps without posting (autonomous contract).
const refC = stateRef({ cooldowns: {}, last_post_at: 0 });
const chatC = [];
const opsC = makeOps(refC, chatC);
const scanRecord = opsC.runWatchdogScan({ post_to_chat: false, record_cooldowns: true });
const savedRecord = refC.get();
const scanRecordedAgain = opsC.runWatchdogScan({ post_to_chat: false, force: false });

// (4) Stale (>24h) persisted entries are pruned on save.
const staleStamp = Date.now() - 25 * 60 * 60_000;
const refD = stateRef({ cooldowns: { "approval:9": staleStamp }, last_post_at: 0 });
const chatD = [];
const opsD = makeOps(refD, chatD);
const scanStale = opsD.runWatchdogScan({ post_to_chat: false, force: false });
opsD.markWatchdogAlertsHandled(["degraded:bot1"]);
const savedPruned = refD.get();

// (5) The mechanical 1단계 path still posts and stamps in one scan.
const refE = stateRef({ cooldowns: {}, last_post_at: 0 });
const chatE = [];
const opsE = makeOps(refE, chatE);
const postedScan = opsE.runWatchdogScan({ post_to_chat: true, force: false });
const savedPosted = refE.get();

console.log(JSON.stringify({
  scanNoPost: {
    posted: scanNoPost.posted,
    message: scanNoPost.message,
    new_alerts_count: scanNoPost.new_alerts_count,
    fresh_alerts: scanNoPost.fresh_alerts,
    briefing_needs_you: scanNoPost.briefing.needs_you_count,
    chatCount: chatA.length,
  },
  handled,
  savedAfterHandled,
  scanAfterHandled: { fresh_alerts: scanAfterHandled.fresh_alerts, posted: scanAfterHandled.posted },
  scanAfterRestart: { fresh_alerts: scanAfterRestart.fresh_alerts, posted: scanAfterRestart.posted },
  postAfterRestart: { posted: postAfterRestart.posted, fresh_alerts: postAfterRestart.fresh_alerts, chatCount: chatB.length },
  scanRecord: { posted: scanRecord.posted, message: scanRecord.message, fresh_alerts: scanRecord.fresh_alerts },
  chatRecordCount: chatC.length,
  savedRecord,
  scanRecordedAgain: scanRecordedAgain.fresh_alerts,
  scanStale: { fresh_alerts: scanStale.fresh_alerts, posted: scanStale.posted },
  savedPruned,
  postedScan: { posted: postedScan.posted, text: postedScan.message ? postedScan.message.text : "", fresh_alerts: postedScan.fresh_alerts },
  savedPosted,
}));
"""


WATCHDOG_BACKGROUND_ENGINE_SCRIPT = """
import { HubBotEngine, parseWatchdogBackgroundVerdict } from __ENGINE_PATH__;

const queue = [
  "[SILENT]",
  "결제봇 API가 503으로 끊겼어요. 재시작이 필요합니다.",
  "__HTTP_ERROR__",
];
const requests = [];
const server = Bun.serve({
  port: 0,
  async fetch(req) {
    const body = await req.json();
    requests.push(body);
    const next = queue.length ? queue.shift() : "[SILENT]";
    if (next === "__HTTP_ERROR__") return new Response("upstream boom", { status: 500 });
    return Response.json({ choices: [{ message: { role: "assistant", content: next } }] });
  },
});
const baseUrl = `http://127.0.0.1:${server.port}/v1`;

const config = {
  provider: "openai",
  auth_type: "api_key",
  model: "gpt-test",
  base_url: baseUrl,
  api_key: "sk-test-background-watchdog-123456",
  oauth_token: "",
  oauth_refresh_token: "",
  oauth_refresh_url: "",
  confirm_before_action: false,
  auto_welcome: false,
  proactive_watchdog: true,
  stall_threshold_minutes: 15,
  system_prompt_extra: "",
  decision_mode: "off",
  decision_provider: "",
  decision_model: "",
  decision_base_url: "",
  decision_api_key: "",
  decision_confidence_threshold: 0.6,
};

const posted = [];
const host = {
  listPeers: () => [],
  listTasks: () => [],
  loadHistory: () => [
    { id: 1, from_id: "hubbot", text: "봇 상태를 점검하고 있어요.", created_at: "2026-01-01T00:00:00.000Z" },
    { id: 2, from_id: "owner", text: "결제봇 상태는 어때?", created_at: "2026-01-01T00:01:00.000Z" },
  ],
  activeMemoriesBlock: () => "[공유 운영 규칙]\\n- 야간 알림 규칙: 급하지 않은 알림은 밤에 보내지 않는다",
  postProactiveToHubChat: (text) => {
    posted.push(text);
    return { ok: true };
  },
};
const engine = new HubBotEngine(host as any);
const signals = [{ key: "degraded:bot1", line: "• API 끊김 결제봇 — socket hang up" }];

const silentResult = await engine.evaluateBackgroundWatchdog({ config, signals, briefingSummary: "지금 확인 필요 1건" });
const postedAfterSilent = [...posted];
const alertResult = await engine.evaluateBackgroundWatchdog({ config, signals });
const postedAfterAlert = [...posted];
const errorResult = await engine.evaluateBackgroundWatchdog({ config, signals });
const postsAfterError = [...posted];
const stage1Result = await engine.evaluateBackgroundWatchdog({ config: { ...config, provider: "none" }, signals });
const emptyResult = await engine.evaluateBackgroundWatchdog({ config, signals: [] });
const requestsAfterStage1 = requests.length;

server.stop(true);
console.log(JSON.stringify({
  silentResult,
  postedAfterSilent,
  alertResult,
  postedAfterAlert,
  errorResult,
  postsAfterError,
  stage1Result,
  emptyResult,
  requestsAfterStage1,
  verdicts: [
    parseWatchdogBackgroundVerdict("[SILENT]"),
    parseWatchdogBackgroundVerdict("NO_ALERT"),
    parseWatchdogBackgroundVerdict("   "),
    parseWatchdogBackgroundVerdict("결제봇이 끊겼습니다"),
  ],
  firstRequest: requests[0] ?? null,
  requestCount: requests.length,
}));
"""


class WatchdogBackgroundVerdictTests(unittest.TestCase):
    """`parseWatchdogBackgroundVerdict` decides silence vs. one real note."""

    def test_silent_markers_and_contextual_alert(self) -> None:
        script = WATCHDOG_BACKGROUND_VERDICT_SCRIPT.replace(
            "__ENGINE_PATH__",
            json.dumps(str(REPO_ROOT / "hubbot_engine.ts")),
        )
        verdicts = _run_bun_script(script)
        silent, blank, no_alert, bracketed_no_alert, explained, alert, alert_with_header = verdicts[2:]
        self.assertEqual(verdicts[0], {"silent": True, "text": ""})
        self.assertEqual(verdicts[1], {"silent": True, "text": ""})
        self.assertEqual(silent, {"silent": True, "text": ""})
        self.assertEqual(blank, {"silent": True, "text": ""})
        self.assertEqual(no_alert, {"silent": True, "text": ""})
        self.assertEqual(bracketed_no_alert, {"silent": True, "text": ""})
        self.assertEqual(explained, {"silent": True, "text": ""})
        self.assertFalse(alert["silent"])
        self.assertIn("재시작이 필요합니다", alert["text"])
        self.assertFalse(alert_with_header["silent"])
        self.assertIn("결제봇 API 끊김", alert_with_header["text"])


class WatchdogCooldownPersistenceTests(unittest.TestCase):
    """Fresh-signal reporting + persisted cooldowns at the ops module boundary."""

    def test_fresh_alerts_handled_stamps_and_survives_restart(self) -> None:
        script = WATCHDOG_BACKGROUND_OPS_SCRIPT.replace(
            "__OPS_PATH__",
            json.dumps(str(REPO_ROOT / "hubbot_ops.ts")),
        )
        out = _run_bun_script(script)

        # (1) A non-posting scan reports fresh signals and writes nothing.
        scan = out["scanNoPost"]
        self.assertFalse(scan["posted"])
        self.assertIsNone(scan["message"])
        self.assertEqual(scan["new_alerts_count"], 1)
        self.assertEqual(scan["chatCount"], 0)
        self.assertEqual(len(scan["fresh_alerts"]), 1)
        self.assertEqual(scan["fresh_alerts"][0]["key"], "degraded:bot1")
        self.assertIn("API 끊김", scan["fresh_alerts"][0]["line"])
        # needs_you_count stays untouched for the quiet banner.
        self.assertEqual(scan["briefing_needs_you"], 1)

        # (2) `markWatchdogAlertsHandled` stamps the cooldown without posting.
        self.assertEqual(out["handled"], 1)
        self.assertEqual(out["scanAfterHandled"]["fresh_alerts"], [])
        self.assertFalse(out["scanAfterHandled"]["posted"])
        saved = out["savedAfterHandled"]
        self.assertIn("degraded:bot1", saved["cooldowns"])
        self.assertGreater(saved["cooldowns"]["degraded:bot1"], 0)

        # (3) A brand-new instance (broker restart) hydrates the same cooldown.
        self.assertEqual(out["scanAfterRestart"]["fresh_alerts"], [])
        self.assertFalse(out["postAfterRestart"]["posted"])
        self.assertEqual(out["postAfterRestart"]["chatCount"], 0)

        # (4) `record_cooldowns` is an explicit no-post stamp.
        self.assertFalse(out["scanRecord"]["posted"])
        self.assertIsNone(out["scanRecord"]["message"])
        self.assertEqual(out["chatRecordCount"], 0)
        self.assertIn("degraded:bot1", out["savedRecord"]["cooldowns"])
        self.assertEqual(out["scanRecordedAgain"], [])

        # (5) Entries older than 24h are pruned from the persisted payload.
        self.assertEqual(len(out["scanStale"]["fresh_alerts"]), 1)
        self.assertNotIn("approval:9", out["savedPruned"]["cooldowns"])
        self.assertIn("degraded:bot1", out["savedPruned"]["cooldowns"])

        # (6) The 1단계 mechanical path is untouched: one post + stamped cooldown.
        self.assertTrue(out["postedScan"]["posted"])
        self.assertIn("🐝 확인이 필요한 항목 1건이에요.", out["postedScan"]["text"])
        self.assertIn("degraded:bot1", out["savedPosted"]["cooldowns"])


class WatchdogBackgroundTriageEngineTests(unittest.TestCase):
    """`evaluateBackgroundWatchdog` stays silent unless HubBot really wants to speak."""

    def test_engine_triage_is_fail_quiet_and_never_mechanical(self) -> None:
        script = WATCHDOG_BACKGROUND_ENGINE_SCRIPT.replace(
            "__ENGINE_PATH__",
            json.dumps(str(REPO_ROOT / "hubbot_engine.ts")),
        )
        out = _run_bun_script(script, timeout=90.0)

        self.assertEqual(out["silentResult"], {"silent": True, "posted": False, "text": ""})
        self.assertEqual(out["postedAfterSilent"], [])

        self.assertFalse(out["alertResult"]["silent"])
        self.assertTrue(out["alertResult"]["posted"])
        self.assertIn("503", out["alertResult"]["text"])
        self.assertEqual(len(out["postedAfterAlert"]), 1)
        self.assertNotIn("🐝", out["postedAfterAlert"][0])
        self.assertNotIn("[선택지]", out["postedAfterAlert"][0])

        # LLM failure (HTTP 500) is fail-quiet: nothing posted at all.
        self.assertEqual(out["errorResult"], {"silent": True, "posted": False, "text": ""})
        self.assertEqual(len(out["postsAfterError"]), 1)

        # Builtin stage1 / empty signals never reach the LLM.
        self.assertEqual(out["stage1Result"], {"silent": True, "posted": False, "text": ""})
        self.assertEqual(out["emptyResult"], {"silent": True, "posted": False, "text": ""})
        self.assertEqual(out["requestsAfterStage1"], out["requestCount"])

        for verdict in out["verdicts"][:3]:
            self.assertEqual(verdict, {"silent": True, "text": ""})
        self.assertFalse(out["verdicts"][3]["silent"])

        # The triage prompt carries the raw signals, the recent chat history and
        # the operating rules — and asks for no tools at all.
        first = out["firstRequest"]
        self.assertIsNotNone(first)
        self.assertNotIn("tools", first)
        rendered = json.dumps(first, ensure_ascii=False)
        self.assertIn("백그라운드 허브 모니터링 신호", rendered)
        self.assertIn("API 끊김 결제봇", rendered)
        self.assertIn("결제봇 상태는 어때?", rendered)
        self.assertIn("야간 알림 규칙", rendered)
        self.assertIn("[SILENT]", rendered)


class WatchdogAutonomousBackgroundTests(HubBotOpsTestCase):
    """Autonomous ticks triage through the LLM: never the mechanical template."""

    env_overrides = {
        "HUBBOT_WATCHDOG_INTERVAL_MS": "150",
        "HUBBOT_WATCHDOG_GLOBAL_COOLDOWN_MINUTES": "0",
        "HUBBOT_WATCHDOG_COOLDOWN_MINUTES": "240",
    }
    MECHANICAL_TEMPLATE = "🐝 확인이 필요한 항목"

    def _use_mock_llm(self, mock: MockLLMServer) -> None:
        status, payload = self.put_config(
            {
                "provider": "openai",
                "api_key": "sk-test-hubbot-bg-watchdog-123456",
                "base_url": mock.base_url,
                "model": "gpt-test",
                "confirm_before_action": False,
            }
        )
        self.assertEqual(status, 200, payload)
        self.assertEqual(payload["config"]["mode"], "autonomous")

    def _degraded_bot(self) -> str:
        bot = self.create_peer("BrokenBot")
        self.sqlite_exec(
            "UPDATE peers SET backend_status = 'degraded', backend_error = 'socket hang up' WHERE id = ?",
            (bot,),
        )
        return bot

    def _watchdog_state(self) -> dict[str, Any]:
        row = self.sqlite_one(
            "SELECT value FROM hub_settings WHERE key = 'hubbot_watchdog_state_json'",
        )
        self.assertIsNotNone(row, "watchdog cooldown state was never persisted")
        return json.loads(str(row[0]))

    def _restart_broker(self) -> None:
        self._stop_broker()
        self.broker = subprocess.Popen(
            ["bun", str(BROKER_PATH)],
            cwd=REPO_ROOT,
            env=self.env,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        _wait_for(self._health_ok, timeout=15.0, description="broker restart health")

    def test_silent_verdict_never_posts_and_cooldowns_survive_restart(self) -> None:
        mock = MockLLMServer(responses=[_openai_text("[SILENT]")])
        self.mock_servers.append(mock)
        self._use_mock_llm(mock)
        bot = self._degraded_bot()

        # The background tick must actually ask the LLM (proving triage ran)...
        _wait_for(lambda: mock.requests, timeout=10.0, description="background triage LLM call")
        # ...and then stay absolutely quiet in the operator's chat room.
        time.sleep(0.5)
        self.assertEqual(self.messages(), [])

        state = self._watchdog_state()
        self.assertIn(f"degraded:{bot}", state["cooldowns"])

        # Broker restart must never reset the cooldown and re-spam the alert.
        self._restart_broker()
        time.sleep(0.8)
        self.assertEqual(self.messages(), [])
        status, scan = self.request("POST", "/api/hubbot/watchdog/scan", {"post_to_chat": False})
        self.assertEqual(status, 200, scan)
        self.assertEqual(scan["fresh_alerts"], [])
        # The signal itself is still visible in the quiet banner.
        self.assertGreaterEqual(scan["briefing"]["needs_you_count"], 1)
        self.assertEqual([b["id"] for b in scan["briefing"]["degraded_bots"]], [bot])
        self.assertEqual(self.messages(), [])

    def test_contextual_verdict_posts_one_natural_note_not_the_template(self) -> None:
        note = "결제봇 API가 503으로 끊겼어요. 재시작이 필요합니다."
        mock = MockLLMServer(responses=[_openai_text(note)])
        self.mock_servers.append(mock)
        self._use_mock_llm(mock)
        bot = self._degraded_bot()

        message = _wait_for(
            lambda: next((m for m in self.messages() if m["from_id"] == "hubbot"), None),
            timeout=10.0,
            description="contextual background watchdog note",
        )
        self.assertEqual(message["text"], note)
        time.sleep(0.5)
        room = self.messages()
        self.assertEqual(len(room), 1, room)
        self.assertNotIn(self.MECHANICAL_TEMPLATE, room[0]["text"])
        self.assertNotIn("[선택지]", room[0]["text"])
        self.assertIn(f"degraded:{bot}", self._watchdog_state()["cooldowns"])

    def test_llm_failure_on_background_tick_stays_silent(self) -> None:
        # A broken LLM endpoint (HTTP 500) must never fall back to the template.
        mock = MockLLMServer(responses=[])
        mock.close()
        status, payload = self.put_config(
            {
                "provider": "openai",
                "api_key": "sk-test-hubbot-bg-watchdog-broken-123456",
                "base_url": mock.base_url,
                "model": "gpt-test",
                "confirm_before_action": False,
            }
        )
        self.assertEqual(status, 200, payload)
        bot = self._degraded_bot()
        time.sleep(2.5)
        self.assertEqual(self.messages(), [])
        self.assertIn(f"degraded:{bot}", self._watchdog_state()["cooldowns"])


class WatchdogStage1TimerTests(HubBotOpsTestCase):
    """Without an LLM the deterministic 1단계 alert path keeps working."""

    env_overrides = {
        "HUBBOT_WATCHDOG_INTERVAL_MS": "150",
        "HUBBOT_WATCHDOG_GLOBAL_COOLDOWN_MINUTES": "0",
        "HUBBOT_WATCHDOG_COOLDOWN_MINUTES": "240",
    }

    def test_timer_posts_mechanical_alert_once_and_persists_cooldown(self) -> None:
        bot = self.create_peer("Stage1Bot")
        self.sqlite_exec(
            "UPDATE peers SET backend_status = 'degraded', backend_error = 'socket hang up' WHERE id = ?",
            (bot,),
        )
        message = _wait_for(
            lambda: next((m for m in self.messages() if m["from_id"] == "hubbot"), None),
            timeout=10.0,
            description="mechanical stage1 watchdog alert",
        )
        self.assertIn("🐝 확인이 필요한 항목 1건이에요.", message["text"])
        self.assertIn("[선택지]", message["text"])

        row = self.sqlite_one(
            "SELECT value FROM hub_settings WHERE key = 'hubbot_watchdog_state_json'",
        )
        self.assertIsNotNone(row)
        state = json.loads(str(row[0]))
        self.assertIn(f"degraded:{bot}", state["cooldowns"])
        self.assertGreater(state["last_post_at"], 0)

        # Restarting the broker inside the 4h cooldown must not re-post.
        self._stop_broker()
        self.broker = subprocess.Popen(
            ["bun", str(BROKER_PATH)],
            cwd=REPO_ROOT,
            env=self.env,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        _wait_for(self._health_ok, timeout=15.0, description="broker restart health")
        time.sleep(0.8)
        self.assertEqual(len(self.messages()), 1)
        status, scan = self.request("POST", "/api/hubbot/watchdog/scan", {"post_to_chat": False})
        self.assertEqual(status, 200, scan)
        self.assertEqual(scan["fresh_alerts"], [])
        self.assertEqual(scan["new_alerts_count"], 0)
        self.assertEqual(len(self.messages()), 1)


class _SupersedeLLMServer:
    """OpenAI-compatible server whose first turn is deliberately slow.

    The slow response is what a superseded HubBot turn would previously post
    late; the fast response is the turn the operator actually waits for.
    """

    def __init__(self) -> None:
        self.requests: list[dict[str, Any]] = []
        self.lock = threading.Lock()
        outer = self

        class Handler(BaseHTTPRequestHandler):
            def log_message(self, _fmt: str, *args: Any) -> None:
                return

            def do_POST(self) -> None:
                length = int(self.headers.get("Content-Length") or "0")
                raw = self.rfile.read(length) if length else b"{}"
                try:
                    body = json.loads(raw.decode("utf-8"))
                except json.JSONDecodeError:
                    body = {}
                with outer.lock:
                    outer.requests.append(body)
                messages = body.get("messages") if isinstance(body, dict) else None
                last_user = ""
                if isinstance(messages, list):
                    for message in messages:
                        if isinstance(message, dict) and message.get("role") == "user":
                            last_user = str(message.get("content") or "")
                if "첫 번째 질문" in last_user:
                    time.sleep(3.0)
                    text = "첫 번째 느린 답변입니다."
                else:
                    time.sleep(0.05)
                    text = "두 번째 빠른 답변입니다."
                encoded = json.dumps(_openai_text(text)).encode("utf-8")
                try:
                    self.send_response(200)
                    self.send_header("Content-Type", "application/json")
                    self.send_header("Content-Length", str(len(encoded)))
                    self.end_headers()
                    self.wfile.write(encoded)
                except (BrokenPipeError, ConnectionResetError):
                    return

        self.httpd = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.thread = threading.Thread(target=self.httpd.serve_forever, daemon=True)
        self.thread.start()
        host, port = self.httpd.server_address[:2]
        self.base_url = f"http://127.0.0.1:{port}/v1"

    def close(self) -> None:
        self.httpd.shutdown()
        self.httpd.server_close()
        self.thread.join(timeout=2)


class ConcurrentTurnAndVoiceTests(HubBotOpsTestCase):
    """Per-room single-flight turns + natural spoken voice replies."""

    def _use_llm(self, base_url: str) -> None:
        status, payload = self.put_config(
            {
                "provider": "openai",
                "api_key": "sk-test-hubbot-turns-123456",
                "base_url": base_url,
                "model": "gpt-test",
            }
        )
        self.assertEqual(status, 200, payload)

    def test_slow_turn_is_aborted_and_posts_nothing(self) -> None:
        server = _SupersedeLLMServer()
        self.mock_servers.append(server)  # type: ignore[arg-type]
        self._use_llm(server.base_url)
        human = self.create_peer("ceo", role="human")

        first_id = self.send_to_hubbot(human, "첫 번째 질문")
        time.sleep(0.4)
        second_id = self.send_to_hubbot(human, "두 번째 질문")

        reply = self.wait_hub_reply(second_id, timeout=10.0)
        self.assertIn("두 번째 빠른 답변", reply["text"])
        # Give the abandoned LLM call time to land if the abort never happened.
        time.sleep(3.5)

        replies = [m for m in self.messages() if m.get("from_id") == "hubbot"]
        self.assertEqual([m.get("reply_to_id") for m in replies], [second_id])
        self.assertFalse(any(m.get("reply_to_id") == first_id for m in replies))
        joined = "\n".join(str(m.get("text") or "") for m in replies)
        self.assertNotIn("첫 번째 느린 답변", joined)
        self.assertNotIn("제한 시간을 초과", joined)
        self.assertNotIn("1단계 기본 모드", joined)

    def test_voice_prompt_is_spoken_and_explicit_false_overrides_ttl(self) -> None:
        card_only = (
            "**상태** 좋아요.\n"
            "```\n```hubbot-card\n"
            "{\"title\":\"상태\",\"callout\":{\"tone\":\"warn\",\"title\":\"주의\",\"body\":\"결제봇 확인 필요\"}}\n"
            "```\n```\n[선택지]\n- 현황 보기"
        )
        mock = self.mock_servers
        server = MockLLMServer(responses=[_openai_text(card_only), _openai_text("텍스트 모드 답변입니다.")])
        mock.append(server)
        self._use_llm(server.base_url)
        human = self.create_peer("ceo", role="human")

        # A voice call starts the 30-min server-side TTL.
        status, payload = self.request("POST", "/api/voice/call/token", {"peer_id": "hubbot"})
        self.assertEqual(status, 200, payload)

        status, payload = self.request(
            "POST",
            "/api/messages",
            {"from_id": human, "to_id": "hubbot", "room_id": "direct:hubbot", "text": "음성 질문", "voice_call": True},
        )
        self.assertEqual(status, 201, payload)
        voice_reply = self.wait_hub_reply(int(payload["id"]))
        self.assertIn("상태 좋아요", voice_reply["text"])
        for forbidden in ("hubbot-card", "[선택지]", "**", "```"):
            self.assertNotIn(forbidden, voice_reply["text"])

        voice_system = server.requests[0]["messages"][0]["content"]
        self.assertIn("지금은 음성 통화 중입니다", voice_system)
        self.assertNotIn("구조화된 운영 요약은", voice_system)
        self.assertNotIn("답변 끝에 후속 선택지가", voice_system)
        self.assertNotIn("블록은 오직 하나의 펜스", voice_system)

        # Explicit voice_call=false must beat the lingering voice-call TTL.
        status, payload = self.request(
            "POST",
            "/api/messages",
            {"from_id": human, "to_id": "hubbot", "room_id": "direct:hubbot", "text": "텍스트 질문", "voice_call": False},
        )
        self.assertEqual(status, 201, payload)
        self.wait_hub_reply(int(payload["id"]))
        text_system = server.requests[1]["messages"][0]["content"]
        self.assertNotIn("지금은 음성 통화 중입니다", text_system)
        self.assertIn("구조화된 운영 요약은", text_system)


class BotToHubBotReportTests(HubBotOpsTestCase):
    """Bounded bot→HubBot replies and zero-loop CEO relay."""

    def _outreach(self, bot_id: str, text: str = "Task #6 상태 알려줘") -> int:
        now = datetime.now(timezone.utc).isoformat().replace("+00:00", "Z")
        self.sqlite_exec(
            "INSERT INTO messages (from_id, to_id, text, sent_at, delivered, from_alias, from_kind, attachments, room_id, reply_to_id) "
            "VALUES ('hubbot', ?, ?, ?, 1, '허브봇', 'peer', NULL, ?, NULL)",
            (bot_id, text, now, f"direct:{bot_id}"),
        )
        row = self.sqlite_one(
            "SELECT id FROM messages WHERE from_id = 'hubbot' AND to_id = ? ORDER BY id DESC LIMIT 1",
            (bot_id,),
        )
        self.assertIsNotNone(row)
        return int(row[0])

    def test_unsolicited_bot_message_is_still_rejected(self) -> None:
        bot = self.create_peer("Hunter")
        status, payload = self.request(
            "POST",
            "/api/messages",
            {"from_id": bot, "to_id": "hubbot", "room_id": "direct:hubbot", "text": "그냥 끼어들기"},
        )
        self.assertEqual(status, 400, payload)
        self.assertIn("hubbot_human_only", str(payload.get("error")))

    def test_bounded_reply_relays_to_ceo_without_answering_back(self) -> None:
        bot = self.create_peer("Hunter")
        self.create_peer("ceo", role="human")
        outreach_id = self._outreach(bot)

        status, payload = self.request(
            "POST",
            "/api/messages",
            {
                "from_id": bot,
                "to_id": "hubbot",
                "room_id": "direct:hubbot",
                "text": "Task #6은 80% 진행 중입니다.",
                "reply_to_id": outreach_id,
            },
        )
        self.assertEqual(status, 201, payload)
        self.assertEqual(payload.get("accepted_as"), "bot_report")

        # The bot reply itself is stored out of the CEO stream.
        stored = self.sqlite_one(
            "SELECT to_id, room_id FROM messages WHERE id = ?",
            (int(payload["id"]),),
        )
        self.assertIsNotNone(stored)
        self.assertEqual(stored[0], "hubbot")
        self.assertEqual(stored[1], f"direct:{bot}")

        # Outreach is marked answered and the CEO gets a concise relay.
        replied = self.sqlite_one("SELECT replied_at FROM messages WHERE id = ?", (outreach_id,))
        self.assertIsNotNone(replied[0])
        ceo_messages = self.messages("direct:hubbot")
        relay = [m for m in ceo_messages if m.get("from_id") == "hubbot" and "보고 도착" in str(m.get("text"))]
        self.assertEqual(len(relay), 1, ceo_messages)
        self.assertIn("Hunter", relay[0]["text"])
        self.assertIn("80% 진행 중", relay[0]["text"])

        # A second reply is still within the cap, a third without new outreach is not.
        for attempt in ("추가 보고 1", "추가 보고 2"):
            status, payload2 = self.request(
                "POST",
                "/api/messages",
                {"from_id": bot, "to_id": "hubbot", "room_id": "direct:hubbot", "text": attempt},
            )
            if attempt == "추가 보고 1":
                self.assertEqual(status, 201, payload2)
            else:
                self.assertEqual(status, 400, payload2)
                self.assertIn("hubbot_human_only", str(payload2.get("error")))

        # Zero loop: HubBot never posted anything back to Hunter.
        to_bot = self.sqlite_one(
            "SELECT COUNT(*) FROM messages WHERE from_id = 'hubbot' AND to_id = ?",
            (bot,),
        )
        self.assertEqual(int(to_bot[0]), 1)  # only the original outreach


class CardNormalizationTests(HubBotOpsTestCase):
    def test_nested_fence_string_items_and_string_callout(self) -> None:
        script = """
import { extractHubBotCard, normalizeHubBotCardSpec, sanitizeHubBotVoiceReply } from __ENGINE_PATH__;

const nested = "```\\n```hubbot-card\\n" +
  JSON.stringify({ title: "상태", items: ["✅ 배포 완료", "⚠️ 결제봇 지연"], callout: "확인 필요" }) +
  "\\n```\\n```";
const parsed = extractHubBotCard(nested);
const standard = extractHubBotCard('요약\\n```hubbot-card\\n{"title":"T"}\\n```\\n[선택지]\\n확인');
console.log(JSON.stringify({
  card: parsed.card,
  remaining: parsed.remainingText,
  standard,
  stringCallout: normalizeHubBotCardSpec({ title: "T", callout: "본문" }),
  voice: sanitizeHubBotVoiceReply('**좋아요**\\n```hubbot-card\\n{"title":"상태","callout":{"tone":"warn","title":"주의","body":"확인 필요"}}\\n```\\n[선택지]\\n- 보기'),
  voiceCardOnly: sanitizeHubBotVoiceReply('```hubbot-card\\n{"title":"상태","callout":{"tone":"warn","title":"주의","body":"확인 필요"}}\\n```'),
}));
""".replace(
            "__ENGINE_PATH__", json.dumps(str(REPO_ROOT / "hubbot_engine.ts"))
        )
        out = _run_bun_script(script)
        card = out["card"]
        self.assertIsNotNone(card)
        self.assertEqual(card["title"], "상태")
        self.assertEqual(len(card["items"]), 2)
        self.assertEqual(card["items"][0]["tone"], "success")
        self.assertEqual(card["items"][1]["tone"], "warn")
        self.assertEqual(card["callout"]["tone"], "warning")
        self.assertEqual(card["callout"]["title"], "요약")
        self.assertEqual(card["callout"]["body"], "확인 필요")
        self.assertEqual(out["remaining"], "")
        self.assertEqual(out["standard"]["card"]["title"], "T")
        self.assertNotIn("hubbot-card", out["standard"]["remainingText"])
        self.assertIn("선택지", out["standard"]["remainingText"])
        self.assertEqual(out["stringCallout"]["callout"]["tone"], "warning")
        self.assertEqual(out["voice"], "좋아요")
        self.assertIn("상태", out["voiceCardOnly"])
        self.assertIn("확인 필요", out["voiceCardOnly"])


if __name__ == "__main__":
    unittest.main()
