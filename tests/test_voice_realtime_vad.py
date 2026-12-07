from __future__ import annotations

import asyncio
import importlib.util
import json
import sys
import types
from pathlib import Path
from types import SimpleNamespace

import pytest

WORKER_PATH = Path(__file__).resolve().parents[1] / "services" / "livekit-stt-worker" / "worker.py"


class _DummyRTC:
    def __init__(self, *args, **kwargs):
        self.args = args
        self.kwargs = kwargs


def _install_livekit_stubs(monkeypatch: pytest.MonkeyPatch) -> SimpleNamespace:
    livekit = types.ModuleType("livekit")
    livekit.__path__ = []
    rtc = types.ModuleType("livekit.rtc")
    agents = types.ModuleType("livekit.agents")
    agents.__path__ = []
    inference = types.ModuleType("livekit.agents.inference")
    inference.__path__ = []
    realtime = types.ModuleType("livekit.agents.inference.realtime")
    stt_mod = types.ModuleType("livekit.agents.stt")

    for name in (
        "AudioFrame",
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
        setattr(rtc, name, type(name, (_DummyRTC,), {}))
    rtc.TrackKind = SimpleNamespace(KIND_AUDIO="audio")
    rtc.TrackSource = SimpleNamespace(SOURCE_MICROPHONE="microphone")

    class AutoSubscribe:
        AUDIO_ONLY = "audio_only"

    class JobContext:
        pass

    class WorkerOptions:
        def __init__(self, **kwargs):
            self.kwargs = kwargs

    class DummySTT:
        def __init__(self, *args, **kwargs):
            self.args = args
            self.kwargs = kwargs

        async def aclose(self):
            return None

    class SpeechEventType:
        START_OF_SPEECH = "start_of_speech"
        END_OF_SPEECH = "end_of_speech"
        INTERIM_TRANSCRIPT = "interim_transcript"
        FINAL_TRANSCRIPT = "final_transcript"

    class Agent:
        def __init__(self, *args, **kwargs):
            self.args = args
            self.kwargs = kwargs

    class AgentSession:
        def __init__(self, *args, **kwargs):
            self.args = args
            self.kwargs = kwargs
            self.generated = []

        async def start(self, *args, **kwargs):
            self.started = (args, kwargs)

        def generate_reply(self, **kwargs):
            self.generated.append(kwargs)

        async def aclose(self):
            return None

    def function_tool(fn=None, **_kwargs):
        if fn is None:
            return lambda real_fn: real_fn
        return fn

    class RealtimeModel:
        def __init__(self, **kwargs):
            self.kwargs = kwargs

    inference.STT = DummySTT
    inference.realtime = realtime
    realtime.RealtimeModel = RealtimeModel
    stt_mod.STT = DummySTT
    stt_mod.SpeechEventType = SpeechEventType

    agents.AutoSubscribe = AutoSubscribe
    agents.JobContext = JobContext
    agents.WorkerOptions = WorkerOptions
    agents.cli = SimpleNamespace(run_app=lambda *_args, **_kwargs: None)
    agents.inference = inference
    agents.stt = stt_mod
    agents.Agent = Agent
    agents.AgentSession = AgentSession
    agents.function_tool = function_tool

    livekit.rtc = rtc
    livekit.agents = agents

    modules = {
        "livekit": livekit,
        "livekit.rtc": rtc,
        "livekit.agents": agents,
        "livekit.agents.inference": inference,
        "livekit.agents.inference.realtime": realtime,
        "livekit.agents.stt": stt_mod,
    }
    for module_name, module in modules.items():
        monkeypatch.setitem(sys.modules, module_name, module)
    return SimpleNamespace(
        livekit=livekit,
        rtc=rtc,
        agents=agents,
        inference=inference,
        realtime=realtime,
        stt=stt_mod,
        realtime_model_cls=RealtimeModel,
    )


@pytest.fixture()
def voice_worker(monkeypatch: pytest.MonkeyPatch):
    stubs = _install_livekit_stubs(monkeypatch)
    module_name = "voice_worker_under_test"
    spec = importlib.util.spec_from_file_location(module_name, WORKER_PATH)
    assert spec is not None and spec.loader is not None
    module = importlib.util.module_from_spec(spec)
    monkeypatch.setitem(sys.modules, module_name, module)
    spec.loader.exec_module(module)
    module.__test_stubs = stubs
    return module


def test_parse_job_metadata_defaults_and_explicit_values(voice_worker):
    default = voice_worker._parse_job_metadata(None)
    assert default["call_mode"] == "pipeline"
    assert default["realtime_model"] == voice_worker.DEFAULT_REALTIME_MODEL
    assert default["realtime_voice"] == voice_worker.DEFAULT_REALTIME_VOICE
    assert default["call_auto_summary"] is True
    assert default["call_auto_task"] is False
    assert default["false_interruption_timeout"] == voice_worker.CALL_FALSE_INTERRUPTION_TIMEOUT_SEC

    explicit = voice_worker._parse_job_metadata(
        json.dumps(
            {
                "mode": "call",
                "peer_id": "bot-1",
                "call_mode": "REALTIME",
                "realtime_model": "openai/custom-realtime",
                "realtime_voice": "ash",
                "call_auto_summary": "false",
                "call_auto_task": "true",
                "false_interruption_timeout": 0.01,
            }
        )
    )
    assert explicit["call_mode"] == "realtime"
    assert explicit["realtime_model"] == "openai/custom-realtime"
    assert explicit["realtime_voice"] == "ash"
    assert explicit["call_auto_summary"] is False
    assert explicit["call_auto_task"] is True
    assert explicit["false_interruption_timeout"] == 0.3

    high = voice_worker._parse_job_metadata(json.dumps({"false_interruption_timeout": 99}))
    zero_summary = voice_worker._parse_job_metadata(json.dumps({"call_auto_summary": 0}))
    off_task = voice_worker._parse_job_metadata(json.dumps({"call_auto_task": "off"}))
    assert high["false_interruption_timeout"] == 5.0
    assert zero_summary["call_auto_summary"] is False
    assert off_task["call_auto_task"] is False


def test_prewarm_loads_silero_when_available(voice_worker, monkeypatch: pytest.MonkeyPatch):
    calls = []

    class DummyVAD:
        @staticmethod
        def load(**kwargs):
            calls.append(kwargs)
            return {"vad": kwargs}

    plugins = types.ModuleType("livekit.plugins")
    plugins.silero = SimpleNamespace(VAD=DummyVAD)
    monkeypatch.setitem(sys.modules, "livekit.plugins", plugins)
    monkeypatch.setattr(voice_worker.__test_stubs.livekit, "plugins", plugins, raising=False)

    proc = SimpleNamespace(userdata={})
    voice_worker.prewarm(proc)

    assert proc.userdata["vad"] is not None
    assert calls == [
        {
            "min_speech_duration": 0.08,
            "min_silence_duration": 0.35,
            "activation_threshold": 0.5,
            "sample_rate": 16000,
        }
    ]


def test_prewarm_gracefully_handles_missing_silero(voice_worker):
    proc = SimpleNamespace(userdata={})
    voice_worker.prewarm(proc)
    assert proc.userdata["vad"] is None


def test_false_interruption_guard_resumes_after_timeout(voice_worker):
    resumed = []
    barge_ins = []

    async def scenario():
        guard = voice_worker.FalseInterruptionGuard(
            0.01,
            on_resume=lambda state: resumed.append(state),
            on_barge_in=lambda reason: barge_ins.append(reason),
        )
        assert await guard.pause(segments=["남은 문장", "다음 문장"], raw_text="원문", message_id=42)
        await asyncio.sleep(0.05)
        await guard.cancel()

    asyncio.run(scenario())
    assert len(resumed) == 1
    assert resumed[0]["segments"] == ["남은 문장", "다음 문장"]
    assert resumed[0]["raw_text"] == "원문"
    assert resumed[0]["message_id"] == 42
    assert barge_ins == []


def test_false_interruption_guard_confirm_barge_in_prevents_resume(voice_worker):
    resumed = []
    barge_ins = []

    async def scenario():
        guard = voice_worker.FalseInterruptionGuard(
            0.03,
            on_resume=lambda state: resumed.append(state),
            on_barge_in=lambda reason: barge_ins.append(reason),
        )
        assert await guard.pause(segments=["남은 문장"], raw_text="원문", message_id=7)
        assert await guard.confirm("manual") is True
        await asyncio.sleep(0.06)

    asyncio.run(scenario())
    assert resumed == []
    assert barge_ins == ["manual"]


def test_summarize_call_transcript_korean_actionable_followup(voice_worker):
    result = voice_worker.summarize_call_transcript(
        [
            {"speaker": "user", "text": "오늘 회의 내용을 정리해서 작업으로 등록해줘"},
            {"speaker": "bot", "text": "네, 확인했습니다."},
        ],
        "클로드",
        "ko",
        12.5,
    )
    assert result["turn_count"] == 2
    assert result["duration_sec"] == 12.5
    assert result["follow_up_needed"] is True
    assert "등록해줘" in result["follow_up_title"]
    assert "후속 작업" in result["follow_up_description"]
    assert "클로드" in result["summary"]


def test_summarize_call_transcript_english_casual_and_short_transcripts(voice_worker):
    casual = voice_worker.summarize_call_transcript(
        [
            {"speaker": "user", "text": "Hello, how are you?"},
            {"speaker": "bot", "text": "I am doing well."},
        ],
        "Muse",
        "en",
        4.0,
    )
    assert casual["follow_up_needed"] is False
    assert casual["follow_up_title"] == ""
    assert "Voice call with Muse" in casual["summary"]

    actionable = voice_worker.summarize_call_transcript(
        [
            {"speaker": "user", "text": "Please fix the deployment script."},
            {"speaker": "bot", "text": "I will check it."},
        ],
        "Muse",
        "en",
    )
    assert actionable["follow_up_needed"] is True

    empty = voice_worker.summarize_call_transcript([], "Muse", "en")
    one_turn = voice_worker.summarize_call_transcript(
        [{"speaker": "user", "text": "Please fix this."}],
        "Muse",
        "en",
    )
    assert empty["turn_count"] == 0
    assert one_turn["turn_count"] == 1
    assert one_turn["follow_up_needed"] is False


def test_call_summary_hub_post_never_addresses_bot_and_task_is_not_dispatched(voice_worker, monkeypatch):
    calls = []

    def fake_request(method, path, body=None, timeout=20.0):
        calls.append((method, path, body, timeout))
        return json.dumps({"ok": True, "id": 99}).encode("utf-8"), {}

    monkeypatch.setattr(voice_worker, "_hub_request_sync", fake_request)

    voice_worker._hub_post_call_summary_sync("bot-1", "human-1", "room-1", "summary text")
    method, path, body, _ = calls[-1]
    assert method == "POST"
    assert path == "/send-message"
    assert body["from_id"] == "bot-1"
    assert body["to_id"] == "human-1"
    assert body["to_id"] != "bot-1"
    assert body["room_id"] == "room-1"
    assert body["system_note"] is True

    voice_worker._hub_create_followup_task_sync(
        "human-1",
        "bot-1",
        "room-1",
        "follow up",
        "details",
    )
    method, path, body, _ = calls[-1]
    assert method == "POST"
    assert path == "/create-task"
    assert body["assignees"] == ["bot-1"]
    assert body["room_id"] == "room-1"
    assert body["dispatch"] is False


def test_build_realtime_proxy_instructions(voice_worker):
    ko = voice_worker.build_realtime_proxy_instructions("클로드", "ko")
    assert "클로드" in ko
    assert "ask_bot" in ko
    assert "지어내지" in ko

    en = voice_worker.build_realtime_proxy_instructions("Claude", "en")
    assert "Claude" in en
    assert "ask_bot" in en
    assert "Never fabricate" in en


def test_realtime_model_init_failure_falls_back_to_pipeline(voice_worker, monkeypatch):
    class FailingRealtimeModel:
        def __init__(self, **kwargs):
            raise RuntimeError("realtime boom")

    voice_worker.__test_stubs.realtime.RealtimeModel = FailingRealtimeModel

    class LocalParticipant:
        def __init__(self):
            self.published = []

        async def publish_data(self, payload, reliable=True, topic=None):
            self.published.append({"payload": payload, "reliable": reliable, "topic": topic})

    class Room:
        def __init__(self):
            self.name = "call-room"
            self.local_participant = LocalParticipant()
            self.remote_participants = {}

        def on(self, _event_name):
            def decorator(fn):
                return fn

            return decorator

    class Ctx:
        def __init__(self):
            self.room = Room()
            self.job = SimpleNamespace(metadata="{}")

        async def connect(self, *args, **kwargs):
            raise AssertionError("connect must not be reached when RealtimeModel init fails")

    fallback_calls = []

    async def fake_pipeline(ctx, meta):
        fallback_calls.append(meta)

    monkeypatch.setattr(voice_worker, "_run_voice_call", fake_pipeline)
    ctx = Ctx()
    meta = voice_worker._parse_job_metadata(
        json.dumps(
            {
                "mode": "call",
                "peer_id": "bot-1",
                "peer_label": "Bot",
                "human_id": "human-1",
                "chat_room_id": "room-1",
                "call_mode": "realtime",
            }
        )
    )

    asyncio.run(voice_worker._run_realtime_proxy_call(ctx, meta))

    assert len(fallback_calls) == 1
    assert fallback_calls[0]["call_mode"] == "pipeline"
    events = [json.loads(item["payload"].decode("utf-8")) for item in ctx.room.local_participant.published]
    mode_events = [event for event in events if event.get("type") == "mode_info"]
    assert mode_events
    assert mode_events[-1]["call_mode"] == "pipeline"
    assert "realtime boom" in mode_events[-1]["fallback_reason"]


def test_preemptive_tts_and_prewarm_worker_options_are_present(voice_worker):
    src = WORKER_PATH.read_text(encoding="utf-8")
    assert "prefetch_state" in src
    assert "_hub_synthesize_pcm_sync, next_seg, peer_id, voice_id, language" in src
    assert "_play_pcm_to_audio_source" in src
    assert "prewarm_fnc=prewarm" in src
    assert "num_idle_processes=VOICE_IDLE_PROCESSES" in src
    assert "load_threshold=VOICE_LOAD_THRESHOLD" in src
