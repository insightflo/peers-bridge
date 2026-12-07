from __future__ import annotations

import json
import os
import secrets
import signal
import socket
import subprocess
import tempfile
import time
import unittest
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[1]
BROKER_PATH = REPO_ROOT / "broker.remote-hub.ts"


def _free_port() -> int:
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        return int(sock.getsockname()[1])


def _clean_env(port: int, db_path: Path, host: str, token: str | None) -> dict[str, str]:
    env = os.environ.copy()
    for key in (
        "CLAUDE_PEERS_HUB_TOKEN",
        "CLAUDE_PEERS_HOST",
        "CLAUDE_PEERS_PORT",
        "CLAUDE_PEERS_DB",
        "CLAUDE_PEERS_ALLOW_INSECURE_PUBLIC",
    ):
        env.pop(key, None)
    env["CLAUDE_PEERS_PORT"] = str(port)
    env["CLAUDE_PEERS_HOST"] = host
    env["CLAUDE_PEERS_DB"] = str(db_path)
    if token is not None:
        env["CLAUDE_PEERS_HUB_TOKEN"] = token
    return env


def _http_json(
    url: str,
    *,
    method: str = "GET",
    payload: dict | None = None,
    token: str | None = None,
) -> tuple[int, dict]:
    headers: dict[str, str] = {}
    data: bytes | None = None
    if token:
        headers["Authorization"] = f"Bearer {token}"
    if payload is not None:
        data = json.dumps(payload).encode("utf-8")
        headers["Content-Type"] = "application/json"
    req = urllib.request.Request(url, data=data, headers=headers, method=method)
    try:
        with urllib.request.urlopen(req, timeout=5.0) as resp:
            body = resp.read().decode("utf-8")
            return resp.status, (json.loads(body) if body else {})
    except urllib.error.HTTPError as exc:
        body = exc.read().decode("utf-8", errors="replace")
        try:
            parsed = json.loads(body) if body else {}
        except json.JSONDecodeError:
            parsed = {"raw": body}
        return exc.code, parsed


def _start_broker(port: int, db_path: Path, host: str, token: str | None) -> subprocess.Popen[str]:
    env = _clean_env(port, db_path, host, token)
    proc = subprocess.Popen(
        ["bun", str(BROKER_PATH)],
        env=env,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
    )
    base = f"http://127.0.0.1:{port}"
    deadline = time.time() + 10.0
    while time.time() < deadline:
        if proc.poll() is not None:
            _, stderr = proc.communicate(timeout=2.0)
            raise RuntimeError(f"Broker exited early ({proc.returncode}): {stderr}")
        try:
            status, _ = _http_json(f"{base}/health", token=token)
            if status == 200:
                return proc
        except Exception:
            time.sleep(0.05)
    proc.terminate()
    raise RuntimeError("Broker failed to start in time")


def _stop_broker_fast(proc: subprocess.Popen[str]) -> float:
    start = time.monotonic()
    if proc.poll() is None:
        proc.send_signal(signal.SIGTERM)
        proc.wait(timeout=2.0)
    elapsed = time.monotonic() - start
    if proc.stdout:
        proc.stdout.close()
    if proc.stderr:
        proc.stderr.close()
    return elapsed


class NonLoopbackAuthGuardTests(unittest.TestCase):
    def test_non_loopback_without_token_refused(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            port = _free_port()
            env = _clean_env(port, Path(tmp) / "peers.db", host="0.0.0.0", token=None)
            t0 = time.monotonic()
            res = subprocess.run(
                ["bun", str(BROKER_PATH)],
                env=env,
                capture_output=True,
                text=True,
                timeout=5.0,
            )
            elapsed = time.monotonic() - t0
            self.assertNotEqual(res.returncode, 0)
            self.assertLess(elapsed, 3.0)
            self.assertIn("0.0.0.0", res.stderr)
            self.assertIn("CLAUDE_PEERS_HUB_TOKEN", res.stderr)
            self.assertIn("openssl rand -hex 32", res.stderr)
            self.assertIn("127.0.0.1", res.stderr)

    def test_non_loopback_with_placeholder_token_refused(self) -> None:
        placeholders = [
            "change-me-to-a-long-random-token",
            "Change-Me",
            "<your_hub_token>",
        ]
        for bad_token in placeholders:
            with self.subTest(token=bad_token), tempfile.TemporaryDirectory() as tmp:
                port = _free_port()
                env = _clean_env(port, Path(tmp) / "peers.db", host="0.0.0.0", token=bad_token)
                res = subprocess.run(
                    ["bun", str(BROKER_PATH)],
                    env=env,
                    capture_output=True,
                    text=True,
                    timeout=5.0,
                )
                self.assertNotEqual(res.returncode, 0)
                self.assertIn("CLAUDE_PEERS_HUB_TOKEN", res.stderr)
                self.assertIn("openssl rand -hex 32", res.stderr)

    def test_non_loopback_with_strong_token_starts_and_exits_promptly(self) -> None:
        token = secrets.token_hex(32)
        with tempfile.TemporaryDirectory() as tmp:
            port = _free_port()
            proc = _start_broker(port, Path(tmp) / "peers.db", host="0.0.0.0", token=token)
            try:
                base = f"http://127.0.0.1:{port}"
                status, data = _http_json(f"{base}/health", token=token)
                self.assertEqual(status, 200)
                self.assertEqual(data.get("status"), "ok")

                # Protected API endpoint enforces Bearer auth
                unauth_status, _ = _http_json(f"{base}/api/peers")
                self.assertEqual(unauth_status, 401)
                auth_status, _ = _http_json(f"{base}/api/peers", token=token)
                self.assertEqual(auth_status, 200)
            finally:
                elapsed = _stop_broker_fast(proc)
            self.assertLess(elapsed, 2.0)

    def test_loopback_with_empty_token_starts_and_serves_health(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            port = _free_port()
            proc = _start_broker(port, Path(tmp) / "peers.db", host="127.0.0.1", token="")
            try:
                base = f"http://127.0.0.1:{port}"
                status, data = _http_json(f"{base}/health")
                self.assertEqual(status, 200)
                self.assertEqual(data.get("status"), "ok")
            finally:
                elapsed = _stop_broker_fast(proc)
            self.assertLess(elapsed, 2.0)


class McpAliasResolutionTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.port = _free_port()
        self.token = secrets.token_hex(24)
        self.base = f"http://127.0.0.1:{self.port}"
        self.proc = _start_broker(
            self.port,
            Path(self.tmp.name) / "peers.db",
            host="127.0.0.1",
            token=self.token,
        )

    def tearDown(self) -> None:
        _stop_broker_fast(self.proc)
        self.tmp.cleanup()

    def _mcp_call(self, query: str, method: str, params: dict | None = None, req_id: int = 1) -> tuple[int, dict]:
        payload: dict = {"jsonrpc": "2.0", "id": req_id, "method": method}
        if params is not None:
            payload["params"] = params
        return _http_json(
            f"{self.base}/mcp?{query}",
            method="POST",
            payload=payload,
            token=self.token,
        )

    def test_mcp_alias_resolves_existing_peer_identically_to_peer_id(self) -> None:
        status, reg = _http_json(
            f"{self.base}/register",
            method="POST",
            payload={
                "pid": os.getpid(),
                "cwd": "/tmp/atlas",
                "logical_name": "AtlasBot",
                "summary": "Atlas test peer",
            },
            token=self.token,
        )
        self.assertEqual(status, 200)
        peer_id = reg["id"]
        self.assertEqual(reg["alias"], "AtlasBot")

        # Initialize via ?peer=<id> vs ?alias=<Alias> (exact & case-insensitive)
        s_peer, init_peer = self._mcp_call(
            f"peer={urllib.parse.quote(peer_id)}",
            "initialize",
            {"protocolVersion": "2025-03-26"},
            req_id=1,
        )
        s_alias, init_alias = self._mcp_call(
            "alias=AtlasBot",
            "initialize",
            {"protocolVersion": "2025-03-26"},
            req_id=2,
        )
        s_alias_ci, init_alias_ci = self._mcp_call(
            "alias=atlasbot",
            "initialize",
            {"protocolVersion": "2025-03-26"},
            req_id=3,
        )

        self.assertEqual(s_peer, 200)
        self.assertEqual(s_alias, 200)
        self.assertEqual(s_alias_ci, 200)

        expected_bound = f"Bound sender peer: {peer_id}."
        self.assertIn(expected_bound, init_peer["result"]["instructions"])
        self.assertIn(expected_bound, init_alias["result"]["instructions"])
        self.assertIn(expected_bound, init_alias_ci["result"]["instructions"])

        # tools/list via ?peer=<id> and ?alias=<Alias> must match identically
        s_tl_peer, tl_peer = self._mcp_call(f"peer={urllib.parse.quote(peer_id)}", "tools/list", req_id=4)
        s_tl_alias, tl_alias = self._mcp_call("alias=atlasbot", "tools/list", req_id=5)
        self.assertEqual(s_tl_peer, 200)
        self.assertEqual(s_tl_alias, 200)
        self.assertEqual(tl_alias["result"]["tools"], tl_peer["result"]["tools"])
        tool_names = {t["name"] for t in tl_alias["result"]["tools"]}
        self.assertIn("list_peers", tool_names)
        self.assertIn("send_message", tool_names)

        # Ensure no duplicate peer was created
        _, peers_resp = _http_json(f"{self.base}/api/peers", token=self.token)
        atlas_peers = [p for p in peers_resp["peers"] if (p.get("alias") or "").lower() == "atlasbot"]
        self.assertEqual(len(atlas_peers), 1)
        self.assertEqual(atlas_peers[0]["id"], peer_id)

    def test_mcp_alias_auto_creates_managed_peer_and_validates_alias(self) -> None:
        # Unknown valid alias auto-registers a managed MCP peer
        s1, init1 = self._mcp_call(
            "alias=FreshMcpBot",
            "initialize",
            {"protocolVersion": "2025-03-26"},
            req_id=10,
        )
        self.assertEqual(s1, 200)
        instr1 = init1["result"]["instructions"]
        self.assertIn("Bound sender peer: ", instr1)

        # Look up auto-created peer in /api/peers
        _, peers_resp = _http_json(f"{self.base}/api/peers", token=self.token)
        matches = [p for p in peers_resp["peers"] if p.get("alias") == "FreshMcpBot"]
        self.assertEqual(len(matches), 1)
        auto_id = matches[0]["id"]
        self.assertEqual(matches[0]["status"], "online")
        self.assertIn(f"Bound sender peer: {auto_id}.", instr1)

        # Subsequent case-insensitive ?alias= and ?name= reuse the exact same peer ID
        s2, init2 = self._mcp_call("alias=freshmcpbot", "initialize", {"protocolVersion": "2025-03-26"}, req_id=11)
        s3, init3 = self._mcp_call("name=FreshMcpBot", "initialize", {"protocolVersion": "2025-03-26"}, req_id=12)
        self.assertEqual(s2, 200)
        self.assertEqual(s3, 200)
        self.assertIn(f"Bound sender peer: {auto_id}.", init2["result"]["instructions"])
        self.assertIn(f"Bound sender peer: {auto_id}.", init3["result"]["instructions"])

        # Invalid alias returns a clear 400 JSON-RPC error
        s_bad, err_bad = self._mcp_call("alias=!!!bad!!!", "initialize", {"protocolVersion": "2025-03-26"}, req_id=13)
        self.assertEqual(s_bad, 400)
        self.assertEqual(err_bad["error"]["code"], -32602)
        self.assertEqual(err_bad["id"], 13)

        s_empty, err_empty = self._mcp_call("alias=", "initialize", {"protocolVersion": "2025-03-26"}, req_id=14)
        self.assertEqual(s_empty, 400)
        self.assertEqual(err_empty["error"]["code"], -32602)


if __name__ == "__main__":
    unittest.main()
