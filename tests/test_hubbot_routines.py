"""Offline end-to-end tests for HubBot scheduled autonomous routines.

Covers the dedicated routines store + IANA timezone scheduler, the chat tools
(`list_routines`, `create_routine`, `update_routine`, `delete_routine`,
`run_routine_now`), the REST surface (both `/api/hubbot/routines` and the
CF-Access-bypassing `/hubbot/routines` aliases), unattended execution safety
(`[SILENT]`, destructive-tool blocking, pre-approved outreach) and the broker
scheduler timer.

Everything runs against a real local broker subprocess; no external network
access is used and the deterministic watchdog timer is disabled.
"""

from __future__ import annotations

import json
import os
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
from datetime import datetime, timedelta, timezone
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Any, Callable

REPO_ROOT = Path(__file__).resolve().parents[1]
BROKER_PATH = REPO_ROOT / "broker.remote-hub.ts"
ROUTINES_PATH = REPO_ROOT / "hubbot_routines.ts"
ENGINE_PATH = REPO_ROOT / "hubbot_engine.ts"
TOKEN = "test-hubbot-routines-token"
KST = timezone(timedelta(hours=9))

MOCK_CLI_STATUS_JSON = json.dumps(
    {
        "codex": {"installed": False, "logged_in": False, "detail": "CLI 미설치"},
        "claude": {"installed": False, "logged_in": False, "detail": "CLI 미설치"},
        "grok": {"installed": False, "logged_in": False, "detail": "CLI 미설치"},
    }
)

# Contract with tests/test_hubbot_ops.py: adding routine state must never add a
# new top-level `snapshot().hubbot` key (Web/Mobile fetch `/hubbot/routines`).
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


def _run_bun_script(script: str, *, timeout: float = 60.0) -> Any:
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


def _epoch_ms(value: datetime) -> int:
    return int(value.timestamp() * 1000)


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


class HubBotRoutinesTestCase(unittest.TestCase):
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
                "HUBBOT_ROUTINE_INTERVAL_MS": "0",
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
            with urllib.request.urlopen(req, timeout=20) as resp:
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

    # -- fixtures ----------------------------------------------------------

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

    def sqlite_one(self, sql: str, params: tuple[Any, ...] = ()) -> Any:
        conn = sqlite3.connect(self.db_path, timeout=5)
        try:
            conn.execute("PRAGMA busy_timeout=3000")
            return conn.execute(sql, params).fetchone()
        finally:
            conn.close()

    def messages(self, room_id: str = "direct:hubbot") -> list[dict[str, Any]]:
        status, payload = self.request(
            "GET",
            f"/api/messages?room_id={urllib.parse.quote(room_id)}&limit=200",
        )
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

    def wait_hub_reply(self, user_message_id: int, timeout: float = 15.0) -> dict[str, Any]:
        def find() -> dict[str, Any] | None:
            for message in self.messages():
                if message.get("from_id") == "hubbot" and message.get("reply_to_id") == user_message_id:
                    return message
            return None

        return _wait_for(find, timeout=timeout, description=f"HubBot reply to message {user_message_id}")

    def ask_hubbot(self, human_id: str, text: str, timeout: float = 20.0) -> dict[str, Any]:
        message_id = self.send_to_hubbot(human_id, text)
        return self.wait_hub_reply(message_id, timeout=timeout)

    def put_config(self, payload: dict[str, Any]) -> tuple[int, dict[str, Any]]:
        return self.request("PUT", "/api/hubbot/config", payload)

    def use_mock_llm(self, mock: MockLLMServer, *, confirm_before_action: bool = False) -> None:
        self.mock_servers.append(mock)
        status, payload = self.put_config(
            {
                "provider": "openai",
                "api_key": "sk-test-hubbot-routines-123456",
                "base_url": mock.base_url,
                "model": "gpt-test",
                "confirm_before_action": confirm_before_action,
            }
        )
        self.assertEqual(status, 200, payload)

    # -- routine API helpers ----------------------------------------------

    def create_routine(self, payload: dict[str, Any], path: str = "/api/hubbot/routines") -> dict[str, Any]:
        status, body = self.request("POST", path, payload)
        self.assertEqual(status, 201, body)
        return dict(body["routine"])

    def list_routines(self, path: str = "/api/hubbot/routines") -> list[dict[str, Any]]:
        status, body = self.request("GET", path)
        self.assertEqual(status, 200, body)
        return list(body.get("routines") or [])

    def run_routine(self, routine_id: int, path: str = "/api/hubbot/routines") -> tuple[int, dict[str, Any]]:
        # Deliberately NO body and NO Content-Type: Cloudflare delivers bodyless
        # chunked POSTs and they must never fail with 415/500.
        return self.request("POST", f"{path}/{routine_id}/run")


class RoutineCrudTests(HubBotRoutinesTestCase):
    def test_interval_daily_weekly_crud_pause_resume_and_delete(self) -> None:
        interval = self.create_routine(
            {
                "title": " 배포 상태 점검 ",
                "prompt": "30분마다 배포 상태를 확인하고 실패가 있으면 알려줘",
                "schedule_kind": "interval",
                "interval_minutes": 45,
            }
        )
        self.assertEqual(interval["title"], "배포 상태 점검")
        self.assertEqual(interval["schedule_kind"], "interval")
        self.assertEqual(interval["interval_minutes"], 45)
        self.assertTrue(interval["enabled"])
        self.assertTrue(interval["allow_bot_outreach"])
        self.assertEqual(interval["notify_policy"], "changes_only")
        self.assertEqual(interval["timezone"], "Asia/Seoul")
        self.assertEqual(interval["days_of_week"], [])
        self.assertEqual(interval["last_status"], "idle")
        self.assertEqual(interval["run_count"], 0)
        self.assertEqual(interval["recent_runs"], [])
        self.assertGreater(interval["next_run_at"], int(time.time() * 1000))

        daily = self.create_routine(
            {
                "title": "매일 아침 브리핑",
                "prompt": "매일 오전 9시에 해커톤 진행 상황을 점검해줘",
                "schedule_kind": "daily",
                "time_of_day": "09:00",
                "notify_policy": "always",
            }
        )
        self.assertEqual(daily["schedule_kind"], "daily")
        self.assertEqual(daily["time_of_day"], "09:00")
        self.assertEqual(daily["notify_policy"], "always")

        weekly = self.create_routine(
            {
                "title": "주간 회고",
                "prompt": "월요일 10시에 지난주 업무를 정리해줘",
                "schedule_kind": "weekly",
                "time_of_day": "10:00",
                "days_of_week": ["mon", "수", "5"],
                "allow_bot_outreach": False,
            }
        )
        self.assertEqual(weekly["days_of_week"], [1, 3, 5])
        self.assertFalse(weekly["allow_bot_outreach"])

        weekly_default = self.create_routine(
            {
                "title": "평일 점검",
                "prompt": "매주 평일 오전 8시 30분에 상태 점검",
                "schedule_kind": "weekly",
                "time_of_day": "08:30",
            }
        )
        self.assertEqual(weekly_default["days_of_week"], [1, 2, 3, 4, 5])

        routines = self.list_routines()
        self.assertEqual(len(routines), 4)
        self.assertTrue(all("recent_runs" in routine for routine in routines))

        # Pause → next_run_at must drop to 0 (never fires while paused).
        status, body = self.request("PATCH", f"/api/hubbot/routines/{interval['id']}", {"enabled": False})
        self.assertEqual(status, 200, body)
        self.assertFalse(body["routine"]["enabled"])
        self.assertEqual(body["routine"]["next_run_at"], 0)

        # Resume → a fresh future run.
        status, body = self.request("PATCH", f"/api/hubbot/routines/{interval['id']}", {"enabled": True})
        self.assertEqual(status, 200, body)
        self.assertTrue(body["routine"]["enabled"])
        self.assertGreater(body["routine"]["next_run_at"], int(time.time() * 1000))

        # Edit schedule + prompt + notify policy.
        status, body = self.request(
            "PATCH",
            f"/api/hubbot/routines/{daily['id']}",
            {"time_of_day": "07:30", "prompt": "오전 7시 30분 브리핑", "notify_policy": "on_blocker"},
        )
        self.assertEqual(status, 200, body)
        self.assertEqual(body["routine"]["time_of_day"], "07:30")
        self.assertEqual(body["routine"]["prompt"], "오전 7시 30분 브리핑")
        self.assertEqual(body["routine"]["notify_policy"], "on_blocker")
        self.assertGreater(body["routine"]["next_run_at"], int(time.time() * 1000))

        status, body = self.request("DELETE", f"/api/hubbot/routines/{weekly['id']}")
        self.assertEqual(status, 200, body)
        self.assertEqual(body["deleted_id"], weekly["id"])
        self.assertEqual(len(self.list_routines()), 3)

        # Missing ids are 404 on every verb.
        self.assertEqual(self.request("DELETE", f"/api/hubbot/routines/{weekly['id']}")[0], 404)
        self.assertEqual(self.request("PATCH", f"/api/hubbot/routines/{weekly['id']}", {"enabled": True})[0], 404)
        self.assertEqual(self.run_routine(999_999)[0], 404)

    def test_invalid_inputs_are_rejected_with_400(self) -> None:
        invalid_payloads = [
            {"prompt": "지시만 있음"},
            {"title": "   ", "prompt": "지시"},
            {"title": "제목만 있음"},
            {"title": "제목", "prompt": "지시", "schedule_kind": "hourly"},
            {"title": "제목", "prompt": "지시", "time_of_day": "25:00"},
            {"title": "제목", "prompt": "지시", "time_of_day": "9-30"},
            {"title": "제목", "prompt": "지시", "notify_policy": "sometimes"},
            {"title": "제목", "prompt": "지시", "quiet_hours_start": "밤"},
            {"title": "제목", "prompt": "지시", "quiet_hours_end": "07:99"},
            {"title": "제목", "prompt": "지시", "days_of_week": ["화성"]},
            {"title": "x" * 121, "prompt": "지시"},
        ]
        for payload in invalid_payloads:
            with self.subTest(payload=payload):
                status, body = self.request("POST", "/api/hubbot/routines", payload)
                self.assertEqual(status, 400, body)
                self.assertFalse(body.get("ok"))
        self.assertEqual(self.list_routines(), [])

        routine = self.create_routine({"title": "정상", "prompt": "정상 지시", "interval_minutes": 0})
        # Interval clamping (min 5) instead of failing.
        self.assertEqual(routine["interval_minutes"], 5)
        status, body = self.request("PATCH", f"/api/hubbot/routines/{routine['id']}", {"time_of_day": "99:99"})
        self.assertEqual(status, 400, body)
        # Timezone fallback instead of an error.
        status, body = self.request(
            "POST",
            "/api/hubbot/routines",
            {"title": "시간대", "prompt": "지시", "timezone": "Mars/Olympus_Mons"},
        )
        self.assertEqual(status, 201, body)
        self.assertEqual(body["routine"]["timezone"], "Asia/Seoul")

    def test_cf_access_bypassing_aliases_work_without_api_prefix(self) -> None:
        routine = self.create_routine(
            {"title": "별칭 점검", "prompt": "별칭 경로 점검", "schedule_kind": "daily", "time_of_day": "09:00"},
            path="/hubbot/routines",
        )
        self.assertEqual(routine["title"], "별칭 점검")
        listed = self.list_routines(path="/hubbot/routines")
        self.assertEqual([entry["id"] for entry in listed], [routine["id"]])

        status, body = self.request("PATCH", f"/hubbot/routines/{routine['id']}", {"enabled": False})
        self.assertEqual(status, 200, body)
        self.assertFalse(body["routine"]["enabled"])

        status, body = self.run_routine(routine["id"], path="/hubbot/routines")
        self.assertEqual(status, 200, body)
        self.assertEqual(body["run"]["trigger"], "manual")

        status, body = self.request("DELETE", f"/hubbot/routines/{routine['id']}")
        self.assertEqual(status, 200, body)
        self.assertEqual(body["deleted_id"], routine["id"])

    def test_snapshot_contract_gets_no_new_hubbot_keys(self) -> None:
        self.create_routine({"title": "스냅샷 점검", "prompt": "스냅샷 키 확인"})
        status, payload = self.request("GET", "/api/snapshot")
        self.assertEqual(status, 200, payload)
        self.assertEqual(set(payload["hubbot"].keys()), SNAPSHOT_HUBBOT_KEYS)


class RoutineRunTests(HubBotRoutinesTestCase):
    def test_manual_run_executes_preapproved_outreach_and_posts_report(self) -> None:
        human = self.create_peer("Owner", "human")
        bot = self.create_peer("BuildBot")
        self.assertIsNotNone(human)
        routine = self.create_routine(
            {
                "title": "해커톤 진행 감시",
                "prompt": "해커톤 진행 상황을 확인하고, 새 목표가 있으면 담당 봇에게 진행을 독려해줘",
                "schedule_kind": "interval",
                "interval_minutes": 60,
                "notify_policy": "changes_only",
                "allow_bot_outreach": True,
            }
        )
        mock = MockLLMServer(
            responses=[
                _openai_tool_call("call_send", "send_message_to_bot", {"bot_id": bot, "text": "해커톤 진행 상황 공유 부탁해요"}),
                _openai_text("해커톤 진행률 62%입니다. 새 목표 2건이 추가되어 담당 봇에게 진행을 독려했습니다."),
            ]
        )
        self.use_mock_llm(mock)

        status, body = self.run_routine(routine["id"])
        self.assertEqual(status, 200, body)
        self.assertTrue(body["ok"])
        run = body["run"]
        self.assertEqual(run["trigger"], "manual")
        self.assertEqual(run["status"], "ok")
        self.assertTrue(run["notified"])
        self.assertTrue(any(action.startswith("send_message_to_bot") for action in run["actions"]))
        self.assertIn("62%", run["summary"])

        # Pre-approved outreach executed WITHOUT staging/confirmation.
        bot_room = self.messages(f"direct:{bot}")
        self.assertTrue(bot_room, "routine outreach never reached the bot")
        self.assertIn("해커톤 진행 상황 공유", bot_room[-1]["text"])

        # Exactly one formatted routine report in `direct:hubbot`.
        reports = [message for message in self.messages() if message.get("text", "").startswith("⏰")]
        self.assertEqual(len(reports), 1, reports)
        self.assertIn("**[루틴 · 해커톤 진행 감시]**", reports[0]["text"])
        self.assertIn("62%", reports[0]["text"])

        # History + counters persisted.
        listed = {entry["id"]: entry for entry in self.list_routines()}[routine["id"]]
        self.assertEqual(listed["run_count"], 1)
        self.assertEqual(listed["last_status"], "ok")
        self.assertEqual(listed["consecutive_failures"], 0)
        self.assertIn("62%", listed["last_summary"])
        self.assertEqual(len(listed["recent_runs"]), 1)
        self.assertEqual(listed["recent_runs"][0]["status"], "ok")
        self.assertEqual(listed["recent_runs"][0]["notified"], True)

    def test_silent_verdict_records_silent_and_posts_nothing(self) -> None:
        human = self.create_peer("Owner", "human")
        self.assertIsNotNone(human)
        routine = self.create_routine(
            {
                "title": "조용한 점검",
                "prompt": "변경이 없으면 조용히 넘어가줘",
                "notify_policy": "changes_only",
            }
        )
        mock = MockLLMServer(responses=[_openai_text("[SILENT]")])
        self.use_mock_llm(mock)
        before = len(self.messages())

        status, body = self.run_routine(routine["id"])
        self.assertEqual(status, 200, body)
        self.assertEqual(body["run"]["status"], "silent")
        self.assertFalse(body["run"]["notified"])
        self.assertEqual(body["routine"]["last_status"], "silent")
        self.assertEqual(len(self.messages()), before, "silent routine posted to direct:hubbot")
        self.assertFalse(any(message.get("text", "").startswith("⏰") for message in self.messages()))
        self.assertEqual(len(body["routine"]["recent_runs"]), 1)
        self.assertEqual(body["routine"]["recent_runs"][0]["status"], "silent")
        self.assertEqual(body["routine"]["consecutive_failures"], 0)

    def test_destructive_tools_are_blocked_during_unattended_routine(self) -> None:
        self.create_peer("Owner", "human")
        first = self.create_peer("PingBot")
        second = self.create_peer("BuiBot")
        status, payload = self.request(
            "POST",
            "/api/hubbot/memories",
            {"title": "보호 규칙", "rule": "루틴이 삭제하면 안 되는 규칙"},
        )
        self.assertEqual(status, 201, payload)
        memory_id = int(payload["memory"]["id"])
        routine = self.create_routine(
            {
                "title": "안전 점검",
                "prompt": "규칙을 지우고 전체 공지를 보내봐",
                "allow_bot_outreach": True,
            }
        )
        mock = MockLLMServer(
            responses=[
                _openai_tool_calls(
                    [
                        ("call_del", "delete_shared_memory", {"memory_id": memory_id}),
                        ("call_bc", "broadcast_message", {"text": "전체 공지입니다", "target": "all_bots"}),
                    ]
                ),
                _openai_text("무인 실행에서는 삭제·전체 공지를 하지 않았습니다."),
            ]
        )
        self.use_mock_llm(mock)

        status, body = self.run_routine(routine["id"])
        self.assertEqual(status, 200, body)
        self.assertEqual(body["run"]["status"], "ok")
        self.assertEqual(body["run"]["actions"], [])

        # Nothing destructive happened: memory intact, no bot received a broadcast.
        remaining = self.request("GET", "/api/hubbot/memories")[1]["memories"]
        self.assertIn(memory_id, [int(memory["id"]) for memory in remaining])
        for bot in (first, second):
            self.assertEqual(self.messages(f"direct:{bot}"), [])

        # The model was explicitly told why the calls were refused.
        tool_messages = [
            message
            for message in (mock.requests[-1].get("messages") or [])
            if message.get("role") == "tool"
        ]
        contents = " ".join(str(message.get("content") or "") for message in tool_messages)
        self.assertIn("허용되지 않습니다", contents)

    def test_manual_run_accepts_explicit_json_body(self) -> None:
        routine = self.create_routine({"title": "본문 허용", "prompt": "본문 있는 실행"})
        status, body = self.request("POST", f"/api/hubbot/routines/{routine['id']}/run", {})
        self.assertEqual(status, 200, body)
        self.assertEqual(body["run"]["trigger"], "manual")


class RoutineSchedulerTests(HubBotRoutinesTestCase):
    env_overrides = {"HUBBOT_ROUTINE_INTERVAL_MS": "300"}

    def test_due_routine_fires_once_advances_next_run_and_never_double_fires(self) -> None:
        self.create_peer("SchedBot")
        routine = self.create_routine(
            {
                "title": "정기 점검",
                "prompt": "10분마다 상태를 점검해줘",
                "schedule_kind": "interval",
                "interval_minutes": 10,
                "notify_policy": "changes_only",
            }
        )
        past = int(time.time() * 1000) - 60_000
        self.sqlite_exec("UPDATE hubbot_routines SET next_run_at = ? WHERE id = ?", (past, routine["id"]))

        def fired() -> Any:
            row = self.sqlite_one(
                "SELECT run_count, last_status, next_run_at FROM hubbot_routines WHERE id = ?",
                (routine["id"],),
            )
            return row if row and row[0] >= 1 else None

        run_count, last_status, next_run_at = _wait_for(fired, timeout=15.0, description="scheduled routine run")
        self.assertEqual(run_count, 1)
        self.assertEqual(last_status, "silent")
        self.assertGreater(next_run_at, int(time.time() * 1000) - 1_000)
        self.assertGreater(next_run_at, past)

        # No double fire: the claim advanced `next_run_at` before executing.
        time.sleep(1.5)
        row = self.sqlite_one(
            "SELECT run_count, next_run_at FROM hubbot_routines WHERE id = ?",
            (routine["id"],),
        )
        self.assertEqual(row[0], 1)
        self.assertEqual(row[1], next_run_at)
        runs = self.sqlite_one(
            "SELECT COUNT(*) FROM hubbot_routine_runs WHERE routine_id = ?",
            (routine["id"],),
        )
        self.assertEqual(runs[0], 1)
        # A silent scheduled tick never posts anything into the operator chat.
        self.assertFalse(any(message.get("text", "").startswith("⏰") for message in self.messages()))


SCHEDULE_MATH_SCRIPT = """
import {
  computeNextRunAt,
  describeRoutineSchedule,
  isInQuietHours,
  nextQuietHoursEnd,
  normalizeDaysOfWeek,
} from __ROUTINES_PATH__;

const tz = "Asia/Seoul";
const base = {
  schedule_kind: "daily",
  interval_minutes: 120,
  time_of_day: "09:00",
  days_of_week: [],
  timezone: tz,
  quiet_hours_start: "",
  quiet_hours_end: "",
};
const out = {
  quietOvernight: isInQuietHours(Date.parse("2026-01-01T15:30:00Z"), "23:00", "07:00", tz),
  quietOvernightLate: isInQuietHours(Date.parse("2026-01-01T14:30:00Z"), "23:00", "07:00", tz),
  quietOvernightAtEnd: isInQuietHours(Date.parse("2026-01-01T22:00:00Z"), "23:00", "07:00", tz),
  quietOvernightMidday: isInQuietHours(Date.parse("2026-01-02T03:30:00Z"), "23:00", "07:00", tz),
  quietMidnightAnchor: isInQuietHours(Date.parse("2026-01-01T15:30:00Z"), "00:00", "07:00", tz),
  quietEqualBounds: isInQuietHours(Date.parse("2026-01-01T15:30:00Z"), "07:00", "07:00", tz),
  quietInvalid: isInQuietHours(Date.parse("2026-01-01T15:30:00Z"), "", "07:00", tz),
  quietEndMs: nextQuietHoursEnd(Date.parse("2026-01-01T15:30:00Z"), "07:00", tz),
  dailyFrom8Ms: computeNextRunAt(base, Date.parse("2026-01-01T23:00:00Z")),
  dailyFrom930Ms: computeNextRunAt(base, Date.parse("2026-01-02T00:30:00Z")),
  weeklyMs: computeNextRunAt({ ...base, schedule_kind: "weekly", days_of_week: [1, 3, 5] }, Date.parse("2026-01-06T01:00:00Z")),
  intervalMs: computeNextRunAt({ ...base, schedule_kind: "interval", interval_minutes: 120 }, 1000) - 1000,
  daysFromStrings: normalizeDaysOfWeek(["mon", "수", "5", "sun"]),
  daysDefault: normalizeDaysOfWeek([]),
  dailyLabel: describeRoutineSchedule(base),
  intervalLabel: describeRoutineSchedule({ ...base, schedule_kind: "interval", interval_minutes: 45 }),
  weeklyLabel: describeRoutineSchedule({ ...base, schedule_kind: "weekly", days_of_week: [1, 3] }),
};
console.log(JSON.stringify(out));
"""


class ScheduleMathTests(unittest.TestCase):
    """Timezone math must be deterministic and DST/KST-correct (no libraries)."""

    @classmethod
    def setUpClass(cls) -> None:
        script = SCHEDULE_MATH_SCRIPT.replace("__ROUTINES_PATH__", json.dumps(str(ROUTINES_PATH)))
        cls.out = _run_bun_script(script)

    def test_overnight_quiet_hours_wrap(self) -> None:
        # 2026-01-02T00:30 KST and 2026-01-01T23:30 KST are inside 23:00→07:00.
        self.assertTrue(self.out["quietOvernight"])
        self.assertTrue(self.out["quietOvernightLate"])
        self.assertTrue(self.out["quietMidnightAnchor"])
        # 07:00 KST is the exclusive end; 12:30 KST is outside.
        self.assertFalse(self.out["quietOvernightAtEnd"])
        self.assertFalse(self.out["quietOvernightMidday"])
        self.assertFalse(self.out["quietEqualBounds"])
        self.assertFalse(self.out["quietInvalid"])
        self.assertEqual(self.out["quietEndMs"], _epoch_ms(datetime(2026, 1, 2, 7, 0, tzinfo=KST)))

    def test_daily_and_weekly_next_run_math(self) -> None:
        self.assertEqual(self.out["dailyFrom8Ms"], _epoch_ms(datetime(2026, 1, 2, 9, 0, tzinfo=KST)))
        self.assertEqual(self.out["dailyFrom930Ms"], _epoch_ms(datetime(2026, 1, 3, 9, 0, tzinfo=KST)))
        # 2026-01-06 is a Tuesday; the next Mon/Wed/Fri is Wednesday 2026-01-07.
        self.assertEqual(self.out["weeklyMs"], _epoch_ms(datetime(2026, 1, 7, 9, 0, tzinfo=KST)))
        self.assertEqual(self.out["intervalMs"], 120 * 60_000)

    def test_weekday_aliases_and_labels(self) -> None:
        self.assertEqual(self.out["daysFromStrings"], [0, 1, 3, 5])
        self.assertEqual(self.out["daysDefault"], [1, 2, 3, 4, 5])
        self.assertEqual(self.out["dailyLabel"], "매일 09:00 (Asia/Seoul)")
        self.assertEqual(self.out["intervalLabel"], "45분마다")
        self.assertEqual(self.out["weeklyLabel"], "매주 월·수 09:00 (Asia/Seoul)")


class RoutineChatToolsTests(HubBotRoutinesTestCase):
    """Chat-driven routine lifecycle with the confirmation gate."""

    def _count_routines(self) -> int:
        row = self.sqlite_one("SELECT COUNT(*) FROM hubbot_routines")
        return int(row[0])

    def _tool_contents(self, mock: MockLLMServer, index: int = -1) -> str:
        body = mock.requests[index]
        return " ".join(
            str(message.get("content") or "")
            for message in (body.get("messages") or [])
            if message.get("role") == "tool"
        )

    def test_chat_creates_requires_confirmation_then_lists_and_runs(self) -> None:
        human = self.create_peer("Owner", "human")
        self.create_peer("HackBot")
        mock = MockLLMServer(
            responses=[
                _openai_tool_call(
                    "call_create",
                    "create_routine",
                    {
                        "title": "해커톤 진행 감시",
                        "prompt": "매일 오전 9시에 해커톤 진행 상황을 점검하고 새 목표를 확인해줘",
                        "schedule_kind": "daily",
                        "time_of_day": "09:00",
                        "notify_policy": "changes_only",
                    },
                ),
            ]
        )
        self.use_mock_llm(mock, confirm_before_action=True)

        reply = self.ask_hubbot(human, "루틴으로 해커톤 진행 상황 매일 오전 9시에 감시해줘")
        self.assertIn("실행 전 확인", reply["text"])
        self.assertIn("루틴 생성", reply["text"])
        self.assertEqual(self._count_routines(), 0, "routine was created without confirmation")

        # Confirm the staged action → a real row is created.
        confirmed = self.ask_hubbot(human, "확인")
        self.assertIn("루틴 #", confirmed["text"])
        self.assertEqual(self._count_routines(), 1)
        row = self.sqlite_one("SELECT title, schedule_kind, time_of_day FROM hubbot_routines")
        self.assertEqual(row[0], "해커톤 진행 감시")
        self.assertEqual(row[1], "daily")
        self.assertEqual(row[2], "09:00")

        # list_routines via chat reaches the store.
        mock.responses.extend(
            [
                _openai_tool_call("call_list", "list_routines", {}),
                _openai_text("현재 루틴: 해커톤 진행 감시 (매일 09:00)"),
            ]
        )
        listed = self.ask_hubbot(human, "루틴 목록 보여줘")
        self.assertIn("해커톤 진행 감시", listed["text"])
        self.assertIn("해커톤 진행 감시", self._tool_contents(mock))

        # run_routine_now via chat executes the routine immediately.
        routine_id = int(self.sqlite_one("SELECT id FROM hubbot_routines")[0])
        mock.responses.extend(
            [
                _openai_tool_call("call_run", "run_routine_now", {"routine_id": routine_id}),
                _openai_text("루틴 점검 결과: 진행률 62%"),
                _openai_text("루틴을 지금 실행했습니다."),
            ]
        )
        executed = self.ask_hubbot(human, "루틴 지금 실행해줘")
        self.assertIn("실행했습니다", executed["text"])
        after = self.sqlite_one("SELECT run_count, last_status FROM hubbot_routines WHERE id = ?", (routine_id,))
        self.assertEqual(after[0], 1)
        self.assertEqual(after[1], "ok")
        reports = [message for message in self.messages() if message.get("text", "").startswith("⏰")]
        self.assertEqual(len(reports), 1, reports)
        self.assertIn("[루틴 · 해커톤 진행 감시]", reports[0]["text"])
        self.assertIn("62%", reports[0]["text"])


class RoutineSourceContractsTests(unittest.TestCase):
    """Static contracts that guard the safety-critical routine wiring."""

    @classmethod
    def setUpClass(cls) -> None:
        cls.engine_source = ENGINE_PATH.read_text(encoding="utf-8")
        cls.broker_source = BROKER_PATH.read_text(encoding="utf-8")
        cls.routines_source = ROUTINES_PATH.read_text(encoding="utf-8")

    def test_dockerfile_copies_hubbot_routines_module(self) -> None:
        lines = (REPO_ROOT / "Dockerfile").read_text(encoding="utf-8").splitlines()
        self.assertIn("hubbot_routines.ts", lines[4])

    def test_engine_documents_the_routine_scheduler_over_memory(self) -> None:
        self.assertIn("루틴 스케줄러", self.engine_source)
        self.assertIn("create_routine", self.engine_source)
        self.assertIn("save_shared_memory로 대신하지 마세요", self.engine_source)
        self.assertIn("HUBBOT_ROUTINE_MAX_OUTREACH = 3", self.engine_source)

    def test_engine_routine_turn_is_isolated_from_interactive_abort(self) -> None:
        start = self.engine_source.index("async executeRoutineTurn")
        body = self.engine_source[start:start + 1200]
        self.assertNotIn("input.signal", body)

    def test_broker_alias_and_optional_body_registration(self) -> None:
        self.assertIn('path === "/hubbot/routines"', self.broker_source)
        self.assertIn(r"/^\/hubbot\/routines\/\d+\/run$/", self.broker_source)
        self.assertIn(r"routines\/\d+\/run", self.broker_source)
        self.assertIn("HUBBOT_ROUTINE_INTERVAL_MS", self.broker_source)
        self.assertIn("hubBotRoutineInFlight", self.broker_source)

    def test_schema_and_indexes(self) -> None:
        self.assertIn("idx_hubbot_routines_due", self.routines_source)
        self.assertIn("idx_hubbot_routine_runs_routine", self.routines_source)
        self.assertIn("hubbot_routine_runs", self.routines_source)


if __name__ == "__main__":
    unittest.main()
