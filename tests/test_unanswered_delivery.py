"""Live broker and dashboard regression tests for unanswered delivery tracking."""

from __future__ import annotations

import json
import os
import re
import socket
import sqlite3
import subprocess
import sys
import tempfile
import time
import unittest
import urllib.error
import urllib.request
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[1]
if str(REPO_ROOT) not in sys.path:
    sys.path.insert(0, str(REPO_ROOT))

import peers_client

BROKER_PATH = REPO_ROOT / "broker.remote-hub.ts"
DASHBOARD_PATH = REPO_ROOT / "dashboard.html"
TOKEN = "test-unanswered-delivery-token"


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


def _extract_scripts(html: str) -> list[str]:
    return [m.group(1) for m in re.finditer(r"<script\b[^>]*>([\s\S]*?)</script>", html, re.IGNORECASE)]


class LiveBrokerUnansweredDeliveryTests(unittest.TestCase):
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
        self.human_id = self._create_peer("UnansweredHuman", "human")
        self.bot_id = self._create_peer("UnansweredBot", "bot")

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

    def _message(self, msg_id: int) -> dict:
        status, payload = self._request("GET", "/api/messages?limit=200")
        self.assertEqual(status, 200, payload)
        for message in payload.get("messages", []):
            if int(message.get("id") or 0) == msg_id:
                return message
        self.fail(f"message {msg_id} not found in /api/messages")

    def _latest_message(self, from_id: str, to_id: str, text: str) -> dict:
        status, payload = self._request("GET", "/api/messages?limit=200")
        self.assertEqual(status, 200, payload)
        for message in payload.get("messages", []):
            if message.get("from_id") == from_id and message.get("to_id") == to_id and message.get("text") == text:
                return message
        self.fail(f"latest message from {from_id} to {to_id} not found in /api/messages")

    def _peer_stats(self) -> dict[str, dict]:
        status, payload = self._request("GET", "/api/peers")
        self.assertEqual(status, 200, payload)
        return {str(peer.get("id")): peer for peer in payload.get("peers", [])}

    def test_unanswered_metric_appears_then_clears_when_bot_replies(self) -> None:
        msg_id = self._send(self.human_id, self.bot_id, "please answer")
        status, poll = self._request("POST", "/poll-messages", {"id": self.bot_id, "mark_delivered": True})
        self.assertEqual(status, 200, poll)
        self.assertIn(msg_id, [int(m.get("id") or 0) for m in poll.get("messages", [])])

        time.sleep(0.17)
        stats = self._peer_stats()
        self.assertEqual(stats[self.bot_id].get("unanswered_count"), 1)
        self.assertTrue(stats[self.bot_id].get("oldest_unanswered_at"))
        self.assertEqual(stats[self.human_id].get("unanswered_count"), 0)
        self.assertIsNone(stats[self.human_id].get("oldest_unanswered_at"))
        self.assertIsNone(self._message(msg_id).get("replied_at"))

        status, reply = self._request(
            "POST",
            "/send-message",
            {"from_id": self.bot_id, "to_id": self.human_id, "text": "answer", "reply_to_id": msg_id},
        )
        self.assertEqual(status, 200, reply)
        self.assertTrue(reply.get("ok"), reply)
        stats = self._peer_stats()
        self.assertEqual(stats[self.bot_id].get("unanswered_count"), 0)
        self.assertIsNone(stats[self.bot_id].get("oldest_unanswered_at"))
        self.assertTrue(self._message(msg_id).get("replied_at"))

        human_msg_id = self._send(self.bot_id, self.human_id, "operator note")
        status, human_poll = self._request("POST", "/poll-messages", {"id": self.human_id, "mark_delivered": True})
        self.assertEqual(status, 200, human_poll)
        self.assertIn(human_msg_id, [int(m.get("id") or 0) for m in human_poll.get("messages", [])])
        time.sleep(0.17)
        stats = self._peer_stats()
        self.assertEqual(stats[self.human_id].get("unanswered_count"), 0)
        self.assertIsNone(stats[self.human_id].get("oldest_unanswered_at"))

    def test_bot_to_bot_peer_room_chatter_does_not_count_unanswered(self) -> None:
        bot_a_id = self._create_peer("PeerRoomBotA", "bot")
        peer_room = "peer:" + ":".join(sorted((bot_a_id, self.bot_id)))

        status, sent = self._request(
            "POST",
            "/send-message",
            {"from_id": bot_a_id, "to_id": self.bot_id, "text": "고마워!"},
        )
        self.assertEqual(status, 200, sent)
        self.assertTrue(sent.get("ok"), sent)
        sent_message = self._latest_message(bot_a_id, self.bot_id, "고마워!")
        msg_id = int(sent_message["id"])
        self.assertEqual(sent_message.get("room_id"), peer_room)

        status, poll = self._request("POST", "/poll-messages", {"id": self.bot_id, "mark_delivered": True})
        self.assertEqual(status, 200, poll)
        self.assertIn(msg_id, [int(m.get("id") or 0) for m in poll.get("messages", [])])

        time.sleep(0.17)
        stats = self._peer_stats()
        self.assertEqual(stats[self.bot_id].get("unanswered_count"), 0)
        self.assertIsNone(stats[self.bot_id].get("oldest_unanswered_at"))

    def test_bot_to_bot_custom_room_chatter_does_not_count_unanswered(self) -> None:
        # Regression: live incident where bot-to-bot notes in a custom room
        # (room:agent-attribution-2026) inflated a bot's unanswered_count badge.
        bot_a_id = self._create_peer("AttributionBotA", "bot")
        custom_room = "room:agent-attribution-2026"
        direct_room = f"direct:{self.bot_id}"

        bot_msg_ids: list[int] = []
        for text in ("인대표 상태 공유 1", "인대표 상태 공유 2"):
            status, sent = self._request(
                "POST",
                "/send-message",
                {"from_id": bot_a_id, "to_id": self.bot_id, "text": text, "room_id": custom_room},
            )
            self.assertEqual(status, 200, sent)
            self.assertTrue(sent.get("ok"), sent)
            message = self._latest_message(bot_a_id, self.bot_id, text)
            self.assertEqual(message.get("room_id"), custom_room)
            bot_msg_ids.append(int(message["id"]))

        status, poll = self._request("POST", "/poll-messages", {"id": self.bot_id, "mark_delivered": True})
        self.assertEqual(status, 200, poll)
        delivered_ids = [int(m.get("id") or 0) for m in poll.get("messages", [])]
        for msg_id in bot_msg_ids:
            self.assertIn(msg_id, delivered_ids)

        time.sleep(0.17)
        stats = self._peer_stats()
        self.assertEqual(stats[self.bot_id].get("unanswered_count"), 0)
        self.assertIsNone(stats[self.bot_id].get("oldest_unanswered_at"))

        human_msg_id = self._send(self.human_id, self.bot_id, "human follow-up in direct room", room_id=direct_room)
        status, human_poll = self._request("POST", "/poll-messages", {"id": self.bot_id, "mark_delivered": True})
        self.assertEqual(status, 200, human_poll)
        self.assertIn(human_msg_id, [int(m.get("id") or 0) for m in human_poll.get("messages", [])])

        time.sleep(0.17)
        stats = self._peer_stats()
        self.assertEqual(stats[self.bot_id].get("unanswered_count"), 1)
        self.assertEqual(stats[self.bot_id].get("oldest_unanswered_at"), self._message(human_msg_id).get("sent_at"))

    def test_peer_room_bot_message_preserves_human_direct_oldest_unanswered(self) -> None:
        bot_a_id = self._create_peer("PeerRoomBotA", "bot")
        peer_room = "peer:" + ":".join(sorted((bot_a_id, self.bot_id)))
        direct_room = f"direct:{self.bot_id}"

        status, peer_sent = self._request(
            "POST",
            "/send-message",
            {"from_id": bot_a_id, "to_id": self.bot_id, "text": "bot-to-bot note", "room_id": peer_room},
        )
        self.assertEqual(status, 200, peer_sent)
        self.assertTrue(peer_sent.get("ok"), peer_sent)
        peer_message = self._latest_message(bot_a_id, self.bot_id, "bot-to-bot note")
        peer_msg_id = int(peer_message["id"])
        self.assertEqual(peer_message.get("room_id"), peer_room)
        time.sleep(0.01)
        human_msg_id = self._send(self.human_id, self.bot_id, "human direct follow-up", room_id=direct_room)
        self.assertLess(peer_message.get("sent_at"), self._message(human_msg_id).get("sent_at"))

        status, poll = self._request("POST", "/poll-messages", {"id": self.bot_id, "mark_delivered": True})
        self.assertEqual(status, 200, poll)
        delivered_ids = [int(m.get("id") or 0) for m in poll.get("messages", [])]
        self.assertIn(peer_msg_id, delivered_ids)
        self.assertIn(human_msg_id, delivered_ids)

        time.sleep(0.17)
        stats = self._peer_stats()
        self.assertEqual(stats[self.bot_id].get("unanswered_count"), 1)
        self.assertEqual(stats[self.bot_id].get("oldest_unanswered_at"), self._message(human_msg_id).get("sent_at"))

        status, reply = self._request(
            "POST",
            "/send-message",
            {
                "from_id": self.bot_id,
                "to_id": self.human_id,
                "text": "direct answer",
                "reply_to_id": human_msg_id,
                "room_id": direct_room,
            },
        )
        self.assertEqual(status, 200, reply)
        self.assertTrue(reply.get("ok"), reply)
        stats = self._peer_stats()
        self.assertEqual(stats[self.bot_id].get("unanswered_count"), 0)
        self.assertIsNone(stats[self.bot_id].get("oldest_unanswered_at"))
        self.assertIsNone(self._message(peer_msg_id).get("replied_at"))

    def test_human_and_dashboard_peer_room_messages_count_then_clear(self) -> None:
        bot_a_id = self._create_peer("PeerRoomBotA", "bot")
        peer_room = "peer:" + ":".join(sorted((bot_a_id, self.bot_id)))

        human_msg_id = self._send(self.human_id, self.bot_id, "human operator in peer room", room_id=peer_room)
        status, poll = self._request("POST", "/poll-messages", {"id": self.bot_id, "mark_delivered": True})
        self.assertEqual(status, 200, poll)
        self.assertIn(human_msg_id, [int(m.get("id") or 0) for m in poll.get("messages", [])])

        time.sleep(0.17)
        stats = self._peer_stats()
        self.assertEqual(stats[self.bot_id].get("unanswered_count"), 1)
        self.assertEqual(stats[self.bot_id].get("oldest_unanswered_at"), self._message(human_msg_id).get("sent_at"))

        status, reply = self._request(
            "POST",
            "/send-message",
            {
                "from_id": self.bot_id,
                "to_id": self.human_id,
                "text": "peer room answer",
                "reply_to_id": human_msg_id,
                "room_id": peer_room,
            },
        )
        self.assertEqual(status, 200, reply)
        self.assertTrue(reply.get("ok"), reply)
        stats = self._peer_stats()
        self.assertEqual(stats[self.bot_id].get("unanswered_count"), 0)
        self.assertIsNone(stats[self.bot_id].get("oldest_unanswered_at"))

        with sqlite3.connect(self.root / "peers.db") as conn:
            cursor = conn.execute(
                """
                INSERT INTO messages (from_id, to_id, text, sent_at, delivered, from_alias, from_kind, room_id)
                VALUES (?, ?, ?, strftime('%Y-%m-%dT%H:%M:%fZ', 'now'), 0, ?, ?, ?)
                """,
                ("dashboard", self.bot_id, "dashboard operator in peer room", "Dashboard", "peer", peer_room),
            )
            dashboard_msg_id = int(cursor.lastrowid)
            conn.commit()

        status, poll = self._request("POST", "/poll-messages", {"id": self.bot_id, "mark_delivered": True})
        self.assertEqual(status, 200, poll)
        self.assertIn(dashboard_msg_id, [int(m.get("id") or 0) for m in poll.get("messages", [])])

        time.sleep(0.17)
        stats = self._peer_stats()
        self.assertEqual(stats[self.bot_id].get("unanswered_count"), 1)
        self.assertEqual(stats[self.bot_id].get("oldest_unanswered_at"), self._message(dashboard_msg_id).get("sent_at"))

        status, reply = self._request(
            "POST",
            "/send-message",
            {
                "from_id": self.bot_id,
                "to_id": self.human_id,
                "text": "dashboard peer room answer",
                "reply_to_id": dashboard_msg_id,
                "room_id": peer_room,
            },
        )
        self.assertEqual(status, 200, reply)
        self.assertTrue(reply.get("ok"), reply)
        stats = self._peer_stats()
        self.assertEqual(stats[self.bot_id].get("unanswered_count"), 0)
        self.assertIsNone(stats[self.bot_id].get("oldest_unanswered_at"))

    def test_peek_then_reply_marks_original_delivered_and_blocks_cancel(self) -> None:
        msg_id = self._send(self.human_id, self.bot_id, "peek before replying")
        status, peek = self._request("POST", "/poll-messages", {"id": self.bot_id, "mark_delivered": False})
        self.assertEqual(status, 200, peek)
        self.assertIn(msg_id, [int(m.get("id") or 0) for m in peek.get("messages", [])])
        self.assertEqual(int(self._message(msg_id).get("delivered") or 0), 0)

        status, reply = self._request(
            "POST",
            "/send-message",
            {"from_id": self.bot_id, "to_id": self.human_id, "text": "reply after peek", "reply_to_id": msg_id},
        )
        self.assertEqual(status, 200, reply)
        self.assertTrue(reply.get("ok"), reply)

        message = self._message(msg_id)
        self.assertEqual(int(message.get("delivered") or 0), 1)
        self.assertTrue(message.get("replied_at"))
        status, peek_after = self._request("POST", "/poll-messages", {"id": self.bot_id, "mark_delivered": False})
        self.assertEqual(status, 200, peek_after)
        self.assertNotIn(msg_id, [int(m.get("id") or 0) for m in peek_after.get("messages", [])])
        stats = self._peer_stats()
        self.assertEqual(stats[self.bot_id].get("unanswered_count"), 0)

        status, cancel = self._request("DELETE", f"/api/messages/{msg_id}")
        self.assertEqual(status, 409, cancel)
        self.assertEqual(cancel.get("error"), "already_delivered")

    def test_proactive_message_does_not_deliver_or_answer_unseen_inbox_message(self) -> None:
        msg_id = self._send(self.human_id, self.bot_id, "still unseen")
        status, reply = self._request(
            "POST",
            "/send-message",
            {"from_id": self.bot_id, "to_id": self.human_id, "text": "proactive update", "proactive": True},
        )
        self.assertEqual(status, 200, reply)
        self.assertTrue(reply.get("ok"), reply)

        message = self._message(msg_id)
        self.assertEqual(int(message.get("delivered") or 0), 0)
        self.assertIsNone(message.get("replied_at"))
        status, poll = self._request("POST", "/poll-messages", {"id": self.bot_id, "mark_delivered": False})
        self.assertEqual(status, 200, poll)
        self.assertIn(msg_id, [int(m.get("id") or 0) for m in poll.get("messages", [])])

    def test_reply_to_id_cannot_deliver_message_addressed_to_another_peer(self) -> None:
        other_bot_id = self._create_peer("OtherUnansweredBot", "bot")
        msg_id = self._send(self.human_id, self.bot_id, "message for first bot only")

        status, reply = self._request(
            "POST",
            "/send-message",
            {"from_id": other_bot_id, "to_id": self.human_id, "text": "cross-peer reply", "reply_to_id": msg_id},
        )
        self.assertEqual(status, 200, reply)
        self.assertTrue(reply.get("ok"), reply)

        message = self._message(msg_id)
        self.assertEqual(int(message.get("delivered") or 0), 0)
        self.assertIsNone(message.get("replied_at"))
        status, poll = self._request("POST", "/poll-messages", {"id": self.bot_id, "mark_delivered": False})
        self.assertEqual(status, 200, poll)
        self.assertIn(msg_id, [int(m.get("id") or 0) for m in poll.get("messages", [])])

    def test_startup_heals_replied_but_undelivered_messages(self) -> None:
        db_path = self.root / "peers.db"
        self._stop_broker()
        replied_at = "2026-12-09T00:00:00.000Z"
        with sqlite3.connect(db_path) as conn:
            cursor = conn.execute(
                """
                INSERT INTO messages (from_id, to_id, text, sent_at, delivered, replied_at)
                VALUES (?, ?, ?, ?, 0, ?)
                """,
                (self.human_id, self.bot_id, "historical inconsistent row", replied_at, replied_at),
            )
            msg_id = int(cursor.lastrowid)
            conn.commit()

        self.port = _free_port()
        self.base = f"http://127.0.0.1:{self.port}"
        self._start_broker()
        _wait_for(self._health_ok, timeout=8.0, description="restarted broker health")

        with sqlite3.connect(db_path) as conn:
            row = conn.execute("SELECT delivered, replied_at FROM messages WHERE id = ?", (msg_id,)).fetchone()
        self.assertIsNotNone(row)
        self.assertEqual(int(row[0]), 1)
        self.assertEqual(row[1], replied_at)

    def test_ack_messages_auth_scope_host_children_and_peers_client(self) -> None:
        msg_id = self._send(self.human_id, self.bot_id, "ack scoped message")

        status, payload = self._request("POST", "/ack-messages", {"peer_id": self.bot_id, "ids": [msg_id]}, token=None)
        self.assertEqual(status, 401, payload)
        self.assertEqual(payload.get("error"), "unauthorized")

        status, wrong = self._request("POST", "/ack-messages", {"peer_id": self.human_id, "ids": [msg_id]})
        self.assertEqual(status, 200, wrong)
        self.assertEqual(wrong.get("acked"), 0)
        self.assertEqual(wrong.get("ids"), [])
        self.assertIn(int(self._message(msg_id).get("delivered") or 0), (0, False))

        status, acked = self._request("POST", "/ack-messages", {"id": self.bot_id, "ids": [msg_id]})
        self.assertEqual(status, 200, acked)
        self.assertEqual(acked.get("acked"), 1)
        self.assertEqual(acked.get("ids"), [msg_id])
        self.assertEqual(int(self._message(msg_id).get("delivered") or 0), 1)

        client = peers_client.PeersClient(
            broker_url=self.base,
            broker_auth=TOKEN,
            name="AckClientBot",
            state_dir=self.root / "client-state",
            retry_delays=(),
        )
        client_id = client.ensure_online()
        peek_id = self._send(self.human_id, client_id, "peek then ack")
        peeked = client.poll_inbox(peek=True, download_files=False)
        self.assertIn(peek_id, [int(m.get("id") or 0) for m in peeked])
        self.assertIn(int(self._message(peek_id).get("delivered") or 0), (0, False))
        result = client.ack_messages([peek_id])
        self.assertTrue(result.get("ok"), result)
        self.assertEqual(result.get("acked"), 1)
        self.assertEqual(result.get("ids"), [peek_id])
        self.assertEqual(int(self._message(peek_id).get("delivered") or 0), 1)

        cli_msg_id = self._send(self.human_id, client_id, "cli ack")
        cli_peeked = client.poll_inbox(peek=True, download_files=False)
        self.assertIn(cli_msg_id, [int(m.get("id") or 0) for m in cli_peeked])
        self.assertIn(int(self._message(cli_msg_id).get("delivered") or 0), (0, False))
        proc = subprocess.run(
            [
                sys.executable,
                str(REPO_ROOT / "peers_client.py"),
                "--broker-url",
                self.base,
                "--broker-auth",
                TOKEN,
                "--name",
                "AckClientBot",
                "--state-dir",
                str(self.root / "client-state"),
                "ack",
                str(cli_msg_id),
            ],
            capture_output=True,
            text=True,
            timeout=10,
        )
        self.assertEqual(proc.returncode, 0, proc.stderr)
        cli_result = json.loads(proc.stdout)
        self.assertTrue(cli_result.get("ok"), cli_result)
        self.assertEqual(cli_result.get("acked"), 1)
        self.assertEqual(cli_result.get("ids"), [cli_msg_id])
        self.assertEqual(int(self._message(cli_msg_id).get("delivered") or 0), 1)

        host = peers_client.PeersClient(
            broker_url=self.base,
            broker_auth=TOKEN,
            name="AckHost",
            state_dir=self.root / "host-state",
            agents=["ChildOne"],
            retry_delays=(),
        )
        host_id = host.ensure_online()
        status, child = self._request(
            "POST",
            "/api/peers",
            {
                "alias": "AckChildOne",
                "kind": "openbot",
                "role": "bot",
                "summary": "host child test peer",
                "host_id": host_id,
                "agent_id": "childone",
            },
        )
        self.assertEqual(status, 201, child)
        child_id = str(child["id"])
        child_msg_id = self._send(self.human_id, child_id, "child inbox message")
        status, host_ack = self._request("POST", "/api/ack-messages", {"peer_id": host_id, "ids": [child_msg_id]})
        self.assertEqual(status, 200, host_ack)
        self.assertEqual(host_ack.get("acked"), 1)
        self.assertEqual(host_ack.get("ids"), [child_msg_id])
        self.assertEqual(int(self._message(child_msg_id).get("delivered") or 0), 1)


class DashboardUnansweredBadgeStaticTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.html = DASHBOARD_PATH.read_text(encoding="utf-8")

    def test_inline_scripts_pass_node_check_and_zero_innerhtml(self) -> None:
        self.assertNotIn("innerHTML", self.html)
        scripts = _extract_scripts(self.html)
        self.assertGreater(len(scripts), 0)
        for idx, code in enumerate(scripts):
            if not code.strip():
                continue
            with tempfile.NamedTemporaryFile("w", suffix=".js", encoding="utf-8", delete=True) as fh:
                fh.write(code)
                fh.flush()
                proc = subprocess.run(["node", "--check", fh.name], capture_output=True, text=True)
                self.assertEqual(proc.returncode, 0, f"script[{idx}] failed node --check: {proc.stderr}")

    def test_unanswered_badge_helpers_render_korean_and_english(self) -> None:
        start = self.html.index("const UNANSWERED_UI_THRESHOLD_MS")
        end = self.html.index("// Peers without `kind`", start)
        block = self.html[start:end]
        runner = r'''
let lang = 'ko';
const text = value => value == null ? '' : String(value);
const t = (ko, en) => lang === 'ko' ? ko : en;
const isHuman = peer => peer && text(peer.role).toLowerCase() === 'human';
const peers = () => [{id:'bot-1', role:'bot', alias:'BotOne'}];
const displayName = id => id === 'bot-1' ? 'BotOne' : text(id);
const document = {createElement: tag => ({tag, textContent:'', title:'', attrs:{}, setAttribute(key, value) { this.attrs[key] = String(value); }})};
const el = (tag, className, content) => { const node = document.createElement(tag); node.className = className || ''; if (content != null) node.textContent = text(content); return node; };
''' + block + r'''
const oldest = new Date(Date.now() - 5 * 60 * 1000).toISOString();
const peer = {id:'bot-1', role:'bot', unanswered_count:2, oldest_unanswered_at:oldest};
const koPeer = peerUnansweredBadge(peer);
const koMessage = messageUnansweredLabel(3);
lang = 'en';
const enPeer = peerUnansweredBadge(peer);
const enMessage = messageUnansweredLabel(3);
console.log(JSON.stringify({
  koPeer: koPeer && {text:koPeer.textContent, title:koPeer.title, aria:koPeer.attrs['aria-label'], className:koPeer.className},
  enPeer: enPeer && {text:enPeer.textContent, title:enPeer.title, aria:enPeer.attrs['aria-label'], className:enPeer.className},
  koMessage,
  enMessage,
  human: peerUnansweredBadge({id:'human-1', role:'human', unanswered_count:4}) === null,
}));
'''
        with tempfile.NamedTemporaryFile("w", suffix=".js", encoding="utf-8", delete=True) as fh:
            fh.write(runner)
            fh.flush()
            proc = subprocess.run(["node", fh.name], capture_output=True, text=True)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        result = json.loads(proc.stdout)
        self.assertEqual(result["koPeer"]["text"], "봇 답장 대기 2")
        self.assertIn("5분", result["koPeer"]["title"])
        self.assertIn("봇 답장 대기 2", result["koPeer"]["aria"])
        self.assertIn("unanswered-pill", result["koPeer"]["className"])
        self.assertEqual(result["enPeer"]["text"], "Awaiting bot 2")
        self.assertIn("5m", result["enPeer"]["title"])
        self.assertEqual(result["koMessage"], "수신됨 · 봇 답장 대기 3분")
        self.assertEqual(result["enMessage"], "Delivered · Awaiting bot 3m")
        self.assertTrue(result["human"])

    def test_msg_sig_changes_across_two_minute_unanswered_boundary(self) -> None:
        helper_start = self.html.index("const UNANSWERED_UI_THRESHOLD_MS")
        helper_end = self.html.index("// Peers without `kind`", helper_start)
        helper_block = self.html[helper_start:helper_end]

        sig_start = self.html.index("const msgSig = [")
        sig_end = self.html.index("].join('|');", sig_start) + len("].join('|');")
        sig_block = self.html[sig_start:sig_end]

        runner = (
            r'''
let lang = 'ko';
let nowMs = Date.parse('2026-12-08T12:00:00.000Z');
Date.now = () => nowMs;
const text = value => value == null ? '' : String(value);
const t = (ko, en) => lang === 'ko' ? ko : en;
const isHuman = peer => peer && text(peer.role).toLowerCase() === 'human';
const peers = () => [{id:'bot-1', role:'bot', alias:'BotOne'}, {id:'human-1', role:'human', alias:'HumanOne'}];
const displayName = id => id === 'bot-1' ? 'BotOne' : text(id);
const document = {createElement: tag => ({tag, textContent:'', title:'', attrs:{}, setAttribute(key, value) { this.attrs[key] = String(value); }})};
const el = (tag, className, content) => { const node = document.createElement(tag); node.className = className || ''; if (content != null) node.textContent = text(content); return node; };
const cfg = {id:'direct:bot-1'};
const canUseTts = () => false;
const histTopState = 'none';
const typingPeers = [];
const displayed = {approvals: []};
'''
            + helper_block
            + r'''
function computeMsgSig(timeline) {
'''
            + sig_block
            + r'''
 return msgSig;
}
const sentAt = new Date(nowMs).toISOString();
const botItem = {
 id: 42,
 ids: [42],
 sent_at: sentAt,
 undelivered: 0,
 recipients: [{id:'bot-1', delivered:true, replied_at:null, sent_at:sentAt}],
};
const humanItem = {
 id: 43,
 ids: [43],
 sent_at: sentAt,
 undelivered: 0,
 recipients: [{id:'human-1', delivered:true, replied_at:null, sent_at:sentAt}],
};

nowMs = Date.parse(sentAt) + 30 * 1000;
const sigAt30s = computeMsgSig([botItem]);
const minAt30s = unansweredMinutesForMsg(botItem);
const badgeAt30s = messageUnansweredBadge(botItem);

nowMs = Date.parse(sentAt) + 119 * 1000;
const sigAt119s = computeMsgSig([botItem]);
const minAt119s = unansweredMinutesForMsg(botItem);

nowMs = Date.parse(sentAt) + 125 * 1000;
const sigAt125s = computeMsgSig([botItem]);
const minAt125s = unansweredMinutesForMsg(botItem);
const badgeAt125sKo = messageUnansweredBadge(botItem);
lang = 'en';
const badgeAt125sEn = messageUnansweredBadge(botItem);
lang = 'ko';

nowMs = Date.parse(sentAt) + 155 * 1000;
const sigAt155s = computeMsgSig([botItem]);

nowMs = Date.parse(sentAt) + 185 * 1000;
const sigAt185s = computeMsgSig([botItem]);
const minAt185s = unansweredMinutesForMsg(botItem);

const humanMinAt5m = unansweredMinutesForMsg(humanItem, Date.parse(sentAt) + 5 * 60 * 1000);

botItem.recipients[0].replied_at = new Date(nowMs).toISOString();
const sigAfterReply = computeMsgSig([botItem]);
const minAfterReply = unansweredMinutesForMsg(botItem);

console.log(JSON.stringify({
 sigAt30s,
 sigAt119s,
 sigAt125s,
 sigAt155s,
 sigAt185s,
 sigAfterReply,
 minAt30s,
 minAt119s,
 minAt125s,
 minAt185s,
 minAfterReply,
 humanMinAt5m,
 badgeAt30sNull: badgeAt30s === null,
 badgeAt125sKo: badgeAt125sKo && badgeAt125sKo.textContent,
 badgeAt125sEn: badgeAt125sEn && badgeAt125sEn.textContent,
}));
'''
        )
        with tempfile.NamedTemporaryFile("w", suffix=".js", encoding="utf-8", delete=True) as fh:
            fh.write(runner)
            fh.flush()
            proc = subprocess.run(["node", fh.name], capture_output=True, text=True)
        self.assertEqual(proc.returncode, 0, proc.stderr)
        result = json.loads(proc.stdout)
        self.assertEqual(result["minAt30s"], 0)
        self.assertEqual(result["minAt119s"], 0)
        self.assertTrue(result["badgeAt30sNull"])
        self.assertEqual(result["sigAt30s"], result["sigAt119s"])
        self.assertEqual(result["minAt125s"], 2)
        self.assertNotEqual(result["sigAt119s"], result["sigAt125s"])
        self.assertEqual(result["badgeAt125sKo"], "수신됨 · 봇 답장 대기 2분")
        self.assertEqual(result["badgeAt125sEn"], "Delivered · Awaiting bot 2m")
        self.assertEqual(result["sigAt125s"], result["sigAt155s"])
        self.assertEqual(result["minAt185s"], 3)
        self.assertNotEqual(result["sigAt155s"], result["sigAt185s"])
        self.assertEqual(result["humanMinAt5m"], 0)
        self.assertEqual(result["minAfterReply"], 0)
        self.assertNotEqual(result["sigAt185s"], result["sigAfterReply"])


if __name__ == "__main__":
    unittest.main()
