#!/usr/bin/env python3
"""peers-bridge LiveKit Voice Worker (Real-Time STT Dictation + Full-Duplex Bot Voice Calls).

Supports two room modes dispatched by peers-bridge hub via `roomConfig.agents` metadata:

1. `mode="stt"` (default, dispatched by `POST /api/voice/token`):
   - Subscribes to the user's microphone audio track, streams PCM frames through
     LiveKit Inference (`inference.STT(model="deepgram/nova-3", language="ko")`),
     and publishes interim/final transcripts over data channel `topic="stt.transcript"`.

2. `mode="call"` (dispatched by `POST /api/voice/call/token`):
   - Full-duplex real-time voice call between the human operator and ANY connected bot
     on peers-bridge (OpenBot, Herdr CLI, Claude Code, Grok, Muse, Pickle, Hermes).
   - Streams user speech via LiveKit WebRTC + Deepgram Nova-3 STT, automatically posts
     finalized utterances to the bot's 1:1 chat room on the hub (preserving chat history
     & bot memory), listens for the bot's reply over hub SSE (`/api/stream`), synthesizes
     raw 24 kHz 16-bit PCM using that bot's configured ElevenLabs/Cloud voice via the hub's
     `POST /api/voice/tts` (`format="pcm"`), and streams audio frames back on a WebRTC
     `bot-voice` audio track with instant (~20 ms) barge-in interruption!
"""

from __future__ import annotations

import asyncio
import json
import logging
import os
import re
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
from typing import Any

from livekit import rtc
from livekit.agents import AutoSubscribe, JobContext, WorkerOptions, cli, inference, stt

logging.basicConfig(
    level=os.environ.get("LOG_LEVEL", "INFO"),
    format="%(asctime)s [%(levelname)s] %(name)s: %(message)s",
)
logger = logging.getLogger("peers-voice-worker")

DEFAULT_MODEL = os.environ.get("LIVEKIT_STT_MODEL", "deepgram/nova-3").strip() or "deepgram/nova-3"
DEFAULT_LANGUAGE = os.environ.get("LIVEKIT_STT_LANGUAGE", "ko").strip() or "ko"
AGENT_NAME = os.environ.get("LIVEKIT_STT_AGENT_NAME", "peers-stt").strip() or "peers-stt"
STT_DATA_TOPIC = "stt.transcript"
CALL_EVENT_TOPIC = "call.event"
CALL_CONTROL_TOPIC = "call.control"
TTS_SAMPLE_RATE = 24000
TTS_CHANNELS = 1
TTS_FRAME_SAMPLES = 480  # 20 ms at 24 kHz
TTS_FRAME_BYTES = TTS_FRAME_SAMPLES * 2  # int16 mono
CALL_UTTERANCE_DEBOUNCE_SEC = float(os.environ.get("PEERS_CALL_DEBOUNCE_SEC", "1.35") or "1.35")
CALL_FAST_TERMINAL_DEBOUNCE_SEC = float(os.environ.get("PEERS_CALL_FAST_DEBOUNCE_SEC", "0.85") or "0.85")
CALL_INCOMPLETE_DEBOUNCE_SEC = float(os.environ.get("PEERS_CALL_INCOMPLETE_DEBOUNCE_SEC", "2.0") or "2.0")
CALL_PTT_COMMIT_GRACE_SEC = float(os.environ.get("PEERS_CALL_PTT_COMMIT_GRACE_SEC", "0.28") or "0.28")
CALL_FILLER_DELAY_SEC = float(os.environ.get("PEERS_CALL_FILLER_DELAY_SEC", "2.2") or "2.2")
CALL_STT_ENDPOINTING_MS = int(os.environ.get("PEERS_CALL_ENDPOINTING_MS", "700") or "700")

_KO_FILLERS = ("네, 잠시만요.", "확인해 볼게요.")
_EN_FILLERS = ("Sure, one moment.", "Let me check.")
_INCOMPLETE_UTTERANCE_RE = re.compile(
    r"(?:,|…|\.\.\.|"
    r"(?:는데|은데|ㄴ데|거든|거든요|니까|니까는|하고|해서|에서|이면|라면|되면|말야|말이야|있잖아|있잖아요|"
    r"그리고|근데|그런데|그래서|그러면|그니까|그러니까|약간|일단|음|어|그|저|뭐랄까|아니|잠깐|잠시만)|"
    r"\b(?:and|or|but|so|because|if|when|while|then|also|like|um|uh|well))\s*$",
    re.IGNORECASE,
)
_TERMINAL_UTTERANCE_RE = re.compile(
    r"(?:[.!?。！？]|"
    r"(?:습니까|을까|을까요|나요|세요|주세요|해줘|해줘요|알려줘|알려줘요|보여줘|확인해줘|"
    r"할게요|볼게요|습니다|입니다|겠어요|했어요|됐어요|맞아|맞아요|좋아|좋아요|"
    r"고마워|고마워요|감사합니다|오케이|알았어|알겠어|알겠어요))\s*$"
)


def _looks_like_incomplete_utterance(text: str) -> bool:
    s = (text or "").strip()
    if not s:
        return False
    return bool(_INCOMPLETE_UTTERANCE_RE.search(s))


def _looks_like_complete_utterance(text: str) -> bool:
    s = (text or "").strip()
    if len(s) < 2:
        return False
    if _looks_like_incomplete_utterance(s):
        return False
    return bool(_TERMINAL_UTTERANCE_RE.search(s))


def compute_utterance_debounce_sec(text: str) -> float:
    """Choose turn-end wait time so multi-clause speech is not cut off prematurely."""
    if _looks_like_incomplete_utterance(text):
        return CALL_INCOMPLETE_DEBOUNCE_SEC
    if _looks_like_complete_utterance(text):
        return CALL_FAST_TERMINAL_DEBOUNCE_SEC
    return CALL_UTTERANCE_DEBOUNCE_SEC


def split_sentences_for_speech(
    text: str,
    *,
    first_max: int = 110,
    chunk_max: int = 220,
) -> list[str]:
    """Split cleaned text into low-latency speech chunks.

    Keeps the very first chunk short (<= first_max) so streaming TTS starts
    audible playback as quickly as possible, then groups remaining sentences
    into smooth ~chunk_max segments.
    """
    clean = re.sub(r"\s+", " ", str(text or "")).strip()
    if not clean:
        return []
    if len(clean) <= first_max:
        return [clean]

    raw_parts = [p.strip() for p in re.split(r"(?<=[.!?。！？])\s+", clean) if p.strip()]
    # Sub-split any overly long sentence on commas/clauses so first audio still starts fast.
    units: list[str] = []
    for part in raw_parts:
        limit = first_max if not units else chunk_max
        if len(part) <= limit:
            units.append(part)
            continue
        sub_parts = [sp.strip() for sp in re.split(r"(?<=[,;·:])\s+", part) if sp.strip()]
        buf = ""
        for sp in sub_parts:
            cur_limit = first_max if not units and not buf else chunk_max
            if buf and len(buf) + 1 + len(sp) > cur_limit:
                units.append(buf)
                buf = sp
            else:
                buf = f"{buf} {sp}".strip() if buf else sp
        if buf:
            units.append(buf)

    chunks: list[str] = []
    cur = ""
    for unit in units:
        limit = first_max if not chunks else chunk_max
        if not cur:
            cur = unit
        elif len(cur) + 1 + len(unit) <= limit:
            cur = f"{cur} {unit}"
        else:
            chunks.append(cur)
            cur = unit
    if cur:
        chunks.append(cur)
    return chunks


def _resolve_elevenlabs_api_key() -> str:
    """Resolve ElevenLabs API key from process env or live-synced voice.env file."""
    for env_name in ("ELEVEN_API_KEY", "ELEVENLABS_API_KEY"):
        val = (os.environ.get(env_name) or "").strip()
        if val:
            return val
    env_file = (
        os.environ.get("CLAUDE_PEERS_VOICE_ENV_FILE")
        or "/var/lib/claude-peers/voice.env"
    ).strip()
    if env_file and os.path.isfile(env_file):
        try:
            with open(env_file, "r", encoding="utf-8") as fh:
                for raw_line in fh:
                    line = raw_line.strip()
                    if not line or line.startswith("#") or "=" not in line:
                        continue
                    k, v = line.split("=", 1)
                    k = k.strip()
                    v = v.strip().strip('"').strip("'")
                    if k in ("ELEVEN_API_KEY", "ELEVENLABS_API_KEY") and v:
                        return v
        except Exception as exc:
            logger.debug("Could not read voice env file %s: %s", env_file, exc)
    return ""


def _is_elevenlabs_stt_model(model: str) -> bool:
    m = (model or "").strip().lower()
    return m == "elevenlabs" or m.startswith("elevenlabs/") or m.startswith("scribe_")


def _normalize_elevenlabs_realtime_model(model: str) -> str:
    raw = (model or "").strip()
    if "/" in raw:
        raw = raw.split("/", 1)[1].strip()
    low = raw.lower()
    if low in ("", "elevenlabs", "scribe", "scribe_v1", "scribe_v2"):
        return "scribe_v2_realtime"
    return raw


def _create_stt_engine(model: str, language: str) -> stt.STT:
    """Create STT engine: ElevenLabs Scribe Realtime plugin or LiveKit Inference."""
    if _is_elevenlabs_stt_model(model):
        api_key = _resolve_elevenlabs_api_key()
        if not api_key:
            raise RuntimeError(
                "ElevenLabs STT requires ELEVEN_API_KEY (configure ElevenLabs API Key in Voice Settings)."
            )
        try:
            from livekit.plugins import elevenlabs as lk_elevenlabs
        except ImportError as exc:
            raise RuntimeError(
                "livekit-plugins-elevenlabs is not installed in the voice worker environment."
            ) from exc

        el_model = _normalize_elevenlabs_realtime_model(model)
        lang_clean = (language or "").strip()
        kwargs: dict[str, Any] = {
            "api_key": api_key,
            "model": el_model,
            "commit_strategy": "vad",
            "server_vad": {
                "vad_silence_threshold_secs": max(0.5, CALL_STT_ENDPOINTING_MS / 1000.0),
                "min_speech_duration_ms": 200,
            },
            "tag_audio_events": False,
        }
        if lang_clean and lang_clean.lower() not in ("multi", "auto"):
            kwargs["language_code"] = lang_clean
        else:
            kwargs["include_language_detection"] = True
        logger.info(
            "Using ElevenLabs Realtime STT (model=%s language=%s)",
            el_model,
            kwargs.get("language_code", "auto"),
        )
        return lk_elevenlabs.STT(**kwargs)

    if CALL_STT_ENDPOINTING_MS > 0 and "deepgram" in model.lower():
        try:
            return inference.STT(
                model=model,
                language=language,
                extra_kwargs={"endpointing": CALL_STT_ENDPOINTING_MS},
            )
        except TypeError:
            pass
    return inference.STT(model=model, language=language)


def _broker_config() -> tuple[str, str]:
    broker_url = (os.environ.get("CLAUDE_PEERS_BROKER_URL") or "").strip().rstrip("/")
    broker_auth = (
        os.environ.get("CLAUDE_PEERS_BROKER_AUTH")
        or os.environ.get("CLAUDE_PEERS_HUB_TOKEN")
        or ""
    ).strip()
    if broker_auth and " " not in broker_auth:
        broker_auth = f"Bearer {broker_auth}"
    return broker_url, broker_auth


def _parse_job_metadata(raw: str | None) -> dict[str, Any]:
    meta: dict[str, Any] = {
        "mode": "stt",
        "model": DEFAULT_MODEL,
        "language": DEFAULT_LANGUAGE,
        "peer_id": "",
        "peer_label": "",
        "human_id": "human",
        "chat_room_id": "",
        "voice_id": "",
        "voice_label": "",
        "voice_provider": "",
    }
    if not raw:
        return meta
    try:
        parsed = json.loads(raw)
        if not isinstance(parsed, dict):
            return meta
        for key in list(meta.keys()):
            val = parsed.get(key)
            if isinstance(val, str) and val.strip():
                meta[key] = val.strip()
    except Exception:
        logger.debug("Ignoring non-JSON job metadata")
    return meta


def clean_text_for_speech(text: str, max_chars: int = 1200) -> str:
    """Strip markdown/code/URLs so spoken bot replies sound natural on a phone call."""
    s = str(text or "")
    # Replace fenced code blocks with a brief spoken cue.
    s = re.sub(r"```[\s\S]*?```", " 코드는 대화창을 확인해 주세요. ", s)
    # Remove trailing [선택지] / [Choices] quick-reply menus.
    s = re.split(r"\n\s*\[(?:선택지|Choices)\]\s*\n", s, maxsplit=1)[0]
    # Convert markdown links [label](url) -> label.
    s = re.sub(r"\[([^\]]+)\]\((?:https?|file)://[^)]+\)", r"\1", s)
    # Drop raw URLs.
    s = re.sub(r"https?://\S+", "", s)
    # Strip markdown formatting tokens.
    s = re.sub(r"[`*_~#>|]+", " ", s)
    s = re.sub(r"\s+", " ", s).strip()
    if len(s) > max_chars:
        s = s[:max_chars].rsplit(" ", 1)[0].strip() + "… 자세한 내용은 대화창을 확인해 주세요."
    return s


async def _publish_json(room: rtc.Room, topic: str, payload: dict[str, Any]) -> None:
    try:
        encoded = json.dumps(payload, ensure_ascii=False).encode("utf-8")
        await room.local_participant.publish_data(
            payload=encoded,
            reliable=True,
            topic=topic,
        )
    except Exception as exc:
        logger.warning("Failed to publish data packet (topic=%s): %s", topic, exc)


def _hub_request_sync(
    method: str,
    path: str,
    body: dict[str, Any] | None = None,
    timeout: float = 20.0,
) -> tuple[bytes, dict[str, str]]:
    broker_url, broker_auth = _broker_config()
    if not broker_url:
        raise RuntimeError("CLAUDE_PEERS_BROKER_URL is not set on voice worker")
    headers = {"User-Agent": "peers-voice-worker/2.0"}
    if broker_auth:
        headers["Authorization"] = broker_auth
    data = None
    if body is not None:
        headers["Content-Type"] = "application/json"
        data = json.dumps(body, ensure_ascii=False).encode("utf-8")
    req = urllib.request.Request(f"{broker_url}{path}", data=data, headers=headers, method=method)
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        raw = resp.read()
        resp_headers = {k.lower(): v for k, v in resp.headers.items()}
        return raw, resp_headers


def _hub_get_latest_msg_id_sync(room_id: str) -> int:
    try:
        q = urllib.parse.urlencode({"room_id": room_id, "limit": "5"})
        raw, _ = _hub_request_sync("GET", f"/api/messages?{q}", None, timeout=6.0)
        data = json.loads(raw.decode("utf-8"))
        msgs = data.get("messages") if isinstance(data, dict) else []
        if isinstance(msgs, list) and msgs:
            return max(int(m.get("id") or 0) for m in msgs if isinstance(m, dict))
    except Exception as exc:
        logger.debug("Failed to read baseline msg id: %s", exc)
    return 0


def _hub_send_user_utterance_sync(human_id: str, peer_id: str, chat_room_id: str, text: str) -> dict[str, Any]:
    raw, _ = _hub_request_sync(
        "POST",
        "/send-message",
        {
            "from_id": human_id or "dashboard",
            "to_id": peer_id,
            "room_id": chat_room_id,
            "text": text,
        },
        timeout=8.0,
    )
    return json.loads(raw.decode("utf-8"))


def _hub_synthesize_pcm_sync(text: str, peer_id: str, voice_id: str, language: str) -> tuple[bytes, int]:
    body: dict[str, Any] = {
        "text": text,
        "format": "pcm",
        "stream": True,
        "language": language,
    }
    if peer_id:
        body["peer_id"] = peer_id
    if voice_id:
        body["voice"] = voice_id
    raw, hdrs = _hub_request_sync("POST", "/api/voice/tts", body, timeout=25.0)
    try:
        sample_rate = int(hdrs.get("x-pcm-sample-rate") or TTS_SAMPLE_RATE)
    except ValueError:
        sample_rate = TTS_SAMPLE_RATE
    return raw, sample_rate


async def _stream_hub_tts_to_audio_source(
    *,
    audio_source: rtc.AudioSource,
    text: str,
    peer_id: str,
    voice_id: str,
    language: str,
    cancel_event: asyncio.Event,
) -> bool:
    """Stream raw 24 kHz s16le PCM straight from `/api/voice/tts` into LiveKit AudioSource.

    Starts emitting 20 ms WebRTC audio frames the moment the first 960 bytes
    arrive from ElevenLabs/OpenAI via the hub (no waiting for full synthesis),
    and immediately closes the upstream socket on barge-in.
    """
    broker_url, broker_auth = _broker_config()
    if not broker_url:
        raise RuntimeError("CLAUDE_PEERS_BROKER_URL is not set on voice worker")
    body: dict[str, Any] = {
        "text": text,
        "format": "pcm",
        "stream": True,
        "language": language,
    }
    if peer_id:
        body["peer_id"] = peer_id
    if voice_id:
        body["voice"] = voice_id

    headers = {
        "User-Agent": "peers-voice-worker/2.1",
        "Content-Type": "application/json",
    }
    if broker_auth:
        headers["Authorization"] = broker_auth

    loop = asyncio.get_running_loop()
    frame_queue: asyncio.Queue[tuple[bytes, int] | Exception | None] = asyncio.Queue(maxsize=48)
    stop_flag = threading.Event()

    def _enqueue(item: tuple[bytes, int] | Exception | None) -> None:
        if stop_flag.is_set() and item is not None and not isinstance(item, Exception):
            return
        try:
            loop.call_soon_threadsafe(frame_queue.put_nowait, item)
        except Exception:
            pass

    def _producer() -> None:
        resp = None
        try:
            req = urllib.request.Request(
                f"{broker_url}/api/voice/tts",
                data=json.dumps(body, ensure_ascii=False).encode("utf-8"),
                headers=headers,
                method="POST",
            )
            resp = urllib.request.urlopen(req, timeout=25.0)
            hdrs = {k.lower(): v for k, v in resp.headers.items()}
            try:
                sr = int(hdrs.get("x-pcm-sample-rate") or TTS_SAMPLE_RATE)
            except ValueError:
                sr = TTS_SAMPLE_RATE
            samples_per_chunk = max(160, int(sr * 0.02))
            bytes_per_chunk = samples_per_chunk * 2
            buf = bytearray()
            while not stop_flag.is_set():
                chunk = resp.read(bytes_per_chunk * 2)
                if not chunk:
                    break
                buf.extend(chunk)
                while len(buf) >= bytes_per_chunk and not stop_flag.is_set():
                    frame_bytes = bytes(buf[:bytes_per_chunk])
                    del buf[:bytes_per_chunk]
                    # Apply light backpressure if queue is full.
                    while frame_queue.qsize() >= 40 and not stop_flag.is_set():
                        time.sleep(0.01)
                    if stop_flag.is_set():
                        break
                    _enqueue((frame_bytes, sr))
            if not stop_flag.is_set() and len(buf) >= 2:
                usable = len(buf) - (len(buf) % 2)
                tail = bytes(buf[:usable])
                if len(tail) < bytes_per_chunk:
                    tail = tail + b"\x00" * (bytes_per_chunk - len(tail))
                _enqueue((tail, sr))
        except Exception as exc:
            if not stop_flag.is_set():
                _enqueue(exc)
        finally:
            if resp is not None:
                try:
                    resp.close()
                except Exception:
                    pass
            _enqueue(None)

    prod_thread = threading.Thread(
        target=_producer,
        name=f"tts-stream-{peer_id}",
        daemon=True,
    )
    prod_thread.start()

    try:
        while True:
            if cancel_event.is_set():
                stop_flag.set()
                return False
            try:
                item = await asyncio.wait_for(frame_queue.get(), timeout=0.05)
            except asyncio.TimeoutError:
                continue
            if item is None:
                return not cancel_event.is_set()
            if isinstance(item, Exception):
                raise item
            frame_bytes, sr = item
            if cancel_event.is_set():
                stop_flag.set()
                return False
            samples_per_chunk = len(frame_bytes) // 2
            frame = rtc.AudioFrame(
                data=frame_bytes,
                sample_rate=sr,
                num_channels=TTS_CHANNELS,
                samples_per_channel=samples_per_chunk,
            )
            await audio_source.capture_frame(frame)
    finally:
        stop_flag.set()


def _stream_hub_replies_thread(
    *,
    peer_id: str,
    chat_room_id: str,
    baseline_id: int,
    loop: asyncio.AbstractEventLoop,
    reply_queue: asyncio.Queue[dict[str, Any]],
    stop_event: threading.Event,
) -> None:
    """Subscribe to hub SSE `/api/stream` and enqueue new replies from `peer_id`."""
    broker_url, broker_auth = _broker_config()
    if not broker_url:
        return
    last_seen_id = baseline_id
    headers = {"User-Agent": "peers-voice-worker/2.0", "Accept": "text/event-stream"}
    if broker_auth:
        headers["Authorization"] = broker_auth

    while not stop_event.is_set():
        try:
            req = urllib.request.Request(f"{broker_url}/api/stream", headers=headers, method="GET")
            with urllib.request.urlopen(req, timeout=65.0) as resp:
                event_name = ""
                data_lines: list[str] = []
                for raw_line in resp:
                    if stop_event.is_set():
                        return
                    line = raw_line.decode("utf-8", errors="replace").rstrip("\r\n")
                    if line == "":
                        if event_name == "message" and data_lines:
                            try:
                                msg = json.loads("\n".join(data_lines))
                            except Exception:
                                msg = None
                            if isinstance(msg, dict):
                                mid = int(msg.get("id") or 0)
                                m_from = str(msg.get("from_id") or "").strip()
                                m_room = str(msg.get("room_id") or "").strip()
                                room_matches = (
                                    (m_room == chat_room_id)
                                    or (not m_room and chat_room_id == f"direct:{peer_id}")
                                )
                                if mid > last_seen_id and m_from == peer_id and room_matches:
                                    last_seen_id = mid
                                    loop.call_soon_threadsafe(reply_queue.put_nowait, msg)
                        event_name = ""
                        data_lines = []
                    elif line.startswith("event:"):
                        event_name = line[6:].strip()
                    elif line.startswith("data:"):
                        data_lines.append(line[5:].strip())
        except Exception as exc:
            if not stop_event.is_set():
                logger.debug("Hub SSE stream reconnecting: %s", exc)
                stop_event.wait(1.5)


async def _play_pcm_to_audio_source(
    audio_source: rtc.AudioSource,
    pcm_bytes: bytes,
    sample_rate: int,
    cancel_event: asyncio.Event,
) -> bool:
    """Push 20 ms s16le mono PCM frames into LiveKit AudioSource; returns False if interrupted."""
    if not pcm_bytes:
        return True
    # Ensure 2-byte alignment for int16 PCM samples.
    usable_len = len(pcm_bytes) - (len(pcm_bytes) % 2)
    samples_per_chunk = max(160, int(sample_rate * 0.02))  # 20 ms
    bytes_per_chunk = samples_per_chunk * 2
    offset = 0
    while offset < usable_len:
        if cancel_event.is_set():
            return False
        chunk = pcm_bytes[offset : offset + bytes_per_chunk]
        offset += bytes_per_chunk
        if len(chunk) < bytes_per_chunk:
            chunk = chunk + b"\x00" * (bytes_per_chunk - len(chunk))
        frame = rtc.AudioFrame(
            data=chunk,
            sample_rate=sample_rate,
            num_channels=TTS_CHANNELS,
            samples_per_channel=samples_per_chunk,
        )
        await audio_source.capture_frame(frame)
    return not cancel_event.is_set()


# ---- Mode 1: Dictation STT (confirm-before-send, backwards-compatible) --------------------


async def _transcribe_audio_track_stt(
    room: rtc.Room,
    track: rtc.Track,
    stt_engine: inference.STT,
    model: str,
    language: str,
) -> None:
    audio_stream = rtc.AudioStream(track, sample_rate=16000, num_channels=1)
    stt_stream = stt_engine.stream()

    await _publish_json(
        room,
        STT_DATA_TOPIC,
        {"type": "ready", "model": model, "language": language},
    )

    async def _feed_audio() -> None:
        try:
            async for frame_event in audio_stream:
                stt_stream.push_frame(frame_event.frame)
        except asyncio.CancelledError:
            raise
        except Exception as exc:
            logger.warning("Audio stream ended with error: %s", exc)
        finally:
            stt_stream.end_input()

    async def _forward_transcripts() -> None:
        async for event in stt_stream:
            if not event.alternatives:
                continue
            text = (event.alternatives[0].text or "").strip()
            if not text:
                continue
            if event.type == stt.SpeechEventType.INTERIM_TRANSCRIPT:
                await _publish_json(
                    room,
                    STT_DATA_TOPIC,
                    {
                        "type": "interim",
                        "text": text,
                        "is_final": False,
                        "model": model,
                        "language": language,
                    },
                )
            elif event.type == stt.SpeechEventType.FINAL_TRANSCRIPT:
                await _publish_json(
                    room,
                    STT_DATA_TOPIC,
                    {
                        "type": "final",
                        "text": text,
                        "is_final": True,
                        "model": model,
                        "language": language,
                    },
                )

    feeder = asyncio.create_task(_feed_audio())
    forwarder = asyncio.create_task(_forward_transcripts())
    try:
        await asyncio.gather(feeder, forwarder)
    finally:
        for task in (feeder, forwarder):
            if not task.done():
                task.cancel()
        await stt_stream.aclose()
        await audio_stream.aclose()


# ---- Mode 2: Full-Duplex LiveKit Bot Voice Call -------------------------------------------


async def _run_voice_call(ctx: JobContext, meta: dict[str, Any]) -> None:
    model = meta["model"]
    language = meta["language"]
    peer_id = meta["peer_id"]
    peer_label = meta["peer_label"] or peer_id
    human_id = meta["human_id"] or "dashboard"
    chat_room_id = meta["chat_room_id"] or f"direct:{peer_id}"
    voice_id = meta["voice_id"]
    voice_label = meta["voice_label"]

    logger.info(
        "Joining CALL room=%s peer=%s(%s) voice=%s model=%s lang=%s",
        ctx.room.name,
        peer_label,
        peer_id,
        voice_label or voice_id or "auto",
        model,
        language,
    )

    await ctx.connect(auto_subscribe=AutoSubscribe.AUDIO_ONLY)

    # Publish outgoing bot-voice WebRTC audio track (24 kHz mono s16le).
    audio_source = rtc.AudioSource(sample_rate=TTS_SAMPLE_RATE, num_channels=TTS_CHANNELS)
    local_track = rtc.LocalAudioTrack.create_audio_track("bot-voice", audio_source)
    track_opts = rtc.TrackPublishOptions(source=rtc.TrackSource.SOURCE_MICROPHONE)
    await ctx.room.local_participant.publish_track(local_track, track_opts)

    stt_engine = _create_stt_engine(model, language)
    loop = asyncio.get_running_loop()
    reply_queue: asyncio.Queue[dict[str, Any]] = asyncio.Queue()
    sse_stop = threading.Event()
    done_event = asyncio.Event()
    cancel_speech = asyncio.Event()
    filler_cancel = asyncio.Event()
    is_speaking = False
    is_playing_filler = False
    ptt_mode = False
    turn_seq = 0
    filler_idx = 0
    filler_task: asyncio.Task[None] | None = None
    filler_cache: dict[str, tuple[bytes, int]] = {}
    stt_controllers: dict[str, dict[str, Any]] = {}

    baseline_id = await asyncio.to_thread(_hub_get_latest_msg_id_sync, chat_room_id)
    sse_thread = threading.Thread(
        target=_stream_hub_replies_thread,
        kwargs={
            "peer_id": peer_id,
            "chat_room_id": chat_room_id,
            "baseline_id": baseline_id,
            "loop": loop,
            "reply_queue": reply_queue,
            "stop_event": sse_stop,
        },
        name=f"call-sse-{peer_id}",
        daemon=True,
    )
    sse_thread.start()

    def _clear_audio_source_queue() -> None:
        clear_fn = getattr(audio_source, "clear_queue", None)
        if callable(clear_fn):
            try:
                clear_fn()
            except Exception:
                pass

    def _cancel_filler() -> None:
        nonlocal filler_task
        filler_cancel.set()
        if filler_task is not None and not filler_task.done():
            filler_task.cancel()
        filler_task = None

    async def _trigger_barge_in(reason: str = "speech") -> None:
        nonlocal is_speaking
        _cancel_filler()
        if is_speaking and not cancel_speech.is_set():
            cancel_speech.set()
            _clear_audio_source_queue()
            logger.info("Barge-in triggered (%s) in room=%s", reason, ctx.room.name)
            await _publish_json(ctx.room, CALL_EVENT_TOPIC, {"type": "barge_in", "reason": reason})
        elif is_playing_filler:
            _clear_audio_source_queue()

    async def _maybe_play_thinking_filler(expected_turn: int) -> None:
        nonlocal is_playing_filler, filler_idx
        if CALL_FILLER_DELAY_SEC <= 0:
            return
        try:
            await asyncio.sleep(CALL_FILLER_DELAY_SEC)
        except asyncio.CancelledError:
            return
        if (
            done_event.is_set()
            or filler_cancel.is_set()
            or turn_seq != expected_turn
            or is_speaking
            or not reply_queue.empty()
        ):
            return
        pool = _EN_FILLERS if language.lower().startswith("en") else _KO_FILLERS
        phrase = pool[filler_idx % len(pool)]
        filler_idx += 1
        try:
            cached = filler_cache.get(phrase)
            if cached is None:
                pcm_bytes, sr = await asyncio.to_thread(
                    _hub_synthesize_pcm_sync, phrase, peer_id, voice_id, language
                )
                cached = (pcm_bytes, sr)
                filler_cache[phrase] = cached
            if (
                done_event.is_set()
                or filler_cancel.is_set()
                or turn_seq != expected_turn
                or is_speaking
                or not reply_queue.empty()
            ):
                return
            is_playing_filler = True
            await _publish_json(ctx.room, CALL_EVENT_TOPIC, {"type": "bot_filler", "text": phrase})
            await _play_pcm_to_audio_source(audio_source, cached[0], cached[1], filler_cancel)
        except asyncio.CancelledError:
            return
        except Exception as exc:
            logger.debug("Thinking filler skipped: %s", exc)
        finally:
            is_playing_filler = False

    async def _dispatch_user_text(text: str) -> None:
        nonlocal turn_seq, filler_task
        clean_u = text.strip()
        if not clean_u:
            return
        await _trigger_barge_in("user_turn")
        turn_seq += 1
        cur_turn = turn_seq
        filler_cancel.clear()
        await _publish_json(ctx.room, CALL_EVENT_TOPIC, {"type": "user_sent", "text": clean_u})
        try:
            await asyncio.to_thread(_hub_send_user_utterance_sync, human_id, peer_id, chat_room_id, clean_u)
            await _publish_json(ctx.room, CALL_EVENT_TOPIC, {"type": "bot_thinking"})
            if CALL_FILLER_DELAY_SEC > 0:
                filler_task = asyncio.create_task(_maybe_play_thinking_filler(cur_turn))
        except Exception as exc:
            logger.warning("Failed to post call utterance to hub: %s", exc)
            await _publish_json(
                ctx.room,
                CALL_EVENT_TOPIC,
                {"type": "error", "message": f"메시지 전송 실패: {exc}"},
            )

    async def _speak_replies_loop() -> None:
        nonlocal is_speaking
        while not done_event.is_set():
            try:
                msg = await asyncio.wait_for(reply_queue.get(), timeout=1.0)
            except asyncio.TimeoutError:
                continue
            raw_text = str(msg.get("text") or "").strip()
            msg_id = msg.get("id")
            spoken = clean_text_for_speech(raw_text)
            if not spoken:
                continue
            # Stop any active thinking filler immediately as the real reply arrives.
            _cancel_filler()
            if is_playing_filler:
                _clear_audio_source_queue()
            cancel_speech.clear()
            is_speaking = True
            await _publish_json(
                ctx.room,
                CALL_EVENT_TOPIC,
                {
                    "type": "bot_speaking",
                    "text": raw_text[:1500],
                    "spoken_text": spoken,
                    "message_id": msg_id,
                    "voice_label": voice_label,
                },
            )
            try:
                segments = split_sentences_for_speech(spoken)
                for seg in segments:
                    if cancel_speech.is_set() or done_event.is_set():
                        break
                    ok = await _stream_hub_tts_to_audio_source(
                        audio_source=audio_source,
                        text=seg,
                        peer_id=peer_id,
                        voice_id=voice_id,
                        language=language,
                        cancel_event=cancel_speech,
                    )
                    if not ok:
                        break
            except Exception as exc:
                logger.warning("Call TTS synthesis failed: %s", exc)
                await _publish_json(
                    ctx.room,
                    CALL_EVENT_TOPIC,
                    {"type": "error", "message": f"음성 합성 오류: {exc}"},
                )
            finally:
                is_speaking = False
                if not done_event.is_set():
                    await _publish_json(ctx.room, CALL_EVENT_TOPIC, {"type": "bot_done"})

    active_stt_tasks: dict[str, asyncio.Task[None]] = {}

    async def _run_call_stt(track: rtc.Track, sid: str) -> None:
        audio_stream = rtc.AudioStream(track, sample_rate=16000, num_channels=1)
        stt_stream = stt_engine.stream()
        pending_parts: list[str] = []
        last_interim_text = ""
        user_actively_speaking = False
        flush_handle: asyncio.TimerHandle | None = None

        def _cancel_flush() -> None:
            nonlocal flush_handle
            if flush_handle is not None:
                flush_handle.cancel()
                flush_handle = None

        async def _flush_utterance(*, force: bool = False) -> bool:
            nonlocal last_interim_text
            _cancel_flush()
            if not force and (ptt_mode or user_actively_speaking):
                return False
            parts = list(pending_parts)
            if force and last_interim_text:
                tail = last_interim_text.strip()
                if tail and (not parts or not parts[-1].endswith(tail)):
                    parts.append(tail)
            pending_parts.clear()
            last_interim_text = ""
            utterance = " ".join(parts).strip()
            if utterance:
                await _dispatch_user_text(utterance)
                return True
            return False

        async def _clear_pending() -> None:
            nonlocal last_interim_text, user_actively_speaking
            _cancel_flush()
            pending_parts.clear()
            last_interim_text = ""
            user_actively_speaking = False
            await _publish_json(ctx.room, CALL_EVENT_TOPIC, {"type": "interim", "text": ""})

        def _schedule_flush(preview_text: str = "") -> None:
            nonlocal flush_handle
            _cancel_flush()
            if ptt_mode:
                return
            delay = compute_utterance_debounce_sec(preview_text)
            flush_handle = loop.call_later(
                delay,
                lambda: asyncio.create_task(_flush_utterance(force=False)),
            )

        stt_controllers[sid] = {
            "cancel_flush": _cancel_flush,
            "flush": _flush_utterance,
            "clear": _clear_pending,
            "schedule_if_pending": lambda: _schedule_flush(" ".join(pending_parts).strip()) if pending_parts else None,
        }

        async def _feed() -> None:
            try:
                async for frame_event in audio_stream:
                    stt_stream.push_frame(frame_event.frame)
            except asyncio.CancelledError:
                raise
            except Exception as exc:
                logger.warning("Call mic stream ended: %s", exc)
            finally:
                stt_stream.end_input()

        async def _consume() -> None:
            nonlocal last_interim_text, user_actively_speaking
            async for event in stt_stream:
                if event.type == stt.SpeechEventType.START_OF_SPEECH:
                    user_actively_speaking = True
                    _cancel_flush()
                    if is_speaking or is_playing_filler:
                        await _trigger_barge_in("start_of_speech")
                    continue
                if event.type == stt.SpeechEventType.END_OF_SPEECH:
                    user_actively_speaking = False
                    if not ptt_mode and pending_parts and flush_handle is None:
                        _schedule_flush(" ".join(pending_parts).strip())
                    continue
                if not event.alternatives:
                    continue
                text = (event.alternatives[0].text or "").strip()
                if not text:
                    continue
                if event.type == stt.SpeechEventType.INTERIM_TRANSCRIPT:
                    user_actively_speaking = True
                    last_interim_text = text
                    _cancel_flush()
                    if (is_speaking or is_playing_filler) and len(text) >= 2:
                        await _trigger_barge_in("interim_speech")
                    preview = " ".join([*pending_parts, text]).strip()
                    await _publish_json(
                        ctx.room,
                        CALL_EVENT_TOPIC,
                        {"type": "interim", "text": preview, "ptt": ptt_mode},
                    )
                elif event.type == stt.SpeechEventType.FINAL_TRANSCRIPT:
                    pending_parts.append(text)
                    last_interim_text = ""
                    user_actively_speaking = False
                    preview = " ".join(pending_parts).strip()
                    await _publish_json(
                        ctx.room,
                        CALL_EVENT_TOPIC,
                        {"type": "interim", "text": preview, "ptt": ptt_mode},
                    )
                    if not ptt_mode:
                        _schedule_flush(preview)

        feeder = asyncio.create_task(_feed())
        consumer = asyncio.create_task(_consume())
        try:
            await asyncio.gather(feeder, consumer)
        finally:
            stt_controllers.pop(sid, None)
            _cancel_flush()
            for t in (feeder, consumer):
                if not t.done():
                    t.cancel()
            await stt_stream.aclose()
            await audio_stream.aclose()

    async def _set_turn_mode(mode_name: str) -> None:
        nonlocal ptt_mode
        next_ptt = mode_name == "ptt"
        ptt_mode = next_ptt
        for ctrl in list(stt_controllers.values()):
            if next_ptt:
                ctrl["cancel_flush"]()
            else:
                ctrl["schedule_if_pending"]()
        logger.info("Call turn mode set to %s in room=%s", "ptt" if next_ptt else "auto", ctx.room.name)
        await _publish_json(
            ctx.room,
            CALL_EVENT_TOPIC,
            {"type": "mode_changed", "mode": "ptt" if next_ptt else "auto"},
        )

    async def _handle_ptt_start() -> None:
        nonlocal ptt_mode
        ptt_mode = True
        for ctrl in list(stt_controllers.values()):
            ctrl["cancel_flush"]()
        await _trigger_barge_in("ptt_start")

    async def _handle_ptt_commit() -> None:
        if CALL_PTT_COMMIT_GRACE_SEC > 0:
            await asyncio.sleep(CALL_PTT_COMMIT_GRACE_SEC)
        sent_any = False
        for ctrl in list(stt_controllers.values()):
            if await ctrl["flush"](force=True):
                sent_any = True
        if not sent_any:
            await _publish_json(ctx.room, CALL_EVENT_TOPIC, {"type": "ptt_empty"})

    async def _handle_ptt_cancel() -> None:
        for ctrl in list(stt_controllers.values()):
            await ctrl["clear"]()

    def _start_stt_for_track(track: rtc.Track) -> None:
        if track.kind != rtc.TrackKind.KIND_AUDIO:
            return
        sid = track.sid or f"track-{id(track)}"
        if sid in active_stt_tasks and not active_stt_tasks[sid].done():
            return
        active_stt_tasks[sid] = asyncio.create_task(_run_call_stt(track, sid))

    @ctx.room.on("track_subscribed")
    def _on_track_subscribed(
        track: rtc.Track,
        _publication: rtc.RemoteTrackPublication,
        _participant: rtc.RemoteParticipant,
    ) -> None:
        _start_stt_for_track(track)

    @ctx.room.on("track_unsubscribed")
    def _on_track_unsubscribed(
        track: rtc.Track,
        _publication: rtc.RemoteTrackPublication,
        _participant: rtc.RemoteParticipant,
    ) -> None:
        sid = track.sid or f"track-{id(track)}"
        task = active_stt_tasks.pop(sid, None)
        if task and not task.done():
            task.cancel()

    @ctx.room.on("data_received")
    def _on_data_received(packet: rtc.DataPacket) -> None:
        if getattr(packet, "topic", "") != CALL_CONTROL_TOPIC:
            return
        try:
            cmd = json.loads(packet.data.decode("utf-8"))
        except Exception:
            return
        if not isinstance(cmd, dict):
            return
        ctype = str(cmd.get("type") or "").strip().lower()
        if ctype == "interrupt":
            asyncio.create_task(_trigger_barge_in("manual"))
        elif ctype == "hangup":
            done_event.set()
        elif ctype == "set_mode":
            mode_val = str(cmd.get("mode") or "auto").strip().lower()
            asyncio.create_task(_set_turn_mode("ptt" if mode_val == "ptt" else "auto"))
        elif ctype == "ptt_start":
            asyncio.create_task(_handle_ptt_start())
        elif ctype in ("ptt_commit", "flush"):
            asyncio.create_task(_handle_ptt_commit())
        elif ctype == "ptt_cancel":
            asyncio.create_task(_handle_ptt_cancel())
        elif ctype == "send_text":
            txt = str(cmd.get("text") or "").strip()
            if txt:
                asyncio.create_task(_dispatch_user_text(txt))

    @ctx.room.on("disconnected")
    def _on_disconnected() -> None:
        done_event.set()

    @ctx.room.on("participant_disconnected")
    def _on_participant_disconnected(_participant: rtc.RemoteParticipant) -> None:
        if not ctx.room.remote_participants:
            done_event.set()

    for participant in ctx.room.remote_participants.values():
        for pub in participant.track_publications.values():
            if pub.track is not None:
                _start_stt_for_track(pub.track)

    await _publish_json(
        ctx.room,
        CALL_EVENT_TOPIC,
        {
            "type": "ready",
            "peer_id": peer_id,
            "peer_label": peer_label,
            "voice_id": voice_id,
            "voice_label": voice_label,
            "model": model,
            "language": language,
            "turn_mode": "ptt" if ptt_mode else "auto",
            "supports_ptt": True,
        },
    )

    speaker_task = asyncio.create_task(_speak_replies_loop())
    try:
        await done_event.wait()
    finally:
        sse_stop.set()
        _cancel_filler()
        cancel_speech.set()
        _clear_audio_source_queue()
        if not speaker_task.done():
            speaker_task.cancel()
        for task in active_stt_tasks.values():
            if not task.done():
                task.cancel()
        await stt_engine.aclose()


async def entrypoint(ctx: JobContext) -> None:
    meta = _parse_job_metadata(getattr(ctx.job, "metadata", None))
    if meta["mode"] == "call" and meta["peer_id"]:
        await _run_voice_call(ctx, meta)
        return

    model = meta["model"]
    language = meta["language"]
    logger.info("Joining STT room=%s model=%s language=%s", ctx.room.name, model, language)

    await ctx.connect(auto_subscribe=AutoSubscribe.AUDIO_ONLY)
    stt_engine = _create_stt_engine(model, language)
    active_tasks: dict[str, asyncio.Task[None]] = {}

    def _start_for_track(track: rtc.Track) -> None:
        if track.kind != rtc.TrackKind.KIND_AUDIO:
            return
        sid = track.sid or f"track-{id(track)}"
        if sid in active_tasks and not active_tasks[sid].done():
            return
        logger.info("Starting Nova-3 STT pipeline for track=%s", sid)
        active_tasks[sid] = asyncio.create_task(
            _transcribe_audio_track_stt(ctx.room, track, stt_engine, model, language)
        )

    @ctx.room.on("track_subscribed")
    def _on_track_subscribed(
        track: rtc.Track,
        publication: rtc.RemoteTrackPublication,
        participant: rtc.RemoteParticipant,
    ) -> None:
        _start_for_track(track)

    @ctx.room.on("track_unsubscribed")
    def _on_track_unsubscribed(
        track: rtc.Track,
        publication: rtc.RemoteTrackPublication,
        participant: rtc.RemoteParticipant,
    ) -> None:
        sid = track.sid or f"track-{id(track)}"
        task = active_tasks.pop(sid, None)
        if task and not task.done():
            task.cancel()

    for participant in ctx.room.remote_participants.values():
        for pub in participant.track_publications.values():
            if pub.track is not None:
                _start_for_track(pub.track)

    done_event = asyncio.Event()

    @ctx.room.on("disconnected")
    def _on_disconnected() -> None:
        done_event.set()

    @ctx.room.on("participant_disconnected")
    def _on_participant_disconnected(_participant: rtc.RemoteParticipant) -> None:
        if not ctx.room.remote_participants:
            done_event.set()

    await done_event.wait()
    for task in active_tasks.values():
        if not task.done():
            task.cancel()
    await stt_engine.aclose()


def _start_broker_heartbeat() -> None:
    broker_url, broker_auth = _broker_config()
    if not broker_url:
        return

    endpoint = f"{broker_url}/api/voice/worker-heartbeat"
    payload = json.dumps({"agent_name": AGENT_NAME}).encode("utf-8")

    def _loop() -> None:
        while True:
            try:
                headers = {
                    "Content-Type": "application/json",
                    "User-Agent": "peers-voice-worker/2.0",
                }
                if broker_auth:
                    headers["Authorization"] = broker_auth
                req = urllib.request.Request(endpoint, data=payload, headers=headers, method="POST")
                with urllib.request.urlopen(req, timeout=5):
                    pass
            except Exception as exc:
                logger.debug("Broker voice worker heartbeat failed: %s", exc)
            time.sleep(25)

    t = threading.Thread(target=_loop, name="peers-stt-heartbeat", daemon=True)
    t.start()


if __name__ == "__main__":
    _start_broker_heartbeat()
    cli.run_app(
        WorkerOptions(
            entrypoint_fnc=entrypoint,
            agent_name=AGENT_NAME,
        )
    )
