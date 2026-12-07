from __future__ import annotations

import json
import os
import socket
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
TOKEN = "test-interrupt-queue-token"


def _free_port() -> int:
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        return int(sock.getsockname()[1])


class BrokerInterruptAndQueueCancelTests(unittest.TestCase):
    def setUp(self) -> None:
        self._tmp = tempfile.TemporaryDirectory()
        db_path = Path(self._tmp.name) / "peers.db"
        port = _free_port()
        self.base = f"http://127.0.0.1:{port}"
        env = os.environ.copy()
        env.update(
            {
                "CLAUDE_PEERS_PORT": str(port),
                "CLAUDE_PEERS_HOST": "127.0.0.1",
                "CLAUDE_PEERS_DB": str(db_path),
                "CLAUDE_PEERS_HUB_TOKEN": TOKEN,
            }
        )
        self._proc = subprocess.Popen(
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
        raise RuntimeError("Broker failed to start")

    def tearDown(self) -> None:
        if self._proc.poll() is None:
            self._proc.terminate()
            try:
                self._proc.wait(timeout=3.0)
            except subprocess.TimeoutExpired:
                self._proc.kill()
        self._tmp.cleanup()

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
        except urllib.error.HTTPError as exc:
            raw = exc.read().decode("utf-8", errors="replace")
            try:
                parsed = json.loads(raw)
            except Exception:
                parsed = {"raw": raw}
            return exc.code, parsed

    def test_interrupt_wakes_peer_sse_and_updates_poll_interrupt_seq(self) -> None:
        _, bot = self._req("POST", "/api/peers", {"alias": "LeadBot", "role": "peer", "summary": "CLI"})
        bot_id = bot["id"]

        # Open peer SSE stream before firing interrupt
        events: list[dict] = []
        ready = threading.Event()
        stop = threading.Event()

        def _read_sse() -> None:
            req = urllib.request.Request(
                f"{self.base}/events?id={bot_id}",
                headers={"Authorization": f"Bearer {TOKEN}", "Accept": "text/event-stream"},
            )
            try:
                with urllib.request.urlopen(req, timeout=5.0) as resp:
                    ready.set()
                    ev_name = ""
                    for raw in resp:
                        if stop.is_set():
                            break
                        line = raw.decode("utf-8", errors="replace").strip()
                        if line.startswith("event:"):
                            ev_name = line[6:].strip()
                        elif line.startswith("data:") and ev_name == "wake":
                            events.append(json.loads(line[5:].strip()))
                            break
            except Exception:
                ready.set()

        t = threading.Thread(target=_read_sse, daemon=True)
        t.start()
        ready.wait(timeout=3.0)

        code, res = self._req(
            "POST",
            f"/api/peers/{bot_id}/interrupt",
            {"room_id": f"direct:{bot_id}", "reason": "user_stop"},
        )
        self.assertEqual(code, 200)
        self.assertTrue(res["ok"])
        self.assertEqual(res["peer_id"], bot_id)
        self.assertEqual(res["seq"], 1)

        t.join(timeout=3.0)
        stop.set()
        self.assertTrue(events, "Expected interrupt wake event on peer SSE")
        self.assertEqual(events[0]["type"], "interrupt")
        self.assertEqual(events[0]["peer_id"], bot_id)
        self.assertEqual(events[0]["seq"], 1)

        # Polling also surfaces interrupt_seq
        p_code, poll_res = self._req("POST", "/poll-messages", {"id": bot_id})
        self.assertEqual(p_code, 200)
        self.assertEqual(poll_res.get("interrupt_seq"), 1)
        self.assertTrue(poll_res.get("interrupt_requested_at"))

    def test_delete_message_cancels_undelivered_and_rejects_delivered_with_409(self) -> None:
        _, bot = self._req("POST", "/api/peers", {"alias": "QueueBot", "role": "peer", "summary": "Bot"})
        bot_id = bot["id"]

        # Send 2 messages to QueueBot
        c1, m1 = self._req("POST", "/api/messages", {"to_id": bot_id, "text": "첫 번째 취소할 메시지"})
        c2, m2 = self._req("POST", "/api/messages", {"to_id": bot_id, "text": "두 번째 유지할 메시지"})
        self.assertEqual(c1, 201)
        self.assertEqual(c2, 201)
        id1 = m1["id"]
        id2 = m2["id"]

        # Cancel message 1 while still undelivered -> 200 OK
        del_code, del_res = self._req("DELETE", f"/api/messages/{id1}")
        self.assertEqual(del_code, 200)
        self.assertTrue(del_res["ok"])
        self.assertEqual(del_res["id"], id1)

        # Cancelling again -> 404
        again_code, _ = self._req("DELETE", f"/api/messages/{id1}")
        self.assertEqual(again_code, 404)

        # Bot polls -> only receives message 2 (now marked delivered)
        _, polled = self._req("POST", "/poll-messages", {"id": bot_id})
        self.assertEqual([m["id"] for m in polled["messages"]], [id2])

        # Attempting to cancel already-delivered message 2 -> 409 Conflict
        conf_code, conf_res = self._req("DELETE", f"/api/messages/{id2}")
        self.assertEqual(conf_code, 409)
        self.assertEqual(conf_res.get("error"), "already_delivered")

    def test_literal_backslash_n_is_unescaped_while_preserving_code_and_windows_paths(self) -> None:
        _, bot = self._req("POST", "/api/peers", {"alias": "MacRep", "role": "openbot", "summary": "Bot"})
        bot_id = bot["id"]
        raw_text = (
            '사실이야, 확인했어.\\n\\n- 항목 1\\n- 항목 2\\n'
            '경로 C:\\new\\notes.txt 와 코드 `a\\nb` 및 "\\n" 는 유지'
        )
        code, _ = self._req("POST", "/api/messages", {"to_id": bot_id, "text": raw_text})
        self.assertEqual(code, 201)
        _, msgs = self._req("GET", f"/api/messages?room_id=direct:{bot_id}&limit=5")
        stored = msgs["messages"][0]["text"]
        self.assertIn("확인했어.\n\n- 항목 1\n- 항목 2\n", stored)
        self.assertIn("C:\\new\\notes.txt", stored)
        self.assertIn("`a\\nb`", stored)
        self.assertIn('"\\n"', stored)

    def test_wake_without_hook_returns_friendly_200_and_restore_preserves_mcp_and_wake_hook(self) -> None:
        # 1) Create an offline peer with no wake hook -> POST /wake returns 200 with clear guidance (not HTTP 400)
        _, offline_bot = self._req("POST", "/api/peers", {"alias": "OfflineNoHook", "role": "peer", "summary": "Bot"})
        oid = offline_bot["id"]
        wake_code, wake_res = self._req("POST", f"/api/peers/{oid}/wake", {})
        self.assertEqual(wake_code, 200)
        self.assertFalse(wake_res["ok"])
        self.assertEqual(wake_res["status"], "no_wake_hook")
        self.assertTrue(wake_res.get("detail"))

        # 2) Create an MCP service bot (like Pickle McpDemoBot), delete with force=1, restore -> comes back online immediately
        c_svc, svc_bot = self._req(
            "POST",
            "/api/peers",
            {
                "alias": "McpDemoBotTest",
                "kind": "service",
                "role": "pickle",
                "summary": "Pickle",
                "service_config": {"adapter": "mcp", "provider": "pickle", "endpoint": "https://pickle.com/"},
            },
        )
        self.assertEqual(c_svc, 201)
        sid = svc_bot["id"]
        del_c, _ = self._req("DELETE", f"/api/peers/{sid}?force=1")
        self.assertEqual(del_c, 200)
        res_c, restored = self._req("POST", f"/api/peers/deleted/{sid}/restore", {})
        self.assertEqual(res_c, 201)
        self.assertEqual(restored["status"], "online")

        # 3) Peer with wake hook survives delete -> restore with wake hook intact
        put_c, wh = self._req(
            "PUT",
            f"/api/peers/{oid}/wake",
            {"kind": "ssh", "target": "opc@example.com:2222", "command": "true"},
        )
        self.assertEqual(put_c, 200)
        self.assertTrue(wh["configured"])
        self._req("DELETE", f"/api/peers/{oid}?force=1")
        self._req("POST", f"/api/peers/deleted/{oid}/restore", {})
        get_c, restored_wh = self._req("GET", f"/api/peers/{oid}/wake")
        self.assertEqual(get_c, 200)
        self.assertTrue(restored_wh["configured"])
        self.assertEqual(restored_wh["kind"], "ssh")


if __name__ == "__main__":
    unittest.main()
