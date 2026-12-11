"""Integration and static regression tests for approval auto-cancellation and unanswered cleanup."""

from __future__ import annotations

import json
import os
import re
import socket
import sqlite3
import subprocess
import tempfile
import threading
import time
import unittest
import urllib.error
import urllib.request
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[1]
BROKER_PATH = REPO_ROOT / "broker.remote-hub.ts"
DASHBOARD_PATH = REPO_ROOT / "dashboard.html"
TOKEN = "test-approval-auto-cancel-token"


def _free_port() -> int:
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        return int(sock.getsockname()[1])


def _extract_scripts(html: str) -> list[str]:
    return [m.group(1) for m in re.finditer(r"<script\b[^>]*>([\s\S]*?)</script>", html, re.IGNORECASE)]


def _extract_js_block(html: str, start_marker: str, end_marker: str) -> str:
    start = html.index(start_marker)
    end = html.index(end_marker, start)
    return html[start:end]


class ApprovalAutoCancelBrokerTests(unittest.TestCase):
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
        headers: dict[str, str] | None = None,
    ) -> tuple[int, dict]:
        req_headers: dict[str, str] = {}
        if token is not None:
            req_headers["Authorization"] = f"Bearer {token}"
        if headers:
            req_headers.update(headers)
        data: bytes | None = None
        if body is not None:
            req_headers["Content-Type"] = "application/json"
            data = json.dumps(body).encode("utf-8")
        req = urllib.request.Request(f"{self.base}{path}", data=data, headers=req_headers, method=method)
        try:
            with urllib.request.urlopen(req, timeout=5.0) as resp:
                return resp.status, json.loads(resp.read().decode("utf-8"))
        except urllib.error.HTTPError as err:
            try:
                raw = err.read().decode("utf-8", errors="replace")
            finally:
                err.close()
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

    def _create_human(self, alias: str = "CEO") -> str:
        status, human = self._req(
            "POST",
            "/api/peers",
            {"alias": alias, "role": "human", "summary": "Human Operator"},
        )
        self.assertEqual(status, 201, human)
        return str(human["id"])

    def _create_approval(
        self,
        requester_id: str,
        *,
        title: str = "배포 승인 요청",
        summary: str = "검증 완료 후 배포 진행",
        source_room_id: str | None = None,
        source_message_id: int | None = None,
    ) -> dict:
        body: dict[str, object] = {
            "requester_id": requester_id,
            "title": title,
            "summary": summary,
        }
        if source_room_id is not None:
            body["source_room_id"] = source_room_id
        if source_message_id is not None:
            body["source_message_id"] = source_message_id
        status, payload = self._req("POST", "/api/approvals", body)
        self.assertEqual(status, 201, payload)
        return dict(payload["approval"])

    def _send_message(self, from_id: str, to_id: str, text: str, room_id: str | None = None) -> int:
        body: dict[str, object] = {
            "from_id": from_id,
            "to_id": to_id,
            "text": text,
            "auto_task": False,
        }
        if room_id:
            body["room_id"] = room_id
        status, payload = self._req("POST", "/api/messages", body)
        self.assertEqual(status, 201, payload)
        return int(payload["id"])

    def _poll_messages(self, peer_id: str) -> list[dict]:
        status, payload = self._req("POST", "/poll-messages", {"id": peer_id})
        self.assertEqual(status, 200, payload)
        return list(payload.get("messages", []))

    def _unanswered_cleared_at(self, msg_id: int) -> str | None:
        with sqlite3.connect(self.db_path) as db:
            row = db.execute("SELECT unanswered_cleared_at FROM messages WHERE id = ?", (msg_id,)).fetchone()
        self.assertIsNotNone(row, f"message {msg_id} missing")
        return row[0]

    def _start_snapshot_sse(self) -> tuple[list[dict], threading.Event, threading.Event]:
        events: list[dict] = []
        ready = threading.Event()
        stop = threading.Event()

        def listen() -> None:
            req = urllib.request.Request(
                f"{self.base}/api/stream",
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
                        if line.startswith("event:"):
                            current_event = line[len("event:") :].strip()
                            if current_event == "snapshot":
                                ready.set()
                        elif line.startswith("data:"):
                            payload_raw = line[len("data:") :].strip()
                            if current_event == "snapshot":
                                try:
                                    events.append(json.loads(payload_raw))
                                except json.JSONDecodeError:
                                    pass
                            current_event = None
            except Exception:
                pass

        thread = threading.Thread(target=listen, daemon=True)
        thread.start()
        self.assertTrue(ready.wait(3.0), "SSE /api/stream did not emit initial snapshot")
        return events, stop, ready

    def test_1_requester_cancels_via_direct_alias_clears_unanswered_and_broadcasts(self) -> None:
        human_id = self._create_human("CEO")
        bot_a = self._register_bot("CancelRequester", pid=6101)
        source_msg_id = self._send_message(human_id, bot_a, "배포 준비 상태 알려줘", room_id=f"direct:{bot_a}")
        self.assertEqual(len(self._poll_messages(bot_a)), 1)

        approval = self._create_approval(
            bot_a,
            title="프로덕션 배포",
            summary="PR #42 배포 승인 요청",
            source_room_id=f"direct:{bot_a}",
            source_message_id=source_msg_id,
        )
        relay_msg_id = int(approval["relay_message_id"])
        self.assertEqual(approval["status"], "pending")
        self.assertIsNone(self._unanswered_cleared_at(source_msg_id))
        self.assertIsNone(self._unanswered_cleared_at(relay_msg_id))

        events, stop, _ = self._start_snapshot_sse()
        try:
            # Test the explicit parameterized direct alias POST /approvals/:id/cancel
            status, payload = self._req(
                "POST",
                f"/approvals/{approval['id']}/cancel",
                {"reason": "work_superseded"},
                headers={"X-Peers-Id": bot_a},
            )
            self.assertEqual(status, 200, payload)
            self.assertTrue(payload["ok"])
            self.assertFalse(payload["already_cancelled"])
            self.assertEqual(payload["approval"]["status"], "cancelled")
            self.assertEqual(payload["approval"]["decision_note"], "work_superseded")
            self.assertEqual(payload["approval"]["decided_by"], bot_a)
            self.assertEqual(payload["cleared_unanswered"], 2)

            # Linked source_message_id and relay_message_id must both have unanswered_cleared_at populated
            self.assertIsNotNone(self._unanswered_cleared_at(source_msg_id))
            self.assertIsNotNone(self._unanswered_cleared_at(relay_msg_id))

            # Pending count must drop to 0
            list_status, listing = self._req("GET", "/api/approvals?status=pending")
            self.assertEqual(list_status, 200, listing)
            self.assertEqual(listing["pending_count"], 0)
            self.assertEqual(listing["approvals"], [])

            # SSE clients must receive updated snapshot with cancelled status & 0 pending count
            deadline = time.time() + 3.0
            matched = False
            while time.time() < deadline:
                for snap in events:
                    if snap.get("pending_approvals_count") == 0 and any(
                        a.get("id") == approval["id"] and a.get("status") == "cancelled"
                        for a in snap.get("approvals", [])
                    ):
                        matched = True
                        break
                if matched:
                    break
                time.sleep(0.05)
            self.assertTrue(matched, "SSE snapshot did not reflect cancelled approval")
        finally:
            stop.set()

        # Unknown approval ID returns 404
        not_found_status, not_found = self._req(
            "POST",
            "/approvals/999999/cancel",
            {},
            headers={"X-Peers-Id": bot_a},
        )
        self.assertEqual(not_found_status, 404, not_found)

    def test_2_repeat_cancel_is_idempotent(self) -> None:
        self._create_human("CEO")
        bot_a = self._register_bot("RepeatBot", pid=6102)
        approval = self._create_approval(bot_a, title="중복 취소 테스트")

        status1, first = self._req(
            "POST",
            f"/api/approvals/{approval['id']}/cancel",
            {"reason": "first cancel"},
            headers={"X-Peer-Id": bot_a},
        )
        self.assertEqual(status1, 200, first)
        self.assertFalse(first["already_cancelled"])
        self.assertEqual(first["approval"]["status"], "cancelled")

        status2, second = self._req(
            "POST",
            f"/approvals/{approval['id']}/cancel",
            {"reason": "second cancel"},
            headers={"X-Peers-Id": bot_a},
        )
        self.assertEqual(status2, 200, second)
        self.assertTrue(second["ok"])
        self.assertTrue(second["already_cancelled"])
        self.assertEqual(second["cleared_unanswered"], 0)
        self.assertEqual(second["approval"]["status"], "cancelled")
        self.assertEqual(second["approval"]["decision_note"], "first cancel")

    def test_3_cancel_on_already_decided_returns_409(self) -> None:
        human_id = self._create_human("CEO")
        bot_a = self._register_bot("DecidedBot", pid=6103)
        approval = self._create_approval(bot_a, title="이미 승인된 요청")

        decide_status, decided = self._req(
            "POST",
            f"/api/approvals/{approval['id']}/decide",
            {"decision": "approved", "note": "승인합니다", "decided_by": human_id},
        )
        self.assertEqual(decide_status, 200, decided)
        self.assertEqual(decided["approval"]["status"], "approved")

        cancel_status, cancel_res = self._req(
            "POST",
            f"/api/approvals/{approval['id']}/cancel",
            {"reason": "too late"},
            headers={"X-Peers-Id": bot_a},
        )
        self.assertEqual(cancel_status, 409, cancel_res)
        self.assertEqual(cancel_res["error"], "already_decided")
        self.assertEqual(cancel_res["status"], "approved")

    def test_4_unrelated_bot_and_body_spoofing_rejected_with_403(self) -> None:
        human_id = self._create_human("CEO")
        bot_a = self._register_bot("OwnerBot", pid=6104)
        bot_b = self._register_bot("IntruderBot", pid=6105)
        approval = self._create_approval(bot_a, title="권한 검증 테스트")

        # 1) Unrelated bot header + spoofed requester_id in JSON body -> 403
        st1, r1 = self._req(
            "POST",
            f"/approvals/{approval['id']}/cancel",
            {"requester_id": bot_a, "reason": "spoofed body"},
            headers={"X-Peers-Id": bot_b},
        )
        self.assertEqual(st1, 403, r1)
        self.assertEqual(r1["error"], "cancel_forbidden")

        # 2) No header + spoofed requester_id in JSON body -> 403
        st2, r2 = self._req(
            "POST",
            f"/api/approvals/{approval['id']}/cancel",
            {"requester_id": bot_a, "reason": "body only spoof"},
        )
        self.assertEqual(st2, 403, r2)
        self.assertEqual(r2["error"], "cancel_forbidden")

        # 3) Unrelated bot header + spoofed decided_by: "dashboard" / human_id -> 403
        for spoof_decided_by in ("dashboard", human_id):
            st3, r3 = self._req(
                "POST",
                f"/api/approvals/{approval['id']}/cancel",
                {"decided_by": spoof_decided_by},
                headers={"X-Peers-Id": bot_b},
            )
            self.assertEqual(st3, 403, r3)
            self.assertEqual(r3["error"], "cancel_forbidden")

        # 4) No header + decided_by set to bot_a (non-human) -> 403
        st4, r4 = self._req(
            "POST",
            f"/api/approvals/{approval['id']}/cancel",
            {"decided_by": bot_a},
        )
        self.assertEqual(st4, 403, r4)
        self.assertEqual(r4["error"], "cancel_forbidden")

        # Approval must still be pending after all forbidden attempts
        _, listing = self._req("GET", "/api/approvals?status=pending")
        self.assertEqual(listing["pending_count"], 1)
        self.assertEqual(listing["approvals"][0]["id"], approval["id"])

    def test_5_parent_host_can_cancel_child_bot_approval(self) -> None:
        self._create_human("CEO")
        host_id = self._register_host(
            "ParentHost",
            pid=6106,
            agents=[{"id": "child1", "name": "Child One", "model": "test"}],
        )
        child_id = self._create_child(host_id, "child1", "ChildBot")
        approval = self._create_approval(child_id, title="자식 봇 승인 요청")

        status, payload = self._req(
            "POST",
            f"/approvals/{approval['id']}/cancel",
            {"reason": "host_aborted_run"},
            headers={"X-Peers-Id": host_id},
        )
        self.assertEqual(status, 200, payload)
        self.assertTrue(payload["ok"])
        self.assertEqual(payload["approval"]["status"], "cancelled")
        self.assertEqual(payload["approval"]["decided_by"], host_id)
        self.assertEqual(payload["approval"]["decision_note"], "host_aborted_run")

    def test_6_human_dashboard_can_cancel_pending_approval(self) -> None:
        human_id = self._create_human("CEO")
        bot_a = self._register_bot("HumanCancelTarget", pid=6107)
        ap1 = self._create_approval(bot_a, title="대시보드 취소 테스트 1")
        ap2 = self._create_approval(bot_a, title="대시보드 취소 테스트 2")

        # Dashboard session using decided_by: "dashboard"
        st1, res1 = self._req(
            "POST",
            f"/api/approvals/{ap1['id']}/cancel",
            {"decided_by": "dashboard", "note": "더 이상 필요 없음"},
        )
        self.assertEqual(st1, 200, res1)
        self.assertEqual(res1["approval"]["status"], "cancelled")
        self.assertEqual(res1["approval"]["decided_by"], "dashboard")
        self.assertEqual(res1["approval"]["decision_note"], "더 이상 필요 없음")

        # Verified human peer ID via decided_by
        st2, res2 = self._req(
            "POST",
            f"/api/approvals/{ap2['id']}/cancel",
            {"decided_by": human_id},
        )
        self.assertEqual(st2, 200, res2)
        self.assertEqual(res2["approval"]["status"], "cancelled")
        self.assertEqual(res2["approval"]["decided_by"], human_id)
        self.assertEqual(res2["approval"]["decision_note"], "cancelled")

    def test_7_get_approvals_status_filter_cancelled_vs_pending_vs_all(self) -> None:
        self._create_human("CEO")
        bot_a = self._register_bot("FilterBot", pid=6108)
        ap_pending = self._create_approval(bot_a, title="대기 중 요청")
        ap_cancelled = self._create_approval(bot_a, title="취소될 요청")

        st_cancel, _ = self._req(
            "POST",
            f"/api/approvals/{ap_cancelled['id']}/cancel",
            {},
            headers={"X-Peers-Id": bot_a},
        )
        self.assertEqual(st_cancel, 200)

        st_c, cancelled_list = self._req("GET", "/api/approvals?status=cancelled")
        self.assertEqual(st_c, 200, cancelled_list)
        self.assertEqual([a["id"] for a in cancelled_list["approvals"]], [ap_cancelled["id"]])
        self.assertEqual(cancelled_list["approvals"][0]["status"], "cancelled")
        self.assertEqual(cancelled_list["pending_count"], 1)

        st_p, pending_list = self._req("GET", "/api/approvals?status=pending")
        self.assertEqual(st_p, 200, pending_list)
        self.assertEqual([a["id"] for a in pending_list["approvals"]], [ap_pending["id"]])

        st_a, all_list = self._req("GET", "/api/approvals?status=all")
        self.assertEqual(st_a, 200, all_list)
        self.assertEqual({a["id"] for a in all_list["approvals"]}, {ap_pending["id"], ap_cancelled["id"]})

        # Invalid status still rejected with 400
        st_bad, _ = self._req("GET", "/api/approvals?status=invalid_state")
        self.assertEqual(st_bad, 400)

    def test_8_explicit_unregister_auto_cancels_pending_approvals_and_clears_unanswered(self) -> None:
        human_id = self._create_human("CEO")
        bot_a = self._register_bot("LeavingBot", pid=6109)
        bot_b = self._register_bot("StayingBot", pid=6110)

        src_msg_id = self._send_message(human_id, bot_a, "작업 진행 확인", room_id=f"direct:{bot_a}")
        self.assertEqual(len(self._poll_messages(bot_a)), 1)
        ap_pending = self._create_approval(
            bot_a,
            title="종료 전 대기 승인",
            source_room_id=f"direct:{bot_a}",
            source_message_id=src_msg_id,
        )
        ap_approved = self._create_approval(bot_a, title="이미 승인된 건")
        ap_other = self._create_approval(bot_b, title="다른 봇의 대기 승인")

        st_dec, _ = self._req(
            "POST",
            f"/api/approvals/{ap_approved['id']}/decide",
            {"decision": "approved", "decided_by": human_id},
        )
        self.assertEqual(st_dec, 200)

        # Explicit /unregister of bot_a
        st_unreg, unreg_res = self._req("POST", "/unregister", {"id": bot_a})
        self.assertEqual(st_unreg, 200, unreg_res)

        _, cancelled_list = self._req("GET", "/api/approvals?status=cancelled")
        self.assertEqual([a["id"] for a in cancelled_list["approvals"]], [ap_pending["id"]])
        self.assertEqual(cancelled_list["approvals"][0]["decision_note"], "requester_unregistered")

        # Linked source & relay messages must have unanswered_cleared_at populated
        self.assertIsNotNone(self._unanswered_cleared_at(src_msg_id))
        self.assertIsNotNone(self._unanswered_cleared_at(int(ap_pending["relay_message_id"])))

        # Other bot's pending approval remains pending; already-approved approval stays approved
        _, pending_list = self._req("GET", "/api/approvals?status=pending")
        self.assertEqual([a["id"] for a in pending_list["approvals"]], [ap_other["id"]])

        _, all_list = self._req("GET", "/api/approvals?status=all")
        by_id = {a["id"]: a for a in all_list["approvals"]}
        self.assertEqual(by_id[ap_approved["id"]]["status"], "approved")


class ApprovalAutoCancelDashboardStaticTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.html = DASHBOARD_PATH.read_text(encoding="utf-8")

    def test_9_dashboard_cancelled_status_styling_wiring_and_security_guards(self) -> None:
        # 1) Explicit "cancelled" branch in approvalStatusInfo + runtime check via Node
        self.assertIn("if (key === 'cancelled')", self.html)
        self.assertIn("🚫 취소됨", self.html)
        self.assertIn("Cancelled", self.html)

        status_fn = _extract_js_block(
            self.html,
            "function approvalStatusInfo(",
            "let soundAlertEnabled =",
        )
        runner = (
            "const text = v => v == null ? '' : String(v);\n"
            "let lang = 'ko';\n"
            "const t = (ko, en) => lang === 'en' ? en : ko;\n"
            + status_fn
            + """
const koOut = {
  cancelled: approvalStatusInfo('cancelled'),
  CANCELLED: approvalStatusInfo('CANCELLED'),
  pending: approvalStatusInfo('pending'),
  approved: approvalStatusInfo('approved'),
  rejected: approvalStatusInfo('rejected'),
  revised: approvalStatusInfo('revised'),
};
lang = 'en';
const enOut = {
  cancelled: approvalStatusInfo('cancelled'),
};
console.log(JSON.stringify({ koOut, enOut }));
"""
        )
        proc = subprocess.run(["node", "-e", runner], capture_output=True, text=True, check=True)
        out = json.loads(proc.stdout)
        self.assertEqual(out["koOut"]["cancelled"]["key"], "cancelled")
        self.assertIn("취소됨", out["koOut"]["cancelled"]["label"])
        self.assertEqual(out["koOut"]["CANCELLED"]["key"], "cancelled")
        self.assertEqual(out["enOut"]["cancelled"]["key"], "cancelled")
        self.assertIn("Cancelled", out["enOut"]["cancelled"]["label"])
        self.assertEqual(out["koOut"]["pending"]["key"], "pending")

        # 2) Muted neutral .is-cancelled CSS styling
        self.assertIn(".kt-approval-card.is-cancelled", self.html)
        self.assertIn(".kt-approval-pill.is-cancelled", self.html)
        self.assertIn(".kt-approval-cancel", self.html)

        # 3) Cancel API wiring and action buttons restricted to pending
        self.assertIn("function submitApprovalCancel(", self.html)
        self.assertIn("'/cancel'", self.html)
        card_fn = _extract_js_block(
            self.html,
            "function renderApprovalCard(",
            "let tokenDialogRequired =",
        )
        self.assertIn("if (info.key === 'pending')", card_fn)
        self.assertIn("submitApprovalCancel(ap,card)", card_fn)
        self.assertIn("ap.decision_note", card_fn)

        popover_fn = _extract_js_block(
            self.html,
            "function renderApprovalsPopover(",
            "function renderKtmApprovalBanner(",
        )
        self.assertIn("submitApprovalCancel(ap, item)", popover_fn)

        # 4) Zero innerHTML / outerHTML / insertAdjacentHTML across dashboard.html
        for forbidden in ("innerHTML", "outerHTML", "insertAdjacentHTML"):
            self.assertNotIn(forbidden, self.html)

        # 5) All inline <script> blocks pass node --check
        scripts = _extract_scripts(self.html)
        self.assertGreater(len(scripts), 0)
        for idx, code in enumerate(scripts):
            if not code.strip():
                continue
            with tempfile.NamedTemporaryFile("w", suffix=".js", encoding="utf-8", delete=True) as fh:
                fh.write(code)
                fh.flush()
                check = subprocess.run(["node", "--check", fh.name], capture_output=True, text=True)
                self.assertEqual(check.returncode, 0, f"script[{idx}] failed node --check: {check.stderr}")


if __name__ == "__main__":
    unittest.main()
