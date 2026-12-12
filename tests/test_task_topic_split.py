from __future__ import annotations

import json
import os
import socket
import sqlite3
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
TOKEN = "test-task-topic-split-token"


def _free_port() -> int:
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        return int(sock.getsockname()[1])


class TaskTopicSplitTests(unittest.TestCase):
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
                # Immediate unanswered detection so any un-settled delivered row fails assertions.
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

    def _create_human(self, alias: str = "Operator") -> str:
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
        if isinstance(data, list):
            return data
        return list(data.get("messages", []))

    def _room_messages(self, room_id: str) -> list[dict]:
        encoded = urllib.parse.quote(room_id, safe="")
        status, data = self._req("GET", f"/api/rooms/{encoded}/messages")
        self.assertEqual(status, 200, data)
        return list(data["messages"])

    def _sqlite_one(self, sql: str, params: tuple = ()):
        conn = sqlite3.connect(self.db_path, timeout=5)
        try:
            conn.execute("PRAGMA busy_timeout=3000")
            return conn.execute(sql, params).fetchone()
        finally:
            conn.close()

    @staticmethod
    def _is_mirror_card(message: dict) -> bool:
        """True for the settled "answer arrived in task:N" summary card."""
        text = str(message.get("text") or "")
        return text.startswith("💬 업무 #") and "(task:" in text and "답변이 도착했습니다." in text

    def _peer_by_id(self, peer_id: str) -> dict:
        status, data = self._req("GET", "/api/peers")
        self.assertEqual(status, 200, data)
        for peer in data["peers"]:
            if peer["id"] == peer_id:
                return peer
        self.fail(f"Peer {peer_id} not found")

    def test_split_from_direct_room_recent_auto_assignee_and_non_triggering_notice(self) -> None:
        human_id = self._create_human("Boss")
        bot_a = self._register_bot("AlphaBot", pid=4101)
        bot_b = self._register_bot("BetaBot", pid=4102)

        # Exchange messages in direct:bot_a (including a legacy room_id=None human<->bot message)
        status, m1 = self._req(
            "POST",
            "/api/messages",
            {"from_id": human_id, "to_id": bot_a, "text": "첫 번째 일반 DM 맥락", "auto_task": False},
        )
        self.assertEqual(status, 201, m1)
        self._poll_messages(bot_a)

        status, m2 = self._req(
            "POST",
            "/api/messages",
            {
                "from_id": bot_a,
                "to_id": human_id,
                "room_id": f"direct:{bot_a}",
                "text": "네, 현재 API 응답 지연 원인을 확인했습니다.",
            },
        )
        self.assertEqual(status, 201, m2)

        status, m3 = self._req(
            "POST",
            "/api/messages",
            {
                "from_id": human_id,
                "to_id": bot_a,
                "room_id": f"direct:{bot_a}",
                "text": "그럼 캐시 TTL 튜닝 별도 업무로 빼서 진행하자",
                "auto_task": False,
            },
        )
        self.assertEqual(status, 201, m3)
        self._poll_messages(bot_a)
        # Bot replies so prior DM messages are all answered (unanswered_count == 0)
        status, m4 = self._req(
            "POST",
            "/api/messages",
            {
                "from_id": bot_a,
                "to_id": human_id,
                "room_id": f"direct:{bot_a}",
                "text": "알겠습니다, 바로 준비할게요.",
            },
        )
        self.assertEqual(status, 201, m4)

        # Send bot-to-bot message (room_id NULL) that MUST NOT leak into direct:bot_a context!
        status, b2b = self._req(
            "POST",
            "/send-message",
            {"from_id": bot_a, "to_id": bot_b, "text": "SECRET_BOT_TO_BOT_CHATTER"},
        )
        self.assertEqual(status, 200, b2b)
        self._poll_messages(bot_b)

        # Split direct:bot_a with omitted assignees (auto-resolve) and context_mode=recent
        status, res = self._req(
            "POST",
            "/api/tasks/split-from-room",
            {
                "source_room_id": f"direct:{bot_a}",
                "title": "캐시 TTL 튜닝",
                "priority": "high",
                "context_mode": "recent",
                "recent_count": 10,
                "notify_bots": True,
                "post_source_notice": True,
                "from_id": "human",
            },
        )
        self.assertEqual(status, 201, res)
        self.assertTrue(res["ok"])
        task = res["task"]
        room = res["room"]
        tid = task["id"]
        expected_room = f"task:{tid}"

        self.assertEqual(task["title"], "캐시 TTL 튜닝")
        self.assertEqual(task["status"], "in_progress")
        self.assertEqual(task["priority"], "high")
        self.assertEqual(task["assignees"], [bot_a])
        self.assertEqual(task["room_id"], expected_room)
        self.assertEqual(task["source_message_id"], m1["id"])
        self.assertEqual(task["latest_message_id"], res["briefing_message_id"])

        self.assertEqual(room["id"], expected_room)
        self.assertEqual(room["members"], [bot_a])
        self.assertEqual(res["source_room_id"], f"direct:{bot_a}")
        self.assertEqual(res["context_count"], 4)
        self.assertEqual(res["dispatched"], [res["briefing_message_id"]])
        self.assertIsInstance(res["source_notice_id"], int)

        # Check briefing message in task:<id>
        topic_msgs = self._room_messages(expected_room)
        self.assertEqual(len(topic_msgs), 1)
        briefing = topic_msgs[0]
        self.assertEqual(briefing["id"], res["briefing_message_id"])
        self.assertIn(f"[대화에서 분리된 업무 #{tid}] 캐시 TTL 튜닝", briefing["text"])
        self.assertIn("맥락 4건", briefing["text"])
        self.assertIn("첫 번째 일반 DM 맥락", briefing["text"])
        self.assertIn("캐시 TTL 튜닝 별도 업무로 빼서 진행하자", briefing["text"])
        self.assertNotIn("SECRET_BOT_TO_BOT_CHATTER", briefing["text"])
        # Chronological ordering inside briefing
        self.assertLess(
            briefing["text"].index("첫 번째 일반 DM 맥락"),
            briefing["text"].index("알겠습니다, 바로 준비할게요."),
        )

        # Check source room notice: contains literal (task:<id>), settled (delivered=1, replied_at, unanswered_cleared_at)
        direct_msgs = self._room_messages(f"direct:{bot_a}")
        notice = next((m for m in direct_msgs if m["id"] == res["source_notice_id"]), None)
        self.assertIsNotNone(notice)
        self.assertIn(f"(task:{tid})", notice["text"])
        self.assertIn(f'📌 업무 #{tid} "캐시 TTL 튜닝" 전용 주제방(task:{tid})으로 대화를 분리했습니다.', notice["text"])
        self.assertEqual(notice["delivered"], 1)
        self.assertIsNotNone(notice["replied_at"])
        self.assertIsNotNone(notice["unanswered_cleared_at"])

        # Unanswered count MUST stay 0 (source notice is settled; briefing not yet delivered)
        self.assertEqual(self._peer_by_id(bot_a)["unanswered_count"], 0)

        # Bot poll receives ONLY the task:<id> briefing and NEVER the source notice!
        polled = self._poll_messages(bot_a)
        self.assertEqual(len(polled), 1, polled)
        self.assertEqual(polled[0]["id"], res["briefing_message_id"])
        self.assertEqual(polled[0]["room_id"], expected_room)
        self.assertNotEqual(polled[0]["id"], res["source_notice_id"])

    def test_group_room_from_message_and_cross_room_anchor_blocked_with_404(self) -> None:
        human_id = self._create_human("Lead")
        bot_a = self._register_bot("GroupBotA", pid=4103)
        bot_b = self._register_bot("GroupBotB", pid=4104)
        bot_other = self._register_bot("OutsideBot", pid=4105)

        # Create group room grp:squad
        status, grp = self._req(
            "POST",
            "/api/rooms",
            {"id": "grp:squad", "name": "백엔드 스쿼드", "members": [bot_a, bot_b]},
        )
        self.assertEqual(status, 201, grp)

        # Message before anchor in grp:squad
        status, pre_msg = self._req(
            "POST",
            "/api/messages",
            {
                "from_id": human_id,
                "to_ids": [bot_a, bot_b],
                "room_id": "grp:squad",
                "text": "이전 잡담 메시지 (제외되어야 함)",
                "auto_task": False,
            },
        )
        self.assertEqual(status, 201, pre_msg)

        # Anchor message in grp:squad (fanned out to 2 bots)
        status, anchor_msg = self._req(
            "POST",
            "/api/messages",
            {
                "from_id": human_id,
                "to_ids": [bot_a, bot_b],
                "room_id": "grp:squad",
                "text": "/task @GroupBotA 결제 웹훅 재시도 정책 정리",
                "auto_task": False,
            },
        )
        self.assertEqual(status, 201, anchor_msg)
        anchor_id = anchor_msg["sent"][0]["id"]

        # Subsequent message in grp:squad
        status, follow_msg = self._req(
            "POST",
            "/api/messages",
            {
                "from_id": bot_a,
                "to_id": human_id,
                "room_id": "grp:squad",
                "text": "지수 백오프 최대 5회로 제안합니다.",
            },
        )
        self.assertEqual(status, 201, follow_msg)

        # Foreign message in another room direct:bot_other
        status, foreign_msg = self._req(
            "POST",
            "/api/messages",
            {
                "from_id": human_id,
                "to_id": bot_other,
                "room_id": f"direct:{bot_other}",
                "text": "FOREIGN_SECRET_ANCHOR",
                "auto_task": False,
            },
        )
        self.assertEqual(status, 201, foreign_msg)

        # Cross-room anchor exfiltration MUST return 404
        status, err_foreign = self._req(
            "POST",
            "/api/tasks/split-from-room",
            {
                "source_room_id": "grp:squad",
                "context_mode": "from_message",
                "anchor_message_id": foreign_msg["id"],
            },
        )
        self.assertEqual(status, 404, err_foreign)
        self.assertEqual(err_foreign.get("error"), "Anchor message not found in source room")

        # Non-existent anchor ID MUST also return 404
        status, err_missing = self._req(
            "POST",
            "/api/tasks/split-from-room",
            {
                "source_room_id": "grp:squad",
                "context_mode": "from_message",
                "anchor_message_id": 99999999,
            },
        )
        self.assertEqual(status, 404, err_missing)

        # Valid from_message split with omitted title -> auto-derived from anchor line
        self._poll_messages(bot_a)
        self._poll_messages(bot_b)
        status, res = self._req(
            "POST",
            "/api/tasks/split-from-room",
            {
                "source_room_id": "grp:squad",
                "context_mode": "from_message",
                "anchor_message_id": anchor_id,
            },
        )
        self.assertEqual(status, 201, res)
        task = res["task"]
        tid = task["id"]

        self.assertEqual(task["assignees"], [bot_a, bot_b])
        self.assertEqual(task["title"], "결제 웹훅 재시도 정책 정리")
        self.assertEqual(task["source_message_id"], anchor_id)
        self.assertEqual(res["context_count"], 2)
        self.assertEqual(len(res["dispatched"]), 2)

        topic_msgs = self._room_messages(f"task:{tid}")
        # 2 dispatched messages (one per assignee), both carrying collapsed context without pre-anchor msg
        self.assertEqual(len(topic_msgs), 2)
        briefing_text = topic_msgs[0]["text"]
        self.assertIn("원본 방: 백엔드 스쿼드 · 맥락 2건", briefing_text)
        self.assertIn("결제 웹훅 재시도 정책 정리", briefing_text)
        self.assertIn("지수 백오프 최대 5회로 제안합니다.", briefing_text)
        self.assertNotIn("이전 잡담 메시지", briefing_text)
        self.assertNotIn("FOREIGN_SECRET_ANCHOR", briefing_text)

        # Source notice appears in grp:squad and does NOT get picked up by bots
        grp_msgs = self._room_messages("grp:squad")
        notice = next((m for m in grp_msgs if m["id"] == res["source_notice_id"]), None)
        self.assertIsNotNone(notice)
        self.assertIn(f"(task:{tid})", notice["text"])
        self.assertEqual(notice["delivered"], 1)

        polled_a = self._poll_messages(bot_a)
        polled_b = self._poll_messages(bot_b)
        self.assertEqual([m["room_id"] for m in polled_a], [f"task:{tid}"])
        self.assertEqual([m["room_id"] for m in polled_b], [f"task:{tid}"])

    def test_selected_mode_filters_foreign_ids_and_rejects_all_foreign(self) -> None:
        human_id = self._create_human()
        bot_a = self._register_bot("SelectBotA", pid=4106)
        bot_b = self._register_bot("SelectBotB", pid=4107)

        status, a1 = self._req(
            "POST",
            "/api/messages",
            {"from_id": human_id, "to_id": bot_a, "room_id": f"direct:{bot_a}", "text": "선택1: 요구사항 초안", "auto_task": False},
        )
        self.assertEqual(status, 201, a1)
        status, a2 = self._req(
            "POST",
            "/api/messages",
            {"from_id": human_id, "to_id": bot_a, "room_id": f"direct:{bot_a}", "text": "선택안함: 중간 잡담", "auto_task": False},
        )
        self.assertEqual(status, 201, a2)
        status, a3 = self._req(
            "POST",
            "/api/messages",
            {"from_id": human_id, "to_id": bot_a, "room_id": f"direct:{bot_a}", "text": "선택3: 마감 기한 확정", "auto_task": False},
        )
        self.assertEqual(status, 201, a3)
        status, foreign = self._req(
            "POST",
            "/api/messages",
            {"from_id": human_id, "to_id": bot_b, "room_id": f"direct:{bot_b}", "text": "FOREIGN_SELECTED_SECRET", "auto_task": False},
        )
        self.assertEqual(status, 201, foreign)

        # Only foreign IDs -> 400
        status, err_only_foreign = self._req(
            "POST",
            "/api/tasks/split-from-room",
            {
                "source_room_id": f"direct:{bot_a}",
                "context_mode": "selected",
                "message_ids": [foreign["id"]],
            },
        )
        self.assertEqual(status, 400, err_only_foreign)

        # Mixed valid + foreign + duplicate IDs (unordered input) -> carries only valid in ASC order
        status, res = self._req(
            "POST",
            "/api/tasks/split-from-room",
            {
                "source_room_id": f"direct:{bot_a}",
                "title": "선택 메시지 업무",
                "context_mode": "selected",
                "message_ids": [a3["id"], foreign["id"], a1["id"], a3["id"]],
                "notify_bots": False,
            },
        )
        self.assertEqual(status, 201, res)
        self.assertEqual(res["context_count"], 2)
        topic_msgs = self._room_messages(f"task:{res['task']['id']}")
        self.assertEqual(len(topic_msgs), 1)
        text = topic_msgs[0]["text"]
        self.assertIn("선택1: 요구사항 초안", text)
        self.assertIn("선택3: 마감 기한 확정", text)
        self.assertNotIn("선택안함: 중간 잡담", text)
        self.assertNotIn("FOREIGN_SELECTED_SECRET", text)
        self.assertLess(text.index("선택1: 요구사항 초안"), text.index("선택3: 마감 기한 확정"))

    def test_notify_bots_false_records_settled_briefing_without_waking_or_unanswered(self) -> None:
        human_id = self._create_human()
        bot_id = self._register_bot("QuietBot", pid=4108)

        status, sent = self._req(
            "POST",
            "/api/messages",
            {"from_id": human_id, "to_id": bot_id, "room_id": f"direct:{bot_id}", "text": "조용히 분리할 대화", "auto_task": False},
        )
        self.assertEqual(status, 201, sent)
        self._poll_messages(bot_id)
        # Bot answers original message so baseline unanswered_count is 0
        self._req(
            "POST",
            "/api/messages",
            {"from_id": bot_id, "to_id": human_id, "room_id": f"direct:{bot_id}", "text": "확인했습니다."},
        )

        status, res = self._req(
            "POST",
            "/api/tasks/split-from-room",
            {
                "source_room_id": f"direct:{bot_id}",
                "title": "알림 없이 분리",
                "context_mode": "recent",
                "notify_bots": False,
                "post_source_notice": True,
            },
        )
        self.assertEqual(status, 201, res)
        self.assertEqual(res["dispatched"], [])
        self.assertIsInstance(res["briefing_message_id"], int)

        tid = res["task"]["id"]
        topic_msgs = self._room_messages(f"task:{tid}")
        self.assertEqual(len(topic_msgs), 1)
        self.assertEqual(topic_msgs[0]["id"], res["briefing_message_id"])
        self.assertEqual(topic_msgs[0]["delivered"], 1)
        self.assertIsNotNone(topic_msgs[0]["replied_at"])
        self.assertIsNotNone(topic_msgs[0]["unanswered_cleared_at"])

        # Bot polls 0 messages, unanswered_count stays 0!
        self.assertEqual(self._poll_messages(bot_id), [])
        self.assertEqual(self._peer_by_id(bot_id)["unanswered_count"], 0)

    def test_post_source_notice_false_skips_source_notice(self) -> None:
        human_id = self._create_human()
        bot_id = self._register_bot("NoNoticeBot", pid=4109)

        status, sent = self._req(
            "POST",
            "/api/messages",
            {"from_id": human_id, "to_id": bot_id, "room_id": f"direct:{bot_id}", "text": "안내문 없이 분리", "auto_task": False},
        )
        self.assertEqual(status, 201, sent)
        before_ids = [m["id"] for m in self._room_messages(f"direct:{bot_id}")]

        status, res = self._req(
            "POST",
            "/api/tasks/split-from-room",
            {
                "source_room_id": f"direct:{bot_id}",
                "title": "조용한 분리",
                "post_source_notice": False,
                "notify_bots": False,
            },
        )
        self.assertEqual(status, 201, res)
        self.assertIsNone(res["source_notice_id"])
        after_ids = [m["id"] for m in self._room_messages(f"direct:{bot_id}")]
        self.assertEqual(after_ids, before_ids)

    def test_non_api_direct_alias_requires_bearer_and_creates_task(self) -> None:
        bot_id = self._register_bot("AliasBot", pid=4110)

        # Without Bearer token -> hard 401 {"error":"unauthorized"}
        status, unauth = self._req(
            "POST",
            "/tasks/split-from-room",
            {"source_room_id": f"direct:{bot_id}", "title": "Unauthorized Split"},
            token=None,
        )
        self.assertEqual(status, 401, unauth)
        self.assertEqual(unauth.get("error"), "unauthorized")

        # With Bearer token -> 201 Created
        status, res = self._req(
            "POST",
            "/tasks/split-from-room",
            {
                "source_room_id": f"direct:{bot_id}",
                "title": "CF Alias Split",
                "context_mode": "none",
                "notify_bots": False,
            },
            token=TOKEN,
        )
        self.assertEqual(status, 201, res)
        self.assertTrue(res["ok"])
        self.assertEqual(res["task"]["title"], "CF Alias Split")
        self.assertEqual(res["room"]["id"], f"task:{res['task']['id']}")
        self.assertEqual(res["context_count"], 0)
        topic_msgs = self._room_messages(res["room"]["id"])
        self.assertIn("맥락 없음", topic_msgs[0]["text"])

    def test_validation_errors_and_edge_cases(self) -> None:
        bot_id = self._register_bot("ValidateBot", pid=4111)

        # 1. history source room -> 400
        status, err = self._req(
            "POST",
            "/api/tasks/split-from-room",
            {"source_room_id": "history", "assignees": [bot_id]},
        )
        self.assertEqual(status, 400, err)

        # 2. blank source_room_id -> 400
        status, err = self._req(
            "POST",
            "/api/tasks/split-from-room",
            {"source_room_id": "   ", "assignees": [bot_id]},
        )
        self.assertEqual(status, 400, err)

        # 3. 0 assignees (non-existent direct peer, empty group room) -> 400 with exact message
        status, err = self._req(
            "POST",
            "/api/tasks/split-from-room",
            {"source_room_id": "direct:nonexistent99"},
        )
        self.assertEqual(status, 400, err)
        self.assertEqual(err.get("error"), "Assign at least one bot before splitting to a topic room")

        status, err = self._req(
            "POST",
            "/api/tasks/split-from-room",
            {"source_room_id": "grp:missing_group"},
        )
        self.assertEqual(status, 400, err)
        self.assertEqual(err.get("error"), "Assign at least one bot before splitting to a topic room")

        # 4. invalid context_mode -> 400
        status, err = self._req(
            "POST",
            "/api/tasks/split-from-room",
            {"source_room_id": f"direct:{bot_id}", "context_mode": "all_forever"},
        )
        self.assertEqual(status, 400, err)

        # 5. from_message without anchor_message_id -> 400
        status, err = self._req(
            "POST",
            "/api/tasks/split-from-room",
            {"source_room_id": f"direct:{bot_id}", "context_mode": "from_message"},
        )
        self.assertEqual(status, 400, err)

        # 6. selected with empty message_ids -> 400
        status, err = self._req(
            "POST",
            "/api/tasks/split-from-room",
            {"source_room_id": f"direct:{bot_id}", "context_mode": "selected", "message_ids": []},
        )
        self.assertEqual(status, 400, err)

        # 7. recent_count: 0 -> carries 0 context and defaults title to "주제 분리 업무"
        status, res_zero = self._req(
            "POST",
            "/api/tasks/split-from-room",
            {
                "source_room_id": f"direct:{bot_id}",
                "context_mode": "recent",
                "recent_count": 0,
                "notify_bots": False,
                "post_source_notice": False,
            },
        )
        self.assertEqual(status, 201, res_zero)
        self.assertEqual(res_zero["context_count"], 0)
        self.assertEqual(res_zero["task"]["title"], "주제 분리 업무")

    def test_peer_pair_room_split_and_notice_visible_without_triggering(self) -> None:
        bot_a = self._register_bot("PairBotA", pid=4112)
        bot_b = self._register_bot("PairBotB", pid=4113)

        status, sent = self._req(
            "POST",
            "/send-message",
            {"from_id": bot_a, "to_id": bot_b, "text": "봇끼리 아키텍처 초안 공유합니다."},
        )
        self.assertEqual(status, 200, sent)
        self._poll_messages(bot_b)

        status, res = self._req(
            "POST",
            "/api/tasks/split-from-room",
            {
                "source_room_id": f"peer:{bot_a}:{bot_b}",
                "title": "아키텍처 초안 확정",
                "context_mode": "recent",
                "notify_bots": False,
                "post_source_notice": True,
            },
        )
        self.assertEqual(status, 201, res)
        self.assertEqual(res["task"]["assignees"], [bot_a, bot_b])
        self.assertEqual(res["context_count"], 1)

        # Notice is visible via GET /api/rooms/peer:a:b/messages and never polled by either bot
        pair_msgs = self._room_messages(f"peer:{bot_a}:{bot_b}")
        notice = next((m for m in pair_msgs if m["id"] == res["source_notice_id"]), None)
        self.assertIsNotNone(notice)
        self.assertIn(f"(task:{res['task']['id']})", notice["text"])
        self.assertEqual(self._poll_messages(bot_a), [])
        self.assertEqual(self._poll_messages(bot_b), [])
        self.assertEqual(self._peer_by_id(bot_a)["unanswered_count"], 0)
        self.assertEqual(self._peer_by_id(bot_b)["unanswered_count"], 0)

    def test_all_room_auto_resolves_online_bots_and_muted_fallback_keeps_settled_briefing(self) -> None:
        human_id = self._create_human()
        bot_a = self._register_bot("AllBotA", pid=4114)
        bot_b = self._register_bot("AllBotB", pid=4115)

        status, msg = self._req(
            "POST",
            "/api/messages",
            {"from_id": human_id, "to_ids": [bot_a, bot_b], "room_id": "all", "text": "전체 공지 기반 업무", "auto_task": False},
        )
        self.assertEqual(status, 201, msg)
        self._poll_messages(bot_a)
        self._poll_messages(bot_b)

        status, res = self._req(
            "POST",
            "/api/tasks/split-from-room",
            {"source_room_id": "all", "title": "전체 공지 후속", "notify_bots": False},
        )
        self.assertEqual(status, 201, res)
        self.assertEqual(set(res["task"]["assignees"]), {bot_a, bot_b})
        self.assertNotIn(human_id, res["task"]["assignees"])
        self.assertEqual(res["context_count"], 1)

        # Mute bot_a and split direct:bot_a with notify_bots=True -> falls back to settled reference briefing
        status, patched = self._req("PATCH", f"/api/peers/{bot_a}", {"muted": True})
        self.assertEqual(status, 200, patched)
        status, muted_res = self._req(
            "POST",
            "/api/tasks/split-from-room",
            {
                "source_room_id": f"direct:{bot_a}",
                "title": "음소거 봇 분리",
                "context_mode": "none",
                "notify_bots": True,
                "post_source_notice": True,
            },
        )
        self.assertEqual(status, 201, muted_res)
        self.assertEqual(muted_res["dispatched"], [])
        self.assertIsInstance(muted_res["briefing_message_id"], int)
        topic_msgs = self._room_messages(f"task:{muted_res['task']['id']}")
        self.assertEqual(len(topic_msgs), 1)
        self.assertEqual(topic_msgs[0]["delivered"], 1)
        self.assertIsNotNone(topic_msgs[0]["replied_at"])
        self.assertIsNotNone(topic_msgs[0]["unanswered_cleared_at"])

    def test_split_notice_and_bot_reply_rerouted_into_task_room(self) -> None:
        human_id = self._create_human("Operator")
        bot_id = self._register_bot("SplitBot", pid=4150)

        status, anchor = self._req(
            "POST",
            "/api/messages",
            {
                "from_id": human_id,
                "to_id": bot_id,
                "room_id": f"direct:{bot_id}",
                "text": "캐시 TTL 튜닝을 별도 업무로 진행해 주세요",
                "auto_task": False,
            },
        )
        self.assertEqual(status, 201, anchor)
        anchor_id = int(anchor["id"])
        self._poll_messages(bot_id)

        status, res = self._req(
            "POST",
            "/api/tasks/split-from-room",
            {
                "source_room_id": f"direct:{bot_id}",
                "title": "캐시 TTL 튜닝",
                "context_mode": "from_message",
                "anchor_message_id": anchor_id,
                "notify_bots": True,
                "post_source_notice": True,
            },
        )
        self.assertEqual(status, 201, res)
        task_id = int(res["task"]["id"])
        task_room = f"task:{task_id}"

        row = self._sqlite_one("SELECT source_room_id FROM tasks WHERE id = ?", (task_id,))
        self.assertIsNotNone(row)
        self.assertEqual(row[0], f"direct:{bot_id}")

        # Notice keeps the established jump-pill prefix AND tells the user where
        # progress + final answers will arrive.
        direct_msgs = self._room_messages(f"direct:{bot_id}")
        notice = next((m for m in direct_msgs if m["id"] == res["source_notice_id"]), None)
        self.assertIsNotNone(notice)
        self.assertIn(
            f'📌 업무 #{task_id} "캐시 TTL 튜닝" 전용 주제방(task:{task_id})으로 대화를 분리했습니다.',
            notice["text"],
        )
        self.assertIn("최종 답변은 해당 업무방으로", notice["text"])
        self.assertIn(f"(task:{task_id})", notice["text"])

        # The in-flight handler still believes it lives in direct:<bot>, but the
        # reply quotes the split anchor -> the broker routes it into task:N.
        status, reply = self._req(
            "POST",
            "/api/messages",
            {
                "from_id": bot_id,
                "to_id": human_id,
                "room_id": f"direct:{bot_id}",
                "reply_to_id": anchor_id,
                "text": "캐시 TTL 튜닝을 완료했습니다. 결과 정리했습니다.",
            },
        )
        self.assertEqual(status, 201, reply)
        self.assertEqual(reply["room_id"], task_room)

        task_msgs = self._room_messages(task_room)
        self.assertIn(reply["id"], [m["id"] for m in task_msgs])
        replied_room = next(m for m in task_msgs if m["id"] == reply["id"])
        self.assertEqual(replied_room["room_id"], task_room)

        responded_row = self._sqlite_one("SELECT responded_json FROM tasks WHERE id = ?", (task_id,))
        self.assertIn(bot_id, json.loads(responded_row[0]))

        anchor_row = self._sqlite_one("SELECT replied_at FROM messages WHERE id = ?", (anchor_id,))
        self.assertIsNotNone(anchor_row[0])

        # direct:<bot> itself got no raw bot reply for this turn (it lives in task:N)
        # but the settled mirror summary card announced the arrival.
        direct_after = self._room_messages(f"direct:{bot_id}")
        self.assertNotIn(reply["id"], [m["id"] for m in direct_after])
        self.assertTrue(any(self._is_mirror_card(m) for m in direct_after), direct_after)

        # The CLI-bot path (/send-message) is rerouted the same way.
        status, cli_reply = self._req(
            "POST",
            "/send-message",
            {
                "from_id": bot_id,
                "to_id": human_id,
                "room_id": f"direct:{bot_id}",
                "reply_to_id": anchor_id,
                "text": "CLI 경로 최종 결과도 업무방에 남깁니다.",
            },
        )
        self.assertEqual(status, 200, cli_reply)
        task_texts = [m["text"] for m in self._room_messages(task_room)]
        self.assertTrue(
            any("CLI 경로 최종 결과도 업무방에 남깁니다." in text for text in task_texts),
            task_texts,
        )
        direct_msgs_after = self._room_messages(f"direct:{bot_id}")
        # The raw CLI reply never lands in direct:<bot>; only the settled summary
        # mirror card carrying the (task:N) jump pill does.
        self.assertFalse(
            any(
                "CLI 경로 최종 결과도 업무방에 남깁니다." in m["text"] and not self._is_mirror_card(m)
                for m in direct_msgs_after
            ),
            direct_msgs_after,
        )
        cli_mirror = next(
            (
                m
                for m in direct_msgs_after
                if self._is_mirror_card(m) and "CLI 경로 최종 결과도 업무방에 남깁니다." in m["text"]
            ),
            None,
        )
        self.assertIsNotNone(cli_mirror, [m["text"] for m in direct_msgs_after])
        self.assertIn(
            f'💬 업무 #{task_id} "캐시 TTL 튜닝"(task:{task_id})에 답변이 도착했습니다.',
            cli_mirror["text"],
        )
        self.assertEqual(cli_mirror["delivered"], 1)
        self.assertIsNotNone(cli_mirror["replied_at"])
        self.assertIsNotNone(cli_mirror["unanswered_cleared_at"])
        # Mirrored replies never create false unanswered alerts for the bot.
        self.assertEqual(self._peer_by_id(bot_id)["unanswered_count"], 0)

    def _split_direct_room_into_task(self, human_id: str, bot_id: str, *, title: str = "캐시 TTL 튜닝") -> tuple[int, str, int]:
        """Seed direct:<bot>, split it, and return (task_id, task_room, anchor_id)."""
        status, anchor = self._req(
            "POST",
            "/api/messages",
            {
                "from_id": human_id,
                "to_id": bot_id,
                "room_id": f"direct:{bot_id}",
                "text": f"{title}을 별도 업무로 진행해 주세요",
                "auto_task": False,
            },
        )
        self.assertEqual(status, 201, anchor)
        anchor_id = int(anchor["id"])
        self._poll_messages(bot_id)

        status, res = self._req(
            "POST",
            "/api/tasks/split-from-room",
            {
                "source_room_id": f"direct:{bot_id}",
                "title": title,
                "context_mode": "from_message",
                "anchor_message_id": anchor_id,
                "notify_bots": True,
                "post_source_notice": True,
            },
        )
        self.assertEqual(status, 201, res)
        task_id = int(res["task"]["id"])
        self._poll_messages(bot_id)
        return task_id, f"task:{task_id}", anchor_id

    def test_rerouted_task_reply_mirrors_settled_summary_into_source_room(self) -> None:
        human_id = self._create_human("MirrorBoss")
        bot_id = self._register_bot("MirrorBot", pid=4160)
        task_id, task_room, anchor_id = self._split_direct_room_into_task(human_id, bot_id)

        # The in-flight handler still believes it lives in direct:<bot>; quoting the
        # split anchor reroutes the reply into task:N.
        reply_text = "캐시 TTL 튜닝 완료했습니다.\n\n결과: TTL 300초 적용\n추가 조치 없음."
        status, reply = self._req(
            "POST",
            "/api/messages",
            {
                "from_id": bot_id,
                "to_id": human_id,
                "room_id": f"direct:{bot_id}",
                "reply_to_id": anchor_id,
                "text": reply_text,
            },
        )
        self.assertEqual(status, 201, reply)
        self.assertEqual(reply["room_id"], task_room)

        # The full reply lives in task:N ...
        task_msgs = self._room_messages(task_room)
        self.assertIn(reply["id"], [m["id"] for m in task_msgs])
        # ... and it is NOT inserted as a raw reply in direct:<bot>.
        direct_msgs = self._room_messages(f"direct:{bot_id}")
        self.assertNotIn(reply["id"], [m["id"] for m in direct_msgs])

        mirrors = [m for m in direct_msgs if self._is_mirror_card(m)]
        self.assertEqual(len(mirrors), 1, direct_msgs)
        mirror = mirrors[0]
        self.assertEqual(mirror["room_id"], f"direct:{bot_id}")
        self.assertEqual(mirror["to_id"], human_id)
        self.assertIn(f'💬 업무 #{task_id} "캐시 TTL 튜닝"(task:{task_id})에 답변이 도착했습니다.', mirror["text"])
        self.assertIn("캐시 TTL 튜닝 완료했습니다.", mirror["text"])
        self.assertIn("결과: TTL 300초 적용", mirror["text"])
        # Compact single-line preview: no leftover blank lines from the raw reply.
        self.assertNotIn("\n\n", mirror["text"])
        # Settled mirror row: delivered + replied_at + unanswered_cleared_at, so it
        # can never re-trigger a bot loop nor raise a false unanswered alert.
        self.assertEqual(mirror["delivered"], 1)
        self.assertIsNotNone(mirror["replied_at"])
        self.assertIsNotNone(mirror["unanswered_cleared_at"])
        self.assertNotEqual(mirror["id"], reply["id"])
        self.assertEqual(self._peer_by_id(bot_id)["unanswered_count"], 0)
        # The mirror never woke the bot back up.
        self.assertEqual(self._poll_messages(bot_id), [])

    def test_direct_task_room_reply_mirrors_before_human_enters_task_room(self) -> None:
        human_id = self._create_human("GoCliBoss")
        bot_id = self._register_bot("GoCliBot", pid=4161)
        task_id, task_room, anchor_id = self._split_direct_room_into_task(human_id, bot_id)

        # The updated Go CLI now addresses `task:N` directly (no source-room reroute)
        # and quotes the split anchor while the human has not typed inside task:N yet.
        status, reply = self._req(
            "POST",
            "/send-message",
            {
                "from_id": bot_id,
                "to_id": human_id,
                "room_id": task_room,
                "reply_to_id": anchor_id,
                "text": "최종 결과: 재시도 정책 3회로 확정했습니다.",
            },
        )
        self.assertEqual(status, 200, reply)
        self.assertTrue(
            any("최종 결과: 재시도 정책 3회로 확정했습니다." in m["text"] for m in self._room_messages(task_room)),
            self._room_messages(task_room),
        )

        direct_msgs = self._room_messages(f"direct:{bot_id}")
        # Only the settled mirror card leaks into the source room, never a raw reply.
        self.assertFalse(
            any(
                "최종 결과: 재시도 정책 3회로 확정했습니다." in m["text"] and not self._is_mirror_card(m)
                for m in direct_msgs
            ),
            direct_msgs,
        )
        mirrors = [m for m in direct_msgs if self._is_mirror_card(m)]
        self.assertEqual(len(mirrors), 1, direct_msgs)
        mirror = mirrors[0]
        self.assertIn(f"(task:{task_id})", mirror["text"])
        self.assertIn("최종 결과: 재시도 정책 3회로 확정했습니다.", mirror["text"])
        self.assertEqual(mirror["delivered"], 1)
        self.assertIsNotNone(mirror["replied_at"])
        self.assertIsNotNone(mirror["unanswered_cleared_at"])
        self.assertEqual(self._peer_by_id(bot_id)["unanswered_count"], 0)

    def test_mirror_stays_silent_for_bot_to_bot_chatter_and_after_human_enters_task_room(self) -> None:
        human_id = self._create_human("QuietBoss")
        bot_id = self._register_bot("QuietMirrorBot", pid=4162)
        other_bot = self._register_bot("PartnerBot", pid=4163)
        _task_id, task_room, _anchor_id = self._split_direct_room_into_task(human_id, bot_id)

        # (a) Bot-to-bot collaboration chatter inside task:N must never leak into
        # direct:<bot> as a mirror card (target is a bot, not a human).
        status, b2b = self._req(
            "POST",
            "/send-message",
            {
                "from_id": bot_id,
                "to_id": other_bot,
                "room_id": task_room,
                "text": "B2B_INTERNAL_SYNC: 캐시 무효화 방식 맞춰보죠",
            },
        )
        self.assertEqual(status, 200, b2b)
        self.assertTrue(
            any("B2B_INTERNAL_SYNC" in m["text"] for m in self._room_messages(task_room))
        )
        direct_msgs = self._room_messages(f"direct:{bot_id}")
        self.assertFalse(any("B2B_INTERNAL_SYNC" in m["text"] for m in direct_msgs), direct_msgs)
        self.assertEqual([m for m in direct_msgs if self._is_mirror_card(m)], [], direct_msgs)

        # (b) Once the human chats directly inside task:N, bot replies stay there.
        status, followup = self._req(
            "POST",
            "/api/messages",
            {
                "from_id": human_id,
                "to_id": bot_id,
                "room_id": task_room,
                "text": "업무방에서 직접 후속 지시합니다. 5회로 조정해 주세요.",
                "auto_task": False,
            },
        )
        self.assertEqual(status, 201, followup)
        self.assertEqual(followup["room_id"], task_room)

        status, reply = self._req(
            "POST",
            "/api/messages",
            {
                "from_id": bot_id,
                "to_id": human_id,
                "room_id": task_room,
                "reply_to_id": int(followup["id"]),
                "text": "후속 지시 확인했습니다. 5회로 조정해 업무방에서만 보고드립니다.",
            },
        )
        self.assertEqual(status, 201, reply)
        self.assertEqual(reply["room_id"], task_room)
        self.assertIn(reply["id"], [m["id"] for m in self._room_messages(task_room)])

        direct_msgs = self._room_messages(f"direct:{bot_id}")
        self.assertFalse(
            any("후속 지시 확인했습니다" in m["text"] for m in direct_msgs), direct_msgs
        )
        self.assertEqual([m for m in direct_msgs if self._is_mirror_card(m)], [], direct_msgs)

    def test_newer_human_message_in_source_room_is_never_hijacked(self) -> None:
        human_id = self._create_human("Operator")
        bot_id = self._register_bot("NoHijackBot", pid=4151)

        status, anchor = self._req(
            "POST",
            "/api/messages",
            {
                "from_id": human_id,
                "to_id": bot_id,
                "room_id": f"direct:{bot_id}",
                "text": "분리할 첫 번째 대화",
                "auto_task": False,
            },
        )
        self.assertEqual(status, 201, anchor)
        self._poll_messages(bot_id)

        status, res = self._req(
            "POST",
            "/api/tasks/split-from-room",
            {
                "source_room_id": f"direct:{bot_id}",
                "title": "분리된 업무",
                "context_mode": "from_message",
                "anchor_message_id": int(anchor["id"]),
                "notify_bots": False,
                "post_source_notice": False,
            },
        )
        self.assertEqual(status, 201, res)

        # Brand-new human chat in the original room after the split.
        status, newer = self._req(
            "POST",
            "/api/messages",
            {
                "from_id": human_id,
                "to_id": bot_id,
                "room_id": f"direct:{bot_id}",
                "text": "새로운 질문입니다. 이건 원래 방에서 답해 주세요.",
                "auto_task": False,
            },
        )
        self.assertEqual(status, 201, newer)
        newer_id = int(newer["id"])
        self._poll_messages(bot_id)

        # Reply that quotes the NEW human message stays in direct:<bot>.
        status, quoted_reply = self._req(
            "POST",
            "/api/messages",
            {
                "from_id": bot_id,
                "to_id": human_id,
                "room_id": f"direct:{bot_id}",
                "reply_to_id": newer_id,
                "text": "네, 새 질문은 원래 방에서 답변드립니다.",
            },
        )
        self.assertEqual(status, 201, quoted_reply)
        self.assertEqual(quoted_reply["room_id"], f"direct:{bot_id}")

        # Reply without reply_to_id also stays put (never hijacked).
        status, plain_reply = self._req(
            "POST",
            "/api/messages",
            {
                "from_id": bot_id,
                "to_id": human_id,
                "room_id": f"direct:{bot_id}",
                "text": "추가 안내도 원래 방에 남깁니다.",
            },
        )
        self.assertEqual(status, 201, plain_reply)
        self.assertEqual(plain_reply["room_id"], f"direct:{bot_id}")

        task_id = int(res["task"]["id"])
        task_msgs = self._room_messages(f"task:{task_id}")
        self.assertNotIn(quoted_reply["id"], [m["id"] for m in task_msgs])
        self.assertNotIn(plain_reply["id"], [m["id"] for m in task_msgs])

    def _assert_concise_split_title(self, title: str, raw: str) -> None:
        self.assertTrue(title, raw)
        # Code-point safe cap (Python len() counts code points for str).
        self.assertLessEqual(len(title), 28, title)
        self.assertNotIn("\n", title)
        for filler in ("아,", "어,", "음,", "그리고", "근데"):
            self.assertFalse(title.startswith(filler), title)
        self.assertNotEqual(title, raw)
        # No mid-word truncation: every kept word must exist in the source text.
        for word in title.rstrip("…").split():
            self.assertIn(word, raw, f"{word!r} is not a whole word of the source: {title!r}")

    def test_split_title_summarizes_spoken_sentences_but_keeps_clean_titles(self) -> None:
        human_id = self._create_human()
        bot_id = self._register_bot("TitleBot", 73101)
        self._poll_messages(bot_id)

        verbose = (
            "아, 그리고 대화 목록에서 업무 대화방은 완료된 것도 계속 보이는데 "
            "완료된 거는 사용자가 목록에 안나오게 할수 있는 방법을 제공해 줘."
        )

        # (a) A clean, short explicit title is returned verbatim.
        status, res = self._req(
            "POST",
            "/api/tasks/split-from-room",
            {
                "source_room_id": f"direct:{bot_id}",
                "title": "캐시 TTL 튜닝",
                "context_mode": "none",
                "notify_bots": False,
            },
        )
        self.assertEqual(status, 201, res)
        self.assertEqual(res["task"]["title"], "캐시 TTL 튜닝")

        # (b1) A verbose spoken sentence passed directly as the title.
        status, res = self._req(
            "POST",
            "/api/tasks/split-from-room",
            {
                "source_room_id": f"direct:{bot_id}",
                "title": verbose,
                "context_mode": "none",
                "notify_bots": False,
            },
        )
        self.assertEqual(status, 201, res)
        self._assert_concise_split_title(res["task"]["title"], verbose)

        # (b2) Same sentence as the source message, title omitted -> derived.
        status, spoken = self._req(
            "POST",
            "/api/messages",
            {
                "from_id": human_id,
                "to_id": bot_id,
                "room_id": f"direct:{bot_id}",
                "text": verbose,
                "auto_task": False,
            },
        )
        self.assertEqual(status, 201, spoken)
        self._poll_messages(bot_id)
        status, res = self._req(
            "POST",
            "/api/tasks/split-from-room",
            {
                "source_room_id": f"direct:{bot_id}",
                "context_mode": "from_message",
                "anchor_message_id": int(spoken["id"]),
                "notify_bots": False,
            },
        )
        self.assertEqual(status, 201, res)
        self._assert_concise_split_title(res["task"]["title"], verbose)


if __name__ == "__main__":
    unittest.main()
