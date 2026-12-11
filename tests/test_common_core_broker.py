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
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[1]
BROKER_PATH = REPO_ROOT / "broker.remote-hub.ts"
TOKEN = "test-common-core-broker-token"


def _free_port() -> int:
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        return int(sock.getsockname()[1])


class CommonCoreBrokerTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.db_path = Path(self.tmp.name) / "peers.db"
        self.port = _free_port()
        self.base = f"http://127.0.0.1:{self.port}"
        env = os.environ.copy()
        env.update(
            {
                "CLAUDE_PEERS_PORT": str(self.port),
                "CLAUDE_PEERS_HOST": "127.0.0.1",
                "CLAUDE_PEERS_DB": str(self.db_path),
                "CLAUDE_PEERS_HUB_TOKEN": TOKEN,
                "PEERS_UNANSWERED_THRESHOLD_MS": "0",
            }
        )
        self.proc = subprocess.Popen(
            ["bun", str(BROKER_PATH)],
            env=env,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        deadline = time.time() + 10.0
        while time.time() < deadline:
            try:
                with urllib.request.urlopen(f"{self.base}/health", timeout=0.5) as resp:
                    if resp.status == 200:
                        return
            except Exception:
                time.sleep(0.1)
        raise RuntimeError("Broker failed to start in time")

    def tearDown(self) -> None:
        if self.proc.poll() is None:
            self.proc.terminate()
            try:
                self.proc.wait(timeout=3.0)
            except subprocess.TimeoutExpired:
                self.proc.kill()
        self.tmp.cleanup()

    def _req(
        self,
        method: str,
        path: str,
        body: dict | None = None,
        *,
        token: str | None = TOKEN,
    ) -> tuple[int, dict]:
        headers: dict[str, str] = {}
        if token is not None:
            headers["Authorization"] = f"Bearer {token}"
        data: bytes | None = None
        if body is not None:
            headers["Content-Type"] = "application/json"
            data = json.dumps(body).encode("utf-8")
        req = urllib.request.Request(f"{self.base}{path}", data=data, headers=headers, method=method)
        try:
            with urllib.request.urlopen(req, timeout=5.0) as resp:
                return resp.status, json.loads(resp.read().decode("utf-8"))
        except urllib.error.HTTPError as err:
            raw = err.read().decode("utf-8", errors="replace")
            try:
                parsed = json.loads(raw)
            except Exception:
                parsed = {"raw": raw}
            return err.code, parsed

    def _register_bot(self, name: str, pid: int) -> str:
        status, reg = self._req(
            "POST",
            "/register",
            {
                "pid": pid,
                "cwd": "/tmp",
                "git_root": None,
                "tty": None,
                "summary": name,
                "logical_name": name,
            },
        )
        self.assertEqual(status, 200, reg)
        return str(reg["id"])

    def _register_host(self, name: str, pid: int, agents: list[dict]) -> str:
        status, reg = self._req(
            "POST",
            "/register",
            {
                "pid": pid,
                "cwd": "/tmp",
                "git_root": None,
                "tty": None,
                "summary": name,
                "logical_name": name,
                "kind": "openbot-host",
                "agents": agents,
            },
        )
        self.assertEqual(status, 200, reg)
        return str(reg["id"])

    def _create_child(self, host_id: str, agent_id: str, alias: str) -> str:
        status, peer = self._req(
            "POST",
            "/api/peers",
            {
                "kind": "openbot",
                "host_id": host_id,
                "agent_id": agent_id,
                "alias": alias,
            },
        )
        self.assertEqual(status, 201, peer)
        return str(peer["id"])

    def _create_human(self, alias: str = "Boss") -> str:
        status, human = self._req(
            "POST",
            "/api/peers",
            {"alias": alias, "role": "human", "summary": "Human Operator"},
        )
        self.assertEqual(status, 201, human)
        return str(human["id"])

    def _poll_messages(self, peer_id: str) -> list[dict]:
        status, data = self._req("POST", "/poll-messages", {"id": peer_id})
        self.assertEqual(status, 200, data)
        return list(data.get("messages", []))

    def _room_messages(self, room_id: str) -> list[dict]:
        encoded = urllib.parse.quote(room_id, safe="")
        status, data = self._req("GET", f"/api/rooms/{encoded}/messages")
        self.assertEqual(status, 200, data)
        return list(data["messages"])

    def _peer_by_id(self, peer_id: str) -> dict:
        status, data = self._req("GET", "/api/peers")
        self.assertEqual(status, 200, data)
        for peer in data["peers"]:
            if peer["id"] == peer_id:
                return peer
        self.fail(f"Peer {peer_id} not found")

    def _start_sse_collector(
        self,
        path: str,
        *,
        event_filter: str | None = None,
    ) -> tuple[list[dict], threading.Event, threading.Event]:
        events: list[dict] = []
        ready = threading.Event()
        stop = threading.Event()

        def listen() -> None:
            req = urllib.request.Request(
                f"{self.base}{path}",
                headers={"Authorization": f"Bearer {TOKEN}"},
            )
            try:
                with urllib.request.urlopen(req, timeout=6.0) as resp:
                    current_event: str | None = None
                    while not stop.is_set():
                        raw = resp.readline()
                        if not raw:
                            break
                        line = raw.decode("utf-8", errors="replace").rstrip("\r\n")
                        if line.startswith(":"):
                            ready.set()
                        elif line.startswith("event:"):
                            current_event = line[len("event:") :].strip()
                            if current_event == "snapshot":
                                ready.set()
                        elif line.startswith("data:"):
                            payload_raw = line[len("data:") :].strip()
                            if event_filter is None or current_event == event_filter:
                                try:
                                    events.append(json.loads(payload_raw))
                                except json.JSONDecodeError:
                                    pass
                            current_event = None
            except Exception:
                pass

        thread = threading.Thread(target=listen, daemon=True)
        thread.start()
        self.assertTrue(ready.wait(3.0), f"SSE stream {path} did not connect")
        return events, stop, ready

    def test_zero_schema_changes_messages_table_has_no_metadata_columns(self) -> None:
        with sqlite3.connect(self.db_path) as db:
            cols = {row[1] for row in db.execute("PRAGMA table_info(messages)").fetchall()}
        self.assertNotIn("room_name", cols)
        self.assertNotIn("task_id", cols)
        self.assertNotIn("task_title", cols)

    def test_room_and_task_metadata_on_poll_host_poll_and_dashboard_projections(self) -> None:
        human_id = self._create_human("Owner")
        bot_a = self._register_bot("CoreBot", pid=5101)
        host_a = self._register_host(
            "CoreHost",
            pid=5102,
            agents=[{"id": "worker1", "name": "Worker One", "model": "test"}],
        )
        child_a = self._create_child(host_a, "worker1", "CoreChild")

        # 1) Plain direct message: room_name / task_id / task_title MUST be omitted.
        status, m_direct = self._req(
            "POST",
            "/api/messages",
            {
                "from_id": human_id,
                "to_id": bot_a,
                "room_id": f"direct:{bot_a}",
                "text": "일반 다이렉트 메시지",
                "auto_task": False,
            },
        )
        self.assertEqual(status, 201, m_direct)

        polled_direct = self._poll_messages(bot_a)
        self.assertEqual(len(polled_direct), 1)
        for key in ("room_name", "task_id", "task_title"):
            self.assertNotIn(key, polled_direct[0], f"direct message should omit {key}")

        direct_history = self._room_messages(f"direct:{bot_a}")
        self.assertEqual(len(direct_history), 1)
        for key in ("room_name", "task_id", "task_title"):
            self.assertNotIn(key, direct_history[0], f"direct history should omit {key}")

        # 2) Named group room: emits room_name, omits task_id & task_title (both plain peer & host child).
        status, grp = self._req(
            "POST",
            "/api/rooms",
            {"id": "grp:core-ops", "name": "운영 회의실", "members": [bot_a, child_a]},
        )
        self.assertEqual(status, 201, grp)

        for target in (bot_a, child_a):
            status, sent = self._req(
                "POST",
                "/api/messages",
                {
                    "from_id": human_id,
                    "to_id": target,
                    "room_id": "grp:core-ops",
                    "text": "그룹 방 안내",
                    "auto_task": False,
                },
            )
            self.assertEqual(status, 201, sent)

        polled_bot = self._poll_messages(bot_a)
        self.assertEqual(len(polled_bot), 1)
        self.assertEqual(polled_bot[0]["room_id"], "grp:core-ops")
        self.assertEqual(polled_bot[0]["room_name"], "운영 회의실")
        self.assertNotIn("task_id", polled_bot[0])
        self.assertNotIn("task_title", polled_bot[0])

        polled_host = self._poll_messages(host_a)
        self.assertEqual(len(polled_host), 1)
        self.assertEqual(polled_host[0]["to_id"], child_a)
        self.assertEqual(polled_host[0]["room_id"], "grp:core-ops")
        self.assertEqual(polled_host[0]["room_name"], "운영 회의실")
        self.assertNotIn("task_id", polled_host[0])
        self.assertNotIn("task_title", polled_host[0])

        grp_history = self._room_messages("grp:core-ops")
        self.assertGreaterEqual(len(grp_history), 2)
        for msg in grp_history:
            self.assertEqual(msg["room_name"], "운영 회의실")
            self.assertNotIn("task_id", msg)
            self.assertNotIn("task_title", msg)

        # 3) Empty-name group room: room_name MUST be omitted.
        status, empty_grp = self._req(
            "POST",
            "/api/rooms",
            {"id": "grp:unnamed", "name": "", "members": [bot_a]},
        )
        self.assertEqual(status, 201, empty_grp)
        status, sent_empty = self._req(
            "POST",
            "/api/messages",
            {
                "from_id": human_id,
                "to_id": bot_a,
                "room_id": "grp:unnamed",
                "text": "이름 없는 방 메시지",
                "auto_task": False,
            },
        )
        self.assertEqual(status, 201, sent_empty)
        polled_empty = self._poll_messages(bot_a)
        self.assertEqual(len(polled_empty), 1)
        self.assertNotIn("room_name", polled_empty[0])
        self.assertNotIn("task_id", polled_empty[0])
        self.assertNotIn("task_title", polled_empty[0])

        # Soft-deleted group room: room_name MUST be omitted in subsequent reads.
        status, deleted = self._req("DELETE", "/api/rooms/grp:core-ops")
        self.assertEqual(status, 200, deleted)
        deleted_history = self._room_messages("grp:core-ops")
        for msg in deleted_history:
            self.assertNotIn("room_name", msg)

        # 4) Task topic room: emits room_name, task_id (int), and task_title across poll, host poll, and API.
        status, created = self._req(
            "POST",
            "/api/tasks",
            {
                "title": "공통 브로커 메타데이터 검증",
                "assignees": [bot_a, child_a],
                "dispatch": True,
                "from_id": human_id,
            },
        )
        self.assertEqual(status, 201, created)
        task_id = int(created["task"]["id"])
        expected_room_id = f"task:{task_id}"
        expected_room_name = str(created["room"]["name"])
        self.assertEqual(created["room"]["id"], expected_room_id)
        self.assertTrue(expected_room_name)

        polled_task_bot = self._poll_messages(bot_a)
        self.assertEqual(len(polled_task_bot), 1)
        self.assertEqual(polled_task_bot[0]["room_id"], expected_room_id)
        self.assertEqual(polled_task_bot[0]["room_name"], expected_room_name)
        self.assertEqual(polled_task_bot[0]["task_id"], task_id)
        self.assertIsInstance(polled_task_bot[0]["task_id"], int)
        self.assertEqual(polled_task_bot[0]["task_title"], "공통 브로커 메타데이터 검증")

        polled_task_host = self._poll_messages(host_a)
        self.assertEqual(len(polled_task_host), 1)
        self.assertEqual(polled_task_host[0]["to_id"], child_a)
        self.assertEqual(polled_task_host[0]["room_id"], expected_room_id)
        self.assertEqual(polled_task_host[0]["room_name"], expected_room_name)
        self.assertEqual(polled_task_host[0]["task_id"], task_id)
        self.assertEqual(polled_task_host[0]["task_title"], "공통 브로커 메타데이터 검증")

        task_history = self._room_messages(expected_room_id)
        self.assertGreaterEqual(len(task_history), 2)
        for msg in task_history:
            self.assertEqual(msg["room_name"], expected_room_name)
            self.assertEqual(msg["task_id"], task_id)
            self.assertEqual(msg["task_title"], "공통 브로커 메타데이터 검증")

        status, snap = self._req("GET", "/api/snapshot")
        self.assertEqual(status, 200, snap)
        snap_task_msgs = [m for m in snap["recent_messages"] if m.get("room_id") == expected_room_id]
        self.assertTrue(snap_task_msgs)
        self.assertEqual(snap_task_msgs[0]["task_id"], task_id)
        self.assertEqual(snap_task_msgs[0]["task_title"], "공통 브로커 메타데이터 검증")
        self.assertEqual(snap_task_msgs[0]["room_name"], expected_room_name)

        # 5) Non-existent task room_id: task_id / task_title / room_name MUST be omitted.
        status, ghost = self._req(
            "POST",
            "/send-message",
            {
                "from_id": human_id,
                "from_pid": 1,
                "to_id": bot_a,
                "room_id": "task:999999",
                "text": "존재하지 않는 태스크 방",
            },
        )
        self.assertEqual(status, 200, ghost)
        polled_ghost = self._poll_messages(bot_a)
        self.assertEqual(len(polled_ghost), 1)
        for key in ("room_name", "task_id", "task_title"):
            self.assertNotIn(key, polled_ghost[0])

    def test_backwards_compat_wake_sse_and_send_message_non_proactive_shape(self) -> None:
        human_id = self._create_human("Boss")
        bot_a = self._register_bot("CompatBot", pid=5201)

        status, created = self._req(
            "POST",
            "/api/tasks",
            {
                "title": "호환성 계약 확인",
                "assignees": [bot_a],
                "dispatch": False,
                "from_id": human_id,
            },
        )
        self.assertEqual(status, 201, created)
        task_room_id = f"task:{created['task']['id']}"

        wake_events, stop, _ = self._start_sse_collector(f"/events?id={bot_a}", event_filter="wake")
        try:
            time.sleep(0.1)
            status, sent = self._req(
                "POST",
                "/send-message",
                {
                    "from_id": human_id,
                    "from_pid": 1,
                    "to_id": bot_a,
                    "room_id": task_room_id,
                    "text": "wake payload check",
                },
            )
            self.assertEqual(status, 200, sent)
            # Non-proactive /send-message return shape MUST remain exact {"ok", "to_id", "to_alias"}.
            self.assertEqual(set(sent.keys()), {"ok", "to_id", "to_alias"})
            self.assertEqual(sent["ok"], True)
            self.assertEqual(sent["to_id"], bot_a)

            deadline = time.time() + 3.0
            while time.time() < deadline and len(wake_events) < 1:
                time.sleep(0.02)
            self.assertEqual(wake_events, [{"type": "messages", "peer_id": bot_a}])
        finally:
            stop.set()

    def test_bot_self_split_skip_requester_trigger_prevents_loop_and_broadcasts_dashboard(self) -> None:
        human_id = self._create_human("Boss")
        bot_a = self._register_bot("SelfSplitBot", pid=5301)

        status, m1 = self._req(
            "POST",
            "/api/messages",
            {
                "from_id": human_id,
                "to_id": bot_a,
                "room_id": f"direct:{bot_a}",
                "text": "이 무거운 분석 작업을 별도 방으로 분리해서 처리해줘",
                "auto_task": False,
            },
        )
        self.assertEqual(status, 201, m1)
        self._poll_messages(bot_a)

        dash_msgs, stop, _ = self._start_sse_collector("/api/stream", event_filter="message")
        try:
            time.sleep(0.1)
            # Direct Bearer-authenticated bot endpoint (no human_only rejection).
            status, split = self._req(
                "POST",
                "/tasks/split-from-room",
                {
                    "source_room_id": f"direct:{bot_a}",
                    "from_id": bot_a,
                    "assignees": [bot_a],
                    "title": "무거운 분석 작업",
                    "skip_requester_trigger": True,
                },
            )
            self.assertEqual(status, 201, split)
            self.assertTrue(split["ok"])
            self.assertEqual(split["dispatched"], [])
            task_id = int(split["task"]["id"])
            briefing_id = int(split["briefing_message_id"])
            notice_id = int(split["source_notice_id"])
            self.assertGreater(briefing_id, 0)
            self.assertGreater(notice_id, 0)
            self.assertEqual(split["room"]["id"], f"task:{task_id}")

            # Zero self-trigger loop in /poll-messages!
            self.assertEqual(self._poll_messages(bot_a), [])

            # Both briefing and source_notice MUST be broadcast to dashboard SSE with delivered=1.
            deadline = time.time() + 3.0
            seen_ids: dict[int, dict] = {}
            while time.time() < deadline:
                seen_ids = {int(m["id"]): m for m in dash_msgs if isinstance(m, dict) and "id" in m}
                if briefing_id in seen_ids and notice_id in seen_ids:
                    break
                time.sleep(0.02)

            self.assertIn(briefing_id, seen_ids, f"briefing not broadcast to dashboard: {dash_msgs}")
            self.assertIn(notice_id, seen_ids, f"source_notice not broadcast to dashboard: {dash_msgs}")
            self.assertEqual(seen_ids[briefing_id]["delivered"], 1)
            self.assertEqual(seen_ids[briefing_id]["room_id"], f"task:{task_id}")
            self.assertEqual(seen_ids[briefing_id]["task_id"], task_id)
            self.assertEqual(seen_ids[briefing_id]["task_title"], "무거운 분석 작업")
            self.assertEqual(seen_ids[briefing_id]["room_name"], split["room"]["name"])
            self.assertEqual(seen_ids[notice_id]["delivered"], 1)
            self.assertEqual(seen_ids[notice_id]["room_id"], f"direct:{bot_a}")
        finally:
            stop.set()

        # Verify persisted DB state directly.
        with sqlite3.connect(self.db_path) as db:
            rows = dict(
                db.execute(
                    "SELECT id, delivered FROM messages WHERE id IN (?, ?)",
                    (briefing_id, notice_id),
                ).fetchall()
            )
        self.assertEqual(rows.get(briefing_id), 1)
        self.assertEqual(rows.get(notice_id), 1)

        # No false unanswered badge on bot_a.
        self.assertEqual(self._peer_by_id(bot_a).get("unanswered_count", 0), 0)

    def test_notify_bots_false_via_both_routes_settles_and_broadcasts(self) -> None:
        bot_a = self._register_bot("QuietBotA", pid=5401)
        bot_b = self._register_bot("QuietBotB", pid=5402)

        for route_path in ("/tasks/split-from-room", "/api/tasks/split-from-room"):
            dash_msgs, stop, _ = self._start_sse_collector("/api/stream", event_filter="message")
            try:
                time.sleep(0.1)
                status, split = self._req(
                    "POST",
                    route_path,
                    {
                        "source_room_id": f"direct:{bot_a}",
                        "from_id": bot_a,
                        "assignees": [bot_a, bot_b],
                        "title": f"조용한 분리 ({route_path})",
                        "notify_bots": False,
                        "context_mode": "none",
                    },
                )
                self.assertEqual(status, 201, split)
                self.assertEqual(split["dispatched"], [])
                briefing_id = int(split["briefing_message_id"])
                notice_id = int(split["source_notice_id"])

                self.assertEqual(self._poll_messages(bot_a), [])
                self.assertEqual(self._poll_messages(bot_b), [])

                deadline = time.time() + 3.0
                seen: dict[int, dict] = {}
                while time.time() < deadline:
                    seen = {int(m["id"]): m for m in dash_msgs if isinstance(m, dict) and "id" in m}
                    if briefing_id in seen and notice_id in seen:
                        break
                    time.sleep(0.02)

                self.assertIn(briefing_id, seen)
                self.assertIn(notice_id, seen)
                self.assertEqual(seen[briefing_id]["delivered"], 1)
                self.assertEqual(seen[notice_id]["delivered"], 1)
            finally:
                stop.set()

    def test_skip_requester_trigger_multi_assignee_host_child_and_validation(self) -> None:
        bot_a = self._register_bot("LeadBot", pid=5501)
        bot_b = self._register_bot("HelperBot", pid=5502)
        host_a = self._register_host(
            "SplitHost",
            pid=5503,
            agents=[
                {"id": "child1", "name": "Child One", "model": "test"},
                {"id": "child2", "name": "Child Two", "model": "test"},
            ],
        )
        child_1 = self._create_child(host_a, "child1", "SplitChild1")
        with sqlite3.connect(self.db_path) as db:
            db.execute("UPDATE peers SET registered_at = '2026-01-01T00:00:00.001Z' WHERE id = ?", (child_1,))
        child_2 = self._create_child(host_a, "child2", "SplitChild2")
        with sqlite3.connect(self.db_path) as db:
            db.execute("UPDATE peers SET registered_at = '2026-01-01T00:00:00.002Z' WHERE id = ?", (child_2,))

        # 1) Multi-assignee: requester bot_a is skipped, other assignee bot_b IS notified.
        status, split1 = self._req(
            "POST",
            "/tasks/split-from-room",
            {
                "source_room_id": f"direct:{bot_a}",
                "from_id": bot_a,
                "assignees": [bot_a, bot_b],
                "title": "공동 작업 분리",
                "skip_requester_trigger": True,
                "context_mode": "none",
            },
        )
        self.assertEqual(status, 201, split1)
        self.assertEqual(len(split1["dispatched"]), 1)
        self.assertEqual(self._poll_messages(bot_a), [])
        polled_b = self._poll_messages(bot_b)
        self.assertEqual(len(polled_b), 1)
        self.assertEqual(polled_b[0]["task_id"], split1["task"]["id"])
        self.assertEqual(polled_b[0]["task_title"], "공동 작업 분리")
        self.assertEqual(polled_b[0]["room_name"], split1["room"]["name"])

        # 2) Host as requester, its child + another bot as assignees: host/child skipped, bot_b notified.
        status, split2 = self._req(
            "POST",
            "/tasks/split-from-room",
            {
                "source_room_id": f"direct:{child_1}",
                "from_id": host_a,
                "assignees": [child_1, bot_b],
                "title": "호스트 자가 분리",
                "skip_requester_trigger": True,
                "context_mode": "none",
            },
        )
        self.assertEqual(status, 201, split2)
        self.assertEqual(len(split2["dispatched"]), 1)
        self.assertEqual(self._poll_messages(host_a), [])
        self.assertEqual(len(self._poll_messages(bot_b)), 1)

        # 3) Child as requester, host as assignee (resolves to representative child_1): skipped cleanly.
        status, split3 = self._req(
            "POST",
            "/tasks/split-from-room",
            {
                "source_room_id": f"direct:{child_1}",
                "from_id": child_1,
                "assignees": [host_a],
                "title": "차일드 자가 분리",
                "skip_requester_trigger": True,
                "context_mode": "none",
            },
        )
        self.assertEqual(status, 201, split3)
        self.assertEqual(split3["dispatched"], [])
        self.assertEqual(self._poll_messages(host_a), [])

        # 4) Child_1 splits to sibling child_2 on same host: child_2 IS notified!
        status, split4 = self._req(
            "POST",
            "/tasks/split-from-room",
            {
                "source_room_id": f"direct:{child_1}",
                "from_id": child_1,
                "assignees": [child_2],
                "title": "형제 에이전트 위임",
                "skip_requester_trigger": True,
                "context_mode": "none",
            },
        )
        self.assertEqual(status, 201, split4)
        self.assertEqual(len(split4["dispatched"]), 1)
        polled_sibling = self._poll_messages(host_a)
        self.assertEqual(len(polled_sibling), 1)
        self.assertEqual(polled_sibling[0]["to_id"], child_2)
        self.assertEqual(polled_sibling[0]["task_id"], split4["task"]["id"])

        # 5) Backwards-compatible default (skip_requester_trigger omitted): requester still receives briefing.
        status, split5 = self._req(
            "POST",
            "/api/tasks/split-from-room",
            {
                "source_room_id": f"direct:{bot_a}",
                "from_id": bot_a,
                "assignees": [bot_a],
                "title": "기존 기본 동작 확인",
                "context_mode": "none",
            },
        )
        self.assertEqual(status, 201, split5)
        self.assertEqual(len(split5["dispatched"]), 1)
        polled_default = self._poll_messages(bot_a)
        self.assertEqual(len(polled_default), 1)

        # 6) Validation error when skip_requester_trigger is not a boolean.
        status, bad = self._req(
            "POST",
            "/tasks/split-from-room",
            {
                "source_room_id": f"direct:{bot_a}",
                "from_id": bot_a,
                "assignees": [bot_a],
                "skip_requester_trigger": "yes",
            },
        )
        self.assertEqual(status, 400, bad)
        self.assertIn("skip_requester_trigger", bad.get("message", ""))


if __name__ == "__main__":
    unittest.main()
