from __future__ import annotations

import json
import os
import queue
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
from typing import Any, Callable

REPO_ROOT = Path(__file__).resolve().parents[1]
BROKER_PATH = REPO_ROOT / "broker.remote-hub.ts"
TOKEN = "test-degraded-reconnect-token"
LIVE_PID = os.getpid()


def _free_port() -> int:
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        return int(sock.getsockname()[1])


class SSEReader:
    def __init__(self, url: str, token: str = TOKEN) -> None:
        self.url = url
        self.token = token
        self.events: queue.Queue[tuple[str, str]] = queue.Queue()
        self.ready = threading.Event()
        self.stop = threading.Event()
        self.thread = threading.Thread(target=self._run, daemon=True)

    def start(self) -> None:
        self.thread.start()
        if not self.ready.wait(timeout=5.0):
            raise AssertionError(f"SSE stream did not connect: {self.url}")

    def _run(self) -> None:
        req = urllib.request.Request(
            self.url,
            headers={"Authorization": f"Bearer {self.token}", "Accept": "text/event-stream"},
            method="GET",
        )
        try:
            with urllib.request.urlopen(req, timeout=8.0) as resp:
                self.ready.set()
                event_name = "message"
                data_lines: list[str] = []
                while not self.stop.is_set():
                    raw = resp.readline()
                    if not raw:
                        break
                    line = raw.decode("utf-8", errors="replace").rstrip("\r\n")
                    if line == "":
                        if data_lines:
                            self.events.put((event_name, "\n".join(data_lines)))
                        event_name = "message"
                        data_lines = []
                    elif line.startswith("event:"):
                        event_name = line[6:].strip()
                    elif line.startswith("data:"):
                        data_lines.append(line[5:].strip())
        except Exception as exc:
            if not self.stop.is_set():
                self.events.put(("error", str(exc)))
        finally:
            self.ready.set()

    def wait_event(
        self,
        wanted: str,
        predicate: Callable[[Any], bool] | None = None,
        timeout: float = 5.0,
    ) -> Any:
        deadline = time.time() + timeout
        while time.time() < deadline:
            remaining = max(0.05, deadline - time.time())
            try:
                name, data = self.events.get(timeout=remaining)
            except queue.Empty as exc:
                raise AssertionError(f"timed out waiting for SSE event {wanted}") from exc
            self.assert_not_error(name, data)
            if name != wanted:
                continue
            try:
                payload = json.loads(data)
            except Exception:
                payload = data
            if predicate is None or predicate(payload):
                return payload
        raise AssertionError(f"timed out waiting for SSE event {wanted}")

    @staticmethod
    def assert_not_error(name: str, data: str) -> None:
        if name == "error":
            raise AssertionError(f"SSE reader failed: {data}")

    def close(self) -> None:
        self.stop.set()


class BrokerDegradedReconnectTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.db_path = Path(self.tmp.name) / "peers.db"
        self.proc: subprocess.Popen[str] | None = None
        self._start_broker()

    def tearDown(self) -> None:
        self._stop_broker()
        self.tmp.cleanup()

    def _start_broker(self) -> None:
        self.port = _free_port()
        self.base = f"http://127.0.0.1:{self.port}"
        env = os.environ.copy()
        env.update(
            {
                "CLAUDE_PEERS_PORT": str(self.port),
                "CLAUDE_PEERS_HOST": "127.0.0.1",
                "CLAUDE_PEERS_DB": str(self.db_path),
                "CLAUDE_PEERS_HUB_TOKEN": TOKEN,
                "CLAUDE_PEERS_STALE_TIMEOUT_MS": "60000",
            }
        )
        self.proc = subprocess.Popen(
            ["bun", str(BROKER_PATH)],
            cwd=REPO_ROOT,
            env=env,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        )
        deadline = time.time() + 10.0
        while time.time() < deadline:
            if self.proc.poll() is not None:
                stdout, stderr = self.proc.communicate()
                self.fail(f"broker exited early\nstdout={stdout}\nstderr={stderr}")
            try:
                with urllib.request.urlopen(f"{self.base}/health", timeout=0.5) as resp:
                    if resp.status == 200:
                        return
            except Exception:
                time.sleep(0.1)
        self.fail("broker did not become healthy")

    def _stop_broker(self) -> None:
        if self.proc and self.proc.poll() is None:
            self.proc.terminate()
            try:
                self.proc.communicate(timeout=3.0)
            except subprocess.TimeoutExpired:
                self.proc.kill()
                self.proc.communicate(timeout=3.0)
        self.proc = None

    def _req(
        self,
        method: str,
        path: str,
        body: dict | None = None,
        *,
        token: str | None = TOKEN,
        empty_post: bool = False,
    ) -> tuple[int, dict]:
        headers: dict[str, str] = {}
        if token is not None:
            headers["Authorization"] = f"Bearer {token}"
        data: bytes | None = None
        if body is not None:
            headers["Content-Type"] = "application/json"
            data = json.dumps(body).encode("utf-8")
        elif not empty_post and method in {"POST", "PATCH", "PUT"}:
            headers["Content-Type"] = "application/json"
        req = urllib.request.Request(f"{self.base}{path}", data=data, headers=headers, method=method)
        try:
            with urllib.request.urlopen(req, timeout=6.0) as resp:
                raw = resp.read().decode("utf-8", errors="replace")
                return resp.status, self._parse_json(raw)
        except urllib.error.HTTPError as exc:
            raw = exc.read().decode("utf-8", errors="replace")
            return exc.code, self._parse_json(raw)

    @staticmethod
    def _parse_json(raw: str) -> dict:
        try:
            parsed = json.loads(raw)
        except Exception:
            return {"raw": raw}
        return parsed if isinstance(parsed, dict) else {"value": parsed}

    def register_host(self) -> str:
        status, host = self._req(
            "POST",
            "/register",
            {
                "pid": LIVE_PID,
                "cwd": "/tmp/degraded-host",
                "git_root": None,
                "tty": None,
                "summary": "OpenBot host",
                "logical_name": "OpenBot-A1",
                "kind": "openbot-host",
                "agents": [{"id": "a1", "name": "오대표"}],
            },
        )
        self.assertEqual(status, 200, host)
        return host["id"]

    def create_child(self, host_id: str) -> str:
        status, child = self._req(
            "POST",
            "/api/peers",
            {
                "alias": "오대표",
                "kind": "openbot",
                "host_id": host_id,
                "agent_id": "a1",
                "summary": "managed openbot agent",
            },
        )
        self.assertEqual(status, 201, child)
        return child["id"]

    def snapshot_peers(self) -> dict[str, dict]:
        status, snap = self._req("GET", "/api/snapshot")
        self.assertEqual(status, 200, snap)
        return {peer["id"]: peer for peer in snap["peers"]}

    def wait_peer_sse_count(self, expected: int, timeout: float = 4.0) -> None:
        deadline = time.time() + timeout
        while time.time() < deadline:
            status, snap = self._req("GET", "/api/snapshot")
            self.assertEqual(status, 200, snap)
            if int(snap.get("hub", {}).get("sse_peer_clients", 0)) >= expected:
                return
            time.sleep(0.05)
        self.fail(f"timed out waiting for {expected} peer SSE subscriber(s)")

    def test_backend_health_columns_migrate_and_survive_restart(self) -> None:
        with sqlite3.connect(self.db_path) as conn:
            columns = {row[1] for row in conn.execute("PRAGMA table_info(peers)")}
        self.assertIn("backend_status", columns)
        self.assertIn("backend_error", columns)

        self._stop_broker()
        self._start_broker()

        with sqlite3.connect(self.db_path) as conn:
            columns = {row[1] for row in conn.execute("PRAGMA table_info(peers)")}
        self.assertIn("backend_status", columns)
        self.assertIn("backend_error", columns)

    def test_degraded_heartbeat_propagates_to_child_and_ok_clears_it(self) -> None:
        host_id = self.register_host()
        child_id = self.create_child(host_id)

        stream = SSEReader(f"{self.base}/api/stream")
        stream.start()
        try:
            stream.wait_event("snapshot")
            noisy_error = "backend unreachable Bearer super-secret-token\x00\x01 " + ("x" * 310)
            status, hb = self._req(
                "POST",
                "/heartbeat",
                {"id": host_id, "backend_status": "degraded", "backend_error": noisy_error},
            )
            self.assertEqual(status, 200, hb)
            self.assertTrue(hb["ok"])

            def degraded_snapshot(payload: Any) -> bool:
                peers = {p["id"]: p for p in payload.get("peers", [])}
                return peers.get(host_id, {}).get("backend_status") == "degraded"

            stream.wait_event("snapshot", degraded_snapshot)

            peers = self.snapshot_peers()
            self.assertEqual(peers[host_id]["backend_status"], "degraded")
            self.assertEqual(peers[child_id]["backend_status"], "degraded")
            self.assertEqual(peers[child_id]["backend_error"], peers[host_id]["backend_error"])
            self.assertLessEqual(len(peers[host_id]["backend_error"]), 300)
            self.assertNotIn("super-secret-token", peers[host_id]["backend_error"])
            self.assertNotIn("\x00", peers[host_id]["backend_error"])
            self.assertNotIn("\x01", peers[host_id]["backend_error"])

            # Older bridges omit backend_status entirely; that must preserve the stored health state.
            status, hb = self._req("POST", "/heartbeat", {"id": host_id})
            self.assertEqual(status, 200, hb)
            peers = self.snapshot_peers()
            self.assertEqual(peers[host_id]["backend_status"], "degraded")
            self.assertEqual(peers[child_id]["backend_status"], "degraded")

            status, hb = self._req("POST", "/heartbeat", {"id": host_id, "backend_status": "ok"})
            self.assertEqual(status, 200, hb)
            peers = self.snapshot_peers()
            self.assertEqual(peers[host_id]["backend_status"], "ok")
            self.assertIsNone(peers[host_id]["backend_error"])
            self.assertEqual(peers[child_id]["backend_status"], "ok")
            self.assertIsNone(peers[child_id]["backend_error"])
        finally:
            stream.close()

    def test_reconnect_endpoint_auth_mode_and_unknown_peer_validation(self) -> None:
        host_id = self.register_host()
        child_id = self.create_child(host_id)

        for path in (f"/api/peers/{child_id}/reconnect", f"/peers/{child_id}/reconnect"):
            status, res = self._req("POST", path, {"mode": "probe"}, token=None)
            self.assertEqual(status, 401, (path, res))

        status, res = self._req("POST", f"/api/peers/{child_id}/reconnect", {"mode": "repair"})
        self.assertEqual(status, 400, res)
        self.assertFalse(res["ok"])
        self.assertEqual(res["error"], "invalid_mode")

        status, res = self._req("POST", "/api/peers/no-such-peer/reconnect", {"mode": "probe"})
        self.assertEqual(status, 404, res)
        self.assertFalse(res["ok"])
        self.assertEqual(res["error"], "peer_not_found")

    def test_reconnect_sse_child_routing_alias_and_no_double_restart_on_heartbeat(self) -> None:
        host_id = self.register_host()
        child_id = self.create_child(host_id)

        stream = SSEReader(f"{self.base}/events?id={host_id}")
        stream.start()
        try:
            self.wait_peer_sse_count(1)

            status, res = self._req("POST", f"/api/peers/{child_id}/reconnect", {"mode": "restart"})
            self.assertEqual(status, 200, res)
            self.assertTrue(res["ok"])
            self.assertEqual(res["target_id"], host_id)
            self.assertEqual(res["requested_peer_id"], child_id)
            self.assertEqual(res["mode"], "restart")
            self.assertEqual(res["delivered_via"], "sse")
            self.assertGreater(int(res["seq"]), 1_000_000_000_000)

            payload = stream.wait_event("peer_reconnect_requested")
            self.assertEqual(payload["peer_id"], host_id)
            self.assertEqual(payload["requested_peer_id"], child_id)
            self.assertEqual(payload["mode"], "restart")
            self.assertEqual(payload["seq"], res["seq"])
            self.assertEqual(payload["requested_at"], res["requested_at"])

            # Critical anti-double-restart rule: SSE delivery must not leave a heartbeat fallback behind.
            status, hb = self._req("POST", "/heartbeat", {"id": host_id})
            self.assertEqual(status, 200, hb)
            self.assertNotIn("reconnect_requested", hb)

            # The non-/api alias accepts an empty body (default probe) and uses the same child->host routing.
            status, alias_res = self._req("POST", f"/peers/{child_id}/reconnect", empty_post=True)
            self.assertEqual(status, 200, alias_res)
            self.assertTrue(alias_res["ok"])
            self.assertEqual(alias_res["target_id"], host_id)
            self.assertEqual(alias_res["mode"], "probe")
            self.assertEqual(alias_res["delivered_via"], "sse")
            self.assertGreater(int(alias_res["seq"]), int(res["seq"]))

            alias_payload = stream.wait_event(
                "peer_reconnect_requested",
                lambda event: event.get("seq") == alias_res["seq"],
            )
            self.assertEqual(alias_payload["mode"], "probe")

            status, hb = self._req("POST", "/heartbeat", {"id": host_id})
            self.assertEqual(status, 200, hb)
            self.assertNotIn("reconnect_requested", hb)
        finally:
            stream.close()

    def test_reconnect_heartbeat_fallback_is_delivered_once(self) -> None:
        host_id = self.register_host()
        child_id = self.create_child(host_id)

        status, res = self._req("POST", f"/api/peers/{child_id}/reconnect", {"mode": "probe"})
        self.assertEqual(status, 200, res)
        self.assertTrue(res["ok"])
        self.assertEqual(res["target_id"], host_id)
        self.assertEqual(res["delivered_via"], "heartbeat_fallback")

        status, hb1 = self._req("POST", "/heartbeat", {"id": host_id})
        self.assertEqual(status, 200, hb1)
        self.assertTrue(hb1.get("reconnect_requested"))
        self.assertEqual(hb1["reconnect_mode"], "probe")
        self.assertEqual(hb1["reconnect_seq"], res["seq"])
        self.assertEqual(hb1["reconnect_requested_at"], res["requested_at"])

        status, hb2 = self._req("POST", "/heartbeat", {"id": host_id})
        self.assertEqual(status, 200, hb2)
        self.assertNotIn("reconnect_requested", hb2)


if __name__ == "__main__":
    unittest.main()
