from __future__ import annotations

import hashlib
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

import openbot_bridge
import peers_client

REPO_ROOT = Path(__file__).resolve().parents[1]
BROKER_PATH = REPO_ROOT / "broker.remote-hub.ts"
TOKEN = "test-bundle-token"


def _free_port() -> int:
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        return int(sock.getsockname()[1])


class HubBundleAndAdapterUpdateTests(unittest.TestCase):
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
                "CLAUDE_PEERS_VERSION": "0.3.40",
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

    def _req(self, method: str, path: str, body: dict | None = None) -> dict:
        headers = {"Authorization": f"Bearer {TOKEN}"}
        data = None
        if body is not None:
            headers["Content-Type"] = "application/json"
            data = json.dumps(body).encode("utf-8")
        req = urllib.request.Request(f"{self.base}{path}", data=data, headers=headers, method=method)
        with urllib.request.urlopen(req, timeout=5.0) as resp:
            return json.loads(resp.read().decode("utf-8"))

    def test_bundle_manifest_download_and_allowlist(self) -> None:
        manifest = self._req("GET", "/api/bundle/manifest")
        self.assertEqual(manifest["version"], "0.3.40")
        files = manifest["files"]
        for expected in ("peers_client.py", "openbot_bridge.py", "herdr_bridge.py", "service_bridge.py", "SKILL.md"):
            self.assertIn(expected, files)
            self.assertEqual(len(files[expected]["sha256"]), 64)

        # Fetch SKILL.md and verify SHA-256 header + body match manifest
        req = urllib.request.Request(
            f"{self.base}/api/bundle/SKILL.md",
            headers={"Authorization": f"Bearer {TOKEN}"},
        )
        with urllib.request.urlopen(req, timeout=5.0) as resp:
            raw = resp.read()
            self.assertEqual(resp.headers.get("X-Bundle-Version"), "0.3.40")
            self.assertEqual(resp.headers.get("X-Bundle-Sha256"), files["SKILL.md"]["sha256"])
            self.assertEqual(hashlib.sha256(raw).hexdigest(), files["SKILL.md"]["sha256"])

        # Disallowed file must return 404 (no path traversal or arbitrary file access)
        bad_req = urllib.request.Request(
            f"{self.base}/api/bundle/broker.remote-hub.ts",
            headers={"Authorization": f"Bearer {TOKEN}"},
        )
        with self.assertRaises(urllib.error.HTTPError) as ctx:
            urllib.request.urlopen(bad_req, timeout=5.0)
        self.assertEqual(ctx.exception.code, 404)

    def test_peer_version_tracking_and_update_available(self) -> None:
        old_bot = self._req(
            "POST",
            "/register",
            {
                "pid": 1001,
                "cwd": "/tmp",
                "git_root": None,
                "tty": None,
                "summary": "Old adapter",
                "logical_name": "OldAdapter",
                "client_version": "0.3.35",
                "client_adapter": "openbot_bridge.py",
                "client_sha256": "abc123",
            },
        )
        fresh_bot = self._req(
            "POST",
            "/register",
            {
                "pid": 1002,
                "cwd": "/tmp",
                "git_root": None,
                "tty": None,
                "summary": "Current adapter",
                "logical_name": "FreshAdapter",
                "client_version": "0.3.40",
                "client_adapter": "peers_client.py",
            },
        )
        snap = self._req("GET", "/api/snapshot")
        by_id = {p["id"]: p for p in snap["peers"]}
        self.assertTrue(by_id[old_bot["id"]]["update_available"])
        self.assertEqual(by_id[old_bot["id"]]["client_version"], "0.3.35")
        self.assertEqual(by_id[old_bot["id"]]["client_adapter"], "openbot_bridge.py")
        self.assertFalse(by_id[fresh_bot["id"]]["update_available"])

        # Heartbeat returns bundle_version and updates stored client_version
        hb = self._req(
            "POST",
            "/heartbeat",
            {"id": old_bot["id"], "client_version": "0.3.40", "client_adapter": "openbot_bridge.py"},
        )
        self.assertTrue(hb["ok"])
        self.assertEqual(hb["bundle_version"], "0.3.40")
        snap2 = self._req("GET", "/api/snapshot")
        by_id2 = {p["id"]: p for p in snap2["peers"]}
        self.assertFalse(by_id2[old_bot["id"]]["update_available"])

    def test_peers_client_and_openbot_self_update_and_skill_sync(self) -> None:
        with tempfile.TemporaryDirectory() as sandbox:
            root = Path(sandbox)
            fake_client_py = root / "peers_client.py"
            fake_client_py.write_text("# old peers_client\n", encoding="utf-8")
            fake_skill = root / "skills" / "peers" / "SKILL.md"
            fake_skill.parent.mkdir(parents=True)
            fake_skill.write_text("# old skill\n", encoding="utf-8")

            client = peers_client.PeersClient(
                broker_url=self.base,
                broker_auth=TOKEN,
                name="UpdaterBot",
                state_dir=root / "state",
            )
            res = client.self_update(target_path=fake_client_py, skill_paths=[fake_skill])
            self.assertTrue(res["ok"])
            self.assertEqual(len(res["updated"]), 2)
            self.assertEqual(
                hashlib.sha256(fake_client_py.read_bytes()).hexdigest(),
                hashlib.sha256((REPO_ROOT / "peers_client.py").read_bytes()).hexdigest(),
            )
            self.assertEqual(
                hashlib.sha256(fake_skill.read_bytes()).hexdigest(),
                hashlib.sha256((REPO_ROOT / "skills" / "peers" / "SKILL.md").read_bytes()).hexdigest(),
            )

            # Second run should skip both as up_to_date
            res2 = client.self_update(target_path=fake_client_py, skill_paths=[fake_skill])
            self.assertEqual(res2["updated"], [])
            self.assertEqual(len(res2["skipped"]), 2)

            # OpenBot bridge self_update_from_hub also updates script atomically
            fake_ob = root / "openbot_bridge.py"
            fake_ob.write_text("# old openbot_bridge\n", encoding="utf-8")
            ob_res = openbot_bridge.self_update_from_hub(
                self.base,
                f"Bearer {TOKEN}",
                target_path=fake_ob,
                skill_paths=[fake_skill],
            )
            self.assertTrue(ob_res["script_updated"])
            self.assertEqual(
                hashlib.sha256(fake_ob.read_bytes()).hexdigest(),
                hashlib.sha256((REPO_ROOT / "openbot_bridge.py").read_bytes()).hexdigest(),
            )


if __name__ == "__main__":
    unittest.main()
