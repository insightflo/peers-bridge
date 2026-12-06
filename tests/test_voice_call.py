from __future__ import annotations

import base64
import importlib.util
import json
import os
import socket
import subprocess
import tempfile
import time
import unittest
import urllib.request
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[1]
BROKER_PATH = REPO_ROOT / "broker.remote-hub.ts"
WORKER_PATH = REPO_ROOT / "services" / "livekit-stt-worker" / "worker.py"
TOKEN = "test-voice-call-token"


def _free_port() -> int:
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        return int(sock.getsockname()[1])


def _decode_jwt_payload(jwt_str: str) -> dict:
    parts = jwt_str.split(".")
    assert len(parts) == 3
    padded = parts[1] + "=" * (-len(parts[1]) % 4)
    return json.loads(base64.urlsafe_b64decode(padded.encode("ascii")).decode("utf-8"))


class BrokerVoiceCallAndPerBotVoiceTests(unittest.TestCase):
    def _start_broker(self, extra_env: dict[str, str] | None = None) -> tuple[subprocess.Popen, str, tempfile.TemporaryDirectory]:
        tmp = tempfile.TemporaryDirectory()
        db_path = Path(tmp.name) / "peers.db"
        port = _free_port()
        base = f"http://127.0.0.1:{port}"
        env = os.environ.copy()
        for k in (
            "LIVEKIT_URL",
            "LIVEKIT_API_KEY",
            "LIVEKIT_API_SECRET",
            "ELEVENLABS_API_KEY",
            "OPENAI_API_KEY",
            "DEEPGRAM_API_KEY",
            "PEERS_TTS_PROVIDER",
            "PEERS_TTS_API_KEY",
        ):
            env.pop(k, None)
        env.update(
            {
                "CLAUDE_PEERS_PORT": str(port),
                "CLAUDE_PEERS_HOST": "127.0.0.1",
                "CLAUDE_PEERS_DB": str(db_path),
                "CLAUDE_PEERS_HUB_TOKEN": TOKEN,
            }
        )
        if extra_env:
            env.update(extra_env)
        proc = subprocess.Popen(
            ["bun", str(BROKER_PATH)],
            env=env,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        deadline = time.time() + 10.0
        while time.time() < deadline:
            try:
                with urllib.request.urlopen(f"{base}/health", timeout=0.5) as resp:
                    if resp.status == 200:
                        return proc, base, tmp
            except Exception:
                time.sleep(0.1)
        proc.terminate()
        tmp.cleanup()
        raise RuntimeError("Broker failed to start in time")

    def _stop_broker(self, proc: subprocess.Popen, tmp: tempfile.TemporaryDirectory) -> None:
        if proc.poll() is None:
            proc.terminate()
            try:
                proc.wait(timeout=3.0)
            except subprocess.TimeoutExpired:
                proc.kill()
        tmp.cleanup()

    def _req(self, base: str, method: str, path: str, body: dict | None = None) -> dict:
        headers = {"Authorization": f"Bearer {TOKEN}"}
        data = None
        if body is not None:
            headers["Content-Type"] = "application/json"
            data = json.dumps(body).encode("utf-8")
        req = urllib.request.Request(f"{base}{path}", data=data, headers=headers, method=method)
        with urllib.request.urlopen(req, timeout=5.0) as resp:
            return json.loads(resp.read().decode("utf-8"))

    def test_per_bot_distinct_voices_patch_and_turn_fallback_call_token(self) -> None:
        proc, base, tmp = self._start_broker()
        try:
            b1 = self._req(base, "POST", "/api/peers", {"alias": "BotAlpha", "role": "peer", "summary": "Alpha"})
            b2 = self._req(base, "POST", "/api/peers", {"alias": "BotBeta", "role": "peer", "summary": "Beta"})
            catalog = self._req(base, "GET", "/api/voice/voices")
            self.assertTrue(catalog["ok"])
            self.assertGreaterEqual(len(catalog["presets"]), 6)

            # Every peer gets an effective_voice_id automatically
            snap = self._req(base, "GET", "/api/snapshot")
            by_id = {p["id"]: p for p in snap["peers"]}
            self.assertTrue(by_id[b1["id"]]["effective_voice_id"])
            self.assertTrue(by_id[b2["id"]]["effective_voice_id"])

            # Patch BotAlpha to explicit ElevenLabs voice
            self._req(
                base,
                "PATCH",
                f"/api/peers/{b1['id']}",
                {"voice_id": "pNInz6obpgDQGcFmaJgB", "voice_label": "Adam · 묵직한 남성"},
            )
            snap2 = self._req(base, "GET", "/api/snapshot")
            by_id2 = {p["id"]: p for p in snap2["peers"]}
            self.assertEqual(by_id2[b1["id"]]["voice_id"], "pNInz6obpgDQGcFmaJgB")
            self.assertEqual(by_id2[b1["id"]]["effective_voice_id"], "pNInz6obpgDQGcFmaJgB")
            self.assertEqual(by_id2[b1["id"]]["effective_voice_label"], "Adam · 묵직한 남성")

            # Without LiveKit env, POST /api/voice/call/token returns graceful mode="turn"
            call_tok = self._req(base, "POST", "/api/voice/call/token", {"peer_id": b1["id"]})
            self.assertTrue(call_tok["ok"])
            self.assertEqual(call_tok["mode"], "turn")
            self.assertFalse(call_tok["livekit_enabled"])
            self.assertEqual(call_tok["voice_id"], "pNInz6obpgDQGcFmaJgB")
            self.assertEqual(call_tok["chat_room_id"], f"direct:{b1['id']}")

            # Clearing voice_id resets to auto-assigned preset
            self._req(base, "PATCH", f"/api/peers/{b1['id']}", {"voice_id": "", "voice_label": ""})
            snap3 = self._req(base, "GET", "/api/snapshot")
            by_id3 = {p["id"]: p for p in snap3["peers"]}
            self.assertIsNone(by_id3[b1["id"]]["voice_id"])
            self.assertTrue(by_id3[b1["id"]]["effective_voice_id"])
        finally:
            self._stop_broker(proc, tmp)

    def test_livekit_call_token_embeds_peer_voice_metadata(self) -> None:
        proc, base, tmp = self._start_broker(
            {
                "LIVEKIT_URL": "wss://demo.livekit.cloud",
                "LIVEKIT_API_KEY": "APIkeytest123",
                "LIVEKIT_API_SECRET": "supersecretkey1234567890abcdef",
                "PEERS_TTS_PROVIDER": "elevenlabs",
                "PEERS_TTS_API_KEY": "el_test_key",
            }
        )
        try:
            bot = self._req(base, "POST", "/api/peers", {"alias": "VoiceBot", "role": "peer", "summary": "Voice"})
            self._req(
                base,
                "PATCH",
                f"/api/peers/{bot['id']}",
                {"voice_id": "EXAVITQu4vr4xnSDxMaL", "voice_label": "Sarah · 부드러운 여성"},
            )
            call_tok = self._req(base, "POST", "/api/voice/call/token", {"peer_id": bot["id"], "language": "ko"})
            self.assertTrue(call_tok["ok"])
            self.assertEqual(call_tok["mode"], "livekit")
            self.assertTrue(call_tok["livekit_enabled"])
            self.assertEqual(call_tok["url"], "wss://demo.livekit.cloud")
            self.assertTrue(call_tok["room"].startswith(f"call-{bot['id']}-"))
            self.assertEqual(call_tok["voice_id"], "EXAVITQu4vr4xnSDxMaL")

            claims = _decode_jwt_payload(call_tok["token"])
            agents = claims["roomConfig"]["agents"]
            self.assertEqual(len(agents), 1)
            meta = json.loads(agents[0]["metadata"])
            self.assertEqual(meta["mode"], "call")
            self.assertEqual(meta["peer_id"], bot["id"])
            self.assertEqual(meta["voice_id"], "EXAVITQu4vr4xnSDxMaL")
            self.assertEqual(meta["voice_provider"], "elevenlabs")
            self.assertEqual(meta["chat_room_id"], f"direct:{bot['id']}")
        finally:
            self._stop_broker(proc, tmp)


class VoiceWorkerHelperTests(unittest.TestCase):
    def test_worker_syntax_and_speech_cleaning(self) -> None:
        src = WORKER_PATH.read_text(encoding="utf-8")
        compile(src, str(WORKER_PATH), "exec")
        # Extract pure helper behavior without requiring livekit package installed in test venv.
        ns: dict = {}
        # Verify clean_text_for_speech regex logic by executing only stdlib-safe helper definitions.
        import re

        m = re.search(r"def clean_text_for_speech\(.*?\n    return s\n", src, re.S)
        self.assertIsNotNone(m)
        exec("import re\n" + m.group(0), ns)
        clean = ns["clean_text_for_speech"]
        out = clean("완료했습니다!\n```python\nprint(1)\n```\n확인: https://example.com\n\n[선택지]\n- 옵션 1\n- 옵션 2")
        self.assertIn("완료했습니다!", out)
        self.assertIn("코드는 대화창을 확인해 주세요.", out)
        self.assertNotIn("print(1)", out)
        self.assertNotIn("https://example.com", out)
        self.assertNotIn("옵션 1", out)


if __name__ == "__main__":
    unittest.main()
