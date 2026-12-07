from __future__ import annotations

import json
import sqlite3
import subprocess
import threading
import time
from pathlib import Path
from typing import Any

import cli_transcripts as ct
import herdr_bridge as hb
from tests.test_herdr_bridge import FakeBrokerServer, _make_worker, fake_broker  # noqa: F401


def _write_jsonl(path: Path, records: list[dict[str, Any]]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text("\n".join(json.dumps(r, ensure_ascii=False) for r in records) + "\n", encoding="utf-8")


def _append_jsonl(path: Path, records: list[dict[str, Any]]) -> None:
    with path.open("a", encoding="utf-8") as fh:
        for r in records:
            fh.write(json.dumps(r, ensure_ascii=False) + "\n")


def test_agy_transcript_extracts_live_steps_full_untruncated_final_reply(tmp_path: Path) -> None:
    cid = "conv-agy-001"
    log_dir = tmp_path / ".gemini" / "antigravity-cli" / "brain" / cid / ".system_generated" / "logs"
    compact = log_dir / "transcript.jsonl"
    full = log_dir / "transcript_full.jsonl"

    initial = [
        {"step_index": 1, "type": "USER_INPUT", "content": "이전 질문"},
        {"step_index": 2, "type": "PLANNER_RESPONSE", "content": "이전 답변"},
    ]
    _write_jsonl(compact, initial)
    _write_jsonl(full, initial)

    tracker = ct.CliTranscriptTracker(home_dir=tmp_path)
    cursor = tracker.snapshot_cursor(cli_kind="agy", conversation_id=cid)
    assert cursor.line_count == 2

    # Turn starts with user prompt + update_steps + tool_call (still working)
    mid_records = [
        {"step_index": 3, "type": "USER_INPUT", "content": "<USER_REQUEST>\n[peers-bridge · CEO] 표 만들어줘\n</USER_REQUEST>"},
        {
            "step_index": 4,
            "type": "PLANNER_RESPONSE",
            "thinking": "내부 생각...",
            "tool_calls": [
                {
                    "name": "update_steps",
                    "arguments": {
                        "steps": [
                            {"title": "데이터 수집", "status": "done"},
                            {"title": "마크다운 표 생성", "status": "in_progress"},
                            {"title": "검증", "status": "pending"},
                        ]
                    },
                }
            ],
        },
        {"step_index": 5, "type": "GENERIC", "content": "OK"},
    ]
    _append_jsonl(compact, mid_records)
    _append_jsonl(full, mid_records)

    st_mid = tracker.poll(cursor, prompt_marker="[peers-bridge · CEO] 표 만들어줘")
    assert st_mid.available is True
    assert st_mid.is_working is True
    assert st_mid.final_reply == ""
    assert "1/3단계" in st_mid.live_status and "마크다운 표 생성" in st_mid.live_status

    # Final PLANNER_RESPONSE (no tool_calls) — truncated in compact, full in transcript_full.jsonl!
    full_md = "**결과 요약**\n\n| 항목 | 상태 |\n|---|---|\n| AGY | 완료 |"
    _append_jsonl(
        compact,
        [{"step_index": 6, "type": "PLANNER_RESPONSE", "content": "**결과 요약**...", "truncated_fields": ["content"]}],
    )
    _append_jsonl(
        full,
        [{"step_index": 6, "type": "PLANNER_RESPONSE", "content": full_md}],
    )

    st_done = tracker.poll(cursor, prompt_marker="[peers-bridge · CEO] 표 만들어줘")
    assert st_done.is_working is False
    assert st_done.final_reply == full_md
    assert st_done.final_event_id == "agy:6"


def test_claude_codex_pi_gemini_and_opencode_final_output_extraction(tmp_path: Path) -> None:
    proj_dir = tmp_path / "work" / "demo-app"
    proj_dir.mkdir(parents=True)
    tracker = ct.CliTranscriptTracker(home_dir=tmp_path)

    # 1) Claude Code
    claude_enc = ct._encode_claude_cwd(str(proj_dir))
    claude_file = tmp_path / ".claude" / "projects" / claude_enc / "sess-cl-1.jsonl"
    _write_jsonl(claude_file, [{"type": "session-owner", "sessionId": "sess-cl-1"}])
    c_cur = tracker.snapshot_cursor(cli_kind="claude", conversation_id="sess-cl-1", cwd=str(proj_dir))
    _append_jsonl(
        claude_file,
        [
            {"type": "user", "message": {"role": "user", "content": "[peers-bridge · CEO] 클로드 확인"}},
            {
                "type": "assistant",
                "uuid": "a1",
                "isSidechain": False,
                "message": {
                    "role": "assistant",
                    "stop_reason": "tool_use",
                    "content": [
                        {"type": "thinking", "thinking": "생각 중"},
                        {"type": "tool_use", "name": "Bash", "input": {"description": "Run pytest"}},
                    ],
                },
            },
        ],
    )
    st_cl_mid = tracker.poll(c_cur, prompt_marker="[peers-bridge · CEO] 클로드 확인")
    assert st_cl_mid.is_working is True
    assert "Bash" in st_cl_mid.live_status and "Run pytest" in st_cl_mid.live_status
    assert st_cl_mid.final_reply == ""

    _append_jsonl(
        claude_file,
        [
            # Sidechain assistant output must be ignored!
            {
                "type": "assistant",
                "uuid": "side1",
                "isSidechain": True,
                "message": {"role": "assistant", "stop_reason": "end_turn", "content": [{"type": "text", "text": "사이드체인 무시"}]},
            },
            {
                "type": "assistant",
                "uuid": "a2",
                "isSidechain": False,
                "message": {
                    "role": "assistant",
                    "stop_reason": "end_turn",
                    "content": [
                        {"type": "thinking", "thinking": "내부 사고 제외"},
                        {"type": "text", "text": "클로드 최종 답변입니다."},
                    ],
                },
            },
        ],
    )
    st_cl_done = tracker.poll(c_cur, prompt_marker="[peers-bridge · CEO] 클로드 확인")
    assert st_cl_done.is_working is False
    assert st_cl_done.final_reply == "클로드 최종 답변입니다."

    # 2) OpenAI Codex
    codex_file = tmp_path / ".codex" / "sessions" / "2026" / "12" / "07" / "rollout-2026-12-07-cx1.jsonl"
    _write_jsonl(codex_file, [{"type": "session_meta", "payload": {"id": "cx1", "cwd": str(proj_dir)}}])
    cx_cur = tracker.snapshot_cursor(cli_kind="codex", cwd=str(proj_dir))
    _append_jsonl(
        codex_file,
        [
            {"type": "event_msg", "payload": {"type": "user_message", "message": "[peers-bridge · CEO] 코덱스 확인"}},
            {"type": "event_msg", "payload": {"type": "task_started", "turn_id": "t1"}},
            {"type": "response_item", "payload": {"type": "function_call", "name": "shell_command"}},
        ],
    )
    st_cx_mid = tracker.poll(cx_cur, prompt_marker="[peers-bridge · CEO] 코덱스 확인")
    assert st_cx_mid.is_working is True
    assert "shell_command" in st_cx_mid.live_status

    _append_jsonl(
        codex_file,
        [
            {
                "type": "event_msg",
                "payload": {"type": "task_complete", "turn_id": "t1", "last_agent_message": "코덱스 **최종** 결과입니다."},
            }
        ],
    )
    st_cx_done = tracker.poll(cx_cur, prompt_marker="[peers-bridge · CEO] 코덱스 확인")
    assert st_cx_done.is_working is False
    assert st_cx_done.final_reply == "코덱스 **최종** 결과입니다."

    # 3) Pi Coding Agent
    pi_dir = tmp_path / ".pi" / "agent" / "sessions" / ct._encode_pi_cwd_dir(str(proj_dir))
    pi_file = pi_dir / "2026-12-07T01-00-00Z_pi1.jsonl"
    _write_jsonl(pi_file, [{"type": "session", "id": "pi1", "cwd": str(proj_dir)}])
    pi_cur = tracker.snapshot_cursor(cli_kind="pi", cwd=str(proj_dir))
    _append_jsonl(
        pi_file,
        [
            {"type": "message", "id": "u1", "message": {"role": "user", "content": [{"type": "text", "text": "[peers-bridge · CEO] 파이 확인"}]}},
            {
                "type": "message",
                "id": "m1",
                "message": {
                    "role": "assistant",
                    "stopReason": "toolUse",
                    "content": [
                        {"type": "thinking", "thinking": "hidden"},
                        {"type": "text", "text": "중간 멘트는 최종 출력이 아님"},
                        {"type": "toolCall", "name": "bash"},
                    ],
                },
            },
        ],
    )
    st_pi_mid = tracker.poll(pi_cur, prompt_marker="[peers-bridge · CEO] 파이 확인")
    assert st_pi_mid.is_working is True
    assert "bash" in st_pi_mid.live_status
    assert st_pi_mid.final_reply == ""

    _append_jsonl(
        pi_file,
        [
            {"type": "message", "id": "tr1", "message": {"role": "toolResult", "toolName": "bash", "content": [{"type": "text", "text": "ok"}]}},
            {
                "type": "message",
                "id": "m2",
                "message": {
                    "role": "assistant",
                    "stopReason": "stop",
                    "content": [
                        {"type": "thinking", "thinking": "생각 제외"},
                        {"type": "text", "text": "파이 최종 답변 완료!"},
                    ],
                },
            },
        ],
    )
    st_pi_done = tracker.poll(pi_cur, prompt_marker="[peers-bridge · CEO] 파이 확인")
    assert st_pi_done.is_working is False
    assert st_pi_done.final_reply == "파이 최종 답변 완료!"

    # 4) Gemini CLI
    gem_file = tmp_path / ".gemini" / "tmp" / "demo-app" / "chats" / "session-2026-12-07-g1.json"
    gem_file.parent.mkdir(parents=True, exist_ok=True)
    gem_file.write_text(json.dumps({"sessionId": "g1", "messages": [{"type": "info", "content": "ready"}]}), encoding="utf-8")
    g_cur = tracker.snapshot_cursor(cli_kind="gemini", conversation_id="g1", cwd=str(proj_dir))
    gem_file.write_text(
        json.dumps(
            {
                "sessionId": "g1",
                "messages": [
                    {"type": "info", "content": "ready"},
                    {"id": "u1", "type": "user", "content": "[peers-bridge · CEO] 제미나이 확인"},
                    {"id": "g1", "type": "gemini", "thoughts": ["내부 사고"], "content": "제미나이 최종 답변입니다."},
                ],
            },
            ensure_ascii=False,
        ),
        encoding="utf-8",
    )
    st_g = tracker.poll(g_cur, prompt_marker="[peers-bridge · CEO] 제미나이 확인")
    assert st_g.is_working is False
    assert st_g.final_reply == "제미나이 최종 답변입니다."

    # 5) OpenCode (SQLite read-only)
    oc_db = tmp_path / ".local" / "share" / "opencode" / "opencode.db"
    oc_db.parent.mkdir(parents=True, exist_ok=True)
    con = sqlite3.connect(str(oc_db))
    con.execute("CREATE TABLE session (id TEXT PRIMARY KEY, directory TEXT, time_updated INTEGER)")
    con.execute("CREATE TABLE message (id TEXT PRIMARY KEY, session_id TEXT, time_created INTEGER, data TEXT)")
    con.execute("CREATE TABLE part (id TEXT PRIMARY KEY, message_id TEXT, session_id TEXT, time_created INTEGER, data TEXT)")
    con.execute("INSERT INTO session VALUES (?, ?, ?)", ("ses_1", ct._normalize_cwd(str(proj_dir)), 1000))
    con.commit()
    con.close()

    oc_cur = tracker.snapshot_cursor(cli_kind="opencode", conversation_id="ses_1", cwd=str(proj_dir))
    con = sqlite3.connect(str(oc_db))
    con.execute(
        "INSERT INTO message VALUES (?, ?, ?, ?)",
        ("msg_u1", "ses_1", 2000, json.dumps({"role": "user"})),
    )
    con.execute(
        "INSERT INTO part VALUES (?, ?, ?, ?, ?)",
        ("prt_u1", "msg_u1", "ses_1", 2001, json.dumps({"type": "text", "text": "[peers-bridge · CEO] 오픈코드 확인"})),
    )
    con.execute(
        "INSERT INTO message VALUES (?, ?, ?, ?)",
        ("msg_a1", "ses_1", 2010, json.dumps({"role": "assistant", "finish": "stop", "time": {"completed": 2020}})),
    )
    con.execute(
        "INSERT INTO part VALUES (?, ?, ?, ?, ?)",
        ("prt_r1", "msg_a1", "ses_1", 2011, json.dumps({"type": "reasoning", "text": "hidden reasoning"})),
    )
    con.execute(
        "INSERT INTO part VALUES (?, ?, ?, ?, ?)",
        ("prt_t1", "msg_a1", "ses_1", 2012, json.dumps({"type": "text", "text": "오픈코드 최종 출력입니다."})),
    )
    con.commit()
    con.close()

    st_oc = tracker.poll(oc_cur, prompt_marker="[peers-bridge · CEO] 오픈코드 확인")
    assert st_oc.available is True
    assert st_oc.is_working is False
    assert st_oc.final_reply == "오픈코드 최종 출력입니다."


def test_herdr_worker_relays_live_steps_and_prefers_structured_transcript_output(
    fake_broker: FakeBrokerServer, tmp_path: Path
) -> None:
    cid = "conv-live-relay"
    log_dir = tmp_path / ".gemini" / "antigravity-cli" / "brain" / cid / ".system_generated" / "logs"
    tx_path = log_dir / "transcript.jsonl"
    _write_jsonl(tx_path, [{"step_index": 1, "type": "USER_INPUT", "content": "init"}])

    tracker = ct.CliTranscriptTracker(home_dir=tmp_path)
    wait_blocked = threading.Event()
    unblock_wait = threading.Event()

    class NoisyTerminalHc(hb.HcRunner):
        def list_terminals(self) -> list[dict[str, Any]]:
            return [{"address": "t4kw", "agent": "antigravity", "state": "live", "status": "working"}]

        def read(self, terminal: str, lines: int = 200) -> str:
            # Terminal screen is noisy/truncated — worker must prefer clean transcript.jsonl!
            return "● Explored 3 files\n⣽ Running command...\n> \n"

        def send(self, terminal: str, text: str) -> None:
            _append_jsonl(
                tx_path,
                [
                    {"step_index": 2, "type": "USER_INPUT", "content": f"<USER_REQUEST>\n{text}\n</USER_REQUEST>"},
                    {
                        "step_index": 3,
                        "type": "PLANNER_RESPONSE",
                        "tool_calls": [
                            {
                                "name": "update_steps",
                                "arguments": {
                                    "steps": [
                                        {"title": "분석", "status": "done"},
                                        {"title": "코드 반영", "status": "in_progress"},
                                    ]
                                },
                            }
                        ],
                    },
                ],
            )

        def wait(self, terminal: str, timeout_sec: float = 300.0) -> tuple[bool, str]:
            wait_blocked.set()
            unblock_wait.wait(timeout=5.0)
            return True, ""

    worker = _make_worker(
        fake_broker,
        tmp_path,
        session=hb.SessionConfig(alias="LeadBot", terminal="t4kw", conversation_id=cid),
        hc_runner_fn=lambda *a, **kw: subprocess.CompletedProcess(a[0], 0, "", ""),
    )
    worker.hc = NoisyTerminalHc()
    worker.transcript_tracker = tracker
    worker.reply_poll_sec = 0.08
    worker.timeout_sec = 10.0

    msg = {
        "id": 991,
        "from_id": "ceo-id",
        "from_alias": "CEO",
        "from_role": "human",
        "room_id": "direct:t4kw",
        "text": "멀티 CLI 최종 출력 적용해줘",
    }
    t = threading.Thread(target=worker.handle_message, args=(msg,), daemon=True)
    t.start()
    assert wait_blocked.wait(timeout=2.0)

    # Wait briefly for live step relay to hit broker activity
    deadline = time.time() + 2.5
    while time.time() < deadline:
        if any("1/2단계" in a.get("activity_detail", "") for a in fake_broker.activities):
            break
        time.sleep(0.05)
    assert any(
        "1/2단계" in a.get("activity_detail", "") and "코드 반영" in a.get("activity_detail", "")
        for a in fake_broker.activities
    )

    # Instant mid-work "뭐해?" gets the structured live step right away
    assert (
        worker.handle_message(
            {
                "id": 992,
                "from_id": "ceo-id",
                "from_alias": "CEO",
                "from_role": "human",
                "room_id": "direct:t4kw",
                "text": "뭐해?",
            }
        )
        == "quick_status_replied"
    )
    assert "1/2단계" in fake_broker.sent_messages[-1]["text"]

    # Now CLI finishes -> clean Markdown table in transcript.jsonl is delivered immediately!
    clean_final = "**멀티 CLI 적용 완료**\n\n| CLI | 지원 |\n|---|---|\n| agy · claude · codex · pi · gemini · opencode | ✅ |"
    _append_jsonl(tx_path, [{"step_index": 4, "type": "PLANNER_RESPONSE", "content": clean_final}])

    t.join(timeout=3.0)
    assert not t.is_alive()
    assert fake_broker.sent_messages[-1]["text"] == clean_final
    unblock_wait.set()
