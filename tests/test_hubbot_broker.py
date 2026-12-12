"""Offline end-to-end tests for the built-in HubBot broker engine.

Everything here runs against a real local broker subprocess plus local mock
LLM HTTP servers and mock vendor CLIs. No external network access is used.
"""

from __future__ import annotations

import json
import os
import socket
import sqlite3
import stat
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

from tests.test_hubbot_ops import SEEDED_DEFAULT_GUIDELINE_COUNT

REPO_ROOT = Path(__file__).resolve().parents[1]
BROKER_PATH = REPO_ROOT / "broker.remote-hub.ts"
TOKEN = "test-hubbot-broker-token"

MOCK_CLI_STATUS_JSON = json.dumps(
    {
        "codex": {"installed": False, "logged_in": False, "detail": "CLI 미설치"},
        "claude": {"installed": False, "logged_in": False, "detail": "CLI 미설치"},
        "grok": {"installed": False, "logged_in": False, "detail": "CLI 미설치"},
    }
)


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


class MockLLMServer:
    """Tiny OpenAI/Anthropic-compatible local server for deterministic turns."""

    def __init__(self, style: str = "openai", responses: list[dict[str, Any]] | None = None,
                 fail_status: int | None = None) -> None:
        self.style = style
        self.responses = list(responses or [])
        self.fail_status = fail_status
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
                    body = {"raw": raw.decode("utf-8", errors="replace")}
                with outer.lock:
                    outer.requests.append(
                        {
                            "path": urllib.parse.urlsplit(self.path).path,
                            "headers": {k.lower(): v for k, v in self.headers.items()},
                            "body": body,
                        }
                    )
                    if outer.fail_status is not None:
                        status = outer.fail_status
                        payload = {"error": {"message": "mock upstream failure"}}
                    else:
                        response = outer.responses.pop(0) if outer.responses else outer._default_response()
                        status = 200
                        payload = response
                encoded = json.dumps(payload).encode("utf-8")
                self.send_response(status)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(encoded)))
                self.end_headers()
                self.wfile.write(encoded)

        self.httpd = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.thread = threading.Thread(target=self.httpd.serve_forever, daemon=True)
        self.thread.start()
        host, port = self.httpd.server_address[:2]
        self.base_url = f"http://127.0.0.1:{port}"

    def _default_response(self) -> dict[str, Any]:
        if self.style == "anthropic":
            return {"content": [{"type": "text", "text": "확인했습니다. 처리 완료했습니다."}]}
        return {"choices": [{"message": {"role": "assistant", "content": "확인했습니다. 처리 완료했습니다."}}]}

    def close(self) -> None:
        self.httpd.shutdown()
        self.httpd.server_close()
        self.thread.join(timeout=2)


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


def _openai_text(text: str) -> dict[str, Any]:
    return {"choices": [{"message": {"role": "assistant", "content": text}}]}


class HubBotBrokerTestCase(unittest.TestCase):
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
            }
        )
        # Start from a clean environment for every test: never leak a real key.
        self.env.pop("HUBBOT_PROVIDER", None)
        self.env.pop("HUBBOT_AUTH_TYPE", None)
        self.env.pop("HUBBOT_MODEL", None)
        self.env.pop("HUBBOT_BASE_URL", None)
        self.env.pop("HUBBOT_API_KEY", None)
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
        raw_body: bytes | None = None,
    ) -> tuple[int, dict[str, Any]]:
        headers: dict[str, str] = {}
        if token is not None:
            headers["Authorization"] = f"Bearer {token}"
        data = raw_body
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

    def sqlite_exec(self, sql: str, params: tuple[Any, ...] = ()) -> None:
        conn = sqlite3.connect(self.db_path, timeout=5)
        try:
            conn.execute("PRAGMA busy_timeout=3000")
            conn.execute(sql, params)
            conn.commit()
        finally:
            conn.close()

    # -- OpenBot host + child agent fixtures -------------------------------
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
        host_id = self.register_host(host_alias)
        hunter = self.create_host_agent(host_id, "e7d1e4c4", host_alias)
        assistant = self.create_host_agent(host_id, "b2c3d4e5", host_alias)
        return {"host": host_id, "hunter": hunter, "assistant": assistant}

    def use_mock_llm(self, mock: MockLLMServer, *, confirm_before_action: bool = False) -> None:
        status, payload = self.put_config(
            {
                "provider": "openai-compat",
                "base_url": f"{mock.base_url}/v1",
                "model": "mock-model",
                "api_key": "sk-local-test-key-123456",
                "confirm_before_action": confirm_before_action,
            }
        )
        self.assertEqual(status, 200, payload)
        self.assertEqual(payload["config"]["mode"], "autonomous")

    def snapshot(self) -> dict[str, Any]:
        status, payload = self.request("GET", "/api/snapshot")
        self.assertEqual(status, 200, payload)
        return payload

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

    def wait_pending(self, present: bool = True, timeout: float = 8.0) -> dict[str, Any] | None:
        def check() -> dict[str, Any] | None | bool:
            pending = (self.snapshot().get("hubbot") or {}).get("pending_action")
            if present:
                return pending or False
            return True if pending is None else False

        return _wait_for(check, timeout=timeout, description=f"pending_action present={present}")

    def put_config(self, payload: dict[str, Any]) -> tuple[int, dict[str, Any]]:
        return self.request("PUT", "/api/hubbot/config", payload)

    def start_mock(self, style: str = "openai", **kwargs: Any) -> MockLLMServer:
        server = MockLLMServer(style=style, **kwargs)
        self.mock_servers.append(server)
        return server


class SnapshotAndWelcomeTests(HubBotBrokerTestCase):
    def test_snapshot_hubbot_defaults_do_not_change_peers_or_messages_contract(self) -> None:
        snap = self.snapshot()
        self.assertEqual(snap["peers"], [])
        self.assertEqual(len(snap["peers"]), 0)
        self.assertEqual(snap["stats"]["peers_total"], 0)
        self.assertEqual(snap["stats"]["peers_online"], 0)
        self.assertEqual(snap["stats"]["messages_total"], 0)
        hubbot = snap["hubbot"]
        expected = {
            "id": "hubbot",
            "name": "허브봇",
            "display_name": "허브봇",
            "kind": "hubbot",
            "is_builtin": True,
            "status": "online",
            "online": True,
            "room_id": "direct:hubbot",
            "activity": "idle",
            "activity_detail": "기본 운영 모드 (API/구독 연결 가능)",
            "summary": "온보딩·봇 현황·업무 배분·장애 복구를 도와주는 내장 운영 비서",
            "mode": "builtin_stage1",
            "provider": "none",
            "auth_type": "none",
            "model": "",
            "configured": False,
            "confirm_before_action": True,
            "auto_welcome": True,
            "avatar_id": "spark",
            "avatar_color": "teal",
            "pending_action": None,
            "last_message": None,
            "proactive_watchdog": True,
            "stall_threshold_minutes": 15,
            "needs_you_count": 0,
            # The public default operating guidelines are auto-seeded once at startup.
            "active_memories_count": SEEDED_DEFAULT_GUIDELINE_COUNT,
            "running_missions_count": 0,
        }
        for key, value in expected.items():
            self.assertEqual(hubbot.get(key), value, key)
        self.assertEqual(set(hubbot.keys()), set(expected.keys()))

    def test_welcome_is_idempotent(self) -> None:
        human_id = self.create_peer("Owner", "human")
        status, first = self.request("POST", "/api/hubbot/welcome", {})
        self.assertEqual(status, 200, first)
        self.assertTrue(first["seeded"])
        self.assertEqual(first["message"]["from_id"], "hubbot")
        self.assertIn("[선택지]", first["message"]["text"])
        status, second = self.request("POST", "/api/hubbot/welcome", {})
        self.assertEqual(status, 200, second)
        self.assertFalse(second["seeded"])
        self.assertIsNone(second["message"])
        hub_messages = [m for m in self.messages() if m["from_id"] == "hubbot"]
        self.assertEqual(len(hub_messages), 1)
        snap = self.snapshot()
        self.assertEqual(snap["hubbot"]["last_message"]["id"], first["message"]["id"])
        # Welcome is seeded lazily and never inserted at boot: total messages includes only this one.
        self.assertEqual(snap["stats"]["messages_total"], 1)
        self.assertIn(human_id, [m["to_id"] for m in hub_messages])

    def test_reserved_hubbot_identifier_protection(self) -> None:
        for alias in ("hubbot", "허브봇"):
            with self.subTest(alias=alias):
                status, payload = self.request(
                    "POST",
                    "/api/peers",
                    {"alias": alias, "kind": "peer", "role": "bot", "summary": "reserved"},
                )
                self.assertEqual(status, 400, payload)
        status, payload = self.request("POST", "/api/peers", {"alias": "x", "kind": "peer", "role": "bot"})
        self.assertEqual(status, 201, payload)
        peer_id = payload["id"]
        status, _ = self.request("DELETE", f"/api/peers/{peer_id}")
        self.assertEqual(status, 200)
        status, payload = self.request("POST", "/api/peers", {"peer_id": "hubbot", "alias": "Zed", "kind": "peer", "role": "bot"})
        self.assertEqual(status, 400, payload)
        status, payload = self.request("POST", "/unregister", {"id": "hubbot"})
        self.assertEqual(status, 200, payload)


class Stage1DeterministicTests(HubBotBrokerTestCase):
    def _fleet_fixture(self) -> dict[str, str]:
        human = self.create_peer("Owner", "human")
        idle = self.create_peer("IdleBot")
        working = self.create_peer("WorkingBot")
        degraded = self.create_peer("DegradedBot")
        self.sqlite_exec(
            "UPDATE peers SET backend_status = 'degraded', backend_error = ? WHERE id = ?",
            ("upstream 503 from mock", degraded),
        )
        offline = self.create_peer("OfflineBot")
        status, payload = self.request(
            "POST",
            "/api/tasks",
            {"title": "WorkingBot 진행 업무", "assignees": [working], "dispatch": True},
        )
        self.assertEqual(status, 201, payload)
        self.sqlite_exec("UPDATE peers SET status = 'offline' WHERE id = ?", (offline,))
        return {"human": human, "idle": idle, "working": working, "degraded": degraded, "offline": offline}

    def test_onboarding_flow_lists_four_bot_types_and_choices(self) -> None:
        human = self.create_peer("Owner", "human")
        reply = self.ask_hubbot(human, "온보딩 시작")
        text = reply["text"]
        for keyword in ("앱봇", "클라우드 봇", "내 PC·서버 봇", "AI 데스크톱 앱"):
            self.assertIn(keyword, text)
        self.assertIn("[선택지]", text)
        detail = self.ask_hubbot(human, "앱봇(피클·부이) 안내")
        self.assertIn("피클", detail["text"])
        self.assertIn("연결", detail["text"])

    def test_fleet_status_categories_and_workload(self) -> None:
        fixture = self._fleet_fixture()
        reply = self.ask_hubbot(fixture["human"], "봇 현황 보여줘")
        text = reply["text"]
        self.assertIn("작업 중", text)
        self.assertIn("유휴 · 바로 투입 가능", text)
        self.assertIn("API 끊김", text)
        self.assertIn("오프라인", text)
        self.assertIn("WorkingBot", text)
        self.assertIn("IdleBot", text)
        self.assertIn("DegradedBot", text)
        self.assertIn("OfflineBot", text)
        self.assertIn("upstream 503 from mock", text)
        self.assertIn("업무 1개", text)
        self.assertIn("[선택지]", text)

    def test_idle_recommendation_dry_run_confirm_executes_real_task_and_room(self) -> None:
        human = self.create_peer("Owner", "human")
        idle = self.create_peer("IdleBot")
        reply = self.ask_hubbot(human, "유휴 봇에 업무 배분해줘")
        self.assertIn("실행 전 확인이 필요합니다", reply["text"])
        self.assertIn("IdleBot", reply["text"])
        self.assertIn("✅ 확인 · 바로 실행", reply["text"])
        pending = self.wait_pending(True)
        self.assertIn("업무 배정", pending["summary"])
        # Nothing has been created yet.
        status, tasks = self.request("GET", "/api/tasks")
        self.assertEqual(status, 200, tasks)
        self.assertEqual(len(tasks["tasks"]), 0)
        confirm = self.ask_hubbot(human, "확인")
        self.assertIn("✅ 실행했습니다", confirm["text"])
        status, tasks = self.request("GET", "/api/tasks")
        self.assertEqual(status, 200, tasks)
        self.assertEqual(len(tasks["tasks"]), 1)
        task = tasks["tasks"][0]
        self.assertEqual(task["assignees"], [idle])
        self.assertEqual(task["room_id"], f"task:{task['id']}")
        self.assertIn(f"task:{task['id']}", confirm["text"])
        status, rooms = self.request("GET", "/api/rooms")
        self.assertEqual(status, 200, rooms)
        self.assertIn(f"task:{task['id']}", [room["id"] for room in rooms["rooms"]])
        self.wait_pending(False)

    def test_cancel_clears_staged_action_without_side_effects(self) -> None:
        human = self.create_peer("Owner", "human")
        self.create_peer("IdleBot")
        self.ask_hubbot(human, "유휴 봇에 업무 배분")
        self.wait_pending(True)
        cancelled = self.ask_hubbot(human, "취소")
        self.assertIn("취소했습니다", cancelled["text"])
        self.wait_pending(False)
        status, tasks = self.request("GET", "/api/tasks")
        self.assertEqual(status, 200, tasks)
        self.assertEqual(tasks["tasks"], [])

    def test_degraded_bot_diagnosis_and_real_reconnect(self) -> None:
        human = self.create_peer("Owner", "human")
        degraded = self.create_peer("DegradedBot")
        self.sqlite_exec(
            "UPDATE peers SET backend_status = 'degraded', backend_error = ? WHERE id = ?",
            ("oauth token expired", degraded),
        )
        reply = self.ask_hubbot(human, "끊긴 봇 재연결해줘")
        self.assertIn("DegradedBot", reply["text"])
        self.assertIn("oauth token expired", reply["text"])
        self.assertIn("✅ 확인 · 바로 실행", reply["text"])
        self.wait_pending(True)
        result = self.ask_hubbot(human, "실행")
        self.assertIn("재연결 요청을 보냈습니다", result["text"])
        # The real reconnect helper records a heartbeat fallback when no SSE client is attached.
        self.assertIn("heartbeat_fallback", result["text"])
        self.wait_pending(False)
        self.assertIsNotNone(degraded)

    def test_approvals_and_unanswered_digest_and_cleanup(self) -> None:
        human = self.create_peer("Owner", "human")
        bot = self.create_peer("BusyBot")
        status, approval = self.request(
            "POST",
            "/api/approvals",
            {"requester_id": bot, "title": "배포 승인 필요", "summary": "release window"},
        )
        self.assertEqual(status, 201, approval)
        # Create an unanswered message from the human to the bot.
        status, sent = self.request(
            "POST",
            "/api/messages",
            {"from_id": human, "to_id": bot, "text": "확인 부탁드립니다"},
        )
        self.assertEqual(status, 201, sent)
        self.sqlite_exec("UPDATE messages SET delivered = 1 WHERE id = ?", (sent["id"],))
        _wait_for(
            lambda: next((p.get("unanswered_count") or 0) for p in self.snapshot()["peers"] if p["id"] == bot) >= 1,
            timeout=5.0,
            description="unanswered message count",
        )
        reply = self.ask_hubbot(human, "승인·미응답 확인")
        self.assertIn("배포 승인 필요", reply["text"])
        self.assertIn("미응답", reply["text"])
        self.assertIn("미응답 모두 정리", reply["text"])
        staged = self.ask_hubbot(human, "미응답 모두 정리")
        self.assertIn("실행 전 확인이 필요합니다", staged["text"])
        self.wait_pending(True)
        done = self.ask_hubbot(human, "확인")
        self.assertIn("정리했습니다", done["text"])
        peers = self.snapshot()["peers"]
        self.assertEqual(next(p.get("unanswered_count") for p in peers if p["id"] == bot), 0)


class AutonomousLLMTests(HubBotBrokerTestCase):
    def test_autonomous_multi_step_tool_loop_without_confirmation(self) -> None:
        human = self.create_peer("Owner", "human")
        idle = self.create_peer("IdleBot")
        mock = self.start_mock(
            "openai",
            responses=[
                _openai_tool_call("call_status", "get_fleet_status", {}),
                _openai_tool_call("call_task", "create_and_assign_task", {"title": "자동 배정 업무", "bot_id": idle}),
                _openai_text("업무를 배정했습니다. 계속 지켜보겠습니다."),
            ],
        )
        status, payload = self.put_config(
            {
                "provider": "openai-compat",
                "base_url": f"{mock.base_url}/v1",
                "model": "mock-model",
                "api_key": "sk-local-test-key-123456",
                "confirm_before_action": False,
            }
        )
        self.assertEqual(status, 200, payload)
        self.assertEqual(payload["config"]["mode"], "autonomous")
        reply = self.ask_hubbot(human, "유휴 봇에 업무 하나 배정해줘", timeout=15.0)
        self.assertIn("업무를 배정했습니다", reply["text"])
        self.assertEqual(len(mock.requests), 3)
        self.assertEqual(mock.requests[0]["path"], "/v1/chat/completions")
        self.assertTrue(mock.requests[0]["headers"].get("authorization", "").startswith("Bearer sk-local"))
        status, tasks = self.request("GET", "/api/tasks")
        self.assertEqual(status, 200, tasks)
        self.assertEqual(len(tasks["tasks"]), 1)
        self.assertEqual(tasks["tasks"][0]["assignees"], [idle])
        self.assertEqual(tasks["tasks"][0]["title"], "자동 배정 업무")
        self.wait_pending(False)

    def test_autonomous_confirmation_stages_then_executes_exact_action(self) -> None:
        human = self.create_peer("Owner", "human")
        idle = self.create_peer("IdleBot")
        mock = self.start_mock(
            "openai",
            responses=[
                _openai_tool_call("call_task", "create_and_assign_task", {"title": "확인 후 배정", "bot_id": idle}),
            ],
        )
        status, payload = self.put_config(
            {
                "provider": "openai-compat",
                "base_url": f"{mock.base_url}/v1",
                "model": "mock-model",
                "api_key": "sk-local-test-key-123456",
                "confirm_before_action": True,
            }
        )
        self.assertEqual(status, 200, payload)
        reply = self.ask_hubbot(human, "새 업무를 배정해줘", timeout=15.0)
        self.assertIn("실행 전 확인이 필요합니다", reply["text"])
        self.assertEqual(len(mock.requests), 1)
        pending = self.wait_pending(True)
        self.assertIn("확인 후 배정", pending["summary"])
        status, tasks = self.request("GET", "/api/tasks")
        self.assertEqual(tasks["tasks"], [])
        confirmed = self.ask_hubbot(human, "✅ 확인 · 바로 실행")
        self.assertIn("✅ 실행했습니다", confirmed["text"])
        status, tasks = self.request("GET", "/api/tasks")
        self.assertEqual(len(tasks["tasks"]), 1)
        self.assertEqual(tasks["tasks"][0]["title"], "확인 후 배정")
        # Confirming the staged action never calls the LLM again.
        self.assertEqual(len(mock.requests), 1)

    def test_autonomous_graceful_fallback_on_http_429(self) -> None:
        human = self.create_peer("Owner", "human")
        self.create_peer("IdleBot")
        mock = self.start_mock("openai", fail_status=429)
        status, payload = self.put_config(
            {
                "provider": "openai-compat",
                "base_url": f"{mock.base_url}/v1",
                "model": "mock-model",
                "api_key": "sk-local-test-key-123456",
                "confirm_before_action": True,
            }
        )
        self.assertEqual(status, 200, payload)
        reply = self.ask_hubbot(human, "봇 현황 보여줘", timeout=15.0)
        self.assertIn("1단계 기본 모드로 응답합니다", reply["text"])
        self.assertIn("유휴 · 바로 투입 가능", reply["text"])
        self.assertNotIn("sk-local-test-key-123456", reply["text"])

    def test_anthropic_messages_tool_roundtrip(self) -> None:
        human = self.create_peer("Owner", "human")
        self.create_peer("IdleBot")
        mock = self.start_mock(
            "anthropic",
            responses=[
                {"content": [{"type": "tool_use", "id": "tool_1", "name": "get_fleet_status", "input": {}}]},
                {"content": [{"type": "text", "text": "현재 유휴 봇 1대를 확인했습니다."}]},
            ],
        )
        status, payload = self.put_config(
            {
                "provider": "anthropic",
                "base_url": f"{mock.base_url}/v1",
                "model": "claude-test",
                "api_key": "sk-ant-local-test-key-123456",
                "confirm_before_action": False,
            }
        )
        self.assertEqual(status, 200, payload)
        reply = self.ask_hubbot(human, "현재 상태를 확인해줘", timeout=15.0)
        self.assertIn("유휴 봇 1대", reply["text"])
        self.assertEqual(len(mock.requests), 2)
        first = mock.requests[0]
        self.assertEqual(first["path"], "/v1/messages")
        self.assertEqual(first["headers"].get("x-api-key"), "sk-ant-local-test-key-123456")
        self.assertTrue(first["body"].get("tools"))
        second = mock.requests[1]["body"]
        roles = [message.get("role") for message in second.get("messages", [])]
        self.assertIn("assistant", roles)
        self.assertIn("user", roles)


class HostEnvironmentSeparationTests(HubBotBrokerTestCase):
    """Stage-1 + prompt must separate server·host runtimes from agent bots."""

    def test_fleet_status_separates_agent_bots_from_server_hosts(self) -> None:
        human = self.create_peer("Owner", "human")
        fleet = self.host_fleet()
        reply = self.ask_hubbot(human, "봇 현황 보여줘")
        text = reply["text"]
        # Two clearly separated sections.
        self.assertIn("🤖 **에이전트 봇**", text)
        self.assertIn("🖥️ **서버·호스트 환경 (업무 배정 제외)**", text)
        self.assertIn("업무 배정 불가", text)
        self.assertIn("하위 에이전트 2대", text)
        # Real bot names, never raw internal aliases.
        self.assertIn("헌터", text)
        self.assertIn("비서", text)
        self.assertNotIn("OpenBot-Mac-agent-e7d1e4c4", text)
        self.assertNotIn("OpenBot-Mac-agent-b2c3d4e5", text)
        self.assertNotIn(fleet["hunter"], text)
        # Only the two child agent bots are idle/assignable candidates.
        self.assertIn("유휴 · 바로 투입 가능 (2)", text)
        self.assertIn("[선택지]", text)

    def test_host_only_hub_never_recommends_the_host(self) -> None:
        human = self.create_peer("Owner", "human")
        self.register_host("OpenBot-Mac", agents=[])
        reply = self.ask_hubbot(human, "유휴 봇 추천해줘")
        text = reply["text"]
        self.assertIn("유휴 봇이 없습니다", text)
        self.assertIn("OpenBot-Mac", text)
        self.assertNotIn("새 업무를 배정하세요", text)

    def test_snapshot_propagates_display_names_and_categories(self) -> None:
        human = self.create_peer("Owner", "human")
        fleet = self.host_fleet()
        peers = self.request("GET", "/api/snapshot")[1]["peers"]
        host = next(peer for peer in peers if peer["kind"] == "openbot-host")
        self.assertEqual(host["display_name"], "OpenBot-Mac")
        self.assertEqual(host["id"], fleet["host"])
        child = next(peer for peer in peers if peer.get("host_id") == host["id"])
        self.assertEqual(child["display_name"], "헌터")
        self.assertEqual(child["agent_name"], "헌터")
        reply = self.ask_hubbot(human, "봇 상태 알려줘")
        # Human-facing text never leaks the raw `*-agent-<uuid>` alias.
        self.assertNotIn(child["alias"], reply["text"])
        self.assertIn("헌터", reply["text"])

    def test_assign_task_to_host_is_rejected_with_child_bot_names(self) -> None:
        human = self.create_peer("Owner", "human")
        fleet = self.host_fleet()
        mock = self.start_mock(
            "openai",
            responses=[
                _openai_tool_call("call_task", "create_and_assign_task", {"title": "호스트에 배정", "bot_id": fleet["host"]}),
                _openai_text("호스트 환경에는 업무를 배정할 수 없습니다."),
            ],
        )
        self.use_mock_llm(mock)
        reply = self.ask_hubbot(human, "OpenBot-Mac에 업무를 배정해줘", timeout=15.0)
        self.assertIn("호스트 환경", reply["text"])
        # The tool result handed back to the LLM explains why and names the real bots.
        self.assertEqual(len(mock.requests), 2)
        tool_messages = [
            message for message in mock.requests[1]["body"]["messages"]
            if message.get("role") == "tool"
        ]
        self.assertTrue(tool_messages, mock.requests[1]["body"]["messages"])
        tool_text = " ".join(str(message.get("content") or "") for message in tool_messages)
        self.assertIn('"ok":false', tool_text)
        self.assertIn("서버·호스트", tool_text)
        self.assertIn("헌터", tool_text)
        self.assertIn("비서", tool_text)
        # No real task was created for the host runtime.
        status, tasks = self.request("GET", "/api/tasks")
        self.assertEqual(status, 200, tasks)
        self.assertEqual(tasks["tasks"], [])

    def test_llm_prompt_splits_agent_bots_and_hosts_and_keeps_ops_guidance(self) -> None:
        human = self.create_peer("Owner", "human")
        fleet = self.host_fleet()
        mock = self.start_mock("openai", responses=[_openai_text("확인했습니다.")] * 2)
        self.use_mock_llm(mock)
        self.ask_hubbot(human, "봇 현황 보여줘", timeout=15.0)
        system_prompt = mock.requests[0]["body"]["messages"][0]["content"]
        self.assertIn("[실제 에이전트 봇 목록 (업무 배정·대화 가능)]", system_prompt)
        self.assertIn("[서버·호스트 환경 목록 (모니터링·복구 전용 — 업무 배정 절대 금지)]", system_prompt)
        self.assertIn("헌터", system_prompt)
        self.assertIn("OpenBot-Mac", system_prompt)
        self.assertIn("업무 배정 불가", system_prompt)
        self.assertIn("display_name", system_prompt)
        self.assertNotIn("OpenBot-Mac-agent-e7d1e4c4", system_prompt)
        # Built-in public ops knowledge is ALWAYS embedded.
        self.assertIn("[peers-bridge 운영 핵심 지식", system_prompt)
        self.assertIn("[허브 기본 운영 원칙]", system_prompt)
        # Internal ids are present ONLY for tool calls, alongside a rule that forbids saying them.
        self.assertIn(f"id: {fleet['host']}", system_prompt)
        self.assertIn("내부 코드를 절대 말하지 마세요", system_prompt)

    def test_ops_guidance_survives_deleted_memories(self) -> None:
        human = self.create_peer("Owner", "human")
        self.host_fleet()
        status, listed = self.request("GET", "/api/hubbot/memories")
        self.assertEqual(status, 200, listed)
        for memory in listed["memories"]:
            self.request("DELETE", f"/api/hubbot/memories/{memory['id']}")
        self.assertEqual(self.request("GET", "/api/hubbot/memories")[1]["memories"], [])
        mock = self.start_mock("openai", responses=[_openai_text("확인했습니다.")] * 2)
        self.use_mock_llm(mock)
        self.ask_hubbot(human, "봇 현황 보여줘", timeout=15.0)
        system_prompt = mock.requests[0]["body"]["messages"][0]["content"]
        self.assertIn("[peers-bridge 운영 핵심 지식", system_prompt)
        self.assertIn("[허브 기본 운영 원칙]", system_prompt)
        self.assertIn("호스트/서버 환경", system_prompt)
        self.assertIn("표시 이름", system_prompt)


class DualAuthAndSecurityTests(HubBotBrokerTestCase):
    def test_api_key_masking_redaction_and_snapshot_privacy(self) -> None:
        status, payload = self.put_config(
            {
                "provider": "openai",
                "model": "gpt-4.1-mini",
                "api_key": "sk-super-secret-key-9876543210",
            }
        )
        self.assertEqual(status, 200, payload)
        config = payload["config"]
        self.assertTrue(config["has_api_key"])
        self.assertTrue(config["api_key_hint"].startswith("sk-s"))
        self.assertNotIn("sk-super-secret-key-9876543210", json.dumps(config))
        status, fetched = self.request("GET", "/api/hubbot/config")
        self.assertEqual(status, 200, fetched)
        self.assertNotIn("sk-super-secret-key-9876543210", json.dumps(fetched))
        snap = self.snapshot()
        self.assertNotIn("sk-super-secret-key-9876543210", json.dumps(snap))
        self.assertEqual(snap["hubbot"]["mode"], "autonomous")
        self.assertEqual(snap["hubbot"]["provider"], "openai")
        self.assertEqual(snap["hubbot"]["auth_type"], "api_key")
        # Clearing the key drops back to Stage-1 without leaking the old value.
        status, cleared = self.put_config({"provider": "openai", "clear_api_key": True})
        self.assertEqual(status, 200, cleared)
        self.assertFalse(cleared["config"]["has_api_key"])
        self.assertEqual(cleared["config"]["mode"], "builtin_stage1")
        self.assertNotIn("sk-super-secret-key-9876543210", json.dumps(cleared))

    def test_ssrf_url_rejection_and_loopback_allow(self) -> None:
        # Cloud metadata / link-local / unspecified / non-http(s) targets are always
        # rejected FIRST, even for providers with allow_private_http: true.
        for bad_url in (
            "http://169.254.169.254/latest/meta-data",
            "http://169.254.170.2/v2/credentials",
            "http://[fe80::1]/v1",
            "http://[fd00:ec2::254]/latest/meta-data",
            "http://0.0.0.0/v1",
            "http://metadata.google.internal/computeMetadata/v1",
            "http://metadata/v1",
            "file:///etc/passwd",
            "ftp://example.com/v1",
            "javascript:alert(1)",
        ):
            for provider in ("ollama", "ocx-proxy"):
                with self.subTest(url=bad_url, provider=provider):
                    status, payload = self.put_config(
                        {"provider": provider, "base_url": bad_url, "model": "local"}
                    )
                    self.assertEqual(status, 400, payload)
                    self.assertIn("base_url", payload.get("message", ""))

        # Public cloud providers STILL reject private LAN / Docker http:// URLs.
        for bad_url in (
            "http://192.168.1.20/v1",
            "http://10.0.0.5/v1",
            "http://host.docker.internal:11434/v1",
            "http://example.com/v1",
        ):
            with self.subTest(url=bad_url):
                status, payload = self.put_config(
                    {"provider": "openai", "base_url": bad_url, "model": "local", "api_key": "sk-cloud-key-123456"}
                )
                self.assertEqual(status, 400, payload)
                self.assertIn("base_url", payload.get("message", ""))

        # Local / custom / proxy providers explicitly allow private LAN and Docker http://.
        for provider, good_url in (
            ("ollama", "http://192.168.1.50:11434/v1"),
            ("ollama", "http://host.docker.internal:11434/v1"),
            ("ocx-proxy", "http://192.168.1.50:8080/v1"),
            ("ocx-proxy", "http://host.docker.internal:8080/v1"),
        ):
            with self.subTest(provider=provider, url=good_url):
                status, payload = self.put_config(
                    {"provider": provider, "base_url": good_url, "model": "local-model"}
                )
                self.assertEqual(status, 200, payload)
                self.assertEqual(payload["config"]["base_url"], good_url)

        status, payload = self.put_config(
            {"provider": "openai-compat", "base_url": "http://127.0.0.1:11434/v1", "model": "llama3.1"}
        )
        self.assertEqual(status, 200, payload)
        self.assertEqual(payload["config"]["mode"], "autonomous")
        self.assertEqual(payload["config"]["provider"], "ollama")
        status, payload = self.put_config(
            {"provider": "oauth-bearer", "base_url": "http://localhost:9999/v1", "oauth_token": "oauth-token-abc"}
        )
        self.assertEqual(status, 200, payload)

    def test_provider_aliases_never_return_unknown_provider(self) -> None:
        cases = [
            ("ollama", "ollama"),
            ("openai-compat", "ollama"),
            ("ollama-compat", "ollama"),
            ("custom", "ollama"),
            ("custom-openai", "ollama"),
            ("litellm", "ollama"),
            ("vllm", "ollama"),
            ("zai", "zai"),
            ("z.ai", "zai"),
            ("glm", "zai"),
            ("glm-coding", "zai"),
            ("deepseek", "deepseek"),
            ("xai", "xai"),
            ("grok", "xai"),
            ("moonshot", "moonshot"),
            ("kimi", "kimi-coding"),
            ("kimi-coding", "kimi-coding"),
            ("qwen", "qwen-cloud"),
            ("dashscope", "qwen-cloud"),
            ("custom-anthropic", "anthropic-compat"),
            ("anthropic-compat", "anthropic-compat"),
            ("ocx", "ocx-proxy"),
            ("opencodex", "ocx-proxy"),
            ("ocx-proxy", "ocx-proxy"),
        ]
        for requested, canonical in cases:
            with self.subTest(provider=requested):
                status, payload = self.put_config({"provider": requested})
                self.assertEqual(status, 200, payload)
                self.assertEqual(payload["config"]["provider"], canonical,
                                 f"{requested} should normalize to {canonical}")

    def test_zai_coding_plan_config_strips_trailing_chat_completions(self) -> None:
        status, payload = self.put_config(
            {
                "provider": "zai",
                "base_url": "https://api.z.ai/api/coding/paas/v4/chat/completions",
                "model": "glm-5.3-flash",
                "api_key": "zai-test-key-123456",
            }
        )
        self.assertEqual(status, 200, payload)
        self.assertEqual(payload["config"]["provider"], "zai")
        self.assertEqual(payload["config"]["base_url"], "https://api.z.ai/api/coding/paas/v4")
        self.assertEqual(payload["config"]["model"], "glm-5.3-flash")
        self.assertEqual(payload["config"]["mode"], "autonomous")
        # Trailing /messages suffix is stripped for Anthropic-style providers too.
        status, payload = self.put_config(
            {
                "provider": "custom-anthropic",
                "base_url": "https://api.anthropic.com/v1/messages/",
                "model": "claude-sonnet-4-5",
            }
        )
        self.assertEqual(status, 200, payload)
        self.assertEqual(payload["config"]["provider"], "anthropic-compat")
        self.assertEqual(payload["config"]["base_url"], "https://api.anthropic.com/v1")

    def test_connection_test_supports_zai_and_ollama_overrides(self) -> None:
        mock = self.start_mock("openai")
        base_url = f"{mock.base_url}/api/coding/paas/v4"
        for provider in ("zai", "ollama"):
            with self.subTest(provider=provider):
                mock.requests.clear()
                status, payload = self.request(
                    "POST",
                    "/api/hubbot/test",
                    {
                        "provider": provider,
                        "base_url": base_url,
                        "model": "glm-5.3-flash",
                        "api_key": f"{provider}-test-key-123456",
                    },
                )
                self.assertEqual(status, 200, payload)
                self.assertTrue(payload.get("ok"), payload)
                self.assertEqual(payload.get("provider"), provider)
                self.assertEqual(len(mock.requests), 1)
                request = mock.requests[0]
                self.assertEqual(request["path"], "/api/coding/paas/v4/chat/completions")
                self.assertEqual(request["headers"].get("authorization"), f"Bearer {provider}-test-key-123456")

    def test_oauth_token_atomic_0600_storage_and_delete_reset(self) -> None:
        status, payload = self.put_config(
            {
                "provider": "oauth-bearer",
                "base_url": "https://api.example.com/v1",
                "model": "o4-mini",
                "oauth_token": "oauth-secret-token-abcdef",
                "oauth_refresh_token": "refresh-secret-token-abcdef",
            }
        )
        self.assertEqual(status, 200, payload)
        self.assertTrue(payload["config"]["has_oauth_token"])
        credentials = self.root / "hubbot-credentials.json"
        self.assertTrue(credentials.exists())
        mode = stat.S_IMODE(credentials.stat().st_mode)
        self.assertEqual(mode, 0o600)
        raw = credentials.read_text(encoding="utf-8")
        self.assertIn("oauth-secret-token-abcdef", raw)
        status, fetched = self.request("GET", "/api/hubbot/config")
        self.assertEqual(status, 200, fetched)
        self.assertNotIn("oauth-secret-token-abcdef", json.dumps(fetched))
        self.assertNotIn("oauth-secret-token-abcdef", json.dumps(self.snapshot()))
        status, deleted = self.request("DELETE", "/api/hubbot/config")
        self.assertEqual(status, 200, deleted)
        self.assertEqual(deleted["config"]["mode"], "builtin_stage1")
        self.assertEqual(deleted["config"]["provider"], "none")
        self.assertEqual(deleted["config"]["auth_type"], "none")
        self.assertFalse(deleted["config"]["has_api_key"])
        self.assertFalse(deleted["config"]["has_oauth_token"])


class SubscriptionAuthTests(HubBotBrokerTestCase):
    def _install_mock_cli(self, name: str, script: str) -> Path:
        bin_dir = self.root / "bin"
        bin_dir.mkdir(exist_ok=True)
        path = bin_dir / name
        path.write_text(script, encoding="utf-8")
        path.chmod(0o755)
        return bin_dir

    def _env_for_mock_cli(self, bin_dir: Path) -> None:
        # The broker is already running in setUp; restart it with PATH + no probe mock.
        self._stop_broker()
        env = self.env.copy()
        env["PATH"] = f"{bin_dir}{os.pathsep}{env.get('PATH', '')}"
        env.pop("HUBBOT_CLI_PROBE_MOCK", None)
        self.env = env
        self.broker = subprocess.Popen(
            ["bun", str(BROKER_PATH)],
            cwd=REPO_ROOT,
            env=env,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        _wait_for(self._health_ok, timeout=10.0, description="broker health after PATH change")

    def test_device_code_flow_parses_allow_listed_url_and_code(self) -> None:
        script = """#!/bin/sh
if [ "$1" = "--version" ]; then echo "codex 9.9.9"; exit 0; fi
if [ "$1" = "login" ] && [ "$2" = "status" ]; then echo '{"logged_in":false}'; exit 0; fi
if [ "$1" = "login" ] && [ "$2" = "--device-auth" ]; then
  echo "Open https://auth.openai.com/device"
  echo "Enter code: WXYZ-1234"
  sleep 1
  exit 0
fi
exit 1
"""
        bin_dir = self._install_mock_cli("codex", script)
        self._env_for_mock_cli(bin_dir)
        status, payload = self.request("POST", "/api/hubbot/auth/start", {"provider": "chatgpt-sub"})
        self.assertEqual(status, 200, payload)
        flow = payload["flow"]
        self.assertEqual(flow["provider"], "chatgpt-sub")
        self.assertFalse(flow["accepts_code_paste"])
        self.assertEqual(flow["authorization_url"], "https://auth.openai.com/device")
        self.assertEqual(flow["user_code"], "WXYZ-1234")
        _wait_for(
            lambda: self.request("GET", f"/api/hubbot/auth/status?flow_id={flow['flow_id']}")[1]["flow"]["phase"] == "succeeded",
            timeout=6.0,
            description="device auth success",
        )
        status, config = self.request("GET", "/api/hubbot/config")
        self.assertEqual(status, 200, config)
        self.assertEqual(config["config"]["provider"], "chatgpt-sub")
        self.assertEqual(config["config"]["auth_type"], "subscription")
        self.assertEqual(config["config"]["mode"], "autonomous")

    def test_paste_code_claude_flow_accepts_sanitized_code(self) -> None:
        script = """#!/bin/sh
if [ "$1" = "--version" ]; then echo "claude 9.9.9"; exit 0; fi
if [ "$1" = "auth" ] && [ "$2" = "status" ]; then echo '{"logged_in":false}'; exit 0; fi
if [ "$1" = "auth" ] && [ "$2" = "login" ]; then
  echo "Open https://claude.ai/oauth/authorize?client=test"
  echo "Paste code:"
  read CODE
  echo "accepted:$CODE"
  exit 0
fi
exit 1
"""
        bin_dir = self._install_mock_cli("claude", script)
        self._env_for_mock_cli(bin_dir)
        status, payload = self.request("POST", "/api/hubbot/auth/start", {"provider": "claude-sub"})
        self.assertEqual(status, 200, payload)
        flow = payload["flow"]
        self.assertTrue(flow["accepts_code_paste"])
        self.assertEqual(flow["authorization_url"], "https://claude.ai/oauth/authorize?client=test")
        _wait_for(lambda: bool(flow["flow_id"]), description="flow id")
        status, submitted = self.request(
            "POST",
            "/api/hubbot/auth/submit-code",
            {"flow_id": flow["flow_id"], "code": "abc-123\nmalicious\r\nline"},
        )
        self.assertEqual(status, 200, submitted)
        _wait_for(
            lambda: self.request("GET", f"/api/hubbot/auth/status?flow_id={flow['flow_id']}")[1]["flow"]["phase"] == "succeeded",
            timeout=6.0,
            description="paste code auth success",
        )
        status, config = self.request("GET", "/api/hubbot/config")
        self.assertEqual(config["config"]["provider"], "claude-sub")
        self.assertEqual(config["config"]["auth_type"], "subscription")

    def test_cancel_and_signout_subscription_flow(self) -> None:
        script = """#!/bin/sh
if [ "$1" = "--version" ]; then echo "codex 9.9.9"; exit 0; fi
if [ "$1" = "login" ] && [ "$2" = "status" ]; then echo '{"logged_in":false}'; exit 0; fi
if [ "$1" = "login" ] && [ "$2" = "--device-auth" ]; then
  echo "Open https://auth.openai.com/device"
  echo "Enter code: HOLD-9999"
  sleep 20
  exit 0
fi
exit 1
"""
        bin_dir = self._install_mock_cli("codex", script)
        self._env_for_mock_cli(bin_dir)
        status, payload = self.request("POST", "/api/hubbot/auth/start", {"provider": "chatgpt-sub"})
        self.assertEqual(status, 200, payload)
        flow_id = payload["flow"]["flow_id"]
        status, cancelled = self.request("POST", "/api/hubbot/auth/cancel", {"flow_id": flow_id})
        self.assertEqual(status, 200, cancelled)
        self.assertEqual(cancelled["flow"]["phase"], "cancelled")
        status, final = self.request("GET", f"/api/hubbot/auth/status?flow_id={flow_id}")
        self.assertEqual(final["flow"]["phase"], "cancelled")
        status, signed_out = self.request("POST", "/api/hubbot/auth/signout", {"provider": "chatgpt-sub"})
        self.assertEqual(status, 200, signed_out)
        self.assertEqual(signed_out["config"]["provider"], "none")
        self.assertEqual(signed_out["config"]["mode"], "builtin_stage1")


class DirectAliasRouteTests(HubBotBrokerTestCase):
    def test_non_api_hubbot_routes_enforce_auth_and_match_api_payloads(self) -> None:
        cases = [
            ("GET", "/hubbot/config", None),
            ("PUT", "/hubbot/config", {"provider": "openai", "api_key": "sk-noauth-test-key-123456"}),
            ("POST", "/hubbot/welcome", {}),
            ("POST", "/hubbot/test", {}),
            ("GET", "/hubbot/auth/status", None),
        ]
        for method, path, body in cases:
            with self.subTest(method=method, path=path):
                status, payload = self.request(method, path, body, token=None)
                self.assertEqual(status, 401, payload)
                self.assertEqual(payload.get("error"), "unauthorized")

        status, alias_config = self.request("GET", "/hubbot/config")
        self.assertEqual(status, 200, alias_config)
        status, api_config = self.request("GET", "/api/hubbot/config")
        self.assertEqual(status, 200, api_config)
        self.assertEqual(alias_config["config"], api_config["config"])
        self.assertEqual(alias_config["providers"], api_config["providers"])

        status, alias_welcome = self.request("POST", "/hubbot/welcome", {})
        self.assertEqual(status, 200, alias_welcome)
        self.assertTrue(alias_welcome["seeded"])
        status, second = self.request("POST", "/api/hubbot/welcome", {})
        self.assertEqual(status, 200, second)
        self.assertFalse(second["seeded"])

        status, test_result = self.request("POST", "/hubbot/test", {})
        self.assertEqual(status, 200, test_result)
        self.assertIn("mode", test_result)
        self.assertEqual(test_result["mode"], "builtin_stage1")

class EmptyChunkedBodyAndConfigHardeningTests(HubBotBrokerTestCase):
    """Gate: Cloudflare-Tunnel bodyless POSTs (empty chunked) must never 500."""

    def raw_post(self, path: str, *, body: bytes | None = None, chunked: bool = True) -> tuple[int, bytes]:
        head = [
            f"POST {path} HTTP/1.1",
            f"Host: 127.0.0.1:{self.port}",
            f"Authorization: Bearer {TOKEN}",
            "Content-Type: application/json",
            "Connection: close",
        ]
        if chunked:
            head.append("Transfer-Encoding: chunked")
            payload = b"0\r\n\r\n"
        else:
            data = body or b""
            head.append(f"Content-Length: {len(data)}")
            payload = data
        request = ("\r\n".join(head) + "\r\n\r\n").encode("ascii") + payload
        with socket.create_connection(("127.0.0.1", self.port), timeout=10) as conn:
            conn.sendall(request)
            buf = b""
            while b"\r\n\r\n" not in buf:
                chunk = conn.recv(65536)
                if not chunk:
                    break
                buf += chunk
            header_blob, _, rest = buf.partition(b"\r\n\r\n")
            parts = header_blob.split(b" ", 2)
            status = int(parts[1]) if len(parts) > 1 else 0
            length = 0
            for line in header_blob.split(b"\r\n")[1:]:
                if line.lower().startswith(b"content-length:"):
                    try:
                        length = int(line.split(b":", 1)[1].strip())
                    except ValueError:
                        length = 0
            body_bytes = rest
            while len(body_bytes) < length:
                chunk = conn.recv(65536)
                if not chunk:
                    break
                body_bytes += chunk
            return status, body_bytes

    def test_empty_chunked_body_never_returns_500(self) -> None:
        # Mobile sends a bodyless POST that Cloudflare Tunnel delivers as an empty
        # chunked stream (`0\r\n\r\n`); Bun resolves `req.json()` to null there.
        for path in (
            "/hubbot/test",
            "/api/hubbot/test",
            "/hubbot/welcome",
            "/api/hubbot/welcome",
            "/hubbot/watchdog/scan",
            "/api/hubbot/watchdog/scan",
            "/hubbot/dream",
            "/api/hubbot/dream",
            "/api/hubbot/neverstuck/diagnose",
            "/api/rooms/hide-completed",
        ):
            with self.subTest(path=path):
                status, raw = self.raw_post(path)
                self.assertNotIn(status, (400, 500), f"{path} -> {status} {raw[:200]!r}")
                self.assertEqual(status, 200, f"{path} -> {status} {raw[:200]!r}")

    def test_json_null_body_never_returns_500(self) -> None:
        for path in ("/hubbot/test", "/api/hubbot/test", "/hubbot/watchdog/scan"):
            with self.subTest(path=path):
                status, raw = self.raw_post(path, body=b"null", chunked=False)
                self.assertNotIn(status, (400, 500), f"{path} -> {status} {raw[:200]!r}")
                self.assertEqual(status, 200, f"{path} -> {status} {raw[:200]!r}")

    def test_invalid_json_body_on_optional_routes_degrades_to_empty_object(self) -> None:
        status, raw = self.raw_post("/hubbot/test", body=b"{not-json", chunked=False)
        self.assertEqual(status, 200, raw[:200])

    def test_configured_requires_a_real_credential(self) -> None:
        # zai autopopulates base_url, but without an api_key it is NOT connected.
        status, payload = self.put_config({"provider": "zai"})
        self.assertEqual(status, 200, payload)
        self.assertEqual(payload["config"]["mode"], "builtin_stage1")
        self.assertFalse(payload["config"]["configured"])

        status, payload = self.put_config({"provider": "zai", "api_key": "zai-live-key-123456"})
        self.assertEqual(status, 200, payload)
        self.assertEqual(payload["config"]["mode"], "autonomous")
        self.assertTrue(payload["config"]["configured"])

        # Keyless local gateway (ocx-proxy): a base_url alone is enough.
        status, payload = self.put_config(
            {"provider": "ocx-proxy", "base_url": "http://127.0.0.1:8080/v1", "clear_api_key": True}
        )
        self.assertEqual(status, 200, payload)
        self.assertEqual(payload["config"]["provider"], "ocx-proxy")
        self.assertEqual(payload["config"]["mode"], "autonomous")
        self.assertTrue(payload["config"]["configured"])
        self.assertFalse(payload["config"]["has_oauth_token"])

    def test_corrupted_non_string_config_fields_never_crash(self) -> None:
        corrupted = {
            "provider": 12345,
            "auth_type": ["api_key"],
            "model": {"nested": True},
            "base_url": 42,
            "api_key": ["not", "a", "string"],
            "oauth_refresh_url": False,
            "stall_threshold_minutes": "not-a-number",
            "system_prompt_extra": 9,
            "confirm_before_action": "yes",
            "auto_welcome": 0,
            "proactive_watchdog": {},
        }
        self.sqlite_exec(
            "INSERT INTO hub_settings (key, value) VALUES ('hubbot_config', ?) "
            "ON CONFLICT(key) DO UPDATE SET value = excluded.value",
            (json.dumps(corrupted),),
        )
        status, payload = self.request("GET", "/api/hubbot/config")
        self.assertEqual(status, 200, payload)
        self.assertEqual(payload["config"]["provider"], "none")
        self.assertEqual(payload["config"]["mode"], "builtin_stage1")
        self.assertFalse(payload["config"]["configured"])

        status, payload = self.put_config({})
        self.assertEqual(status, 200, payload)
        self.assertEqual(payload["config"]["provider"], "none")

        status, payload = self.put_config({"provider": "zai", "api_key": "recovered-key-123456"})
        self.assertEqual(status, 200, payload)
        self.assertEqual(payload["config"]["provider"], "zai")
        self.assertEqual(payload["config"]["mode"], "autonomous")


if __name__ == "__main__":
    unittest.main()
