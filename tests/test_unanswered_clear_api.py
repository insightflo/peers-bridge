"""Live broker tests for permanent unanswered clearing API and approval decision auto-clear."""

from __future__ import annotations

import json
import os
import socket
import sqlite3
import subprocess
import threading
import tempfile
import time
import unittest
import urllib.error
import urllib.request
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[1]
BROKER_PATH = REPO_ROOT / "broker.remote-hub.ts"
TOKEN = "test-unanswered-clear-api-token"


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


class LiveBrokerUnansweredClearApiTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name).resolve()
        self.port = _free_port()
        self.base = f"http://127.0.0.1:{self.port}"
        self._start_broker()
        try:
            _wait_for(self._health_ok, timeout=8.0, description="broker health")
        except Exception:
            self._stop_broker()
            raise
        self.human_id = self._create_peer("ClearHuman", "human")
        self.bot_id = self._create_peer("ClearBot", "bot")

    def _start_broker(self) -> None:
        env = os.environ.copy()
        env.update(
            {
                "CLAUDE_PEERS_PORT": str(self.port),
                "CLAUDE_PEERS_HOST": "127.0.0.1",
                "CLAUDE_PEERS_DB": str(self.root / "peers.db"),
                "CLAUDE_PEERS_HUB_TOKEN": TOKEN,
                "PEERS_UNANSWERED_THRESHOLD_MS": "100",
            }
        )
        self.broker = subprocess.Popen(
            ["bun", str(BROKER_PATH)],
            cwd=REPO_ROOT,
            env=env,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )

    def tearDown(self) -> None:
        self._stop_broker()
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

    def _request(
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
        data = None
        if body is not None:
            headers["Content-Type"] = "application/json"
            data = json.dumps(body).encode("utf-8")
        req = urllib.request.Request(f"{self.base}{path}", data=data, headers=headers, method=method)
        try:
            with urllib.request.urlopen(req, timeout=5) as resp:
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

    def _create_peer(self, alias: str, role: str) -> str:
        status, payload = self._request(
            "POST",
            "/api/peers",
            {"alias": alias, "kind": "peer", "role": role, "summary": f"{alias} test peer"},
        )
        self.assertEqual(status, 201, payload)
        return str(payload["id"])

    def _send(self, from_id: str, to_id: str, text: str, **extra) -> int:
        body = {"from_id": from_id, "to_id": to_id, "text": text, "auto_task": False}
        body.update(extra)
        status, payload = self._request("POST", "/api/messages", body)
        self.assertEqual(status, 201, payload)
        return int(payload["id"])

    def _deliver_all(self, peer_id: str) -> list[int]:
        status, poll = self._request("POST", "/poll-messages", {"id": peer_id, "mark_delivered": True})
        self.assertEqual(status, 200, poll)
        return [int(m.get("id") or 0) for m in poll.get("messages", [])]

    def _message(self, msg_id: int) -> dict:
        status, payload = self._request("GET", "/api/messages?limit=200")
        self.assertEqual(status, 200, payload)
        for message in payload.get("messages", []):
            if int(message.get("id") or 0) == msg_id:
                return message
        self.fail(f"message {msg_id} not found in /api/messages")

    def _peer_stats(self) -> dict[str, dict]:
        status, payload = self._request("GET", "/api/peers")
        self.assertEqual(status, 200, payload)
        return {str(peer.get("id")): peer for peer in payload.get("peers", [])}

    def test_clear_by_ids_drops_unanswered_and_keeps_replied_at_honest(self) -> None:
        m1 = self._send(self.human_id, self.bot_id, "first unanswered")
        m2 = self._send(self.human_id, self.bot_id, "second unanswered")
        delivered = self._deliver_all(self.bot_id)
        self.assertIn(m1, delivered)
        self.assertIn(m2, delivered)

        time.sleep(0.17)
        stats = self._peer_stats()
        self.assertEqual(stats[self.bot_id].get("unanswered_count"), 2)
        self.assertIsNone(self._message(m1).get("replied_at"))
        self.assertIsNone(self._message(m1).get("unanswered_cleared_at"))

        status, res = self._request("POST", "/api/messages/clear-unanswered", {"ids": [m1]})
        self.assertEqual(status, 200, res)
        self.assertTrue(res.get("ok"), res)
        self.assertEqual(res.get("cleared"), 1)
        cleared_at = res.get("cleared_at")
        self.assertIsInstance(cleared_at, str)
        self.assertTrue(cleared_at)

        stats = self._peer_stats()
        self.assertEqual(stats[self.bot_id].get("unanswered_count"), 1)
        msg1 = self._message(m1)
        self.assertEqual(msg1.get("unanswered_cleared_at"), cleared_at)
        self.assertIsNone(msg1.get("replied_at"))
        msg2 = self._message(m2)
        self.assertIsNone(msg2.get("unanswered_cleared_at"))
        self.assertIsNone(msg2.get("replied_at"))

        # Idempotency: clearing an already-cleared message is a no-op and preserves timestamp.
        status, again = self._request("POST", "/api/messages/clear-unanswered", {"ids": [m1]})
        self.assertEqual(status, 200, again)
        self.assertEqual(again.get("cleared"), 0)
        self.assertEqual(self._message(m1).get("unanswered_cleared_at"), cleared_at)
        self.assertIsNone(self._message(m1).get("replied_at"))

        # Bot replies to m2: clearing m2 afterwards must never overwrite replied_at or mark cleared.
        status, reply = self._request(
            "POST",
            "/send-message",
            {"from_id": self.bot_id, "to_id": self.human_id, "text": "actual answer", "reply_to_id": m2},
        )
        self.assertEqual(status, 200, reply)
        replied_at_before = self._message(m2).get("replied_at")
        self.assertTrue(replied_at_before)

        status, clear_replied = self._request("POST", "/api/messages/clear-unanswered", {"ids": [m2]})
        self.assertEqual(status, 200, clear_replied)
        self.assertEqual(clear_replied.get("cleared"), 0)
        msg2_after = self._message(m2)
        self.assertEqual(msg2_after.get("replied_at"), replied_at_before)
        self.assertIsNone(msg2_after.get("unanswered_cleared_at"))

    def test_clear_by_peer_id_and_non_api_alias(self) -> None:
        other_bot = self._create_peer("ClearOtherBot", "bot")
        m_a1 = self._send(self.human_id, self.bot_id, "direct for bot a")
        m_a2 = self._send(self.human_id, self.bot_id, "group for bot a", room_id="grp:ops")
        m_b1 = self._send(self.human_id, other_bot, "direct for bot b")
        self._deliver_all(self.bot_id)
        self._deliver_all(other_bot)

        time.sleep(0.17)
        stats = self._peer_stats()
        self.assertEqual(stats[self.bot_id].get("unanswered_count"), 2)
        self.assertEqual(stats[other_bot].get("unanswered_count"), 1)

        status, res_a = self._request("POST", "/api/messages/clear-unanswered", {"peer_id": self.bot_id})
        self.assertEqual(status, 200, res_a)
        self.assertTrue(res_a.get("ok"), res_a)
        self.assertEqual(res_a.get("cleared"), 2)
        self.assertTrue(res_a.get("cleared_at"))

        stats = self._peer_stats()
        self.assertEqual(stats[self.bot_id].get("unanswered_count"), 0)
        self.assertIsNone(stats[self.bot_id].get("oldest_unanswered_at"))
        self.assertEqual(stats[other_bot].get("unanswered_count"), 1)
        for mid in (m_a1, m_a2):
            row = self._message(mid)
            self.assertEqual(row.get("unanswered_cleared_at"), res_a.get("cleared_at"))
            self.assertIsNone(row.get("replied_at"))

        # Non-/api alias route bypassing Cloudflare Access /api/*
        status, res_b = self._request("POST", "/messages/clear-unanswered", {"peer_id": other_bot})
        self.assertEqual(status, 200, res_b)
        self.assertTrue(res_b.get("ok"), res_b)
        self.assertEqual(res_b.get("cleared"), 1)
        self.assertTrue(res_b.get("cleared_at"))

        stats = self._peer_stats()
        self.assertEqual(stats[other_bot].get("unanswered_count"), 0)
        self.assertIsNone(stats[other_bot].get("oldest_unanswered_at"))
        row_b = self._message(m_b1)
        self.assertEqual(row_b.get("unanswered_cleared_at"), res_b.get("cleared_at"))
        self.assertIsNone(row_b.get("replied_at"))

    def test_clear_by_room_id_direct_group_topic_and_all(self) -> None:
        other_bot = self._create_peer("ClearRoomOtherBot", "bot")
        direct_explicit = self._send(self.human_id, self.bot_id, "explicit direct", room_id=f"direct:{self.bot_id}")
        direct_legacy = self._send(self.human_id, self.bot_id, "legacy null-room direct")
        group_msg = self._send(self.human_id, self.bot_id, "group msg", room_id="grp:alpha")
        topic_msg = self._send(self.human_id, self.bot_id, "topic msg", room_id="topic:release")
        other_legacy = self._send(self.human_id, other_bot, "other bot legacy direct")

        self._deliver_all(self.bot_id)
        self._deliver_all(other_bot)
        time.sleep(0.17)

        stats = self._peer_stats()
        self.assertEqual(stats[self.bot_id].get("unanswered_count"), 4)
        self.assertEqual(stats[other_bot].get("unanswered_count"), 1)

        # direct:<peerId> clears both explicit direct:<peerId> and legacy NULL/empty room_id direct rows,
        # without touching group/topic rooms or other bots.
        status, res_direct = self._request(
            "POST",
            "/api/messages/clear-unanswered",
            {"room_id": f"direct:{self.bot_id}"},
        )
        self.assertEqual(status, 200, res_direct)
        self.assertEqual(res_direct.get("cleared"), 2)
        for mid in (direct_explicit, direct_legacy):
            msg = self._message(mid)
            self.assertTrue(msg.get("unanswered_cleared_at"))
            self.assertIsNone(msg.get("replied_at"))
        for mid in (group_msg, topic_msg, other_legacy):
            self.assertIsNone(self._message(mid).get("unanswered_cleared_at"))

        stats = self._peer_stats()
        self.assertEqual(stats[self.bot_id].get("unanswered_count"), 2)
        self.assertEqual(stats[other_bot].get("unanswered_count"), 1)

        # Topic room exact match
        status, res_topic = self._request(
            "POST",
            "/api/messages/clear-unanswered",
            {"room_id": "topic:release"},
        )
        self.assertEqual(status, 200, res_topic)
        self.assertEqual(res_topic.get("cleared"), 1)
        self.assertTrue(self._message(topic_msg).get("unanswered_cleared_at"))
        self.assertIsNone(self._message(topic_msg).get("replied_at"))
        self.assertIsNone(self._message(group_msg).get("unanswered_cleared_at"))
        self.assertEqual(self._peer_stats()[self.bot_id].get("unanswered_count"), 1)

        # Group room via non-/api alias
        status, res_grp = self._request(
            "POST",
            "/messages/clear-unanswered",
            {"room_id": "grp:alpha"},
        )
        self.assertEqual(status, 200, res_grp)
        self.assertEqual(res_grp.get("cleared"), 1)
        self.assertEqual(self._peer_stats()[self.bot_id].get("unanswered_count"), 0)
        self.assertEqual(self._peer_stats()[other_bot].get("unanswered_count"), 1)

        # Clear remaining via all=true
        status, res_all = self._request("POST", "/api/messages/clear-unanswered", {"all": True})
        self.assertEqual(status, 200, res_all)
        self.assertEqual(res_all.get("cleared"), 1)
        self.assertEqual(self._peer_stats()[other_bot].get("unanswered_count"), 0)
        self.assertTrue(self._message(other_legacy).get("unanswered_cleared_at"))
        self.assertIsNone(self._message(other_legacy).get("replied_at"))

    def test_auth_401_and_scope_validation_400(self) -> None:
        for route in ("/api/messages/clear-unanswered", "/messages/clear-unanswered"):
            status, payload = self._request("POST", route, {"all": True}, token=None)
            self.assertEqual(status, 401, (route, payload))
            self.assertEqual(payload.get("error"), "unauthorized")

            status, payload = self._request("POST", route, {"all": True}, token="wrong-token")
            self.assertEqual(status, 401, (route, payload))
            self.assertEqual(payload.get("error"), "unauthorized")

            for empty_body in ({}, {"ids": []}, {"peer_id": "   "}, {"room_id": ""}, {"all": False}):
                status, payload = self._request("POST", route, empty_body)
                self.assertEqual(status, 400, (route, empty_body, payload))
                self.assertEqual(payload, {"ok": False, "error": "scope_required"})

    def test_approval_decision_receipts_never_increment_unanswered_count(self) -> None:
        decisions = [
            ("approved", "Looks good"),
            ("rejected", "Not now"),
            ("revised", "Please adjust scope"),
        ]
        receipt_ids: list[int] = []
        for decision, note in decisions:
            status, created = self._request(
                "POST",
                "/api/approvals",
                {
                    "requester_id": self.bot_id,
                    "target_human_id": self.human_id,
                    "title": f"Test {decision} approval",
                    "summary": "Verify decision receipt auto-clears unanswered",
                },
            )
            self.assertEqual(status, 201, created)
            approval_id = int(created["approval"]["id"])

            status, decided = self._request(
                "POST",
                f"/api/approvals/{approval_id}/decide",
                {
                    "decision": decision,
                    "note": note,
                    "decided_by": self.human_id,
                },
            )
            self.assertEqual(status, 200, decided)
            self.assertTrue(decided.get("ok"), decided)
            receipt_id = int(decided["message_id"])
            receipt_ids.append(receipt_id)

            receipt_msg = self._message(receipt_id)
            self.assertTrue(receipt_msg.get("unanswered_cleared_at"), receipt_msg)
            self.assertIsNone(receipt_msg.get("replied_at"), receipt_msg)

        delivered = self._deliver_all(self.bot_id)
        for rid in receipt_ids:
            self.assertIn(rid, delivered)

        time.sleep(0.17)
        stats = self._peer_stats()
        self.assertEqual(stats[self.bot_id].get("unanswered_count"), 0)
        self.assertIsNone(stats[self.bot_id].get("oldest_unanswered_at"))

    def test_startup_migrates_unanswered_partial_index_and_broadcasts_sse_snapshot(self) -> None:
        db_path = self.root / "peers.db"
        self._stop_broker()
        with sqlite3.connect(db_path) as conn:
            conn.execute("DROP INDEX IF EXISTS idx_messages_unanswered")
            conn.execute(
                "CREATE INDEX idx_messages_unanswered ON messages(to_id, sent_at) WHERE delivered = 1 AND replied_at IS NULL"
            )
            conn.commit()

        self.port = _free_port()
        self.base = f"http://127.0.0.1:{self.port}"
        self._start_broker()
        _wait_for(self._health_ok, timeout=8.0, description="restarted broker health")

        with sqlite3.connect(db_path) as conn:
            row = conn.execute(
                "SELECT sql FROM sqlite_master WHERE type = 'index' AND name = 'idx_messages_unanswered'"
            ).fetchone()
        self.assertIsNotNone(row)
        self.assertIn("unanswered_cleared_at IS NULL", row[0])

        # Verify SSE snapshot broadcasts updated unanswered_count=0 when cleared > 0
        msg_id = self._send(self.human_id, self.bot_id, "sse broadcast check")
        self._deliver_all(self.bot_id)
        time.sleep(0.17)
        self.assertEqual(self._peer_stats()[self.bot_id].get("unanswered_count"), 1)

        snapshots: list[dict] = []
        stop_evt = threading.Event()

        def read_sse() -> None:
            req = urllib.request.Request(
                f"{self.base}/api/stream",
                headers={"Authorization": f"Bearer {TOKEN}"},
                method="GET",
            )
            try:
                with urllib.request.urlopen(req, timeout=5) as resp:
                    event_name = ""
                    for raw_line in resp:
                        if stop_evt.is_set():
                            break
                        line = raw_line.decode("utf-8", errors="replace").rstrip("\r\n")
                        if line.startswith("event:"):
                            event_name = line[6:].strip()
                        elif line.startswith("data:") and event_name == "snapshot":
                            snapshots.append(json.loads(line[5:].strip()))
                            if len(snapshots) >= 2:
                                break
            except Exception:
                pass

        thread = threading.Thread(target=read_sse, daemon=True)
        thread.start()
        _wait_for(lambda: len(snapshots) >= 1, timeout=4.0, description="initial SSE snapshot")

        status, res = self._request("POST", "/api/messages/clear-unanswered", {"ids": [msg_id]})
        self.assertEqual(status, 200, res)
        self.assertEqual(res.get("cleared"), 1)

        _wait_for(lambda: len(snapshots) >= 2, timeout=4.0, description="post-clear SSE snapshot")
        stop_evt.set()
        thread.join(timeout=2.0)

        latest_peers = {str(p.get("id")): p for p in snapshots[-1].get("peers", [])}
        self.assertEqual(latest_peers[self.bot_id].get("unanswered_count"), 0)
        recent_by_id = {int(m.get("id") or 0): m for m in snapshots[-1].get("recent_messages", [])}
        self.assertEqual(recent_by_id[msg_id].get("unanswered_cleared_at"), res.get("cleared_at"))
        self.assertIsNone(recent_by_id[msg_id].get("replied_at"))


if __name__ == "__main__":
    unittest.main()
