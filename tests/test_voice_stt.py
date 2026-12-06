import base64
import hashlib
import hmac
import json
import os
import socket
import subprocess
import sys
import time
import urllib.error
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent


def _free_port() -> int:
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


def _start_broker(tmp_path: Path, extra_env: dict[str, str] | None = None):
    port = _free_port()
    token = "voice-test-token"
    env = os.environ.copy()
    env.update(
        {
            "CLAUDE_PEERS_HOST": "127.0.0.1",
            "CLAUDE_PEERS_PORT": str(port),
            "CLAUDE_PEERS_HUB_TOKEN": token,
            "CLAUDE_PEERS_DB": str(tmp_path / "peers.db"),
            "LIVEKIT_URL": "",
            "LIVEKIT_API_KEY": "",
            "LIVEKIT_API_SECRET": "",
        }
    )
    if extra_env:
        env.update(extra_env)
    proc = subprocess.Popen(
        ["bun", str(ROOT / "broker.remote-hub.ts")],
        env=env,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
    )
    base = f"http://127.0.0.1:{port}"
    deadline = time.time() + 10
    while time.time() < deadline:
        try:
            with urllib.request.urlopen(f"{base}/health", timeout=1) as resp:
                if resp.status == 200:
                    return proc, base, token
        except Exception:
            time.sleep(0.1)
    proc.kill()
    raise RuntimeError("broker failed to start")


def _req(base: str, token: str, method: str, path: str, body: dict | None = None):
    data = json.dumps(body).encode() if body is not None else None
    headers = {"Authorization": f"Bearer {token}"}
    if data is not None:
        headers["Content-Type"] = "application/json"
    req = urllib.request.Request(f"{base}{path}", data=data, headers=headers, method=method)
    try:
        with urllib.request.urlopen(req, timeout=5) as resp:
            return resp.status, json.loads(resp.read().decode())
    except urllib.error.HTTPError as e:
        return e.code, json.loads(e.read().decode())


def test_voice_config_disabled_and_token_503(tmp_path: Path):
    proc, base, token = _start_broker(tmp_path)
    try:
        st, cfg = _req(base, token, "GET", "/api/voice/config")
        assert st == 200
        assert cfg["livekit_enabled"] is False
        assert cfg["model"] == "deepgram/nova-3"
        assert cfg["language"] == "ko"

        st2, body2 = _req(base, token, "POST", "/api/voice/token", {"language": "ko"})
        assert st2 == 503
        assert body2["error"] == "livekit_not_configured"
    finally:
        proc.terminate()
        proc.wait(timeout=5)


def test_voice_token_signs_valid_livekit_hs256_jwt(tmp_path: Path):
    secret = "lk-super-secret-signing-key-123456"
    proc, base, token = _start_broker(
        tmp_path,
        {
            "LIVEKIT_URL": "wss://demo.livekit.cloud/",
            "LIVEKIT_API_KEY": "APIkey123",
            "LIVEKIT_API_SECRET": secret,
            "LIVEKIT_STT_AGENT_NAME": "peers-stt",
            "LIVEKIT_STT_MODEL": "deepgram/nova-3",
            "LIVEKIT_STT_LANGUAGE": "ko",
        },
    )
    try:
        st, cfg = _req(base, token, "GET", "/api/voice/config")
        assert st == 200
        assert cfg["livekit_enabled"] is True
        assert cfg["url"] == "wss://demo.livekit.cloud"
        assert "api_secret" not in cfg
        assert "APIkey123" not in json.dumps(cfg)

        st2, tok = _req(
            base,
            token,
            "POST",
            "/api/voice/token",
            {"language": "ko", "room_id": "grp:team1", "identity": "ceo"},
        )
        assert st2 == 200
        assert tok["ok"] is True
        assert tok["url"] == "wss://demo.livekit.cloud"
        assert tok["room"].startswith("stt-")
        assert tok["agent_name"] == "peers-stt"

        parts = tok["token"].split(".")
        assert len(parts) == 3
        signing_input = f"{parts[0]}.{parts[1]}".encode()
        expected_sig = base64.urlsafe_b64encode(
            hmac.new(secret.encode(), signing_input, hashlib.sha256).digest()
        ).rstrip(b"=").decode()
        assert parts[2] == expected_sig

        padded = parts[1] + "=" * (-len(parts[1]) % 4)
        claims = json.loads(base64.urlsafe_b64decode(padded))
        assert claims["iss"] == "APIkey123"
        assert claims["sub"] == "ceo"
        assert claims["video"]["roomJoin"] is True
        assert claims["video"]["room"] == tok["room"]
        assert claims["video"]["canPublish"] is True
        assert claims["video"]["canPublishData"] is True
        agents = claims["roomConfig"]["agents"]
        assert len(agents) == 1
        assert agents[0]["agentName"] == "peers-stt"
        meta = json.loads(agents[0]["metadata"])
        assert meta["model"] == "deepgram/nova-3"
        assert meta["language"] == "ko"
        assert meta["chat_room_id"] == "grp:team1"
    finally:
        proc.terminate()
        proc.wait(timeout=5)


def test_worker_python_syntax_valid():
    worker = ROOT / "services" / "livekit-stt-worker" / "worker.py"
    res = subprocess.run(
        [sys.executable, "-m", "py_compile", str(worker)],
        capture_output=True,
        text=True,
    )
    assert res.returncode == 0, res.stderr


def test_voice_config_put_and_delete_persists_in_hub_settings(tmp_path: Path):
    env_sync = tmp_path / "livekit.env"
    proc, base, token = _start_broker(
        tmp_path,
        {"CLAUDE_PEERS_VOICE_ENV_FILE": str(env_sync)},
    )
    try:
        # Initially disabled
        st, cfg = _req(base, token, "GET", "/api/voice/config")
        assert st == 200
        assert cfg["livekit_enabled"] is False
        assert cfg["source"] == "none"

        # Invalid URL rejected
        st_bad, _ = _req(base, token, "PUT", "/api/voice/config", {"url": "http://invalid"})
        assert st_bad == 400

        # Save LiveKit credentials from UI
        st_put, saved = _req(
            base,
            token,
            "PUT",
            "/api/voice/config",
            {
                "url": "wss://ui-project.livekit.cloud",
                "api_key": "APIui123456",
                "api_secret": "ui-secret-xyz",
                "model": "deepgram/nova-3",
                "language": "ko",
            },
        )
        assert st_put == 200
        assert saved["livekit_enabled"] is True
        assert saved["source"] == "ui"
        assert saved["api_key_set"] is True
        assert saved["api_secret_set"] is True
        assert "ui-secret-xyz" not in json.dumps(saved)
        assert env_sync.is_file()
        assert "LIVEKIT_API_SECRET=ui-secret-xyz" in env_sync.read_text()

        # Token minting now succeeds immediately
        st_tok, tok = _req(base, token, "POST", "/api/voice/token", {"language": "ko"})
        assert st_tok == 200
        assert tok["url"] == "wss://ui-project.livekit.cloud"

        # Updating language without re-sending secret preserves secret
        st_upd, updated = _req(
            base,
            token,
            "PUT",
            "/api/voice/config",
            {"url": "wss://ui-project.livekit.cloud", "language": "multi"},
        )
        assert st_upd == 200
        assert updated["livekit_enabled"] is True
        assert updated["language"] == "multi"

        # Delete clears UI config
        st_del, cleared = _req(base, token, "DELETE", "/api/voice/config")
        assert st_del == 200
        assert cleared["livekit_enabled"] is False
    finally:
        proc.terminate()
        proc.wait(timeout=5)


def test_voice_connection_test_and_worker_heartbeat(tmp_path: Path):
    import http.server
    import threading

    received_auth: list[str] = []
    auth_mode = {"status": 200}

    class _MockLiveKitHandler(http.server.BaseHTTPRequestHandler):
        def do_POST(self):
            if self.path == "/twirp/livekit.RoomService/ListRooms":
                received_auth.append(self.headers.get("Authorization", ""))
                code = auth_mode["status"]
                self.send_response(code)
                self.send_header("Content-Type", "application/json")
                self.end_headers()
                self.wfile.write(b'{"rooms":[]}' if code == 200 else b'{"msg":"invalid"}')
                return
            self.send_response(404)
            self.end_headers()

        def log_message(self, format, *args):
            return

    lk_port = _free_port()
    srv = http.server.ThreadingHTTPServer(("127.0.0.1", lk_port), _MockLiveKitHandler)
    t = threading.Thread(target=srv.serve_forever, daemon=True)
    t.start()

    proc, base, token = _start_broker(tmp_path)
    try:
        # 1) Missing credentials returns ok=False clearly
        st, r1 = _req(base, token, "POST", "/api/voice/test", {})
        assert st == 200
        assert r1["ok"] is False
        assert r1["server_auth_ok"] is False

        # 2) Valid mock LiveKit server, but worker offline -> server_auth_ok=True, worker_online=False
        payload = {
            "url": f"ws://127.0.0.1:{lk_port}",
            "api_key": "APItest123",
            "api_secret": "super-secret-for-test",
            "model": "deepgram/nova-3",
        }
        st2, r2 = _req(base, token, "POST", "/api/voice/test", payload)
        assert st2 == 200
        assert r2["server_auth_ok"] is True
        assert r2["worker_online"] is False
        assert r2["ok"] is False
        assert r2["latency_ms"] >= 1
        assert received_auth and received_auth[-1].startswith("Bearer ")

        # 3) Worker sends heartbeat -> now GET /api/voice/config and POST /api/voice/test report worker_online=True & ok=True
        st_hb, hb = _req(
            base,
            token,
            "POST",
            "/api/voice/worker-heartbeat",
            {"agent_name": "peers-stt", "model": "deepgram/nova-3"},
        )
        assert st_hb == 200
        assert hb["ok"] is True

        st_cfg, cfg = _req(base, token, "GET", "/api/voice/config")
        assert st_cfg == 200
        assert cfg["worker_online"] is True

        st3, r3 = _req(base, token, "POST", "/api/voice/test", payload)
        assert st3 == 200
        assert r3["ok"] is True
        assert r3["server_auth_ok"] is True
        assert r3["worker_online"] is True

        # 4) Bad credentials (401 from LiveKit) -> server_auth_ok=False
        auth_mode["status"] = 401
        st4, r4 = _req(base, token, "POST", "/api/voice/test", payload)
        assert st4 == 200
        assert r4["ok"] is False
        assert r4["server_auth_ok"] is False
        assert "401" in r4["detail"]
    finally:
        proc.terminate()
        proc.wait(timeout=5)
        srv.shutdown()
        srv.server_close()
