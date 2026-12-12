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
import inspect
import json
import math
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
# Cross-thread backpressure budget for streaming TTS: 96 frames x 20 ms = 1.92 s of
# buffered audio. Enforced with a real semaphore (never stale ``qsize()`` polling) so
# the async frame queue can stay unbounded and can never raise ``QueueFull``.
TTS_BACKPRESSURE_FRAMES = 96
CALL_UTTERANCE_DEBOUNCE_SEC = float(os.environ.get("PEERS_CALL_DEBOUNCE_SEC", "1.35") or "1.35")
CALL_FAST_TERMINAL_DEBOUNCE_SEC = float(os.environ.get("PEERS_CALL_FAST_DEBOUNCE_SEC", "0.85") or "0.85")
CALL_INCOMPLETE_DEBOUNCE_SEC = float(os.environ.get("PEERS_CALL_INCOMPLETE_DEBOUNCE_SEC", "2.0") or "2.0")
CALL_PTT_COMMIT_GRACE_SEC = float(os.environ.get("PEERS_CALL_PTT_COMMIT_GRACE_SEC", "0.28") or "0.28")
CALL_FILLER_DELAY_SEC = float(os.environ.get("PEERS_CALL_FILLER_DELAY_SEC", "2.2") or "2.2")
CALL_STT_ENDPOINTING_MS = int(os.environ.get("PEERS_CALL_ENDPOINTING_MS", "700") or "700")
CALL_FALSE_INTERRUPTION_TIMEOUT_SEC = float(os.environ.get("PEERS_CALL_FALSE_INTERRUPTION_TIMEOUT_SEC", "1.2") or "1.2")
CALL_RESUME_FALSE_INTERRUPTION = os.environ.get("PEERS_CALL_RESUME_FALSE_INTERRUPTION", "1").strip().lower() not in ("0", "false", "no", "off")
CALL_PREEMPTIVE_TTS = os.environ.get("PEERS_CALL_PREEMPTIVE_TTS", "1").strip().lower() not in ("0", "false", "no", "off")
VOICE_IDLE_PROCESSES = int(os.environ.get("PEERS_VOICE_IDLE_PROCESSES", "1") or "1")
VOICE_LOAD_THRESHOLD = float(os.environ.get("PEERS_VOICE_LOAD_THRESHOLD", "inf") or "inf")
DEFAULT_REALTIME_MODEL = os.environ.get("PEERS_REALTIME_MODEL", "openai/gpt-realtime-2.1").strip() or "openai/gpt-realtime-2.1"
DEFAULT_REALTIME_VOICE = os.environ.get("PEERS_REALTIME_VOICE", "coral").strip() or "coral"


def prewarm(proc: Any) -> None:
    """Load Silero VAD once per worker process, degrading gracefully when unavailable."""
    userdata = getattr(proc, "userdata", None)
    if not isinstance(userdata, dict):
        userdata = {}
        try:
            setattr(proc, "userdata", userdata)
        except Exception:
            pass
    try:
        from livekit.plugins import silero

        userdata["vad"] = silero.VAD.load(
            min_speech_duration=0.08,
            min_silence_duration=0.35,
            activation_threshold=0.5,
            sample_rate=16000,
        )
        logger.info("Silero VAD prewarmed for voice worker process")
    except ImportError as exc:
        userdata["vad"] = None
        logger.info("Silero VAD unavailable; continuing without local VAD prewarm: %s", exc)
    except Exception as exc:
        userdata["vad"] = None
        logger.debug("Silero VAD prewarm failed; continuing without local VAD: %s", exc)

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


def _metadata_bool(value: Any, default: bool) -> bool:
    if value is None:
        return default
    if isinstance(value, bool):
        return value
    if isinstance(value, (int, float)):
        return value != 0
    text = str(value).strip().lower()
    if text in ("1", "true", "yes", "on"):
        return True
    if text in ("0", "false", "no", "off"):
        return False
    return default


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
        "call_mode": "pipeline",
        "realtime_model": DEFAULT_REALTIME_MODEL,
        "realtime_voice": DEFAULT_REALTIME_VOICE,
        "call_auto_summary": True,
        "call_auto_task": False,
        "false_interruption_timeout": CALL_FALSE_INTERRUPTION_TIMEOUT_SEC,
    }
    if not raw:
        return meta
    try:
        parsed = json.loads(raw)
        if not isinstance(parsed, dict):
            return meta
        for key in (
            "mode",
            "model",
            "language",
            "peer_id",
            "peer_label",
            "human_id",
            "chat_room_id",
            "voice_id",
            "voice_label",
            "voice_provider",
        ):
            val = parsed.get(key)
            if isinstance(val, str) and val.strip():
                meta[key] = val.strip()

        meta["call_mode"] = (
            "realtime" if str(parsed.get("call_mode") or "").strip().lower() == "realtime" else "pipeline"
        )
        for key, default in (
            ("realtime_model", DEFAULT_REALTIME_MODEL),
            ("realtime_voice", DEFAULT_REALTIME_VOICE),
        ):
            val = parsed.get(key)
            text = str(val).strip() if val is not None else ""
            meta[key] = text or default

        meta["call_auto_summary"] = _metadata_bool(parsed.get("call_auto_summary"), True)
        meta["call_auto_task"] = _metadata_bool(parsed.get("call_auto_task"), False)

        try:
            timeout = float(parsed.get("false_interruption_timeout", CALL_FALSE_INTERRUPTION_TIMEOUT_SEC))
            if not math.isfinite(timeout):
                timeout = CALL_FALSE_INTERRUPTION_TIMEOUT_SEC
        except (TypeError, ValueError):
            timeout = CALL_FALSE_INTERRUPTION_TIMEOUT_SEC
        meta["false_interruption_timeout"] = max(0.3, min(5.0, timeout))
    except Exception:
        logger.debug("Ignoring non-JSON job metadata")
    return meta


# Short, unambiguous phrases that always mean "stop talking" for the human speaker.
# These are NEVER treated as self-echo, so real interruptions keep working while the
# false-interruption pause guard is armed.
EXPLICIT_INTERRUPT_KEYWORDS: tuple[str, ...] = (
    "잠깐",
    "잠깐만",
    "멈춰",
    "그만",
    "스톱",
    "아니",
    "아니요",
    "stop",
    "wait",
    "hold on",
    "cancel",
)
# Self-echo is only plausible this soon after HubBot's own voice left the speaker.
SELF_ECHO_WINDOW_SEC = 4.0


def _normalize_echo_text(text: str) -> str:
    """Lowercase and drop punctuation/whitespace so echo comparison is deterministic."""
    return re.sub(r"[^0-9a-z가-힣]+", "", str(text or "").lower())


def _interrupt_tokens(text: str) -> list[str]:
    cleaned = re.sub(r"[^0-9a-z가-힣 ]+", " ", str(text or "").lower())
    return [tok for tok in re.split(r"\s+", cleaned) if tok]


def _is_explicit_interrupt(text: str) -> bool:
    """True when the transcript is an explicit "stop talking" phrase (never self-echo)."""
    raw = str(text or "").strip().lower()
    if not raw:
        return False
    tokens = _interrupt_tokens(raw)
    joined = " ".join(tokens)
    for keyword in EXPLICIT_INTERRUPT_KEYWORDS:
        if " " in keyword:
            if keyword in joined:
                return True
            continue
        if any(tok == keyword or tok.startswith(keyword) for tok in tokens):
            return True
    return False


def _echo_overlap_ratio(heard: str, spoken: str) -> float:
    """Share of contiguous character pairs in ``heard`` that also occur in ``spoken``."""
    if len(heard) < 2 or not spoken:
        return 0.0
    bigrams = [heard[i : i + 2] for i in range(len(heard) - 1)]
    if not bigrams:
        return 0.0
    hits = sum(1 for gram in bigrams if gram in spoken)
    return hits / len(bigrams)


def is_probable_self_echo(
    heard_text: str,
    spoken_text: str,
    *,
    elapsed_since_speech_sec: float = 0.0,
) -> bool:
    """Detect speakerphone echo of HubBot's own voice inside an STT transcript.

    Without local Silero VAD on A1, ElevenLabs Scribe happily transcribes HubBot's
    own speaker output. Echo must never cancel speech or become a bogus user turn.
    Explicit interrupt keywords are always honoured, never classified as echo.
    """
    heard_raw = str(heard_text or "").strip()
    spoken_raw = str(spoken_text or "").strip()
    if not heard_raw or not spoken_raw:
        return False
    try:
        elapsed = float(elapsed_since_speech_sec)
    except (TypeError, ValueError):
        elapsed = 0.0
    if not math.isfinite(elapsed):
        elapsed = 0.0
    if elapsed > SELF_ECHO_WINDOW_SEC:
        return False
    if _is_explicit_interrupt(heard_raw):
        return False
    heard = _normalize_echo_text(heard_raw)
    spoken = _normalize_echo_text(spoken_raw)
    if len(heard) < 2 or not spoken:
        return False
    if heard in spoken:
        return True
    if len(heard) >= 4 and _echo_overlap_ratio(heard, spoken) >= 0.65:
        return True
    return False


def should_barge_in_on_interim(
    text: str,
    *,
    spoken_text: str = "",
    elapsed_since_speech_sec: float = 0.0,
    false_interruption_active: bool = False,
) -> bool:
    """Gate interim barge-in so 2-5 char noise/echo cannot kill a healthy reply.

    While the false-interruption pause guard is armed (or right after speech starts)
    only a clearly substantive transcript may confirm barge-in, which protects the
    1.20 s resume window. Explicit interrupt keywords always confirm immediately.
    """
    raw = str(text or "").strip()
    if not raw:
        return False
    try:
        elapsed = float(elapsed_since_speech_sec)
    except (TypeError, ValueError):
        elapsed = 0.0
    if not math.isfinite(elapsed):
        elapsed = 0.0
    if is_probable_self_echo(raw, spoken_text, elapsed_since_speech_sec=elapsed):
        return False
    if _is_explicit_interrupt(raw):
        return True
    letters = _normalize_echo_text(raw)
    words = _interrupt_tokens(raw)
    if false_interruption_active or elapsed < 0.6:
        if len(letters) >= 8:
            return True
        return len(words) >= 2 and len(letters) >= 6
    return len(letters) >= 6


def clean_text_for_speech(text: str, max_chars: int = 1200) -> str:
    """Strip cards/markdown/code/URLs so spoken bot replies sound natural on a phone call."""
    s = str(text or "")

    def _card_spoken_summary(block: str) -> str:
        """Extract a crisp 1-2 sentence spoken summary from a hubbot-card JSON body."""
        body = str(block or "").strip()
        body = re.sub(r"^```[a-zA-Z]*", "", body).strip()
        body = re.sub(r"```$", "", body).strip()
        data: object = None
        try:
            import json as _json

            data = _json.loads(body)
        except Exception:
            data = None
        if isinstance(data, dict):
            parts: list[str] = []
            for key in ("title", "headline", "callout", "summary", "text", "body", "message"):
                val = data.get(key)
                if not isinstance(val, str):
                    continue
                spoken_val = re.sub(r"\s+", " ", re.sub(r"[`*_~#>|]+", " ", val)).strip(" -—•·")
                if spoken_val and spoken_val not in parts:
                    parts.append(spoken_val)
            if parts:
                spoken = ". ".join(parts[:2])
                if not spoken.endswith((".", "!", "?", "요", "다")):
                    spoken = spoken + "."
                return spoken
            return ""
        if body.startswith(("{", "[")):
            # Unparseable JSON must never be read aloud as braces/keys.
            return ""
        return re.sub(r"\s+", " ", body).strip()

    card_summaries: list[str] = []

    def _record_card(match: re.Match[str]) -> str:
        summary = _card_spoken_summary(match.group(1))
        if summary:
            card_summaries.append(summary)
        return " "

    # 1) Nested card fence: ```\n```hubbot-card {...} ```\n```
    s = re.sub(
        r"```[ \t]*[a-zA-Z0-9_-]*[ \t]*\r?\n[ \t]*```[ \t]*hubbot-card\b(.*?)```[ \t]*\r?\n[ \t]*```",
        _record_card,
        s,
        flags=re.S,
    )
    # 2) Standard card fence: ```hubbot-card {...} ```
    s = re.sub(
        r"```[ \t]*(?:json[ \t]*)?hubbot-card\b(.*?)```",
        _record_card,
        s,
        flags=re.S,
    )
    # 3) Remove trailing [선택지] / [Choices] quick-reply menus (header line to end).
    s = re.split(r"(?m)^[ \t]*\[\s*(?:선택지|Choices)\s*\][^\n]*$", s, maxsplit=1)[0]
    s = re.split(r"\n\s*\[\s*(?:선택지|Choices)\s*\][^\n]*", s, maxsplit=1)[0]
    # Replace any remaining fenced code blocks with a brief spoken cue.
    s = re.sub(r"```[\s\S]*?```", " 코드는 대화창을 확인해 주세요. ", s)
    # Convert markdown links [label](url) -> label.
    s = re.sub(r"\[([^\]]+)\]\((?:https?|file)://[^)]+\)", r"\1", s)
    # Drop raw URLs.
    s = re.sub(r"https?://\S+", "", s)
    # If the message was card-only, speak the card summary instead of raw JSON.
    if card_summaries and not re.sub(r"[\s\W_]+", "", s):
        s = " ".join(card_summaries[:1])
    # Strip markdown formatting tokens and decorative emoji.
    s = re.sub(r"[`*_~#>|]+", " ", s)
    s = re.sub(r"(?m)^[ \t]*[-•·]\s+", " ", s)
    s = re.sub(
        "[\U0001F000-\U0001FAFF\u2190-\u21FF\u2300-\u27BF\u2B00-\u2BFF\uFE0F\u2022\u00B7]+",
        " ",
        s,
    )
    s = re.sub(r"\s+", " ", s).strip()
    if len(s) > max_chars:
        s = s[:max_chars].rsplit(" ", 1)[0].strip() + "… 자세한 내용은 대화창을 확인해 주세요."
    return s


def _normalize_tts_text(text: str, max_chars: int = 1200) -> str:
    """Canonical TTS sanitizer name used by the call pipeline helpers."""
    return clean_text_for_speech(text, max_chars=max_chars)


def _clean_text_for_tts(text: str, max_chars: int = 1200) -> str:
    """Alias kept for callers that speak bot replies (cards/choices/markdown safe)."""
    return clean_text_for_speech(text, max_chars=max_chars)


async def _publish_json(room: rtc.Room, topic: str, payload: dict[str, Any]) -> bool:
    try:
        encoded = json.dumps(payload, ensure_ascii=False).encode("utf-8")
        await room.local_participant.publish_data(
            payload=encoded,
            reliable=True,
            topic=topic,
        )
        return True
    except Exception as exc:
        logger.warning("Failed to publish data packet (topic=%s): %s", topic, exc)
        return False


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
            # Tag every hub message that originated from a live voice call so the
            # broker never has to rely on a stale global 30-minute timer.
            "voice_call": True,
        },
        timeout=8.0,
    )
    return json.loads(raw.decode("utf-8"))


class CallTranscriptTracker:
    """Small in-memory transcript accumulator used for end-of-call summaries."""

    def __init__(self) -> None:
        self.turns: list[dict[str, Any]] = []
        self._started_monotonic = time.monotonic()

    def add_turn(self, speaker: str, text: str) -> None:
        clean = str(text or "").strip()
        if not clean:
            return
        self.turns.append(
            {
                "speaker": str(speaker or "unknown").strip() or "unknown",
                "text": clean,
                "ts": time.time(),
            }
        )

    def duration_sec(self) -> float:
        return max(0.0, time.monotonic() - self._started_monotonic)


_CALL_FOLLOW_UP_RE = re.compile(
    r"(해줘|부탁|정리|확인|수정|만들어|보내|예약|등록|조사|배포|"
    r"\b(?:please|fix|create|update|send|check|schedule|deploy|summarize|follow up)\b)",
    re.IGNORECASE,
)


def _compact_excerpt(text: str, max_chars: int = 140) -> str:
    clean = re.sub(r"\s+", " ", str(text or "")).strip()
    if len(clean) <= max_chars:
        return clean
    return clean[: max_chars - 1].rsplit(" ", 1)[0].strip() + "…"


def summarize_call_transcript(
    turns: list[dict[str, Any]],
    peer_label: str,
    language: str = "ko",
    duration_sec: float = 0.0,
) -> dict[str, Any]:
    """Build a deterministic compact call summary and heuristic follow-up detection."""
    clean_turns = [t for t in turns if isinstance(t, dict) and str(t.get("text") or "").strip()]
    turn_count = len(clean_turns)
    is_en = str(language or "").lower().startswith("en")
    user_turns = [
        t
        for t in clean_turns
        if str(t.get("speaker") or "").strip().lower() in ("user", "human", "operator", "caller")
    ]
    bot_turns = [
        t
        for t in clean_turns
        if str(t.get("speaker") or "").strip().lower() in ("bot", "assistant", "peer", "agent")
    ]

    action_turn = None
    for turn in reversed(user_turns):
        if _CALL_FOLLOW_UP_RE.search(str(turn.get("text") or "")):
            action_turn = turn
            break
    follow_up_needed = action_turn is not None and turn_count >= 2
    follow_up_title = ""
    follow_up_description = ""
    if follow_up_needed and action_turn is not None:
        request_text = _compact_excerpt(str(action_turn.get("text") or ""), 90)
        follow_up_title = request_text
        if is_en:
            follow_up_description = (
                f"Requested during a voice call with {peer_label}: {request_text}"
            )
        else:
            follow_up_description = (
                f"{peer_label}와의 음성 통화 중 요청된 후속 작업: {request_text}"
            )

    if turn_count == 0:
        summary = (
            f"Voice call with {peer_label} ended with no transcribed speech."
            if is_en
            else f"{peer_label}와의 음성 통화가 종료되었지만 인식된 대화가 없습니다."
        )
    elif turn_count == 1:
        only = _compact_excerpt(str(clean_turns[0].get("text") or ""), 150)
        summary = (
            f"Voice call with {peer_label}: one transcribed turn — {only}"
            if is_en
            else f"{peer_label}와의 음성 통화: 인식된 발화 1건 — {only}"
        )
    else:
        first_user = _compact_excerpt(str(user_turns[0].get("text") or ""), 110) if user_turns else ""
        last_speaker = str(clean_turns[-1].get("speaker") or "unknown")
        last_text = _compact_excerpt(str(clean_turns[-1].get("text") or ""), 130)
        if is_en:
            pieces = [f"Voice call with {peer_label} ({turn_count} turns)."]
            if first_user:
                pieces.append(f"The user asked: {first_user}")
            if bot_turns:
                pieces.append(f"Latest response: {_compact_excerpt(str(bot_turns[-1].get('text') or ''), 130)}")
            else:
                pieces.append(f"Last turn ({last_speaker}): {last_text}")
            summary = " ".join(pieces)
        else:
            pieces = [f"{peer_label}와의 음성 통화 요약(발화 {turn_count}건)."]
            if first_user:
                pieces.append(f"사용자 요청: {first_user}")
            if bot_turns:
                pieces.append(f"마지막 봇 응답: {_compact_excerpt(str(bot_turns[-1].get('text') or ''), 130)}")
            else:
                pieces.append(f"마지막 발화({last_speaker}): {last_text}")
            summary = " ".join(pieces)

    return {
        "summary": summary,
        "follow_up_needed": follow_up_needed,
        "follow_up_title": follow_up_title,
        "follow_up_description": follow_up_description,
        "turn_count": turn_count,
        "duration_sec": max(0.0, float(duration_sec or 0.0)),
    }


def _hub_post_call_summary_sync(
    peer_id: str,
    human_id: str,
    chat_room_id: str,
    summary_text: str,
) -> dict[str, Any]:
    target_id = (human_id or "").strip()
    if not target_id or target_id == peer_id:
        target_id = "dashboard"
    raw, _ = _hub_request_sync(
        "POST",
        "/send-message",
        {
            "from_id": peer_id,
            "to_id": target_id,
            "room_id": chat_room_id,
            "text": summary_text,
            "system_note": True,
        },
        timeout=8.0,
    )
    return json.loads(raw.decode("utf-8"))


def _hub_create_followup_task_sync(
    human_id: str,
    peer_id: str,
    chat_room_id: str,
    title: str,
    description: str,
) -> dict[str, Any]:
    raw, _ = _hub_request_sync(
        "POST",
        "/create-task",
        {
            "title": title,
            "description": description,
            "assignees": [peer_id],
            "room_id": chat_room_id,
            "dispatch": False,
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
    # Unbounded on purpose: ``loop.call_soon_threadsafe(frame_queue.put_nowait, item)``
    # must NEVER raise ``asyncio.QueueFull`` for an audio frame, an exception, or the
    # ``None`` EOF sentinel. TTS synthesis bursts hundreds of frames before the event
    # loop drains the scheduled callbacks, so a bounded queue silently dropped every
    # frame past the limit and truncated playback after ~1 s.
    frame_queue: asyncio.Queue[tuple[bytes, int] | Exception | None] = asyncio.Queue()
    stop_flag = threading.Event()
    # True backpressure lives here: the producer thread must own a permit before it may
    # queue an audio frame, and the consumer releases the permit the moment the frame
    # leaves the queue. One permit == one 20 ms frame still in flight.
    backpressure = threading.Semaphore(TTS_BACKPRESSURE_FRAMES)

    def _enqueue(item: tuple[bytes, int] | Exception | None) -> None:
        if stop_flag.is_set() and item is not None and not isinstance(item, Exception):
            return
        try:
            loop.call_soon_threadsafe(frame_queue.put_nowait, item)
        except RuntimeError:
            # Event loop already closed -> nothing can consume; drop quietly.
            pass

    def _acquire_permit() -> bool:
        """Block (interruptibly) until one audio frame may be queued."""
        while not stop_flag.is_set():
            if backpressure.acquire(timeout=0.05):
                return True
        return False

    def _release_permit() -> None:
        # Releasing an unowned permit only raises the counter, which is harmless here:
        # the semaphore is per-utterance and the producer stops acquiring the moment
        # ``stop_flag`` is set.
        try:
            backpressure.release()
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
                    # Race-free cross-thread backpressure: own a permit first.
                    if not _acquire_permit():
                        break
                    _enqueue((frame_bytes, sr))
            if not stop_flag.is_set() and len(buf) >= 2:
                usable = len(buf) - (len(buf) % 2)
                tail = bytes(buf[:usable])
                if len(tail) < bytes_per_chunk:
                    tail = tail + b"\x00" * (bytes_per_chunk - len(tail))
                if _acquire_permit():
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
                # Wake a producer blocked in ``acquire()`` so it closes the HTTP body.
                _release_permit()
                return False
            try:
                item = await asyncio.wait_for(frame_queue.get(), timeout=0.05)
            except asyncio.TimeoutError:
                continue
            if item is None:
                # EOF sentinel is never gated by backpressure -> always delivered.
                return not cancel_event.is_set()
            if isinstance(item, Exception):
                raise item
            frame_bytes, sr = item
            # This frame owns exactly one permit; release it on every exit path
            # (normal capture, barge-in, or capture failure) so the producer unblocks.
            try:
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
                _release_permit()
    finally:
        stop_flag.set()
        _release_permit()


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
                                    # ``reply_queue`` is unbounded, so this can never raise
                                    # ``QueueFull``; guard anyway so a closed loop/idle bot
                                    # never kills the SSE reader thread.
                                    try:
                                        loop.call_soon_threadsafe(reply_queue.put_nowait, msg)
                                    except (RuntimeError, asyncio.QueueFull):
                                        logger.debug("Dropped hub reply for closed loop/queue")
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


class FalseInterruptionGuard:
    """Pause bot speech briefly on noise and resume it unless real speech confirms barge-in."""

    def __init__(
        self,
        timeout_sec: float,
        *,
        on_resume: Any = None,
        on_barge_in: Any = None,
    ) -> None:
        self.timeout_sec = max(0.0, float(timeout_sec or 0.0))
        self.on_resume = on_resume
        self.on_barge_in = on_barge_in
        self.paused_resume_state: dict[str, Any] | None = None
        self._timer_task: asyncio.Task[None] | None = None
        self._timer_token: object | None = None

    @property
    def active(self) -> bool:
        return self.paused_resume_state is not None

    async def _maybe_await(self, callback: Any, *args: Any) -> Any:
        if callback is None:
            return None
        result = callback(*args)
        if inspect.isawaitable(result):
            return await result
        return result

    def _cancel_timer(self) -> None:
        if self._timer_task is not None and not self._timer_task.done():
            self._timer_task.cancel()
        self._timer_task = None
        self._timer_token = None

    async def pause(
        self,
        *,
        segments: list[str],
        raw_text: str = "",
        message_id: Any = None,
    ) -> bool:
        remaining = [str(seg).strip() for seg in segments if str(seg).strip()]
        if not remaining:
            return False
        self._cancel_timer()
        token = object()
        self._timer_token = token
        self.paused_resume_state = {
            "segments": remaining,
            "raw_text": str(raw_text or ""),
            "message_id": message_id,
        }
        self._timer_task = asyncio.create_task(self._expire(token))
        return True

    async def confirm(self, reason: str) -> bool:
        was_active = self.active
        self._cancel_timer()
        self.paused_resume_state = None
        if was_active:
            try:
                await self._maybe_await(self.on_barge_in, reason)
            except Exception as exc:
                logger.debug("False-interruption barge-in callback failed: %s", exc)
        return was_active

    async def cancel(self) -> None:
        self._cancel_timer()
        self.paused_resume_state = None

    async def _expire(self, token: object) -> None:
        try:
            await asyncio.sleep(self.timeout_sec)
        except asyncio.CancelledError:
            return
        if token is not self._timer_token:
            return
        state = self.paused_resume_state
        self.paused_resume_state = None
        self._timer_task = None
        self._timer_token = None
        if not state:
            return
        try:
            await self._maybe_await(self.on_resume, state)
        except Exception as exc:
            logger.warning("Failed to resume after false interruption: %s", exc)


async def _finalize_call_summary(ctx: JobContext, meta: dict[str, Any], tracker: CallTranscriptTracker) -> None:
    """Publish/post an end-of-call summary without ever waking the bot after hangup."""
    try:
        if not meta.get("call_auto_summary", True) or len(tracker.turns) < 2:
            return
        language = str(meta.get("language") or DEFAULT_LANGUAGE)
        peer_label = str(meta.get("peer_label") or meta.get("peer_id") or "bot")
        peer_id = str(meta.get("peer_id") or "")
        human_id = str(meta.get("human_id") or "dashboard")
        chat_room_id = str(meta.get("chat_room_id") or (f"direct:{peer_id}" if peer_id else ""))
        duration = tracker.duration_sec()
        summary = summarize_call_transcript(
            tracker.turns,
            peer_label,
            language,
            duration,
        )
        summary_text = str(summary.get("summary") or "").strip()
        if not summary_text:
            return
        if summary.get("follow_up_needed") and summary.get("follow_up_title"):
            if language.lower().startswith("en"):
                summary_text += f"\nFollow-up: {summary['follow_up_title']}"
            else:
                summary_text += f"\n후속 작업: {summary['follow_up_title']}"

        created_task_id = ""
        if meta.get("call_auto_task") and summary.get("follow_up_needed") and chat_room_id and peer_id:
            try:
                task_res = await asyncio.to_thread(
                    _hub_create_followup_task_sync,
                    human_id,
                    peer_id,
                    chat_room_id,
                    str(summary.get("follow_up_title") or "Voice call follow-up"),
                    str(summary.get("follow_up_description") or summary_text),
                )
                if isinstance(task_res, dict):
                    task_obj = task_res.get("task") if isinstance(task_res.get("task"), dict) else task_res
                    created_task_id = str(task_obj.get("id") or task_obj.get("task_id") or "").strip()
            except Exception as exc:
                logger.warning("Failed to create voice call follow-up task: %s", exc)

        summary_event: dict[str, Any] = {
            "type": "call_summary",
            "summary": summary_text,
            "turn_count": summary.get("turn_count", 0),
            "duration_sec": summary.get("duration_sec", duration),
            "follow_up_needed": bool(summary.get("follow_up_needed")),
        }
        if created_task_id:
            summary_event["task_id"] = created_task_id
        try:
            await _publish_json(ctx.room, CALL_EVENT_TOPIC, summary_event)
        except Exception as exc:
            logger.debug("Call summary event publish skipped: %s", exc)

        if chat_room_id and peer_id:
            try:
                await asyncio.to_thread(
                    _hub_post_call_summary_sync,
                    peer_id,
                    human_id,
                    chat_room_id,
                    summary_text,
                )
            except Exception as exc:
                logger.warning("Failed to post voice call summary: %s", exc)
    except Exception as exc:
        logger.debug("Call summary finalization skipped: %s", exc)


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

    if not meta.get("_skip_connect"):
        await ctx.connect(auto_subscribe=AutoSubscribe.AUDIO_ONLY)

    realtime_fallback_reason = str(meta.get("_realtime_fallback_reason") or "").strip()
    if realtime_fallback_reason:
        await _publish_json(
            ctx.room,
            CALL_EVENT_TOPIC,
            {
                "type": "mode_info",
                "call_mode": "pipeline",
                "fallback_reason": realtime_fallback_reason[:180],
            },
        )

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
    tracker = CallTranscriptTracker()
    playback_state: dict[str, Any] = {
        "segments": [],
        "index": 0,
        "started_at": 0.0,
        "raw_text": "",
        "message_id": None,
        # Echo guard bookkeeping: what HubBot just said and when it said it.
        "last_bot_spoken_text": "",
        "last_bot_speech_ts": 0.0,
    }
    prefetch_state: dict[str, Any] = {"task": None, "index": None}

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

    def _cancel_prefetch() -> None:
        task = prefetch_state.get("task")
        prefetch_state["task"] = None
        prefetch_state["index"] = None
        if task is not None and not task.done():
            task.cancel()

    async def _resume_false_interruption(state: dict[str, Any]) -> None:
        if done_event.is_set():
            return
        segments = [str(seg).strip() for seg in state.get("segments") or [] if str(seg).strip()]
        if not segments:
            return
        await reply_queue.put(
            {
                "_resume": True,
                "segments": segments,
                "raw_text": state.get("raw_text") or "",
                "message_id": state.get("message_id"),
            }
        )
        await _publish_json(
            ctx.room,
            CALL_EVENT_TOPIC,
            {"type": "bot_resumed", "message_id": state.get("message_id")},
        )

    async def _emit_confirmed_barge_in(reason: str) -> None:
        await _publish_json(ctx.room, CALL_EVENT_TOPIC, {"type": "barge_in", "reason": reason})

    false_interruption_guard = FalseInterruptionGuard(
        float(meta.get("false_interruption_timeout") or CALL_FALSE_INTERRUPTION_TIMEOUT_SEC),
        on_resume=_resume_false_interruption,
        on_barge_in=_emit_confirmed_barge_in,
    )

    def _remaining_segments_for_pause() -> list[str]:
        segments = list(playback_state.get("segments") or [])
        try:
            index = int(playback_state.get("index") or 0)
        except (TypeError, ValueError):
            index = 0
        if index < 0 or index >= len(segments):
            return []
        current = str(segments[index] or "").strip()
        rest = [str(seg).strip() for seg in segments[index + 1 :] if str(seg).strip()]
        started_at = float(playback_state.get("started_at") or 0.0)
        elapsed = max(0.0, time.monotonic() - started_at) if started_at else 999.0
        estimated = max(0.9, min(8.0, len(current) * 0.075))
        if current and elapsed < min(1.25, estimated * 0.5):
            return [current, *rest]
        return rest

    def _bot_spoken_snapshot() -> tuple[str, float]:
        """Return (recent bot speech, seconds elapsed since it was last audible)."""
        segments = [str(seg).strip() for seg in playback_state.get("segments") or [] if str(seg).strip()]
        if is_speaking and segments:
            try:
                index = int(playback_state.get("index") or 0)
            except (TypeError, ValueError):
                index = 0
            index = max(0, min(index, len(segments) - 1))
            return " ".join(segments[index:]), 0.0
        last_text = str(playback_state.get("last_bot_spoken_text") or "").strip()
        if not last_text:
            return "", 999.0
        try:
            last_ts = float(playback_state.get("last_bot_speech_ts") or 0.0)
        except (TypeError, ValueError):
            last_ts = 0.0
        elapsed = max(0.0, time.monotonic() - last_ts) if last_ts else 999.0
        return last_text, elapsed

    async def _trigger_barge_in(reason: str = "speech") -> None:
        nonlocal is_speaking
        _cancel_filler()
        guard_was_active = false_interruption_guard.active
        already_cancelled = cancel_speech.is_set()
        if guard_was_active:
            await false_interruption_guard.confirm(reason)
        should_interrupt = is_speaking or guard_was_active
        if should_interrupt:
            cancel_speech.set()
            _clear_audio_source_queue()
            _cancel_prefetch()
            logger.info("Barge-in triggered (%s) in room=%s", reason, ctx.room.name)
            if not guard_was_active and not already_cancelled:
                await _publish_json(ctx.room, CALL_EVENT_TOPIC, {"type": "barge_in", "reason": reason})
        elif is_playing_filler:
            _clear_audio_source_queue()

    async def _pause_for_possible_false_interruption() -> None:
        nonlocal is_speaking
        if ptt_mode or not CALL_RESUME_FALSE_INTERRUPTION or not is_speaking:
            await _trigger_barge_in("start_of_speech")
            return
        if false_interruption_guard.active:
            return
        remaining = _remaining_segments_for_pause()
        if not remaining:
            await _trigger_barge_in("start_of_speech")
            return
        paused = await false_interruption_guard.pause(
            segments=remaining,
            raw_text=str(playback_state.get("raw_text") or ""),
            message_id=playback_state.get("message_id"),
        )
        if not paused:
            await _trigger_barge_in("start_of_speech")
            return
        _cancel_prefetch()
        cancel_speech.set()
        _clear_audio_source_queue()
        logger.info(
            "Paused bot speech for possible false interruption in room=%s (timeout=%.2fs)",
            ctx.room.name,
            false_interruption_guard.timeout_sec,
        )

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
        tracker.add_turn("user", clean_u)
        # Drain replies that arrived late for an earlier turn: speaking them now would
        # read a stale answer AFTER the user already moved on to a new question.
        stale = 0
        while True:
            try:
                reply_queue.get_nowait()
            except asyncio.QueueEmpty:
                break
            stale += 1
        if stale:
            logger.info("Dropped %d stale queued bot replies before new user turn", stale)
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
            is_resume = bool(msg.get("_resume"))
            raw_text = str(msg.get("raw_text") or msg.get("text") or "").strip()
            msg_id = msg.get("message_id", msg.get("id"))
            spoken = clean_text_for_speech(raw_text)
            if is_resume:
                segments = [str(seg).strip() for seg in msg.get("segments") or [] if str(seg).strip()]
                if not segments and spoken:
                    segments = split_sentences_for_speech(spoken)
            else:
                if false_interruption_guard.active:
                    await false_interruption_guard.cancel()
                if raw_text:
                    tracker.add_turn("bot", raw_text)
                segments = split_sentences_for_speech(spoken)
            if not segments:
                continue
            # Stop any active thinking filler immediately as the real reply arrives.
            _cancel_filler()
            if is_playing_filler:
                _clear_audio_source_queue()
            cancel_speech.clear()
            is_speaking = True
            playback_state.update(
                {
                    "segments": list(segments),
                    "index": 0,
                    "started_at": time.monotonic(),
                    "raw_text": raw_text,
                    "message_id": msg_id,
                    "last_bot_spoken_text": spoken,
                    "last_bot_speech_ts": time.monotonic(),
                }
            )
            await _publish_json(
                ctx.room,
                CALL_EVENT_TOPIC,
                {
                    "type": "bot_speaking",
                    "text": raw_text[:1500],
                    "spoken_text": spoken,
                    "message_id": msg_id,
                    "voice_label": voice_label,
                    "resumed": is_resume,
                },
            )
            try:
                for seg_index, seg in enumerate(segments):
                    if cancel_speech.is_set() or done_event.is_set():
                        break
                    playback_state["index"] = seg_index
                    playback_state["started_at"] = time.monotonic()
                    playback_state["last_bot_spoken_text"] = " ".join(segments[seg_index:])
                    playback_state["last_bot_speech_ts"] = time.monotonic()

                    pcm_data: tuple[bytes, int] | None = None
                    pending_prefetch = prefetch_state.get("task")
                    pending_index = prefetch_state.get("index")
                    if pending_prefetch is not None:
                        prefetch_state["task"] = None
                        prefetch_state["index"] = None
                        if pending_index == seg_index:
                            try:
                                pcm_data = await pending_prefetch
                            except asyncio.CancelledError:
                                if done_event.is_set():
                                    raise
                                pcm_data = None
                            except Exception as exc:
                                logger.debug("Prefetch TTS for segment %s failed: %s", seg_index, exc)
                                pcm_data = None
                        elif not pending_prefetch.done():
                            pending_prefetch.cancel()

                    if cancel_speech.is_set() or done_event.is_set():
                        break

                    if (
                        CALL_PREEMPTIVE_TTS
                        and seg_index + 1 < len(segments)
                        and prefetch_state.get("task") is None
                    ):
                        next_seg = segments[seg_index + 1]
                        prefetch_state["task"] = asyncio.create_task(
                            asyncio.to_thread(_hub_synthesize_pcm_sync, next_seg, peer_id, voice_id, language)
                        )
                        prefetch_state["index"] = seg_index + 1

                    if pcm_data and pcm_data[0]:
                        ok = await _play_pcm_to_audio_source(
                            audio_source,
                            pcm_data[0],
                            pcm_data[1],
                            cancel_speech,
                        )
                    else:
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
                _cancel_prefetch()
                logger.warning("Call TTS synthesis failed: %s", exc)
                await _publish_json(
                    ctx.room,
                    CALL_EVENT_TOPIC,
                    {"type": "error", "message": f"음성 합성 오류: {exc}"},
                )
            finally:
                _cancel_prefetch()
                playback_state.update(
                    {
                        "segments": [],
                        "index": 0,
                        "started_at": 0.0,
                        "raw_text": "",
                        "message_id": None,
                        "last_bot_spoken_text": spoken,
                        "last_bot_speech_ts": time.monotonic(),
                    }
                )
                is_speaking = False
                if not done_event.is_set() and not false_interruption_guard.active:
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
                    if is_speaking and not ptt_mode and CALL_RESUME_FALSE_INTERRUPTION:
                        await _pause_for_possible_false_interruption()
                    elif is_speaking or is_playing_filler:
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
                    spoken_snapshot, spoken_elapsed = _bot_spoken_snapshot()
                    if is_probable_self_echo(
                        text,
                        spoken_snapshot,
                        elapsed_since_speech_sec=spoken_elapsed,
                    ) and (is_speaking or is_playing_filler or spoken_elapsed <= 1.5):
                        # Speakerphone echo of HubBot's own voice: never cancel speech and
                        # never let the echo overwrite the genuine interim text.
                        logger.debug("Ignoring probable self-echo interim: %s", text)
                        continue
                    last_interim_text = text
                    _cancel_flush()
                    if (
                        is_speaking or is_playing_filler or false_interruption_guard.active
                    ) and should_barge_in_on_interim(
                        text,
                        spoken_text=spoken_snapshot,
                        elapsed_since_speech_sec=spoken_elapsed,
                        false_interruption_active=bool(false_interruption_guard.active),
                    ):
                        await _trigger_barge_in("interim_speech")
                    preview = " ".join([*pending_parts, text]).strip()
                    await _publish_json(
                        ctx.room,
                        CALL_EVENT_TOPIC,
                        {"type": "interim", "text": preview, "ptt": ptt_mode},
                    )
                elif event.type == stt.SpeechEventType.FINAL_TRANSCRIPT:
                    spoken_snapshot, spoken_elapsed = _bot_spoken_snapshot()
                    if is_probable_self_echo(
                        text,
                        spoken_snapshot,
                        elapsed_since_speech_sec=spoken_elapsed,
                    ) and (is_speaking or is_playing_filler or spoken_elapsed <= 1.5):
                        # Echo must not become a bogus user turn or confirm barge-in.
                        logger.info("Dropping probable self-echo transcript: %s", text)
                        continue
                    if is_speaking or is_playing_filler or false_interruption_guard.active:
                        await _trigger_barge_in("final_speech")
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
            "call_mode": "pipeline",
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
        try:
            await stt_engine.aclose()
        finally:
            await false_interruption_guard.cancel()
            await _finalize_call_summary(ctx, meta, tracker)


def build_realtime_proxy_instructions(peer_label: str, language: str) -> str:
    """Instructions for the low-latency realtime voice relay persona."""
    label = (peer_label or "the bot").strip() or "the bot"
    if str(language or "").lower().startswith("en"):
        return (
            f"You are a low-latency voice relay for {label} on peers-bridge. "
            "Speak briefly, naturally, and conversationally. For every real task, question, "
            "or request that needs the bot, call the ask_bot tool instead of improvising. "
            "Never fabricate tool results or claim the bot completed work before its reply arrives. "
            "When a bot reply is relayed to you, summarize or read it faithfully in spoken language."
        )
    return (
        f"당신은 peers-bridge의 {label} 봇을 이어 주는 저지연 음성 중계자입니다. "
        "짧고 자연스럽게 대화하세요. 실제 작업 요청이나 질문은 반드시 ask_bot 도구로 전달하고, "
        "도구 결과나 봇의 작업 완료를 지어내지 마세요. 봇의 실제 응답이 도착하면 빠짐없이 "
        "자연스럽고 간결하게 음성으로 전달하세요."
    )


def _optional_realtime_type_instance(cls: Any, **kwargs: Any) -> Any:
    try:
        return cls(**kwargs)
    except TypeError:
        try:
            return cls()
        except Exception:
            return None
    except Exception:
        return None


def _create_realtime_inference_model(realtime_cls: Any, model: str, voice: str) -> Any:
    kwargs: dict[str, Any] = {"model": model, "voice": voice}
    try:
        from openai.types.realtime import AudioTranscription, ServerVad
    except Exception:
        AudioTranscription = None
        ServerVad = None

    if ServerVad is not None:
        server_vad = _optional_realtime_type_instance(
            ServerVad,
            type="server_vad",
            threshold=0.5,
            prefix_padding_ms=180,
            silence_duration_ms=350,
        )
        if server_vad is not None:
            kwargs["turn_detection"] = server_vad
    if AudioTranscription is not None:
        transcription = _optional_realtime_type_instance(
            AudioTranscription,
            model="gpt-4o-mini-transcribe",
        )
        if transcription is not None:
            kwargs["input_audio_transcription"] = transcription

    try:
        return realtime_cls(**kwargs)
    except TypeError:
        # Some LiveKit/OpenAI versions do not accept the optional OpenAI type kwargs.
        # Retry only when those optional kwargs were actually present; otherwise a
        # constructor TypeError is a real initialization failure and must fall back.
        if len(kwargs) == 2:
            raise
        return realtime_cls(model=model, voice=voice)


async def _run_realtime_proxy_call(ctx: JobContext, meta: dict[str, Any]) -> None:
    """Run a low-latency realtime voice proxy with hard pipeline fallback."""
    peer_id = meta["peer_id"]
    peer_label = meta["peer_label"] or peer_id
    human_id = meta["human_id"] or "dashboard"
    chat_room_id = meta["chat_room_id"] or f"direct:{peer_id}"
    language = meta["language"]
    realtime_model_name = meta.get("realtime_model") or DEFAULT_REALTIME_MODEL
    realtime_voice = meta.get("realtime_voice") or DEFAULT_REALTIME_VOICE
    tracker = CallTranscriptTracker()
    connected = False

    try:
        try:
            from livekit.agents import Agent, AgentSession, function_tool
            from livekit.agents.inference.realtime import RealtimeModel
        except Exception as exc:
            raise RuntimeError(f"realtime voice dependencies unavailable: {exc}") from exc

        realtime_model = _create_realtime_inference_model(
            RealtimeModel,
            realtime_model_name,
            realtime_voice,
        )
        instructions = build_realtime_proxy_instructions(peer_label, language)
        is_en = str(language or "").lower().startswith("en")

        class RealtimeRelayAgent(Agent):
            def __init__(self) -> None:
                try:
                    super().__init__(instructions=instructions)
                except TypeError:
                    super().__init__()

            @function_tool
            async def ask_bot(self, request: str) -> str:
                clean_request = str(request or "").strip()
                if not clean_request:
                    return "Empty request." if is_en else "빈 요청입니다."
                tracker.add_turn("user", clean_request)
                try:
                    await asyncio.to_thread(
                        _hub_send_user_utterance_sync,
                        human_id,
                        peer_id,
                        chat_room_id,
                        clean_request,
                    )
                except Exception as exc:
                    await _publish_json(
                        ctx.room,
                        CALL_EVENT_TOPIC,
                        {"type": "error", "message": f"메시지 전송 실패: {exc}"},
                    )
                    return (
                        "I could not reach the bot just now."
                        if is_en
                        else "지금은 봇에 연결하지 못했습니다."
                    )
                await _publish_json(ctx.room, CALL_EVENT_TOPIC, {"type": "user_sent", "text": clean_request})
                await _publish_json(ctx.room, CALL_EVENT_TOPIC, {"type": "bot_thinking"})
                return (
                    "Sure, I passed that to the bot and it is thinking now."
                    if is_en
                    else "네, 봇에게 전달했고 지금 확인 중입니다."
                )

            @function_tool
            async def create_task(self, title: str, description: str = "") -> str:
                clean_title = str(title or "").strip()
                if not clean_title:
                    return "Task title is required." if is_en else "작업 제목이 필요합니다."
                try:
                    result = await asyncio.to_thread(
                        _hub_create_followup_task_sync,
                        human_id,
                        peer_id,
                        chat_room_id,
                        clean_title,
                        str(description or ""),
                    )
                    task_id = ""
                    if isinstance(result, dict):
                        task_obj = result.get("task") if isinstance(result.get("task"), dict) else result
                        task_id = str(task_obj.get("id") or task_obj.get("task_id") or "")
                    suffix = f" ID: {task_id}" if task_id else ""
                    return (
                        f"Created a task card without dispatching it.{suffix}"
                        if is_en
                        else f"작업 카드를 만들었고 자동 실행은 하지 않았습니다.{suffix}"
                    )
                except Exception as exc:
                    logger.debug("Realtime create_task tool failed: %s", exc)
                    return "Failed to create the task." if is_en else "작업 카드를 만들지 못했습니다."

            @function_tool
            async def check_bot_status(self) -> str:
                try:
                    raw, _ = await asyncio.to_thread(_hub_request_sync, "GET", "/list-peers", None, 6.0)
                    data = json.loads(raw.decode("utf-8"))
                    peers = data.get("peers") if isinstance(data, dict) else data
                    if not isinstance(peers, list):
                        peers = []
                    peer = None
                    for item in peers:
                        if not isinstance(item, dict):
                            continue
                        if str(item.get("id") or item.get("peer_id") or "") == peer_id:
                            peer = item
                            break
                    if peer is None:
                        return f"{peer_label} is not registered." if is_en else f"{peer_label} 봇이 등록되어 있지 않습니다."
                    online = bool(peer.get("online", peer.get("connected", False)))
                    activity = str(peer.get("activity") or peer.get("status") or "unknown")
                    if is_en:
                        return f"{peer_label} is {'online' if online else 'offline'}; activity: {activity}."
                    return f"{peer_label} 봇은 현재 {'온라인' if online else '오프라인'}입니다. 상태: {activity}."
                except Exception as exc:
                    logger.debug("Realtime status tool failed: %s", exc)
                    return "Status unavailable." if is_en else "상태를 확인할 수 없습니다."

        agent = RealtimeRelayAgent()
        try:
            session = AgentSession(llm=realtime_model)
        except TypeError:
            try:
                session = AgentSession(realtime_model)
            except TypeError:
                session = AgentSession()

        await ctx.connect(auto_subscribe=AutoSubscribe.AUDIO_ONLY)
        connected = True
        start_result = session.start(agent=agent, room=ctx.room)
        if inspect.isawaitable(start_result):
            await start_result
    except Exception as exc:
        logger.warning("Realtime voice proxy setup failed; falling back to pipeline: %s", exc)
        fallback_published = await _publish_json(
            ctx.room,
            CALL_EVENT_TOPIC,
            {
                "type": "mode_info",
                "call_mode": "pipeline",
                "fallback_reason": str(exc)[:180],
            },
        )
        fallback_meta = {**meta, "call_mode": "pipeline"}
        if connected:
            fallback_meta["_skip_connect"] = True
        if not fallback_published:
            fallback_meta["_realtime_fallback_reason"] = str(exc)[:180]
        await _run_voice_call(ctx, fallback_meta)
        return

    done_event = asyncio.Event()
    reply_queue: asyncio.Queue[dict[str, Any]] = asyncio.Queue()
    sse_stop = threading.Event()
    loop = asyncio.get_running_loop()

    @ctx.room.on("data_received")
    def _on_data_received(packet: rtc.DataPacket) -> None:
        if getattr(packet, "topic", "") != CALL_CONTROL_TOPIC:
            return
        try:
            cmd = json.loads(packet.data.decode("utf-8"))
        except Exception:
            return
        if isinstance(cmd, dict) and str(cmd.get("type") or "").strip().lower() == "hangup":
            done_event.set()

    @ctx.room.on("disconnected")
    def _on_disconnected() -> None:
        done_event.set()

    @ctx.room.on("participant_disconnected")
    def _on_participant_disconnected(_participant: rtc.RemoteParticipant) -> None:
        if not ctx.room.remote_participants:
            done_event.set()

    async def _relay_bot_replies() -> None:
        while not done_event.is_set():
            try:
                msg = await asyncio.wait_for(reply_queue.get(), timeout=1.0)
            except asyncio.TimeoutError:
                continue
            raw_text = str(msg.get("text") or "").strip()
            if not raw_text:
                continue
            tracker.add_turn("bot", raw_text)
            spoken = clean_text_for_speech(raw_text)
            msg_id = msg.get("id")
            await _publish_json(
                ctx.room,
                CALL_EVENT_TOPIC,
                {
                    "type": "bot_speaking",
                    "text": raw_text[:1500],
                    "spoken_text": spoken,
                    "message_id": msg_id,
                    "call_mode": "realtime",
                },
            )
            if is_en:
                relay_instructions = (
                    f"This is the real reply from {peer_label}. Speak it naturally and briefly, "
                    f"without inventing additional facts:\n{spoken or raw_text}"
                )
            else:
                relay_instructions = (
                    f"다음은 {peer_label} 봇의 실제 응답입니다. 추가 사실을 지어내지 말고 "
                    f"자연스럽고 간결하게 음성으로 전달하세요:\n{spoken or raw_text}"
                )
            try:
                generate = getattr(session, "generate_reply", None)
                if callable(generate):
                    generated = generate(instructions=relay_instructions)
                    if inspect.isawaitable(generated):
                        await generated
            except Exception as exc:
                logger.debug("Realtime reply generation failed: %s", exc)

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
        name=f"realtime-sse-{peer_id}",
        daemon=True,
    )
    sse_thread.start()
    relay_task = asyncio.create_task(_relay_bot_replies())

    await _publish_json(ctx.room, CALL_EVENT_TOPIC, {"type": "mode_info", "call_mode": "realtime"})
    await _publish_json(
        ctx.room,
        CALL_EVENT_TOPIC,
        {
            "type": "ready",
            "peer_id": peer_id,
            "peer_label": peer_label,
            "model": realtime_model_name,
            "realtime_model": realtime_model_name,
            "voice_id": realtime_voice,
            "language": language,
            "call_mode": "realtime",
            "supports_ptt": False,
        },
    )

    try:
        await done_event.wait()
    finally:
        sse_stop.set()
        if not relay_task.done():
            relay_task.cancel()
        closed = False
        for close_name in ("aclose", "close", "shutdown"):
            close_fn = getattr(session, close_name, None)
            if callable(close_fn):
                try:
                    close_result = close_fn()
                    if inspect.isawaitable(close_result):
                        await close_result
                except Exception as exc:
                    logger.debug("Realtime session close via %s failed: %s", close_name, exc)
                closed = True
                break
        if not closed:
            logger.debug("Realtime session object has no close method")
        await _finalize_call_summary(ctx, meta, tracker)

async def entrypoint(ctx: JobContext) -> None:
    meta = _parse_job_metadata(getattr(ctx.job, "metadata", None))
    if meta["mode"] == "call" and meta["peer_id"]:
        if meta.get("call_mode") == "realtime":
            await _run_realtime_proxy_call(ctx, meta)
        else:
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
            prewarm_fnc=prewarm,
            num_idle_processes=VOICE_IDLE_PROCESSES,
            load_threshold=VOICE_LOAD_THRESHOLD,
        )
    )
