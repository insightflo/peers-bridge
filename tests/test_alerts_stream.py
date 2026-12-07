from __future__ import annotations

import json
import os
import queue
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
TOKEN = "test-alerts-stream-token"


def _free_port() -> int:
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        return int(sock.getsockname()[1])


class SSEClient:
    def __init__(self, url: str, headers: dict[str, str] | None = None) -> None:
        req = urllib.request.Request(url, headers=headers or {})
        self.resp = urllib.request.urlopen(req, timeout=5.0)
        self.events: queue.Queue[tuple[str, dict, int]] = queue.Queue()
        self._closed = False
        self._thread = threading.Thread(target=self._reader, daemon=True)
        self._thread.start()

    def _reader(self) -> None:
        event_name = ""
        data_lines: list[str] = []
        raw_len = 0
        try:
            while not self._closed:
                raw = self.resp.readline()
                if not raw:
                    break
                line = raw.decode("utf-8", errors="replace").rstrip("\r\n")
                if not line:
                    if event_name or data_lines:
                        raw_data = "\n".join(data_lines)
                        try:
                            payload = json.loads(raw_data) if raw_data else {}
                        except Exception:
                            payload = {"raw": raw_data}
                        self.events.put((event_name or "message", payload, raw_len))
                    event_name = ""
                    data_lines = []
                    raw_len = 0
                    continue
                if line.startswith(":"):
                    continue
                raw_len += len(raw)
                if line.startswith("event:"):
                    event_name = line[6:].strip()
                elif line.startswith("data:"):
                    data_lines.append(line[5:].lstrip())
        except Exception:
            pass

    def next_event(self, timeout: float = 3.0) -> tuple[str, dict, int]:
        return self.events.get(timeout=timeout)

    def assert_no_event(self, wait_s: float = 0.35) -> None:
        try:
            ev = self.events.get(timeout=wait_s)
            raise AssertionError(f"Expected no SSE event, but received: {ev[0]} {ev[1]}")
        except queue.Empty:
            return

    def close(self) -> None:
        self._closed = True
        try:
            self.resp.close()
        except Exception:
            pass


class AlertsStreamTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.db_path = Path(self.tmp.name) / "peers.db"
        self.port = _free_port()
        self.base = f"http://127.0.0.1:{self.port}"
        self._streams: list[SSEClient] = []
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
        for s in self._streams:
            s.close()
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

    def _open_sse(self, path: str, *, query_auth: bool = False) -> SSEClient:
        if query_auth:
            sep = "&" if "?" in path else "?"
            url = f"{self.base}{path}{sep}token={TOKEN}"
            client = SSEClient(url)
        else:
            client = SSEClient(f"{self.base}{path}", headers={"Authorization": f"Bearer {TOKEN}"})
        self._streams.append(client)
        return client

    def _register_bot(self, name: str, pid: int) -> str:
        status, reg = self._req(
            "POST",
            "/register",
            {
                "pid": pid,
                "cwd": "/tmp",
                "git_root": None,
                "tty": None,
                "summary": f"{name} worker",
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

    def test_alert_init_payload_and_no_snapshot(self) -> None:
        human_id = self._create_human()
        bot_id = self._register_bot("InitBot", pid=4101)

        status, sent = self._req(
            "POST",
            "/send-message",
            {"from_id": bot_id, "to_id": "human", "text": "initial ping"},
        )
        self.assertEqual(status, 200)
        self.assertTrue(sent["ok"])

        status, created_task = self._req(
            "POST",
            "/api/tasks",
            {"title": "Pending Review Task", "assignees": [bot_id], "status": "review"},
        )
        self.assertEqual(status, 201)
        task_id = created_task["task"]["id"]

        alert_stream = self._open_sse("/api/stream?mode=alerts", query_auth=True)
        ev_name, payload, raw_len = alert_stream.next_event()
        self.assertEqual(ev_name, "alert_init")
        self.assertLess(raw_len, 1024, f"alert_init payload should be tiny (<1KB), got {raw_len} bytes")
        self.assertEqual(set(payload.keys()), {"peers", "latest_message_id", "review_task_ids"})
        self.assertGreaterEqual(payload["latest_message_id"], 1)
        self.assertIn(task_id, payload["review_task_ids"])

        peers_by_id = {p["id"]: p for p in payload["peers"]}
        self.assertIn(bot_id, peers_by_id)
        self.assertIn(human_id, peers_by_id)
        self.assertEqual(set(peers_by_id[bot_id].keys()), {"id", "role", "notify_muted"})
        self.assertIs(peers_by_id[bot_id]["notify_muted"], False)
        self.assertEqual(peers_by_id[human_id]["role"], "human")

        # No snapshot frame follows alert_init
        alert_stream.assert_no_event(0.35)

        # Standard /api/stream (without mode=alerts) remains completely unchanged
        dash_stream = self._open_sse("/api/stream")
        dash_ev, dash_payload, _ = dash_stream.next_event()
        self.assertEqual(dash_ev, "snapshot")
        self.assertIn("peers", dash_payload)
        self.assertIn("recent_messages", dash_payload)

    def test_heartbeats_and_activity_emit_no_alert_frames(self) -> None:
        bot_id = self._register_bot("QuietHeartbeatBot", pid=4201)

        alert_stream = self._open_sse("/api/stream?mode=alerts")
        ev_name, _, _ = alert_stream.next_event()
        self.assertEqual(ev_name, "alert_init")

        dash_stream = self._open_sse("/api/stream")
        dash_ev, _, _ = dash_stream.next_event()
        self.assertEqual(dash_ev, "snapshot")

        # Heartbeat, activity changes, summary updates, and non-alert peer patch
        status, hb = self._req("POST", "/heartbeat", {"id": bot_id, "activity": "working", "activity_detail": "compiling"})
        self.assertEqual(status, 200)
        self.assertTrue(hb["ok"])

        status, act = self._req("POST", "/activity", {"id": bot_id, "activity": "idle", "activity_detail": ""})
        self.assertEqual(status, 200)
        self.assertTrue(act["ok"])

        status, _ = self._req("POST", "/set-summary", {"id": bot_id, "summary": "new summary"})
        self.assertEqual(status, 200)

        status, _ = self._req("PATCH", f"/api/peers/{bot_id}", {"summary": "patched summary"})
        self.assertEqual(status, 200)

        # Dashboard stream receives snapshots for those updates...
        dash_update_ev, _, _ = dash_stream.next_event()
        self.assertEqual(dash_update_ev, "snapshot")

        # ...while alerts stream receives ZERO frames!
        alert_stream.assert_no_event(0.4)

    def test_bot_to_human_message_and_notify_muted_suppression(self) -> None:
        human_id = self._create_human()
        alpha_id = self._register_bot("AlphaBot", pid=4301)
        beta_id = self._register_bot("BetaBot", pid=4302)

        alert_stream = self._open_sse("/api/stream?mode=alerts")
        ev_name, _, _ = alert_stream.next_event()
        self.assertEqual(ev_name, "alert_init")

        # Human -> bot must NOT emit to alerts stream
        status, _ = self._req("POST", "/send-message", {"from_id": human_id, "to_id": alpha_id, "text": "please run check"})
        self.assertEqual(status, 200)
        alert_stream.assert_no_event(0.3)

        # Bot -> bot must NOT emit to alerts stream
        status, _ = self._req("POST", "/send-message", {"from_id": alpha_id, "to_id": beta_id, "text": "peer chatter"})
        self.assertEqual(status, 200)
        alert_stream.assert_no_event(0.3)

        # Bot -> human MUST emit event: message
        status, _ = self._req("POST", "/send-message", {"from_id": alpha_id, "to_id": "human", "text": "build succeeded"})
        self.assertEqual(status, 200)
        msg_ev, msg_payload, _ = alert_stream.next_event()
        self.assertEqual(msg_ev, "message")
        self.assertEqual(msg_payload["from_id"], alpha_id)
        self.assertEqual(msg_payload["to_id"], human_id)
        self.assertEqual(msg_payload["text"], "build succeeded")

        # Mute AlphaBot notifications -> emits event: alert_peers with notify_muted=True
        status, patched = self._req("PATCH", f"/api/peers/{alpha_id}", {"notify_muted": True})
        self.assertEqual(status, 200)
        self.assertIs(patched["notify_muted"], True)

        peers_ev, peers_payload, _ = alert_stream.next_event()
        self.assertEqual(peers_ev, "alert_peers")
        peers_map = {p["id"]: p for p in peers_payload["peers"]}
        self.assertIs(peers_map[alpha_id]["notify_muted"], True)
        self.assertIs(peers_map[beta_id]["notify_muted"], False)

        # Subsequent bot -> human message from muted AlphaBot must NOT emit to alerts stream
        status, sent = self._req("POST", "/send-message", {"from_id": alpha_id, "to_id": "human", "text": "muted status update"})
        self.assertEqual(status, 200)
        self.assertTrue(sent["ok"])
        alert_stream.assert_no_event(0.35)

        # Unmuted BetaBot still emits event: message
        status, _ = self._req("POST", "/send-message", {"from_id": beta_id, "to_id": "human", "text": "beta alert"})
        self.assertEqual(status, 200)
        beta_ev, beta_payload, _ = alert_stream.next_event()
        self.assertEqual(beta_ev, "message")
        self.assertEqual(beta_payload["from_id"], beta_id)
        self.assertEqual(beta_payload["text"], "beta alert")

    def test_task_review_emits_alert_and_peer_lifecycle_emits_alert_peers(self) -> None:
        self._create_human()
        worker_id = self._register_bot("ReviewWorker", pid=4401)

        alert_stream = self._open_sse("/api/stream?mode=alerts")
        ev_name, _, _ = alert_stream.next_event()
        self.assertEqual(ev_name, "alert_init")

        status, created = self._req(
            "POST",
            "/api/tasks",
            {"title": "Release Checklist", "assignees": [worker_id], "status": "in_progress"},
        )
        self.assertEqual(status, 201)
        task_id = created["task"]["id"]

        # Transitioning task to review by a bot emits event: task_review
        status, patched = self._req(
            "PATCH",
            f"/api/tasks/{task_id}",
            {"status": "review", "by": worker_id},
        )
        self.assertEqual(status, 200)
        self.assertEqual(patched["status"], "review")

        rev_ev, rev_payload, _ = alert_stream.next_event()
        self.assertEqual(rev_ev, "task_review")
        self.assertEqual(rev_payload["id"], task_id)
        self.assertEqual(rev_payload["title"], "Release Checklist")
        self.assertEqual(rev_payload["assignees"], [worker_id])

        # Muting the worker suppresses task_review alerts for tasks it moves to review
        status, _ = self._req("PATCH", f"/api/peers/{worker_id}", {"notify_muted": True})
        self.assertEqual(status, 200)
        muted_ev, _, _ = alert_stream.next_event()
        self.assertEqual(muted_ev, "alert_peers")

        status, created2 = self._req(
            "POST",
            "/api/tasks",
            {"title": "Muted Task", "assignees": [worker_id], "status": "in_progress"},
        )
        self.assertEqual(status, 201)
        task2_id = created2["task"]["id"]
        status, _ = self._req(
            "PATCH",
            f"/api/tasks/{task2_id}",
            {"status": "review", "by": worker_id},
        )
        self.assertEqual(status, 200)
        alert_stream.assert_no_event(0.35)

        # Creating, deleting, and restoring a managed peer emits alert_peers
        status, managed = self._req("POST", "/api/peers", {"alias": "TempBot", "role": "peer"})
        self.assertEqual(status, 201)
        managed_id = managed["id"]
        ev_add, add_payload, _ = alert_stream.next_event()
        self.assertEqual(ev_add, "alert_peers")
        self.assertTrue(any(p["id"] == managed_id for p in add_payload["peers"]))

        status, _ = self._req("DELETE", f"/api/peers/{managed_id}?force=1")
        self.assertEqual(status, 200)
        ev_del, del_payload, _ = alert_stream.next_event()
        self.assertEqual(ev_del, "alert_peers")
        self.assertFalse(any(p["id"] == managed_id for p in del_payload["peers"]))

        status, restored = self._req("POST", f"/api/peers/deleted/{managed_id}/restore", {})
        self.assertEqual(status, 201)
        ev_res, res_payload, _ = alert_stream.next_event()
        self.assertEqual(ev_res, "alert_peers")
        self.assertTrue(any(p["id"] == restored["id"] for p in res_payload["peers"]))


if __name__ == "__main__":
    unittest.main()
