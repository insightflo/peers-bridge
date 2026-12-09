"""Regression tests for cloud/MCP peer online revival and peers_client retries."""

from __future__ import annotations

import http.client
import json
import os
import shutil
import socket
import sqlite3
import subprocess
import tempfile
import threading
import time
import unittest
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path
from unittest import mock

REPO_ROOT = Path(__file__).resolve().parent.parent
BROKER_PATH = REPO_ROOT / "broker.remote-hub.ts"

import sys

if str(REPO_ROOT) not in sys.path:
    sys.path.insert(0, str(REPO_ROOT))

from peers_client import PeersClient


def _free_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as sock:
        sock.bind(("127.0.0.1", 0))
        return int(sock.getsockname()[1])


class _FakeResponse:
    def __init__(self, payload: dict):
        self.payload = payload

    def __enter__(self) -> "_FakeResponse":
        return self

    def __exit__(self, *_args) -> None:
        return None

    def read(self) -> bytes:
        return json.dumps(self.payload).encode("utf-8")


class SseCapture:
    """Small dashboard SSE reader used to prove broker snapshot broadcasts."""

    def __init__(self, base_url: str, token: str | None = None) -> None:
        parsed = urllib.parse.urlparse(base_url)
        conn_cls = http.client.HTTPSConnection if parsed.scheme == "https" else http.client.HTTPConnection
        self.conn = conn_cls(parsed.hostname, parsed.port, timeout=1.0)
        headers = {"Accept": "text/event-stream"}
        if token:
            headers["Authorization"] = f"Bearer {token}"
        self.conn.request("GET", "/api/stream", headers=headers)
        self.response = self.conn.getresponse()
        if self.response.status != 200:
            raise RuntimeError(f"SSE stream returned HTTP {self.response.status}")
        self.events: list[tuple[str, object]] = []
        self._lock = threading.Lock()
        self._stop = threading.Event()
        self._thread = threading.Thread(target=self._read_loop, daemon=True)
        self._thread.start()

    def _read_loop(self) -> None:
        current_event = ""
        data_lines: list[str] = []
        line = bytearray()
        while not self._stop.is_set():
            try:
                chunk = self.response.read(1)
            except (TimeoutError, socket.timeout):
                continue
            except Exception:
                return
            if not chunk:
                return
            if chunk != b"\n":
                line.extend(chunk)
                continue
            text = bytes(line).decode("utf-8", errors="replace")
            line.clear()
            if text.endswith("\r"):
                text = text[:-1]
            if text.startswith("event: "):
                current_event = text[len("event: "):]
            elif text.startswith("data: "):
                data_lines.append(text[len("data: "):])
            elif text == "":
                if data_lines:
                    raw_data = "\n".join(data_lines)
                    try:
                        parsed_data: object = json.loads(raw_data)
                    except json.JSONDecodeError:
                        parsed_data = raw_data
                    with self._lock:
                        self.events.append((current_event, parsed_data))
                current_event = ""
                data_lines = []

    def wait_for(self, event_name: str, predicate=None, timeout: float = 4.0):
        deadline = time.time() + timeout
        while time.time() < deadline:
            with self._lock:
                events = list(self.events)
            for name, data in events:
                if name != event_name:
                    continue
                try:
                    matched = predicate(data) if predicate else True
                except Exception:
                    matched = False
                if matched:
                    return data
            time.sleep(0.04)
        with self._lock:
            seen = len(self.events)
        raise AssertionError(f"timed out waiting for SSE event {event_name!r}; saw {seen} events")

    def close(self) -> None:
        self._stop.set()
        try:
            self.response.close()
        except Exception:
            pass
        try:
            self.conn.close()
        except Exception:
            pass
        self._thread.join(timeout=1.0)


class PeerEventsSse:
    """Small /events?id=<peer_id> SSE reader for testing peer presence & keepalive."""

    def __init__(self, base_url: str, peer_id: str, token: str | None = None) -> None:
        parsed = urllib.parse.urlparse(base_url)
        conn_cls = http.client.HTTPSConnection if parsed.scheme == "https" else http.client.HTTPConnection
        self.conn = conn_cls(parsed.hostname, parsed.port, timeout=1.0)
        headers = {"Accept": "text/event-stream"}
        if token:
            headers["Authorization"] = f"Bearer {token}"
        self.conn.request("GET", f"/events?id={urllib.parse.quote(peer_id)}", headers=headers)
        self.response = self.conn.getresponse()
        if self.response.status != 200:
            raise RuntimeError(f"/events returned HTTP {self.response.status}")
        self.lines: list[str] = []
        self._lock = threading.Lock()
        self._stop = threading.Event()
        self._thread = threading.Thread(target=self._read_loop, daemon=True)
        self._thread.start()

    def _read_loop(self) -> None:
        buf = bytearray()
        while not self._stop.is_set():
            try:
                chunk = self.response.read(1)
            except (TimeoutError, socket.timeout):
                continue
            except Exception:
                return
            if not chunk:
                return
            if chunk != b"\n":
                buf.extend(chunk)
                continue
            text = bytes(buf).decode("utf-8", errors="replace").rstrip("\r")
            buf.clear()
            if text:
                with self._lock:
                    self.lines.append(text)

    def wait_for_line(self, needle: str, *, min_count: int = 1, timeout: float = 4.0) -> list[str]:
        deadline = time.time() + timeout
        while time.time() < deadline:
            with self._lock:
                matches = [line for line in self.lines if needle in line]
            if len(matches) >= min_count:
                return matches
            time.sleep(0.03)
        with self._lock:
            seen = list(self.lines)
        raise AssertionError(f"timed out waiting for {min_count}x {needle!r} on /events; saw {seen!r}")

    def close(self) -> None:
        self._stop.set()
        try:
            self.response.close()
        except Exception:
            pass
        try:
            self.conn.close()
        except Exception:
            pass
        self._thread.join(timeout=1.0)


class BrokerHarness:
    def __init__(self, token: str | None, *, extra_env: dict[str, str] | None = None) -> None:
        self.token = token
        self.extra_env = dict(extra_env or {})
        self.tmp = Path(tempfile.mkdtemp(prefix="peers-cloud-test-"))
        self.port = _free_port()
        self.base = f"http://127.0.0.1:{self.port}"
        self.db_path = self.tmp / "peers.db"
        self.proc: subprocess.Popen | None = None

    def start(self) -> None:
        env = os.environ.copy()
        env["CLAUDE_PEERS_HUB_TOKEN"] = self.token or ""
        env["CLAUDE_PEERS_HOST"] = "127.0.0.1"
        env["CLAUDE_PEERS_PORT"] = str(self.port)
        env["CLAUDE_PEERS_DB"] = str(self.db_path)
        env["CLAUDE_PEERS_ATTACHMENT_DIR"] = str(self.tmp / "attachments")
        env.update(self.extra_env)
        self.proc = subprocess.Popen(
            ["bun", str(BROKER_PATH)],
            cwd=str(REPO_ROOT),
            env=env,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
        )
        deadline = time.time() + 8.0
        while time.time() < deadline:
            if self.proc.poll() is not None:
                out, err = self.proc.communicate(timeout=2)
                raise RuntimeError(f"broker exited early ({self.proc.returncode}): {err.decode(errors='replace')}")
            try:
                with urllib.request.urlopen(f"{self.base}/health", timeout=0.5) as resp:
                    if json.loads(resp.read().decode()).get("status") == "ok":
                        return
            except Exception:
                time.sleep(0.06)
        raise RuntimeError("broker did not become healthy")

    def stop(self) -> None:
        if self.proc and self.proc.poll() is None:
            self.proc.terminate()
            try:
                self.proc.wait(timeout=2)
            except subprocess.TimeoutExpired:
                self.proc.kill()
                self.proc.wait(timeout=2)
        if self.proc:
            for pipe in (self.proc.stdout, self.proc.stderr):
                try:
                    if pipe:
                        pipe.close()
                except Exception:
                    pass
        shutil.rmtree(self.tmp, ignore_errors=True)

    def request(self, method: str, path: str, payload: dict | None = None, expected: int | None = 200):
        data = json.dumps(payload).encode("utf-8") if payload is not None else None
        headers = {"Content-Type": "application/json"}
        if self.token:
            headers["Authorization"] = f"Bearer {self.token}"
        req = urllib.request.Request(f"{self.base}{path}", data=data, headers=headers, method=method)
        try:
            with urllib.request.urlopen(req, timeout=5) as resp:
                raw = resp.read().decode("utf-8")
                status = resp.status
                parsed = json.loads(raw) if raw.strip() else {}
        except urllib.error.HTTPError as exc:
            raw = exc.read().decode("utf-8", errors="replace")
            status = exc.code
            try:
                parsed = json.loads(raw) if raw.strip() else {}
            except json.JSONDecodeError:
                parsed = {"raw": raw}
        if expected is not None:
            self_assert_status_equal(status, expected, parsed)
        return status, parsed

    def post(self, path: str, payload: dict, expected: int | None = 200):
        return self.request("POST", path, payload, expected)

    def get_json(self, path: str, expected: int | None = 200):
        return self.request("GET", path, None, expected)[1]

    def create_service_peer(self, alias: str, *, adapter: str = "web", provider: str = "muse", summary: str = "") -> dict:
        service_config: dict = {"adapter": adapter, "provider": provider}
        if adapter != "mcp":
            service_config["endpoint"] = "https://muse.ai/"
            service_config["driver"] = "auto"
        status, peer = self.post(
            "/api/peers",
            {
                "kind": "service",
                "alias": alias,
                "role": provider,
                "summary": summary,
                "service_config": service_config,
            },
            expected=201,
        )
        self_assert_status_equal(status, 201, peer)
        return peer

    def peer(self, peer_id: str) -> dict:
        peers = self.get_json("/api/peers")["peers"]
        matches = [p for p in peers if p["id"] == peer_id]
        if not matches:
            raise AssertionError(f"peer {peer_id} not found in /api/peers")
        return matches[0]

    def peers(self) -> list[dict]:
        return list(self.get_json("/api/peers")["peers"])

    def db_one(self, sql: str, params: tuple = ()) -> tuple | None:
        conn = sqlite3.connect(self.db_path)
        try:
            return conn.execute(sql, params).fetchone()
        finally:
            conn.close()

    def db_execute(self, sql: str, params: tuple = ()) -> None:
        conn = sqlite3.connect(self.db_path)
        try:
            conn.execute(sql, params)
            conn.commit()
        finally:
            conn.close()


def self_assert_status_equal(actual: int, expected: int, payload: object) -> None:
    if actual != expected:
        raise AssertionError(f"expected HTTP {expected}, got {actual}: {payload}")


class CloudPeerOnlineLiveTests(unittest.TestCase):
    def start_hub(self, token: str | None = "cloud-test-token", *, extra_env: dict[str, str] | None = None) -> BrokerHarness:
        hub = BrokerHarness(token, extra_env=extra_env)
        hub.start()
        self.addCleanup(hub.stop)
        return hub

    def create_client_with_saved_peer(self, hub: BrokerHarness, peer_id: str, name: str = "Muse") -> PeersClient:
        state_dir = hub.tmp / f"state-{name}"
        state_dir.mkdir(parents=True, exist_ok=True)
        (state_dir / "state.json").write_text(
            json.dumps({"peer_id": peer_id, "alias": name, "inbox_index": {}}),
            encoding="utf-8",
        )
        return PeersClient(
            hub.base,
            hub.token or "",
            name=name,
            state_dir=state_dir,
            retry_delays=(0.0, 0.0),
        )

    @staticmethod
    def _snapshot_has_cloud_online_peer(snapshot: dict, peer_id: str) -> bool:
        for peer in snapshot.get("peers", []):
            if peer.get("id") != peer_id:
                continue
            return peer.get("status") == "online" and bool((peer.get("service_config") or {}).get("cloud_connected"))
        return False

    def test_cloud_heartbeat_revives_offline_web_peer_and_broadcasts_snapshot(self) -> None:
        hub = self.start_hub()
        muse = hub.create_service_peer("뮤즈", summary="Dashboard Muse")
        stream = SseCapture(hub.base, hub.token)
        self.addCleanup(stream.close)
        stream.wait_for("snapshot")

        status, hb = hub.post("/heartbeat", {"id": muse["id"], "bridge_mode": "cloud"})
        self.assertEqual(status, 200)
        self.assertTrue(hb["ok"])
        self.assertNotIn("reregister", hb)

        peer = hub.peer(muse["id"])
        self.assertEqual(peer["status"], "online")
        self.assertTrue(peer["service_config"]["cloud_connected"])
        self.assertEqual(hub.db_one("SELECT cloud_connected FROM service_bots WHERE peer_id = ?", (muse["id"],)), (1,))
        snap = stream.wait_for(
            "snapshot",
            lambda data: self._snapshot_has_cloud_online_peer(data, muse["id"]),
        )
        self.assertTrue(self._snapshot_has_cloud_online_peer(snap, muse["id"]))

    def test_peers_client_ensure_online_reuses_saved_peer_id_without_duplicate(self) -> None:
        hub = self.start_hub()
        muse = hub.create_service_peer("뮤즈", summary="Dashboard Muse")
        client = self.create_client_with_saved_peer(hub, muse["id"], name="Muse")

        self.assertEqual(client.ensure_online(), muse["id"])
        peers = hub.peers()
        self.assertEqual(len(peers), 1)
        self.assertEqual(peers[0]["id"], muse["id"])
        self.assertEqual(peers[0]["alias"], "뮤즈")
        self.assertEqual(peers[0]["status"], "online")
        self.assertTrue(peers[0]["service_config"]["cloud_connected"])

    def test_non_cloud_heartbeat_on_offline_peer_still_requires_reregister(self) -> None:
        hub = self.start_hub()
        muse = hub.create_service_peer("뮤즈")

        status, hb = hub.post("/heartbeat", {"id": muse["id"]})
        self.assertEqual(status, 200)
        self.assertFalse(hb["ok"])
        self.assertTrue(hb["reregister"])
        self.assertEqual(hub.peer(muse["id"])["status"], "offline")

    def test_mcp_request_revives_offline_mcp_peer_and_broadcasts_snapshot(self) -> None:
        hub = self.start_hub()
        pickle = hub.create_service_peer("피클", adapter="mcp", provider="pickle")
        stream = SseCapture(hub.base, hub.token)
        self.addCleanup(stream.close)
        stream.wait_for("snapshot")

        payload = {"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2025-03-26"}}
        status, res = hub.post(f"/mcp?peer={urllib.parse.quote(pickle['id'])}", payload)
        self.assertEqual(status, 200)
        self.assertEqual(res["result"]["serverInfo"]["name"], "peers-bridge")

        peer = hub.peer(pickle["id"])
        self.assertEqual(peer["status"], "online")
        self.assertTrue(peer["service_config"]["cloud_connected"])
        stream.wait_for("snapshot", lambda data: self._snapshot_has_cloud_online_peer(data, pickle["id"]))

    def test_send_message_and_poll_messages_revive_cloud_peer(self) -> None:
        hub = self.start_hub()
        _, human = hub.post("/api/peers", {"alias": "CEO", "role": "human"}, expected=201)

        sender = hub.create_service_peer("SendMuse")
        status, sent = hub.post(
            "/send-message",
            {"from_id": sender["id"], "to_id": human["id"], "text": "cloud send revival", "bridge_mode": "cloud"},
        )
        self.assertEqual(status, 200)
        self.assertTrue(sent["ok"])
        sender_after = hub.peer(sender["id"])
        self.assertEqual(sender_after["status"], "online")
        self.assertTrue(sender_after["service_config"]["cloud_connected"])

        poller = hub.create_service_peer("PollMuse")
        status, polled = hub.post("/poll-messages", {"id": poller["id"], "bridge_mode": "cloud"})
        self.assertEqual(status, 200)
        self.assertIn("messages", polled)
        poller_after = hub.peer(poller["id"])
        self.assertEqual(poller_after["status"], "online")
        self.assertTrue(poller_after["service_config"]["cloud_connected"])

    def test_register_after_heartbeat_readopts_online_cloud_peer_id_without_duplicate(self) -> None:
        hub = self.start_hub()
        muse = hub.create_service_peer("뮤즈", summary="Dashboard-owned Muse summary")
        client = self.create_client_with_saved_peer(hub, muse["id"], name="Muse")

        self.assertEqual(client.ensure_online(), muse["id"])
        self.assertEqual(hub.peer(muse["id"])["status"], "online")
        self.assertEqual(client.register(), muse["id"])

        peers = hub.peers()
        self.assertEqual(len(peers), 1)
        self.assertEqual(peers[0]["id"], muse["id"])
        self.assertEqual(peers[0]["alias"], "뮤즈")
        self.assertEqual(peers[0]["summary"], "Dashboard-owned Muse summary")
        self.assertEqual(peers[0]["status"], "online")
        self.assertTrue(peers[0]["service_config"]["cloud_connected"])

    def test_local_no_token_hub_does_not_pid_kill_cloud_connected_peer(self) -> None:
        hub = self.start_hub(token=None)
        muse = hub.create_service_peer("뮤즈")
        status, hb = hub.post("/heartbeat", {"id": muse["id"], "bridge_mode": "cloud"})
        self.assertEqual(status, 200)
        self.assertTrue(hb["ok"])
        hub.db_execute("UPDATE peers SET pid = ? WHERE id = ?", (99_999_999, muse["id"]))

        peers = hub.peers()
        peer = next(p for p in peers if p["id"] == muse["id"])
        self.assertEqual(peer["status"], "online")
        self.assertTrue(peer["service_config"]["cloud_connected"])
        self.assertEqual(hub.db_one("SELECT pid, status FROM peers WHERE id = ?", (muse["id"],))[1], "online")

    def test_sse_events_revives_offline_web_and_mcp_peers_and_refreshes_last_seen_on_keepalive(self) -> None:
        hub = self.start_hub(
            extra_env={
                "CLAUDE_PEERS_SSE_KEEPALIVE_MS": "250",
                "CLAUDE_PEERS_STALE_TIMEOUT_MS": "500",
                "CLAUDE_PEERS_CLOUD_STALE_TIMEOUT_MS": "800",
            }
        )
        muse = hub.create_service_peer("뮤즈SSE", adapter="web", provider="muse")
        mcp_bot = hub.create_service_peer("피클SSE", adapter="mcp", provider="pickle")
        self.assertEqual(hub.peer(muse["id"])["status"], "offline")
        self.assertFalse(hub.peer(muse["id"])["service_config"]["cloud_connected"])
        self.assertEqual(hub.peer(mcp_bot["id"])["status"], "offline")

        dash = SseCapture(hub.base, hub.token)
        self.addCleanup(dash.close)
        dash.wait_for("snapshot")

        muse_sse = PeerEventsSse(hub.base, muse["id"], hub.token)
        self.addCleanup(muse_sse.close)
        muse_sse.wait_for_line(": connected")

        muse_after = hub.peer(muse["id"])
        self.assertEqual(muse_after["status"], "online")
        self.assertTrue(muse_after["service_config"]["cloud_connected"])
        self.assertEqual(hub.db_one("SELECT cloud_connected FROM service_bots WHERE peer_id = ?", (muse["id"],)), (1,))
        dash.wait_for("snapshot", lambda data: self._snapshot_has_cloud_online_peer(data, muse["id"]))

        first_seen = hub.db_one("SELECT last_seen FROM peers WHERE id = ?", (muse["id"],))[0]
        muse_sse.wait_for_line(": keepalive", min_count=1, timeout=3.0)
        # Wait briefly for SQLite write after keepalive enqueue
        deadline = time.time() + 1.5
        refreshed_seen = first_seen
        while time.time() < deadline:
            refreshed_seen = hub.db_one("SELECT last_seen FROM peers WHERE id = ?", (muse["id"],))[0]
            if refreshed_seen > first_seen:
                break
            time.sleep(0.03)
        self.assertGreater(refreshed_seen, first_seen, "SSE keepalive must refresh peers.last_seen")

        mcp_sse = PeerEventsSse(hub.base, mcp_bot["id"], hub.token)
        self.addCleanup(mcp_sse.close)
        mcp_sse.wait_for_line(": connected")
        mcp_after = hub.peer(mcp_bot["id"])
        self.assertEqual(mcp_after["status"], "online")
        self.assertTrue(mcp_after["service_config"]["cloud_connected"])

    def test_sse_events_exempts_active_subscriber_in_clean_stale_peers_and_expires_after_close(self) -> None:
        # Source/unit contract: cleanStalePeers() explicitly checks peerSubscribers
        broker_src = BROKER_PATH.read_text(encoding="utf-8")
        clean_start = broker_src.index("function cleanStalePeers()")
        clean_end = broker_src.index("function restoreRecentCloudPeers()", clean_start)
        clean_body = broker_src[clean_start:clean_end]
        self.assertIn("peerSubscribers.get(peer.id)", clean_body)

        hub = self.start_hub(
            extra_env={
                "CLAUDE_PEERS_SSE_KEEPALIVE_MS": "250",
                "CLAUDE_PEERS_STALE_TIMEOUT_MS": "400",
                "CLAUDE_PEERS_CLOUD_STALE_TIMEOUT_MS": "600",
            }
        )
        muse = hub.create_service_peer("뮤즈Alive", adapter="web", provider="muse")
        _, managed = hub.post("/api/peers", {"alias": "CliPeer", "role": "agent"}, expected=201)
        self.assertEqual(hub.peer(managed["id"])["status"], "offline")

        muse_sse = PeerEventsSse(hub.base, muse["id"], hub.token)
        self.addCleanup(muse_sse.close)
        muse_sse.wait_for_line(": connected")

        cli_sse = PeerEventsSse(hub.base, managed["id"], hub.token)
        self.addCleanup(cli_sse.close)
        cli_sse.wait_for_line(": connected")

        self.assertEqual(hub.peer(muse["id"])["status"], "online")
        self.assertEqual(hub.peer(managed["id"])["status"], "online")

        # Backdate last_seen far past both STALE_PEER_TIMEOUT_MS and CLOUD_PEER_STALE_TIMEOUT_MS.
        old_ts = "2020-01-01T00:00:00.000Z"
        hub.db_execute("UPDATE peers SET last_seen = ? WHERE id IN (?, ?)", (old_ts, muse["id"], managed["id"]))

        # /api/peers invokes cleanStalePeers(); active SSE subscribers MUST stay online.
        self.assertEqual(hub.peer(muse["id"])["status"], "online")
        self.assertEqual(hub.peer(managed["id"])["status"], "online")

        # Close both SSE streams; once disconnected, keepalive stops refreshing and cleanStalePeers() marks them offline.
        muse_sse.close()
        cli_sse.close()

        # Wait until broker cleans up peerSubscribers (via abort/cancel or failed keepalive write).
        deadline = time.time() + 3.0
        while time.time() < deadline:
            hub.db_execute("UPDATE peers SET last_seen = ? WHERE id IN (?, ?)", (old_ts, muse["id"], managed["id"]))
            if hub.peer(muse["id"])["status"] == "offline" and hub.peer(managed["id"])["status"] == "offline":
                break
            time.sleep(0.08)

        self.assertEqual(hub.peer(muse["id"])["status"], "offline")
        self.assertEqual(hub.peer(managed["id"])["status"], "offline")
        # Confirm keepalive timer is truly stopped and does not touch last_seen after close.
        time.sleep(0.4)
        self.assertEqual(hub.db_one("SELECT last_seen FROM peers WHERE id = ?", (muse["id"],))[0], old_ts)
        self.assertEqual(hub.db_one("SELECT last_seen FROM peers WHERE id = ?", (managed["id"],))[0], old_ts)


class PeersClientRetryTests(unittest.TestCase):
    def test_request_json_retries_only_transient_failures(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            client = PeersClient(
                "http://example.test",
                "token",
                "Muse",
                state_dir=Path(td),
                retry_delays=(0.0, 0.0),
            )

            with mock.patch.object(urllib.request, "urlopen") as urlopen_mock:
                urlopen_mock.side_effect = [
                    http.client.RemoteDisconnected("remote disconnected"),
                    _FakeResponse({"ok": True}),
                ]
                self.assertEqual(client.request_json("POST", "/heartbeat", {"id": "p"}), {"ok": True})
                self.assertEqual(urlopen_mock.call_count, 2)

            with mock.patch.object(urllib.request, "urlopen") as urlopen_mock:
                urlopen_mock.side_effect = [
                    urllib.error.HTTPError("http://example.test/heartbeat", 503, "unavailable", {}, None),
                    _FakeResponse({"ok": True}),
                ]
                self.assertEqual(client.request_json("POST", "/heartbeat", {"id": "p"}), {"ok": True})
                self.assertEqual(urlopen_mock.call_count, 2)

            for code in (409, 401):
                with self.subTest(code=code), mock.patch.object(urllib.request, "urlopen") as urlopen_mock:
                    urlopen_mock.side_effect = [
                        urllib.error.HTTPError("http://example.test/register", code, "client error", {}, None),
                    ]
                    with self.assertRaises(urllib.error.HTTPError) as ctx:
                        client.request_json("POST", "/register", {})
                    self.assertEqual(ctx.exception.code, code)
                    self.assertEqual(urlopen_mock.call_count, 1)


if __name__ == "__main__":
    unittest.main()
