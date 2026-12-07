#!/usr/bin/env python3
"""Structured session-transcript reader for coding CLIs.

Extracts 100% clean, user-facing final assistant responses and live step/tool
progress directly from each CLI's structured local session store — avoiding
fragile ANSI terminal scraping whenever a supported CLI is detected.

Supported CLIs (verified against real local session stores):
  - Antigravity (`agy` / `antigravity`): ~/.gemini/antigravity-cli/brain/<id>/.system_generated/logs/transcript.jsonl
  - Claude Code (`claude`):              ~/.claude/projects/<encoded-cwd>/<session>.jsonl
  - OpenAI Codex (`codex`):              ~/.codex/sessions/YYYY/MM/DD/rollout-*.jsonl
  - Pi Coding Agent (`pi`):              ~/.pi/agent/sessions/--<encoded-cwd>--/*.jsonl
  - Gemini CLI (`gemini`):               ~/.gemini/tmp/<project>/chats/session-*.json
  - OpenCode (`opencode`):               ~/.local/share/opencode/opencode.db (SQLite read-only)

Standard library only. Safe to import from any bridge or script.
"""

from __future__ import annotations

import glob
import json
import os
import re
import sqlite3
import time
from dataclasses import dataclass
from pathlib import Path
from typing import Any

SUPPORTED_CLIS = ("agy", "claude", "codex", "pi", "gemini", "opencode")

_CLI_ALIASES: dict[str, str] = {
    "agy": "agy",
    "antigravity": "agy",
    "antigravity-cli": "agy",
    "claude": "claude",
    "claude-code": "claude",
    "codex": "codex",
    "openai-codex": "codex",
    "pi": "pi",
    "pi-coding-agent": "pi",
    "gemini": "gemini",
    "gemini-cli": "gemini",
    "opencode": "opencode",
}


def normalize_cli_kind(raw: str | None) -> str:
    """Normalize a Herdr `agent` field or CLI binary name to a canonical kind."""
    s = str(raw or "").strip().lower()
    if not s:
        return ""
    if s in _CLI_ALIASES:
        return _CLI_ALIASES[s]
    base = os.path.basename(s)
    if base in _CLI_ALIASES:
        return _CLI_ALIASES[base]
    for prefix, canonical in _CLI_ALIASES.items():
        if base.startswith(prefix):
            return canonical
    return ""


@dataclass
class TranscriptCursor:
    """Baseline captured right before sending a prompt to a CLI session."""

    cli_kind: str = ""
    source_path: str = ""
    session_id: str = ""
    cwd: str = ""
    line_count: int = 0
    started_ts: float = 0.0
    last_event_id: str = ""
    last_time_ms: int = 0


@dataclass
class TranscriptState:
    """Structured turn state returned by polling a CLI's local transcript."""

    cli_kind: str = ""
    source_path: str = ""
    available: bool = False
    turn_started: bool = False
    is_working: bool = False
    live_status: str = ""
    final_reply: str = ""
    final_event_id: str = ""
    line_count: int = 0
    last_time_ms: int = 0
    last_user_prompt: str = ""


def _home_dir(home_override: Path | str | None = None) -> Path:
    if home_override is not None:
        return Path(home_override).expanduser()
    return Path.home()


def _normalize_cwd(cwd: str) -> str:
    s = (cwd or "").strip()
    if not s:
        return ""
    try:
        return os.path.realpath(os.path.expanduser(s))
    except Exception:
        return s.rstrip("/")


def _read_jsonl_lines(path: Path) -> list[str]:
    try:
        return path.read_text(encoding="utf-8", errors="replace").splitlines()
    except OSError:
        return []


def _parse_json_line(line: str) -> dict[str, Any] | None:
    s = line.strip()
    if not s:
        return None
    try:
        obj = json.loads(s)
        return obj if isinstance(obj, dict) else None
    except Exception:
        return None


def _read_full_jsonl_line(compact_path: Path, line_idx: int) -> dict[str, Any] | None:
    """Read an untruncated line from companion `transcript_full.jsonl` when available."""
    full_path = compact_path.with_name("transcript_full.jsonl")
    if not full_path.is_file():
        return None
    try:
        with full_path.open("r", encoding="utf-8", errors="replace") as fh:
            for idx, raw in enumerate(fh):
                if idx == line_idx:
                    return _parse_json_line(raw)
    except OSError:
        return None
    return None


def _short_summary(text: str, limit: int = 110) -> str:
    clean = " ".join(str(text or "").split()).strip()
    if len(clean) <= limit:
        return clean
    return clean[: limit - 1].rstrip() + "…"


# ---------------------------------------------------------------------------
# 1. Antigravity CLI (`agy`)
# ---------------------------------------------------------------------------

def _find_agy_transcript(
    *,
    home: Path,
    conversation_id: str = "",
    started_ts: float = 0.0,
    prompt_marker: str = "",
) -> Path | None:
    brain_root = home / ".gemini" / "antigravity-cli" / "brain"
    cid = (conversation_id or "").strip()
    if cid:
        direct = brain_root / cid / ".system_generated" / "logs" / "transcript.jsonl"
        if direct.is_file():
            return direct

    if not brain_root.is_dir():
        return None
    candidates = sorted(
        (Path(p) for p in glob.glob(str(brain_root / "*" / ".system_generated" / "logs" / "transcript.jsonl"))),
        key=lambda p: p.stat().st_mtime if p.is_file() else 0.0,
        reverse=True,
    )
    if not candidates:
        return None
    marker = (prompt_marker or "").strip()
    if marker:
        for cand in candidates[:8]:
            try:
                if started_ts > 0 and cand.stat().st_mtime < started_ts - 120:
                    continue
                tail = cand.read_text(encoding="utf-8", errors="replace")[-32768:]
                if marker in tail:
                    return cand
            except OSError:
                continue
    return None


def _extract_agy_live_status(tool_calls: list[Any]) -> str:
    for call in reversed(tool_calls):
        if not isinstance(call, dict):
            continue
        name = str(call.get("name") or call.get("function") or "").strip()
        args = call.get("arguments") or call.get("args") or {}
        if isinstance(args, str):
            try:
                args = json.loads(args)
            except Exception:
                args = {}
        if not isinstance(args, dict):
            args = {}
        if name == "update_steps" and isinstance(args.get("steps"), list):
            steps = [s for s in args["steps"] if isinstance(s, dict)]
            done_n = sum(1 for s in steps if s.get("status") == "done")
            in_prog = next((str(s.get("title") or "").strip() for s in steps if s.get("status") == "in_progress"), "")
            if in_prog:
                return _short_summary(f"{done_n}/{len(steps)}단계 · {in_prog}")
            if steps:
                return _short_summary(f"{done_n}/{len(steps)}단계 진행 중")
        summary = str(args.get("toolSummary") or args.get("Description") or "").strip()
        if summary:
            return _short_summary(summary)
        path_arg = str(args.get("Path") or "").strip()
        if name and path_arg:
            return _short_summary(f"{name}: {os.path.basename(path_arg)}")
        if name:
            return _short_summary(f"{name} 실행 중")
    return ""


def _parse_agy_transcript(
    path: Path,
    cursor: TranscriptCursor,
    *,
    prompt_marker: str = "",
) -> TranscriptState:
    lines = _read_jsonl_lines(path)
    state = TranscriptState(
        cli_kind="agy",
        source_path=str(path),
        available=True,
        line_count=len(lines),
    )
    start_idx = max(0, cursor.line_count)
    if start_idx > len(lines):
        start_idx = 0

    marker = (prompt_marker or "").strip()
    events: list[tuple[int, dict[str, Any]]] = []
    for idx in range(start_idx, len(lines)):
        obj = _parse_json_line(lines[idx])
        if obj is not None:
            events.append((idx, obj))

    # If a prompt_marker is given, narrow to events starting at the last matching USER_INPUT.
    if marker:
        marker_pos = -1
        for pos in range(len(events) - 1, -1, -1):
            _, obj = events[pos]
            if obj.get("type") == "USER_INPUT" and marker in str(obj.get("content") or ""):
                marker_pos = pos
                break
        if marker_pos >= 0:
            state.turn_started = True
            events = events[marker_pos + 1 :]
        elif events:
            # Check if marker was slightly before start_idx (e.g., cursor captured late)
            for idx in range(min(len(lines), start_idx) - 1, max(-1, start_idx - 25), -1):
                obj = _parse_json_line(lines[idx])
                if obj and obj.get("type") == "USER_INPUT" and marker in str(obj.get("content") or ""):
                    state.turn_started = True
                    break
            if not state.turn_started:
                return state
        else:
            return state
    else:
        if not events:
            return state
        state.turn_started = True

    last_final_text = ""
    last_final_id = ""
    last_live = ""
    working = False
    saw_any_response = False

    for idx, obj in events:
        etype = str(obj.get("type") or "")
        if etype == "USER_INPUT":
            # Newer user turn started; reset working state for this slice.
            u_text = str(obj.get("content") or "").strip()
            if u_text:
                state.last_user_prompt = u_text
            working = True
            last_final_text = ""
            last_final_id = ""
            continue
        if etype == "PLANNER_RESPONSE":
            saw_any_response = True
            tcalls = obj.get("tool_calls") or obj.get("toolCalls") or []
            if isinstance(tcalls, list) and len(tcalls) > 0:
                working = True
                last_final_text = ""
                last_final_id = ""
                st = _extract_agy_live_status(tcalls)
                if st:
                    last_live = st
            else:
                content = obj.get("content")
                trunc = obj.get("truncated_fields")
                if isinstance(trunc, list) and "content" in trunc:
                    full_obj = _read_full_jsonl_line(path, idx)
                    if full_obj and isinstance(full_obj.get("content"), str):
                        content = full_obj["content"]
                text = str(content or "").strip()
                if text:
                    last_final_text = text
                    last_final_id = f"agy:{obj.get('step_index', idx)}"
                    working = False
        elif etype in ("GENERIC", "SYSTEM_MESSAGE", "TOOL_RESULT"):
            # Tool output or system notification arrived -> planner is still processing.
            if saw_any_response or state.turn_started:
                working = True
                last_final_text = ""
                last_final_id = ""

    if not saw_any_response and state.turn_started and marker:
        working = True

    state.is_working = working
    state.live_status = last_live
    if not working and last_final_text:
        state.final_reply = last_final_text
        state.final_event_id = last_final_id
    return state


# ---------------------------------------------------------------------------
# 2. Claude Code (`claude`)
# ---------------------------------------------------------------------------

def _encode_claude_cwd(cwd: str) -> str:
    norm = _normalize_cwd(cwd)
    if not norm:
        return ""
    return re.sub(r"[^A-Za-z0-9_-]", "-", norm)


def _find_claude_transcript(
    *,
    home: Path,
    session_id: str = "",
    cwd: str = "",
    started_ts: float = 0.0,
    prompt_marker: str = "",
) -> Path | None:
    proj_root = home / ".claude" / "projects"
    if not proj_root.is_dir():
        return None
    sid = (session_id or "").strip()
    enc = _encode_claude_cwd(cwd)
    search_dirs: list[Path] = []
    if enc and (proj_root / enc).is_dir():
        search_dirs.append(proj_root / enc)
    if sid:
        for d in search_dirs:
            cand = d / f"{sid}.jsonl"
            if cand.is_file():
                return cand
        for p in glob.glob(str(proj_root / "*" / f"{sid}.jsonl")):
            cand = Path(p)
            if cand.is_file():
                return cand

    candidates: list[Path] = []
    for d in search_dirs:
        candidates.extend(d.glob("*.jsonl"))
    if not candidates:
        candidates = [Path(p) for p in glob.glob(str(proj_root / "*" / "*.jsonl"))]
    candidates.sort(key=lambda p: p.stat().st_mtime if p.is_file() else 0.0, reverse=True)

    marker = (prompt_marker or "").strip()
    if marker:
        for cand in candidates[:10]:
            try:
                if started_ts > 0 and cand.stat().st_mtime < started_ts - 120:
                    continue
                tail = cand.read_text(encoding="utf-8", errors="replace")[-32768:]
                if marker in tail:
                    return cand
            except OSError:
                continue
    return candidates[0] if (candidates and enc and candidates[0].parent.name == enc) else None


def _extract_claude_text_and_tools(content: Any) -> tuple[str, list[dict[str, Any]]]:
    if isinstance(content, str):
        return content.strip(), []
    if not isinstance(content, list):
        return "", []
    texts: list[str] = []
    tools: list[dict[str, Any]] = []
    for item in content:
        if not isinstance(item, dict):
            continue
        itype = str(item.get("type") or "")
        if itype == "text":
            t = str(item.get("text") or "").strip()
            if t:
                texts.append(t)
        elif itype == "tool_use":
            tools.append(item)
    return "\n\n".join(texts).strip(), tools


def _claude_user_text(obj: dict[str, Any]) -> tuple[str, bool]:
    """Return `(user_prompt_text, is_tool_result_only)` for a Claude JSONL user entry."""
    msg = obj.get("message")
    if not isinstance(msg, dict):
        return "", False
    content = msg.get("content")
    if isinstance(content, str):
        return content, False
    if isinstance(content, list):
        has_tool_res = any(isinstance(x, dict) and x.get("type") == "tool_result" for x in content)
        texts = [str(x.get("text") or "") for x in content if isinstance(x, dict) and x.get("type") == "text"]
        joined = "\n".join(t for t in texts if t.strip())
        return joined, (has_tool_res and not joined)
    return "", False


def _parse_claude_transcript(
    path: Path,
    cursor: TranscriptCursor,
    *,
    prompt_marker: str = "",
) -> TranscriptState:
    lines = _read_jsonl_lines(path)
    state = TranscriptState(
        cli_kind="claude",
        source_path=str(path),
        available=True,
        line_count=len(lines),
    )
    start_idx = max(0, cursor.line_count)
    if start_idx > len(lines):
        start_idx = 0

    events: list[tuple[int, dict[str, Any]]] = []
    for idx in range(start_idx, len(lines)):
        obj = _parse_json_line(lines[idx])
        if obj is not None and not obj.get("isSidechain"):
            events.append((idx, obj))

    marker = (prompt_marker or "").strip()
    if marker:
        marker_pos = -1
        for pos in range(len(events) - 1, -1, -1):
            _, obj = events[pos]
            if obj.get("type") == "user":
                utxt, _ = _claude_user_text(obj)
                if marker in utxt:
                    marker_pos = pos
                    break
        if marker_pos >= 0:
            state.turn_started = True
            events = events[marker_pos + 1 :]
        elif events:
            for idx in range(min(len(lines), start_idx) - 1, max(-1, start_idx - 25), -1):
                obj = _parse_json_line(lines[idx])
                if obj and obj.get("type") == "user" and not obj.get("isSidechain"):
                    utxt, _ = _claude_user_text(obj)
                    if marker in utxt:
                        state.turn_started = True
                        break
            if not state.turn_started:
                return state
        else:
            return state
    else:
        if not events:
            return state
        state.turn_started = True

    last_final_text = ""
    last_final_id = ""
    last_live = ""
    working = False
    saw_assistant = False

    for idx, obj in events:
        etype = str(obj.get("type") or "")
        if etype == "user":
            utxt, is_tool_res = _claude_user_text(obj)
            if not is_tool_res and utxt.strip():
                state.last_user_prompt = utxt.strip()
            working = True
            if is_tool_res or not marker:
                last_final_text = ""
                last_final_id = ""
        elif etype == "assistant":
            msg = obj.get("message")
            if not isinstance(msg, dict):
                continue
            saw_assistant = True
            stop_reason = str(msg.get("stop_reason") or "").strip().lower()
            text, tools = _extract_claude_text_and_tools(msg.get("content"))
            if stop_reason == "tool_use" or tools:
                working = True
                last_final_text = ""
                last_final_id = ""
                if tools:
                    t0 = tools[-1]
                    tname = str(t0.get("name") or "").strip()
                    inp = t0.get("input") if isinstance(t0.get("input"), dict) else {}
                    desc = str(inp.get("description") or inp.get("command") or inp.get("file_path") or "").strip()
                    last_live = _short_summary(f"{tname}: {desc}" if desc else f"{tname} 실행 중")
            elif text:
                last_final_text = text
                last_final_id = f"claude:{obj.get('uuid') or idx}"
                working = False

    if not saw_assistant and state.turn_started and marker:
        working = True

    state.is_working = working
    state.live_status = last_live
    if not working and last_final_text:
        state.final_reply = last_final_text
        state.final_event_id = last_final_id
    return state


# ---------------------------------------------------------------------------
# 3. OpenAI Codex CLI (`codex`)
# ---------------------------------------------------------------------------

def _codex_session_matches(path: Path, session_id: str, norm_cwd: str) -> bool:
    if session_id and session_id in path.name:
        return True
    try:
        with path.open("r", encoding="utf-8", errors="replace") as fh:
            for _ in range(5):
                raw = fh.readline()
                if not raw:
                    break
                obj = _parse_json_line(raw)
                if not obj or obj.get("type") != "session_meta":
                    continue
                payload = obj.get("payload")
                if not isinstance(payload, dict):
                    continue
                if session_id and str(payload.get("id") or payload.get("session_id") or "") == session_id:
                    return True
                if norm_cwd and _normalize_cwd(str(payload.get("cwd") or "")) == norm_cwd:
                    return True
    except OSError:
        return False
    return False


def _find_codex_transcript(
    *,
    home: Path,
    session_id: str = "",
    cwd: str = "",
    started_ts: float = 0.0,
    prompt_marker: str = "",
) -> Path | None:
    root = home / ".codex" / "sessions"
    if not root.is_dir():
        return None
    candidates = sorted(
        (Path(p) for p in glob.glob(str(root / "**" / "rollout-*.jsonl"), recursive=True)),
        key=lambda p: p.stat().st_mtime if p.is_file() else 0.0,
        reverse=True,
    )
    if not candidates:
        return None
    norm_cwd = _normalize_cwd(cwd)
    sid = (session_id or "").strip()
    marker = (prompt_marker or "").strip()

    if marker:
        for cand in candidates[:12]:
            try:
                if started_ts > 0 and cand.stat().st_mtime < started_ts - 120:
                    continue
                tail = cand.read_text(encoding="utf-8", errors="replace")[-32768:]
                if marker in tail:
                    return cand
            except OSError:
                continue

    for cand in candidates[:15]:
        if _codex_session_matches(cand, sid, norm_cwd):
            return cand
    return None


def _parse_codex_transcript(
    path: Path,
    cursor: TranscriptCursor,
    *,
    prompt_marker: str = "",
) -> TranscriptState:
    lines = _read_jsonl_lines(path)
    state = TranscriptState(
        cli_kind="codex",
        source_path=str(path),
        available=True,
        line_count=len(lines),
    )
    start_idx = max(0, cursor.line_count)
    if start_idx > len(lines):
        start_idx = 0

    events: list[tuple[int, dict[str, Any]]] = []
    for idx in range(start_idx, len(lines)):
        obj = _parse_json_line(lines[idx])
        if obj is not None:
            events.append((idx, obj))

    marker = (prompt_marker or "").strip()
    if marker:
        marker_pos = -1
        for pos in range(len(events) - 1, -1, -1):
            _, obj = events[pos]
            payload = obj.get("payload") if isinstance(obj.get("payload"), dict) else {}
            if obj.get("type") == "event_msg" and payload.get("type") == "user_message":
                if marker in str(payload.get("message") or ""):
                    marker_pos = pos
                    break
            if obj.get("type") == "response_item" and payload.get("role") == "user":
                if marker in json.dumps(payload.get("content") or "", ensure_ascii=False):
                    marker_pos = pos
                    break
        if marker_pos >= 0:
            state.turn_started = True
            events = events[marker_pos + 1 :]
        elif events:
            for idx in range(min(len(lines), start_idx) - 1, max(-1, start_idx - 25), -1):
                if marker in lines[idx]:
                    state.turn_started = True
                    break
            if not state.turn_started:
                return state
        else:
            return state
    else:
        if not events:
            return state
        state.turn_started = True

    last_final_text = ""
    last_final_id = ""
    last_assistant_fallback = ""
    last_live = ""
    working = False
    saw_event = False

    for idx, obj in events:
        etype = str(obj.get("type") or "")
        payload = obj.get("payload") if isinstance(obj.get("payload"), dict) else {}
        ptype = str(payload.get("type") or "")

        if etype == "event_msg":
            if ptype == "user_message":
                umsg = str(payload.get("message") or "").strip()
                if umsg:
                    state.last_user_prompt = umsg
            if ptype == "task_started":
                saw_event = True
                working = True
                last_final_text = ""
                last_final_id = ""
            elif ptype == "task_complete":
                saw_event = True
                msg = str(payload.get("last_agent_message") or "").strip() or last_assistant_fallback
                if msg:
                    last_final_text = msg
                    last_final_id = f"codex:{payload.get('turn_id') or idx}"
                working = False
            elif ptype == "agent_message":
                msg = str(payload.get("message") or "").strip()
                if msg:
                    last_assistant_fallback = msg
        elif etype == "response_item":
            if ptype in ("function_call", "custom_tool_call", "web_search_call", "function_call_output"):
                saw_event = True
                working = True
                last_final_text = ""
                last_final_id = ""
                name = str(payload.get("name") or "").strip()
                if name:
                    last_live = _short_summary(f"{name} 실행 중")
            elif payload.get("role") == "assistant":
                parts = payload.get("content")
                if isinstance(parts, list):
                    texts = [
                        str(p.get("text") or "").strip()
                        for p in parts
                        if isinstance(p, dict) and p.get("type") in ("output_text", "text")
                    ]
                    joined = "\n\n".join(t for t in texts if t)
                    if joined:
                        last_assistant_fallback = joined

    if not saw_event and state.turn_started and marker:
        working = True

    state.is_working = working
    state.live_status = last_live
    if not working and last_final_text:
        state.final_reply = last_final_text
        state.final_event_id = last_final_id
    return state


# ---------------------------------------------------------------------------
# 4. Pi Coding Agent (`pi`)
# ---------------------------------------------------------------------------

def _encode_pi_cwd_dir(cwd: str) -> str:
    norm = _normalize_cwd(cwd).lstrip("/")
    if not norm:
        return ""
    slug = re.sub(r"[^A-Za-z0-9._-]", "-", norm)
    return f"--{slug}--"


def _find_pi_transcript(
    *,
    home: Path,
    session_id: str = "",
    cwd: str = "",
    started_ts: float = 0.0,
    prompt_marker: str = "",
) -> Path | None:
    root = home / ".pi" / "agent" / "sessions"
    if not root.is_dir():
        return None
    enc = _encode_pi_cwd_dir(cwd)
    sid = (session_id or "").strip()
    candidates: list[Path] = []
    if enc and (root / enc).is_dir():
        candidates.extend((root / enc).glob("*.jsonl"))
    if not candidates:
        candidates = [Path(p) for p in glob.glob(str(root / "*" / "*.jsonl"))]
    candidates.sort(key=lambda p: p.stat().st_mtime if p.is_file() else 0.0, reverse=True)
    if not candidates:
        return None
    if sid:
        for cand in candidates:
            if sid in cand.name:
                return cand
    marker = (prompt_marker or "").strip()
    if marker:
        for cand in candidates[:10]:
            try:
                if started_ts > 0 and cand.stat().st_mtime < started_ts - 120:
                    continue
                tail = cand.read_text(encoding="utf-8", errors="replace")[-32768:]
                if marker in tail:
                    return cand
            except OSError:
                continue
    return candidates[0] if (enc and candidates[0].parent.name == enc) else None


def _extract_pi_text_and_tools(content: Any) -> tuple[str, list[dict[str, Any]]]:
    if isinstance(content, str):
        return content.strip(), []
    if not isinstance(content, list):
        return "", []
    texts: list[str] = []
    tools: list[dict[str, Any]] = []
    for item in content:
        if not isinstance(item, dict):
            continue
        itype = str(item.get("type") or "")
        if itype == "text":
            t = str(item.get("text") or "").strip()
            if t:
                texts.append(t)
        elif itype in ("toolCall", "tool_use"):
            tools.append(item)
    return "\n\n".join(texts).strip(), tools


def _parse_pi_transcript(
    path: Path,
    cursor: TranscriptCursor,
    *,
    prompt_marker: str = "",
) -> TranscriptState:
    lines = _read_jsonl_lines(path)
    state = TranscriptState(
        cli_kind="pi",
        source_path=str(path),
        available=True,
        line_count=len(lines),
    )
    start_idx = max(0, cursor.line_count)
    if start_idx > len(lines):
        start_idx = 0

    events: list[tuple[int, dict[str, Any]]] = []
    for idx in range(start_idx, len(lines)):
        obj = _parse_json_line(lines[idx])
        if obj is not None:
            events.append((idx, obj))

    marker = (prompt_marker or "").strip()
    if marker:
        marker_pos = -1
        for pos in range(len(events) - 1, -1, -1):
            _, obj = events[pos]
            if obj.get("type") == "message":
                msg = obj.get("message") if isinstance(obj.get("message"), dict) else {}
                if msg.get("role") == "user":
                    utxt, _ = _extract_pi_text_and_tools(msg.get("content"))
                    if marker in utxt:
                        marker_pos = pos
                        break
        if marker_pos >= 0:
            state.turn_started = True
            events = events[marker_pos + 1 :]
        elif events:
            for idx in range(min(len(lines), start_idx) - 1, max(-1, start_idx - 25), -1):
                if marker in lines[idx]:
                    state.turn_started = True
                    break
            if not state.turn_started:
                return state
        else:
            return state
    else:
        if not events:
            return state
        state.turn_started = True

    last_final_text = ""
    last_final_id = ""
    last_live = ""
    working = False
    saw_assistant = False

    for idx, obj in events:
        if obj.get("type") != "message":
            continue
        msg = obj.get("message")
        if not isinstance(msg, dict):
            continue
        role = str(msg.get("role") or "")
        if role in ("user", "toolResult"):
            if role == "user":
                utxt, _ = _extract_pi_text_and_tools(msg.get("content"))
                if utxt.strip():
                    state.last_user_prompt = utxt.strip()
            working = True
            last_final_text = ""
            last_final_id = ""
        elif role == "assistant":
            saw_assistant = True
            stop_reason = str(msg.get("stopReason") or msg.get("stop_reason") or "").strip()
            text, tools = _extract_pi_text_and_tools(msg.get("content"))
            if stop_reason.lower() in ("tooluse", "tool_use") or tools:
                working = True
                last_final_text = ""
                last_final_id = ""
                if tools:
                    tname = str(tools[-1].get("name") or "").strip()
                    if tname:
                        last_live = _short_summary(f"{tname} 실행 중")
            elif text:
                last_final_text = text
                last_final_id = f"pi:{obj.get('id') or idx}"
                working = False

    if not saw_assistant and state.turn_started and marker:
        working = True

    state.is_working = working
    state.live_status = last_live
    if not working and last_final_text:
        state.final_reply = last_final_text
        state.final_event_id = last_final_id
    return state


# ---------------------------------------------------------------------------
# 5. Gemini CLI (`gemini`)
# ---------------------------------------------------------------------------

def _find_gemini_transcript(
    *,
    home: Path,
    session_id: str = "",
    cwd: str = "",
    started_ts: float = 0.0,
    prompt_marker: str = "",
) -> Path | None:
    root = home / ".gemini" / "tmp"
    if not root.is_dir():
        return None
    candidates = sorted(
        (Path(p) for p in glob.glob(str(root / "*" / "chats" / "session-*.json"))),
        key=lambda p: p.stat().st_mtime if p.is_file() else 0.0,
        reverse=True,
    )
    if not candidates:
        return None
    sid = (session_id or "").strip()
    if sid:
        for cand in candidates:
            if sid in cand.name:
                return cand
    marker = (prompt_marker or "").strip()
    if marker:
        for cand in candidates[:12]:
            try:
                if started_ts > 0 and cand.stat().st_mtime < started_ts - 120:
                    continue
                if marker in cand.read_text(encoding="utf-8", errors="replace"):
                    return cand
            except OSError:
                continue
    cwd_base = os.path.basename(_normalize_cwd(cwd)).lower() if cwd else ""
    if cwd_base:
        for cand in candidates[:12]:
            if cand.parent.parent.name.lower() == cwd_base:
                return cand
    return None


def _gemini_content_to_text(content: Any) -> str:
    if isinstance(content, str):
        return content.strip()
    if isinstance(content, list):
        parts: list[str] = []
        for item in content:
            if isinstance(item, str) and item.strip():
                parts.append(item.strip())
            elif isinstance(item, dict):
                t = str(item.get("text") or "").strip()
                if t:
                    parts.append(t)
        return "\n\n".join(parts).strip()
    return ""


def _parse_gemini_transcript(
    path: Path,
    cursor: TranscriptCursor,
    *,
    prompt_marker: str = "",
) -> TranscriptState:
    try:
        data = json.loads(path.read_text(encoding="utf-8", errors="replace"))
    except Exception:
        return TranscriptState(cli_kind="gemini", source_path=str(path), available=False)
    msgs = data.get("messages") if isinstance(data, dict) else None
    if not isinstance(msgs, list):
        return TranscriptState(cli_kind="gemini", source_path=str(path), available=True)

    state = TranscriptState(
        cli_kind="gemini",
        source_path=str(path),
        available=True,
        line_count=len(msgs),
    )
    start_idx = max(0, cursor.line_count)
    if start_idx > len(msgs):
        start_idx = 0
    slice_msgs = [(idx, m) for idx, m in enumerate(msgs[start_idx:], start=start_idx) if isinstance(m, dict)]

    marker = (prompt_marker or "").strip()
    if marker:
        marker_pos = -1
        for pos in range(len(slice_msgs) - 1, -1, -1):
            _, m = slice_msgs[pos]
            if m.get("type") == "user" and marker in _gemini_content_to_text(m.get("content")):
                marker_pos = pos
                break
        if marker_pos >= 0:
            state.turn_started = True
            slice_msgs = slice_msgs[marker_pos + 1 :]
        elif slice_msgs:
            for idx in range(min(len(msgs), start_idx) - 1, max(-1, start_idx - 10), -1):
                m = msgs[idx]
                if isinstance(m, dict) and m.get("type") == "user" and marker in _gemini_content_to_text(m.get("content")):
                    state.turn_started = True
                    break
            if not state.turn_started:
                return state
        else:
            return state
    else:
        if not slice_msgs:
            return state
        state.turn_started = True

    last_final_text = ""
    last_final_id = ""
    last_live = ""
    working = False
    saw_gemini = False

    for idx, m in slice_msgs:
        mtype = str(m.get("type") or "")
        if mtype == "user":
            working = True
            last_final_text = ""
            last_final_id = ""
        elif mtype == "gemini":
            saw_gemini = True
            tcalls = m.get("toolCalls")
            pending_tool = False
            if isinstance(tcalls, list) and tcalls:
                for tc in tcalls:
                    if isinstance(tc, dict) and tc.get("status") not in ("success", "error", "cancelled", "completed"):
                        if "result" not in tc:
                            pending_tool = True
                last_tc = tcalls[-1] if isinstance(tcalls[-1], dict) else {}
                tname = str(last_tc.get("name") or "").strip()
                if tname:
                    last_live = _short_summary(f"{tname} 실행 중")
            text = _gemini_content_to_text(m.get("content"))
            if pending_tool or (isinstance(tcalls, list) and tcalls and not text):
                working = True
                last_final_text = ""
                last_final_id = ""
            elif text:
                last_final_text = text
                last_final_id = f"gemini:{m.get('id') or idx}"
                working = False

    if not saw_gemini and state.turn_started and marker:
        working = True

    state.is_working = working
    state.live_status = last_live
    if not working and last_final_text:
        state.final_reply = last_final_text
        state.final_event_id = last_final_id
    return state


# ---------------------------------------------------------------------------
# 6. OpenCode (`opencode`) — SQLite read-only
# ---------------------------------------------------------------------------

def _find_opencode_db(home: Path) -> Path | None:
    db_path = home / ".local" / "share" / "opencode" / "opencode.db"
    return db_path if db_path.is_file() else None


def _parse_opencode_transcript(
    db_path: Path,
    cursor: TranscriptCursor,
    *,
    prompt_marker: str = "",
) -> TranscriptState:
    state = TranscriptState(cli_kind="opencode", source_path=str(db_path), available=False)
    try:
        con = sqlite3.connect(f"file:{db_path}?mode=ro", uri=True, timeout=1.0)
    except Exception:
        return state
    try:
        sid = (cursor.session_id or "").strip()
        norm_cwd = _normalize_cwd(cursor.cwd)
        if not sid and norm_cwd:
            row = con.execute(
                "SELECT id FROM session WHERE directory = ? ORDER BY time_updated DESC LIMIT 1",
                (norm_cwd,),
            ).fetchone()
            if row:
                sid = str(row[0])
        if not sid and prompt_marker:
            row = con.execute(
                "SELECT session_id FROM part WHERE data LIKE ? ORDER BY time_created DESC LIMIT 1",
                (f"%{prompt_marker}%",),
            ).fetchone()
            if row:
                sid = str(row[0])
        if not sid:
            return state

        state.available = True
        min_ts = max(0, cursor.last_time_ms)
        rows = con.execute(
            "SELECT id, time_created, data FROM message WHERE session_id = ? AND time_created > ? ORDER BY time_created ASC",
            (sid, min_ts),
        ).fetchall()
        if not rows:
            return state

        marker = (prompt_marker or "").strip()
        parsed_rows: list[tuple[str, int, dict[str, Any], list[dict[str, Any]]]] = []
        for mid, t_created, raw_data in rows:
            try:
                md = json.loads(raw_data)
            except Exception:
                continue
            if not isinstance(md, dict):
                continue
            p_rows = con.execute(
                "SELECT data FROM part WHERE message_id = ? ORDER BY time_created ASC",
                (mid,),
            ).fetchall()
            parts: list[dict[str, Any]] = []
            for (praw,) in p_rows:
                try:
                    pd = json.loads(praw)
                    if isinstance(pd, dict):
                        parts.append(pd)
                except Exception:
                    continue
            parsed_rows.append((str(mid), int(t_created or 0), md, parts))

        if marker:
            marker_pos = -1
            for pos in range(len(parsed_rows) - 1, -1, -1):
                _, _, md, parts = parsed_rows[pos]
                if md.get("role") == "user":
                    utxt = "\n".join(str(p.get("text") or "") for p in parts if p.get("type") == "text")
                    if marker in utxt:
                        marker_pos = pos
                        break
            if marker_pos >= 0:
                state.turn_started = True
                parsed_rows = parsed_rows[marker_pos + 1 :]
            else:
                return state
        else:
            state.turn_started = True

        last_final_text = ""
        last_final_id = ""
        last_live = ""
        working = False
        max_time = min_ts

        for mid, t_created, md, parts in parsed_rows:
            if t_created > max_time:
                max_time = t_created
            role = str(md.get("role") or "")
            if role == "user":
                working = True
                last_final_text = ""
                last_final_id = ""
            elif role == "assistant":
                finish = str(md.get("finish") or "").strip().lower()
                completed = bool((md.get("time") or {}).get("completed")) if isinstance(md.get("time"), dict) else False
                texts = [str(p.get("text") or "").strip() for p in parts if p.get("type") == "text"]
                tools = [p for p in parts if p.get("type") == "tool"]
                joined = "\n\n".join(t for t in texts if t).strip()
                if finish in ("tool-calls", "tool_calls") or (not completed and not finish):
                    working = True
                    last_final_text = ""
                    last_final_id = ""
                    if tools:
                        tlast = tools[-1]
                        tname = str(tlast.get("tool") or "").strip()
                        title = str((tlast.get("state") or {}).get("title") or "").strip() if isinstance(tlast.get("state"), dict) else ""
                        last_live = _short_summary(f"{tname}: {title}" if title else f"{tname} 실행 중")
                elif joined:
                    last_final_text = joined
                    last_final_id = f"opencode:{mid}"
                    working = False

        state.is_working = working
        state.live_status = last_live
        state.last_time_ms = max_time
        if not working and last_final_text:
            state.final_reply = last_final_text
            state.final_event_id = last_final_id
        return state
    finally:
        con.close()


# ---------------------------------------------------------------------------
# Public Multi-CLI Tracker Facade
# ---------------------------------------------------------------------------

class CliTranscriptTracker:
    """Multi-CLI structured session transcript tracker with automatic CLI detection."""

    def __init__(self, *, home_dir: Path | str | None = None) -> None:
        self.home = _home_dir(home_dir)

    def _resolve_source(
        self,
        *,
        cli_kind: str = "",
        conversation_id: str = "",
        cwd: str = "",
        started_ts: float = 0.0,
        prompt_marker: str = "",
    ) -> tuple[str, Path | None]:
        kind = normalize_cli_kind(cli_kind)
        if kind == "agy":
            return "agy", _find_agy_transcript(
                home=self.home,
                conversation_id=conversation_id,
                started_ts=started_ts,
                prompt_marker=prompt_marker,
            )
        if kind == "claude":
            return "claude", _find_claude_transcript(
                home=self.home,
                session_id=conversation_id,
                cwd=cwd,
                started_ts=started_ts,
                prompt_marker=prompt_marker,
            )
        if kind == "codex":
            return "codex", _find_codex_transcript(
                home=self.home,
                session_id=conversation_id,
                cwd=cwd,
                started_ts=started_ts,
                prompt_marker=prompt_marker,
            )
        if kind == "pi":
            return "pi", _find_pi_transcript(
                home=self.home,
                session_id=conversation_id,
                cwd=cwd,
                started_ts=started_ts,
                prompt_marker=prompt_marker,
            )
        if kind == "gemini":
            return "gemini", _find_gemini_transcript(
                home=self.home,
                session_id=conversation_id,
                cwd=cwd,
                started_ts=started_ts,
                prompt_marker=prompt_marker,
            )
        if kind == "opencode":
            return "opencode", _find_opencode_db(self.home)

        # Auto-detect across all supported CLIs by matching conversation_id / cwd / marker
        order: list[str] = ["agy", "claude", "codex", "pi", "gemini", "opencode"]
        best: tuple[float, str, Path] | None = None
        for k in order:
            _, p = self._resolve_source(
                cli_kind=k,
                conversation_id=conversation_id,
                cwd=cwd,
                started_ts=started_ts,
                prompt_marker=prompt_marker,
            )
            if p is None or not p.is_file():
                continue
            try:
                mtime = p.stat().st_mtime
            except OSError:
                continue
            # Prefer exact conversation_id match for agy immediately
            if k == "agy" and conversation_id and conversation_id in str(p):
                return k, p
            if best is None or mtime > best[0]:
                best = (mtime, k, p)
        if best is not None:
            return best[1], best[2]
        return "", None

    def snapshot_cursor(
        self,
        *,
        cli_kind: str = "",
        conversation_id: str = "",
        cwd: str = "",
    ) -> TranscriptCursor:
        """Capture a baseline cursor right BEFORE injecting a new user prompt."""
        now = time.time()
        norm_kind = normalize_cli_kind(cli_kind)
        resolved_kind, path = self._resolve_source(
            cli_kind=norm_kind,
            conversation_id=conversation_id,
            cwd=cwd,
            started_ts=now,
        )
        cursor = TranscriptCursor(
            cli_kind=resolved_kind or norm_kind,
            source_path=str(path) if path else "",
            session_id=(conversation_id or "").strip(),
            cwd=(cwd or "").strip(),
            started_ts=now,
        )
        if path is None or not path.is_file():
            return cursor

        if cursor.cli_kind in ("agy", "claude", "codex", "pi"):
            cursor.line_count = len(_read_jsonl_lines(path))
        elif cursor.cli_kind == "gemini":
            try:
                d = json.loads(path.read_text(encoding="utf-8", errors="replace"))
                if isinstance(d, dict) and isinstance(d.get("messages"), list):
                    cursor.line_count = len(d["messages"])
            except Exception:
                pass
        elif cursor.cli_kind == "opencode":
            try:
                con = sqlite3.connect(f"file:{path}?mode=ro", uri=True, timeout=1.0)
                try:
                    row = con.execute("SELECT MAX(time_created) FROM message").fetchone()
                    cursor.last_time_ms = int(row[0] or 0) if row else 0
                finally:
                    con.close()
            except Exception:
                pass
        return cursor

    def poll(
        self,
        cursor: TranscriptCursor,
        *,
        prompt_marker: str = "",
    ) -> TranscriptState:
        """Poll the CLI session store for live working status or final user-facing output."""
        kind = normalize_cli_kind(cursor.cli_kind)
        path = Path(cursor.source_path) if cursor.source_path else None
        if path is None or not path.is_file():
            kind, path = self._resolve_source(
                cli_kind=kind,
                conversation_id=cursor.session_id,
                cwd=cursor.cwd,
                started_ts=cursor.started_ts,
                prompt_marker=prompt_marker,
            )
            if path is not None:
                cursor.cli_kind = kind
                cursor.source_path = str(path)
        if not kind or path is None or not path.is_file():
            return TranscriptState(cli_kind=kind, available=False)

        if kind == "agy":
            return _parse_agy_transcript(path, cursor, prompt_marker=prompt_marker)
        if kind == "claude":
            return _parse_claude_transcript(path, cursor, prompt_marker=prompt_marker)
        if kind == "codex":
            return _parse_codex_transcript(path, cursor, prompt_marker=prompt_marker)
        if kind == "pi":
            return _parse_pi_transcript(path, cursor, prompt_marker=prompt_marker)
        if kind == "gemini":
            return _parse_gemini_transcript(path, cursor, prompt_marker=prompt_marker)
        if kind == "opencode":
            return _parse_opencode_transcript(path, cursor, prompt_marker=prompt_marker)
        return TranscriptState(cli_kind=kind, available=False)

    def advance_cursor(self, cursor: TranscriptCursor, state: TranscriptState) -> TranscriptCursor:
        """Advance a cursor past the observed state so future follow-up turns only see new events."""
        return TranscriptCursor(
            cli_kind=state.cli_kind or cursor.cli_kind,
            source_path=state.source_path or cursor.source_path,
            session_id=cursor.session_id,
            cwd=cursor.cwd,
            line_count=state.line_count if state.line_count > 0 else cursor.line_count,
            started_ts=time.time(),
            last_event_id=state.final_event_id or cursor.last_event_id,
            last_time_ms=state.last_time_ms if state.last_time_ms > 0 else cursor.last_time_ms,
        )
