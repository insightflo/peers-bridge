"""Comprehensive unit & integration tests for herdr_bridge.py."""

from __future__ import annotations

import json
import os
import subprocess
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Any

import pytest

import herdr_bridge as hb


class FakeBrokerServer:
    """In-process HTTP mock of the peers-bridge hub for realistic protocol testing."""

    def __init__(self, expected_token: str = "test-secret") -> None:
        self.expected_token = expected_token
        self.lock = threading.Lock()
        self.requests: list[dict[str, Any]] = []
        self.peers: dict[str, dict[str, Any]] = {}
        self.next_peer_num = 1
        self.inbox: dict[str, list[dict[str, Any]]] = {}
        self.delivered_ids: list[int] = []
        self.sent_messages: list[dict[str, Any]] = []
        self.activities: list[dict[str, Any]] = []
        self.summaries: list[dict[str, Any]] = []
        self.attachments: dict[str, bytes] = {}
        self.auth_headers_seen: list[str] = []
        self.sse_events: list[bytes] = []
        self.poll_extra: dict[str, dict[str, Any]] = {}

        broker = self

        class Handler(BaseHTTPRequestHandler):
            def log_message(self, format: str, *args: Any) -> None:  # noqa: A002
                return

            def _check_auth(self) -> bool:
                auth = self.headers.get("Authorization") or ""
                with broker.lock:
                    broker.auth_headers_seen.append(auth)
                if broker.expected_token and auth != f"Bearer {broker.expected_token}":
                    self.send_response(401)
                    self.end_headers()
                    self.wfile.write(b'{"error":"unauthorized"}')
                    return False
                return True

            def _send_json(self, code: int, payload: Any) -> None:
                raw = json.dumps(payload, ensure_ascii=False).encode("utf-8")
                self.send_response(code)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(raw)))
                self.end_headers()
                self.wfile.write(raw)

            def do_GET(self) -> None:  # noqa: N802
                if not self._check_auth():
                    return
                if self.path.startswith("/attachments/"):
                    att_id = self.path.split("/attachments/", 1)[1].split("?", 1)[0]
                    with broker.lock:
                        data = broker.attachments.get(att_id)
                    if data is None:
                        self._send_json(404, {"error": "not found"})
                        return
                    self.send_response(200)
                    self.send_header("Content-Type", "application/octet-stream")
                    self.send_header("Content-Length", str(len(data)))
                    self.end_headers()
                    self.wfile.write(data)
                    return
                if self.path.startswith("/events"):
                    self.send_response(200)
                    self.send_header("Content-Type", "text/event-stream")
                    self.send_header("Cache-Control", "no-cache")
                    self.end_headers()
                    with broker.lock:
                        queued_events = list(broker.sse_events)
                        broker.sse_events.clear()
                    if queued_events:
                        for chunk in queued_events:
                            self.wfile.write(chunk)
                            self.wfile.flush()
                    else:
                        self.wfile.write(b"event: wake\ndata: {}\n\n")
                        self.wfile.flush()
                    return
                self._send_json(404, {"error": "not found"})

            def do_POST(self) -> None:  # noqa: N802
                if not self._check_auth():
                    return
                length = int(self.headers.get("Content-Length") or 0)
                raw = self.rfile.read(length) if length else b"{}"
                body = json.loads(raw.decode("utf-8"))
                with broker.lock:
                    broker.requests.append({"path": self.path, "body": body})

                if self.path == "/register":
                    with broker.lock:
                        alias = str(body.get("logical_name") or "")
                        for existing in broker.peers.values():
                            if existing["alias"] == alias and existing["status"] == "online":
                                self._send_json(409, {"error": "alias_conflict"})
                                return
                        pid = f"peer-{broker.next_peer_num}"
                        broker.next_peer_num += 1
                        broker.peers[pid] = {
                            "id": pid,
                            "alias": alias,
                            "summary": body.get("summary") or "",
                            "status": "online",
                            "activity": "idle",
                            "activity_detail": "",
                        }
                    self._send_json(200, {"id": pid, "alias": alias})
                    return

                if self.path == "/heartbeat":
                    pid = str(body.get("id") or "")
                    with broker.lock:
                        peer = broker.peers.get(pid)
                        if not peer or peer["status"] != "online":
                            self._send_json(200, {"ok": False, "reregister": True})
                            return
                    self._send_json(200, {"ok": True})
                    return

                if self.path == "/activity":
                    pid = str(body.get("id") or "")
                    with broker.lock:
                        broker.activities.append(body)
                        if pid in broker.peers:
                            broker.peers[pid]["activity"] = body.get("activity")
                            broker.peers[pid]["activity_detail"] = body.get("activity_detail")
                    self._send_json(200, {"ok": True})
                    return

                if self.path == "/set-summary":
                    pid = str(body.get("id") or "")
                    with broker.lock:
                        broker.summaries.append(body)
                        if pid in broker.peers:
                            broker.peers[pid]["summary"] = body.get("summary")
                    self._send_json(200, {"ok": True})
                    return

                if self.path == "/list-peers":
                    with broker.lock:
                        peers = list(broker.peers.values())
                    self._send_json(200, peers)
                    return

                if self.path == "/poll-messages":
                    pid = str(body.get("id") or "")
                    with broker.lock:
                        msgs = [
                            m for m in broker.inbox.get(pid, [])
                            if m["id"] not in broker.delivered_ids
                        ]
                        extra = dict(broker.poll_extra.get(pid, {}))
                    resp_payload: dict[str, Any] = {"messages": msgs}
                    resp_payload.update(extra)
                    self._send_json(200, resp_payload)
                    return

                if self.path == "/mark-message-delivered":
                    mid = int(body["id"])
                    with broker.lock:
                        broker.delivered_ids.append(mid)
                    self._send_json(200, {"ok": True})
                    return

                if self.path == "/send-message":
                    with broker.lock:
                        broker.sent_messages.append(body)
                    self._send_json(200, {"ok": True, "id": 900 + len(broker.sent_messages)})
                    return

                if self.path == "/unregister":
                    pid = str(body.get("id") or "")
                    with broker.lock:
                        if pid in broker.peers:
                            broker.peers[pid]["status"] = "offline"
                    self._send_json(200, {"ok": True})
                    return

                self._send_json(404, {"error": "not found"})

        self._server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.url = f"http://127.0.0.1:{self._server.server_address[1]}"
        self._thread = threading.Thread(target=self._server.serve_forever, kwargs={"poll_interval": 0.05}, daemon=True)
        self._thread.start()

    def close(self) -> None:
        self._server.shutdown()
        self._server.server_close()


@pytest.fixture
def fake_broker():
    srv = FakeBrokerServer(expected_token="tok-123")
    yield srv
    srv.close()


# ---------------------------------------------------------------------------
# 1. extract_hc_reply() tests
# ---------------------------------------------------------------------------


def test_extract_hc_reply_realistic_antigravity_snapshot_and_diff() -> None:
    before = """\
────────────────────────────────────────────────────────────
> 이전 질문 알려줘

▸ Thought for 12s, 410 tokens

  이전 답변입니다.
  • 항목 A

────────────────────────────────────────────────────────────────────────────────────
>
────────────────────────────────────────────────────────────────────────────────────
? for shortcuts                                     auto · Gemini 4 Neon · xhigh
"""
    after = """\
────────────────────────────────────────────────────────────
> 이전 질문 알려줘

▸ Thought for 12s, 410 tokens

  이전 답변입니다.
  • 항목 A

────────────────────────────────────────────────────────────
> [peers-bridge · CEO] 현재 배포 상태 확인해줘

○ Thought for 4s, 210 tokens

● Ran (pytest tests/ -q) (ctrl+o to expand)

● Read (src/deploy.py) (ctrl+o to expand)
  ⎿ 42 lines read

▸ Thought for 11s, 530 tokens

  현재 배포 상태는 모두 정상입니다.

  • 테스트: 42개 전부 통과
  • API 서버: 200 OK
  ---
  > 참고: 다음 릴리스는 내일 예정입니다.

────────────────────────────────────────────────────────────────────────────────────
>
────────────────────────────────────────────────────────────────────────────────────
? for shortcuts                                     auto · Gemini 4 Neon · xhigh
"""
    reply = hb.extract_hc_reply(
        before,
        after,
        prompt_marker="[peers-bridge · CEO]",
        prompt_text="[peers-bridge · CEO] 현재 배포 상태 확인해줘",
    )
    assert "이전 답변입니다" not in reply
    assert "Thought for" not in reply
    assert "● Ran" not in reply
    assert "● Read" not in reply
    assert "⎿" not in reply
    assert "? for shortcuts" not in reply
    assert "────" not in reply
    assert reply == (
        "현재 배포 상태는 모두 정상입니다.\n\n"
        "• 테스트: 42개 전부 통과\n"
        "• API 서버: 200 OK\n"
        "---\n"
        "> 참고: 다음 릴리스는 내일 예정입니다."
    )


def test_extract_hc_reply_without_prompt_marker_uses_before_diff() -> None:
    before = """\
  첫 번째 턴 완료.

────────────────────────────────────────────────────
>
────────────────────────────────────────────────────
? for shortcuts
"""
    after = """\
  첫 번째 턴 완료.

────────────────────────────────────────────────────
> 빌드 로그 확인해줘

● Ran (npm run build
  --workspace=app) (ctrl+o to expand)

○ Thought for 6s, 180 tokens

  빌드 에러 없이 완료되었습니다.
  1. 타입 체크 통과
  2. 번들 생성 완료

────────────────────────────────────────────────────
>
────────────────────────────────────────────────────
? for shortcuts
"""
    reply = hb.extract_hc_reply(before, after)
    assert reply == "빌드 에러 없이 완료되었습니다.\n1. 타입 체크 통과\n2. 번들 생성 완료"


def test_extract_hc_reply_strips_ansi_and_picks_newest_duplicate_prompt() -> None:
    before = (
        "\x1b[90m────────────────────────────\x1b[0m\n"
        "> [peers-bridge · CEO] 상태\n\n"
        "  구버전 응답입니다.\n"
    )
    after = (
        before
        + "\n\x1b[90m────────────────────────────\x1b[0m\n"
        + "> [peers-bridge · CEO] 상태\n\n"
        + "\x1b[2m▸ Thought for 2s, 90 tokens\x1b[0m\n\n"
        + "  최신 상태: 정상 동작 중\n\n"
        + "────────────────────────────\n"
        + ">\n"
        + "? for shortcuts\n"
    )
    reply = hb.extract_hc_reply(
        before,
        after,
        prompt_marker="[peers-bridge · CEO]",
        prompt_text="[peers-bridge · CEO] 상태",
    )
    assert reply == "최신 상태: 정상 동작 중"


def test_extract_hc_reply_multiline_prompt_with_attachments_and_unchanged_screen() -> None:
    prompt = "[peers-bridge · CEO] 이 파일 봐줘\n첨부파일:\n- /tmp/a.log (a.log)"
    before = "  기존 출력\n────────────\n>\n? for shortcuts\n"
    after = (
        "  기존 출력\n\n"
        "────────────────────────────\n"
        "> [peers-bridge · CEO] 이 파일 봐줘\n"
        "  첨부파일:\n"
        "  - /tmp/a.log (a.log)\n\n"
        "▸ Thought for 3s, 100 tokens\n\n"
        "  로그 분석 결과 OOM 에러가 1건 있습니다.\n\n"
        "────────────────────────────\n>\n? for shortcuts\n"
    )
    reply = hb.extract_hc_reply(before, after, prompt_marker="[peers-bridge · CEO]", prompt_text=prompt)
    assert reply == "로그 분석 결과 OOM 에러가 1건 있습니다."
    assert hb.extract_hc_reply(before, before) == ""


def test_extract_hc_reply_strips_explored_more_actions_and_steps_checklist_keeping_final_output_only() -> None:
    before = "  이전 응답\n────────────────────────────\n>\n? for shortcuts\n"
    after = """\
  이전 응답
────────────────────────────
> [peers-bridge · CEO] 앱에서 봇끼리 대화도 푸시 알림으로 오는거 제외

  먼저 알림 필터 코드를 확인해 보겠습니다.

● Explored 1 file (HubAlertService.kt)
… 31 more actions (15 reads, 16 commands: 1 failed) …
⡿  0/4 steps · Reading file...
     ○ Exclude bot-to-bot messages from app push alerts
     ○ Add unit tests and verify all suites
     ○ Release v0.4.9 and deploy hub if needed

  봇끼리 주고받는 대화(peer: 방 · 봇→봇 직접 메시지 · 그룹 내 봇 릴레이)를 앱 푸시 알림과 미읽음 배지 모두에서 완전히 제외해 v0.4.9로 반영했습니다.

  핵심 변경 및 검증

  • 모바일 포그라운드 알림 · 미읽음 배지 (hub_controller.dart): isBotToBotMessage() 가드 추가
  • Android 백그라운드 푸시 서비스 (HubAlertService.kt): peer: 방 및 봇 수신 차단

  진행 중

  • v0.4.9 Android APK + Play Store AAB 빌드(47726917982) 진행 중

────────────────────────────
>
────────────────────────────
? for shortcuts
"""
    reply = hb.extract_hc_reply(
        before,
        after,
        prompt_marker="[peers-bridge · CEO]",
        prompt_text="[peers-bridge · CEO] 앱에서 봇끼리 대화도 푸시 알림으로 오는거 제외",
    )
    assert "Explored 1 file" not in reply
    assert "more actions" not in reply
    assert "0/4 steps" not in reply
    assert "Exclude bot-to-bot messages" not in reply
    assert "먼저 알림 필터 코드를 확인해 보겠습니다" not in reply
    assert reply.startswith("봇끼리 주고받는 대화(peer: 방")
    assert "• 모바일 포그라운드 알림" in reply
    assert "• v0.4.9 Android APK + Play Store AAB 빌드(47726917982) 진행 중" in reply


def test_extract_hc_reply_preserves_answer_if_trailing_steps_appear_after_final_prose() -> None:
    before = "────────────────────────────\n>\n? for shortcuts\n"
    after = """\
────────────────────────────
> [peers-bridge · CEO] 확인해줘

  확인 완료했습니다. 모든 테스트가 통과했습니다.

✓  4/4 steps
     ✓ Inspect code
     ✓ Run tests

────────────────────────────
>
? for shortcuts
"""
    reply = hb.extract_hc_reply(
        before,
        after,
        prompt_marker="[peers-bridge · CEO]",
        prompt_text="[peers-bridge · CEO] 확인해줘",
    )
    assert reply == "확인 완료했습니다. 모든 테스트가 통과했습니다."


# ---------------------------------------------------------------------------
# 2. Busy-guard tests
# ---------------------------------------------------------------------------


def _make_worker(
    fake_broker: FakeBrokerServer,
    tmp_path: Path,
    *,
    session: hb.SessionConfig,
    hc_runner_fn: Any,
    agy_runner_fn: Any = None,
    busy_policy: str = "queue",
    coalesce_sec: float = 0.0,
    queue_ack: bool = False,
) -> hb.HerdrSessionWorker:
    hub = hb.HubClient(fake_broker.url, "tok-123")
    hc = hb.HcRunner("hc", runner=hc_runner_fn)
    agy = hb.AgyRunner("agy", runner=agy_runner_fn or (lambda *a, **kw: subprocess.CompletedProcess(a[0], 0, "", "")))
    store = hb.StateStore(tmp_path / "state")
    worker = hb.HerdrSessionWorker(
        session,
        hub=hub,
        hc=hc,
        agy=agy,
        state_store=store,
        attachments_dir=tmp_path / "attachments",
        timeout_sec=30.0,
        busy_policy=busy_policy,
        coalesce_sec=coalesce_sec,
        queue_ack=queue_ack,
    )
    worker.ensure_registered()
    return worker


def test_busy_guard_rejects_human_message_when_terminal_working(
    fake_broker: FakeBrokerServer, tmp_path: Path
) -> None:
    hc_calls: list[list[str]] = []

    def fake_hc(cmd: list[str], **_kwargs: Any) -> subprocess.CompletedProcess[str]:
        hc_calls.append(list(cmd))
        if cmd[1] == "ls":
            payload = {
                "terminals": [
                    {
                        "address": "cli-host",
                        "agent": "antigravity",
                        "cwd": str(tmp_path),
                        "state": "live",
                        "status": "working",
                        "turn": 1647,
                    }
                ]
            }
            return subprocess.CompletedProcess(cmd, 0, json.dumps(payload), "")
        raise AssertionError(f"Unexpected hc call while busy: {cmd}")

    worker = _make_worker(
        fake_broker,
        tmp_path,
        session=hb.SessionConfig(alias="OpsLead", terminal="cli-host", cwd=str(tmp_path)),
        hc_runner_fn=fake_hc,
        busy_policy="reject",
    )

    msg = {
        "id": 101,
        "from_id": "ceo-peer",
        "from_alias": "CEO",
        "from_kind": "peer",
        "from_role": "human",
        "room_id": "room-ops",
        "text": "지금 상태 어때?",
    }
    outcome = worker.handle_message(msg)

    assert outcome == "busy_rejected"
    assert not any(c[1] == "send" for c in hc_calls)
    assert 101 in fake_broker.delivered_ids
    assert len(fake_broker.sent_messages) == 1
    sent = fake_broker.sent_messages[0]
    assert sent["to_id"] == "ceo-peer"
    assert sent["room_id"] == "room-ops"
    assert sent["reply_to_id"] == 101
    assert sent["text"] == (
        "⏳ [OpsLead] 현재 터미널(cli-host)에서 다른 작업 진행 중이라 바로 받기 어렵습니다. "
        "작업이 끝나면 다시 보내주세요 (바로 보내려면 앞에 !! 입력 · prefix with !! to force)."
    )


def test_busy_guard_defers_non_human_peer_message_without_spam(
    fake_broker: FakeBrokerServer, tmp_path: Path
) -> None:
    def fake_hc(cmd: list[str], **_kwargs: Any) -> subprocess.CompletedProcess[str]:
        if cmd[1] == "ls":
            return subprocess.CompletedProcess(
                cmd,
                0,
                json.dumps({"terminals": [{"address": "cli-host", "state": "live", "status": "working"}]}),
                "",
            )
        raise AssertionError(f"Should not invoke {cmd}")

    worker = _make_worker(
        fake_broker,
        tmp_path,
        session=hb.SessionConfig(alias="OpsLead", terminal="cli-host", cwd=str(tmp_path)),
        hc_runner_fn=fake_hc,
        busy_policy="reject",
    )
    msg = {
        "id": 102,
        "from_id": "bot-peer",
        "from_alias": "OtherBot",
        "from_kind": "peer",
        "from_role": "peer",
        "room_id": "room-ops",
        "text": "배치 완료 알림",
    }
    outcome = worker.handle_message(msg)
    assert outcome == "busy_deferred"
    assert 102 not in fake_broker.delivered_ids
    assert fake_broker.sent_messages == []


@pytest.mark.parametrize(
    ("raw_text", "expected"),
    [
        ("!!hello", (True, "hello")),
        ("!! hello", (True, "hello")),
        ("!! 안녕", (True, "안녕")),
        ("!!메시지", (True, "메시지")),
        ("  !!  메시지 ", (True, "메시지")),
        ("!!", (True, "")),
        ("!!   ", (True, "")),
        ("!안녕", (False, "!안녕")),
        ("!help", (False, "!help")),
        ("!", (False, "!")),
        ("!강제 긴급 확인해줘", (True, "긴급 확인해줘")),
        ("!force urgent check", (True, "urgent check")),
        ("!FORCE urgent check", (True, "urgent check")),
        ("/force urgent check", (True, "urgent check")),
        ("/queue 긴급 확인해줘", (True, "긴급 확인해줘")),
        ("!forceful text", (False, "!forceful text")),
        ("normal !! text", (False, "normal !! text")),
    ],
)
def test_strip_force_prefix_variants(raw_text: str, expected: tuple[bool, str]) -> None:
    assert hb.strip_force_prefix(raw_text) == expected


@pytest.mark.parametrize(
    "raw_text",
    [
        "!!긴급 확인해줘",
        "!! 긴급 확인해줘",
        "!강제 긴급 확인해줘",
        "!force 긴급 확인해줘",
        "/force 긴급 확인해줘",
        "/queue 긴급 확인해줘",
    ],
)
def test_busy_guard_allows_force_override(
    fake_broker: FakeBrokerServer, tmp_path: Path, raw_text: str
) -> None:
    hc_calls: list[list[str]] = []
    read_count = 0

    def fake_hc(cmd: list[str], **_kwargs: Any) -> subprocess.CompletedProcess[str]:
        nonlocal read_count
        hc_calls.append(list(cmd))
        sub = cmd[1]
        if sub == "ls":
            return subprocess.CompletedProcess(
                cmd,
                0,
                json.dumps({"terminals": [{"address": "cli-host", "state": "live", "status": "working"}]}),
                "",
            )
        if sub == "read":
            read_count += 1
            if read_count == 1:
                return subprocess.CompletedProcess(cmd, 0, "  이전 출력\n────────\n>\n? for shortcuts\n", "")
            return subprocess.CompletedProcess(
                cmd,
                0,
                (
                    "  이전 출력\n\n"
                    "────────────\n"
                    "> [peers-bridge · CEO] 긴급 확인해줘\n\n"
                    "○ Thought for 2s, 80 tokens\n\n"
                    "  긴급 확인 완료했습니다.\n"
                    "────────────\n>\n? for shortcuts\n"
                ),
                "",
            )
        if sub in ("send", "wait"):
            return subprocess.CompletedProcess(cmd, 0, "", "")
        raise AssertionError(f"Unexpected hc command: {cmd}")

    worker = _make_worker(
        fake_broker,
        tmp_path,
        session=hb.SessionConfig(alias="OpsLead", terminal="cli-host", cwd=str(tmp_path)),
        hc_runner_fn=fake_hc,
        busy_policy="reject",
    )
    msg = {
        "id": 103,
        "from_id": "dashboard",
        "from_alias": "CEO",
        "from_kind": "system",
        "room_id": "room-urgent",
        "text": raw_text,
    }
    outcome = worker.handle_message(msg)
    assert outcome == "dispatched_hc"
    send_cmds = [c for c in hc_calls if c[1] == "send"]
    assert len(send_cmds) == 1
    assert send_cmds[0][2] == "cli-host"
    assert send_cmds[0][3] == "[peers-bridge · CEO] 긴급 확인해줘"
    assert any(c[1] == "wait" and c[2] == "cli-host" for c in hc_calls)
    assert fake_broker.sent_messages[-1]["text"] == "긴급 확인 완료했습니다."
    assert fake_broker.sent_messages[-1]["room_id"] == "room-urgent"
    assert fake_broker.sent_messages[-1]["reply_to_id"] == 103


def test_default_queue_policy_queues_into_busy_coding_agent_and_accepts_when_only_children_working(
    fake_broker: FakeBrokerServer, tmp_path: Path
) -> None:
    hc_calls: list[list[str]] = []
    read_count = 0
    main_status = "working"

    def fake_hc(cmd: list[str], **_kwargs: Any) -> subprocess.CompletedProcess[str]:
        nonlocal read_count
        hc_calls.append(list(cmd))
        sub = cmd[1]
        if sub == "ls":
            return subprocess.CompletedProcess(
                cmd,
                0,
                json.dumps(
                    {
                        "terminals": [
                            {"address": "cli-host", "state": "live", "status": main_status},
                            {"address": "t6xp", "state": "live", "parent": "cli-host", "name": "worker-1"},
                        ]
                    }
                ),
                "",
            )
        if sub == "read":
            read_count += 1
            if read_count % 2 == 1:
                return subprocess.CompletedProcess(cmd, 0, "  이전\n────────\n>\n? for shortcuts\n", "")
            return subprocess.CompletedProcess(
                cmd,
                0,
                "  이전\n\n────────────\n> [peers-bridge · CEO] 확인\n\n  답변 완료\n────────────\n>\n? for shortcuts\n",
                "",
            )
        return subprocess.CompletedProcess(cmd, 0, "", "")

    worker = _make_worker(
        fake_broker,
        tmp_path,
        session=hb.SessionConfig(alias="OpsLead", terminal="cli-host", cwd=str(tmp_path)),
        hc_runner_fn=fake_hc,
    )
    # 1) Default busy_policy='queue' + queue_ack=False: main terminal working -> injects cleanly
    #    via hc send without noisy `입력 대기열에 전달했습니다` chat bubble, and delivers final reply.
    out1 = worker.handle_message(
        {
            "id": 104,
            "from_id": "ceo-peer",
            "from_alias": "CEO",
            "from_role": "human",
            "room_id": "direct:ops",
            "text": "확인",
        }
    )
    assert out1 == "dispatched_hc"
    assert not any("입력 대기열에 전달했습니다" in m["text"] for m in fake_broker.sent_messages)
    assert fake_broker.sent_messages[-1]["text"] == "답변 완료"

    # 1b) Opt-in queue_ack=True still sends the queued ack bubble when terminal is busy.
    worker.queue_ack = True
    fake_broker.sent_messages.clear()
    out1b = worker.handle_message(
        {
            "id": 1041,
            "from_id": "ceo-peer",
            "from_alias": "CEO",
            "from_role": "human",
            "room_id": "direct:ops",
            "text": "확인",
        }
    )
    assert out1b == "dispatched_hc"
    assert any("입력 대기열에 전달했습니다" in m["text"] for m in fake_broker.sent_messages)
    assert fake_broker.sent_messages[-1]["text"] == "답변 완료"
    worker.queue_ack = False

    # 2) Only child worker running while main terminal is done -> status reports '메인 입력 가능' and no busy notice.
    main_status = "done"
    fake_broker.sent_messages.clear()
    worker.sync_terminal_status()
    assert "메인 입력 가능" in fake_broker.activities[-1]["activity_detail"]
    out2 = worker.handle_message(
        {
            "id": 105,
            "from_id": "ceo-peer",
            "from_alias": "CEO",
            "from_role": "human",
            "room_id": "direct:ops",
            "text": "확인",
        }
    )
    assert out2 == "dispatched_hc"
    assert not any("입력 대기열에 전달했습니다" in m["text"] for m in fake_broker.sent_messages)
    assert fake_broker.sent_messages[-1]["text"] == "답변 완료"


def test_async_poll_once_default_queue_policy_injects_without_force_prefix(
    fake_broker: FakeBrokerServer,
    tmp_path: Path,
) -> None:
    """Regression: async poll_once() must NOT reject with `!!` notice under default busy_policy='queue'."""
    hc_sent: list[str] = []

    def fake_hc(cmd: list[str], **_kwargs: Any) -> subprocess.CompletedProcess[str]:
        sub = cmd[1]
        if sub == "ls":
            return subprocess.CompletedProcess(
                cmd,
                0,
                stdout=json.dumps({"terminals": [{"address": "t4kw", "state": "live", "status": "working"}]}),
                stderr="",
            )
        if sub == "send":
            hc_sent.append(cmd[-1])
            return subprocess.CompletedProcess(cmd, 0, stdout="sent", stderr="")
        return subprocess.CompletedProcess(cmd, 0, stdout="", stderr="")

    worker = _make_worker(
        fake_broker,
        tmp_path,
        session=hb.SessionConfig(alias="Lead", terminal="t4kw", cwd=str(tmp_path)),
        hc_runner_fn=fake_hc,
    )
    assert worker.busy_policy == "queue"
    # Simulate an active in-flight turn waiting on hc wait.
    with worker._state_lock:
        worker._dispatching = True
        worker._dispatching_live = True

    fake_broker.inbox[worker.peer_id] = [
        {
            "id": 209,
            "from_id": "ceo-peer",
            "from_alias": "CEO",
            "from_role": "human",
            "room_id": "direct:lead",
            "text": "앱별이 아니고 봇별",
        }
    ]

    handled = worker.poll_once(async_dispatch=True)
    assert handled == 1

    deadline = time.monotonic() + 2.0
    while time.monotonic() < deadline and (not hc_sent or 209 not in fake_broker.delivered_ids):
        time.sleep(0.02)

    assert len(hc_sent) == 1
    assert "앱별이 아니고 봇별" in hc_sent[0]
    assert not any("prefix with !!" in m["text"] for m in fake_broker.sent_messages)
    # Clean Queue UX: no noisy queue ack bubble by default (queue_ack=False).
    assert not any("입력 대기열에 전달했습니다" in m["text"] for m in fake_broker.sent_messages)
    assert len(worker._followup_pending_msgs) == 1


# ---------------------------------------------------------------------------
# 3. Live hc dispatch end-to-end (attachments + hc send -> hc wait -> hc read -> reply)
# ---------------------------------------------------------------------------


def test_live_hc_dispatch_full_flow_with_attachments_and_activity(
    fake_broker: FakeBrokerServer, tmp_path: Path
) -> None:
    fake_broker.attachments["att-77"] = b"ERROR: port already in use\n"
    events: list[str] = []
    sent_prompts: list[str] = []
    read_calls = 0

    def fake_hc(cmd: list[str], **_kwargs: Any) -> subprocess.CompletedProcess[str]:
        nonlocal read_calls
        sub = cmd[1]
        events.append(sub)
        if sub == "ls":
            return subprocess.CompletedProcess(
                cmd,
                0,
                json.dumps(
                    {
                        "terminals": [
                            {
                                "address": "t4kw",
                                "agent": "antigravity",
                                "cwd": str(tmp_path),
                                "state": "live",
                                "status": "done",
                                "turn": 55,
                            }
                        ]
                    }
                ),
                "",
            )
        if sub == "read":
            read_calls += 1
            if read_calls == 1:
                return subprocess.CompletedProcess(cmd, 0, "  이전 로그 끝\n──────────\n>\n? for shortcuts\n", "")
            return subprocess.CompletedProcess(
                cmd,
                0,
                (
                    "  이전 로그 끝\n\n"
                    "────────────────────\n"
                    f"> {sent_prompts[-1]}\n\n"
                    "● Ran (cat /tmp/error.log) (ctrl+o to expand)\n\n"
                    "▸ Thought for 5s, 190 tokens\n\n"
                    "  포트 충돌 원인 확인했습니다. 7899 포트를 정리하면 됩니다.\n\n"
                    "────────────────────\n>\n? for shortcuts\n"
                ),
                "",
            )
        if sub == "send":
            sent_prompts.append(cmd[3])
            return subprocess.CompletedProcess(cmd, 0, "", "")
        if sub == "wait":
            assert "--timeout" in cmd
            return subprocess.CompletedProcess(cmd, 0, "", "")
        raise AssertionError(f"Unexpected cmd: {cmd}")

    worker = _make_worker(
        fake_broker,
        tmp_path,
        session=hb.SessionConfig(alias="BridgeDev", terminal="t4kw", cwd=str(tmp_path)),
        hc_runner_fn=fake_hc,
    )
    events.clear()

    fake_broker.inbox[worker.peer_id] = [
        {
            "id": 201,
            "from_id": "ceo-id",
            "from_alias": "CEO",
            "from_kind": "peer",
            "from_role": "human",
            "room_id": "room-dev",
            "text": "첨부 에러 로그 확인해줘",
            "attachments": [{"id": "att-77", "name": "../../error.log", "mime": "text/plain", "size": 27}],
        }
    ]

    handled = worker.poll_once()
    assert handled == 1
    assert events == ["ls", "read", "send", "wait", "read"]

    # Attachment was safely downloaded with sanitized basename & Bearer auth.
    downloaded = tmp_path / "attachments" / "201" / "error.log"
    assert downloaded.is_file()
    assert downloaded.read_bytes() == b"ERROR: port already in use\n"
    assert str(downloaded.resolve()) in sent_prompts[0]
    assert "[peers-bridge · CEO] 첨부 에러 로그 확인해줘" in sent_prompts[0]
    assert all(h == "Bearer tok-123" for h in fake_broker.auth_headers_seen)

    # Message marked delivered & reply sent with exact room/reply_to routing.
    assert 201 in fake_broker.delivered_ids
    assert len(fake_broker.sent_messages) == 1
    reply = fake_broker.sent_messages[0]
    assert reply["from_id"] == worker.peer_id
    assert reply["to_id"] == "ceo-id"
    assert reply["room_id"] == "room-dev"
    assert reply["reply_to_id"] == 201
    assert reply["text"] == "포트 충돌 원인 확인했습니다. 7899 포트를 정리하면 됩니다."

    # Activity transitioned working -> idle.
    states = [a["activity"] for a in fake_broker.activities]
    assert states[0] == "working"
    assert states[-1] == "idle"


# ---------------------------------------------------------------------------
# 4. Closed-terminal automatic `agy --resume` / `--continue` fallback tests
# ---------------------------------------------------------------------------


def test_closed_terminal_fallback_runs_agy_resume_in_cwd(
    fake_broker: FakeBrokerServer, tmp_path: Path
) -> None:
    workdir = tmp_path / "project-alpha"
    workdir.mkdir()
    agy_calls: list[tuple[list[str], str | None]] = []

    def fake_hc(cmd: list[str], **_kwargs: Any) -> subprocess.CompletedProcess[str]:
        if cmd[1] == "ls":
            # Terminal t999 is closed (absent from live terminals).
            return subprocess.CompletedProcess(cmd, 0, json.dumps({"terminals": []}), "")
        raise AssertionError(f"Should not call hc {cmd[1]} when terminal is closed")

    def fake_agy(cmd: list[str], **kwargs: Any) -> subprocess.CompletedProcess[str]:
        agy_calls.append((list(cmd), kwargs.get("cwd")))
        return subprocess.CompletedProcess(cmd, 0, "\n  재개해서 PR #18 리뷰 완료했습니다.\n", "")

    worker = _make_worker(
        fake_broker,
        tmp_path,
        session=hb.SessionConfig(
            alias="AlphaAgent",
            terminal="t999",
            cwd=str(workdir),
            conversation_id="conv-abc-123",
            summary="Alpha 코딩 에이전트",
        ),
        hc_runner_fn=fake_hc,
        agy_runner_fn=fake_agy,
    )

    # Peer registered with closed-terminal suffix.
    assert fake_broker.peers[worker.peer_id]["summary"] == "Alpha 코딩 에이전트 (대기 · 자동 재개 가능)"

    msg = {
        "id": 301,
        "from_id": "ceo-id",
        "from_alias": "CEO",
        "from_kind": "peer",
        "from_role": "human",
        "room_id": "room-alpha",
        "text": "PR #18 리뷰 진행해줘",
    }
    outcome = worker.handle_message(msg)
    assert outcome == "dispatched_agy"
    assert len(agy_calls) == 1
    cmd, run_cwd = agy_calls[0]
    assert cmd == [
        "agy",
        "--resume",
        "conv-abc-123",
        "-p",
        "[peers-bridge · CEO] PR #18 리뷰 진행해줘",
        "--output-format",
        "text",
    ]
    assert run_cwd == str(workdir)
    assert 301 in fake_broker.delivered_ids
    assert len(fake_broker.sent_messages) == 1
    reply = fake_broker.sent_messages[0]
    assert reply["to_id"] == "ceo-id"
    assert reply["room_id"] == "room-alpha"
    assert reply["reply_to_id"] == 301
    assert reply["text"] == "재개해서 PR #18 리뷰 완료했습니다."
    assert fake_broker.activities[-1]["activity"] == "idle"


def test_closed_terminal_fallback_uses_continue_without_conversation_id(
    fake_broker: FakeBrokerServer, tmp_path: Path
) -> None:
    workdir = tmp_path / "project-beta"
    workdir.mkdir()
    agy_cmds: list[list[str]] = []

    def fake_hc(cmd: list[str], **_kwargs: Any) -> subprocess.CompletedProcess[str]:
        return subprocess.CompletedProcess(cmd, 0, json.dumps({"terminals": []}), "")

    def fake_agy(cmd: list[str], **_kwargs: Any) -> subprocess.CompletedProcess[str]:
        agy_cmds.append(list(cmd))
        return subprocess.CompletedProcess(cmd, 0, "계속 이어서 처리했습니다.\n", "")

    worker = _make_worker(
        fake_broker,
        tmp_path,
        session=hb.SessionConfig(alias="BetaAgent", terminal="t888", cwd=str(workdir), conversation_id=""),
        hc_runner_fn=fake_hc,
        agy_runner_fn=fake_agy,
    )
    outcome = worker.handle_message(
        {
            "id": 302,
            "from_id": "ceo-id",
            "from_alias": "CEO",
            "from_kind": "system",
            "room_id": "room-beta",
            "text": "이어서 해줘",
        }
    )
    assert outcome == "dispatched_agy"
    assert agy_cmds == [
        ["agy", "--continue", "-p", "[peers-bridge · CEO] 이어서 해줘", "--output-format", "text"]
    ]
    assert fake_broker.sent_messages[-1]["text"] == "계속 이어서 처리했습니다."


# ---------------------------------------------------------------------------
# 5. State persistence, config parsing, env loading, status sync & parallelism
# ---------------------------------------------------------------------------


def test_peer_id_persisted_and_reused_across_restarts(
    fake_broker: FakeBrokerServer, tmp_path: Path
) -> None:
    def fake_hc(cmd: list[str], **_kwargs: Any) -> subprocess.CompletedProcess[str]:
        return subprocess.CompletedProcess(
            cmd, 0, json.dumps({"terminals": [{"address": "t4kw", "state": "live", "status": "done"}]}), ""
        )

    state_dir = tmp_path / "herdr-state"
    sess = hb.SessionConfig(alias="DevSession", terminal="t4kw", cwd=str(tmp_path), summary="Dev")

    hub = hb.HubClient(fake_broker.url, "tok-123")
    hc = hb.HcRunner("hc", runner=fake_hc)
    agy = hb.AgyRunner("agy")

    w1 = hb.HerdrSessionWorker(sess, hub=hub, hc=hc, agy=agy, state_store=hb.StateStore(state_dir))
    pid1 = w1.ensure_registered()
    assert (state_dir / "state.json").is_file()

    # Simulate daemon restart with fresh StateStore and worker instance.
    w2 = hb.HerdrSessionWorker(sess, hub=hub, hc=hc, agy=agy, state_store=hb.StateStore(state_dir))
    pid2 = w2.ensure_registered()
    assert pid2 == pid1
    register_calls = [r for r in fake_broker.requests if r["path"] == "/register"]
    assert len(register_calls) == 1


def test_sync_terminal_status_updates_activity_and_summary_on_transitions(
    fake_broker: FakeBrokerServer, tmp_path: Path
) -> None:
    def fake_hc(cmd: list[str], **_kwargs: Any) -> subprocess.CompletedProcess[str]:
        return subprocess.CompletedProcess(
            cmd, 0, json.dumps({"terminals": [{"address": "cli-host", "state": "live", "status": "done"}]}), ""
        )

    worker = _make_worker(
        fake_broker,
        tmp_path,
        session=hb.SessionConfig(alias="Ops", terminal="cli-host", summary="운영 세션"),
        hc_runner_fn=fake_hc,
    )

    # Live + working -> pushes working once, not duplicated on repeat tick.
    live_working = [{"address": "cli-host", "state": "live", "status": "working"}]
    worker.sync_terminal_status(live_working)
    worker.sync_terminal_status(live_working)
    assert len(fake_broker.activities) == 1
    assert fake_broker.activities[-1]["activity"] == "working"

    # Terminal closes -> pushes idle + updates summary with closed suffix.
    worker.sync_terminal_status([])
    assert fake_broker.activities[-1]["activity"] == "idle"
    assert fake_broker.summaries[-1]["summary"] == "운영 세션 (대기 · 자동 재개 가능)"

    # Terminal reopens -> restores base summary.
    worker.sync_terminal_status([{"address": "cli-host", "state": "live", "status": "done"}])
    assert fake_broker.summaries[-1]["summary"] == "운영 세션"


def test_config_formats_and_env_file_loading(tmp_path: Path, monkeypatch: pytest.MonkeyPatch) -> None:
    arr_cfg = tmp_path / "arr.json"
    arr_cfg.write_text(
        json.dumps([{"alias": "A", "terminal": "t1", "cwd": "/tmp", "conversation_id": "c1"}]),
        encoding="utf-8",
    )
    obj_cfg = tmp_path / "obj.json"
    obj_cfg.write_text(
        json.dumps({"sessions": [{"alias": "B", "terminal": "t2", "summary": "S2"}]}),
        encoding="utf-8",
    )
    s1 = hb.load_sessions_config(arr_cfg)
    s2 = hb.load_sessions_config(obj_cfg)
    assert len(s1) == 1 and s1[0].alias == "A" and s1[0].conversation_id == "c1"
    assert len(s2) == 1 and s2[0].alias == "B" and s2[0].summary == "S2"

    env_file = tmp_path / "bridge.env"
    env_file.write_text(
        "# comment\n"
        "CLAUDE_PEERS_BROKER_URL='https://hub.example.com'\n"
        "export CLAUDE_PEERS_HUB_TOKEN=\"secret-xyz\"\n",
        encoding="utf-8",
    )
    monkeypatch.delenv("CLAUDE_PEERS_BROKER_URL", raising=False)
    monkeypatch.delenv("CLAUDE_PEERS_HUB_TOKEN", raising=False)
    hb.load_env_file(env_file)
    assert os.environ["CLAUDE_PEERS_BROKER_URL"] == "https://hub.example.com"
    assert os.environ["CLAUDE_PEERS_HUB_TOKEN"] == "secret-xyz"


def test_two_sessions_run_concurrently_without_blocking(
    fake_broker: FakeBrokerServer, tmp_path: Path
) -> None:
    barrier = threading.Barrier(2, timeout=3.0)
    both_entered = threading.Event()

    def fake_hc(cmd: list[str], **_kwargs: Any) -> subprocess.CompletedProcess[str]:
        sub = cmd[1]
        if sub == "ls":
            return subprocess.CompletedProcess(
                cmd,
                0,
                json.dumps(
                    {
                        "terminals": [
                            {"address": "t4kw", "state": "live", "status": "done"},
                            {"address": "cli-host", "state": "live", "status": "done"},
                        ]
                    }
                ),
                "",
            )
        if sub == "wait":
            # Both workers must reach `hc wait` simultaneously to pass the barrier.
            barrier.wait()
            both_entered.set()
            return subprocess.CompletedProcess(cmd, 0, "", "")
        if sub == "read":
            return subprocess.CompletedProcess(cmd, 0, "  완료!\n────\n>\n? for shortcuts\n", "")
        return subprocess.CompletedProcess(cmd, 0, "", "")

    hub = hb.HubClient(fake_broker.url, "tok-123")
    hc = hb.HcRunner("hc", runner=fake_hc)
    agy = hb.AgyRunner("agy")
    store = hb.StateStore(tmp_path / "state")

    w_a = hb.HerdrSessionWorker(hb.SessionConfig(alias="S1", terminal="t4kw"), hub=hub, hc=hc, agy=agy, state_store=store)
    w_b = hb.HerdrSessionWorker(hb.SessionConfig(alias="S2", terminal="cli-host"), hub=hub, hc=hc, agy=agy, state_store=store)
    w_a.ensure_registered()
    w_b.ensure_registered()

    t1 = threading.Thread(
        target=w_a.handle_message,
        args=({"id": 401, "from_id": "ceo", "from_alias": "CEO", "from_kind": "system", "text": "작업 1"},),
    )
    t2 = threading.Thread(
        target=w_b.handle_message,
        args=({"id": 402, "from_id": "ceo", "from_alias": "CEO", "from_kind": "system", "text": "작업 2"},),
    )
    t1.start()
    t2.start()
    t1.join(timeout=5.0)
    t2.join(timeout=5.0)

    assert both_entered.is_set()
    assert len(fake_broker.sent_messages) == 2


def test_sse_wakeup_triggers_worker_wake_event(
    fake_broker: FakeBrokerServer, tmp_path: Path
) -> None:
    def fake_hc(cmd: list[str], **_kwargs: Any) -> subprocess.CompletedProcess[str]:
        return subprocess.CompletedProcess(
            cmd, 0, json.dumps({"terminals": [{"address": "t4kw", "state": "live", "status": "done"}]}), ""
        )

    worker = _make_worker(
        fake_broker,
        tmp_path,
        session=hb.SessionConfig(alias="SsePeer", terminal="t4kw"),
        hc_runner_fn=fake_hc,
    )
    worker._wake_event.clear()
    t = threading.Thread(target=worker._sse_loop, daemon=True)
    t.start()
    try:
        assert worker._wake_event.wait(timeout=2.0)
    finally:
        worker.stop(unregister=True)
        t.join(timeout=2.0)
    assert fake_broker.peers[worker.peer_id or "peer-1"]["status"] == "offline"


def test_host_grouped_registration_registers_parent_host_and_child_sessions(
    fake_broker: FakeBrokerServer, tmp_path: Path
) -> None:
    cfg = tmp_path / "herdr-sessions.json"
    cfg.write_text(
        json.dumps(
            {
                "host_name": "Herdr-Mac",
                "host_summary": "Mac 세션 호스트",
                "sessions": [
                    {"alias": "peers-bridge 리드", "terminal": "t4kw", "cwd": str(tmp_path)},
                    {"alias": "cli-host 런타임 리드", "terminal": "cli-host", "cwd": str(tmp_path)},
                ],
            },
            ensure_ascii=False,
        ),
        encoding="utf-8",
    )
    host_name, host_summary, sessions = hb.load_herdr_config(cfg)
    assert host_name == "Herdr-Mac"
    assert host_summary == "Mac 세션 호스트"
    assert len(sessions) == 2

    daemon = hb.HerdrBridgeDaemon(
        sessions,
        broker_url=fake_broker.url,
        broker_auth=fake_broker.expected_token,
        state_dir=tmp_path / "state",
        attachments_dir=tmp_path / "att",
        host_name=host_name,
        host_summary=host_summary,
    )
    daemon.hc._run = lambda cmd, **_kw: subprocess.CompletedProcess(
        cmd,
        0,
        json.dumps(
            {
                "terminals": [
                    {"address": "t4kw", "state": "live", "status": "done"},
                    {"address": "cli-host", "state": "live", "status": "done"},
                ]
            }
        ),
        "",
    )
    host_id = daemon.ensure_host_registered()
    assert host_id
    registers = [r["body"] for r in fake_broker.requests if r.get("path") == "/register"]
    host_reg = next(r for r in registers if r.get("logical_name") == "Herdr-Mac")
    assert host_reg["kind"] == "openbot-host"
    assert len(host_reg["agents"]) == 2

    child_ids = [w.ensure_registered(live=True) for w in daemon.workers]
    assert len(child_ids) == 2
    registers = [r["body"] for r in fake_broker.requests if r.get("path") == "/register"]
    child_regs = [r for r in registers if r.get("kind") == "openbot"]
    assert len(child_regs) == 2
    assert all(r.get("host_id") == host_id for r in child_regs)
    assert {r.get("agent_id") for r in child_regs} == {"t4kw", "cli-host"}


# ---------------------------------------------------------------------------
# 6. Proactive Follow-up Message Watcher tests
# ---------------------------------------------------------------------------


def test_followup_watcher_forwards_async_completion_after_running_to_waiting_transition(
    fake_broker: FakeBrokerServer, tmp_path: Path
) -> None:
    term_status = "done"
    read_calls = 0
    screen = (
        "  이전 로그\n"
        "────────────────────\n>\n? for shortcuts\n"
    )
    interim_screen = (
        "  이전 로그\n\n"
        "────────────────────\n"
        "> [peers-bridge · CEO] 5분짜리 CI 빌드 돌려줘\n\n"
        "▸ Thought for 3s, 110 tokens\n\n"
        "  CI 빌드를 백그라운드로 시작했습니다. 완료되면 바로 알려드릴게요.\n\n"
        "────────────────────\n>\n? for shortcuts\n"
    )
    completion_screen = (
        "  이전 로그\n\n"
        "────────────────────\n"
        "> [peers-bridge · CEO] 5분짜리 CI 빌드 돌려줘\n\n"
        "▸ Thought for 3s, 110 tokens\n\n"
        "  CI 빌드를 백그라운드로 시작했습니다. 완료되면 바로 알려드릴게요.\n\n"
        "● Ran (gh run watch 47562881370) (ctrl+o to expand)\n"
        "  ⎿ Run completed with conclusion: success\n\n"
        "▸ Thought for 4s, 140 tokens\n\n"
        "  ✅ CI 빌드 #47562881370 완료되었습니다!\n"
        "  • Android APK 업로드 성공\n\n"
        "────────────────────\n>\n? for shortcuts\n"
    )

    def fake_hc(cmd: list[str], **_kwargs: Any) -> subprocess.CompletedProcess[str]:
        nonlocal read_calls, screen
        sub = cmd[1]
        if sub == "ls":
            return subprocess.CompletedProcess(
                cmd,
                0,
                json.dumps({"terminals": [{"address": "t4kw", "state": "live", "status": term_status}]}),
                "",
            )
        if sub == "read":
            read_calls += 1
            return subprocess.CompletedProcess(cmd, 0, screen, "")
        if sub == "send":
            screen = interim_screen
            return subprocess.CompletedProcess(cmd, 0, "", "")
        if sub == "wait":
            return subprocess.CompletedProcess(cmd, 0, "", "")
        raise AssertionError(f"Unexpected cmd: {cmd}")

    worker = _make_worker(
        fake_broker,
        tmp_path,
        session=hb.SessionConfig(alias="BridgeDev", terminal="t4kw", cwd=str(tmp_path)),
        hc_runner_fn=fake_hc,
    )

    msg = {
        "id": 501,
        "from_id": "ceo-id",
        "from_alias": "CEO",
        "from_kind": "peer",
        "from_role": "human",
        "room_id": "room-ci",
        "text": "5분짜리 CI 빌드 돌려줘",
    }
    assert worker.handle_message(msg) == "dispatched_hc"
    assert len(fake_broker.sent_messages) == 1
    assert fake_broker.sent_messages[0]["text"] == "CI 빌드를 백그라운드로 시작했습니다. 완료되면 바로 알려드릴게요."
    assert worker.last_reply_target == {"to_id": "ceo-id", "room_id": "room-ci", "reply_to_id": 501}
    assert worker.last_forwarded_snapshot == interim_screen
    assert worker.last_forwarded_reply == "CI 빌드를 백그라운드로 시작했습니다. 완료되면 바로 알려드릴게요."
    assert worker.last_seen_state == "waiting"
    assert worker.last_activity_ts > 0

    # Tick 1: agent wakes up and is running -> updates state & broker activity, does NOT hc read or send.
    term_status = "working"
    reads_before_running = read_calls
    assert worker.check_followup_once() is None
    assert worker.last_seen_state == "running"
    assert fake_broker.activities[-1]["activity"] == "working"
    assert read_calls == reads_before_running
    assert len(fake_broker.sent_messages) == 1

    # Tick 2: agent finishes (running -> waiting) with completion prose -> forwards follow-up cleanly!
    term_status = "done"
    screen = completion_screen
    followup = worker.check_followup_once()
    assert followup == "✅ CI 빌드 #47562881370 완료되었습니다!\n• Android APK 업로드 성공"
    assert worker.last_seen_state == "waiting"
    assert fake_broker.activities[-1]["activity"] == "idle"
    assert len(fake_broker.sent_messages) == 2
    sent = fake_broker.sent_messages[1]
    assert sent["from_id"] == worker.peer_id
    assert sent["to_id"] == "ceo-id"
    assert sent["room_id"] == "room-ci"
    assert "reply_to_id" not in sent
    assert sent["text"] == followup
    assert worker.last_forwarded_snapshot == completion_screen
    assert worker.last_forwarded_reply == hb._normalize_reply_text(followup)

    # Tick 3: unchanged screen -> NEVER double-posts.
    assert worker.check_followup_once() is None
    assert len(fake_broker.sent_messages) == 2


def test_followup_watcher_detects_fast_wakeup_while_waiting_and_multiple_followups(
    fake_broker: FakeBrokerServer, tmp_path: Path
) -> None:
    screen_v1 = (
        "> [peers-bridge · CEO] 배포 진행해줘\n\n"
        "  1단계 빌드 시작했습니다.\n"
        "────────────────────\n>\n? for shortcuts\n"
    )
    screen_v2 = (
        "> [peers-bridge · CEO] 배포 진행해줘\n\n"
        "  1단계 빌드 시작했습니다.\n\n"
        "  2단계 빌드 완료, 이제 서버 배포합니다.\n"
        "────────────────────\n>\n? for shortcuts\n"
    )
    screen_v3 = (
        "> [peers-bridge · CEO] 배포 진행해줘\n\n"
        "  1단계 빌드 시작했습니다.\n\n"
        "  2단계 빌드 완료, 이제 서버 배포합니다.\n\n"
        "  3단계 프로덕션 배포까지 모두 완료했습니다.\n"
        "────────────────────\n>\n? for shortcuts\n"
    )
    current_screen = "  초기 화면\n────────\n>\n? for shortcuts\n"

    def fake_hc(cmd: list[str], **_kwargs: Any) -> subprocess.CompletedProcess[str]:
        nonlocal current_screen
        sub = cmd[1]
        if sub == "ls":
            return subprocess.CompletedProcess(
                cmd,
                0,
                json.dumps({"terminals": [{"address": "t4kw", "state": "live", "status": "done"}]}),
                "",
            )
        if sub == "read":
            return subprocess.CompletedProcess(cmd, 0, current_screen, "")
        if sub == "send":
            current_screen = screen_v1
            return subprocess.CompletedProcess(cmd, 0, "", "")
        return subprocess.CompletedProcess(cmd, 0, "", "")

    worker = _make_worker(
        fake_broker,
        tmp_path,
        session=hb.SessionConfig(alias="DeployBot", terminal="t4kw"),
        hc_runner_fn=fake_hc,
    )
    worker.handle_message(
        {
            "id": 510,
            "from_id": "ceo-id",
            "from_alias": "CEO",
            "from_role": "human",
            "room_id": "room-deploy",
            "text": "배포 진행해줘",
        }
    )
    assert len(fake_broker.sent_messages) == 1

    # Fast wakeup while terminal stays waiting (status=done on both ticks) -> follow-up #1.
    current_screen = screen_v2
    assert worker.check_followup_once() == "2단계 빌드 완료, 이제 서버 배포합니다."
    assert len(fake_broker.sent_messages) == 2

    # Second async follow-up -> follow-up #2, without repeating #1.
    current_screen = screen_v3
    assert worker.check_followup_once() == "3단계 프로덕션 배포까지 모두 완료했습니다."
    assert len(fake_broker.sent_messages) == 3
    assert fake_broker.sent_messages[2]["text"] == "3단계 프로덕션 배포까지 모두 완료했습니다."


def test_followup_watcher_ignores_chrome_only_short_noise_and_duplicates(
    fake_broker: FakeBrokerServer, tmp_path: Path
) -> None:
    base_screen = (
        "> [peers-bridge · CEO] 상태 확인\n\n"
        "  백그라운드 점검 진행 중입니다.\n"
        "────────────────────\n>\n? for shortcuts\n"
    )
    current_screen = "  init\n────────\n>\n? for shortcuts\n"

    def fake_hc(cmd: list[str], **_kwargs: Any) -> subprocess.CompletedProcess[str]:
        nonlocal current_screen
        sub = cmd[1]
        if sub == "ls":
            return subprocess.CompletedProcess(
                cmd,
                0,
                json.dumps({"terminals": [{"address": "t4kw", "state": "live", "status": "done"}]}),
                "",
            )
        if sub == "read":
            return subprocess.CompletedProcess(cmd, 0, current_screen, "")
        if sub == "send":
            current_screen = base_screen
            return subprocess.CompletedProcess(cmd, 0, "", "")
        return subprocess.CompletedProcess(cmd, 0, "", "")

    worker = _make_worker(
        fake_broker,
        tmp_path,
        session=hb.SessionConfig(alias="OpsBot", terminal="t4kw"),
        hc_runner_fn=fake_hc,
    )
    worker.handle_message(
        {
            "id": 520,
            "from_id": "ceo-id",
            "from_alias": "CEO",
            "from_role": "human",
            "room_id": "room-ops",
            "text": "상태 확인",
        }
    )
    assert len(fake_broker.sent_messages) == 1

    # 1) Pure TUI chrome + echoed prompt with no assistant prose -> ignored.
    current_screen = (
        "> [peers-bridge · CEO] 상태 확인\n\n"
        "  백그라운드 점검 진행 중입니다.\n\n"
        "> 로컬 프롬프트만 입력\n\n"
        "○ Thought for 2s, 50 tokens\n"
        "● Ran (ps aux) (ctrl+o to expand)\n"
        "  ⎿ 12 lines\n"
        "────────────────────\n>\n? for shortcuts\n"
    )
    assert worker.check_followup_once() is None
    assert len(fake_broker.sent_messages) == 1

    # 2) Short noise (< 3 chars) -> ignored.
    current_screen = (
        "> [peers-bridge · CEO] 상태 확인\n\n"
        "  백그라운드 점검 진행 중입니다.\n\n"
        "  ok\n"
        "────────────────────\n>\n? for shortcuts\n"
    )
    assert worker.check_followup_once() is None
    assert len(fake_broker.sent_messages) == 1

    # 3) Duplicate of last_forwarded_reply (different whitespace) -> ignored.
    current_screen = (
        "> [peers-bridge · CEO] 상태 확인\n\n"
        "  백그라운드 점검 진행 중입니다.\n\n"
        "    백그라운드   점검\n  진행 중입니다.\n"
        "────────────────────\n>\n? for shortcuts\n"
    )
    assert worker.check_followup_once() is None
    assert len(fake_broker.sent_messages) == 1
    assert worker.last_forwarded_snapshot == current_screen


def test_followup_watcher_respects_env_window_and_skips_during_active_dispatch(
    fake_broker: FakeBrokerServer, tmp_path: Path, monkeypatch: pytest.MonkeyPatch
) -> None:
    monkeypatch.setenv("HERDR_FOLLOWUP_WINDOW_SEC", "120")
    hc_calls: list[list[str]] = []
    screen = (
        "  초기 응답 완료\n\n"
        "  늦은 후속 완료 보고입니다.\n"
        "────────────────────\n>\n? for shortcuts\n"
    )

    def fake_hc(cmd: list[str], **_kwargs: Any) -> subprocess.CompletedProcess[str]:
        hc_calls.append(list(cmd))
        if cmd[1] == "ls":
            return subprocess.CompletedProcess(
                cmd,
                0,
                json.dumps({"terminals": [{"address": "t4kw", "state": "live", "status": "done"}]}),
                "",
            )
        if cmd[1] == "read":
            return subprocess.CompletedProcess(cmd, 0, screen, "")
        return subprocess.CompletedProcess(cmd, 0, "", "")

    worker = _make_worker(
        fake_broker,
        tmp_path,
        session=hb.SessionConfig(alias="WindowBot", terminal="t4kw"),
        hc_runner_fn=fake_hc,
    )
    assert worker.followup_window_sec == 120.0
    base_ts = 1_700_000_000.0
    worker._record_forwarded_context(
        message={"id": 530, "from_id": "ceo-id", "room_id": "room-win"},
        snapshot="  초기 응답 완료\n────────────────────\n>\n? for shortcuts\n",
        reply="초기 응답 완료",
        terminal_state="waiting",
        now=base_ts,
    )
    hc_calls.clear()

    # Active dispatch guard: _dispatching=True -> must skip without touching hc.
    worker._dispatching = True
    assert worker.check_followup_once(now=base_ts + 10) is None
    assert hc_calls == []
    worker._dispatching = False

    # Active dispatch guard: _dispatch_lock held -> must skip without blocking or touching hc.
    with worker._dispatch_lock:
        assert worker.check_followup_once(now=base_ts + 10) is None
        assert hc_calls == []

    # Expired window (> 120s) -> must skip without touching hc or sending.
    assert worker.check_followup_once(now=base_ts + 121) is None
    assert hc_calls == []
    assert fake_broker.sent_messages == []

    # Within window (<= 120s) -> forwards follow-up.
    assert worker.check_followup_once(now=base_ts + 60) == "늦은 후속 완료 보고입니다."
    assert len(fake_broker.sent_messages) == 1


def test_followup_watcher_recovers_final_reply_after_hc_wait_timeout(
    fake_broker: FakeBrokerServer, tmp_path: Path
) -> None:
    term_status = "working"
    screen = (
        "  이전 화면\n"
        "────────────────────\n>\n? for shortcuts\n"
    )
    timeout_screen = (
        "  이전 화면\n\n"
        "────────────────────\n"
        "> [peers-bridge · CEO] 전체 테스트 돌려줘\n\n"
        "● Ran (pytest tests/) (ctrl+o to expand)\n"
        "────────────────────\n>\n? for shortcuts\n"
    )
    finished_screen = (
        "  이전 화면\n\n"
        "────────────────────\n"
        "> [peers-bridge · CEO] 전체 테스트 돌려줘\n\n"
        "● Ran (pytest tests/) (ctrl+o to expand)\n\n"
        "  전체 테스트 120/120 모두 통과했습니다.\n"
        "────────────────────\n>\n? for shortcuts\n"
    )

    def fake_hc(cmd: list[str], **_kwargs: Any) -> subprocess.CompletedProcess[str]:
        nonlocal screen
        sub = cmd[1]
        if sub == "ls":
            return subprocess.CompletedProcess(
                cmd,
                0,
                json.dumps({"terminals": [{"address": "t4kw", "state": "live", "status": term_status}]}),
                "",
            )
        if sub == "read":
            return subprocess.CompletedProcess(cmd, 0, screen, "")
        if sub == "send":
            screen = timeout_screen
            return subprocess.CompletedProcess(cmd, 0, "", "")
        if sub == "wait":
            return subprocess.CompletedProcess(cmd, 1, "", "timed out after 300s")
        raise AssertionError(f"Unexpected cmd: {cmd}")

    worker = _make_worker(
        fake_broker,
        tmp_path,
        session=hb.SessionConfig(alias="TimeoutBot", terminal="t4kw"),
        hc_runner_fn=fake_hc,
    )
    worker.handle_message(
        {
            "id": 540,
            "from_id": "ceo-id",
            "from_alias": "CEO",
            "from_role": "human",
            "room_id": "room-test",
            "text": "전체 테스트 돌려줘",
        }
    )
    assert (
        "아직 작업 진행 중입니다" in fake_broker.sent_messages[-1]["text"]
        or "응답 대기 실패" in fake_broker.sent_messages[-1]["text"]
    )
    assert worker.last_seen_state == "running"

    # Once the long test finishes and terminal returns to done, follow-up watcher delivers the result.
    term_status = "done"
    screen = finished_screen
    assert worker.check_followup_once() == "전체 테스트 120/120 모두 통과했습니다."
    assert fake_broker.sent_messages[-1]["text"] == "전체 테스트 120/120 모두 통과했습니다."
    assert fake_broker.sent_messages[-1]["room_id"] == "room-test"


def test_followup_watcher_runs_periodically_inside_worker_run_loop(
    fake_broker: FakeBrokerServer, tmp_path: Path
) -> None:
    screen_lock = threading.Lock()
    state = {
        "screen": (
            "> [peers-bridge · CEO] 비동기 작업 시작해줘\n\n"
            "  작업을 백그라운드로 시작했습니다.\n"
            "────────────────────\n>\n? for shortcuts\n"
        ),
        "status": "done",
    }

    def fake_hc(cmd: list[str], **_kwargs: Any) -> subprocess.CompletedProcess[str]:
        sub = cmd[1]
        with screen_lock:
            cur_screen = state["screen"]
            cur_status = state["status"]
        if sub == "ls":
            return subprocess.CompletedProcess(
                cmd,
                0,
                json.dumps({"terminals": [{"address": "t4kw", "state": "live", "status": cur_status}]}),
                "",
            )
        if sub == "read":
            return subprocess.CompletedProcess(cmd, 0, cur_screen, "")
        return subprocess.CompletedProcess(cmd, 0, "", "")

    hub = hb.HubClient(fake_broker.url, "tok-123")
    hc = hb.HcRunner("hc", runner=fake_hc)
    agy = hb.AgyRunner("agy")
    store = hb.StateStore(tmp_path / "state")
    worker = hb.HerdrSessionWorker(
        hb.SessionConfig(alias="LoopBot", terminal="t4kw"),
        hub=hub,
        hc=hc,
        agy=agy,
        state_store=store,
        attachments_dir=tmp_path / "att",
        heartbeat_sec=30.0,
        poll_sec=5.0,
        followup_poll_sec=0.05,
        followup_window_sec=600.0,
    )
    worker.ensure_registered()
    worker._record_forwarded_context(
        message={"id": 550, "from_id": "ceo-id", "room_id": "room-loop"},
        snapshot=state["screen"],
        reply="작업을 백그라운드로 시작했습니다.",
        terminal_state="waiting",
    )

    worker.start()
    try:
        # Simulate background task waking up and posting completion output.
        with screen_lock:
            state["screen"] = (
                "> [peers-bridge · CEO] 비동기 작업 시작해줘\n\n"
                "  작업을 백그라운드로 시작했습니다.\n\n"
                "  비동기 작업이 정상 완료되었습니다!\n"
                "────────────────────\n>\n? for shortcuts\n"
            )
        deadline = time.monotonic() + 3.0
        while time.monotonic() < deadline:
            with fake_broker.lock:
                if fake_broker.sent_messages:
                    break
            time.sleep(0.03)
    finally:
        worker.stop(unregister=True)
        worker.join(timeout=3.0)

    assert len(fake_broker.sent_messages) == 1
    assert fake_broker.sent_messages[0]["text"] == "비동기 작업이 정상 완료되었습니다!"
    assert fake_broker.sent_messages[0]["room_id"] == "room-loop"
    assert fake_broker.sent_messages[0]["to_id"] == "ceo-id"


def test_extract_hc_reply_handles_terminal_resize_reflow_without_duplicating_history() -> None:
    """When terminal width changes (e.g. 65 cols -> 110 cols), reflowed old lines must NOT be re-sent."""
    narrow_before = "\n".join(
        [
            "────────────────────────────────────────",
            "> [peers-bridge · CEO] 봇끼리 대화 분리해줘",
            "",
            "  봇끼리 대화를 별도 방으로 분리했고",
            "  테스트 88/88 통과 확인했습니다.",
            "────────────────────────────────────────",
            "> [peers-bridge · CEO] 0",
            "",
            "  허브 단일 배포원(SSOT) 기반 어댑터 자동 업데이트를",
            "  v0.3.40으로 구현·배포했습니다.",
            "  • 브로커·번들·모바일 테스트 모두 통과했습니다.",
            "────────────────────────────────────────",
            ">",
            "? for shortcuts",
        ]
    )
    wide_after_same_content = "\n".join(
        [
            "• 이전 턴에서 위로 스크롤되어 새로 보이는 오래된 줄",
            "──────────────────────────────────────────────────────────────────────",
            "> [peers-bridge · CEO] 봇끼리 대화 분리해줘",
            "",
            "  봇끼리 대화를 별도 방으로 분리했고 테스트 88/88 통과 확인했습니다.",
            "──────────────────────────────────────────────────────────────────────",
            "> [peers-bridge · CEO] 0",
            "",
            "  허브 단일 배포원(SSOT) 기반 어댑터 자동 업데이트를 v0.3.40으로 구현·배포했습니다.",
            "  • 브로커·번들·모바일 테스트 모두 통과했습니다.",
            "──────────────────────────────────────────────────────────────────────",
            ">",
            "? for shortcuts",
        ]
    )
    assert hb.extract_hc_reply(narrow_before, wide_after_same_content) == ""

    # When a brand-new follow-up paragraph appears AFTER the reflowed content, extract ONLY the new paragraph.
    wide_after_with_new = "\n".join(
        [
            "• 이전 턴에서 위로 스크롤되어 새로 보이는 오래된 줄",
            "──────────────────────────────────────────────────────────────────────",
            "> [peers-bridge · CEO] 봇끼리 대화 분리해줘",
            "",
            "  봇끼리 대화를 별도 방으로 분리했고 테스트 88/88 통과 확인했습니다.",
            "──────────────────────────────────────────────────────────────────────",
            "> [peers-bridge · CEO] 0",
            "",
            "  허브 단일 배포원(SSOT) 기반 어댑터 자동 업데이트를 v0.3.40으로 구현·배포했습니다.",
            "  • 브로커·번들·모바일 테스트 모두 통과했습니다.",
            "",
            "  방금 Android APK v0.3.40 CI 빌드도 정상 완료되었습니다.",
            "──────────────────────────────────────────────────────────────────────",
            ">",
            "? for shortcuts",
        ]
    )
    extracted = hb.extract_hc_reply(narrow_before, wide_after_with_new)
    assert extracted == "방금 Android APK v0.3.40 CI 빌드도 정상 완료되었습니다."
    assert "봇끼리 대화" not in extracted
    assert "SSOT" not in extracted


def test_extract_hc_reply_isolates_latest_turn_when_before_scrolled_out() -> None:
    """Even if before_screen scrolled completely off-screen, never dump earlier user turns."""
    old_before = "아주 오래전 화면 내용\n완전히 스크롤 아웃됨\n"
    multi_turn_after = "\n".join(
        [
            "────────────────────────────────────────",
            "> [peers-bridge · CEO] 예전 질문 1",
            "",
            "  예전 답변 1 (포함되면 안 됨)",
            "────────────────────────────────────────",
            "> [peers-bridge · CEO] 최근 질문 2",
            "",
            "○ Thought for 4.2s (Wrapped thought line one",
            "  and wrapped thought line two)",
            "● Ran 1 command (pytest) (ctrl+o to expand)",
            "",
            "  최신 답변 2만 깔끔하게 추출되어야 합니다.",
            "────────────────────────────────────────",
            ">",
            "? for shortcuts",
        ]
    )
    extracted = hb.extract_hc_reply(old_before, multi_turn_after)
    assert extracted == "최신 답변 2만 깔끔하게 추출되어야 합니다."
    assert "예전 답변" not in extracted
    assert "Wrapped thought" not in extracted


def test_strip_already_sent_reply_trims_overlap_and_suppresses_reflow_duplicates() -> None:
    prev = (
        "허브 단일 배포원(SSOT) 기반 어댑터·스킬 자동 업데이트를 v0.3.40으로 구현·배포했습니다.\n"
        "• 브로커·번들·모바일 테스트 모두 통과했습니다."
    )
    # 1) Reflowed exact duplicate with extra earlier scrollback prepended -> suppressed in follow-up mode
    reflowed_dup = (
        "이전 턴 잔여 텍스트\n\n"
        "허브 단일 배포원(SSOT) 기반 어댑터·스킬 자동 업데이트를\n"
        "v0.3.40으로 구현·배포했습니다.\n"
        "• 브로커·번들·모바일 테스트 모두 통과했습니다."
    )
    assert hb.strip_already_sent_reply(reflowed_dup, [prev], suppress_full_duplicate=True) == ""

    # 2) Already-sent prefix + brand-new suffix -> strips old prefix, keeps only new suffix
    overlapped = (
        "허브 단일 배포원(SSOT) 기반 어댑터·스킬 자동 업데이트를\n"
        "v0.3.40으로 구현·배포했습니다.\n"
        "• 브로커·번들·모바일 테스트 모두 통과했습니다.\n\n"
        "추가로 APK v0.3.40 릴리스 파일도 정상 발행되었습니다."
    )
    trimmed = hb.strip_already_sent_reply(overlapped, [prev], suppress_full_duplicate=False)
    assert trimmed == "추가로 APK v0.3.40 릴리스 파일도 정상 발행되었습니다."


def test_followup_watcher_ignores_terminal_reflow_without_resending(
    fake_broker: FakeBrokerServer, tmp_path: Path
) -> None:
    """Resizing a terminal between narrow and wide widths must NEVER re-send old replies."""
    narrow_snap = "\n".join(
        [
            "> [peers-bridge · CEO] 0",
            "",
            "  허브 단일 배포원(SSOT) 기반 어댑터 자동 업데이트를",
            "  v0.3.40으로 구현·배포 완료했습니다.",
            "────────────────────────────────────────",
            ">",
            "? for shortcuts",
        ]
    )
    wide_snap = "\n".join(
        [
            "• 예전 턴 1에서 남아 있던 내용",
            "> [peers-bridge · CEO] 0",
            "",
            "  허브 단일 배포원(SSOT) 기반 어댑터 자동 업데이트를 v0.3.40으로 구현·배포 완료했습니다.",
            "──────────────────────────────────────────────────────────────────────",
            ">",
            "? for shortcuts",
        ]
    )
    reads = [wide_snap, narrow_snap]

    def fake_hc(cmd: list[str], **_kwargs: Any) -> subprocess.CompletedProcess[str]:
        sub = cmd[1]
        if sub == "ls":
            return subprocess.CompletedProcess(
                cmd,
                0,
                json.dumps({"terminals": [{"address": "t4kw", "agent": "antigravity", "state": "live", "status": "done"}]}),
                "",
            )
        if sub == "read":
            return subprocess.CompletedProcess(cmd, 0, reads.pop(0) if reads else narrow_snap, "")
        return subprocess.CompletedProcess(cmd, 0, "", "")

    worker = _make_worker(
        fake_broker,
        tmp_path,
        session=hb.SessionConfig(alias="PeersLead", terminal="t4kw"),
        hc_runner_fn=fake_hc,
    )
    worker.peer_id = "peer-reflow"
    worker._record_forwarded_context(
        message={"id": 50, "from_id": "ceo-id", "room_id": "direct:peer-reflow"},
        snapshot=narrow_snap,
        reply="허브 단일 배포원(SSOT) 기반 어댑터 자동 업데이트를\nv0.3.40으로 구현·배포 완료했습니다.",
        terminal_state="waiting",
        now=1000.0,
    )

    assert worker.check_followup_once(now=1008.0) is None
    assert worker.check_followup_once(now=1016.0) is None
    assert len(fake_broker.sent_messages) == 0


# ---------------------------------------------------------------------------
# 7. Hard Interrupt, Multi-Turn Follow-up Tracking & Coalescing tests
# ---------------------------------------------------------------------------


def test_hc_runner_interrupt_primary_and_esc_fallback() -> None:
    calls: list[list[str]] = []

    def fake_ok(cmd: list[str], **_kwargs: Any) -> subprocess.CompletedProcess[str]:
        calls.append(list(cmd))
        return subprocess.CompletedProcess(cmd, 0, "interrupted", "")

    hc = hb.HcRunner("hc", runner=fake_ok)
    ok, detail = hc.interrupt("t4kw")
    assert ok is True
    assert "interrupt" in detail
    assert calls == [["hc", "interrupt", "t4kw"]]

    calls.clear()

    def fake_fallback(cmd: list[str], **_kwargs: Any) -> subprocess.CompletedProcess[str]:
        calls.append(list(cmd))
        if cmd[1] == "interrupt":
            return subprocess.CompletedProcess(cmd, 1, "", "unsupported subcommand")
        return subprocess.CompletedProcess(cmd, 0, "", "")

    hc_fb = hb.HcRunner("hc", runner=fake_fallback)
    ok2, detail2 = hc_fb.interrupt("t4kw")
    assert ok2 is True
    assert "esc" in detail2
    assert calls == [["hc", "interrupt", "t4kw"], ["hc", "keys", "t4kw", "esc"]]


@pytest.mark.parametrize("cmd_text", ["!중단", "!멈춰", "!stop", "/stop", " /STOP ", "/cancel", "/interrupt"])
def test_human_interrupt_command_triggers_hc_interrupt_without_forwarding(
    fake_broker: FakeBrokerServer, tmp_path: Path, cmd_text: str
) -> None:
    hc_calls: list[list[str]] = []

    def fake_hc(cmd: list[str], **_kwargs: Any) -> subprocess.CompletedProcess[str]:
        hc_calls.append(list(cmd))
        if cmd[1] == "ls":
            return subprocess.CompletedProcess(
                cmd, 0, json.dumps({"terminals": [{"address": "t4kw", "state": "live", "status": "working"}]}), ""
            )
        return subprocess.CompletedProcess(cmd, 0, "", "")

    worker = _make_worker(
        fake_broker,
        tmp_path,
        session=hb.SessionConfig(alias="BridgeLead", terminal="t4kw", cwd=str(tmp_path)),
        hc_runner_fn=fake_hc,
    )
    hc_calls.clear()
    worker._followup_pending_msgs.append({"id": 700, "text": "stale queued msg"})

    msg = {
        "id": 701,
        "from_id": "ceo-id",
        "from_alias": "CEO",
        "from_role": "human",
        "room_id": "direct:lead",
        "text": cmd_text,
    }
    outcome = worker.handle_message(msg)
    assert outcome == "interrupted"
    assert ["hc", "interrupt", "t4kw"] in hc_calls
    assert not any(c[1] == "send" for c in hc_calls)
    assert worker._followup_pending_msgs == []
    assert 701 in fake_broker.delivered_ids
    assert fake_broker.activities[-1]["activity"] == "idle"
    assert len(fake_broker.sent_messages) == 1
    assert fake_broker.sent_messages[0]["text"] == "⏹ [BridgeLead] 현재 작업을 중단했습니다."
    assert fake_broker.sent_messages[0]["reply_to_id"] == 701


def test_sse_interrupt_event_and_poll_interrupt_seq_trigger_hc_interrupt(
    fake_broker: FakeBrokerServer, tmp_path: Path
) -> None:
    hc_calls: list[list[str]] = []
    interrupted_evt = threading.Event()

    def fake_hc(cmd: list[str], **_kwargs: Any) -> subprocess.CompletedProcess[str]:
        hc_calls.append(list(cmd))
        if cmd[1] == "ls":
            return subprocess.CompletedProcess(
                cmd, 0, json.dumps({"terminals": [{"address": "t4kw", "state": "live", "status": "working"}]}), ""
            )
        if cmd[1] == "interrupt":
            interrupted_evt.set()
            return subprocess.CompletedProcess(cmd, 0, "", "")
        return subprocess.CompletedProcess(cmd, 0, "", "")

    worker = _make_worker(
        fake_broker,
        tmp_path,
        session=hb.SessionConfig(alias="SseStopLead", terminal="t4kw"),
        hc_runner_fn=fake_hc,
    )
    hc_calls.clear()
    worker._followup_pending_msgs.append({"id": 710, "text": "pending"})

    # Queue SSE interrupt event targeting this worker (seq=3) and an unrelated peer (ignored).
    fake_broker.sse_events = [
        f'event: wake\ndata: {{"type": "interrupt", "peer_id": "other-peer", "seq": 1}}\n\n'.encode("utf-8"),
        f'event: wake\ndata: {{"type": "interrupt", "peer_id": "{worker.peer_id}", "seq": 3}}\n\n'.encode("utf-8"),
    ]
    t = threading.Thread(target=worker._sse_loop, daemon=True)
    t.start()
    try:
        assert interrupted_evt.wait(timeout=2.0)
    finally:
        worker.stop(unregister=False)
        t.join(timeout=2.0)

    interrupt_cmds = [c for c in hc_calls if c[1] == "interrupt"]
    assert interrupt_cmds == [["hc", "interrupt", "t4kw"]]
    assert worker._followup_pending_msgs == []
    assert fake_broker.activities[-1]["activity"] == "idle"

    # Same seq=3 on poll response must be deduplicated; newer seq=4 triggers again.
    fake_broker.poll_extra[worker.peer_id] = {"interrupt_seq": 3}
    worker.poll_once()
    assert len([c for c in hc_calls if c[1] == "interrupt"]) == 1

    fake_broker.poll_extra[worker.peer_id] = {"interrupts": {worker.peer_id: 4}}
    worker.poll_once()
    assert len([c for c in hc_calls if c[1] == "interrupt"]) == 2


def test_live_followup_injected_mid_turn_triggers_turn2_wait_and_delivers_both_replies(
    fake_broker: FakeBrokerServer, tmp_path: Path
) -> None:
    turn1_wait_entered = threading.Event()
    release_turn1_wait = threading.Event()
    wait_calls = 0
    sent_prompts: list[str] = []

    screen_before = "  초기 화면\n──────────\n>\n? for shortcuts\n"
    screen_after_turn1 = (
        "  초기 화면\n\n"
        "────────────────────\n"
        "> [peers-bridge · CEO] 1번 작업 시작해줘\n\n"
        "  1번 작업 완료했습니다.\n"
        "────────────────────\n>\n? for shortcuts\n"
    )
    screen_after_turn2 = (
        "  초기 화면\n\n"
        "────────────────────\n"
        "> [peers-bridge · CEO] 1번 작업 시작해줘\n\n"
        "  1번 작업 완료했습니다.\n\n"
        "────────────────────\n"
        "> [peers-bridge · CEO] 2번 후속 작업도 해줘\n\n"
        "  2번 후속 작업까지 모두 완료했습니다.\n"
        "────────────────────\n>\n? for shortcuts\n"
    )
    current_screen = screen_before

    def fake_hc(cmd: list[str], **_kwargs: Any) -> subprocess.CompletedProcess[str]:
        nonlocal wait_calls, current_screen
        sub = cmd[1]
        if sub == "ls":
            return subprocess.CompletedProcess(
                cmd,
                0,
                json.dumps({"terminals": [{"address": "t4kw", "state": "live", "status": "working" if wait_calls else "done"}]}),
                "",
            )
        if sub == "read":
            return subprocess.CompletedProcess(cmd, 0, current_screen, "")
        if sub == "send":
            sent_prompts.append(cmd[3])
            return subprocess.CompletedProcess(cmd, 0, "", "")
        if sub == "wait":
            wait_calls += 1
            if wait_calls == 1:
                turn1_wait_entered.set()
                assert release_turn1_wait.wait(timeout=3.0)
                current_screen = screen_after_turn1
            else:
                current_screen = screen_after_turn2
            return subprocess.CompletedProcess(cmd, 0, "", "")
        raise AssertionError(f"Unexpected cmd: {cmd}")

    worker = _make_worker(
        fake_broker,
        tmp_path,
        session=hb.SessionConfig(alias="MultiTurnBot", terminal="t4kw"),
        hc_runner_fn=fake_hc,
        coalesce_sec=0.0,
    )

    msg1 = {
        "id": 801,
        "from_id": "ceo-id",
        "from_alias": "CEO",
        "from_role": "human",
        "room_id": "room-mt",
        "text": "1번 작업 시작해줘",
    }
    msg2 = {
        "id": 802,
        "from_id": "ceo-id",
        "from_alias": "CEO",
        "from_role": "human",
        "room_id": "room-mt",
        "text": "2번 후속 작업도 해줘",
    }

    t1_result: list[str] = []
    t1 = threading.Thread(target=lambda: t1_result.append(worker.handle_message(msg1)), daemon=True)
    t1.start()
    assert turn1_wait_entered.wait(timeout=2.0)

    # Inject follow-up while Turn 1 is live in `hc wait`.
    out2 = worker.handle_message(msg2)
    assert out2 == "queued_hc"
    assert len(worker._followup_pending_msgs) == 1

    # Release Turn 1 -> worker posts Turn 1 reply, then automatically runs Turn 2 `hc wait` + reply!
    release_turn1_wait.set()
    t1.join(timeout=3.0)
    assert t1_result == ["dispatched_hc"]
    assert wait_calls == 2
    assert len(sent_prompts) == 2
    assert len(fake_broker.sent_messages) == 2
    assert fake_broker.sent_messages[0]["text"] == "1번 작업 완료했습니다."
    assert fake_broker.sent_messages[0]["reply_to_id"] == 801
    assert fake_broker.sent_messages[1]["text"] == "2번 후속 작업까지 모두 완료했습니다."
    assert fake_broker.sent_messages[1]["reply_to_id"] == 802
    assert fake_broker.sent_messages[1]["room_id"] == "room-mt"


def test_rapid_followups_coalesce_into_single_hc_send_with_attachments(
    fake_broker: FakeBrokerServer, tmp_path: Path
) -> None:
    fake_broker.attachments["att-a"] = b"alpha\n"
    fake_broker.attachments["att-b"] = b"beta\n"

    turn1_wait_entered = threading.Event()
    release_turn1_wait = threading.Event()
    sent_prompts: list[str] = []
    wait_calls = 0

    screen_before = "  시작\n──────\n>\n? for shortcuts\n"
    screen_after_1 = (
        "  시작\n\n"
        "────────────────\n"
        "> [peers-bridge · CEO] 1차 지시\n\n"
        "  1차 완료.\n"
        "────────────────\n>\n? for shortcuts\n"
    )
    screen_after_2 = (
        "  시작\n\n"
        "────────────────\n"
        "> [peers-bridge · CEO] 1차 지시\n\n"
        "  1차 완료.\n\n"
        "────────────────\n"
        "> [peers-bridge · CEO] 추가 사항 A\n\n"
        "  추가 사항 B\n\n"
        "  A와 B 모두 반영 완료했습니다.\n"
        "────────────────\n>\n? for shortcuts\n"
    )
    current_screen = screen_before

    def fake_hc(cmd: list[str], **_kwargs: Any) -> subprocess.CompletedProcess[str]:
        nonlocal wait_calls, current_screen
        sub = cmd[1]
        if sub == "ls":
            return subprocess.CompletedProcess(
                cmd, 0, json.dumps({"terminals": [{"address": "t4kw", "state": "live", "status": "done"}]}), ""
            )
        if sub == "read":
            return subprocess.CompletedProcess(cmd, 0, current_screen, "")
        if sub == "send":
            sent_prompts.append(cmd[3])
            return subprocess.CompletedProcess(cmd, 0, "", "")
        if sub == "wait":
            wait_calls += 1
            if wait_calls == 1:
                turn1_wait_entered.set()
                assert release_turn1_wait.wait(timeout=3.0)
                current_screen = screen_after_1
            else:
                current_screen = screen_after_2
            return subprocess.CompletedProcess(cmd, 0, "", "")
        raise AssertionError(f"Unexpected cmd: {cmd}")

    worker = _make_worker(
        fake_broker,
        tmp_path,
        session=hb.SessionConfig(alias="CoalesceBot", terminal="t4kw"),
        hc_runner_fn=fake_hc,
        coalesce_sec=0.12,
    )

    msg1 = {"id": 901, "from_id": "ceo-id", "from_alias": "CEO", "from_role": "human", "room_id": "room-c", "text": "1차 지시"}
    msg2 = {
        "id": 902,
        "from_id": "ceo-id",
        "from_alias": "CEO",
        "from_role": "human",
        "room_id": "room-c",
        "text": "추가 사항 A",
        "attachments": [{"id": "att-a", "name": "a.txt", "mime": "text/plain", "size": 6}],
    }
    msg3 = {
        "id": 903,
        "from_id": "ceo-id",
        "from_alias": "CEO",
        "from_role": "human",
        "room_id": "room-c",
        "text": "추가 사항 B",
        "attachments": [{"id": "att-b", "name": "b.txt", "mime": "text/plain", "size": 5}],
    }

    t1 = threading.Thread(target=worker.handle_message, args=(msg1,), daemon=True)
    t1.start()
    assert turn1_wait_entered.wait(timeout=2.0)

    # Two rapid follow-ups arrive 15ms apart inside the 120ms coalesce window.
    t2 = threading.Thread(target=worker.handle_message, args=(msg2,), daemon=True)
    t3 = threading.Thread(target=worker.handle_message, args=(msg3,), daemon=True)
    t2.start()
    time.sleep(0.015)
    t3.start()
    t2.join(timeout=2.0)
    t3.join(timeout=2.0)

    # Release Turn 1 -> worker waits for Turn 2 and posts both replies.
    release_turn1_wait.set()
    t1.join(timeout=3.0)

    # Primary turn + ONE coalesced follow-up `hc send` (2 total, NOT 3!).
    assert len(sent_prompts) == 2
    assert "추가 사항 A\n\n추가 사항 B" in sent_prompts[1]
    assert "a.txt" in sent_prompts[1] and "b.txt" in sent_prompts[1]
    assert {901, 902, 903}.issubset(set(fake_broker.delivered_ids))
    assert wait_calls == 2
    assert len(fake_broker.sent_messages) == 2
    assert fake_broker.sent_messages[0]["text"] == "1차 완료."
    assert fake_broker.sent_messages[1]["text"] == "A와 B 모두 반영 완료했습니다."
    assert fake_broker.sent_messages[1]["reply_to_id"] == 903


def test_background_task_footer_does_not_block_reply_and_quick_status_answers_immediately(
    fake_broker: FakeBrokerServer, tmp_path: Path
) -> None:
    before_screen = (
        "────────────────────────────\n"
        "> \n"
        "────────────────────────────\n"
        "  ● [11:31:51] gh run watch 47736163898 --exit-status running\n"
        "────────────────────────────\n"
        "esc to cancel          Gemini 4 Neon · high · 1 task(s) · /tasks\n"
    )
    working_screen = (
        "> [peers-bridge · CEO] 뭐해?\n\n"
        "⡿  3/5 steps · Add ElevenLabs STT UI\n"
        "     ● Add ElevenLabs STT UI\n"
        "⣽  Running command... 2s\n"
        "────────────────────────────\n"
        "> \n"
        "────────────────────────────\n"
        "  ● [11:31:51] gh run watch 47736163898 --exit-status running\n"
        "────────────────────────────\n"
        "esc to cancel          Gemini 4 Neon · high · 1 task(s) · /tasks\n"
    )
    done_screen = (
        "> [peers-bridge · CEO] 뭐해?\n\n"
        "● Ran (gh run view 47736163898) (ctrl+o to expand)\n\n"
        "  ElevenLabs 음성인식(v0.5.2)은 라이브 배포 마쳤고 모바일 빌드 지켜보고 있습니다.\n"
        "────────────────────────────\n"
        "> \n"
        "────────────────────────────\n"
        "  ● [11:31:51] gh run watch 47736163898 --exit-status running\n"
        "────────────────────────────\n"
        "esc to cancel          Gemini 4 Neon · high · 1 task(s) · /tasks\n"
    )

    assert hb.screen_has_foreground_activity(working_screen) is True
    assert hb.screen_has_foreground_activity(done_screen) is False
    assert "3/5 steps" in hb.extract_hc_live_status(working_screen)
    assert hb.is_quick_status_query("뭐해?") is True
    assert hb.is_quick_status_query("진행상황 보고해줘") is True
    assert hb.is_quick_status_query("일레븐랩스 모델 추가해줘") is False

    # Simulate `hc wait` hanging due to background task while foreground reply completes quickly!
    screen_box = {"text": before_screen}
    sent_prompts: list[str] = []
    wait_blocked = threading.Event()
    unblock_wait = threading.Event()

    class BgStuckHc(hb.HcRunner):
        def list_terminals(self) -> list[dict[str, Any]]:
            return [{"address": "t4kw", "state": "live", "status": "working"}]

        def read(self, terminal: str, lines: int = 200) -> str:
            return screen_box["text"]

        def send(self, terminal: str, text: str) -> None:
            sent_prompts.append(text)
            screen_box["text"] = working_screen

        def wait(self, terminal: str, timeout_sec: float = 300.0) -> tuple[bool, str]:
            wait_blocked.set()
            unblock_wait.wait(timeout=5.0)
            return True, ""

    worker = _make_worker(
        fake_broker,
        tmp_path,
        session=hb.SessionConfig(alias="LeadBot", terminal="t4kw"),
        hc_runner_fn=lambda *a, **kw: subprocess.CompletedProcess(a[0], 0, "", ""),
    )
    worker.timeout_sec = 10.0
    worker.hc = BgStuckHc()
    worker.reply_poll_sec = 0.08

    msg1 = {
        "id": 951,
        "from_id": "ceo-id",
        "from_alias": "CEO",
        "from_role": "human",
        "room_id": "direct:t4kw",
        "text": "현재 배포 상태 확인해줘",
    }
    t1 = threading.Thread(target=worker.handle_message, args=(msg1,), daemon=True)
    t1.start()
    assert wait_blocked.wait(timeout=2.0)

    # While Turn 1 is actively working, CEO asks "뭐해?" -> instant side-reply without hc.send!
    msg_ping = {
        "id": 952,
        "from_id": "ceo-id",
        "from_alias": "CEO",
        "from_role": "human",
        "room_id": "direct:t4kw",
        "text": "뭐해?",
    }
    assert worker.handle_message(msg_ping) == "quick_status_replied"
    assert len(sent_prompts) == 1  # NOT injected into busy terminal!
    assert len(fake_broker.sent_messages) == 1
    assert "3/5 steps" in fake_broker.sent_messages[0]["text"]
    assert 952 in fake_broker.delivered_ids

    # Now foreground finishes even though background `gh run watch` keeps `hc.wait` stuck!
    screen_box["text"] = done_screen
    t1.join(timeout=3.0)
    assert not t1.is_alive()
    assert len(fake_broker.sent_messages) == 2
    assert "ElevenLabs 음성인식(v0.5.2)" in fake_broker.sent_messages[1]["text"]
    assert "감지하지 못했습니다" not in fake_broker.sent_messages[1]["text"]
    unblock_wait.set()


def test_long_turn_timeout_sends_progress_not_error_and_followup_delivers_final_reply(
    fake_broker: FakeBrokerServer, tmp_path: Path
) -> None:
    before_screen = "> \n────────────────────────────\n? for shortcuts\n"
    still_working_screen = (
        "> [peers-bridge · CEO] 일레븐랩스 추가해줘\n\n"
        "⡿  4/5 steps · Run Python and Flutter test suites\n"
        "⣽  Running command... 15s\n"
        "────────────────────────────\n"
        "> \n"
        "────────────────────────────\n"
        "esc to cancel\n"
    )
    final_screen = (
        "> [peers-bridge · CEO] 일레븐랩스 추가해줘\n\n"
        "● Ran (flutter test) (ctrl+o to expand)\n\n"
        "  ElevenLabs Scribe v2 연동과 v0.5.2 배포를 완료했습니다.\n"
        "────────────────────────────\n"
        "> \n"
        "────────────────────────────\n"
        "  ● [11:31:51] gh run watch 47736163898 --exit-status running\n"
        "────────────────────────────\n"
        "esc to cancel          Gemini 4 Neon · high · 1 task(s) · /tasks\n"
    )
    screen_box = {"text": before_screen}

    class LongTurnHc(hb.HcRunner):
        def list_terminals(self) -> list[dict[str, Any]]:
            return [{"address": "t4kw", "state": "live", "status": "working"}]

        def read(self, terminal: str, lines: int = 200) -> str:
            return screen_box["text"]

        def send(self, terminal: str, text: str) -> None:
            screen_box["text"] = still_working_screen

        def wait(self, terminal: str, timeout_sec: float = 300.0) -> tuple[bool, str]:
            # Simulates `hc wait` returning at 5-min timeout while foreground is still working.
            return True, ""

    worker = _make_worker(
        fake_broker,
        tmp_path,
        session=hb.SessionConfig(alias="LeadBot", terminal="t4kw"),
        hc_runner_fn=lambda *a, **kw: subprocess.CompletedProcess(a[0], 0, "", ""),
    )
    worker.hc = LongTurnHc()

    msg = {
        "id": 961,
        "from_id": "ceo-id",
        "from_alias": "CEO",
        "from_role": "human",
        "room_id": "direct:t4kw",
        "text": "일레븐랩스 추가해줘",
    }
    assert worker.handle_message(msg) == "dispatched_hc"
    assert len(fake_broker.sent_messages) == 1
    # Calm progress update (NO false-alarm error!)
    assert "아직 작업 진행 중입니다" in fake_broker.sent_messages[0]["text"]
    assert "4/5 steps" in fake_broker.sent_messages[0]["text"]
    assert "감지하지 못했습니다" not in fake_broker.sent_messages[0]["text"]
    assert worker._expecting_deferred_reply is True

    # While still working, follow-up watcher does not send premature chrome
    assert worker.check_followup_once() is None

    # Once foreground finishes (even with background task keeping status="working"), real reply is delivered!
    screen_box["text"] = final_screen
    delivered = worker.check_followup_once()
    assert delivered is not None
    assert "v0.5.2 배포를 완료했습니다" in delivered
    assert worker._expecting_deferred_reply is False
    assert len(fake_broker.sent_messages) == 2


def test_bot_peer_ping_does_not_hijack_followup_target(
    fake_broker: FakeBrokerServer, tmp_path: Path
) -> None:
    """Completed bot-to-bot ping (e.g. peer ack) must never hijack follow-up routing."""
    bot_screen = (
        "> [peers-bridge · RelayBot] ok\n\n"
        "  확인했습니다. 추가 요청 시 진행하겠습니다.\n"
        "────────────────────\n>\n? for shortcuts\n"
    )
    later_local_screen = (
        bot_screen
        + "> 리드 하나만 선택하게 하고 체크박스 대신 다른 방식으로 바꿔줘\n\n"
        + "  로컬 작업 진행 중입니다.\n"
        + "────────────────────\n>\n? for shortcuts\n"
    )
    current_screen = "  init\n────────\n>\n? for shortcuts\n"

    def fake_hc(cmd: list[str], **_kwargs: Any) -> subprocess.CompletedProcess[str]:
        nonlocal current_screen
        sub = cmd[1]
        if sub == "ls":
            return subprocess.CompletedProcess(
                cmd,
                0,
                json.dumps({"terminals": [{"address": "t4kw", "state": "live", "status": "done"}]}),
                "",
            )
        if sub == "read":
            return subprocess.CompletedProcess(cmd, 0, current_screen, "")
        if sub == "send":
            current_screen = bot_screen
            return subprocess.CompletedProcess(cmd, 0, "", "")
        return subprocess.CompletedProcess(cmd, 0, "", "")

    worker = _make_worker(
        fake_broker,
        tmp_path,
        session=hb.SessionConfig(alias="LeadBot", terminal="t4kw"),
        hc_runner_fn=fake_hc,
    )
    bot_msg = {
        "id": 970,
        "from_id": "relay-bot-id",
        "from_alias": "RelayBot",
        "from_kind": "peer",
        "from_role": "bot",
        "room_id": "peer:lead:relay",
        "text": "ok",
    }
    assert worker.handle_message(bot_msg) == "dispatched_hc"
    assert len(fake_broker.sent_messages) == 1
    assert fake_broker.sent_messages[0]["to_id"] == "relay-bot-id"
    # Completed bot-to-bot ping must NOT stay armed as follow-up target.
    assert worker.last_reply_target is None

    current_screen = later_local_screen
    assert worker.check_followup_once() is None
    assert len(fake_broker.sent_messages) == 1


def test_local_terminal_prompt_and_compaction_never_leak_to_hub_target(
    fake_broker: FakeBrokerServer, tmp_path: Path
) -> None:
    """Direct local terminal prompts and compaction banners must disarm follow-up routing."""
    human_turn_screen = (
        "> [peers-bridge · CEO] v0.5.9 배포해줘\n\n"
        "  배포를 완료했습니다.\n"
        "────────────────────\n>\n? for shortcuts\n"
    )
    compacted_screen = (
        human_turn_screen
        + "──────────── Conversation compacted ────────────\n"
        + "────────────────────\n>\n? for shortcuts\n"
    )
    local_prompt_screen = (
        human_turn_screen
        + "> 담당 리드 하나만 선택하게 바꿔줘\n\n"
        + "  로컬 터미널에서 직접 수정하고 있습니다.\n"
        + "────────────────────\n>\n? for shortcuts\n"
    )
    current_screen = "  init\n────────\n>\n? for shortcuts\n"

    def fake_hc(cmd: list[str], **_kwargs: Any) -> subprocess.CompletedProcess[str]:
        nonlocal current_screen
        sub = cmd[1]
        if sub == "ls":
            return subprocess.CompletedProcess(
                cmd,
                0,
                json.dumps({"terminals": [{"address": "t4kw", "state": "live", "status": "done"}]}),
                "",
            )
        if sub == "read":
            return subprocess.CompletedProcess(cmd, 0, current_screen, "")
        if sub == "send":
            current_screen = human_turn_screen
            return subprocess.CompletedProcess(cmd, 0, "", "")
        return subprocess.CompletedProcess(cmd, 0, "", "")

    worker = _make_worker(
        fake_broker,
        tmp_path,
        session=hb.SessionConfig(alias="LeadBot", terminal="t4kw"),
        hc_runner_fn=fake_hc,
    )
    assert worker.handle_message(
        {
            "id": 971,
            "from_id": "ceo-id",
            "from_alias": "CEO",
            "from_role": "human",
            "room_id": "direct:t4kw",
            "text": "v0.5.9 배포해줘",
        }
    ) == "dispatched_hc"
    assert len(fake_broker.sent_messages) == 1
    assert worker.last_reply_target is not None

    # 1) Compaction banner alone must NEVER be forwarded.
    current_screen = compacted_screen
    assert worker.check_followup_once() is None
    assert len(fake_broker.sent_messages) == 1

    # 2) Direct local user prompt and its reply NEVER leak to hub target.
    current_screen = local_prompt_screen
    assert worker.check_followup_once() is None
    assert len(fake_broker.sent_messages) == 1
    # Even a second tick with more local assistant prose stays blocked!
    current_screen = (
        local_prompt_screen.replace(
            "로컬 작업 진행 중입니다.",
            "로컬 터미널에서 직접 수정 완료했습니다.",
        )
        + "  추가 로컬 보고 내용입니다.\n────────────────────\n>\n? for shortcuts\n"
    )
    assert worker.check_followup_once() is None
    assert len(fake_broker.sent_messages) == 1


def test_structured_transcript_local_user_prompt_disarms_followup(
    fake_broker: FakeBrokerServer, tmp_path: Path
) -> None:
    """New local USER_INPUT in structured CLI transcript disarms hub follow-up forwarding."""
    from cli_transcripts import CliTranscriptTracker, TranscriptCursor, TranscriptState

    class FakeTracker(CliTranscriptTracker):
        def __init__(self) -> None:
            super().__init__()
            self.next_state = TranscriptState(
                cli_kind="agy",
                source_path="/tmp/fake-transcript.jsonl",
                available=True,
                turn_started=True,
                is_working=False,
                final_reply="로컬 터미널 요청에 대한 응답입니다.",
                final_event_id="agy:99",
                line_count=12,
                last_user_prompt="터미널에서 직접 입력한 로컬 지시입니다.",
            )

        def poll(self, cursor: TranscriptCursor, *, prompt_marker: str = "") -> TranscriptState:
            return self.next_state

    worker = _make_worker(
        fake_broker,
        tmp_path,
        session=hb.SessionConfig(alias="LeadBot", terminal="t4kw"),
        hc_runner_fn=lambda cmd, **_kw: subprocess.CompletedProcess(
            cmd,
            0,
            json.dumps({"terminals": [{"address": "t4kw", "state": "live", "status": "done"}]})
            if cmd[1] == "ls"
            else "",
            "",
        ),
    )
    worker.transcript_tracker = FakeTracker()
    worker.last_reply_target = {"to_id": "ceo-id", "room_id": "direct:t4kw", "reply_to_id": 972}
    worker._last_reply_target_is_human = True
    worker.last_forwarded_snapshot = "prev"
    worker.last_activity_ts = time.time()
    worker._last_tx_cursor = TranscriptCursor(cli_kind="agy", source_path="/tmp/fake-transcript.jsonl", line_count=5)

    assert worker.check_followup_once() is None
    assert worker.last_reply_target is None
    assert fake_broker.sent_messages == []







