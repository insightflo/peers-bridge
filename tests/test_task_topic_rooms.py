from __future__ import annotations

import json
import os
import socket
import subprocess
import tempfile
import time
import unittest
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[1]
BROKER_PATH = REPO_ROOT / "broker.remote-hub.ts"
TOKEN = "test-task-topic-rooms-token"


def _free_port() -> int:
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        return int(sock.getsockname()[1])


class TaskTopicRoomsTests(unittest.TestCase):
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
        raw_body: bytes | None = None,
    ) -> tuple[int, dict]:
        headers = {"Authorization": f"Bearer {TOKEN}"}
        data = raw_body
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
        self.assertEqual(status, 200)
        return reg["id"]

    def _create_human(self, alias: str = "Operator") -> str:
        status, human = self._req(
            "POST",
            "/api/peers",
            {"alias": alias, "role": "human", "summary": "Human Operator"},
        )
        self.assertEqual(status, 201)
        return human["id"]

    def _list_rooms(self) -> list[dict]:
        status, data = self._req("GET", "/api/rooms")
        self.assertEqual(status, 200)
        return data["rooms"]

    def _list_tasks(self) -> list[dict]:
        status, data = self._req("GET", "/api/tasks")
        self.assertEqual(status, 200)
        return data["tasks"]

    def test_room_id_validation_accepts_task_positive_int(self) -> None:
        bot_id = self._register_bot("TopicBot", pid=3101)

        status, room = self._req(
            "POST",
            "/api/rooms",
            {"id": "task:42", "name": "📋 #42 Manual Topic", "members": [bot_id]},
        )
        self.assertEqual(status, 201)
        self.assertEqual(room["id"], "task:42")
        self.assertEqual(room["members"], [bot_id])

        for bad_id in ("task:0", "task:-5", "task:abc", "task:01"):
            status, err = self._req(
                "POST",
                "/api/rooms",
                {"id": bad_id, "name": "Bad", "members": [bot_id]},
            )
            self.assertEqual(status, 400, f"Expected 400 for {bad_id}, got {status}: {err}")

    def test_create_task_with_dispatch_creates_topic_room_and_isolates_messages(self) -> None:
        human_id = self._create_human()
        bot_id = self._register_bot("DeployBot", pid=3102)

        # Send a regular 1:1 direct message first to verify isolation
        status, direct_sent = self._req(
            "POST",
            "/api/messages",
            {
                "from_id": human_id,
                "to_id": bot_id,
                "room_id": f"direct:{bot_id}",
                "text": "일반 1:1 인사 메시지",
            },
        )
        self.assertEqual(status, 201)
        self.assertEqual(direct_sent["room_id"], f"direct:{bot_id}")

        # Create a task with dispatch=true and no explicit room_id
        status, created = self._req(
            "POST",
            "/api/tasks",
            {
                "title": "릴리스 체크리스트 점검",
                "description": "스테이징 배포 로그를 확인해 주세요",
                "assignees": [bot_id],
                "dispatch": True,
                "from_id": human_id,
            },
        )
        self.assertEqual(status, 201)
        task = created["task"]
        tid = task["id"]
        expected_room_id = f"task:{tid}"

        self.assertEqual(task["room_id"], expected_room_id)
        self.assertTrue(created.get("dispatched"))
        self.assertEqual(task["source_message_id"], created["dispatched"][0])
        self.assertEqual(task["latest_message_id"], created["dispatched"][0])

        # Verify chat_rooms row exists in /api/rooms and /api/snapshot
        rooms = self._list_rooms()
        topic_room = next((r for r in rooms if r["id"] == expected_room_id), None)
        self.assertIsNotNone(topic_room)
        self.assertEqual(topic_room["name"], f"📋 #{tid} 릴리스 체크리스트 점검")
        self.assertEqual(topic_room["members"], [bot_id])
        self.assertIs(topic_room["bot_relay"], False)

        # Verify message isolation via both /api/rooms/:id/messages and /api/messages?room_id=...
        encoded_topic = urllib.parse.quote(expected_room_id, safe="")
        status, topic_msgs = self._req("GET", f"/api/rooms/{encoded_topic}/messages")
        self.assertEqual(status, 200)
        self.assertEqual(len(topic_msgs["messages"]), 1)
        self.assertEqual(topic_msgs["messages"][0]["room_id"], expected_room_id)
        self.assertIn("릴리스 체크리스트 점검", topic_msgs["messages"][0]["text"])

        status, topic_msgs_q = self._req("GET", f"/api/messages?room_id={encoded_topic}")
        self.assertEqual(status, 200)
        self.assertEqual([m["id"] for m in topic_msgs_q["messages"]], [m["id"] for m in topic_msgs["messages"]])

        encoded_direct = urllib.parse.quote(f"direct:{bot_id}", safe="")
        status, direct_msgs = self._req("GET", f"/api/rooms/{encoded_direct}/messages")
        self.assertEqual(status, 200)
        self.assertEqual(len(direct_msgs["messages"]), 1)
        self.assertEqual(direct_msgs["messages"][0]["text"], "일반 1:1 인사 메시지")
        self.assertTrue(all(m["room_id"] != expected_room_id for m in direct_msgs["messages"]))

        # Verify explicit room_id is preserved when caller specifies one
        status, custom = self._req(
            "POST",
            "/api/tasks",
            {
                "title": "기존 그룹방 업무",
                "assignees": [bot_id],
                "room_id": "grp:customteam",
            },
        )
        self.assertEqual(status, 201)
        self.assertEqual(custom["task"]["room_id"], "grp:customteam")
        self.assertIsNone(next((r for r in self._list_rooms() if r["id"] == f"task:{custom['task']['id']}"), None))

    def test_post_task_room_endpoint_creates_room_and_validates_assignees(self) -> None:
        bot_id = self._register_bot("RoomEndpointBot", pid=3103)

        # 1. Task with 0 assignees -> 400 with clear message
        status, empty_created = self._req(
            "POST",
            "/api/tasks",
            {"title": "담당자 미정 업무"},
        )
        self.assertEqual(status, 201)
        empty_tid = empty_created["task"]["id"]
        self.assertIsNone(empty_created["task"]["room_id"])

        status, err = self._req("POST", f"/api/tasks/{empty_tid}/room")
        self.assertEqual(status, 400)
        self.assertIn("Assign at least one bot before opening a topic room", err.get("message", ""))

        # 2. Legacy task initially bound to direct:<botId> -> POST /api/tasks/:id/room with NO body
        status, legacy = self._req(
            "POST",
            "/api/tasks",
            {
                "title": "레거시 업무",
                "assignees": [bot_id],
                "room_id": f"direct:{bot_id}",
            },
        )
        self.assertEqual(status, 201)
        legacy_tid = legacy["task"]["id"]
        self.assertEqual(legacy["task"]["room_id"], f"direct:{bot_id}")

        status, ensured = self._req("POST", f"/api/tasks/{legacy_tid}/room")
        self.assertEqual(status, 200)
        self.assertTrue(ensured["ok"])
        self.assertEqual(ensured["room"]["id"], f"task:{legacy_tid}")
        self.assertEqual(ensured["room"]["members"], [bot_id])
        self.assertEqual(ensured["task"]["room_id"], f"task:{legacy_tid}")

        # Calling again with empty JSON body {} is idempotent
        status, ensured_again = self._req("POST", f"/api/tasks/{legacy_tid}/room", {})
        self.assertEqual(status, 200)
        self.assertEqual(ensured_again["room"]["id"], f"task:{legacy_tid}")
        self.assertEqual(ensured_again["task"]["room_id"], f"task:{legacy_tid}")

    def test_task_followup_migrates_legacy_task_and_prepends_context_once(self) -> None:
        human_id = self._create_human()
        bot_id = self._register_bot("FollowupBot", pid=3104)

        # Create a legacy task bound to direct:<botId>
        status, legacy = self._req(
            "POST",
            "/api/tasks",
            {
                "title": "주간 리포트 작성",
                "assignees": [bot_id],
                "room_id": f"direct:{bot_id}",
                "status": "review",
            },
        )
        self.assertEqual(status, 201)
        tid = legacy["task"]["id"]
        topic_room_id = f"task:{tid}"

        # First follow-up migrates onto task:<id> and prepends context header to message
        status, fu1 = self._req(
            "POST",
            f"/api/tasks/{tid}/followup",
            {"from_id": human_id, "text": "차트 요약도 추가해 주세요"},
        )
        self.assertEqual(status, 201)
        self.assertTrue(fu1["ok"])
        self.assertEqual(fu1["task"]["room_id"], topic_room_id)
        self.assertEqual(fu1["task"]["status"], "in_progress")
        # Clean user text snippet stored in updates_json (no [업무 #...] prefix)
        self.assertEqual(fu1["task"]["updates"][-1]["kind"], "followup")
        self.assertEqual(fu1["task"]["updates"][-1]["text"], "차트 요약도 추가해 주세요")

        encoded_topic = urllib.parse.quote(topic_room_id, safe="")
        status, msgs = self._req("GET", f"/api/rooms/{encoded_topic}/messages")
        self.assertEqual(status, 200)
        self.assertEqual(len(msgs["messages"]), 1)
        self.assertEqual(
            msgs["messages"][0]["text"],
            f"[업무 #{tid} · 주간 리포트 작성]\n차트 요약도 추가해 주세요",
        )

        # Second follow-up (already in task:<id>) sends plain text without context prefix
        status, fu2 = self._req(
            "POST",
            f"/api/tasks/{tid}/followup",
            {"from_id": human_id, "text": "마감은 오늘 5시입니다"},
        )
        self.assertEqual(status, 201)
        status, msgs2 = self._req("GET", f"/api/rooms/{encoded_topic}/messages")
        self.assertEqual(status, 200)
        self.assertEqual(len(msgs2["messages"]), 2)
        self.assertEqual(msgs2["messages"][0]["text"], "마감은 오늘 5시입니다")

        # Direct room stays clean (no task followup messages leaked)
        status, direct_msgs = self._req("GET", f"/api/rooms/{urllib.parse.quote(f'direct:{bot_id}', safe='')}/messages")
        self.assertEqual(status, 200)
        self.assertEqual(len(direct_msgs["messages"]), 0)

    def test_human_message_and_bot_reply_inside_topic_room_update_exact_task(self) -> None:
        human_id = self._create_human()
        bot_a = self._register_bot("WorkerA", pid=3105)
        bot_b = self._register_bot("WorkerB", pid=3106)

        # Enable auto_task_enabled to prove we NEVER create duplicate task cards inside task:<id>
        status, _ = self._req("PATCH", "/api/settings", {"auto_task_enabled": True})
        self.assertEqual(status, 200)

        status, created = self._req(
            "POST",
            "/api/tasks",
            {
                "title": "API 성능 측정",
                "assignees": [bot_a, bot_b],
                "status": "done",
            },
        )
        self.assertEqual(status, 201)
        tid = created["task"]["id"]
        topic_room_id = f"task:{tid}"
        self.assertEqual(created["task"]["room_id"], topic_room_id)
        self.assertEqual(created["task"]["status"], "done")
        self.assertIsNotNone(created["task"]["completed_at"])

        # Human sends a direct message inside task:<id> -> reopens done task, appends followup, NO duplicate task
        status, human_msg = self._req(
            "POST",
            "/api/messages",
            {
                "from_id": human_id,
                "to_ids": [bot_a, bot_b],
                "room_id": topic_room_id,
                "text": "p99 지연시간도 추가로 측정해 주세요",
            },
        )
        self.assertEqual(status, 201)
        tasks_after_human = self._list_tasks()
        self.assertEqual(len(tasks_after_human), 1)
        t = tasks_after_human[0]
        self.assertEqual(t["id"], tid)
        self.assertEqual(t["status"], "in_progress")
        self.assertIsNone(t["completed_at"])
        self.assertEqual(t["latest_message_id"], human_msg["sent"][0]["id"])
        self.assertIn("p99 지연시간", t["latest_update"])
        self.assertEqual(t["updates"][-1]["kind"], "followup")

        # First bot replies in task:<id> -> 1/2 responded -> stays in_progress
        status, r1 = self._req(
            "POST",
            "/send-message",
            {
                "from_id": bot_a,
                "to_id": human_id,
                "room_id": topic_room_id,
                "text": "WorkerA 측정 완료: p99 120ms",
            },
        )
        self.assertEqual(status, 200)
        self.assertTrue(r1["ok"])
        t_mid = self._list_tasks()[0]
        self.assertEqual(t_mid["id"], tid)
        self.assertEqual(t_mid["status"], "in_progress")
        self.assertEqual(t_mid["responded"], [bot_a])
        self.assertIn("p99 120ms", t_mid["latest_update"])

        # Second bot replies in task:<id> -> 2/2 responded, but the task STAYS in_progress:
        # completion is human-owned, so no auto-flip to review/done.
        status, r2 = self._req(
            "POST",
            "/send-message",
            {
                "from_id": bot_b,
                "to_id": human_id,
                "room_id": topic_room_id,
                "text": "WorkerB 측정 완료: p99 115ms",
            },
        )
        self.assertEqual(status, 200)
        self.assertTrue(r2["ok"])
        t_rev = self._list_tasks()[0]
        self.assertEqual(t_rev["id"], tid)
        self.assertEqual(t_rev["status"], "in_progress")
        self.assertIsNone(t_rev["completed_at"])
        self.assertEqual(set(t_rev["responded"]), {bot_a, bot_b})
        self.assertIn("p99 115ms", t_rev["latest_update"])
        self.assertEqual(t_rev["updates"][-1]["kind"], "reply")
        self.assertEqual(len(self._list_tasks()), 1)

        # Explicit human PATCH owns review/done
        status, p_review = self._req("PATCH", f"/api/tasks/{tid}", {"status": "review"})
        self.assertEqual(status, 200)
        self.assertEqual(p_review["status"], "review")
        status, p_done = self._req("PATCH", f"/api/tasks/{tid}", {"status": "done"})
        self.assertEqual(status, 200)
        self.assertEqual(p_done["status"], "done")
        self.assertIsNotNone(p_done["completed_at"])

    def test_patch_and_delete_task_sync_and_soft_delete_topic_room(self) -> None:
        bot_a = self._register_bot("SyncBotA", pid=3107)
        bot_b = self._register_bot("SyncBotB", pid=3108)

        status, created = self._req(
            "POST",
            "/api/tasks",
            {"title": "초기 제목", "assignees": [bot_a]},
        )
        self.assertEqual(status, 201)
        tid = created["task"]["id"]
        topic_room_id = f"task:{tid}"

        room_before = next((r for r in self._list_rooms() if r["id"] == topic_room_id), None)
        self.assertIsNotNone(room_before)
        self.assertEqual(room_before["name"], f"📋 #{tid} 초기 제목")
        self.assertEqual(room_before["members"], [bot_a])

        # PATCH title & assignees -> chat_rooms row syncs
        status, patched = self._req(
            "PATCH",
            f"/api/tasks/{tid}",
            {"title": "수정된 업무 제목", "assignees": [bot_a, bot_b]},
        )
        self.assertEqual(status, 200)
        self.assertEqual(patched["title"], "수정된 업무 제목")

        room_after_patch = next((r for r in self._list_rooms() if r["id"] == topic_room_id), None)
        self.assertIsNotNone(room_after_patch)
        self.assertEqual(room_after_patch["name"], f"📋 #{tid} 수정된 업무 제목")
        self.assertEqual(room_after_patch["members"], [bot_a, bot_b])

        # DELETE task -> soft-deletes chat_rooms row so it disappears from /api/rooms & /api/snapshot
        status, deleted = self._req("DELETE", f"/api/tasks/{tid}")
        self.assertEqual(status, 200)
        self.assertTrue(deleted["ok"])

        self.assertIsNone(next((r for r in self._list_rooms() if r["id"] == topic_room_id), None))
        status, snap = self._req("GET", "/api/snapshot")
        self.assertEqual(status, 200)
        self.assertIsNone(next((r for r in snap["rooms"] if r["id"] == topic_room_id), None))

    def test_create_returns_room_and_patch_creates_topic_room_for_unassigned_task(self) -> None:
        lead = self._register_bot("LeadBot", pid=3109)

        # 1) Create with a lead returns both task and dedicated topic room immediately
        status, created = self._req(
            "POST",
            "/api/tasks",
            {"title": "리드 전담 업무", "assignees": [lead]},
        )
        self.assertEqual(status, 201)
        tid = created["task"]["id"]
        self.assertEqual(created["task"]["room_id"], f"task:{tid}")
        self.assertIn("room", created)
        self.assertEqual(created["room"]["id"], f"task:{tid}")
        self.assertEqual(created["room"]["members"], [lead])

        # 2) Create unassigned, then PATCH to assign lead -> automatically provisions task:<id>
        status, unassigned = self._req(
            "POST",
            "/api/tasks",
            {"title": "미지정 후 리드 배정", "assignees": []},
        )
        self.assertEqual(status, 201)
        tid2 = unassigned["task"]["id"]
        self.assertIsNone(unassigned["task"]["room_id"])
        self.assertIsNone(next((r for r in self._list_rooms() if r["id"] == f"task:{tid2}"), None))

        status, patched = self._req(
            "PATCH",
            f"/api/tasks/{tid2}",
            {"assignees": [lead]},
        )
        self.assertEqual(status, 200)
        self.assertEqual(patched["room_id"], f"task:{tid2}")
        provisioned = next((r for r in self._list_rooms() if r["id"] == f"task:{tid2}"), None)
        self.assertIsNotNone(provisioned)
        self.assertEqual(provisioned["members"], [lead])


if __name__ == "__main__":
    unittest.main()
