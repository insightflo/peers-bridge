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
TOKEN = "test-notify-muted-token"


def _free_port() -> int:
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        return int(sock.getsockname()[1])


class BrokerNotifyMutedTests(unittest.TestCase):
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

    def _req(self, method: str, path: str, body: dict | None = None) -> tuple[int, dict]:
        headers = {"Authorization": f"Bearer {TOKEN}"}
        data = None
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

    def _register_bot(self, name: str, pid: int = 2001) -> str:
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

    def _find_peer(self, peers: list[dict], peer_id: str) -> dict:
        for p in peers:
            if p["id"] == peer_id:
                return p
        self.fail(f"Peer {peer_id} not found in {peers}")

    def test_default_notify_muted_is_false(self) -> None:
        bot_id = self._register_bot("QuietCandidate", pid=2101)
        status, peers_resp = self._req("GET", "/api/peers")
        self.assertEqual(status, 200)
        peer = self._find_peer(peers_resp["peers"], bot_id)
        self.assertIs(peer["notify_muted"], False)
        self.assertIs(peer["muted"], False)

        status, snap = self._req("GET", "/api/snapshot")
        self.assertEqual(status, 200)
        snap_peer = self._find_peer(snap["peers"], bot_id)
        self.assertIs(snap_peer["notify_muted"], False)

    def test_patch_notify_muted_true_persists_and_unmutes(self) -> None:
        bot_id = self._register_bot("AlertBot", pid=2102)

        # Enable notification mute
        status, patched = self._req("PATCH", f"/api/peers/{bot_id}", {"notify_muted": True})
        self.assertEqual(status, 200)
        self.assertIs(patched["notify_muted"], True)
        self.assertIs(patched["muted"], False)

        # Verify persisted in /api/peers and /api/snapshot
        status, peers_resp = self._req("GET", "/api/peers")
        self.assertEqual(status, 200)
        self.assertIs(self._find_peer(peers_resp["peers"], bot_id)["notify_muted"], True)

        status, snap = self._req("GET", "/api/snapshot")
        self.assertEqual(status, 200)
        self.assertIs(self._find_peer(snap["peers"], bot_id)["notify_muted"], True)

        # Disable notification mute
        status, unmuted = self._req("PATCH", f"/api/peers/{bot_id}", {"notify_muted": False})
        self.assertEqual(status, 200)
        self.assertIs(unmuted["notify_muted"], False)

        status, peers_after = self._req("GET", "/api/peers")
        self.assertEqual(status, 200)
        self.assertIs(self._find_peer(peers_after["peers"], bot_id)["notify_muted"], False)

    def test_notify_muted_bot_still_sends_and_receives_messages(self) -> None:
        bot_id = self._register_bot("SilentWorker", pid=2103)
        status, human = self._req(
            "POST",
            "/api/peers",
            {"alias": "Operator", "role": "human", "summary": "Human Operator"},
        )
        self.assertEqual(status, 201)
        human_id = human["id"]

        # Mute notifications only (NOT paused)
        status, patched = self._req("PATCH", f"/api/peers/{bot_id}", {"notify_muted": True})
        self.assertEqual(status, 200)
        self.assertIs(patched["notify_muted"], True)
        self.assertIs(patched["muted"], False)

        # Human -> bot message succeeds normally
        status, to_bot = self._req(
            "POST",
            "/send-message",
            {"from_id": human_id, "to_id": bot_id, "text": "작업 진행해 주세요"},
        )
        self.assertEqual(status, 200)
        self.assertTrue(to_bot["ok"])

        # Bot -> human regular message succeeds and is stored/readable
        status, to_human = self._req(
            "POST",
            "/send-message",
            {"from_id": bot_id, "to_id": "human", "text": "알림 음소거 상태에서도 정상 보고"},
        )
        self.assertEqual(status, 200)
        self.assertTrue(to_human["ok"])
        self.assertEqual(to_human["to_id"], human_id)

        # Bot -> human proactive message also succeeds and is stored/readable
        status, pro = self._req(
            "POST",
            "/api/proactive",
            {"from_id": bot_id, "text": "자발적 보고 역시 정상 저장"},
        )
        self.assertEqual(status, 200)
        self.assertTrue(pro["ok"])

        status, msgs_resp = self._req("GET", f"/api/messages?room_id=direct:{bot_id}")
        self.assertEqual(status, 200)
        texts = [m["text"] for m in msgs_resp["messages"]]
        self.assertTrue(any("알림 음소거 상태에서도 정상 보고" in t for t in texts))
        self.assertTrue(any("자발적 보고 역시 정상 저장" in t for t in texts))

    def test_invalid_notify_muted_returns_400(self) -> None:
        bot_id = self._register_bot("ValidationBot", pid=2104)

        for bad_val in ("yes", "true", 2, None, []):
            status, err = self._req("PATCH", f"/api/peers/{bot_id}", {"notify_muted": bad_val})
            self.assertEqual(status, 400, f"Expected 400 for notify_muted={bad_val!r}, got {status}: {err}")

        # Peer remains unmuted after failed requests
        status, peers_resp = self._req("GET", "/api/peers")
        self.assertEqual(status, 200)
        self.assertIs(self._find_peer(peers_resp["peers"], bot_id)["notify_muted"], False)

    def test_notify_muted_independent_between_host_and_children(self) -> None:
        # Register an openbot-host with two reported agents
        status, host = self._req(
            "POST",
            "/register",
            {
                "pid": 2201,
                "cwd": "/tmp",
                "git_root": None,
                "tty": None,
                "summary": "OpenBot Host",
                "kind": "openbot-host",
                "logical_name": "HostA",
                "agents": [
                    {"id": "agent-1", "name": "AgentOne"},
                    {"id": "agent-2", "name": "AgentTwo"},
                ],
            },
        )
        self.assertEqual(status, 200)
        host_id = host["id"]

        status, c1 = self._req(
            "POST",
            "/api/peers",
            {"alias": "AgentOne", "kind": "openbot", "host_id": host_id, "agent_id": "agent-1"},
        )
        self.assertEqual(status, 201)
        status, c2 = self._req(
            "POST",
            "/api/peers",
            {"alias": "AgentTwo", "kind": "openbot", "host_id": host_id, "agent_id": "agent-2"},
        )
        self.assertEqual(status, 201)

        # Muting the host's notifications must NOT mute children
        status, _ = self._req("PATCH", f"/api/peers/{host_id}", {"notify_muted": True})
        self.assertEqual(status, 200)
        status, peers_resp = self._req("GET", "/api/peers")
        self.assertEqual(status, 200)
        self.assertIs(self._find_peer(peers_resp["peers"], host_id)["notify_muted"], True)
        self.assertIs(self._find_peer(peers_resp["peers"], c1["id"])["notify_muted"], False)
        self.assertIs(self._find_peer(peers_resp["peers"], c2["id"])["notify_muted"], False)

        # Muting only child 1 must NOT affect child 2
        status, _ = self._req("PATCH", f"/api/peers/{c1['id']}", {"notify_muted": True})
        self.assertEqual(status, 200)
        status, peers_resp = self._req("GET", "/api/peers")
        self.assertEqual(status, 200)
        self.assertIs(self._find_peer(peers_resp["peers"], c1["id"])["notify_muted"], True)
        self.assertIs(self._find_peer(peers_resp["peers"], c2["id"])["notify_muted"], False)


if __name__ == "__main__":
    unittest.main()
