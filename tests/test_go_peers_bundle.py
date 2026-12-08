from __future__ import annotations

import hashlib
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
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[1]
BROKER_PATH = REPO_ROOT / "broker.remote-hub.ts"
INSTALL_SH = REPO_ROOT / "scripts" / "install.sh"
WORKFLOW = REPO_ROOT / ".github" / "workflows" / "release-peers-cli.yml"
HUB_VERSION = (REPO_ROOT / "VERSION").read_text(encoding="utf-8").strip()
TOKEN = "test-go-peers-token"
BINARY_BODY = b"#!/bin/sh\necho 'peers 0.0.0-test'\n"
BINARY_SHA256 = hashlib.sha256(BINARY_BODY).hexdigest()


def _free_port() -> int:
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        return int(sock.getsockname()[1])


def _installer_env(tmp: Path, base_env: dict[str, str] | None = None) -> dict[str, str]:
    env = dict(os.environ if base_env is None else base_env)
    for key in (
        "CLAUDE_PEERS_BROKER_URL",
        "CLAUDE_PEERS_BROKER_AUTH",
        "CLAUDE_PEERS_HUB_TOKEN",
        "PEERS_ENV_FILE",
        "PEERS_BRIDGE_ENV_FILE",
    ):
        env.pop(key, None)
    home = tmp / "home"
    home.mkdir(parents=True, exist_ok=True)
    env["HOME"] = str(home)
    return env


def _write_fake_uname(tmp: Path) -> Path:
    fakebin = tmp / "fakebin"
    fakebin.mkdir(parents=True, exist_ok=True)
    uname = fakebin / "uname"
    uname.write_text(
        "#!/bin/sh\nif [ \"$1\" = \"-s\" ]; then echo Linux; else echo arm64; fi\n",
        encoding="utf-8",
    )
    uname.chmod(0o755)
    return fakebin


class BrokerGoPeersBundleTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)
        self.bin_dir = self.root / "bin"
        self.bin_dir.mkdir()
        (self.bin_dir / "peers-linux-arm64").write_bytes(BINARY_BODY)
        self.db_path = self.root / "peers.db"
        self.port = _free_port()
        self.base = f"http://127.0.0.1:{self.port}"
        env = os.environ.copy()
        env.update(
            {
                "CLAUDE_PEERS_PORT": str(self.port),
                "CLAUDE_PEERS_HOST": "127.0.0.1",
                "CLAUDE_PEERS_DB": str(self.db_path),
                "CLAUDE_PEERS_HUB_TOKEN": TOKEN,
                "CLAUDE_PEERS_BIN_DIR": str(self.bin_dir),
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
            if self.proc.poll() is not None:
                raise RuntimeError("Broker exited during startup")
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

    def test_manifest_includes_binary_install_scripts_and_binaries_metadata(self) -> None:
        code, manifest = self._req("GET", "/api/bundle/manifest")
        self.assertEqual(code, 200)
        self.assertEqual(manifest["version"], HUB_VERSION)

        files = manifest["files"]
        binary_entry = files["peers-linux-arm64"]
        self.assertEqual(binary_entry["sha256"], BINARY_SHA256)
        self.assertEqual(binary_entry["size"], len(BINARY_BODY))
        self.assertEqual(binary_entry["url"], "/api/bundle/peers-linux-arm64")

        for script_name, rel_path in (
            ("install.sh", "scripts/install.sh"),
            ("install.ps1", "scripts/install.ps1"),
        ):
            self.assertIn(script_name, files)
            self.assertEqual(
                files[script_name]["sha256"],
                hashlib.sha256((REPO_ROOT / rel_path).read_bytes()).hexdigest(),
            )

        release_base = f"https://github.com/insightflo/peers-bridge/releases/download/v{HUB_VERSION}"
        self.assertEqual(
            manifest["binaries"],
            {
                "version": HUB_VERSION,
                "release_base_url": release_base,
                "checksums_url": f"{release_base}/peers-checksums.txt",
                "platforms": [
                    "peers-darwin-arm64",
                    "peers-linux-arm64",
                    "peers-linux-amd64",
                    "peers-windows-amd64.exe",
                ],
            },
        )

    def test_binary_download_bytes_headers_and_traversal_rejection(self) -> None:
        req = urllib.request.Request(
            f"{self.base}/api/bundle/peers-linux-arm64",
            headers={"Authorization": f"Bearer {TOKEN}"},
        )
        with urllib.request.urlopen(req, timeout=5.0) as resp:
            self.assertEqual(resp.status, 200)
            self.assertEqual(resp.read(), BINARY_BODY)
            self.assertEqual(resp.headers.get("Content-Type"), "application/octet-stream")
            self.assertEqual(resp.headers.get("Cache-Control"), "no-store")
            self.assertEqual(resp.headers.get("X-Content-Type-Options"), "nosniff")
            self.assertEqual(resp.headers.get("Content-Disposition"), 'attachment; filename="peers-linux-arm64"')
            self.assertEqual(resp.headers.get("X-Bundle-Version"), HUB_VERSION)
            self.assertEqual(resp.headers.get("X-Bundle-Sha256"), BINARY_SHA256)

        bad_req = urllib.request.Request(
            f"{self.base}/api/bundle/..%2FVERSION",
            headers={"Authorization": f"Bearer {TOKEN}"},
        )
        with self.assertRaises(urllib.error.HTTPError) as ctx:
            urllib.request.urlopen(bad_req, timeout=5.0)
        self.assertEqual(ctx.exception.code, 404)

    def test_peers_adapter_is_remote_bridge_and_update_reaches_heartbeat(self) -> None:
        code, peer = self._req(
            "POST",
            "/register",
            {
                "pid": 2001,
                "cwd": "/tmp",
                "git_root": None,
                "tty": None,
                "summary": "Go peers client",
                "logical_name": "GoPeers",
                "client_version": "0.0.1",
                "client_adapter": "peers",
                "client_sha256": "0" * 64,
            },
        )
        self.assertEqual(code, 200)

        code, peers_resp = self._req("GET", "/api/peers")
        self.assertEqual(code, 200)
        by_id = {p["id"]: p for p in peers_resp["peers"]}
        self.assertEqual(by_id[peer["id"]]["update_mode"], "remote_bridge")
        self.assertTrue(by_id[peer["id"]]["update_available"])

        code, update = self._req("POST", f"/api/peers/{peer['id']}/update", empty_post=True)
        self.assertEqual(code, 200)
        self.assertTrue(update["ok"])
        self.assertEqual(update["mode"], "remote_bridge")
        self.assertEqual(update["status"], "queued")

        code, heartbeat = self._req("POST", "/heartbeat", {"id": peer["id"]})
        self.assertEqual(code, 200)
        self.assertTrue(heartbeat["ok"])
        self.assertTrue(heartbeat["update_requested"])

    def test_install_script_downloads_from_hub_using_env_file_without_leaking_token(self) -> None:
        work = self.root / "install-check"
        work.mkdir()
        fakebin = _write_fake_uname(work)
        env = _installer_env(work)
        env["PATH"] = str(fakebin) + os.pathsep + env.get("PATH", "")
        env["PEERS_INSTALL_DIR"] = str(work / "installed")
        env["PEERS_RELEASE_BASE_URL"] = "http://127.0.0.1:9"
        hub_env_dir = Path(env["HOME"]) / ".peers-bridge"
        hub_env_dir.mkdir(parents=True)
        (hub_env_dir / "hub.env").write_bytes(
            (
                f'CLAUDE_PEERS_BROKER_URL="{self.base}"\r\n'
                f"CLAUDE_PEERS_HUB_TOKEN='Bearer {TOKEN}'\r\n"
            ).encode("utf-8")
        )

        proc = subprocess.run(
            ["sh", str(INSTALL_SH)],
            text=True,
            capture_output=True,
            check=False,
            timeout=20,
            env=env,
        )
        self.assertEqual(proc.returncode, 0, proc.stderr + proc.stdout)
        target = Path(env["PEERS_INSTALL_DIR"]) / "peers"
        self.assertEqual(target.read_bytes(), BINARY_BODY)
        self.assertTrue(target.stat().st_mode & 0o111)
        self.assertNotIn(TOKEN, proc.stdout + proc.stderr)
        self.assertIn("peers 0.0.0-test", proc.stdout)


class InstallScriptReleaseFallbackTests(unittest.TestCase):
    def test_release_fallback_downloads_and_verifies_checksum(self) -> None:
        with tempfile.TemporaryDirectory() as tmp_raw:
            tmp = Path(tmp_raw)
            fakebin = _write_fake_uname(tmp)
            checksum = f"{BINARY_SHA256}  peers-linux-arm64\n".encode("utf-8")

            class Handler(BaseHTTPRequestHandler):
                def do_GET(self) -> None:
                    if self.path == "/peers-linux-arm64":
                        body = BINARY_BODY
                    elif self.path == "/peers-checksums.txt":
                        body = checksum
                    else:
                        self.send_error(404)
                        return
                    self.send_response(200)
                    self.send_header("Content-Type", "application/octet-stream")
                    self.send_header("Content-Length", str(len(body)))
                    self.end_headers()
                    self.wfile.write(body)

                def log_message(self, _format: str, *args: object) -> None:
                    return

            server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
            thread = threading.Thread(target=server.serve_forever, daemon=True)
            thread.start()
            try:
                env = _installer_env(tmp)
                env["PATH"] = str(fakebin) + os.pathsep + env.get("PATH", "")
                env["PEERS_INSTALL_DIR"] = str(tmp / "installed")
                env["PEERS_RELEASE_BASE_URL"] = f"http://127.0.0.1:{server.server_port}"
                proc = subprocess.run(
                    ["sh", str(INSTALL_SH)],
                    text=True,
                    capture_output=True,
                    check=False,
                    timeout=20,
                    env=env,
                )
            finally:
                server.shutdown()
                server.server_close()
                thread.join(timeout=2)

            self.assertEqual(proc.returncode, 0, proc.stderr + proc.stdout)
            target = Path(env["PEERS_INSTALL_DIR"]) / "peers"
            self.assertEqual(target.read_bytes(), BINARY_BODY)
            self.assertTrue(target.stat().st_mode & 0o111)


class GoReleaseStaticValidationTests(unittest.TestCase):
    def test_install_sh_syntax_and_secret_safe_curl_usage(self) -> None:
        proc = subprocess.run(
            ["sh", "-n", str(INSTALL_SH)],
            text=True,
            capture_output=True,
            check=False,
        )
        self.assertEqual(proc.returncode, 0, proc.stderr)
        text = INSTALL_SH.read_text(encoding="utf-8")
        self.assertNotIn('curl -H "Authorization:', text)
        self.assertNotIn("curl --header", text)
        self.assertIn("--config -", text)
        self.assertNotIn("eval", text)
        self.assertNotRegex(text, r"(?m)^\s*\.\s")

    def test_install_ps1_verifies_sha256_and_targets_localappdata(self) -> None:
        text = (REPO_ROOT / "scripts" / "install.ps1").read_text(encoding="utf-8")
        self.assertIn("peers-windows-amd64.exe", text)
        self.assertIn("Get-FileHash -Algorithm SHA256", text)
        self.assertIn("peers-checksums.txt", text)
        self.assertIn("LOCALAPPDATA", text)
        self.assertIn("peers-bridge\\bin", text)

    def test_release_workflow_cross_builds_all_platforms_and_checksums(self) -> None:
        text = WORKFLOW.read_text(encoding="utf-8")
        for required in (
            "go test -race ./...",
            "actions/setup-go@v5",
            'go-version: "1.24"',
            "CGO_ENABLED=0",
            "-X github.com/insightflo/peers-bridge/internal/version.Version=${APP_VER}",
            "peers-darwin-arm64",
            "peers-linux-arm64",
            "peers-linux-amd64",
            "peers-windows-amd64.exe",
            "peers-checksums.txt",
            "actions/upload-artifact@v4",
            "gh release view",
            "gh release create",
            "gh release upload",
            "--clobber",
            "if ! upload_assets; then",
        ):
            self.assertIn(required, text)


if __name__ == "__main__":
    unittest.main()
