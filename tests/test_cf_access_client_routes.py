from __future__ import annotations

import hashlib
import json
import os
import socket
import subprocess
import sys
import tempfile
import threading
import time
import unittest
import urllib.error
import urllib.parse
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[1]
if str(REPO_ROOT) not in sys.path:
    sys.path.insert(0, str(REPO_ROOT))

import cli_bridge
import herdr_bridge
import openbot_bridge
import peers_client
import service_bridge

BROKER_PATH = REPO_ROOT / "broker.remote-hub.ts"
TOKEN = "test-cf-access-client-routes-token"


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


class LiveBrokerCfAccessRouteTests(unittest.TestCase):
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
        self.human_id = self._create_peer("Owner", "human")
        self.bot_id = self._create_peer("RouteBot", "bot")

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

    def _raw_request(self, path: str, *, token: str | None = TOKEN) -> tuple[int, bytes, dict[str, str]]:
        headers = {"Authorization": f"Bearer {token}"} if token is not None else {}
        req = urllib.request.Request(f"{self.base}{path}", headers=headers, method="GET")
        try:
            with urllib.request.urlopen(req, timeout=5) as resp:
                return resp.status, resp.read(), dict(resp.headers.items())
        except urllib.error.HTTPError as exc:
            return exc.code, exc.read(), dict(exc.headers.items())

    def _create_peer(self, alias: str, role: str) -> str:
        status, payload = self._request(
            "POST",
            "/api/peers",
            {"alias": alias, "kind": "peer", "role": role, "summary": f"{alias} test peer"},
        )
        self.assertEqual(status, 201, payload)
        return str(payload["id"])

    def test_direct_client_aliases_require_bearer_and_dispatch_on_live_broker(self) -> None:
        unauthorized_cases = [
            ("GET", "/bundle/manifest", None),
            ("GET", "/bundle/peers_client.py", None),
            ("POST", "/approvals", {"requester_id": self.bot_id, "title": "unauthorized"}),
            ("GET", "/approvals", None),
            ("POST", f"/peers/{self.bot_id}/interrupt", {"reason": "user_stop"}),
            ("GET", "/tasks", None),
        ]
        for method, path, body in unauthorized_cases:
            with self.subTest(method=method, path=path):
                status, payload = self._request(method, path, body, token=None)
                self.assertEqual(status, 401, payload)
                self.assertEqual(payload.get("error"), "unauthorized")

        status, manifest = self._request("GET", "/bundle/manifest")
        self.assertEqual(status, 200, manifest)
        files = manifest.get("files") or {}
        self.assertIn("peers_client.py", files)
        self.assertIn("SKILL.md", files)
        self.assertTrue(files)
        for name, entry in files.items():
            self.assertTrue(str(entry.get("url") or "").startswith("/bundle/"), (name, entry))
        self.assertEqual(files["peers_client.py"]["url"], "/bundle/peers_client.py")

        status, api_manifest = self._request("GET", "/api/bundle/manifest")
        self.assertEqual(status, 200, api_manifest)
        api_files = api_manifest.get("files") or {}
        self.assertTrue(api_files)
        for name, entry in api_files.items():
            self.assertTrue(str(entry.get("url") or "").startswith("/api/bundle/"), (name, entry))

        status, raw, headers = self._raw_request("/bundle/peers_client.py")
        self.assertEqual(status, 200)
        self.assertEqual(hashlib.sha256(raw).hexdigest(), files["peers_client.py"]["sha256"])
        self.assertEqual(headers.get("X-Bundle-Sha256"), files["peers_client.py"]["sha256"])

        status, created = self._request(
            "POST",
            "/approvals",
            {"requester_id": self.bot_id, "title": "CF access route approval", "summary": "direct alias"},
        )
        self.assertEqual(status, 201, created)
        approval = created.get("approval") or {}
        approval_id = approval.get("id")
        self.assertIsInstance(approval_id, int)

        status, listing = self._request("GET", "/approvals")
        self.assertEqual(status, 200, listing)
        self.assertIn(approval_id, [row.get("id") for row in listing.get("approvals", [])])

        status, interrupted = self._request(
            "POST",
            f"/peers/{self.bot_id}/interrupt",
            {"reason": "user_stop", "room_id": f"direct:{self.bot_id}"},
        )
        self.assertEqual(status, 200, interrupted)
        self.assertTrue(interrupted.get("ok"))
        self.assertEqual(interrupted.get("peer_id"), self.bot_id)

        status, tasks = self._request("GET", "/tasks")
        self.assertEqual(status, 200, tasks)
        self.assertIn("tasks", tasks)
        self.assertIn("counts", tasks)

        status, resolve_payload = self._request(
            "POST",
            f"/approvals/{approval_id}/resolve",
            {"decision": "approved"},
        )
        self.assertEqual(status, 404, resolve_payload)


class RecordingHub:
    def __init__(self, direct_routes_available: bool) -> None:
        self.direct_routes_available = direct_routes_available
        self.client_bytes = b"# updated peers client\n"
        self.skill_bytes = b"# updated peers skill\n"
        self.requests: list[dict[str, object]] = []
        outer = self

        class Handler(BaseHTTPRequestHandler):
            def log_message(self, fmt: str, *args) -> None:
                return

            def do_GET(self) -> None:
                outer._handle(self)

            def do_POST(self) -> None:
                outer._handle(self)

        self.httpd = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.thread = threading.Thread(target=self.httpd.serve_forever, daemon=True)
        self.thread.start()
        host, port = self.httpd.server_address[:2]
        self.url = f"http://{host}:{port}"

    def close(self) -> None:
        self.httpd.shutdown()
        self.httpd.server_close()
        self.thread.join(timeout=2)

    def _send_json(self, handler: BaseHTTPRequestHandler, status: int, payload: object) -> None:
        raw = json.dumps(payload).encode("utf-8")
        handler.send_response(status)
        handler.send_header("Content-Type", "application/json")
        handler.send_header("Content-Length", str(len(raw)))
        handler.end_headers()
        handler.wfile.write(raw)

    def _send_bytes(self, handler: BaseHTTPRequestHandler, raw: bytes) -> None:
        handler.send_response(200)
        handler.send_header("Content-Type", "application/octet-stream")
        handler.send_header("Content-Length", str(len(raw)))
        handler.end_headers()
        handler.wfile.write(raw)

    def _manifest(self, base: str) -> dict:
        return {
            "version": "test-version",
            "files": {
                "peers_client.py": {
                    "sha256": hashlib.sha256(self.client_bytes).hexdigest(),
                    "size": len(self.client_bytes),
                    "url": f"{base}/peers_client.py",
                },
                "SKILL.md": {
                    "sha256": hashlib.sha256(self.skill_bytes).hexdigest(),
                    "size": len(self.skill_bytes),
                    "url": f"{base}/SKILL.md",
                },
            },
        }

    def _handle(self, handler: BaseHTTPRequestHandler) -> None:
        parsed = urllib.parse.urlsplit(handler.path)
        path = parsed.path
        length = int(handler.headers.get("Content-Length") or "0")
        body = handler.rfile.read(length) if length else b""
        self.requests.append(
            {
                "method": handler.command,
                "path": path,
                "body": body,
                "authorization": handler.headers.get("Authorization"),
            }
        )

        if handler.command == "POST" and path == "/list-peers":
            self._send_json(handler, 200, [{"id": "peer-2", "alias": "TargetBot"}])
            return
        if handler.command == "POST" and path == "/peers/peer-2/interrupt":
            if self.direct_routes_available:
                self._send_json(handler, 200, {"ok": True, "peer_id": "peer-2", "seq": 1})
            else:
                self._send_json(handler, 404, {"error": "not found"})
            return
        if handler.command == "POST" and path == "/api/peers/peer-2/interrupt":
            self._send_json(handler, 200, {"ok": True, "peer_id": "peer-2", "seq": 1})
            return
        if handler.command == "POST" and path == "/approvals":
            if self.direct_routes_available:
                self._send_json(handler, 201, {"ok": True, "approval": {"id": 42}})
            else:
                self._send_json(handler, 404, {"error": "not found"})
            return
        if handler.command == "POST" and path == "/api/approvals":
            self._send_json(handler, 201, {"ok": True, "approval": {"id": 42}})
            return
        if handler.command == "GET" and path == "/bundle/manifest":
            if self.direct_routes_available:
                self._send_json(handler, 200, self._manifest("/bundle"))
            else:
                self._send_json(handler, 404, {"error": "not found"})
            return
        if handler.command == "GET" and path == "/api/bundle/manifest":
            self._send_json(handler, 200, self._manifest("/api/bundle"))
            return
        if handler.command == "GET" and path == "/bundle/peers_client.py":
            if self.direct_routes_available:
                self._send_bytes(handler, self.client_bytes)
            else:
                self._send_json(handler, 404, {"error": "not found"})
            return
        if handler.command == "GET" and path == "/api/bundle/peers_client.py":
            self._send_bytes(handler, self.client_bytes)
            return
        if handler.command == "GET" and path == "/bundle/SKILL.md":
            if self.direct_routes_available:
                self._send_bytes(handler, self.skill_bytes)
            else:
                self._send_json(handler, 404, {"error": "not found"})
            return
        if handler.command == "GET" and path == "/api/bundle/SKILL.md":
            self._send_bytes(handler, self.skill_bytes)
            return
        self._send_json(handler, 404, {"error": "not found"})

    def paths(self) -> list[str]:
        return [str(row["path"]) for row in self.requests]


class PeersClientRouteSelectionTests(unittest.TestCase):
    def _exercise_client(self, hub: RecordingHub, root: Path) -> tuple[list[str], bytes, bytes]:
        client = peers_client.PeersClient(
            broker_url=hub.url,
            broker_auth=TOKEN,
            name="RouteTestClient",
            state_dir=root / "state",
            retry_delays=(),
        )
        interrupt_result = client.interrupt_peer("peer-2", reason="user_stop")
        self.assertTrue(interrupt_result["ok"])
        approval_result = client.approval_request(
            "Route selection approval",
            summary="direct-first",
            requester_id="requester-1",
        )
        self.assertEqual(approval_result["approval"]["id"], 42)

        script_target = root / "peers_client.py"
        script_target.write_text("# old peers client\n", encoding="utf-8")
        skill_target = root / "skills" / "peers" / "SKILL.md"
        skill_target.parent.mkdir(parents=True)
        skill_target.write_text("# old skill\n", encoding="utf-8")
        update_result = client.self_update(target_path=script_target, skill_paths=[skill_target])
        self.assertTrue(update_result["ok"])
        self.assertEqual(len(update_result["updated"]), 2)
        return hub.paths(), script_target.read_bytes(), skill_target.read_bytes()

    def test_peers_client_prefers_direct_routes_without_api_fallback(self) -> None:
        hub = RecordingHub(direct_routes_available=True)
        try:
            with tempfile.TemporaryDirectory() as tmp:
                paths, client_raw, skill_raw = self._exercise_client(hub, Path(tmp))
        finally:
            hub.close()

        self.assertEqual(
            paths,
            [
                "/list-peers",
                "/peers/peer-2/interrupt",
                "/approvals",
                "/bundle/manifest",
                "/bundle/peers_client.py",
                "/bundle/SKILL.md",
            ],
        )
        self.assertFalse(any(path.startswith("/api/") for path in paths), paths)
        self.assertEqual(client_raw, hub.client_bytes)
        self.assertEqual(skill_raw, hub.skill_bytes)
        self.assertTrue(all(row["authorization"] == f"Bearer {TOKEN}" for row in hub.requests))

    def test_peers_client_falls_back_to_api_routes_on_404(self) -> None:
        hub = RecordingHub(direct_routes_available=False)
        try:
            with tempfile.TemporaryDirectory() as tmp:
                paths, client_raw, skill_raw = self._exercise_client(hub, Path(tmp))
        finally:
            hub.close()

        self.assertEqual(
            paths,
            [
                "/list-peers",
                "/peers/peer-2/interrupt",
                "/api/peers/peer-2/interrupt",
                "/approvals",
                "/api/approvals",
                "/bundle/manifest",
                "/api/bundle/manifest",
                "/api/bundle/peers_client.py",
                "/api/bundle/SKILL.md",
            ],
        )
        self.assertEqual(client_raw, hub.client_bytes)
        self.assertEqual(skill_raw, hub.skill_bytes)
        self.assertTrue(all(row["authorization"] == f"Bearer {TOKEN}" for row in hub.requests))


class LegacyPlainTextBundleHub:
    """Older broker shape: every non-/api GET is a 200 text/plain broker stub."""

    STUB = b"claude-peers broker"

    def __init__(self) -> None:
        self.payloads = {
            "peers_client.py": b"# updated peers client\n",
            "cli_bridge.py": b"# updated cli bridge\n",
            "herdr_bridge.py": b"# updated herdr bridge\n",
            "openbot_bridge.py": b"# updated openbot bridge\n",
            "service_bridge.py": b"# updated service bridge\n",
            "SKILL.md": b"# updated peers skill\n",
        }
        self.requests: list[dict[str, object]] = []
        outer = self

        class Handler(BaseHTTPRequestHandler):
            def log_message(self, fmt: str, *args) -> None:
                return

            def do_GET(self) -> None:
                outer._handle(self)

        self.httpd = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.thread = threading.Thread(target=self.httpd.serve_forever, daemon=True)
        self.thread.start()
        host, port = self.httpd.server_address[:2]
        self.url = f"http://{host}:{port}"

    def close(self) -> None:
        self.httpd.shutdown()
        self.httpd.server_close()
        self.thread.join(timeout=2)

    def paths(self) -> list[str]:
        return [str(row["path"]) for row in self.requests]

    def _manifest(self) -> dict:
        return {
            "version": "legacy-test-version",
            "files": {
                name: {
                    "sha256": hashlib.sha256(raw).hexdigest(),
                    "size": len(raw),
                    # Deliberately point at direct bundle URLs even in the API manifest so
                    # peers_client exercises the direct-file legacy fallback too.
                    "url": "/bundle/" + urllib.parse.quote(name, safe=""),
                }
                for name, raw in self.payloads.items()
            },
        }

    def _send_json(self, handler: BaseHTTPRequestHandler, payload: object) -> None:
        raw = json.dumps(payload).encode("utf-8")
        handler.send_response(200)
        handler.send_header("Content-Type", "application/json")
        handler.send_header("Content-Length", str(len(raw)))
        handler.end_headers()
        handler.wfile.write(raw)

    def _send_bytes(self, handler: BaseHTTPRequestHandler, raw: bytes) -> None:
        handler.send_response(200)
        handler.send_header("Content-Type", "application/octet-stream")
        handler.send_header("Content-Length", str(len(raw)))
        handler.end_headers()
        handler.wfile.write(raw)

    def _send_legacy_stub(self, handler: BaseHTTPRequestHandler) -> None:
        handler.send_response(200)
        handler.send_header("Content-Type", "text/plain; charset=utf-8")
        handler.send_header("Content-Length", str(len(self.STUB)))
        handler.end_headers()
        handler.wfile.write(self.STUB)

    def _handle(self, handler: BaseHTTPRequestHandler) -> None:
        path = urllib.parse.urlsplit(handler.path).path
        self.requests.append(
            {
                "method": handler.command,
                "path": path,
                "authorization": handler.headers.get("Authorization"),
            }
        )
        if handler.command == "GET" and path.startswith("/bundle/"):
            self._send_legacy_stub(handler)
            return
        if handler.command == "GET" and path == "/api/bundle/manifest":
            self._send_json(handler, self._manifest())
            return
        if handler.command == "GET" and path.startswith("/api/bundle/"):
            name = urllib.parse.unquote(path[len("/api/bundle/"):])
            raw = self.payloads.get(name)
            if raw is not None:
                self._send_bytes(handler, raw)
                return
        raw = json.dumps({"error": "not found"}).encode("utf-8")
        handler.send_response(404)
        handler.send_header("Content-Type", "application/json")
        handler.send_header("Content-Length", str(len(raw)))
        handler.end_headers()
        handler.wfile.write(raw)


class LegacyPlainTextBundleFallbackTests(unittest.TestCase):
    def _write_old_targets(self, root: Path, adapter: str) -> tuple[Path, Path]:
        script_target = root / adapter
        script_target.write_text("# old adapter\n", encoding="utf-8")
        skill_target = root / "skills" / "peers" / "SKILL.md"
        skill_target.parent.mkdir(parents=True)
        skill_target.write_text("# old skill\n", encoding="utf-8")
        return script_target, skill_target

    def _assert_legacy_fallback_paths(self, paths: list[str], adapter: str) -> None:
        self.assertEqual(
            paths,
            [
                "/bundle/manifest",
                "/api/bundle/manifest",
                f"/bundle/{adapter}",
                f"/api/bundle/{adapter}",
                "/bundle/SKILL.md",
                "/api/bundle/SKILL.md",
            ],
        )

    def test_peers_client_falls_back_when_legacy_gets_are_plain_text(self) -> None:
        hub = LegacyPlainTextBundleHub()
        try:
            with tempfile.TemporaryDirectory() as tmp:
                root = Path(tmp)
                script_target, skill_target = self._write_old_targets(root, "peers_client.py")
                client = peers_client.PeersClient(
                    broker_url=hub.url,
                    broker_auth=f"Bearer {TOKEN}",
                    name="LegacyRouteTestClient",
                    state_dir=root / "state",
                    retry_delays=(),
                )
                result = client.self_update(force=True, target_path=script_target, skill_paths=[skill_target])
                self.assertTrue(result["ok"])
                self.assertEqual(script_target.read_bytes(), hub.payloads["peers_client.py"])
                self.assertEqual(skill_target.read_bytes(), hub.payloads["SKILL.md"])
                self._assert_legacy_fallback_paths(hub.paths(), "peers_client.py")
                self.assertTrue(all(row["authorization"] == f"Bearer {TOKEN}" for row in hub.requests))
        finally:
            hub.close()

    def test_bridges_fall_back_when_legacy_gets_are_plain_text(self) -> None:
        cases = [
            ("cli", cli_bridge.self_update_from_hub, "cli_bridge.py"),
            ("herdr", herdr_bridge.self_update_from_hub, "herdr_bridge.py"),
            ("openbot", openbot_bridge.self_update_from_hub, "openbot_bridge.py"),
            ("service", service_bridge.self_update_from_hub, "service_bridge.py"),
        ]
        for label, update_func, adapter in cases:
            with self.subTest(label=label):
                hub = LegacyPlainTextBundleHub()
                try:
                    with tempfile.TemporaryDirectory() as tmp:
                        root = Path(tmp)
                        script_target, skill_target = self._write_old_targets(root, adapter)
                        result = update_func(
                            hub.url,
                            f"Bearer {TOKEN}",
                            force=True,
                            target_path=script_target,
                            skill_paths=[skill_target],
                        )
                        self.assertTrue(result["ok"])
                        self.assertEqual(script_target.read_bytes(), hub.payloads[adapter])
                        self.assertEqual(skill_target.read_bytes(), hub.payloads["SKILL.md"])
                        self._assert_legacy_fallback_paths(hub.paths(), adapter)
                        self.assertTrue(all(row["authorization"] == f"Bearer {TOKEN}" for row in hub.requests))
                finally:
                    hub.close()


if __name__ == "__main__":
    unittest.main()
