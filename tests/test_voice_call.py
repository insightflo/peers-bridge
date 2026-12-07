from __future__ import annotations

import base64
import importlib.util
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
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path
from typing import Any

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
            "PEERS_CALL_MODE",
            "PEERS_REALTIME_MODEL",
            "PEERS_REALTIME_VOICE",
            "PEERS_CALL_AUTO_SUMMARY",
            "PEERS_CALL_AUTO_TASK",
            "PEERS_CALL_FALSE_INTERRUPTION_TIMEOUT_SEC",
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
            self.assertEqual(call_tok["call_mode"], "pipeline")
            self.assertEqual(call_tok["realtime_model"], "openai/gpt-realtime-2.1")
            self.assertTrue(call_tok["call_auto_summary"])
            self.assertFalse(call_tok["call_auto_task"])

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

    def test_voice_config_call_mode_defaults_persistence_and_validation(self) -> None:
        proc, base, tmp = self._start_broker()
        try:
            cfg = self._req(base, "GET", "/api/voice/config")
            self.assertEqual(cfg["call_mode"], "pipeline")
            self.assertEqual(cfg["realtime_model"], "openai/gpt-realtime-2.1")
            self.assertEqual(cfg["realtime_voice"], "coral")
            self.assertTrue(cfg["call_auto_summary"])
            self.assertFalse(cfg["call_auto_task"])
            self.assertEqual(cfg["false_interruption_timeout"], 1.2)

            saved = self._req(
                base,
                "PUT",
                "/api/voice/config",
                {
                    "call_mode": "realtime",
                    "realtime_model": "openai/gpt-realtime-custom",
                    "realtime_voice": "sage",
                    "call_auto_summary": False,
                    "call_auto_task": True,
                    "false_interruption_timeout": 2.4,
                },
            )
            self.assertTrue(saved["ok"])
            self.assertEqual(saved["call_mode"], "realtime")
            self.assertEqual(saved["realtime_model"], "openai/gpt-realtime-custom")
            self.assertEqual(saved["realtime_voice"], "sage")
            self.assertFalse(saved["call_auto_summary"])
            self.assertTrue(saved["call_auto_task"])
            self.assertEqual(saved["false_interruption_timeout"], 2.4)

            reread = self._req(base, "GET", "/api/voice/config")
            self.assertEqual(reread["call_mode"], "realtime")
            self.assertEqual(reread["realtime_model"], "openai/gpt-realtime-custom")
            self.assertEqual(reread["realtime_voice"], "sage")
            self.assertFalse(reread["call_auto_summary"])
            self.assertTrue(reread["call_auto_task"])
            self.assertEqual(reread["false_interruption_timeout"], 2.4)

            req = urllib.request.Request(
                f"{base}/api/voice/config",
                data=json.dumps({"call_mode": "invalid-mode"}).encode("utf-8"),
                headers={"Authorization": f"Bearer {TOKEN}", "Content-Type": "application/json"},
                method="PUT",
            )
            with self.assertRaises(urllib.error.HTTPError) as raised:
                urllib.request.urlopen(req, timeout=5.0)
            self.assertEqual(raised.exception.code, 400)
        finally:
            self._stop_broker(proc, tmp)

    def test_livekit_call_token_embeds_call_mode_metadata_and_supports_override(self) -> None:
        proc, base, tmp = self._start_broker(
            {
                "LIVEKIT_URL": "wss://demo.livekit.cloud",
                "LIVEKIT_API_KEY": "APIkeytest123",
                "LIVEKIT_API_SECRET": "supersecretkey1234567890abcdef",
            }
        )
        try:
            bot = self._req(base, "POST", "/api/peers", {"alias": "RealtimeBot", "role": "peer", "summary": "Realtime"})
            self._req(
                base,
                "PUT",
                "/api/voice/config",
                {
                    "call_mode": "realtime",
                    "realtime_model": "openai/gpt-realtime-custom",
                    "realtime_voice": "ballad",
                    "call_auto_summary": False,
                    "call_auto_task": True,
                    "false_interruption_timeout": 2.8,
                },
            )

            call_tok = self._req(base, "POST", "/api/voice/call/token", {"peer_id": bot["id"], "language": "ko"})
            self.assertEqual(call_tok["mode"], "livekit")
            self.assertEqual(call_tok["call_mode"], "realtime")
            self.assertEqual(call_tok["realtime_model"], "openai/gpt-realtime-custom")
            self.assertFalse(call_tok["call_auto_summary"])
            self.assertTrue(call_tok["call_auto_task"])
            claims = _decode_jwt_payload(call_tok["token"])
            meta = json.loads(claims["roomConfig"]["agents"][0]["metadata"])
            self.assertEqual(meta["call_mode"], "realtime")
            self.assertEqual(meta["realtime_model"], "openai/gpt-realtime-custom")
            self.assertEqual(meta["realtime_voice"], "ballad")
            self.assertFalse(meta["call_auto_summary"])
            self.assertTrue(meta["call_auto_task"])
            self.assertEqual(meta["false_interruption_timeout"], 2.8)

            override_tok = self._req(
                base,
                "POST",
                "/api/voice/call/token",
                {"peer_id": bot["id"], "language": "ko", "call_mode": "pipeline"},
            )
            self.assertEqual(override_tok["call_mode"], "pipeline")
            override_meta = json.loads(_decode_jwt_payload(override_tok["token"])["roomConfig"]["agents"][0]["metadata"])
            self.assertEqual(override_meta["call_mode"], "pipeline")
            self.assertEqual(override_meta["realtime_model"], "openai/gpt-realtime-custom")
            self.assertEqual(override_meta["realtime_voice"], "ballad")
        finally:
            self._stop_broker(proc, tmp)

    def test_elevenlabs_pcm_tts_uses_streaming_endpoint(self) -> None:
        from http.server import BaseHTTPRequestHandler, HTTPServer
        import threading

        seen: list[str] = []
        pcm_payload = b"\x01\x02" * 480

        class _MockElevenLabs(BaseHTTPRequestHandler):
            def do_POST(self) -> None:
                seen.append(self.path)
                length = int(self.headers.get("Content-Length") or "0")
                if length:
                    self.rfile.read(length)
                self.send_response(200)
                self.send_header("Content-Type", "application/octet-stream")
                self.end_headers()
                self.wfile.write(pcm_payload[:480])
                self.wfile.flush()
                self.wfile.write(pcm_payload[480:])
                self.wfile.flush()

            def log_message(self, format: str, *args) -> None:
                return

        srv = HTTPServer(("127.0.0.1", 0), _MockElevenLabs)
        port = srv.server_address[1]
        t = threading.Thread(target=srv.serve_forever, daemon=True)
        t.start()
        proc, base, tmp = self._start_broker({})
        try:
            self._req(
                base,
                "PUT",
                "/api/voice/config",
                {
                    "tts_provider": "elevenlabs",
                    "tts_api_key": "el_stream_key",
                    "tts_base_url": f"http://127.0.0.1:{port}",
                },
            )
            req = urllib.request.Request(
                f"{base}/api/voice/tts",
                data=json.dumps({"text": "빠른 스트리밍 테스트입니다.", "format": "pcm", "stream": True}).encode("utf-8"),
                headers={"Authorization": f"Bearer {TOKEN}", "Content-Type": "application/json"},
                method="POST",
            )
            with urllib.request.urlopen(req, timeout=10) as resp:
                self.assertEqual(resp.status, 200)
                self.assertEqual(resp.headers.get("X-TTS-Streaming"), "1")
                self.assertEqual(resp.headers.get("X-PCM-Sample-Rate"), "24000")
                got = resp.read()
            self.assertEqual(got, pcm_payload)
            self.assertEqual(len(seen), 1)
            self.assertIn("/stream?", seen[0])
            self.assertIn("output_format=pcm_24000", seen[0])
            self.assertIn("optimize_streaming_latency=3", seen[0])
        finally:
            self._stop_broker(proc, tmp)
            srv.shutdown()
            srv.server_close()

    def test_elevenlabs_direct_stt_key_sharing_transcribe_and_voice_env_sync(self) -> None:
        seen: dict[str, Any] = {"body": b""}

        class MockElevenHandler(BaseHTTPRequestHandler):
            def do_GET(self) -> None:
                if self.path == "/v1/user":
                    seen["user_key"] = self.headers.get("xi-api-key")
                    payload = b'{"subscription":{"tier":"starter"}}'
                    self.send_response(200)
                    self.send_header("Content-Type", "application/json")
                    self.send_header("Content-Length", str(len(payload)))
                    self.end_headers()
                    self.wfile.write(payload)
                    return
                self.send_response(404)
                self.end_headers()

            def do_POST(self) -> None:
                length = int(self.headers.get("Content-Length") or "0")
                raw = self.rfile.read(length)
                if self.path == "/v1/speech-to-text":
                    seen["stt_key"] = self.headers.get("xi-api-key")
                    seen["body"] = raw
                    payload = json.dumps({"text": "일레븐랩스 음성인식 테스트 성공"}).encode("utf-8")
                    self.send_response(200)
                    self.send_header("Content-Type", "application/json")
                    self.send_header("Content-Length", str(len(payload)))
                    self.end_headers()
                    self.wfile.write(payload)
                    return
                self.send_response(404)
                self.end_headers()

            def log_message(self, fmt: str, *args: object) -> None:
                return

        srv = HTTPServer(("127.0.0.1", 0), MockElevenHandler)
        threading.Thread(target=srv.serve_forever, daemon=True).start()
        mock_base = f"http://127.0.0.1:{srv.server_port}"
        voice_env_dir = tempfile.TemporaryDirectory()
        voice_env_path = Path(voice_env_dir.name) / "voice.env"
        proc, base, tmp = self._start_broker({"CLAUDE_PEERS_VOICE_ENV_FILE": str(voice_env_path)})
        try:
            cfg = self._req(
                base,
                "PUT",
                "/api/voice/config",
                {
                    "provider": "elevenlabs",
                    "direct_model": "scribe_v2_realtime",
                    "direct_base_url": mock_base,
                    "tts_provider": "elevenlabs",
                    "tts_api_key": "sk_test_shared_eleven",
                    "tts_base_url": mock_base,
                    "language": "ko",
                    "model": "elevenlabs/scribe_v2_realtime",
                },
            )
            self.assertEqual(cfg["provider"], "elevenlabs")
            self.assertEqual(cfg["direct_provider"], "elevenlabs")
            self.assertTrue(cfg["direct_stt_enabled"])
            self.assertTrue(cfg["direct_api_key_set"])
            self.assertEqual(cfg["model"], "elevenlabs/scribe_v2_realtime")

            # voice.env has ELEVEN_API_KEY synced for livekit-stt-worker
            env_txt = voice_env_path.read_text(encoding="utf-8")
            self.assertIn("ELEVEN_API_KEY=sk_test_shared_eleven", env_txt)
            self.assertIn("LIVEKIT_STT_MODEL=elevenlabs/scribe_v2_realtime", env_txt)

            # Test Direct ElevenLabs STT connection (reuses ElevenLabs key)
            tres = self._req(base, "POST", "/api/voice/test", {"provider": "elevenlabs", "direct_base_url": mock_base})
            self.assertTrue(tres["ok"])
            self.assertEqual(seen.get("user_key"), "sk_test_shared_eleven")

            # Transcribe audio via POST /api/voice/transcribe -> routes to /v1/speech-to-text with model_id=scribe_v2
            req = urllib.request.Request(
                f"{base}/api/voice/transcribe?language=ko",
                data=b"\x00" * 256,
                method="POST",
                headers={
                    "Authorization": f"Bearer {TOKEN}",
                    "Content-Type": "audio/wav",
                },
            )
            with urllib.request.urlopen(req, timeout=8) as resp:
                tx = json.loads(resp.read().decode("utf-8"))
            self.assertTrue(tx["ok"])
            self.assertEqual(tx["provider"], "elevenlabs")
            self.assertEqual(tx["model"], "scribe_v2")
            self.assertEqual(tx["text"], "일레븐랩스 음성인식 테스트 성공")
            self.assertEqual(seen.get("stt_key"), "sk_test_shared_eleven")
            self.assertIn(b"scribe_v2", seen["body"])
            self.assertIn(b"language_code", seen["body"])
        finally:
            self._stop_broker(proc, tmp)
            voice_env_dir.cleanup()
            srv.shutdown()
            srv.server_close()

    def test_call_summary_system_note_preserves_queued_task_offline_status_and_skips_group_relay(self) -> None:
        proc, base, tmp = self._start_broker()
        try:
            # Create offline managed bot + sibling bot + human peer + bot_relay group room
            bot = self._req(base, "POST", "/api/peers", {"alias": "OfflineBot", "role": "peer"})
            bot_id = bot["id"]
            sib = self._req(base, "POST", "/api/peers", {"alias": "SiblingBot", "role": "peer"})
            sib_id = sib["id"]
            human = self._req(base, "POST", "/api/peers", {"alias": "CEO", "role": "human"})
            human_id = human["id"]
            room = self._req(
                base,
                "POST",
                "/api/rooms",
                {"name": "VoiceGrp", "members": [bot_id, sib_id], "bot_relay": True},
            )
            room_id = room.get("id") or room["room"]["id"]

            # Create a follow-up task with dispatch=False -> stays 'queued'
            created = self._req(
                base,
                "POST",
                "/create-task",
                {
                    "title": "Follow-up from call",
                    "description": "Verify summary does not auto-advance",
                    "assignees": [bot_id],
                    "room_id": room_id,
                    "dispatch": False,
                },
            )
            task_obj = created.get("task") or created
            task_id = task_obj["id"]
            self.assertEqual(task_obj["status"], "queued")

            # Post end-of-call summary with system_note=True (as worker.py does)
            sent = self._req(
                base,
                "POST",
                "/send-message",
                {
                    "from_id": bot_id,
                    "to_id": human_id,
                    "room_id": room_id,
                    "text": "통화 요약: 후속 작업 등록됨",
                    "system_note": True,
                },
            )
            self.assertTrue(sent["ok"])

            # 1) Follow-up task must stay 'queued' (NOT flipped to 'review')
            tasks = self._req(base, "GET", "/api/tasks")["tasks"]
            matched = [t for t in tasks if t["id"] == task_id]
            self.assertEqual(len(matched), 1)
            self.assertEqual(matched[0]["status"], "queued")

            # 2) Offline bot must remain 'offline' (NOT falsely revived to 'online')
            peers = {p["id"]: p for p in self._req(base, "GET", "/api/peers")["peers"]}
            self.assertEqual(peers[bot_id]["status"], "offline")

            # 3) Sibling bot in bot_relay group room must NOT receive a relayed wakeup message
            sib_msgs = self._req(base, "POST", "/poll-messages", {"id": sib_id})
            self.assertEqual(sib_msgs.get("messages", []), [])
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

    def test_worker_sentence_splitting_and_turn_end_helpers(self) -> None:
        import re

        src = WORKER_PATH.read_text(encoding="utf-8")
        ns: dict = {
            "CALL_INCOMPLETE_DEBOUNCE_SEC": 2.0,
            "CALL_FAST_TERMINAL_DEBOUNCE_SEC": 0.85,
            "CALL_UTTERANCE_DEBOUNCE_SEC": 1.35,
        }
        m_inc_re = re.search(r"_INCOMPLETE_UTTERANCE_RE = re\.compile\(.*?\n\)", src, re.S)
        m_term_re = re.search(r"_TERMINAL_UTTERANCE_RE = re\.compile\(.*?\n\)", src, re.S)
        m_inc = re.search(r"def _looks_like_incomplete_utterance\(.*?\n    return bool\(.*?\)\n", src, re.S)
        m_term = re.search(r"def _looks_like_complete_utterance\(.*?\n    return bool\(.*?\)\n", src, re.S)
        m_deb = re.search(r"def compute_utterance_debounce_sec\(.*?\n    return CALL_UTTERANCE_DEBOUNCE_SEC\n", src, re.S)
        m_split = re.search(r"def split_sentences_for_speech\(.*?\n    return chunks\n", src, re.S)
        for m in (m_inc_re, m_term_re, m_inc, m_term, m_deb, m_split):
            self.assertIsNotNone(m)
        exec(
            "import re\n"
            + "\n".join(m.group(0) for m in (m_inc_re, m_term_re, m_inc, m_term, m_deb, m_split)),
            ns,
        )

        complete = ns["_looks_like_complete_utterance"]
        incomplete = ns["_looks_like_incomplete_utterance"]
        debounce_for = ns["compute_utterance_debounce_sec"]

        # Clear sentence-final utterances use fast terminal debounce (0.85s)
        self.assertTrue(complete("오늘 날씨 알려줘"))
        self.assertTrue(complete("확인했습니다."))
        self.assertTrue(complete("How are you?"))
        self.assertEqual(debounce_for("오늘 날씨 알려줘"), 0.85)
        self.assertEqual(debounce_for("확인했습니다."), 0.85)

        # Mid-thought Korean/English continuation markers wait generously (2.0s)
        for unfinished in ("음 그러니까", "통화를 하다보면 말야", "그렇게 했는데", "배포하고", "wait and"):
            self.assertTrue(incomplete(unfinished), f"expected incomplete: {unfinished}")
            self.assertFalse(complete(unfinished), f"should not be terminal: {unfinished}")
            self.assertEqual(debounce_for(unfinished), 2.0)

        # Neutral clauses wait standard debounce (1.35s), not premature 0.22s
        self.assertFalse(complete("그게요"))
        self.assertEqual(debounce_for("어제 배포한 버전"), 1.35)

        split_fn = ns["split_sentences_for_speech"]
        long_reply = (
            "네, 바로 확인했습니다. "
            "첫 번째 서버 상태는 정상이고 응답 시간도 40밀리초로 아주 빠릅니다. "
            "두 번째로 요청하신 배포 파이프라인도 모두 통과되어 최신 버전으로 반영 완료되었습니다. "
            "추가로 확인하실 부분이 있으면 언제든 말씀해 주세요."
        )
        chunks = split_fn(long_reply)
        self.assertGreaterEqual(len(chunks), 2)
        self.assertLessEqual(len(chunks[0]), 110)
        self.assertEqual(" ".join(chunks), long_reply)
        self.assertIn('PEERS_CALL_DEBOUNCE_SEC", "1.35"', src)
        self.assertIn('PEERS_CALL_FAST_DEBOUNCE_SEC", "0.85"', src)
        self.assertIn('PEERS_CALL_INCOMPLETE_DEBOUNCE_SEC", "2.0"', src)
        self.assertIn('PEERS_CALL_ENDPOINTING_MS", "700"', src)
        self.assertIn('ctype == "set_mode"', src)
        self.assertIn('ctype == "ptt_start"', src)
        self.assertIn('ctype in ("ptt_commit", "flush")', src)
        self.assertIn('ctype == "ptt_cancel"', src)
        self.assertIn("clear_queue", src)

    def test_worker_elevenlabs_realtime_stt_helpers(self) -> None:
        import re

        src = WORKER_PATH.read_text(encoding="utf-8")
        ns: dict[str, Any] = {}
        m_is = re.search(r"def _is_elevenlabs_stt_model\(.*?\n    return .*?\n", src, re.S)
        m_norm = re.search(r"def _normalize_elevenlabs_realtime_model\(.*?\n    return raw\n", src, re.S)
        self.assertIsNotNone(m_is)
        self.assertIsNotNone(m_norm)
        exec(m_is.group(0) + "\n" + m_norm.group(0), ns)
        self.assertTrue(ns["_is_elevenlabs_stt_model"]("elevenlabs/scribe_v2_realtime"))
        self.assertTrue(ns["_is_elevenlabs_stt_model"]("scribe_v2"))
        self.assertFalse(ns["_is_elevenlabs_stt_model"]("deepgram/nova-3"))
        self.assertEqual(ns["_normalize_elevenlabs_realtime_model"]("elevenlabs/scribe_v2"), "scribe_v2_realtime")
        self.assertEqual(ns["_normalize_elevenlabs_realtime_model"]("elevenlabs/scribe_v2_realtime"), "scribe_v2_realtime")
        self.assertEqual(ns["_normalize_elevenlabs_realtime_model"]("elevenlabs/scribe_v3_live"), "scribe_v3_live")
        self.assertIn('"commit_strategy": "vad"', src)
        self.assertIn("ELEVEN_API_KEY", src)


if __name__ == "__main__":
    unittest.main()
