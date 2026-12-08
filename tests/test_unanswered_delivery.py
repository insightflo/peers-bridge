"""Live broker and dashboard regression tests for unanswered delivery tracking."""

from __future__ import annotations

import json
import os
import re
import socket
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
        try:
            _wait_for(self._health_ok, timeout=8.0, description="broker health")
        except Exception:
            self._stop_broker()
            raise
        self.human_id = self._create_peer("UnansweredHuman", "human")
        self.bot_id = self._create_peer("UnansweredBot", "bot")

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
        self.assertEqual(result["koPeer"]["text"], "미응답 2")
        self.assertIn("5분", result["koPeer"]["title"])
        self.assertIn("미응답 2", result["koPeer"]["aria"])
        self.assertIn("unanswered-pill", result["koPeer"]["className"])
        self.assertEqual(result["enPeer"]["text"], "2 unanswered")
        self.assertIn("5m", result["enPeer"]["title"])
        self.assertEqual(result["koMessage"], "수신됨 · 미응답 3분")
        self.assertEqual(result["enMessage"], "Delivered · unanswered 3m")
        self.assertTrue(result["human"])


if __name__ == "__main__":
    unittest.main()
