from __future__ import annotations

import hashlib
import json
import os
import queue
import socket
import subprocess
import sys
import tempfile
import threading
import time
import unittest
import urllib.error
import urllib.request
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

REPO_ROOT = Path(__file__).resolve().parents[1]
if str(REPO_ROOT) not in sys.path:
    sys.path.insert(0, str(REPO_ROOT))

import herdr_bridge
import openbot_bridge
import service_bridge

BROKER_PATH = REPO_ROOT / "broker.remote-hub.ts"
HUB_VERSION = (REPO_ROOT / "VERSION").read_text(encoding="utf-8").strip()
TOKEN = "test-remote-update-token"


def _free_port() -> int:
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        return int(sock.getsockname()[1])


def _read_sse_first_event(url: str, headers: dict[str, str], out: queue.Queue[tuple[str, str]], stop: threading.Event) -> None:
    req = urllib.request.Request(url, headers=headers, method="GET")
    try:
        with urllib.request.urlopen(req, timeout=8) as resp:
            event_name = "message"
            data_lines: list[str] = []
            while not stop.is_set():
                raw = resp.readline()
                if not raw:
                    break
                line = raw.decode("utf-8", errors="replace").rstrip("\r\n")
                if line == "":
                    if data_lines:
                        data = "\n".join(data_lines)
                        out.put((event_name, data))
                        if event_name == "peer_update_requested":
                            return
                    event_name = "message"
                    data_lines = []
                elif line.startswith("event:"):
                    event_name = line[6:].strip()
                elif line.startswith("data:"):
                    data_lines.append(line[5:].strip())
    except Exception as exc:
        out.put(("error", str(exc)))


class BrokerRemotePeerUpdateTests(unittest.TestCase):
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
                self.proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                self.proc.kill()
        self.tmp.cleanup()

    def _req(self, method: str, path: str, body: dict | None = None, *, empty_post: bool = False) -> tuple[int, dict]:
        headers = {"Authorization": f"Bearer {TOKEN}"}
        data: bytes | None = None
        if not empty_post and body is not None:
            headers["Content-Type"] = "application/json"
            data = json.dumps(body).encode("utf-8")
        req = urllib.request.Request(f"{self.base}{path}", data=data, headers=headers, method=method)
        try:
            with urllib.request.urlopen(req, timeout=8) as resp:
                return resp.status, json.loads(resp.read().decode("utf-8"))
        except urllib.error.HTTPError as exc:
            return exc.code, json.loads(exc.read().decode("utf-8"))

    def test_bundle_manifest_includes_grokbot_bridge_with_valid_sha256(self) -> None:
        code, manifest = self._req("GET", "/api/bundle/manifest")
        self.assertEqual(code, 200)
        self.assertEqual(manifest["version"], HUB_VERSION)
        files = manifest["files"]
        self.assertIn("grokbot_bridge.py", files)
        want_sha = hashlib.sha256((REPO_ROOT / "grokbot_bridge.py").read_bytes()).hexdigest()
        self.assertEqual(files["grokbot_bridge.py"]["sha256"], want_sha)

    def test_remote_bridge_child_update_resolves_host_propagates_status_sse_and_clears_via_sha256(self) -> None:
        # 1) Register outdated openbot-host + child agent
        code, host = self._req(
            "POST",
            "/register",
            {
                "pid": 1001,
                "cwd": "/tmp",
                "git_root": None,
                "tty": None,
                "summary": "OpenBot host",
                "logical_name": "OpenBot-Mac",
                "kind": "openbot-host",
                "client_version": "0.4.1",
                "client_adapter": "openbot_bridge.py",
                "client_sha256": "0" * 64,
                "agents": [{"id": "rep", "name": "OpenBot-Mac-Rep"}],
            },
        )
        self.assertEqual(code, 200)
        host_id = host["id"]

        code, child = self._req(
            "POST",
            "/api/peers",
            {
                "alias": "OpenBot-Mac-Rep",
                "kind": "openbot",
                "host_id": host_id,
                "agent_id": "rep",
            },
        )
        self.assertEqual(code, 201)
        child_id = child["id"]

        # Both host and child report update_available=True and update_mode=remote_bridge
        _, peers_resp = self._req("GET", "/api/peers")
        by_id = {p["id"]: p for p in peers_resp["peers"]}
        self.assertTrue(by_id[host_id]["update_available"])
        self.assertTrue(by_id[child_id]["update_available"])
        self.assertEqual(by_id[host_id]["update_mode"], "remote_bridge")
        self.assertEqual(by_id[child_id]["update_mode"], "remote_bridge")

        # 2) Open SSE listeners on BOTH host and child
        host_events: queue.Queue[tuple[str, str]] = queue.Queue()
        child_events: queue.Queue[tuple[str, str]] = queue.Queue()
        stop = threading.Event()
        sse_headers = {"Authorization": f"Bearer {TOKEN}", "Accept": "text/event-stream"}
        t_host = threading.Thread(
            target=_read_sse_first_event,
            args=(f"{self.base}/events?id={host_id}", sse_headers, host_events, stop),
            daemon=True,
        )
        t_child = threading.Thread(
            target=_read_sse_first_event,
            args=(f"{self.base}/events?id={child_id}", sse_headers, child_events, stop),
            daemon=True,
        )
        t_host.start()
        t_child.start()
        time.sleep(0.25)

        try:
            # 3) Empty-body POST /api/peers/<child_id>/update succeeds (200) & targets parent host
            code, upd = self._req("POST", f"/api/peers/{child_id}/update", empty_post=True)
            self.assertEqual(code, 200)
            self.assertTrue(upd["ok"])
            self.assertEqual(upd["mode"], "remote_bridge")
            self.assertEqual(upd["status"], "queued")
            self.assertEqual(upd["target_id"], host_id)

            # SSE delivered to BOTH host and child subscribers
            ev_host = host_events.get(timeout=4)
            ev_child = child_events.get(timeout=4)
            self.assertEqual(ev_host[0], "peer_update_requested")
            self.assertEqual(ev_child[0], "peer_update_requested")
            self.assertEqual(json.loads(ev_host[1])["peer_id"], host_id)
        finally:
            stop.set()

        # Both host and child inherit remote_update_status == "queued"
        _, peers_resp = self._req("GET", "/api/peers")
        by_id = {p["id"]: p for p in peers_resp["peers"]}
        self.assertEqual(by_id[host_id]["remote_update_status"], "queued")
        self.assertEqual(by_id[child_id]["remote_update_status"], "queued")

        # 4) Next /heartbeat for host gets update_requested=True
        code, hb1 = self._req("POST", "/heartbeat", {"id": host_id})
        self.assertEqual(code, 200)
        self.assertTrue(hb1.get("update_requested"))

        # 5) Host reports update_status="updating" -> propagates to child
        code, _ = self._req(
            "POST",
            "/heartbeat",
            {"id": host_id, "update_status": "updating", "update_detail": "downloading bundle"},
        )
        self.assertEqual(code, 200)
        _, peers_resp = self._req("GET", "/api/peers")
        by_id = {p["id"]: p for p in peers_resp["peers"]}
        self.assertEqual(by_id[host_id]["remote_update_status"], "updating")
        self.assertEqual(by_id[child_id]["remote_update_status"], "updating")
        self.assertEqual(by_id[child_id]["remote_update_detail"], "downloading bundle")

        # 6) Host reports matching bundle SHA-256 (even with older version string) -> clears update_available & transitions to updated!
        bundle_sha = hashlib.sha256((REPO_ROOT / "openbot_bridge.py").read_bytes()).hexdigest()
        code, hb2 = self._req(
            "POST",
            "/heartbeat",
            {
                "id": host_id,
                "client_version": "0.4.1",
                "client_adapter": "openbot_bridge.py",
                "client_sha256": bundle_sha,
            },
        )
        self.assertEqual(code, 200)
        self.assertFalse(hb2.get("update_requested", False))
        _, peers_resp = self._req("GET", "/api/peers")
        by_id = {p["id"]: p for p in peers_resp["peers"]}
        self.assertFalse(by_id[host_id]["update_available"])
        self.assertFalse(by_id[child_id]["update_available"])
        self.assertEqual(by_id[host_id]["remote_update_status"], "updated")

    def test_offline_remote_bridge_returns_offline_status(self) -> None:
        code, host = self._req(
            "POST",
            "/register",
            {
                "pid": 1002,
                "cwd": "/tmp",
                "git_root": None,
                "tty": None,
                "summary": "Offline host",
                "logical_name": "OfflineHost",
                "kind": "openbot-host",
                "client_version": "0.4.1",
                "client_adapter": "openbot_bridge.py",
                "agents": [{"id": "a1", "name": "A1"}],
            },
        )
        self.assertEqual(code, 200)
        # Mark host offline by creating a managed child & unregistering host
        self._req("POST", "/api/peers", {"alias": "OfflineRep", "kind": "openbot", "host_id": host["id"], "agent_id": "a1"})
        self._req("POST", "/unregister", {"id": host["id"]})
        code, res = self._req("POST", f"/api/peers/{host['id']}/update", {})
        self.assertEqual(code, 200)
        self.assertFalse(res["ok"])
        self.assertEqual(res["mode"], "remote_bridge")
        self.assertEqual(res["status"], "offline")

    def test_cloud_bot_chat_update_sends_direct_message_without_task_card_and_respects_mute(self) -> None:
        _, human = self._req("POST", "/api/peers", {"alias": "CEO", "role": "human"})
        code, muse = self._req(
            "POST",
            "/register",
            {
                "pid": 1003,
                "cwd": "/tmp",
                "git_root": None,
                "tty": None,
                "summary": "Muse cloud bot",
                "logical_name": "뮤즈",
                "client_version": "0.4.1",
                "client_adapter": "peers_client.py",
                "client_sha256": "1" * 64,
            },
        )
        self.assertEqual(code, 200)
        muse_id = muse["id"]

        _, peers_resp = self._req("GET", "/api/peers")
        by_id = {p["id"]: p for p in peers_resp["peers"]}
        self.assertTrue(by_id[muse_id]["update_available"])
        self.assertEqual(by_id[muse_id]["update_mode"], "bot_chat")

        # Trigger 1-click update -> sends chat request into direct:<muse_id>, zero Task Board noise
        code, res = self._req("POST", f"/api/peers/{muse_id}/update", {})
        self.assertEqual(code, 200)
        self.assertTrue(res["ok"])
        self.assertEqual(res["mode"], "bot_chat")
        self.assertEqual(res["status"], "sent")
        self.assertEqual(res["room_id"], f"direct:{muse_id}")
        self.assertIsInstance(res["message_id"], int)

        _, poll = self._req("POST", "/poll-messages", {"id": muse_id})
        msgs = poll.get("messages", [])
        self.assertEqual(len(msgs), 1)
        self.assertEqual(msgs[0]["from_id"], human["id"])
        self.assertIn("peers_client.py", msgs[0]["text"])
        self.assertNotIn(TOKEN, msgs[0]["text"])

        # Task Board must remain clean (no noise task created)
        _, tasks_resp = self._req("GET", "/api/tasks")
        self.assertEqual(tasks_resp.get("tasks", []), [])

        # Muted peer is rejected cleanly
        self._req("PATCH", f"/api/peers/{muse_id}", {"muted": True})
        code, muted_res = self._req("POST", f"/api/peers/{muse_id}/update", {})
        self.assertEqual(code, 200)
        self.assertFalse(muted_res["ok"])
        self.assertEqual(muted_res["status"], "muted")


class BridgeRemoteUpdateSignalTests(unittest.TestCase):
    def test_openbot_bridge_heartbeat_update_requested_success_and_failures(self) -> None:
        daemon = openbot_bridge.OpenBotPeersDaemon(
            broker_url="http://127.0.0.1:7899",
            broker_auth="Bearer tok",
            alias="OpenBot-Test",
            summary="Test host",
            agent=None,
            client=SimpleNamespace(),  # type: ignore[arg-type]
        )
        daemon.peer_id = "host-1"
        reported: list[dict] = []

        def fake_post(path: str, body: dict, timeout: float = 15.0) -> dict:
            if "update_status" in body:
                reported.append(body)
                return {"ok": True}
            return {"ok": True, "bundle_version": HUB_VERSION, "update_requested": True}

        daemon._post_json = fake_post  # type: ignore[method-assign]

        # 1) Successful script update -> reports updating & updated, sets restart + stop
        with patch.object(
            openbot_bridge,
            "self_update_from_hub",
            return_value={"ok": True, "script_updated": True, "updated": [], "skipped": []},
        ):
            daemon._send_heartbeat({"id": "host-1"})
        self.assertEqual([r["update_status"] for r in reported], ["updating", "updated"])
        self.assertTrue(daemon._restart_for_update)
        self.assertTrue(daemon._stop_event.is_set())

        # 2) Git checkout skip -> reports failed with git_checkout, does NOT restart
        daemon._restart_for_update = False
        daemon._stop_event.clear()
        reported.clear()
        with patch.object(
            openbot_bridge,
            "self_update_from_hub",
            return_value={
                "ok": True,
                "script_updated": False,
                "updated": [],
                "skipped": [{"path": "/repo/openbot_bridge.py", "file": "openbot_bridge.py", "reason": "git_checkout"}],
            },
        ):
            daemon._send_heartbeat({"id": "host-1"})
        self.assertEqual([r["update_status"] for r in reported], ["updating", "failed"])
        self.assertEqual(reported[-1]["update_detail"], "git_checkout")
        self.assertFalse(daemon._restart_for_update)

        # 3) Exception -> reports failed cleanly without raising
        reported.clear()
        with patch.object(openbot_bridge, "self_update_from_hub", side_effect=RuntimeError("sha256_mismatch")):
            daemon._send_heartbeat({"id": "host-1"})
        self.assertEqual([r["update_status"] for r in reported], ["updating", "failed"])
        self.assertIn("sha256_mismatch", reported[-1]["update_detail"])

        # 4) SSE peer_update_requested sets _hb_wake_event
        daemon._hb_wake_event.clear()
        daemon._handle_sse_event("peer_update_requested", '{"peer_id":"host-1"}')
        self.assertTrue(daemon._hb_wake_event.is_set())

    def test_herdr_bridge_remote_update_request_and_sse_wake(self) -> None:
        session = herdr_bridge.SessionConfig(alias="Lead", terminal="t1", cwd="/tmp")
        daemon = herdr_bridge.HerdrBridgeDaemon(
            broker_url="http://127.0.0.1:7899",
            broker_auth="Bearer tok",
            sessions=[session],
            host_name="Herdr-Mac",
            state_dir=Path(tempfile.mkdtemp()),
        )
        daemon.host_id = "herdr-host-1"
        reported: list[tuple[str, dict | None]] = []

        def fake_hb(peer_id: str, extra: dict | None = None) -> dict:
            if extra and "update_status" in extra:
                reported.append((peer_id, extra))
                return {"ok": True}
            return {"ok": True, "update_requested": True}

        daemon.hub.heartbeat = fake_hb  # type: ignore[method-assign]

        # Host heartbeat triggers coordinated update -> sets _restart_for_update & _stop_event
        with patch.object(
            herdr_bridge,
            "self_update_from_hub",
            return_value={"ok": True, "script_updated": True, "updated": [], "skipped": []},
        ):
            daemon.heartbeat_host_once()
        self.assertEqual([r[1]["update_status"] for r in reported], ["updating", "updated"])
        self.assertTrue(daemon._restart_for_update)
        self.assertTrue(daemon._stop_event.is_set())

        # Worker SSE peer_update_requested wakes both worker and daemon heartbeat events
        worker = daemon.workers[0]
        worker._hb_wake_event.clear()
        daemon._hb_wake_event.clear()
        worker._handle_sse_event("peer_update_requested", '{"peer_id":"herdr-host-1"}', "worker-1")
        self.assertTrue(worker._hb_wake_event.is_set())
        self.assertTrue(daemon._hb_wake_event.is_set())

        # Git checkout skip reports failed without crashing or restarting
        daemon._restart_for_update = False
        daemon._stop_event.clear()
        reported.clear()
        with patch.object(
            herdr_bridge,
            "self_update_from_hub",
            return_value={
                "ok": True,
                "script_updated": False,
                "updated": [],
                "skipped": [{"path": "/repo/herdr_bridge.py", "file": "herdr_bridge.py", "reason": "git_checkout"}],
            },
        ):
            daemon.handle_remote_update_request(peer_id="herdr-host-1")
        self.assertEqual([r[1]["update_status"] for r in reported], ["updating", "failed"])
        self.assertEqual(reported[-1][1]["update_detail"], "git_checkout")
        self.assertFalse(daemon._restart_for_update)

    def test_service_bridge_remote_update_request_and_sse_wake(self) -> None:
        fake_hub = SimpleNamespace(
            broker_url="http://127.0.0.1:7899",
            broker_auth="Bearer tok",
        )
        reported: list[dict] = []

        def fake_post_json(path: str, body: dict, timeout: float = 8.0) -> dict:
            reported.append(body)
            return {"ok": True}

        fake_hub.post_json = fake_post_json
        fake_adapter = SimpleNamespace(name="dummy", adapter_type="dummy", close=lambda: None)
        daemon = service_bridge.ServiceBridgeDaemon(
            hub=fake_hub,  # type: ignore[arg-type]
            adapter=fake_adapter,  # type: ignore[arg-type]
            alias="SvcBot",
            state_dir=Path(tempfile.mkdtemp()),
        )
        daemon.peer_id = "svc-1"

        with patch.object(
            service_bridge,
            "self_update_from_hub",
            return_value={"ok": True, "script_updated": True, "updated": [], "skipped": []},
        ):
            daemon._handle_remote_update_request()
        self.assertEqual([r["update_status"] for r in reported], ["updating", "updated"])
        self.assertTrue(daemon._restart_for_update)
        self.assertTrue(daemon._stop.is_set())

        daemon._hb_wake_event.clear()
        daemon._handle_sse_event("peer_update_requested", '{"peer_id":"svc-1"}')
        self.assertTrue(daemon._hb_wake_event.is_set())

        daemon._restart_for_update = False
        daemon._stop.clear()
        reported.clear()
        with patch.object(service_bridge, "self_update_from_hub", side_effect=RuntimeError("network_err")):
            daemon._handle_remote_update_request()
        self.assertEqual([r["update_status"] for r in reported], ["updating", "failed"])
        self.assertIn("network_err", reported[-1]["update_detail"])
        self.assertFalse(daemon._restart_for_update)


if __name__ == "__main__":
    unittest.main()
