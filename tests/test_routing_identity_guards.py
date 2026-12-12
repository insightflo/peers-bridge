from __future__ import annotations

import json
import os
import socket
import subprocess
import tempfile
import time
import unittest
import urllib.error
import urllib.request
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[1]
BROKER_PATH = REPO_ROOT / "broker.remote-hub.ts"
TOKEN = "test-routing-identity-guards-token"
LIVE_PID = os.getpid()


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


class RoutingAndIdentityGuardsTests(unittest.TestCase):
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
                "CLAUDE_PEERS_STALE_TIMEOUT_MS": "60000",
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
        self.human = self._create_peer("CEO", "human")
        self.bot_a = self._create_peer("Hunter", "bot")
        self.bot_b = self._create_peer("GrokBot", "bot")
        self.bot_c = self._create_peer("Sis", "bot")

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
            {"alias": alias, "kind": "peer", "role": role, "summary": f"{alias} peer"},
            expected=201,
        )
        return str(payload["id"])

    def _messages(self) -> list[dict]:
        _, payload = self._req("GET", "/api/messages?limit=300", expected=200)
        return payload.get("messages", [])

    def _message_by_id(self, msg_id: int) -> dict:
        return next(m for m in self._messages() if m["id"] == msg_id)

    def _pending_approvals(self) -> list[dict]:
        _, payload = self._req("GET", "/api/approvals?status=pending&limit=100", expected=200)
        return payload.get("approvals", [])

    def _canonical_peer_room(self, a: str, b: str) -> str:
        lo, hi = sorted((a, b))
        return f"peer:{lo}:{hi}"

    # ------------------------------------------------------------------
    # 1. Approval Room Preservation & Decide Identity Guards
    # ------------------------------------------------------------------

    def test_approval_preserves_explicit_task_and_group_rooms_and_decision_reply_stays_in_room(self) -> None:
        _, task_ap = self._req(
            "POST",
            "/api/approvals",
            {
                "requester_id": self.bot_a,
                "title": "태스크 3 배포 승인",
                "summary": "task:3 방 안에서 요청",
                "source_room_id": "task:3",
            },
            expected=201,
        )
        ap1 = task_ap["approval"]
        relay1 = self._message_by_id(ap1["relay_message_id"])
        self.assertEqual(relay1["room_id"], "task:3")

        _, dec1 = self._req(
            "POST",
            f"/api/approvals/{ap1['id']}/decide",
            {"decision": "approved", "note": "바로 배포하세요", "decided_by": self.human},
            expected=200,
        )
        reply1 = self._message_by_id(dec1["message_id"])
        self.assertEqual(reply1["room_id"], "task:3")
        self.assertEqual(reply1["reply_to_id"], ap1["relay_message_id"])
        self.assertEqual(reply1["text"], f"✅ [승인 완료 #{ap1['id']}] 태스크 3 배포 승인\n바로 배포하세요")

        _, grp_ap = self._req(
            "POST",
            "/api/approvals",
            {
                "requester_id": self.bot_b,
                "title": "그룹방 공지 승인",
                "summary": "grp:shipmas 방에서 요청",
                "source_room_id": "grp:shipmas",
            },
            expected=201,
        )
        ap2 = grp_ap["approval"]
        relay2 = self._message_by_id(ap2["relay_message_id"])
        self.assertEqual(relay2["room_id"], "grp:shipmas")

        _, dec2 = self._req(
            "POST",
            f"/api/approvals/{ap2['id']}/decide",
            {"decision": "rejected", "note": "보류합니다", "decided_by": self.human},
            expected=200,
        )
        reply2 = self._message_by_id(dec2["message_id"])
        self.assertEqual(reply2["room_id"], "grp:shipmas")
        self.assertEqual(reply2["reply_to_id"], ap2["relay_message_id"])

        _, all_ap = self._req(
            "POST",
            "/api/approvals",
            {
                "requester_id": self.bot_a,
                "title": "전체방 승인",
                "summary": "all 방에서 요청",
                "source_room_id": "all",
            },
            expected=201,
        )
        relay3 = self._message_by_id(all_ap["approval"]["relay_message_id"])
        self.assertEqual(relay3["room_id"], "all")

    def test_approval_from_peer_room_infers_recent_active_task_or_group_room_and_falls_back_to_direct(self) -> None:
        peer_ab = self._canonical_peer_room(self.bot_a, self.bot_b)

        # No recent task:/grp: activity -> falls back to direct:<requester>
        _, fallback_ap = self._req(
            "POST",
            "/api/approvals",
            {
                "requester_id": self.bot_a,
                "title": "폴백 승인",
                "summary": "최근 토픽/그룹방 없음",
                "source_room_id": peer_ab,
            },
            expected=201,
        )
        fb_relay = self._message_by_id(fallback_ap["approval"]["relay_message_id"])
        self.assertEqual(fb_relay["room_id"], f"direct:{self.bot_a}")

        # Human sends a message to bot_a in task:7 -> peer:-sourced approval relays to task:7
        self._req(
            "POST",
            "/api/messages",
            {
                "from_id": self.human,
                "to_id": self.bot_a,
                "room_id": "task:7",
                "text": "task:7 진행 상황 보고해줘",
                "auto_task": False,
            },
            expected=201,
        )
        _, task_inferred = self._req(
            "POST",
            "/api/approvals",
            {
                "requester_id": self.bot_a,
                "title": "토픽방 추론 승인",
                "summary": "peer 방에서 올라온 승인",
                "source_room_id": peer_ab,
            },
            expected=201,
        )
        ap_t = task_inferred["approval"]
        self.assertEqual(ap_t["source_room_id"], peer_ab)
        self.assertEqual(self._message_by_id(ap_t["relay_message_id"])["room_id"], "task:7")

        _, dec_t = self._req(
            "POST",
            f"/api/approvals/{ap_t['id']}/decide",
            {"decision": "approved", "decided_by": self.human},
            expected=200,
        )
        self.assertEqual(self._message_by_id(dec_t["message_id"])["room_id"], "task:7")

        # Newer group-room activity with bot_a -> relays to grp:ops
        self._req(
            "POST",
            "/api/messages",
            {
                "from_id": self.human,
                "to_id": self.bot_a,
                "room_id": "grp:ops",
                "text": "grp:ops 에서 이어서 작업하자",
                "auto_task": False,
            },
            expected=201,
        )
        _, grp_inferred = self._req(
            "POST",
            "/api/approvals",
            {
                "requester_id": self.bot_a,
                "title": "그룹방 추론 승인",
                "summary": "source_room_id 미지정",
            },
            expected=201,
        )
        ap_g = grp_inferred["approval"]
        self.assertEqual(self._message_by_id(ap_g["relay_message_id"])["room_id"], "grp:ops")

    def test_decide_rejects_anonymous_request_and_accepts_human_header_or_dashboard(self) -> None:
        _, created = self._req(
            "POST",
            "/api/approvals",
            {"requester_id": self.bot_a, "title": "익명 결정 차단", "summary": "검증"},
            expected=201,
        )
        ap_id = created["approval"]["id"]

        # Completely anonymous request (no decided_by and no human headers) -> 403 human_only
        _, anon = self._req(
            "POST",
            f"/api/approvals/{ap_id}/decide",
            {"decision": "approved"},
            expected=403,
        )
        self.assertEqual(anon["error"], "human_only")

        # Blank decided_by without headers -> 403 human_only
        _, blank = self._req(
            "POST",
            f"/api/approvals/{ap_id}/decide",
            {"decision": "approved", "decided_by": "   "},
            expected=403,
        )
        self.assertEqual(blank["error"], "human_only")

        # Human identity via X-Peers-Id header (even without body decided_by) -> 200 OK
        _, hdr_ok = self._req(
            "POST",
            f"/api/approvals/{ap_id}/decide",
            {"decision": "approved", "note": "헤더 인증 완료"},
            headers={"X-Peers-Id": self.human},
            expected=200,
        )
        self.assertEqual(hdr_ok["approval"]["status"], "approved")
        self.assertEqual(hdr_ok["approval"]["decided_by"], self.human)

        # Dashboard decider still allowed
        _, created2 = self._req(
            "POST",
            "/api/approvals",
            {"requester_id": self.bot_a, "title": "대시보드 승인", "summary": "검증"},
            expected=201,
        )
        _, dash_ok = self._req(
            "POST",
            f"/api/approvals/{created2['approval']['id']}/decide",
            {"decision": "approved", "decided_by": "dashboard"},
            expected=200,
        )
        self.assertEqual(dash_ok["approval"]["status"], "approved")
        self.assertEqual(dash_ok["approval"]["decided_by"], "dashboard")

    # ------------------------------------------------------------------
    # 2. Approval False-Positive & Recent-Room Dedupe Fixes
    # ------------------------------------------------------------------

    def test_recent_human_message_in_task_or_grp_room_dedupes_peer_auto_escalation(self) -> None:
        # Bot A just replied to CEO in task:3 -> subsequent peer: message must NOT auto-create approval
        self._req(
            "POST",
            "/send-message",
            {
                "from_id": self.bot_a,
                "to_id": self.human,
                "room_id": "task:3",
                "text": "대표님, task:3 확인 부탁드립니다.",
            },
            expected=200,
        )
        self._req(
            "POST",
            "/send-message",
            {
                "from_id": self.bot_a,
                "to_id": self.bot_b,
                "room_id": self._canonical_peer_room(self.bot_a, self.bot_b),
                "text": "지금 대표님 확인 중이야.",
            },
            expected=200,
        )
        self.assertEqual(len(self._pending_approvals()), 0)

        # Bot B just replied to CEO in grp:shipmas -> subsequent peer: message must NOT auto-create approval
        self._req(
            "POST",
            "/send-message",
            {
                "from_id": self.bot_b,
                "to_id": self.human,
                "room_id": "grp:shipmas",
                "text": "대표님, 그룹방에 내용 올렸습니다.",
            },
            expected=200,
        )
        self._req(
            "POST",
            "/send-message",
            {
                "from_id": self.bot_b,
                "to_id": self.bot_c,
                "room_id": self._canonical_peer_room(self.bot_b, self.bot_c),
                "text": "대표님 승인 대기 중이야.",
            },
            expected=200,
        )
        self.assertEqual(len(self._pending_approvals()), 0)

        # Control: Bot C has NOT sent any recent human message -> auto-escalation STILL fires
        self._req(
            "POST",
            "/send-message",
            {
                "from_id": self.bot_c,
                "to_id": self.bot_a,
                "room_id": self._canonical_peer_room(self.bot_c, self.bot_a),
                "text": "파일 검토 완료했고 지금은 대표님 승인 대기 중이야.",
            },
            expected=200,
        )
        pending = self._pending_approvals()
        self.assertEqual(len(pending), 1)
        self.assertEqual(pending[0]["requester_id"], self.bot_c)

    def test_completed_honorific_and_conditional_bot_instructions_do_not_trigger_approval(self) -> None:
        peer_ab = self._canonical_peer_room(self.bot_a, self.bot_b)
        false_positive_phrases = [
            # Completed honorific/past forms
            "대표님이 직접 승인하셨으니 바로 진행할게.",
            "대표님이 이미 승인했어, 대표님 확인 후 바로 올릴게.",
            "대표님이 승인 주셨어. 공개 등록 시작할게.",
            "대표님이 확인하셨으니 배포해도 돼.",
            "CEO가 확인했어, 다음 단계로 넘어갈게.",
            # Conditional bot-to-bot instructions (non-explicit)
            "추가 이슈가 있으면 대표님 확인 후 올립니다.",
            "권한 문제가 발생하면 대표님 확인 후 진행합니다.",
            "예외 경우에는 대표님 승인 후 반영하겠습니다.",
            "차단에 걸리면 대표님 확인 후 처리할게.",
            "막히면 대표님 확인 요청할게요.",
            "추가 비용 요구 시 대표님 승인 후 진행합니다.",
            "특이사항이 나오면 대표님 확인 후 올릴게.",
            "필요 시 대표님 확인 후 진행합니다.",
            "문제가 없으면 바로 진행하고 있으면 대표님 확인 후 올립니다.",
        ]
        for idx, text in enumerate(false_positive_phrases):
            self._req(
                "POST",
                "/send-message",
                {
                    "from_id": self.bot_a,
                    "to_id": self.bot_b,
                    "room_id": peer_ab,
                    "text": f"({idx}) {text}",
                },
                expected=200,
            )
        self.assertEqual(len(self._pending_approvals()), 0)

        # Genuine waiting clause with generic "파일 확인했고" must STILL trigger
        self._req(
            "POST",
            "/send-message",
            {
                "from_id": self.bot_a,
                "to_id": self.bot_b,
                "room_id": peer_ab,
                "text": "파일 확인했고 지금은 대표님 승인 대기 중이야.",
            },
            expected=200,
        )
        self.assertEqual(len(self._pending_approvals()), 1)

        # Explicit [승인요청] STILL triggers even with conditional phrasing (in another peer room to avoid 5-min dedupe)
        peer_bc = self._canonical_peer_room(self.bot_b, self.bot_c)
        self._req(
            "POST",
            "/send-message",
            {
                "from_id": self.bot_b,
                "to_id": self.bot_c,
                "room_id": peer_bc,
                "text": "[승인요청] 이슈가 있으면 대표님 확인 후 올립니다.",
            },
            expected=200,
        )
        self.assertEqual(len(self._pending_approvals()), 2)

    # ------------------------------------------------------------------
    # 3. peer: Room Participant Guard
    # ------------------------------------------------------------------

    def test_peer_room_rejects_unrelated_bot_on_send_message_and_api_messages(self) -> None:
        peer_ab = self._canonical_peer_room(self.bot_a, self.bot_b)

        # Legitimate participant bot_a -> bot_b succeeds with exact non-proactive shape
        _, ok_send = self._req(
            "POST",
            "/send-message",
            {
                "from_id": self.bot_a,
                "to_id": self.bot_b,
                "room_id": peer_ab,
                "text": "헌터-그록 정상 대화",
            },
            expected=200,
        )
        self.assertEqual(ok_send, {"ok": True, "to_id": self.bot_b, "to_alias": "GrokBot"})
        legit_msg = next(m for m in self._messages() if m["text"] == "헌터-그록 정상 대화")

        # Unrelated bot_c (Sis) trying to inject into peer:<bot_a>:<bot_b> via /send-message -> 400
        _, err1 = self._req(
            "POST",
            "/send-message",
            {
                "from_id": self.bot_c,
                "to_id": self.bot_b,
                "room_id": peer_ab,
                "text": "시스 무단 침입 #2327",
            },
            expected=400,
        )
        self.assertFalse(err1["ok"])
        self.assertEqual(err1["error"], "sender_not_in_peer_room")

        # Unrelated bot_c trying to inject via inherited reply_to_id -> 400
        _, err_reply = self._req(
            "POST",
            "/send-message",
            {
                "from_id": self.bot_c,
                "to_id": self.bot_b,
                "reply_to_id": legit_msg["id"],
                "text": "reply_to 경유 무단 침입",
            },
            expected=400,
        )
        self.assertFalse(err_reply["ok"])
        self.assertEqual(err_reply["error"], "sender_not_in_peer_room")

        # Unrelated bot_c via POST /api/messages (single to_id) -> 400
        _, err2 = self._req(
            "POST",
            "/api/messages",
            {
                "from_id": self.bot_c,
                "to_id": self.bot_b,
                "room_id": peer_ab,
                "text": "API 단건 무단 침입",
            },
            expected=400,
        )
        self.assertFalse(err2["ok"])
        self.assertEqual(err2["error"], "sender_not_in_peer_room")

        # Unrelated bot_c via POST /api/messages (batch to_ids) -> 400
        _, err3 = self._req(
            "POST",
            "/api/messages",
            {
                "from_id": self.bot_c,
                "to_ids": [self.bot_a, self.bot_b],
                "room_id": peer_ab,
                "text": "API 배치 무단 침입",
            },
            expected=400,
        )
        self.assertFalse(err3["ok"])
        self.assertEqual(err3["error"], "sender_not_in_peer_room")

        # Verify none of the rejected messages were inserted
        peer_room_texts = [m["text"] for m in self._messages() if m["room_id"] == peer_ab]
        self.assertEqual(peer_room_texts, ["헌터-그록 정상 대화"])

        # Human observer and dashboard observer are STILL allowed in peer: rooms
        self._req(
            "POST",
            "/send-message",
            {
                "from_id": self.human,
                "to_id": self.bot_a,
                "room_id": peer_ab,
                "text": "대표님 관전 메시지",
            },
            expected=200,
        )
        self._req(
            "POST",
            "/api/messages",
            {
                "to_id": self.bot_b,
                "room_id": peer_ab,
                "text": "대시보드 시스템 공지",
            },
            expected=201,
        )

    def test_peer_room_allows_openbot_host_and_child_participants(self) -> None:
        _, host_reg = self._req(
            "POST",
            "/register",
            {
                "pid": LIVE_PID,
                "parent_pid": 1,
                "logical_name": "HostMac",
                "cwd": "/host/mac",
                "git_root": None,
                "tty": None,
                "summary": "OpenBot host",
                "kind": "openbot-host",
                "agents": [{"id": "rep", "name": "RepBot"}],
            },
            expected=200,
        )
        host_id = host_reg["id"]
        _, child_reg = self._req(
            "POST",
            "/api/peers",
            {
                "alias": "RepBot",
                "kind": "openbot",
                "host_id": host_id,
                "agent_id": "rep",
                "summary": "child agent",
            },
            expected=201,
        )
        child_id = child_reg["id"]

        # Host posting into peer:<child>:<bot_b> is allowed
        child_room = self._canonical_peer_room(child_id, self.bot_b)
        self._req(
            "POST",
            "/send-message",
            {
                "from_id": host_id,
                "to_id": self.bot_b,
                "room_id": child_room,
                "text": "호스트 대리 발신",
            },
            expected=200,
        )

        # Child posting into peer:<host>:<bot_b> is allowed
        host_room = self._canonical_peer_room(host_id, self.bot_b)
        self._req(
            "POST",
            "/send-message",
            {
                "from_id": child_id,
                "to_id": self.bot_b,
                "room_id": host_room,
                "text": "자식 에이전트 발신",
            },
            expected=200,
        )

        # Unrelated bot_c posting into child_room is STILL rejected with 400
        _, rejected = self._req(
            "POST",
            "/send-message",
            {
                "from_id": self.bot_c,
                "to_id": self.bot_b,
                "room_id": child_room,
                "text": "무관한 봇 침입",
            },
            expected=400,
        )
        self.assertEqual(rejected["error"], "sender_not_in_peer_room")

    # ------------------------------------------------------------------
    # 4. Task latest_message_id Room-Match Guard
    # ------------------------------------------------------------------

    def test_topic_room_task_latest_message_id_immune_to_unrelated_group_and_direct_replies(self) -> None:
        _, created = self._req(
            "POST",
            "/api/tasks",
            {
                "title": "태스크 3 전용 작업",
                "description": "전용 토픽방에서 진행",
                "assignees": [self.bot_a],
                "dispatch": True,
                "from_id": self.human,
            },
            expected=201,
        )
        task = created["task"]
        tid = task["id"]
        topic_room = f"task:{tid}"
        orig_latest_id = task["latest_message_id"]
        self.assertEqual(task["room_id"], topic_room)
        self.assertIsNotNone(orig_latest_id)

        # Unrelated reply in grp:hackathon-merry-shipmas-2026 via /send-message must NOT overwrite task:<tid>
        self._req(
            "POST",
            "/send-message",
            {
                "from_id": self.bot_a,
                "to_id": self.human,
                "room_id": "grp:hackathon-merry-shipmas-2026",
                "text": "해커톤 그룹방 잡담 메시지 #2429",
            },
            expected=200,
        )
        # Unrelated reply in grp: via POST /api/messages must NOT overwrite task:<tid>
        self._req(
            "POST",
            "/api/messages",
            {
                "from_id": self.bot_a,
                "to_id": self.human,
                "room_id": "grp:hackathon-merry-shipmas-2026",
                "text": "해커톤 API 잡담 메시지",
            },
            expected=201,
        )
        # Unrelated 1:1 DM reply in direct:<bot_a> must NOT overwrite active topic-room task:<tid>
        self._req(
            "POST",
            "/send-message",
            {
                "from_id": self.bot_a,
                "to_id": self.human,
                "room_id": f"direct:{self.bot_a}",
                "text": "일반 1:1 DM 보고",
            },
            expected=200,
        )

        _, listed = self._req("GET", "/api/tasks", expected=200)
        t_now = next(t for t in listed["tasks"] if t["id"] == tid)
        self.assertEqual(t_now["latest_message_id"], orig_latest_id)
        self.assertNotEqual(t_now["status"], "review")
        self.assertNotIn("해커톤", t_now["latest_update"])
        self.assertNotIn("일반 1:1 DM", t_now["latest_update"])

        # Reply INSIDE task:<tid> DOES advance latest_message_id and status
        self._req(
            "POST",
            "/send-message",
            {
                "from_id": self.bot_a,
                "to_id": self.human,
                "room_id": topic_room,
                "text": "태스크 3 완료 보고드립니다.",
            },
            expected=200,
        )
        topic_reply = next(m for m in self._messages() if m["text"] == "태스크 3 완료 보고드립니다.")
        _, listed2 = self._req("GET", "/api/tasks", expected=200)
        t_after = next(t for t in listed2["tasks"] if t["id"] == tid)
        self.assertEqual(t_after["latest_message_id"], topic_reply["id"])
        # A bot reply never completes a task on its own: it stays in_progress
        self.assertEqual(t_after["status"], "in_progress")
        self.assertIsNone(t_after["completed_at"])
        # Explicit human PATCH still owns the review/done transition
        _, p_review = self._req("PATCH", f"/api/tasks/{tid}", {"status": "review"}, expected=200)
        self.assertEqual(p_review["status"], "review")
        _, p_done = self._req("PATCH", f"/api/tasks/{tid}", {"status": "done"}, expected=200)
        self.assertEqual(p_done["status"], "done")

    def test_topic_room_task_updates_when_reply_to_id_belongs_to_topic_room(self) -> None:
        _, created = self._req(
            "POST",
            "/api/tasks",
            {
                "title": "reply_to_id 매칭 테스트",
                "assignees": [self.bot_b],
                "dispatch": True,
                "from_id": self.human,
            },
            expected=201,
        )
        tid = created["task"]["id"]
        dispatch_msg_id = created["dispatched"][0]

        # Reply via POST /api/messages without room_id, but reply_to_id belongs to task:<tid>
        _, sent = self._req(
            "POST",
            "/api/messages",
            {
                "from_id": self.bot_b,
                "to_id": self.human,
                "reply_to_id": dispatch_msg_id,
                "text": "reply_to 경유 완료 보고",
            },
            expected=201,
        )
        _, listed = self._req("GET", "/api/tasks", expected=200)
        t_after = next(t for t in listed["tasks"] if t["id"] == tid)
        self.assertEqual(t_after["latest_message_id"], sent["id"])
        # Human-owned completion: the reply records the update but never flips status
        self.assertEqual(t_after["status"], "in_progress")
        self.assertIsNone(t_after["completed_at"])
        self.assertIn("reply_to 경유 완료 보고", t_after["latest_update"])

    def test_legacy_non_topic_task_matching_preserved_alongside_topic_task(self) -> None:
        # Active dedicated topic task for bot_a
        _, topic_created = self._req(
            "POST",
            "/api/tasks",
            {
                "title": "전용 토픽 태스크",
                "assignees": [self.bot_a],
                "dispatch": True,
                "from_id": self.human,
            },
            expected=201,
        )
        topic_tid = topic_created["task"]["id"]
        topic_latest = topic_created["task"]["latest_message_id"]

        # Legacy group task for bot_a
        _, grp_created = self._req(
            "POST",
            "/api/tasks",
            {
                "title": "기존 그룹 태스크",
                "assignees": [self.bot_a],
                "room_id": "grp:legacy-ops",
                "status": "in_progress",
            },
            expected=201,
        )
        grp_tid = grp_created["task"]["id"]

        # Bot replies in grp:legacy-ops -> advances grp_tid ONLY, leaves topic_tid untouched
        self._req(
            "POST",
            "/send-message",
            {
                "from_id": self.bot_a,
                "to_id": self.human,
                "room_id": "grp:legacy-ops",
                "text": "기존 그룹 태스크 완료",
            },
            expected=200,
        )
        grp_reply = next(m for m in self._messages() if m["text"] == "기존 그룹 태스크 완료")
        _, listed = self._req("GET", "/api/tasks", expected=200)
        by_id = {t["id"]: t for t in listed["tasks"]}
        self.assertEqual(by_id[grp_tid]["latest_message_id"], grp_reply["id"])
        self.assertEqual(by_id[grp_tid]["status"], "in_progress")
        self.assertEqual(by_id[topic_tid]["latest_message_id"], topic_latest)
        self.assertNotEqual(by_id[topic_tid]["status"], "review")


if __name__ == "__main__":
    unittest.main()
