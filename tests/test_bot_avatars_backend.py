"""Backend tests for bot character avatar static serving, SQLite schema, and API."""

from __future__ import annotations

import http.client
import json
import os
import shutil
import socket
import subprocess
import tempfile
import time
import unittest
import urllib.error
import urllib.request
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
BROKER_PATH = REPO_ROOT / "broker.remote-hub.ts"
TOKEN = "bot-avatars-backend-test-token"
PNG_MAGIC = b"\x89PNG\r\n\x1a\n"

ALL_CHARACTERS = (
    "openbot",
    "grokbot",
    "muse",
    "claude",
    "codex",
    "herdr",
    "pickle",
    "bui",
    "radar",
    "spark",
    "shield",
    "sunbeam",
    "hermes",
    "nous",
)


def _free_port() -> int:
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        return int(sock.getsockname()[1])


class BotAvatarsBackendTests(unittest.TestCase):
    def setUp(self) -> None:
        self.bun = shutil.which("bun")
        if not self.bun:
            self.skipTest("bun is required for live broker tests")
        self.tmp = tempfile.TemporaryDirectory(prefix="peers-bot-avatars-")
        self.root = Path(self.tmp.name)
        self.db_path = self.root / "broker.db"
        self.port = _free_port()
        self.base = f"http://127.0.0.1:{self.port}"
        self.proc: subprocess.Popen[str] | None = None
        self._start_broker()

    def tearDown(self) -> None:
        self._stop_broker()
        self.tmp.cleanup()

    def _start_broker(self) -> None:
        env = os.environ.copy()
        env.update(
            {
                "CLAUDE_PEERS_HOST": "127.0.0.1",
                "CLAUDE_PEERS_PORT": str(self.port),
                "CLAUDE_PEERS_DB": str(self.db_path),
                "CLAUDE_PEERS_HUB_TOKEN": TOKEN,
                "CLAUDE_PEERS_REMOTE_HUB": "1",
                "CLAUDE_PEERS_STALE_MS": "60000",
            }
        )
        self.proc = subprocess.Popen(
            [self.bun, str(BROKER_PATH)],
            cwd=str(REPO_ROOT),
            env=env,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        )
        deadline = time.time() + 10.0
        while time.time() < deadline:
            try:
                with urllib.request.urlopen(f"{self.base}/health", timeout=1.0) as resp:
                    if resp.status == 200:
                        return
            except Exception:
                time.sleep(0.1)
        out, err = self.proc.communicate(timeout=2) if self.proc else ("", "")
        raise RuntimeError(f"broker failed to start:\nSTDOUT:\n{out}\nSTDERR:\n{err}")

    def _stop_broker(self) -> None:
        if self.proc is not None:
            if self.proc.poll() is None:
                self.proc.terminate()
                try:
                    self.proc.wait(timeout=3)
                except subprocess.TimeoutExpired:
                    self.proc.kill()
                    self.proc.wait(timeout=3)
            if self.proc.stdout:
                self.proc.stdout.close()
            if self.proc.stderr:
                self.proc.stderr.close()
        self.proc = None

    def _req(
        self,
        method: str,
        path: str,
        body: dict | None = None,
        *,
        auth: str | None = f"Bearer {TOKEN}",
        expected: int | None = None,
    ) -> tuple[int, dict | list]:
        headers: dict[str, str] = {}
        if auth is not None:
            headers["Authorization"] = auth
        data = None
        if body is not None:
            data = json.dumps(body).encode("utf-8")
            headers["Content-Type"] = "application/json"
        req = urllib.request.Request(f"{self.base}{path}", data=data, headers=headers, method=method)
        try:
            with urllib.request.urlopen(req, timeout=5.0) as resp:
                status = resp.status
                raw = resp.read().decode("utf-8")
        except urllib.error.HTTPError as exc:
            status = exc.code
            raw = exc.read().decode("utf-8", errors="replace")
            exc.close()
        stripped = raw.strip()
        parsed = json.loads(stripped) if stripped.startswith(("{", "[")) else {"raw": raw}
        if expected is not None:
            self.assertEqual(status, expected, f"{method} {path} returned {status}: {parsed}")
        return status, parsed

    def _raw_http(self, method: str, path: str, headers: dict[str, str] | None = None) -> tuple[int, dict[str, str], bytes]:
        conn = http.client.HTTPConnection("127.0.0.1", self.port, timeout=5.0)
        try:
            conn.request(method, path, headers=headers or {})
            resp = conn.getresponse()
            body = resp.read()
            resp_headers = {k.lower(): v for k, v in resp.getheaders()}
            return resp.status, resp_headers, body
        finally:
            conn.close()

    def test_static_bot_avatar_assets_and_path_traversal_guard(self) -> None:
        # All 14 allowlisted PNGs must be served publicly without auth with PNG magic bytes & cache headers.
        self.assertEqual(len(ALL_CHARACTERS), 14)
        for name in ALL_CHARACTERS:
            with self.subTest(character=name):
                status, headers, body = self._raw_http("GET", f"/assets/bot-avatars/{name}.png")
                self.assertEqual(status, 200)
                self.assertEqual(headers.get("content-type"), "image/png")
                cache_control = headers.get("cache-control", "")
                self.assertIn("max-age=604800", cache_control)
                self.assertIn("immutable", cache_control)
                self.assertTrue(body.startswith(PNG_MAGIC), f"{name}.png missing PNG magic bytes")
                self.assertGreater(len(body), 1000)

        # HEAD also returns 200 with empty body.
        head_status, head_headers, head_body = self._raw_http("HEAD", "/assets/bot-avatars/muse.png")
        self.assertEqual(head_status, 200)
        self.assertEqual(head_headers.get("content-type"), "image/png")
        self.assertEqual(head_body, b"")

        # Unknown names and path traversal attempts must strictly return 404 (both unauthenticated and authenticated).
        bad_paths = (
            "/assets/bot-avatars/unknown.png",
            "/assets/bot-avatars/MUSE.png",
            "/assets/bot-avatars/muse.svg",
            "/assets/bot-avatars/sub/muse.png",
            "/assets/bot-avatars/..%2Fpackage.json",
            "/assets/bot-avatars/%2e%2e%2fbroker.remote-hub.ts",
            "/assets/bot-avatars/..%2F..%2Fetc%2Fpasswd",
        )
        for bad_path in bad_paths:
            with self.subTest(bad_path=bad_path):
                s_unauth, _, _ = self._raw_http("GET", bad_path)
                self.assertEqual(s_unauth, 404, f"Expected 404 for unauth {bad_path}, got {s_unauth}")
                s_auth, _, _ = self._raw_http("GET", bad_path, headers={"Authorization": f"Bearer {TOKEN}"})
                self.assertEqual(s_auth, 404, f"Expected 404 for auth {bad_path}, got {s_auth}")

        # Bun normalizes raw /assets/bot-avatars/../pwa/icon-192.png to /assets/pwa/icon-192.png before fetch();
        # because publicShell only exempts /assets/bot-avatars/, unauth must be rejected (401) and auth returns 404.
        s_pwa_unauth, _, body_pwa_unauth = self._raw_http("GET", "/assets/bot-avatars/../pwa/icon-192.png")
        self.assertEqual(s_pwa_unauth, 401)
        self.assertFalse(body_pwa_unauth.startswith(b"\x89PNG\r\n\x1a\n"))
        s_pwa_auth, _, _ = self._raw_http(
            "GET",
            "/assets/bot-avatars/../pwa/icon-192.png",
            headers={"Authorization": f"Bearer {TOKEN}"},
        )
        self.assertEqual(s_pwa_auth, 404)

        # Bun normalizes raw /assets/bot-avatars/../../etc/passwd to /etc/passwd before fetch();
        # verify unauthenticated access is rejected (401 or 404) and never leaks file contents.
        s_dotdot, _, body_dotdot = self._raw_http("GET", "/assets/bot-avatars/../../etc/passwd")
        self.assertIn(s_dotdot, (401, 404))
        self.assertNotIn(b"root:", body_dotdot)

    def test_peer_avatar_api_validation_projections_and_persistence(self) -> None:
        _, reg = self._req(
            "POST",
            "/register",
            {
                "pid": 2222,
                "cwd": "/tmp",
                "summary": "Avatar test peer",
                "logical_name": "AvatarMuse",
                "bridge_mode": "cloud",
            },
            expected=200,
        )
        peer_id = reg["id"]

        # Defaults are empty strings across /api/snapshot, /api/peers, and /list-peers.
        _, snap0 = self._req("GET", "/api/snapshot", expected=200)
        snap_peer0 = next(p for p in snap0["peers"] if p["id"] == peer_id)
        self.assertEqual(snap_peer0["avatar_character"], "")
        self.assertEqual(snap_peer0["avatar_shape"], "")
        self.assertEqual(snap_peer0["avatar_color"], "")

        _, api_peers0 = self._req("GET", "/api/peers", expected=200)
        api_peer0 = next(p for p in api_peers0["peers"] if p["id"] == peer_id)
        self.assertEqual(api_peer0["avatar_character"], "")
        self.assertEqual(api_peer0["avatar_shape"], "")
        self.assertEqual(api_peer0["avatar_color"], "")

        _, listed0 = self._req("POST", "/list-peers", {"scope": "machine", "cwd": "/tmp"}, expected=200)
        list_peer0 = next(p for p in listed0 if p["id"] == peer_id)
        self.assertEqual(list_peer0["avatar_character"], "")
        self.assertEqual(list_peer0["avatar_shape"], "")
        self.assertEqual(list_peer0["avatar_color"], "")

        # Auth required and unknown peer -> 404.
        self._req("POST", f"/api/peers/{peer_id}/avatar", {"character": "muse"}, auth=None, expected=401)
        self._req("POST", "/api/peers/no-such-peer/avatar", {"character": "muse"}, expected=404)

        # Valid POST persists and projects into /api/snapshot, /api/peers, and /list-peers.
        _, saved = self._req(
            "POST",
            f"/api/peers/{peer_id}/avatar",
            {"character": "muse", "shape": "squircle", "color": "indigo"},
            expected=200,
        )
        self.assertEqual(
            saved,
            {
                "ok": True,
                "id": peer_id,
                "avatar_character": "muse",
                "avatar_shape": "squircle",
                "avatar_color": "indigo",
            },
        )

        _, snap1 = self._req("GET", "/api/snapshot", expected=200)
        snap_peer1 = next(p for p in snap1["peers"] if p["id"] == peer_id)
        self.assertEqual(snap_peer1["avatar_character"], "muse")
        self.assertEqual(snap_peer1["avatar_shape"], "squircle")
        self.assertEqual(snap_peer1["avatar_color"], "indigo")

        _, listed1 = self._req("POST", "/list-peers", {"scope": "machine", "cwd": "/tmp"}, expected=200)
        list_peer1 = next(p for p in listed1 if p["id"] == peer_id)
        self.assertEqual(list_peer1["avatar_character"], "muse")
        self.assertEqual(list_peer1["avatar_shape"], "squircle")
        self.assertEqual(list_peer1["avatar_color"], "indigo")

        # Partial PUT updates only specified fields.
        _, updated = self._req(
            "PUT",
            f"/api/peers/{peer_id}/avatar",
            {"color": "coral"},
            expected=200,
        )
        self.assertEqual(updated["avatar_character"], "muse")
        self.assertEqual(updated["avatar_shape"], "squircle")
        self.assertEqual(updated["avatar_color"], "coral")

        # Invalid character / shape / color / non-string -> 400 and does not clobber stored values.
        for bad_payload in (
            {"character": "not-allowed"},
            {"shape": "triangle"},
            {"color": "ultraviolet"},
            {"character": "../muse"},
            {"character": 123},
        ):
            with self.subTest(bad_payload=bad_payload):
                self._req("POST", f"/api/peers/{peer_id}/avatar", bad_payload, expected=400)

        # Restart broker to verify SQLite persistence and idempotent schema migration.
        self._stop_broker()
        self._start_broker()
        _, snap_after_restart = self._req("GET", "/api/snapshot", expected=200)
        restarted_peer = next(p for p in snap_after_restart["peers"] if p["id"] == peer_id)
        self.assertEqual(restarted_peer["avatar_character"], "muse")
        self.assertEqual(restarted_peer["avatar_shape"], "squircle")
        self.assertEqual(restarted_peer["avatar_color"], "coral")

        # Clearing via empty strings resets cleanly.
        _, cleared = self._req(
            "POST",
            f"/api/peers/{peer_id}/avatar",
            {"character": "", "shape": "", "color": ""},
            expected=200,
        )
        self.assertEqual(
            cleared,
            {
                "ok": True,
                "id": peer_id,
                "avatar_character": "",
                "avatar_shape": "",
                "avatar_color": "",
            },
        )
        _, snap_cleared = self._req("GET", "/api/snapshot", expected=200)
        cleared_peer = next(p for p in snap_cleared["peers"] if p["id"] == peer_id)
        self.assertEqual(cleared_peer["avatar_character"], "")
        self.assertEqual(cleared_peer["avatar_shape"], "")
        self.assertEqual(cleared_peer["avatar_color"], "")

        # Every allowlisted character (all 14, including hermes & nous) persists via POST /api/peers/:id/avatar.
        for name in ALL_CHARACTERS:
            with self.subTest(post_character=name):
                _, res = self._req(
                    "POST",
                    f"/api/peers/{peer_id}/avatar",
                    {"character": name},
                    expected=200,
                )
                self.assertEqual(res["avatar_character"], name)

        # Set again, then DELETE clears all 3 fields.
        self._req(
            "POST",
            f"/api/peers/{peer_id}/avatar",
            {"character": "sunbeam", "shape": "hex", "color": "amber"},
            expected=200,
        )
        _, deleted = self._req("DELETE", f"/api/peers/{peer_id}/avatar", expected=200)
        self.assertEqual(
            deleted,
            {
                "ok": True,
                "id": peer_id,
                "avatar_character": "",
                "avatar_shape": "",
                "avatar_color": "",
            },
        )


if __name__ == "__main__":
    unittest.main()
