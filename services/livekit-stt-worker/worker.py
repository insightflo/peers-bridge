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
CALL_UTTERANCE_DEBOUNCE_SEC = float(os.environ.get("PEERS_CALL_DEBOUNCE_SEC", "0.9") or "0.9")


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

    stt_engine = inference.STT(model=model, language=language)
    loop = asyncio.get_running_loop()
    reply_queue: asyncio.Queue[dict[str, Any]] = asyncio.Queue()
    sse_stop = threading.Event()
    done_event = asyncio.Event()
    cancel_speech = asyncio.Event()
    is_speaking = False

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

    async def _trigger_barge_in(reason: str = "speech") -> None:
        nonlocal is_speaking
        if is_speaking and not cancel_speech.is_set():
            cancel_speech.set()
            logger.info("Barge-in triggered (%s) in room=%s", reason, ctx.room.name)
            await _publish_json(ctx.room, CALL_EVENT_TOPIC, {"type": "barge_in", "reason": reason})

    async def _dispatch_user_text(text: str) -> None:
        clean_u = text.strip()
        if not clean_u:
            return
        await _trigger_barge_in("user_turn")
        await _publish_json(ctx.room, CALL_EVENT_TOPIC, {"type": "user_sent", "text": clean_u})
        try:
            await asyncio.to_thread(_hub_send_user_utterance_sync, human_id, peer_id, chat_room_id, clean_u)
            await _publish_json(ctx.room, CALL_EVENT_TOPIC, {"type": "bot_thinking"})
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
                pcm_bytes, sr = await asyncio.to_thread(
                    _hub_synthesize_pcm_sync, spoken, peer_id, voice_id, language
                )
                if not cancel_speech.is_set():
                    await _play_pcm_to_audio_source(audio_source, pcm_bytes, sr, cancel_speech)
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

    async def _run_call_stt(track: rtc.Track) -> None:
        audio_stream = rtc.AudioStream(track, sample_rate=16000, num_channels=1)
        stt_stream = stt_engine.stream()
        pending_parts: list[str] = []
        flush_handle: asyncio.TimerHandle | None = None

        async def _flush_utterance() -> None:
            nonlocal flush_handle
            flush_handle = None
            if not pending_parts:
                return
            utterance = " ".join(pending_parts).strip()
            pending_parts.clear()
            if utterance:
                await _dispatch_user_text(utterance)

        def _schedule_flush() -> None:
            nonlocal flush_handle
            if flush_handle is not None:
                flush_handle.cancel()
            flush_handle = loop.call_later(
                CALL_UTTERANCE_DEBOUNCE_SEC,
                lambda: asyncio.create_task(_flush_utterance()),
            )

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
            async for event in stt_stream:
                if event.type == stt.SpeechEventType.START_OF_SPEECH:
                    if is_speaking:
                        await _trigger_barge_in("start_of_speech")
                    continue
                if event.type == stt.SpeechEventType.END_OF_SPEECH:
                    if pending_parts:
                        if flush_handle is not None:
                            flush_handle.cancel()
                        await _flush_utterance()
                    continue
                if not event.alternatives:
                    continue
                text = (event.alternatives[0].text or "").strip()
                if not text:
                    continue
                if event.type == stt.SpeechEventType.INTERIM_TRANSCRIPT:
                    if is_speaking and len(text) >= 2:
                        await _trigger_barge_in("interim_speech")
                    preview = " ".join([*pending_parts, text]).strip()
                    await _publish_json(ctx.room, CALL_EVENT_TOPIC, {"type": "interim", "text": preview})
                elif event.type == stt.SpeechEventType.FINAL_TRANSCRIPT:
                    pending_parts.append(text)
                    preview = " ".join(pending_parts).strip()
                    await _publish_json(ctx.room, CALL_EVENT_TOPIC, {"type": "interim", "text": preview})
                    _schedule_flush()

        feeder = asyncio.create_task(_feed())
        consumer = asyncio.create_task(_consume())
        try:
            await asyncio.gather(feeder, consumer)
        finally:
            if flush_handle is not None:
                flush_handle.cancel()
            for t in (feeder, consumer):
                if not t.done():
                    t.cancel()
            await stt_stream.aclose()
            await audio_stream.aclose()

    def _start_stt_for_track(track: rtc.Track) -> None:
        if track.kind != rtc.TrackKind.KIND_AUDIO:
            return
        sid = track.sid or f"track-{id(track)}"
        if sid in active_stt_tasks and not active_stt_tasks[sid].done():
            return
        active_stt_tasks[sid] = asyncio.create_task(_run_call_stt(track))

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
        },
    )

    speaker_task = asyncio.create_task(_speak_replies_loop())
    try:
        await done_event.wait()
    finally:
        sse_stop.set()
        cancel_speech.set()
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
    stt_engine = inference.STT(model=model, language=language)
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
