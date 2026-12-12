"""Regression tests for the LiveKit voice worker's streaming TTS path.

Reproduces the production bug where ``_stream_hub_tts_to_audio_source`` used
``asyncio.Queue(maxsize=48)`` plus ``loop.call_soon_threadsafe(put_nowait)`` from
a producer thread. Bursty TTS synthesis scheduled far more ``put_nowait``
callbacks than the queue could hold, so every frame past the limit — and the
``None`` EOF sentinel — raised ``asyncio.queues.QueueFull`` and was silently
dropped, truncating spoken replies after ~0.96 s.

The fix keeps the frame queue unbounded and enforces real cross-thread
backpressure with ``threading.Semaphore(TTS_BACKPRESSURE_FRAMES)``.

These tests run on a plain stdlib CI Python: ``livekit`` is not installed, so a
minimal stub package is installed into ``sys.modules`` before the worker module
is imported. No network, no credentials, no real LiveKit objects.
"""

from __future__ import annotations

import asyncio
import importlib.util
import io
import json
import re
import sys
import threading
import time
import types
import unittest
from pathlib import Path
from typing import Any
from unittest import mock

REPO_ROOT = Path(__file__).resolve().parents[1]
WORKER_PATH = REPO_ROOT / "services" / "livekit-stt-worker" / "worker.py"

SAMPLE_RATE = 24000
FRAME_SAMPLES = 480
FRAME_BYTES = FRAME_SAMPLES * 2  # 960 bytes == 20 ms of 24 kHz s16le mono


# --------------------------------------------------------------------------------------
# LiveKit import stubs (the SDK is absent in standard CI)
# --------------------------------------------------------------------------------------


class _StubRTC:
    def __init__(self, *args: Any, **kwargs: Any) -> None:
        self.args = args
        self.kwargs = kwargs


class _StubAudioFrame(_StubRTC):
    """Mimics ``rtc.AudioFrame`` closely enough to inspect captured audio."""

    def __init__(
        self,
        data: bytes = b"",
        sample_rate: int = SAMPLE_RATE,
        num_channels: int = 1,
        samples_per_channel: int = 0,
        **_kwargs: Any,
    ) -> None:
        super().__init__()
        self.data = data
        self.sample_rate = sample_rate
        self.num_channels = num_channels
        self.samples_per_channel = samples_per_channel


def _install_livekit_stubs() -> None:
    if "livekit.rtc" in sys.modules and getattr(sys.modules["livekit.rtc"], "__peers_stub__", False):
        return

    livekit = types.ModuleType("livekit")
    livekit.__path__ = []  # type: ignore[attr-defined]
    rtc = types.ModuleType("livekit.rtc")
    agents = types.ModuleType("livekit.agents")
    agents.__path__ = []  # type: ignore[attr-defined]
    inference = types.ModuleType("livekit.agents.inference")
    inference.__path__ = []  # type: ignore[attr-defined]
    realtime = types.ModuleType("livekit.agents.inference.realtime")
    stt_mod = types.ModuleType("livekit.agents.stt")

    for name in (
        "AudioSource",
        "AudioStream",
        "DataPacket",
        "LocalAudioTrack",
        "RemoteParticipant",
        "RemoteTrackPublication",
        "Room",
        "Track",
        "TrackPublishOptions",
    ):
        setattr(rtc, name, type(name, (_StubRTC,), {}))
    rtc.AudioFrame = _StubAudioFrame
    rtc.TrackKind = types.SimpleNamespace(KIND_AUDIO="audio")
    rtc.TrackSource = types.SimpleNamespace(SOURCE_MICROPHONE="microphone")
    rtc.__peers_stub__ = True  # type: ignore[attr-defined]

    class AutoSubscribe:
        AUDIO_ONLY = "audio_only"

    class JobContext:
        pass

    class WorkerOptions:
        def __init__(self, **kwargs: Any) -> None:
            self.kwargs = kwargs

    class _DummySTT:
        def __init__(self, *args: Any, **kwargs: Any) -> None:
            self.args = args
            self.kwargs = kwargs

        async def aclose(self) -> None:
            return None

        def stream(self) -> Any:
            raise RuntimeError("livekit stubbed in tests")

    class SpeechEventType:
        START_OF_SPEECH = "start_of_speech"
        END_OF_SPEECH = "end_of_speech"
        INTERIM_TRANSCRIPT = "interim_transcript"
        FINAL_TRANSCRIPT = "final_transcript"

    class RealtimeModel:
        def __init__(self, **kwargs: Any) -> None:
            self.kwargs = kwargs

    inference.STT = _DummySTT
    inference.realtime = realtime
    realtime.RealtimeModel = RealtimeModel
    stt_mod.STT = _DummySTT
    stt_mod.SpeechEventType = SpeechEventType

    agents.AutoSubscribe = AutoSubscribe
    agents.JobContext = JobContext
    agents.WorkerOptions = WorkerOptions
    agents.cli = types.SimpleNamespace(run_app=lambda *_a, **_k: None)
    agents.inference = inference
    agents.stt = stt_mod

    livekit.rtc = rtc
    livekit.agents = agents

    sys.modules.update(
        {
            "livekit": livekit,
            "livekit.rtc": rtc,
            "livekit.agents": agents,
            "livekit.agents.inference": inference,
            "livekit.agents.inference.realtime": realtime,
            "livekit.agents.stt": stt_mod,
        }
    )


def load_voice_worker() -> types.ModuleType:
    """Import ``services/livekit-stt-worker/worker.py`` with LiveKit stubbed out."""
    _install_livekit_stubs()
    module_name = "voice_worker_tts_stream_under_test"
    module = sys.modules.get(module_name)
    if module is not None:
        return module
    spec = importlib.util.spec_from_file_location(module_name, WORKER_PATH)
    assert spec is not None and spec.loader is not None
    module = importlib.util.module_from_spec(spec)
    sys.modules[module_name] = module
    spec.loader.exec_module(module)
    return module


WORKER = load_voice_worker()

# The worker resolves its hub endpoint from the environment; tests never touch the network.
BROKER_ENV = {
    "CLAUDE_PEERS_BROKER_URL": "http://broker.test.invalid:8080",
    "CLAUDE_PEERS_BROKER_AUTH": "",
    "CLAUDE_PEERS_HUB_TOKEN": "",
}


# --------------------------------------------------------------------------------------
# Fakes for the streaming TTS pipeline
# --------------------------------------------------------------------------------------


class _FakeHeaders:
    def __init__(self, sample_rate: int = SAMPLE_RATE) -> None:
        self._items = [("Content-Type", "application/octet-stream"), ("x-pcm-sample-rate", str(sample_rate))]

    def items(self) -> list[tuple[str, str]]:
        return list(self._items)


class _BurstResponse:
    """Instantaneous, in-memory stand-in for a streaming TTS HTTP response body."""

    def __init__(self, payload: bytes, *, sample_rate: int = SAMPLE_RATE, read_limit: int | None = None) -> None:
        self.headers = _FakeHeaders(sample_rate)
        self._buffer = io.BytesIO(payload)
        self.payload_len = len(payload)
        self.bytes_read = 0
        self.read_calls = 0
        self.closed = False
        self._read_limit = read_limit

    def read(self, amt: int | None = None) -> bytes:
        self.read_calls += 1
        if self._read_limit is not None and self.read_calls > self._read_limit:
            raise AssertionError("producer read past the expected payload length")
        chunk = self._buffer.read(amt if amt is not None else -1)
        self.bytes_read += len(chunk)
        return chunk

    def close(self) -> None:
        self.closed = True

    def __enter__(self) -> "_BurstResponse":
        return self

    def __exit__(self, *_exc: Any) -> None:
        self.close()


class _RecordingAudioSource:
    """Fake LiveKit ``AudioSource`` that records every captured frame."""

    def __init__(self, *, delay: float = 0.001) -> None:
        self.delay = delay
        self.frames: list[bytes] = []
        self.sample_rates: list[int] = []
        self.capture_calls = 0
        self.capture_started = threading.Event()

    async def capture_frame(self, frame: Any) -> None:
        self.capture_calls += 1
        self.frames.append(bytes(frame.data))
        self.sample_rates.append(int(frame.sample_rate))
        if self.capture_calls == 1:
            self.capture_started.set()
        if self.delay:
            await asyncio.sleep(self.delay)


def _pcm_payload(frame_count: int, *, tail_bytes: int = 0) -> bytes:
    """Deterministic, order-recoverable PCM: frame N is filled with byte value N % 251."""
    out = bytearray()
    for index in range(frame_count):
        out.extend(bytes([index % 251]) * FRAME_BYTES)
    if tail_bytes:
        out.extend(bytes([0xAB]) * tail_bytes)
    return bytes(out)


async def _run_stream(
    worker: types.ModuleType,
    *,
    payload: bytes,
    audio_source: _RecordingAudioSource,
    cancel_event: asyncio.Event | None = None,
    cancel_after_frames: int | None = None,
    peer_id: str = "tts-test-peer",
    backlog_samples: list[int] | None = None,
) -> tuple[bool, list[BaseException], _BurstResponse]:
    """Drive ``_stream_hub_tts_to_audio_source`` with a bursty fake TTS response."""
    loop = asyncio.get_running_loop()
    loop_errors: list[BaseException] = []

    def _handler(_loop: asyncio.AbstractEventLoop, ctx: dict[str, Any]) -> None:
        loop_errors.append(ctx.get("exception") or RuntimeError(str(ctx.get("message"))))

    previous_handler = loop.get_exception_handler()
    loop.set_exception_handler(_handler)
    response = _BurstResponse(payload)
    cancel = cancel_event if cancel_event is not None else asyncio.Event()

    async def _on_capture() -> None:
        if cancel_after_frames is not None and len(audio_source.frames) >= cancel_after_frames:
            cancel.set()

    original_capture = audio_source.capture_frame

    async def _capture(frame: Any) -> None:
        await original_capture(frame)
        if backlog_samples is not None:
            # Frames the producer has read but the consumer has not played yet.
            backlog_samples.append(response.bytes_read // FRAME_BYTES - len(audio_source.frames))
        await _on_capture()

    audio_source.capture_frame = _capture  # type: ignore[assignment]

    try:
        with mock.patch.dict(WORKER.os.environ, BROKER_ENV, clear=False), mock.patch.object(
            worker.urllib.request, "urlopen", side_effect=lambda *_a, **_k: response
        ) as patched:
            ok = await asyncio.wait_for(
                worker._stream_hub_tts_to_audio_source(
                    audio_source=audio_source,  # type: ignore[arg-type]
                    text="테스트 문장입니다.",
                    peer_id=peer_id,
                    voice_id="voice-test",
                    language="ko",
                    cancel_event=cancel,
                ),
                timeout=12.0,
            )
            assert patched.call_count == 1
        await asyncio.sleep(0)  # let any stray loop callbacks surface
    finally:
        loop.set_exception_handler(previous_handler)
    return ok, loop_errors, response


def _wait_for_producer_thread(peer_id: str, timeout: float = 2.0) -> bool:
    name = f"tts-stream-{peer_id}"
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if not any(t.name == name and t.is_alive() for t in threading.enumerate()):
            return True
        time.sleep(0.01)
    return False


# --------------------------------------------------------------------------------------
# Test 1: bursty long TTS stream (the old QueueFull bug)
# --------------------------------------------------------------------------------------


class BurstStreamTests(unittest.TestCase):
    def test_five_second_burst_delivers_every_frame_in_order(self) -> None:
        """250 frames x 20 ms = 5.0 s of audio delivered byte-for-byte, no QueueFull."""
        frame_count = 250
        payload = _pcm_payload(frame_count)
        self.assertEqual(len(payload), 240000)
        source = _RecordingAudioSource(delay=0.001)

        ok, loop_errors, response = asyncio.run(
            _run_stream(WORKER, payload=payload, audio_source=source)
        )

        self.assertTrue(ok, "clean EOF must return True (no hang, no premature stop)")
        self.assertTrue(response.closed, "upstream TTS response must be closed on EOF")
        self.assertTrue(_wait_for_producer_thread("tts-test-peer"))

        # Zero unhandled event-loop exceptions: the old bounded queue raised QueueFull here.
        self.assertEqual(loop_errors, [], f"event loop saw exceptions: {loop_errors!r}")

        self.assertEqual(len(source.frames), frame_count)
        self.assertEqual(b"".join(source.frames), payload, "frames must arrive in exact order")
        self.assertEqual(set(source.sample_rates), {SAMPLE_RATE})

    def test_burst_exceeding_old_queue_limit_is_not_truncated(self) -> None:
        """Regression guard: >48 frames (old maxsize) must all survive."""
        frame_count = WORKER.TTS_BACKPRESSURE_FRAMES * 3  # 288 frames, far past 48
        payload = _pcm_payload(frame_count)
        source = _RecordingAudioSource(delay=0.0)

        ok, loop_errors, _resp = asyncio.run(
            _run_stream(WORKER, payload=payload, audio_source=source)
        )

        self.assertTrue(ok)
        self.assertEqual(loop_errors, [])
        self.assertEqual(len(source.frames), frame_count)
        self.assertEqual(b"".join(source.frames), payload)


# --------------------------------------------------------------------------------------
# Test 2: tail frame alignment + zero drop
# --------------------------------------------------------------------------------------


class TailFrameTests(unittest.TestCase):
    def test_unaligned_tail_is_padded_and_eof_is_delivered(self) -> None:
        frame_count = 40
        tail_bytes = 301  # odd: one byte is unusable, remainder padded to a full frame
        payload = _pcm_payload(frame_count, tail_bytes=tail_bytes)
        self.assertEqual(len(payload), frame_count * FRAME_BYTES + tail_bytes)
        source = _RecordingAudioSource(delay=0.0)

        ok, loop_errors, _resp = asyncio.run(
            _run_stream(WORKER, payload=payload, audio_source=source)
        )

        self.assertTrue(ok, "tail frame + EOF sentinel must both arrive")
        self.assertEqual(loop_errors, [])
        self.assertEqual(len(source.frames), frame_count + 1, "tail frame must be emitted")

        head = payload[: frame_count * FRAME_BYTES]
        self.assertEqual(b"".join(source.frames[:frame_count]), head)
        tail = source.frames[-1]
        self.assertEqual(len(tail), FRAME_BYTES, "tail must be padded to a full 20 ms frame")
        usable = tail_bytes - (tail_bytes % 2)
        self.assertEqual(tail[:usable], b"\xab" * usable)
        self.assertEqual(tail[usable:], b"\x00" * (FRAME_BYTES - usable))

    def test_payload_shorter_than_one_frame_still_streams(self) -> None:
        payload = b"\x01\x02" * 100  # 200 bytes, no full frame
        source = _RecordingAudioSource(delay=0.0)

        ok, loop_errors, _resp = asyncio.run(
            _run_stream(WORKER, payload=payload, audio_source=source)
        )

        self.assertTrue(ok)
        self.assertEqual(loop_errors, [])
        self.assertEqual(len(source.frames), 1)
        self.assertEqual(source.frames[0][: len(payload)], payload)
        self.assertEqual(source.frames[0][len(payload) :], b"\x00" * (FRAME_BYTES - len(payload)))


# --------------------------------------------------------------------------------------
# Test 3: barge-in cancellation under backpressure
# --------------------------------------------------------------------------------------


class BargeInTests(unittest.TestCase):
    def test_cancel_under_backpressure_returns_false_fast_and_unblocks_producer(self) -> None:
        frame_count = 500
        payload = _pcm_payload(frame_count)
        source = _RecordingAudioSource(delay=0.0)

        started = time.monotonic()
        ok, loop_errors, response = asyncio.run(
            _run_stream(
                WORKER,
                payload=payload,
                audio_source=source,
                cancel_after_frames=10,
                peer_id="tts-cancel-peer",
            )
        )
        elapsed = time.monotonic() - started

        self.assertFalse(ok, "barge-in must report interruption")
        self.assertLess(elapsed, 0.5, f"barge-in must be instant, took {elapsed:.3f}s")
        self.assertEqual(loop_errors, [])
        self.assertTrue(
            _wait_for_producer_thread("tts-cancel-peer"),
            "producer thread must terminate instead of leaking on cancel",
        )
        self.assertTrue(response.closed, "upstream TTS socket must be closed on barge-in")
        self.assertLess(len(source.frames), frame_count, "cancellation must stop playback early")
        self.assertLess(response.bytes_read, len(payload), "producer must stop reading the body")

    def test_cancel_before_any_frame_returns_false(self) -> None:
        source = _RecordingAudioSource(delay=0.0)
        cancel = asyncio.Event()

        async def _go() -> tuple[bool, list[BaseException], _BurstResponse]:
            cancel.set()
            return await _run_stream(
                WORKER,
                payload=_pcm_payload(50),
                audio_source=source,
                cancel_event=cancel,
                peer_id="tts-cancel-early",
            )

        ok, loop_errors, _resp = asyncio.run(_go())

        self.assertFalse(ok)
        self.assertEqual(loop_errors, [])
        self.assertEqual(source.frames, [])
        self.assertTrue(_wait_for_producer_thread("tts-cancel-early"))


# --------------------------------------------------------------------------------------
# Test 4: sentence chunk splitting for long multi-sentence replies
# --------------------------------------------------------------------------------------


class SentenceChunkTests(unittest.TestCase):
    def test_long_multilingual_reply_splits_without_dropping_text(self) -> None:
        text = (
            "안녕하세요, 지금 바로 확인해 드릴게요. 서버 상태를 먼저 점검하고 있습니다. "
            "The LiveKit worker is streaming twenty-millisecond PCM frames, and the frame queue is "
            "unbounded so nothing gets dropped any more. "
            "두 번째 문장도 아주 길게 이어집니다, 쉼표로도 나뉘고 말이죠: 그리고 마지막 문장입니다. "
            "This is the fourth sentence, which is intentionally long enough to require splitting "
            "on clause boundaries because a single spoken chunk should never be enormous. "
            "다섯 번째 문장은 짧습니다. 여섯 번째 문장도 확인합니다. 일곱 번째 문장은 조금 더 깁니다, "
            "그래서 절 단위로 나뉩니다. "
            "The eighth sentence checks that a long multi-sentence Korean and English reply streams "
            "every chunk end to end without silently losing a single character. "
            "아홉 번째 문장은 테스트의 마지막 검증 단계입니다. 열 번째 문장은 백프레셔가 정상 동작함을 확인합니다. "
            "열한 번째 문장은 테스트를 마무리하기 위한 조금 더 긴 문장이며 모든 청크가 손실 없이 전달되는지 확인합니다. "
            "마지막으로 정상 종료를 확인합니다."
        )
        self.assertGreater(len(text), 700)

        chunks = WORKER.split_sentences_for_speech(text)

        self.assertGreater(len(chunks), 1)
        self.assertLessEqual(len(chunks[0]), 110, "first chunk must start audio quickly")
        for index, chunk in enumerate(chunks[1:], start=1):
            self.assertLessEqual(len(chunk), 220, f"chunk {index} too long: {len(chunk)}")
            self.assertTrue(chunk.strip(), "chunks must never be empty")

        def _norm(value: str) -> str:
            return re.sub(r"\s+", " ", value).strip()

        self.assertEqual(
            _norm(" ".join(chunks)),
            _norm(text),
            "splitting must preserve every character (zero dropped text)",
        )

    def test_short_text_is_a_single_chunk(self) -> None:
        self.assertEqual(WORKER.split_sentences_for_speech("네, 알겠습니다."), ["네, 알겠습니다."])
        self.assertEqual(WORKER.split_sentences_for_speech("   "), [])

    def test_punctuation_free_long_sentence_is_sub_split_on_clauses(self) -> None:
        text = ", ".join(["가나다라마바사 아자차카타파하 절입니다"] * 35)  # 700+ chars, no periods
        self.assertGreater(len(text), 700)
        self.assertNotIn(".", text)

        chunks = WORKER.split_sentences_for_speech(text)

        self.assertGreater(len(chunks), 1, "a huge clause-only sentence must still be chunked")
        for index, chunk in enumerate(chunks):
            self.assertLessEqual(len(chunk), 220, f"chunk {index} too long: {len(chunk)}")
            self.assertTrue(chunk.strip(), "chunks must never be empty")
        self.assertEqual(
            re.sub(r"\s+", " ", " ".join(chunks)).strip(),
            re.sub(r"\s+", " ", text).strip(),
            "clause splitting must preserve every character",
        )


# --------------------------------------------------------------------------------------
# Structural guards: keep the fix (unbounded queue + semaphore) from regressing
# --------------------------------------------------------------------------------------


class BackpressureDesignTests(unittest.TestCase):
    def test_backpressure_budget_is_the_documented_value(self) -> None:
        self.assertEqual(WORKER.TTS_BACKPRESSURE_FRAMES, 96)
        self.assertEqual(WORKER.TTS_FRAME_SAMPLES, FRAME_SAMPLES)  # 480 samples == 20 ms
        self.assertEqual(WORKER.TTS_FRAME_BYTES, FRAME_BYTES)

    def test_frame_queue_is_unbounded_and_semaphore_is_used(self) -> None:
        source = WORKER_PATH.read_text(encoding="utf-8")
        self.assertNotIn("asyncio.Queue(maxsize=", source)
        self.assertNotIn("frame_queue.qsize()", source)
        self.assertIn("threading.Semaphore(TTS_BACKPRESSURE_FRAMES)", source)

    def test_producer_respects_the_permit_budget(self) -> None:
        """Unconsumed frames must never exceed the semaphore budget (bounded memory)."""
        frame_count = 400
        payload = _pcm_payload(frame_count)
        source = _RecordingAudioSource(delay=0.0005)
        budget = WORKER.TTS_BACKPRESSURE_FRAMES
        backlog: list[int] = []

        ok, loop_errors, _resp = asyncio.run(
            _run_stream(
                WORKER,
                payload=payload,
                audio_source=source,
                peer_id="tts-budget",
                backlog_samples=backlog,
            )
        )

        self.assertTrue(ok)
        self.assertEqual(loop_errors, [])
        self.assertEqual(len(source.frames), frame_count)
        self.assertEqual(b"".join(source.frames), payload)
        self.assertTrue(backlog, "backlog must have been sampled")
        # +3 slack: the `read()` chunk is up to 2 frames, plus the frame being captured.
        self.assertLessEqual(
            max(backlog),
            budget + 3,
            f"producer ran {max(backlog)} frames ahead of the consumer (budget {budget})",
        )


class ProducerErrorTests(unittest.TestCase):
    def test_producer_exception_is_surfaced_to_the_consumer(self) -> None:
        source = _RecordingAudioSource(delay=0.0)
        boom = RuntimeError("upstream TTS exploded")

        async def _go() -> None:
            with mock.patch.dict(WORKER.os.environ, BROKER_ENV, clear=False), mock.patch.object(
                WORKER.urllib.request, "urlopen", side_effect=boom
            ):
                with self.assertRaises(RuntimeError) as raised:
                    await WORKER._stream_hub_tts_to_audio_source(
                        audio_source=source,  # type: ignore[arg-type]
                        text="실패 케이스",
                        peer_id="tts-error-peer",
                        voice_id="",
                        language="ko",
                        cancel_event=asyncio.Event(),
                    )
                self.assertIs(raised.exception, boom)

        asyncio.run(_go())
        self.assertEqual(source.frames, [])

    def test_missing_broker_url_raises(self) -> None:
        source = _RecordingAudioSource(delay=0.0)

        async def _go() -> None:
            with mock.patch.dict(WORKER.os.environ, {"CLAUDE_PEERS_BROKER_URL": ""}, clear=False):
                with self.assertRaises(RuntimeError):
                    await WORKER._stream_hub_tts_to_audio_source(
                        audio_source=source,  # type: ignore[arg-type]
                        text="x",
                        peer_id="",
                        voice_id="",
                        language="ko",
                        cancel_event=asyncio.Event(),
                    )

        asyncio.run(_go())


class ReplyQueueTests(unittest.TestCase):
    def test_reply_queues_are_unbounded(self) -> None:
        source = WORKER_PATH.read_text(encoding="utf-8")
        self.assertNotIn("asyncio.Queue(maxsize=", source)
        self.assertIn("reply_queue: asyncio.Queue[dict[str, Any]] = asyncio.Queue()", source)

    def test_sse_reader_guards_put_nowait(self) -> None:
        source = WORKER_PATH.read_text(encoding="utf-8")
        self.assertIn("except (RuntimeError, asyncio.QueueFull):", source)


if __name__ == "__main__":
    unittest.main()
