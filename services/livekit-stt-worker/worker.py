#!/usr/bin/env python3
"""peers-bridge LiveKit Inference Deepgram Nova-3 STT worker.

Joins LiveKit rooms dispatched by `POST /api/voice/token` on peers-bridge hub,
subscribes to the user's microphone audio track, streams PCM frames through
LiveKit Inference (`inference.STT(model="deepgram/nova-3", language="ko")`),
and publishes interim/final transcripts back over the room data channel
(`topic="stt.transcript"`).

No separate Deepgram API key is required — LiveKit Inference authenticates and
bills directly via `LIVEKIT_URL`, `LIVEKIT_API_KEY`, and `LIVEKIT_API_SECRET`.
"""

from __future__ import annotations

import asyncio
import json
import logging
import os
import threading
import time
import urllib.request
from typing import Any

from livekit import rtc
from livekit.agents import AutoSubscribe, JobContext, WorkerOptions, cli, inference, stt

logging.basicConfig(
    level=os.environ.get("LOG_LEVEL", "INFO"),
    format="%(asctime)s [%(levelname)s] %(name)s: %(message)s",
)
logger = logging.getLogger("peers-stt-worker")

DEFAULT_MODEL = os.environ.get("LIVEKIT_STT_MODEL", "deepgram/nova-3").strip() or "deepgram/nova-3"
DEFAULT_LANGUAGE = os.environ.get("LIVEKIT_STT_LANGUAGE", "ko").strip() or "ko"
AGENT_NAME = os.environ.get("LIVEKIT_STT_AGENT_NAME", "peers-stt").strip() or "peers-stt"
DATA_TOPIC = "stt.transcript"


def _parse_job_metadata(raw: str | None) -> tuple[str, str]:
    model = DEFAULT_MODEL
    language = DEFAULT_LANGUAGE
    if not raw:
        return model, language
    try:
        parsed: dict[str, Any] = json.loads(raw)
        if isinstance(parsed.get("model"), str) and parsed["model"].strip():
            model = parsed["model"].strip()
        if isinstance(parsed.get("language"), str) and parsed["language"].strip():
            language = parsed["language"].strip()
    except Exception:
        logger.debug("Ignoring non-JSON job metadata")
    return model, language


async def _publish_json(room: rtc.Room, payload: dict[str, Any]) -> None:
    try:
        encoded = json.dumps(payload, ensure_ascii=False).encode("utf-8")
        await room.local_participant.publish_data(
            payload=encoded,
            reliable=True,
            topic=DATA_TOPIC,
        )
    except Exception as exc:
        logger.warning("Failed to publish STT data packet: %s", exc)


async def _transcribe_audio_track(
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


async def entrypoint(ctx: JobContext) -> None:
    model, language = _parse_job_metadata(getattr(ctx.job, "metadata", None))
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
            _transcribe_audio_track(ctx.room, track, stt_engine, model, language)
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

    # Attach to any audio tracks already published before the listener registered.
    for participant in ctx.room.remote_participants.values():
        for pub in participant.track_publications.values():
            if pub.track is not None:
                _start_for_track(pub.track)

    # Stay alive until all remote participants leave or room disconnects.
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
    broker_url = (os.environ.get("CLAUDE_PEERS_BROKER_URL") or "").strip().rstrip("/")
    broker_auth = (
        os.environ.get("CLAUDE_PEERS_BROKER_AUTH")
        or os.environ.get("CLAUDE_PEERS_HUB_TOKEN")
        or ""
    ).strip()
    if not broker_url:
        return

    endpoint = f"{broker_url}/api/voice/worker-heartbeat"
    payload = json.dumps({"agent_name": AGENT_NAME}).encode("utf-8")

    def _loop() -> None:
        while True:
            try:
                headers = {
                    "Content-Type": "application/json",
                    "User-Agent": "peers-stt-worker/1.0",
                }
                if broker_auth:
                    headers["Authorization"] = f"Bearer {broker_auth}"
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
