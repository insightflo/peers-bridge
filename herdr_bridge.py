#!/usr/bin/env python3
"""Zero-dependency pure-stdlib daemon connecting live Herdr (`hc`) terminals to peers-bridge.

Features:
- Pure Python 3 standard library (zero third-party dependencies).
- Zero token cost while idle: lightweight SSE wakeup + periodic heartbeat & `hc ls` sync.
- Direct live `hc` terminal routing (`hc read` -> `hc send` -> `hc wait` -> `hc read` -> reply).
- Busy-guard for human messages when target `hc` terminal is `working` (with `!!` override; aliases `!강제`, `!force`, `/force`, `/queue`).
- Automatic closed-terminal fallback via `agy --resume <conversation_id> -p ...` (or `--continue`).
- Persistent `peer_id` storage in `<state-dir>/state.json` so restarts preserve rooms & history.
- Independent per-session background workers so multiple terminals run concurrently in parallel.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import shutil
import signal
import subprocess
import sys
import textwrap
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
from dataclasses import dataclass
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, Callable

try:
    from cli_transcripts import (
        CliTranscriptTracker,
        TranscriptCursor,
        TranscriptState,
        normalize_cli_kind,
    )
except ImportError:  # pragma: no cover - optional standalone fallback
    CliTranscriptTracker = None  # type: ignore[assignment]
    TranscriptCursor = None  # type: ignore[assignment]
    TranscriptState = None  # type: ignore[assignment]

    def normalize_cli_kind(raw: str | None) -> str:  # type: ignore[misc]
        return ""

USER_AGENT = "herdr-bridge/1.0"
BRIDGE_VERSION = "0.8.14"
BRIDGE_ADAPTER = "herdr_bridge.py"
DEFAULT_BROKER_URL = "http://127.0.0.1:7899"


def _file_sha256(path: Path) -> str:
    try:
        return hashlib.sha256(path.read_bytes()).hexdigest()
    except OSError:
        return ""


def _self_sha256() -> str:
    return _file_sha256(Path(__file__).resolve())


def _is_git_checkout(target: Path) -> bool:
    for parent in (target.parent, target.parent.parent):
        if (parent / ".git").exists():
            return True
    return False


def _discover_skill_targets(extra_paths: list[Path] | None = None) -> list[Path]:
    targets: list[Path] = []
    seen: set[Path] = set()

    def _add(p: Path) -> None:
        rp = p.expanduser()
        if rp not in seen:
            seen.add(rp)
            targets.append(rp)

    if extra_paths is not None:
        for p in extra_paths:
            _add(p)
        return targets

    peers_dir = Path.home() / ".peers-bridge"
    if peers_dir.is_dir():
        _add(peers_dir / "SKILL.md")
    for candidate in (
        Path.home() / ".agents" / "skills" / "peers" / "SKILL.md",
        Path.home() / ".claude" / "skills" / "peers" / "SKILL.md",
        Path.home() / ".codex" / "skills" / "peers" / "SKILL.md",
    ):
        if candidate.is_file():
            _add(candidate)
    env_paths = os.environ.get("PEERS_SKILL_PATHS", "").strip()
    if env_paths:
        for raw in env_paths.split(","):
            raw = raw.strip()
            if raw:
                _add(Path(raw))
    return targets


def _atomic_write_verified(target: Path, data: bytes, *, expected_sha256: str, verify_python: bool) -> None:
    actual = hashlib.sha256(data).hexdigest()
    if expected_sha256 and actual.lower() != expected_sha256.lower():
        raise RuntimeError(f"SHA-256 mismatch for {target.name}: expected {expected_sha256[:12]}, got {actual[:12]}")
    if verify_python:
        compile(data.decode("utf-8"), str(target), "exec")
    target.parent.mkdir(parents=True, exist_ok=True)
    tmp = target.with_name(f".{target.name}.tmp.{os.getpid()}")
    try:
        tmp.write_bytes(data)
        if target.exists():
            try:
                shutil.copymode(target, tmp)
            except OSError:
                pass
        os.replace(tmp, target)
    except Exception:
        try:
            tmp.unlink(missing_ok=True)
        except OSError:
            pass
        raise


def self_update_from_hub(
    broker_url: str,
    broker_auth: str,
    *,
    force: bool = False,
    sync_skill: bool = True,
    target_path: Path | None = None,
    skill_paths: list[Path] | None = None,
) -> dict[str, Any]:
    """Download latest herdr_bridge.py and SKILL.md from the hub with SHA-256 + syntax verification."""
    auth_header = broker_auth.strip()
    if auth_header and " " not in auth_header:
        auth_header = f"Bearer {auth_header}"
    headers = {"User-Agent": USER_AGENT}
    if auth_header:
        headers["Authorization"] = auth_header

    def _fetch(path: str) -> bytes:
        req = urllib.request.Request(f"{broker_url.rstrip('/')}{path}", headers=headers, method="GET")
        with urllib.request.urlopen(req, timeout=20.0) as resp:
            return resp.read()

    def _fetch_bundle(path: str) -> bytes:
        direct_path = path
        if path.startswith("/api/bundle/"):
            direct_path = "/bundle/" + path[len("/api/bundle/"):]
        if direct_path == path:
            return _fetch(path)
        try:
            raw = _fetch(direct_path)
        except urllib.error.HTTPError as exc:
            if exc.code != 404:
                raise
            return _fetch(path)
        if raw.strip() == b"claude-peers broker":
            return _fetch(path)
        return raw

    def _fetch_manifest() -> dict[str, Any]:
        manifest_error: Exception | None = None
        for path in ("/bundle/manifest", "/api/bundle/manifest"):
            try:
                value = json.loads(_fetch(path).decode("utf-8"))
                if not isinstance(value, dict):
                    raise ValueError(f"bundle manifest at {path} is not a JSON object")
                return value
            except urllib.error.HTTPError as exc:
                if exc.code != 404:
                    raise
                manifest_error = exc
            except ValueError as exc:
                manifest_error = exc
        raise ValueError("bundle manifest unavailable from direct and API routes") from manifest_error

    manifest = _fetch_manifest()
    hub_version = str(manifest.get("version") or "")
    files = manifest.get("files") if isinstance(manifest.get("files"), dict) else {}
    result: dict[str, Any] = {
        "ok": True,
        "current_version": BRIDGE_VERSION,
        "hub_version": hub_version,
        "script_updated": False,
        "updated": [],
        "skipped": [],
    }
    script_target = (target_path or Path(__file__)).expanduser().resolve()
    entry = files.get(BRIDGE_ADAPTER)
    if isinstance(entry, dict):
        want_sha = str(entry.get("sha256") or "")
        if not force and _is_git_checkout(script_target):
            result["skipped"].append({"path": str(script_target), "file": BRIDGE_ADAPTER, "reason": "git_checkout"})
        elif want_sha and _file_sha256(script_target) == want_sha and not force:
            result["skipped"].append({"path": str(script_target), "file": BRIDGE_ADAPTER, "reason": "up_to_date"})
        else:
            raw = _fetch_bundle(f"/api/bundle/{urllib.parse.quote(BRIDGE_ADAPTER, safe='')}")
            _atomic_write_verified(script_target, raw, expected_sha256=want_sha, verify_python=True)
            result["script_updated"] = True
            result["updated"].append({"path": str(script_target), "file": BRIDGE_ADAPTER, "sha256": want_sha})

    skill_entry = files.get("SKILL.md")
    if sync_skill and isinstance(skill_entry, dict):
        want_sha = str(skill_entry.get("sha256") or "")
        raw_skill: bytes | None = None
        for sp in _discover_skill_targets(skill_paths):
            sp_res = sp.expanduser().resolve() if sp.exists() else sp.expanduser()
            if not force and _is_git_checkout(sp_res):
                result["skipped"].append({"path": str(sp_res), "file": "SKILL.md", "reason": "git_checkout"})
                continue
            if want_sha and _file_sha256(sp_res) == want_sha and not force:
                result["skipped"].append({"path": str(sp_res), "file": "SKILL.md", "reason": "up_to_date"})
                continue
            if raw_skill is None:
                raw_skill = _fetch_bundle("/api/bundle/SKILL.md")
            _atomic_write_verified(sp_res, raw_skill, expected_sha256=want_sha, verify_python=False)
            result["updated"].append({"path": str(sp_res), "file": "SKILL.md", "sha256": want_sha})

    return result


def _update_skip_reasons(update_result: dict[str, Any], file_name: str) -> set[str]:
    """Return skip reasons belonging to one bundle file from a self-update result."""
    reasons: set[str] = set()
    skipped = update_result.get("skipped")
    if not isinstance(skipped, list):
        return reasons
    for item in skipped:
        if not isinstance(item, dict):
            continue
        item_file = str(item.get("file") or "").strip()
        path_name = Path(str(item.get("path") or "")).name
        if item_file == file_name or (not item_file and (not path_name or path_name == file_name)):
            reason = str(item.get("reason") or "").strip()
            if reason:
                reasons.add(reason)
    return reasons


DEFAULT_STATE_DIR = Path.home() / ".peers-bridge" / "herdr-state"
DEFAULT_ATTACHMENTS_DIR = Path.home() / ".peers-bridge" / "herdr-attachments"
DEFAULT_TIMEOUT_SEC = 300.0
DEFAULT_READ_LINES = 200
DEFAULT_HEARTBEAT_SEC = 20.0
DEFAULT_POLL_SEC = 15.0
DEFAULT_STATUS_SYNC_SEC = 5.0
DEFAULT_FOLLOWUP_POLL_SEC = 8.0
DEFAULT_FOLLOWUP_WINDOW_SEC = 3600.0
DEFAULT_COALESCE_SEC = 1.2
DEFAULT_REPLY_POLL_SEC = 1.5
MAX_FOLLOWUP_TURNS = 5
MIN_FOLLOWUP_REPLY_CHARS = 3
MAX_ATTACHMENT_NAME_LENGTH = 128
ATTACHMENT_DOWNLOAD_TIMEOUT_SEC = 30.0
BACKOFF_SECONDS = (1.0, 2.0, 5.0, 15.0)
CLOSED_SUMMARY_SUFFIX = "(대기 · 자동 재개 가능)"

ANSI_ESCAPE_RE = re.compile(
    r"\x1b(?:\][^\x07\x1b]*(?:\x07|\x1b\\)|\[[0-?]*[ -/]*[@-~]|[@-Z\\-_])"
)
FORCE_PREFIX_RE = re.compile(
    r"^\s*(?:!!\s*|(?:!강제|\[예약\])(?:\s*[:：]?\s*|\s+|$)|(?:!force|/force|/queue)(?:[\s:：]+|$))",
    re.IGNORECASE,
)
INTERRUPT_CMD_RE = re.compile(
    r"^\s*(?:!중단|!멈춰|!stop|/stop|/cancel|/interrupt)\s*$",
    re.IGNORECASE,
)
QUICK_STATUS_QUERY_RE = re.compile(
    r"^\s*(?:"
    r"뭐\s*해|뭐\s*하고\s*있어|지금\s*뭐\s*해|지금\s*뭐\s*하고\s*있어|"
    r"진행\s*상황(?:\s*(?:보고해줘|알려줘|어때|공유해줘|좀))?|"
    r"어디까지(?:\s*(?:됐어|왔어|했어|진행됐어|갔어))?|"
    r"상황(?:\s*(?:알려줘|보고해줘|어때|좀))?|"
    r"상태(?:\s*(?:알려줘|어때|좀))?|"
    r"status|progress|what\s+are\s+you\s+doing"
    r")\s*[?!.？。~]*\s*$",
    re.IGNORECASE,
)
HORIZONTAL_RULE_RE = re.compile(r"^\s*(?:[─━═┄┈─]{8,}|[-_=]{12,})\s*$")
BARE_PROMPT_RE = re.compile(r"^\s*[>❯›]\s*(?:(?:Type a message|Ask anything|Send a message|Message)\.{0,3})?\s*$")
BACKGROUND_TASK_FOOTER_RE = re.compile(
    r"^\s*[●•·◦○]\s+\[\d{2}:\d{2}:\d{2}\]\s+.*\b(?:running|queued|waiting|pending|done|failed|completed)\s*$",
    re.IGNORECASE,
)
ACTIVE_FOREGROUND_TOOL_RE = re.compile(
    r"^\s*(?:[●○◯◉◎▸▾▶▼]|[\u2800-\u28ff])\s*"
    r"(?:Running|Reading|Editing|Writing|Searching|Listing|Checking|Fetching|Exploring|Waiting|Thinking)\b",
    re.IGNORECASE,
)
FOOTER_LINE_RE = re.compile(
    r"^\s*(?:\?\s*for shortcuts\b|ctrl\+c to exit\b|esc to (?:interrupt|cancel)\b|shift\+tab\b)",
    re.IGNORECASE,
)
THOUGHT_CHROME_RE = re.compile(
    r"^\s*[○◯▸▾▶▼●•·◦]\s*(?:Thought for\b|Thinking\b).*$",
    re.IGNORECASE,
)
TOOL_CHROME_RE = re.compile(
    r"^\s*(?:[●○◯◉◎▸▾▶▼✓✔✗✘◆◇]|[\u2800-\u28ff])\s*"
    r"(?:Ran|Read|Reading|Edited|Editing|Wrote|Writing|Created|Deleted|Updated|"
    r"Searched|Searching|Listed|Listing|Checked|Checking|Fetched|Fetching|"
    r"Called|Viewed|Moved|Copied|Patched|Applied|Explored|Exploring|Found|"
    r"Analyzed|Inspected|Started|Finished|Completed|Invoked|Executed|Running|"
    r"Waiting|Launched|Spawned|Watched|Bash|Shell|Grep|Glob|Tool|Subagent|"
    r"Agent|MCP|Task|Skill)\b.*$"
)
ACTIONS_SUMMARY_CHROME_RE = re.compile(
    r"^\s*(?:…|\.{3})\s*\d+\s+more\s+(?:actions?|steps?|tools?|calls?|events?|lines?)\b.*$",
    re.IGNORECASE,
)
STEP_CHECKLIST_HEADER_RE = re.compile(
    r"^\s*(?:[\u2800-\u28ff]|[●○◯◉◎✓✔✗✘▸▾▶▼])\s*\d+/\d+\s+steps?\b.*$",
    re.IGNORECASE,
)
STEP_CHECKLIST_ITEM_RE = re.compile(
    r"^\s+(?:[○◯●◉◎✓✔✗✘⊘▸▾▶▼]|[\u2800-\u28ff])\s+\S.*$"
)
SPINNER_CHROME_RE = re.compile(
    r"^\s*[\u2800-\u28ff]\s+(?:Working|Thinking|Running|Loading|Reading|Editing|Writing|Searching|Planning|Checking|Executing|Waiting|Connecting|\d+/\d+\s+steps?).*$",
    re.IGNORECASE,
)
EXPAND_CHROME_RE = re.compile(r"\(ctrl\+[or]\s+to\s+expand\)\s*$", re.IGNORECASE)
TOOL_RESULT_PREVIEW_RE = re.compile(r"^\s*⎿.*$")


def strip_ansi(text: str) -> str:
    """Remove ANSI CSI/OSC escape sequences and normalize line endings."""
    cleaned = ANSI_ESCAPE_RE.sub("", text or "")
    return cleaned.replace("\r\n", "\n").replace("\r", "\n")


def _normalize_reply_text(text: str) -> str:
    """Normalize whitespace for reply deduplication."""
    return " ".join(str(text or "").split())


def _env_float(name: str, default: float, *, minimum: float = 0.0) -> float:
    """Parse a float environment variable with safe fallback."""
    raw = os.environ.get(name)
    if raw is None or not str(raw).strip():
        return default
    try:
        value = float(raw)
        return value if value >= minimum else default
    except (TypeError, ValueError):
        return default


def _env_bool(name: str, default: bool = False) -> bool:
    """Parse a boolean environment variable with safe fallback."""
    raw = os.environ.get(name)
    if raw is None or not str(raw).strip():
        return default
    val = str(raw).strip().lower()
    if val in ("1", "true", "yes", "on"):
        return True
    if val in ("0", "false", "no", "off"):
        return False
    return default


def sanitize_attachment_name(raw: str) -> str:
    """Reduce a broker-supplied attachment name to a safe single filename."""
    name = str(raw or "").replace("\\", "/").rsplit("/", 1)[-1]
    name = "".join(ch for ch in name if (ch.isprintable() and not ch.isspace()) or ch == " ")
    name = name.strip().strip(".")[:MAX_ATTACHMENT_NAME_LENGTH]
    return name or "attachment"


def load_env_file(path: str | Path | None) -> None:
    """Load KEY=VALUE pairs from an env file without overriding existing os.environ keys."""
    if not path:
        return
    p = Path(path).expanduser()
    if not p.is_file():
        return
    for raw in p.read_text(encoding="utf-8").splitlines():
        line = raw.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        if line.startswith("export "):
            line = line[len("export ") :].strip()
            if "=" not in line:
                continue
        key, val = line.split("=", 1)
        key = key.strip()
        val = val.strip()
        if len(val) >= 2 and val[0] == val[-1] and val[0] in ("'", '"'):
            val = val[1:-1]
        if key and key not in os.environ:
            os.environ[key] = val


def strip_force_prefix(text: str) -> tuple[bool, str]:
    """Return `(is_forced, stripped_text)` for `!!` or backward-compatible force prefixes."""
    raw = str(text or "")
    match = FORCE_PREFIX_RE.match(raw)
    if not match:
        return False, raw
    return True, raw[match.end() :].strip()


def is_interrupt_command(text: str) -> bool:
    """Return True when `text` is a standalone human interrupt/stop command."""
    return bool(INTERRUPT_CMD_RE.match(str(text or "")))


def is_quick_status_query(text: str) -> bool:
    """Return True for short mid-work status pings (`뭐해?`, `진행상황`, `어디까지?`, `status`)."""
    s = str(text or "").strip()
    if not s or len(s) > 36 or "\n" in s:
        return False
    return bool(QUICK_STATUS_QUERY_RE.match(s))


def is_human_message(message: dict[str, Any]) -> bool:
    """Return True when a broker message came from a human operator / dashboard."""
    from_role = str(message.get("from_role") or "").strip().lower()
    if from_role == "human":
        return True
    from_kind = str(message.get("from_kind") or "").strip().lower()
    if from_kind in ("system", "human"):
        return True
    from_id = str(message.get("from_id") or "").strip().lower()
    if from_id == "dashboard":
        return True
    return False


def is_bot_peer_message(message: dict[str, Any]) -> bool:
    """Return True when a broker message explicitly came from another bot/agent peer."""
    if is_human_message(message):
        return False
    room_id = str(message.get("room_id") or "").strip()
    if room_id.startswith("peer:"):
        return True
    from_role = str(message.get("from_role") or "").strip().lower()
    if from_role and from_role != "human":
        return True
    return False


def format_busy_reply(alias: str, terminal: str) -> str:
    return (
        f"⏳ [{alias}] 현재 터미널({terminal})에서 다른 작업 진행 중이라 바로 받기 어렵습니다. "
        f"작업이 끝나면 다시 보내주세요 (바로 보내려면 앞에 !! 입력 · prefix with !! to force)."
    )


def format_herdr_prompt(
    message: dict[str, Any],
    *,
    text_override: str | None = None,
    local_attachments: list[dict[str, Any]] | None = None,
) -> tuple[str, str]:
    """Build concise prompt for `hc send` / `agy -p` and return `(prompt, prompt_marker)`."""
    sender = (
        str(message.get("from_alias") or "").strip()
        or str(message.get("from_display_name") or "").strip()
        or str(message.get("from_id") or "").strip()
        or "unknown"
    )
    marker = f"[peers-bridge · {sender}]"
    body_text = str(message.get("text") or "") if text_override is None else str(text_override)
    body_text = body_text.strip()

    parts: list[str] = []
    if body_text:
        parts.append(f"{marker} {body_text}")
    else:
        parts.append(marker)

    reply_to_text = str(message.get("reply_to_text") or "").strip()
    if reply_to_text:
        quoted_sender = str(message.get("reply_to_alias") or message.get("reply_to_from_id") or "이전 메시지").strip()
        quoted_line = " ".join(reply_to_text.splitlines())[:200]
        parts.append(f"(참고 인용 · {quoted_sender}: {quoted_line})")

    if is_bot_peer_message(message):
        parts.append("If human confirmation or approval is needed, call MCP request_approval or run `peers_client.py approval-request`, or send `[승인요청]` directly to the human operator.")

    if local_attachments:
        att_lines = ["첨부파일:"]
        for item in local_attachments:
            if item.get("error"):
                att_lines.append(f"- {item.get('name')}: 다운로드 실패 ({item['error']})")
            else:
                att_lines.append(f"- {item['path']} ({item.get('name')})")
        parts.append("\n".join(att_lines))

    return "\n".join(parts), marker


def _is_footer_line(line: str) -> bool:
    stripped = line.strip()
    if not stripped:
        return True
    if FOOTER_LINE_RE.match(stripped) or "? for shortcuts" in stripped.lower():
        return True
    if HORIZONTAL_RULE_RE.match(stripped):
        return True
    return False


def _strip_tui_footer(lines: list[str]) -> list[str]:
    """Trim bottom prompt box (`────\\n>\\n────\\n? for shortcuts ...`) from TUI screen lines."""
    end = len(lines)
    saw_footer_chrome = False
    while end > 0:
        line = lines[end - 1]
        stripped = line.strip()
        if not stripped:
            end -= 1
            continue
        if FOOTER_LINE_RE.match(stripped) or "? for shortcuts" in stripped.lower():
            saw_footer_chrome = True
            end -= 1
            continue
        if BACKGROUND_TASK_FOOTER_RE.match(line):
            saw_footer_chrome = True
            end -= 1
            continue
        if HORIZONTAL_RULE_RE.match(stripped):
            saw_footer_chrome = True
            end -= 1
            continue
        if BARE_PROMPT_RE.match(line):
            saw_footer_chrome = True
            end -= 1
            continue
        # Some TUIs render a bottom status line right below a divider (e.g. "auto · Gemini ...").
        if not saw_footer_chrome and " · " in stripped and end >= 2 and HORIZONTAL_RULE_RE.match(lines[end - 2].strip()):
            saw_footer_chrome = True
            end -= 1
            continue
        break
    return lines[:end]


def _normalize_lines_with_map(lines: list[str]) -> tuple[str, list[int]]:
    """Collapse whitespace across `lines` into a single string and map each char index -> line index."""
    chars: list[str] = []
    line_map: list[int] = []
    in_space = True
    for line_idx, raw in enumerate(lines):
        stripped = raw.strip()
        if not stripped or HORIZONTAL_RULE_RE.match(stripped) or BARE_PROMPT_RE.match(raw):
            continue
        for ch in stripped:
            if ch.isspace():
                if not in_space:
                    chars.append(" ")
                    line_map.append(line_idx)
                    in_space = True
            else:
                chars.append(ch)
                line_map.append(line_idx)
                in_space = False
        if not in_space:
            chars.append(" ")
            line_map.append(line_idx)
            in_space = True
    while chars and chars[-1] == " ":
        chars.pop()
        line_map.pop()
    return "".join(chars), line_map


def _find_before_tail_end_normalized(before_lines: list[str], after_lines: list[str]) -> int | None:
    """Reflow-safe fallback: locate the whitespace-collapsed tail of `before_lines` in `after_lines`.

    When a terminal resizes or toggles panes, line wraps shift and exact line-by-line matching
    fails. Comparing whitespace-collapsed trailing anchors recovers the exact boundary line.
    """
    before_norm, _ = _normalize_lines_with_map(before_lines)
    after_norm, after_map = _normalize_lines_with_map(after_lines)
    if len(before_norm) < 12 or not after_norm:
        return None

    candidate_lens: list[int] = []
    for n in (180, 120, 80, 48, 28, 16):
        if len(before_norm) >= n:
            candidate_lens.append(n)
    if len(before_norm) not in candidate_lens:
        candidate_lens.append(len(before_norm))

    for length in candidate_lens:
        needle = before_norm[-length:].strip()
        if len(needle) < 12:
            continue
        pos = after_norm.rfind(needle)
        if pos != -1:
            end_idx = pos + len(needle) - 1
            if 0 <= end_idx < len(after_map):
                return after_map[end_idx] + 1
    return None


def _find_before_tail_end(before_lines: list[str], after_lines: list[str]) -> int | None:
    """Locate where `before_lines` ends inside `after_lines`; return index right after the match."""
    trimmed_before = list(before_lines)
    while trimmed_before and not trimmed_before[-1].strip():
        trimmed_before.pop()
    if not trimmed_before or not after_lines:
        return None

    norm_before = [ln.rstrip() for ln in trimmed_before]
    norm_after = [ln.rstrip() for ln in after_lines]

    max_window = min(12, len(norm_before), len(norm_after))
    for window in range(max_window, 1, -1):
        suffix = norm_before[-window:]
        if not any(s.strip() and not HORIZONTAL_RULE_RE.match(s) for s in suffix):
            continue
        for pos in range(len(norm_after) - window, -1, -1):
            if norm_after[pos : pos + window] == suffix:
                return pos + window

    # Single-line anchor fallback: use the last meaningful non-divider line from before_lines.
    for idx in range(len(norm_before) - 1, -1, -1):
        anchor = norm_before[idx]
        if not anchor.strip() or HORIZONTAL_RULE_RE.match(anchor) or BARE_PROMPT_RE.match(anchor):
            continue
        for pos in range(len(norm_after) - 1, -1, -1):
            if norm_after[pos] == anchor:
                return pos + 1
        break

    # Reflow-safe fallback when terminal width changed and every line re-wrapped.
    return _find_before_tail_end_normalized(trimmed_before, after_lines)


def _compute_new_screen_lines(prev_lines: list[str], cur_lines: list[str]) -> list[str]:
    """Return the newly appended lines in `cur_lines` after `prev_lines`'s tail."""
    if not cur_lines:
        return []
    if not prev_lines:
        return list(cur_lines)
    tail_end = _find_before_tail_end(prev_lines, cur_lines)
    if tail_end is not None:
        return cur_lines[tail_end:]
    return list(cur_lines)


def _find_last_user_prompt_idx(lines: list[str]) -> int | None:
    """Locate the last column-0 user prompt turn line (`> ...`, `❯ ...`, `› ...`) in `lines`."""
    for i in range(len(lines) - 1, -1, -1):
        raw = lines[i]
        if re.match(r"^[>❯›]\s+\S", raw):
            return i
        if "[peers-bridge · " in raw and re.match(r"^\s*[>❯›]\s+", raw):
            return i
    return None


def _map_norm_end_to_raw_offset(raw: str, norm_end_idx: int) -> int:
    """Map an end index in `_normalize_reply_text(raw)` back to the character offset in `raw`."""
    if norm_end_idx <= 0:
        return 0
    norm_pos = 0
    in_space = True
    for raw_idx, ch in enumerate(raw):
        if ch.isspace():
            if not in_space:
                norm_pos += 1
                in_space = True
                if norm_pos >= norm_end_idx:
                    return raw_idx + 1
        else:
            norm_pos += 1
            in_space = False
            if norm_pos >= norm_end_idx:
                return raw_idx + 1
    return len(raw)


def strip_already_sent_reply(
    reply: str,
    recent_sent: list[str],
    *,
    suppress_full_duplicate: bool = True,
) -> str:
    """Trim any already-sent reply prefix/overlap from `reply` (whitespace/reflow tolerant).

    - When `suppress_full_duplicate=True` (follow-up mode), returns `""` if `reply` is an
      exact/contained/tail-same duplicate of any recently sent reply.
    - In both modes, if an earlier sent reply (or its trailing anchor) appears as a prefix
      inside `reply` followed by genuinely new content, trims everything up through the end
      of that already-sent block so only the brand-new content is sent.
    """
    current = (reply or "").strip()
    if not current or not recent_sent:
        return current

    for prev_raw in reversed(recent_sent):
        norm_prev = _normalize_reply_text(prev_raw)
        norm_cur = _normalize_reply_text(current)
        if not norm_prev or not norm_cur:
            continue

        if suppress_full_duplicate:
            if norm_cur == norm_prev:
                return ""
            if len(norm_cur) >= 16 and norm_cur in norm_prev:
                return ""
            tail_check_len = min(len(norm_prev), 120)
            if tail_check_len >= 32 and norm_cur.endswith(norm_prev[-tail_check_len:]):
                return ""

        # Check if previous reply (or its trailing anchor) appears inside current reply
        # with genuinely new text after it — slice to keep ONLY the brand-new suffix.
        anchor_lens: list[int] = [len(norm_prev)]
        for n in (160, 100, 60, 36):
            if len(norm_prev) > n:
                anchor_lens.append(n)
        for idx_len, length in enumerate(anchor_lens):
            needle = norm_prev[-length:].strip()
            min_len = 8 if idx_len == 0 else 24
            if len(needle) < min_len:
                continue
            pos = norm_cur.rfind(needle)
            if pos == -1:
                continue
            end_norm = pos + len(needle)
            remainder_norm = norm_cur[end_norm:].strip()
            if not remainder_norm:
                if suppress_full_duplicate:
                    return ""
                break
            raw_cut = _map_norm_end_to_raw_offset(current, end_norm)
            trimmed = current[raw_cut:].lstrip(" \t\r\n")
            if trimmed:
                current = trimmed
            break

    return current.strip()


def _skip_echoed_prompt(lines: list[str], start_idx: int, prompt_text: str) -> int:
    """Advance past an echoed user prompt block starting at `start_idx`."""
    idx = start_idx + 1
    first_line_clean = re.sub(r"^[>❯›]\s*", "", lines[start_idx].strip())
    prompt_lines = [ln.strip() for ln in strip_ansi(prompt_text).splitlines() if ln.strip()] if prompt_text else []
    prompt_joined = " ".join(prompt_lines)
    consumed_pos = 0
    if prompt_joined and first_line_clean:
        pos = prompt_joined.find(first_line_clean)
        if pos != -1:
            consumed_pos = pos + len(first_line_clean)
    fully_consumed = bool(prompt_joined) and (
        prompt_joined in first_line_clean or consumed_pos >= len(prompt_joined)
    )

    def _matches_remaining_prompt(raw_line: str) -> int | None:
        if fully_consumed or not prompt_joined:
            return None
        stripped_ln = raw_line.strip()
        if (
            not stripped_ln
            or HORIZONTAL_RULE_RE.match(stripped_ln)
            or THOUGHT_CHROME_RE.match(raw_line)
            or TOOL_CHROME_RE.match(raw_line)
            or EXPAND_CHROME_RE.search(raw_line)
        ):
            return None
        unquoted_ln = re.sub(r"^[>❯›]\s*", "", stripped_ln)
        if not unquoted_ln:
            return None
        pos_in_rem = prompt_joined.find(unquoted_ln, consumed_pos)
        if pos_in_rem != -1:
            return pos_in_rem + len(unquoted_ln)
        return None

    while idx < len(lines):
        raw = lines[idx]
        stripped = raw.strip()
        if not stripped:
            # In multi-paragraph (coalesced) echoed prompts, blank lines separate prompt paragraphs.
            # Peek ahead to the next non-empty line; continue skipping only if it belongs to the prompt.
            if not fully_consumed and prompt_joined:
                peek = idx + 1
                while peek < len(lines) and not lines[peek].strip():
                    peek += 1
                if peek < len(lines) and _matches_remaining_prompt(lines[peek]) is not None:
                    idx += 1
                    continue
            idx += 1
            break
        # Stop immediately if assistant chrome or divider begins.
        if (
            HORIZONTAL_RULE_RE.match(stripped)
            or THOUGHT_CHROME_RE.match(raw)
            or TOOL_CHROME_RE.match(raw)
            or EXPAND_CHROME_RE.search(raw)
        ):
            break
        if re.match(r"^[>❯›]\s", raw):
            next_pos = _matches_remaining_prompt(raw)
            if next_pos is not None:
                consumed_pos = next_pos
                if consumed_pos >= len(prompt_joined):
                    fully_consumed = True
            idx += 1
            continue
        next_pos = _matches_remaining_prompt(raw)
        if next_pos is not None:
            consumed_pos = next_pos
            if consumed_pos >= len(prompt_joined):
                fully_consumed = True
            idx += 1
            continue
        break
    return idx


def _strip_leading_prompt_block(lines: list[str]) -> list[str]:
    """If `lines` begins with optional dividers + an echoed `> user prompt`, drop that block."""
    idx = 0
    while idx < len(lines) and (not lines[idx].strip() or HORIZONTAL_RULE_RE.match(lines[idx].strip())):
        idx += 1
    if idx < len(lines) and re.match(r"^[>❯›]\s+\S", lines[idx]):
        idx += 1
        while idx < len(lines):
            raw = lines[idx]
            stripped = raw.strip()
            if not stripped:
                idx += 1
                break
            if (
                HORIZONTAL_RULE_RE.match(stripped)
                or THOUGHT_CHROME_RE.match(raw)
                or TOOL_CHROME_RE.match(raw)
                or EXPAND_CHROME_RE.search(raw)
            ):
                break
            if re.match(r"^[>❯›]\s", raw):
                idx += 1
                continue
            break
        return lines[idx:]
    return lines


def _is_chrome_line(line: str) -> bool:
    stripped = line.strip()
    if not stripped:
        return False
    if HORIZONTAL_RULE_RE.match(stripped):
        return True
    if FOOTER_LINE_RE.match(stripped) or "? for shortcuts" in stripped.lower():
        return True
    if THOUGHT_CHROME_RE.match(line):
        return True
    if TOOL_CHROME_RE.match(line) or EXPAND_CHROME_RE.search(line):
        return True
    if ACTIONS_SUMMARY_CHROME_RE.match(line) or STEP_CHECKLIST_HEADER_RE.match(line):
        return True
    if SPINNER_CHROME_RE.match(line):
        return True
    if TOOL_RESULT_PREVIEW_RE.match(line):
        return True
    return False


def extract_hc_reply(
    before_text: str,
    after_text: str,
    prompt_marker: str = "",
    prompt_text: str = "",
) -> str:
    """Extract clean assistant prose from an `hc read` after-snapshot compared to before-snapshot.

    Steps:
    1. Strip ANSI sequences and bottom TUI prompt bar / shortcut footer from both snapshots.
    2. Slice new content after the before-snapshot tail and/or the last `prompt_marker` occurrence.
    3. Strip TUI chrome (`○ Thought for ...`, `▸ Thought for ...`, `● Ran ...`, dividers, previews)
       while preserving assistant prose, bullets, and code formatting.
    """
    before_lines = _strip_tui_footer(strip_ansi(before_text).split("\n")) if before_text else []
    after_lines = _strip_tui_footer(strip_ansi(after_text).split("\n")) if after_text else []
    if not after_lines:
        return ""

    # 1) Narrow by before-snapshot tail when available.
    cut_idx = _find_before_tail_end(before_lines, after_lines)
    if cut_idx is not None:
        candidate = after_lines[cut_idx:]
    else:
        candidate = list(after_lines)

    # 2) Narrow by prompt_marker (searching backwards so repeated prompts pick the newest turn).
    marker = (prompt_marker or "").strip()
    marker_found = False
    if marker:
        for i in range(len(candidate) - 1, -1, -1):
            if marker in candidate[i]:
                candidate = candidate[_skip_echoed_prompt(candidate, i, prompt_text) :]
                marker_found = True
                break
        if not marker_found and cut_idx is not None:
            # If the screen scrolled or before-anchor landed too late, search full after_lines.
            for i in range(len(after_lines) - 1, -1, -1):
                if marker in after_lines[i]:
                    candidate = after_lines[_skip_echoed_prompt(after_lines, i, prompt_text) :]
                    marker_found = True
                    break

    if not marker_found:
        # Never leak older user turns from scrollback: if candidate contains a column-0
        # user prompt turn (`> ...`), slice to start right after the LAST user prompt.
        last_prompt_idx = _find_last_user_prompt_idx(candidate)
        if last_prompt_idx is not None:
            candidate = candidate[_skip_echoed_prompt(candidate, last_prompt_idx, prompt_text) :]
        else:
            candidate = _strip_leading_prompt_block(candidate)

    # 3) Strip TUI chrome lines (wrapped tool calls, collapsed action summaries,
    #    live step checklists, spinners, thought headers) and isolate the final
    #    assistant output block that follows the last tool/step execution chrome.
    cleaned: list[str] = []
    in_wrapped_tool = False
    paren_balance = 0
    in_step_checklist = False
    checklist_indent = 0
    just_saw_chrome = False
    last_chrome_split = 0
    for line in candidate:
        if in_wrapped_tool:
            paren_balance += line.count("(") - line.count(")")
            if paren_balance <= 0 or EXPAND_CHROME_RE.search(line) or not line.strip():
                in_wrapped_tool = False
            just_saw_chrome = True
            last_chrome_split = len(cleaned)
            continue

        if STEP_CHECKLIST_HEADER_RE.match(line):
            in_step_checklist = True
            checklist_indent = 0
            just_saw_chrome = True
            last_chrome_split = len(cleaned)
            continue

        if in_step_checklist:
            if not line.strip():
                in_step_checklist = False
                checklist_indent = 0
                last_chrome_split = len(cleaned)
                continue
            if STEP_CHECKLIST_ITEM_RE.match(line):
                checklist_indent = len(line) - len(line.lstrip())
                just_saw_chrome = True
                last_chrome_split = len(cleaned)
                continue
            leading_ws = len(line) - len(line.lstrip())
            if checklist_indent > 0 and leading_ws > checklist_indent:
                last_chrome_split = len(cleaned)
                continue
            in_step_checklist = False
            checklist_indent = 0

        if just_saw_chrome and STEP_CHECKLIST_ITEM_RE.match(line):
            in_step_checklist = True
            checklist_indent = len(line) - len(line.lstrip())
            last_chrome_split = len(cleaned)
            continue

        if _is_chrome_line(line):
            if (TOOL_CHROME_RE.match(line) or THOUGHT_CHROME_RE.match(line)) and not EXPAND_CHROME_RE.search(line):
                bal = line.count("(") - line.count(")")
                if bal > 0:
                    in_wrapped_tool = True
                    paren_balance = bal
            just_saw_chrome = True
            if (
                TOOL_CHROME_RE.match(line)
                or THOUGHT_CHROME_RE.match(line)
                or ACTIONS_SUMMARY_CHROME_RE.match(line)
                or STEP_CHECKLIST_HEADER_RE.match(line)
                or SPINNER_CHROME_RE.match(line)
                or TOOL_RESULT_PREVIEW_RE.match(line)
            ):
                last_chrome_split = len(cleaned)
            continue

        if line.strip():
            just_saw_chrome = False
        cleaned.append(line.rstrip())

    # If intermediate progress prose appeared before tool/step chrome and there is
    # a real final answer after the last chrome block, keep ONLY the final output.
    if last_chrome_split > 0 and any(l.strip() for l in cleaned[last_chrome_split:]):
        cleaned = cleaned[last_chrome_split:]

    # Trim leading/trailing empty lines before dedent.
    while cleaned and not cleaned[0].strip():
        cleaned.pop(0)
    while cleaned and not cleaned[-1].strip():
        cleaned.pop()
    if not cleaned:
        return ""

    dedented = textwrap.dedent("\n".join(cleaned))
    collapsed = re.sub(r"\n{3,}", "\n\n", dedented)
    return collapsed.strip()


def screen_has_foreground_activity(screen_text: str) -> bool:
    """Return True if the TUI above the prompt bar still shows active foreground work.

    Background tasks rendered below the `>` prompt (`● [11:31:51] ... running`) are
    stripped by `_strip_tui_footer` so they do NOT falsely keep foreground turns busy.
    """
    lines = _strip_tui_footer(strip_ansi(screen_text).split("\n")) if screen_text else []
    if not lines:
        return False
    last_prompt = _find_last_user_prompt_idx(lines)
    tail = lines[last_prompt + 1 :] if last_prompt is not None else lines[-20:]
    for raw in reversed(tail):
        stripped = raw.strip()
        if not stripped or HORIZONTAL_RULE_RE.match(stripped):
            continue
        if SPINNER_CHROME_RE.match(raw):
            return True
        if STEP_CHECKLIST_HEADER_RE.match(raw):
            return bool(re.match(r"^\s*[\u2800-\u28ff]", raw))
        if STEP_CHECKLIST_ITEM_RE.match(raw):
            continue
        if ACTIVE_FOREGROUND_TOOL_RE.match(raw):
            return True
        if THOUGHT_CHROME_RE.match(raw) and "thinking" in stripped.lower():
            return True
        if TOOL_CHROME_RE.match(raw) or ACTIONS_SUMMARY_CHROME_RE.match(raw) or TOOL_RESULT_PREVIEW_RE.match(raw):
            return True
        return False
    return False


def extract_hc_live_status(screen_text: str) -> str:
    """Extract a concise 1-line summary of what a working terminal is doing right now."""
    if not screen_text:
        return ""
    raw_lines = strip_ansi(screen_text).split("\n")
    body_lines = _strip_tui_footer(raw_lines)
    last_prompt = _find_last_user_prompt_idx(body_lines)
    tail = body_lines[last_prompt + 1 :] if last_prompt is not None else body_lines[-25:]

    step_header = ""
    active_step_item = ""
    active_spinner = ""
    active_tool = ""
    for line in tail:
        s = line.strip()
        if not s:
            continue
        if STEP_CHECKLIST_HEADER_RE.match(line):
            step_header = re.sub(r"^[\u2800-\u28ff●○◯◉◎✓✔✗✘▸▾▶▼\s]+", "", s).strip()
        elif STEP_CHECKLIST_ITEM_RE.match(line) and re.match(r"^\s*(?:[\u2800-\u28ff]|[●◉◎])", line):
            active_step_item = re.sub(r"^[\u2800-\u28ff●◉◎\s]+", "", s).strip()
        elif SPINNER_CHROME_RE.match(line):
            active_spinner = re.sub(r"^[\u2800-\u28ff\s]+", "", s).strip()
        elif ACTIVE_FOREGROUND_TOOL_RE.match(line) or TOOL_CHROME_RE.match(line):
            active_tool = re.sub(r"^[\u2800-\u28ff●○◯◉◎▸▾▶▼✓✔✗✘◆◇\s]+", "", s).strip()
            active_tool = EXPAND_CHROME_RE.sub("", active_tool).strip()

    if step_header:
        summary = f"{step_header} ({active_step_item})" if active_step_item else step_header
        return summary[:140]
    if active_spinner:
        return active_spinner[:140]
    if active_tool:
        return active_tool[:140]
    for line in reversed(raw_lines[-10:]):
        if BACKGROUND_TASK_FOOTER_RE.match(line):
            bg = re.sub(r"^[●•·◦○\s]+", "", line.strip())
            return f"백그라운드 작업: {bg}"[:140]
    return ""


@dataclass
class SessionConfig:
    alias: str
    terminal: str
    cwd: str = ""
    conversation_id: str = ""
    summary: str = ""
    peer_id: str = ""
    cli: str = ""


def load_sessions_config(path: str | Path) -> list[SessionConfig]:
    """Load sessions from a JSON file (either `[...]` or `{"sessions": [...]}`)."""
    cfg_path = Path(path).expanduser()
    raw = json.loads(cfg_path.read_text(encoding="utf-8"))
    if isinstance(raw, dict):
        items = raw.get("sessions")
    elif isinstance(raw, list):
        items = raw
    else:
        items = None
    if not isinstance(items, list):
        raise ValueError(f"Invalid config in {cfg_path}: expected JSON array or {{\"sessions\": [...]}}")
    sessions: list[SessionConfig] = []
    seen_aliases: set[str] = set()
    for idx, entry in enumerate(items):
        if not isinstance(entry, dict):
            raise ValueError(f"Invalid session entry at index {idx}: expected object")
        alias = str(entry.get("alias") or "").strip()
        terminal = str(entry.get("terminal") or "").strip()
        if not alias:
            raise ValueError(f"Session entry at index {idx} is missing 'alias'")
        if not terminal:
            raise ValueError(f"Session '{alias}' is missing 'terminal'")
        alias_key = alias.casefold()
        if alias_key in seen_aliases:
            raise ValueError(f"Duplicate session alias: {alias!r}")
        seen_aliases.add(alias_key)
        sessions.append(
            SessionConfig(
                alias=alias,
                terminal=terminal,
                cwd=str(entry.get("cwd") or "").strip(),
                conversation_id=str(entry.get("conversation_id") or "").strip(),
                summary=str(entry.get("summary") or "").strip(),
                peer_id=str(entry.get("peer_id") or "").strip(),
                cli=str(entry.get("cli") or entry.get("agent") or "").strip(),
            )
        )
    return sessions


def load_herdr_config(path: str | Path) -> tuple[str, str, list[SessionConfig]]:
    """Load `(host_name, host_summary, sessions)` from JSON config file."""
    cfg_path = Path(path).expanduser()
    raw = json.loads(cfg_path.read_text(encoding="utf-8"))
    host_name = ""
    host_summary = ""
    if isinstance(raw, dict):
        host_name = str(raw.get("host_name") or "").strip()
        host_summary = str(raw.get("host_summary") or "").strip()
    return host_name, host_summary, load_sessions_config(cfg_path)


class StateStore:
    """Thread-safe persistent peer_id store backed by `<state-dir>/state.json`."""

    def __init__(self, state_dir: str | Path | None = None) -> None:
        self.state_dir = Path(state_dir or DEFAULT_STATE_DIR).expanduser()
        self.state_dir.mkdir(parents=True, exist_ok=True)
        self.state_file = self.state_dir / "state.json"
        self._lock = threading.Lock()
        self._data: dict[str, Any] = self._load()

    def _load(self) -> dict[str, Any]:
        if not self.state_file.is_file():
            return {"sessions": {}}
        try:
            parsed = json.loads(self.state_file.read_text(encoding="utf-8"))
            if isinstance(parsed, dict):
                sessions = parsed.get("sessions")
                if isinstance(sessions, dict):
                    return parsed
        except Exception:
            pass
        return {"sessions": {}}

    def _save_locked(self) -> None:
        self._data["updated_at"] = datetime.now(timezone.utc).isoformat()
        tmp = self.state_file.with_suffix(".json.tmp")
        tmp.write_text(json.dumps(self._data, ensure_ascii=False, indent=2), encoding="utf-8")
        os.replace(tmp, self.state_file)

    def get_peer_id(self, alias: str) -> str:
        with self._lock:
            entry = (self._data.get("sessions") or {}).get(alias)
            if isinstance(entry, dict):
                return str(entry.get("peer_id") or "").strip()
            if isinstance(entry, str):
                return entry.strip()
            return ""

    def set_peer_id(self, alias: str, peer_id: str, terminal: str = "") -> None:
        with self._lock:
            sessions = self._data.setdefault("sessions", {})
            sessions[alias] = {
                "peer_id": peer_id,
                "terminal": terminal,
                "updated_at": datetime.now(timezone.utc).isoformat(),
            }
            self._save_locked()


class HubClient:
    """Pure-stdlib HTTP client for the peers-bridge hub protocol."""

    def __init__(
        self,
        broker_url: str,
        broker_auth: str = "",
        *,
        timeout: float = 15.0,
        opener: Callable[..., Any] | None = None,
    ) -> None:
        self.broker_url = broker_url.rstrip("/")
        auth = str(broker_auth or "").strip()
        if auth and not auth.lower().startswith("bearer "):
            auth = f"Bearer {auth}"
        self.broker_auth = auth
        self.timeout = timeout
        self._opener = opener or urllib.request.urlopen

    def headers(self, *, json_body: bool = False, accept_sse: bool = False) -> dict[str, str]:
        hdrs = {"User-Agent": USER_AGENT}
        if json_body:
            hdrs["Content-Type"] = "application/json"
        if accept_sse:
            hdrs["Accept"] = "text/event-stream"
        if self.broker_auth:
            hdrs["Authorization"] = self.broker_auth
        return hdrs

    def post_json(self, path: str, body: dict[str, Any], timeout: float | None = None) -> dict[str, Any]:
        req = urllib.request.Request(
            f"{self.broker_url}{path}",
            data=json.dumps(body).encode("utf-8"),
            headers=self.headers(json_body=True),
            method="POST",
        )
        with self._opener(req, timeout=timeout or self.timeout) as resp:
            raw = resp.read().decode("utf-8", errors="replace").strip()
            return json.loads(raw) if raw else {}

    def register(self, payload: dict[str, Any]) -> dict[str, Any]:
        enriched = dict(payload)
        enriched.setdefault("client_version", BRIDGE_VERSION)
        enriched.setdefault("client_adapter", BRIDGE_ADAPTER)
        enriched.setdefault("client_sha256", _self_sha256())
        return self.post_json("/register", enriched)

    def create_managed_peer(self, payload: dict[str, Any]) -> dict[str, Any]:
        return self.post_json("/api/peers", payload)

    def heartbeat(self, peer_id: str, extra: dict[str, Any] | None = None) -> dict[str, Any]:
        body: dict[str, Any] = {
            "id": peer_id,
            "client_version": BRIDGE_VERSION,
            "client_adapter": BRIDGE_ADAPTER,
            "client_sha256": _self_sha256(),
        }
        if extra:
            body.update(extra)
        return self.post_json("/heartbeat", body)

    def set_activity(self, peer_id: str, state: str, detail: str = "") -> dict[str, Any]:
        return self.post_json(
            "/activity",
            {
                "id": peer_id,
                "activity": state,
                "activity_detail": str(detail or "")[:120],
            },
            timeout=5.0,
        )

    def set_summary(self, peer_id: str, summary: str) -> dict[str, Any]:
        return self.post_json("/set-summary", {"id": peer_id, "summary": summary}, timeout=5.0)

    def list_peers(self) -> list[dict[str, Any]]:
        res = self.post_json("/list-peers", {"scope": "machine", "cwd": "/"})
        if isinstance(res, list):
            return res
        return list(res.get("peers") or []) if isinstance(res, dict) else []

    def poll_messages(self, peer_id: str, *, mark_delivered: bool = False) -> dict[str, Any]:
        return self.post_json("/poll-messages", {"id": peer_id, "mark_delivered": mark_delivered})

    def mark_message_delivered(self, msg_id: int) -> dict[str, Any]:
        return self.post_json("/mark-message-delivered", {"id": msg_id})

    def send_message(
        self,
        *,
        from_id: str,
        to_id: str,
        text: str,
        room_id: str = "",
        reply_to_id: int | None = None,
    ) -> dict[str, Any]:
        body: dict[str, Any] = {
            "from_id": from_id,
            "from_pid": os.getpid(),
            "to_id": to_id,
            "text": text,
        }
        if room_id:
            body["room_id"] = room_id
        if isinstance(reply_to_id, int) and reply_to_id > 0:
            body["reply_to_id"] = reply_to_id
        return self.post_json("/send-message", body)

    def unregister(self, peer_id: str) -> None:
        try:
            self.post_json("/unregister", {"id": peer_id}, timeout=3.0)
        except Exception:
            pass

    def open_sse(self, peer_id: str, timeout: float = 65.0) -> Any:
        url = f"{self.broker_url}/events?id={urllib.parse.quote(peer_id, safe='')}"
        req = urllib.request.Request(url, headers=self.headers(accept_sse=True), method="GET")
        return self._opener(req, timeout=timeout)

    def download_attachments(
        self,
        message: dict[str, Any],
        attachments_dir: Path,
    ) -> list[dict[str, Any]]:
        """Download message attachments into `<attachments_dir>/<msg_id>/<name>`."""
        raw = message.get("attachments")
        if not isinstance(raw, list) or not raw:
            return []
        msg_key = str(message.get("id") or "msg")
        target_dir = attachments_dir / msg_key
        try:
            target_dir.mkdir(parents=True, exist_ok=True)
        except OSError as exc:
            return [
                {"name": sanitize_attachment_name(att.get("name") or "attachment"), "error": str(exc)}
                for att in raw
                if isinstance(att, dict)
            ]

        results: list[dict[str, Any]] = []
        for att in raw:
            if not isinstance(att, dict):
                continue
            att_id = str(att.get("id") or "").strip()
            name = sanitize_attachment_name(att.get("name") or f"{att_id or 'attachment'}.bin")
            if not att_id:
                results.append({"name": name, "error": "missing attachment id"})
                continue
            dest = target_dir / name
            size = att.get("size")
            if dest.is_file() and (not isinstance(size, int) or dest.stat().st_size == size):
                results.append(
                    {"path": str(dest.resolve()), "name": name, "mime": att.get("mime"), "size": dest.stat().st_size}
                )
                continue
            try:
                url = f"{self.broker_url}/attachments/{urllib.parse.quote(att_id, safe='')}"
                req = urllib.request.Request(url, headers=self.headers(json_body=False), method="GET")
                with self._opener(req, timeout=ATTACHMENT_DOWNLOAD_TIMEOUT_SEC) as resp:
                    data = resp.read()
                tmp = dest.with_suffix(dest.suffix + ".tmp")
                tmp.write_bytes(data)
                os.replace(tmp, dest)
                results.append({"path": str(dest.resolve()), "name": name, "mime": att.get("mime"), "size": len(data)})
            except Exception as exc:
                results.append({"name": name, "error": str(exc)})
        return results


class HcRunner:
    """Thin wrapper around the `hc` (Herdr CLI) subprocess calls."""

    def __init__(
        self,
        hc_bin: str = "hc",
        *,
        read_lines: int = DEFAULT_READ_LINES,
        runner: Callable[..., subprocess.CompletedProcess[str]] | None = None,
    ) -> None:
        self.hc_bin = hc_bin
        self.read_lines = read_lines
        self._run = runner or subprocess.run

    def list_terminals(self, timeout: float = 10.0) -> list[dict[str, Any]]:
        proc = self._run(
            [self.hc_bin, "ls", "--json"],
            capture_output=True,
            text=True,
            encoding="utf-8",
            errors="replace",
            timeout=timeout,
        )
        if proc.returncode != 0:
            err = (proc.stderr or proc.stdout or "").strip()
            raise RuntimeError(f"hc ls failed (exit {proc.returncode}): {err[:200]}")
        raw = (proc.stdout or "").strip()
        if not raw:
            return []
        parsed = json.loads(raw)
        if isinstance(parsed, dict):
            terms = parsed.get("terminals")
            return [t for t in terms if isinstance(t, dict)] if isinstance(terms, list) else []
        if isinstance(parsed, list):
            return [t for t in parsed if isinstance(t, dict)]
        return []

    @staticmethod
    def find_terminal(terminal: str, terminals: list[dict[str, Any]]) -> dict[str, Any] | None:
        want = terminal.strip()
        for entry in terminals:
            if str(entry.get("address") or "").strip() == want:
                return entry
        for entry in terminals:
            if str(entry.get("name") or "").strip() == want:
                return entry
        return None

    @staticmethod
    def is_live(entry: dict[str, Any] | None) -> bool:
        return bool(entry) and str(entry.get("state") or "").strip().lower() == "live"

    @staticmethod
    def terminal_state(entry: dict[str, Any] | None) -> str:
        """Normalize a terminal's live state into `'running'`, `'waiting'`, or `'closed'`."""
        if not HcRunner.is_live(entry):
            return "closed"
        status = str((entry or {}).get("status") or "").strip().lower()
        if status in ("working", "running", "busy"):
            return "running"
        return "waiting"

    @staticmethod
    def is_working(entry: dict[str, Any] | None) -> bool:
        return HcRunner.terminal_state(entry) == "running"

    def read(self, terminal: str, timeout: float = 15.0) -> str:
        cmd = [self.hc_bin, "read", terminal]
        if self.read_lines > 0:
            cmd.extend(["--lines", str(self.read_lines)])
        proc = self._run(
            cmd,
            capture_output=True,
            text=True,
            encoding="utf-8",
            errors="replace",
            timeout=timeout,
        )
        if proc.returncode != 0:
            err = (proc.stderr or proc.stdout or "").strip()
            raise RuntimeError(f"hc read {terminal} failed (exit {proc.returncode}): {err[:200]}")
        return proc.stdout or ""

    def send(self, terminal: str, prompt: str, timeout: float = 15.0) -> None:
        proc = self._run(
            [self.hc_bin, "send", terminal, prompt],
            capture_output=True,
            text=True,
            encoding="utf-8",
            errors="replace",
            timeout=timeout,
        )
        if proc.returncode != 0:
            err = (proc.stderr or proc.stdout or "").strip()
            raise RuntimeError(f"hc send {terminal} failed (exit {proc.returncode}): {err[:200]}")

    def wait(self, terminal: str, timeout_sec: float = DEFAULT_TIMEOUT_SEC) -> tuple[bool, str]:
        wait_secs = max(1, int(timeout_sec))
        try:
            proc = self._run(
                [self.hc_bin, "wait", terminal, "--timeout", str(wait_secs)],
                capture_output=True,
                text=True,
                encoding="utf-8",
                errors="replace",
                timeout=wait_secs + 15.0,
            )
        except subprocess.TimeoutExpired:
            return False, f"hc wait timed out after {wait_secs}s"
        if proc.returncode != 0:
            err = (proc.stderr or proc.stdout or "").strip()
            return False, err[:240] or f"hc wait exited {proc.returncode}"
        return True, ""

    def interrupt(self, terminal: str, timeout: float = 10.0) -> tuple[bool, str]:
        """Interrupt a running terminal via `hc interrupt <term>`, falling back to `hc keys <term> esc`."""
        primary_err = ""
        try:
            proc = self._run(
                [self.hc_bin, "interrupt", terminal],
                capture_output=True,
                text=True,
                encoding="utf-8",
                errors="replace",
                timeout=timeout,
            )
            if proc.returncode == 0:
                return True, "hc interrupt"
            primary_err = (proc.stderr or proc.stdout or "").strip()[:200] or f"exit {proc.returncode}"
        except Exception as exc:
            primary_err = str(exc)[:200]

        try:
            fallback = self._run(
                [self.hc_bin, "keys", terminal, "esc"],
                capture_output=True,
                text=True,
                encoding="utf-8",
                errors="replace",
                timeout=timeout,
            )
            if fallback.returncode == 0:
                return True, "hc keys esc"
            fb_err = (fallback.stderr or fallback.stdout or "").strip()[:200] or f"exit {fallback.returncode}"
            return False, f"interrupt failed ({primary_err}); esc fallback failed ({fb_err})"
        except Exception as exc:
            return False, f"interrupt failed ({primary_err}); esc fallback error ({exc})"


class AgyRunner:
    """Headless `agy` runner used when the configured Herdr terminal is closed."""

    def __init__(
        self,
        agy_bin: str = "agy",
        *,
        runner: Callable[..., subprocess.CompletedProcess[str]] | None = None,
    ) -> None:
        self.agy_bin = agy_bin
        self._run = runner or subprocess.run

    def build_command(self, prompt: str, *, conversation_id: str = "") -> list[str]:
        cid = conversation_id.strip()
        if cid:
            return [self.agy_bin, "--resume", cid, "-p", prompt, "--output-format", "text"]
        return [self.agy_bin, "--continue", "-p", prompt, "--output-format", "text"]

    def run_resume(
        self,
        prompt: str,
        *,
        cwd: str = "",
        conversation_id: str = "",
        timeout_sec: float = DEFAULT_TIMEOUT_SEC,
    ) -> tuple[str, str | None]:
        argv = self.build_command(prompt, conversation_id=conversation_id)
        run_cwd: str | None = None
        if cwd:
            expanded = Path(cwd).expanduser()
            if not expanded.is_dir():
                return "", f"working directory not found: {expanded}"
            run_cwd = str(expanded)
        try:
            proc = self._run(
                argv,
                cwd=run_cwd,
                capture_output=True,
                text=True,
                encoding="utf-8",
                errors="replace",
                timeout=timeout_sec,
            )
        except subprocess.TimeoutExpired:
            return "", f"agy timed out after {int(timeout_sec)}s"
        except Exception as exc:
            return "", f"agy execution failed: {exc}"

        output = strip_ansi(proc.stdout or "").strip()
        if proc.returncode != 0:
            err = strip_ansi(proc.stderr or proc.stdout or "").strip()[:300]
            if output:
                return output, None
            return "", f"agy exit {proc.returncode}: {err or 'unknown error'}"
        return output, None


class HerdrSessionWorker:
    """Manages one configured Herdr terminal session as a first-class peers-bridge peer."""

    def __init__(
        self,
        session: SessionConfig,
        *,
        hub: HubClient,
        hc: HcRunner,
        agy: AgyRunner,
        state_store: StateStore,
        attachments_dir: Path = DEFAULT_ATTACHMENTS_DIR,
        timeout_sec: float = DEFAULT_TIMEOUT_SEC,
        heartbeat_sec: float = DEFAULT_HEARTBEAT_SEC,
        poll_sec: float = DEFAULT_POLL_SEC,
        followup_poll_sec: float = DEFAULT_FOLLOWUP_POLL_SEC,
        followup_window_sec: float | None = None,
        host_id: str = "",
        busy_policy: str = "queue",
        coalesce_sec: float | None = None,
        queue_ack: bool | None = None,
        transcript_tracker: Any | None = None,
    ) -> None:
        self.session = session
        self.hub = hub
        self.hc = hc
        self.agy = agy
        self.state_store = state_store
        self.attachments_dir = Path(attachments_dir).expanduser()
        self.timeout_sec = timeout_sec
        self.heartbeat_sec = heartbeat_sec
        self.poll_sec = poll_sec
        self.followup_poll_sec = max(0.05, float(followup_poll_sec))
        if followup_window_sec is None:
            self.followup_window_sec = _env_float(
                "HERDR_FOLLOWUP_WINDOW_SEC",
                DEFAULT_FOLLOWUP_WINDOW_SEC,
                minimum=0.0,
            )
        else:
            self.followup_window_sec = max(0.0, float(followup_window_sec))
        self.host_id: str = host_id.strip()
        bp = str(busy_policy or "queue").strip().lower()
        self.busy_policy: str = bp if bp in ("queue", "reject") else "queue"
        if coalesce_sec is None:
            self.coalesce_sec = _env_float(
                "PEERS_HERDR_COALESCE_SEC",
                DEFAULT_COALESCE_SEC,
                minimum=0.0,
            )
        else:
            self.coalesce_sec = max(0.0, float(coalesce_sec))
        if queue_ack is None:
            self.queue_ack = _env_bool("PEERS_HERDR_QUEUE_ACK", False)
        else:
            self.queue_ack = bool(queue_ack)
        self.reply_poll_sec: float = _env_float(
            "PEERS_HERDR_REPLY_POLL_SEC",
            DEFAULT_REPLY_POLL_SEC,
            minimum=0.1,
        )
        if transcript_tracker is not None:
            self.transcript_tracker = transcript_tracker
        elif CliTranscriptTracker is not None:
            self.transcript_tracker = CliTranscriptTracker()
        else:
            self.transcript_tracker = None

        self.peer_id: str = ""
        self.revoked: bool = False
        self.sse_connected: bool = False

        # Proactive follow-up watcher context (per session).
        self.last_reply_target: dict[str, Any] | None = None
        self._last_reply_target_is_human: bool = False
        self.last_forwarded_snapshot: str = ""
        self.last_forwarded_reply: str = ""
        self._recent_sent_replies: list[str] = []
        self.last_seen_state: str = ""
        self.last_activity_ts: float = 0.0
        self._last_followup_mono: float = 0.0
        self._running_since_mono: float = 0.0
        self._expecting_deferred_reply: bool = False
        self._last_tx_cursor: Any | None = None
        self._active_tx_cursor: Any | None = None
        self._last_tx_event_id: str = ""

        self._state_lock = threading.RLock()
        self._coalesce_cond = threading.Condition(self._state_lock)
        self._dispatch_lock = threading.Lock()
        self._dispatching: bool = False
        self._dispatching_live: bool = False
        self._delivered_ids: set[int] = set()
        self._in_flight_ids: set[int] = set()
        self._coalesce_buffer: list[tuple[dict[str, Any], str]] = []
        self._coalesce_buffered_ids: set[int] = set()
        self._coalesce_deadline: float = 0.0
        self._coalesce_flushing: bool = False
        self._coalesce_injecting: bool = False
        self._coalesce_gen: int = 0
        self._interrupt_gen: int = 0
        self._last_interrupt_seq: int = 0
        self._followup_pending_msgs: list[dict[str, Any]] = []
        self._followup_meta: dict[int, tuple[str, str]] = {}
        self._last_activity: tuple[str, str] | None = None
        self._last_live: bool | None = None
        self._last_summary: str = ""
        self._stop_event = threading.Event()
        self._wake_event = threading.Event()
        self._hb_wake_event = threading.Event()
        self.daemon: Any | None = None
        self._sse_thread: threading.Thread | None = None
        self._worker_thread: threading.Thread | None = None

    def effective_summary(self, live: bool) -> str:
        base = self.session.summary or f"Herdr {self.session.terminal}"
        if base.endswith(CLOSED_SUMMARY_SUFFIX):
            base = base[: -len(CLOSED_SUMMARY_SUFFIX)].rstrip()
        if live:
            return base
        return f"{base} {CLOSED_SUMMARY_SUFFIX}".strip()

    def _safe_set_activity(self, state: str, detail: str = "", *, force: bool = False) -> None:
        with self._state_lock:
            pid = self.peer_id
            pair = (state, detail[:120])
            if not pid:
                return
            if not force and self._last_activity == pair:
                return
        try:
            self.hub.set_activity(pid, pair[0], pair[1])
            with self._state_lock:
                self._last_activity = pair
        except urllib.error.HTTPError as exc:
            if exc.code == 410:
                self._handle_revoked()
        except Exception:
            pass

    def _safe_set_summary(self, summary: str) -> None:
        with self._state_lock:
            pid = self.peer_id
            if not pid or self._last_summary == summary:
                return
        try:
            self.hub.set_summary(pid, summary)
            with self._state_lock:
                self._last_summary = summary
        except Exception:
            pass

    def _handle_revoked(self) -> None:
        with self._state_lock:
            self.revoked = True
            self.peer_id = ""
            self.sse_connected = False
        self._stop_event.set()
        self._wake_event.set()
        self._hb_wake_event.set()

    def _adopt_peer_by_alias(self) -> str:
        try:
            peers = self.hub.list_peers()
        except Exception:
            return ""
        want = self.session.alias.strip().lower()
        for peer in peers:
            alias = str(peer.get("alias") or peer.get("logical_name") or "").strip().lower()
            pid = str(peer.get("id") or "").strip()
            if not pid or alias != want:
                continue
            try:
                hb = self.hub.heartbeat(pid, {"bridge_mode": "cloud"})
                if hb.get("ok") and not hb.get("reregister"):
                    return pid
            except urllib.error.HTTPError as exc:
                if exc.code == 410:
                    continue
            except Exception:
                continue
        return ""

    def ensure_registered(self, *, live: bool | None = None) -> str:
        """Reuse persisted `peer_id` via heartbeat when possible, else register/reclaim."""
        with self._state_lock:
            if self.revoked:
                raise RuntimeError(f"peer {self.session.alias} revoked by broker")
            if self.peer_id:
                return self.peer_id

        if live is None:
            try:
                terms = self.hc.list_terminals()
                live = self.hc.is_live(self.hc.find_terminal(self.session.terminal, terms))
            except Exception:
                live = False

        summary = self.effective_summary(live)
        saved_id = self.session.peer_id or self.state_store.get_peer_id(self.session.alias)

        # 0) Host-grouped mode: attach as an `openbot` child under `self.host_id` so the
        #    hub topology, peer list, and mobile app group sessions under their server host.
        if self.host_id:
            existing_peers: list[dict[str, Any]] = []
            try:
                existing_peers = self.hub.list_peers()
            except Exception:
                existing_peers = []
            matched_child_id = ""
            for p in existing_peers:
                if (
                    str(p.get("host_id") or "").strip() == self.host_id
                    and str(p.get("agent_id") or "").strip() == self.session.terminal
                    and str(p.get("id") or "").strip()
                ):
                    matched_child_id = str(p["id"]).strip()
                    break
            if matched_child_id:
                with self._state_lock:
                    self.peer_id = matched_child_id
                    self._last_live = live
                self.state_store.set_peer_id(self.session.alias, matched_child_id, self.session.terminal)
                self._safe_set_summary(summary)
                return matched_child_id
            created = self.hub.register(
                {
                    "logical_name": self.session.alias,
                    "kind": "openbot",
                    "host_id": self.host_id,
                    "agent_id": self.session.terminal,
                    "pid": 0,
                    "cwd": self.session.cwd or str(self.state_store.state_dir),
                    "summary": summary,
                    "bridge_mode": "cloud",
                }
            )
            child_id = str(created.get("id") or "").strip()
            if not child_id:
                raise RuntimeError(f"child register returned no id for {self.session.alias}: {created}")
            with self._state_lock:
                self.peer_id = child_id
                self._last_live = live
                self._last_summary = summary
            self.state_store.set_peer_id(self.session.alias, child_id, self.session.terminal)
            return child_id

        # 1) Try reusing saved peer_id via heartbeat first (preserves rooms & chat history).
        if saved_id:
            try:
                hb = self.hub.heartbeat(saved_id, {"bridge_mode": "cloud"})
                if hb.get("ok") and not hb.get("reregister"):
                    with self._state_lock:
                        self.peer_id = saved_id
                        self._last_live = live
                    self.state_store.set_peer_id(self.session.alias, saved_id, self.session.terminal)
                    self._safe_set_summary(summary)
                    return saved_id
            except urllib.error.HTTPError as exc:
                if exc.code == 410:
                    self._handle_revoked()
                    raise RuntimeError(f"peer {self.session.alias} revoked by broker") from exc
                if exc.code not in (404, 409):
                    raise
            except Exception:
                pass

        # 2) Register fresh (pid=0 prevents sibling-session collision in multi-session daemon).
        payload: dict[str, Any] = {
            "logical_name": self.session.alias,
            "pid": 0,
            "cwd": self.session.cwd or str(self.state_store.state_dir),
            "summary": summary,
            "bridge_mode": "cloud",
        }
        try:
            res = self.hub.register(payload)
        except urllib.error.HTTPError as exc:
            if exc.code != 409:
                raise
            adopted = self._adopt_peer_by_alias()
            if adopted:
                with self._state_lock:
                    self.peer_id = adopted
                    self._last_live = live
                self.state_store.set_peer_id(self.session.alias, adopted, self.session.terminal)
                self._safe_set_summary(summary)
                return adopted
            if saved_id:
                self.hub.unregister(saved_id)
            res = self.hub.register(payload)

        peer_id = str(res.get("id") or "").strip()
        if not peer_id:
            raise RuntimeError(f"register returned no id for {self.session.alias}: {res}")
        with self._state_lock:
            self.peer_id = peer_id
            self._last_live = live
            self._last_summary = summary
        self.state_store.set_peer_id(self.session.alias, peer_id, self.session.terminal)
        return peer_id

    def heartbeat_once(self) -> None:
        with self._state_lock:
            pid = self.peer_id
        if not pid:
            self.ensure_registered()
            return
        try:
            res = self.hub.heartbeat(pid, {"bridge_mode": "cloud"})
            if res.get("reregister"):
                with self._state_lock:
                    self.peer_id = ""
                self.ensure_registered()
            elif res.get("update_requested"):
                self._trigger_remote_update()
        except urllib.error.HTTPError as exc:
            if exc.code == 410:
                self._handle_revoked()
                return
            if exc.code == 404:
                with self._state_lock:
                    self.peer_id = ""
                self.ensure_registered()
                return
            raise

    def _trigger_remote_update(self) -> None:
        daemon = self.daemon
        if daemon is not None:
            daemon.handle_remote_update_request(peer_id=self.peer_id)

    def _sync_activity_for_terminal(
        self,
        entry: dict[str, Any] | None,
        terminals: list[dict[str, Any]],
    ) -> None:
        live = self.hc.is_live(entry)
        working = self.hc.is_working(entry)
        children = [
            t for t in terminals
            if str(t.get("parent") or "").strip().lower() == self.session.terminal.strip().lower()
            and self.hc.is_live(t)
        ]
        child_names = [
            str(c.get("name") or c.get("address") or "").strip()
            for c in children
            if str(c.get("name") or c.get("address") or "").strip()
        ]
        if live and working:
            detail = f"터미널 {self.session.terminal} 작업 중"
            if child_names:
                preview = ", ".join(child_names[:2])
                if len(child_names) > 2:
                    preview += f" 외 {len(child_names) - 2}개"
                detail = f"{detail} · 하위 워커 {len(child_names)}개 ({preview})"
            self._safe_set_activity("working", detail)
        elif live and child_names:
            preview = ", ".join(child_names[:2])
            if len(child_names) > 2:
                preview += f" 외 {len(child_names) - 2}개"
            self._safe_set_activity("working", f"하위 워커 {len(child_names)}개 실행 중 ({preview}) · 메인 입력 가능")
        else:
            self._safe_set_activity("idle", "")

    def sync_terminal_status(self, terminals: list[dict[str, Any]] | None = None) -> dict[str, Any] | None:
        """Inspect `hc ls` state and sync live activity & closed-terminal summary to the hub."""
        if terminals is None:
            try:
                terminals = self.hc.list_terminals()
            except Exception as exc:
                print(f"[herdr-bridge:{self.session.alias}] hc ls error: {exc}", file=sys.stderr, flush=True)
                return None

        entry = self.hc.find_terminal(self.session.terminal, terminals)
        live = self.hc.is_live(entry)
        term_state = self.hc.terminal_state(entry)

        with self._state_lock:
            prev_live = self._last_live
            self._last_live = live
            dispatching = self._dispatching
            pid = self.peer_id
            if not dispatching:
                self.last_seen_state = term_state

        if not pid:
            return entry

        if prev_live != live:
            self._safe_set_summary(self.effective_summary(live))

        if not dispatching:
            self._sync_activity_for_terminal(entry, terminals)

        return entry

    def _record_forwarded_context(
        self,
        *,
        message: dict[str, Any],
        snapshot: str,
        reply: str,
        terminal_state: str = "waiting",
        now: float | None = None,
    ) -> None:
        from_id = str(message.get("from_id") or "").strip()
        if not from_id:
            return
        room_id = str(message.get("room_id") or "").strip()
        msg_id = message.get("id")
        reply_to = msg_id if isinstance(msg_id, int) and msg_id > 0 else None
        is_human_target = not is_bot_peer_message(message)
        is_deferred = terminal_state == "running"
        ts = time.time() if now is None else now
        with self._state_lock:
            if is_human_target:
                self.last_reply_target = {
                    "to_id": from_id,
                    "room_id": room_id,
                    "reply_to_id": reply_to,
                }
                self._last_reply_target_is_human = True
            elif is_deferred:
                # Non-human (bot-to-bot) target is armed ONLY as a one-shot deferred reply.
                self.last_reply_target = {
                    "to_id": from_id,
                    "room_id": room_id,
                    "reply_to_id": reply_to,
                }
                self._last_reply_target_is_human = False
            else:
                # Completed bot-to-bot ping (e.g. ack) must NEVER hijack follow-up routing.
                if not self._last_reply_target_is_human:
                    self.last_reply_target = None
            self.last_forwarded_snapshot = snapshot
            norm_rep = _normalize_reply_text(reply)
            self.last_forwarded_reply = norm_rep
            if norm_rep:
                self._recent_sent_replies.append(reply)
                if len(self._recent_sent_replies) > 10:
                    self._recent_sent_replies = self._recent_sent_replies[-10:]
            self.last_seen_state = terminal_state
            self.last_activity_ts = ts
            self._last_followup_mono = time.monotonic()

    def _is_followup_watch_active(self, now: float | None = None) -> bool:
        current_ts = time.time() if now is None else now
        with self._state_lock:
            if self.revoked or not self.peer_id:
                return False
            if self.followup_window_sec <= 0:
                return False
            if not self.last_reply_target or not self.last_forwarded_snapshot:
                return False
            if self.last_activity_ts <= 0:
                return False
            return (current_ts - self.last_activity_ts) <= self.followup_window_sec

    def check_followup_once(
        self,
        *,
        terminals: list[dict[str, Any]] | None = None,
        now: float | None = None,
    ) -> str | None:
        """Check for asynchronous follow-up output on a live terminal after the last reply.

        Runs only when no incoming message is actively being dispatched for this session
        and within `followup_window_sec` of the last incoming message.
        """
        if not self._dispatch_lock.acquire(blocking=False):
            return None
        try:
            current_ts = time.time() if now is None else now
            with self._state_lock:
                if (
                    self._dispatching
                    or self._in_flight_ids
                    or self._coalesce_buffered_ids
                    or self._followup_pending_msgs
                    or self.revoked
                    or not self.peer_id
                ):
                    return None
                if self.followup_window_sec <= 0:
                    return None
                if not self.last_reply_target or not self.last_forwarded_snapshot:
                    return None
                if not self._last_reply_target_is_human and not self._expecting_deferred_reply:
                    self.last_reply_target = None
                    return None
                if self.last_activity_ts <= 0 or (current_ts - self.last_activity_ts) > self.followup_window_sec:
                    return None
                target = dict(self.last_reply_target)
                target_is_human = self._last_reply_target_is_human
                prev_snapshot = self.last_forwarded_snapshot
                prev_reply = self.last_forwarded_reply
                recent_sent = list(self._recent_sent_replies)
                if prev_reply and not recent_sent:
                    recent_sent = [prev_reply]
                pid = self.peer_id
                self._last_followup_mono = time.monotonic()

            if terminals is None:
                try:
                    terminals = self.hc.list_terminals()
                except Exception as exc:
                    print(
                        f"[herdr-bridge:{self.session.alias}] followup hc ls error: {exc}",
                        file=sys.stderr,
                        flush=True,
                    )
                    return None

            entry = self.hc.find_terminal(self.session.terminal, terminals)
            state = self.hc.terminal_state(entry)
            now_mono = time.monotonic()
            with self._state_lock:
                self.last_seen_state = state
                if state == "running":
                    if self._running_since_mono <= 0:
                        self._running_since_mono = now_mono
                else:
                    self._running_since_mono = 0.0
                running_for = (now_mono - self._running_since_mono) if self._running_since_mono > 0 else 0.0
                deferred_pending = self._expecting_deferred_reply
                tx_cursor = self._last_tx_cursor
                last_tx_eid = self._last_tx_event_id

            # Fast structured follow-up check across all supported CLIs (agy/claude/codex/pi/gemini/opencode):
            # delivers clean original Markdown immediately when a deferred or background turn finishes,
            # and relays live tool/step summaries to the top work bar while working!
            if self.transcript_tracker is not None and tx_cursor is not None:
                try:
                    tx_state = self.transcript_tracker.poll(tx_cursor)
                except Exception:
                    tx_state = None
                if tx_state is not None and tx_state.available:
                    local_prompt = str(getattr(tx_state, "last_user_prompt", "") or "").strip()
                    if local_prompt and not local_prompt.startswith("[peers-bridge · "):
                        # A human operator typed directly in the local terminal: never leak
                        # local terminal input or replies to any stale hub target.
                        advanced = (
                            self.transcript_tracker.advance_cursor(tx_cursor, tx_state)
                            if not tx_state.is_working
                            else tx_cursor
                        )
                        with self._state_lock:
                            self._last_tx_cursor = advanced
                            if tx_state.final_event_id and not tx_state.is_working:
                                self._last_tx_event_id = tx_state.final_event_id
                            self.last_reply_target = None
                            self._last_reply_target_is_human = False
                            self._expecting_deferred_reply = False
                        return None
                    if tx_state.is_working:
                        if tx_state.live_status:
                            self._safe_set_activity("working", tx_state.live_status)
                        return None
                    if tx_state.final_reply and tx_state.final_event_id != last_tx_eid:
                        tx_reply = strip_already_sent_reply(
                            tx_state.final_reply,
                            recent_sent,
                            suppress_full_duplicate=True,
                        )
                        if tx_reply and len(tx_reply.strip()) >= MIN_FOLLOWUP_REPLY_CHARS:
                            norm_tx = _normalize_reply_text(tx_reply)
                            to_id = str(target.get("to_id") or "").strip()
                            room_id = str(target.get("room_id") or "").strip()
                            if to_id and norm_tx and norm_tx != prev_reply:
                                advanced = self.transcript_tracker.advance_cursor(tx_cursor, tx_state)
                                with self._state_lock:
                                    self._last_tx_cursor = advanced
                                    self._last_tx_event_id = tx_state.final_event_id
                                    self.last_forwarded_reply = norm_tx
                                    self._recent_sent_replies.append(tx_reply)
                                    if len(self._recent_sent_replies) > 10:
                                        self._recent_sent_replies = self._recent_sent_replies[-10:]
                                    self.last_seen_state = "waiting"
                                    self._expecting_deferred_reply = False
                                    if not target_is_human:
                                        self.last_reply_target = None
                                        self._last_reply_target_is_human = False
                                self._safe_set_activity("idle", "")
                                self.hub.send_message(
                                    from_id=pid,
                                    to_id=to_id,
                                    text=tx_reply,
                                    room_id=room_id,
                                    reply_to_id=None,
                                )
                                return tx_reply

            self._sync_activity_for_terminal(entry, terminals)

            # Normally skip hc.read while terminal is actively running. However, if a
            # background task keeps `hc` status="working" (running >= 12s) or a long turn
            # timed out mid-work (deferred_pending), peek at the screen and deliver as soon
            # as foreground activity above `>` is idle!
            allow_bg_peek = state == "running" and (deferred_pending or running_for >= 12.0)
            if state != "waiting" and not allow_bg_peek:
                return None

            try:
                current_snapshot = self.hc.read(self.session.terminal)
            except Exception as exc:
                print(
                    f"[herdr-bridge:{self.session.alias}] followup hc read error: {exc}",
                    file=sys.stderr,
                    flush=True,
                )
                return None

            if allow_bg_peek and screen_has_foreground_activity(current_snapshot):
                return None

            if not current_snapshot or current_snapshot == prev_snapshot:
                return None
            if strip_ansi(current_snapshot) == strip_ansi(prev_snapshot):
                return None

            # Ignore pure terminal resize/reflow where whitespace-collapsed tail is unchanged.
            prev_clean_norm = _normalize_reply_text(
                "\n".join(_strip_tui_footer(strip_ansi(prev_snapshot).split("\n")))
            )
            cur_clean_norm = _normalize_reply_text(
                "\n".join(_strip_tui_footer(strip_ansi(current_snapshot).split("\n")))
            )
            if cur_clean_norm == prev_clean_norm or (
                len(prev_clean_norm) >= 40
                and cur_clean_norm.endswith(prev_clean_norm[-min(len(prev_clean_norm), 140) :])
            ):
                with self._state_lock:
                    self.last_forwarded_snapshot = current_snapshot
                return None

            # Detect direct local user prompts or conversation-compaction chrome so
            # local terminal input and replies never leak to any hub peer.
            prev_lines = _strip_tui_footer(strip_ansi(prev_snapshot).split("\n"))
            cur_lines = _strip_tui_footer(strip_ansi(current_snapshot).split("\n"))
            delta_lines = _compute_new_screen_lines(prev_lines, cur_lines)
            last_cur_prompt_idx = _find_last_user_prompt_idx(cur_lines)
            if last_cur_prompt_idx is not None and "[peers-bridge · " not in cur_lines[last_cur_prompt_idx]:
                with self._state_lock:
                    self.last_forwarded_snapshot = current_snapshot
                return None
            if any("Conversation compacted" in ln for ln in delta_lines):
                with self._state_lock:
                    self.last_forwarded_snapshot = current_snapshot
                return None

            raw_reply = extract_hc_reply(prev_snapshot, current_snapshot)
            if not raw_reply or len(raw_reply.strip()) < MIN_FOLLOWUP_REPLY_CHARS:
                return None

            reply = strip_already_sent_reply(raw_reply, recent_sent, suppress_full_duplicate=True)
            if not reply or len(reply.strip()) < MIN_FOLLOWUP_REPLY_CHARS:
                if not reply:
                    with self._state_lock:
                        self.last_forwarded_snapshot = current_snapshot
                return None

            norm_reply = _normalize_reply_text(reply)
            if not norm_reply or norm_reply == prev_reply:
                with self._state_lock:
                    self.last_forwarded_snapshot = current_snapshot
                return None

            to_id = str(target.get("to_id") or "").strip()
            room_id = str(target.get("room_id") or "").strip()
            if not to_id:
                return None

            # Update snapshot & deduplication state BEFORE sending so it never double-posts.
            with self._state_lock:
                self.last_forwarded_snapshot = current_snapshot
                self.last_forwarded_reply = norm_reply
                self._recent_sent_replies.append(reply)
                if len(self._recent_sent_replies) > 10:
                    self._recent_sent_replies = self._recent_sent_replies[-10:]
                self.last_seen_state = "waiting"
                self._expecting_deferred_reply = False
                if not target_is_human:
                    self.last_reply_target = None
                    self._last_reply_target_is_human = False

            self.hub.send_message(
                from_id=pid,
                to_id=to_id,
                text=reply,
                room_id=room_id,
                reply_to_id=None,
            )
            return reply
        finally:
            self._dispatch_lock.release()

    def _mark_delivered(self, msg_id: Any) -> None:
        if isinstance(msg_id, int) and msg_id > 0:
            try:
                self.hub.mark_message_delivered(msg_id)
            except Exception as exc:
                print(
                    f"[herdr-bridge:{self.session.alias}] mark-delivered failed for msg={msg_id}: {exc}",
                    file=sys.stderr,
                    flush=True,
                )
            with self._state_lock:
                self._delivered_ids.add(msg_id)
                if len(self._delivered_ids) > 1024:
                    self._delivered_ids = set(sorted(self._delivered_ids)[-512:])

    def _reply_to_message(self, message: dict[str, Any], text: str) -> None:
        with self._state_lock:
            pid = self.peer_id
        from_id = str(message.get("from_id") or "").strip()
        if not pid or not from_id or not text:
            return
        room_id = str(message.get("room_id") or "").strip()
        msg_id = message.get("id")
        reply_to = msg_id if isinstance(msg_id, int) and msg_id > 0 else None
        self.hub.send_message(
            from_id=pid,
            to_id=from_id,
            text=text,
            room_id=room_id,
            reply_to_id=reply_to,
        )

    def _check_busy_guard(
        self,
        message: dict[str, Any],
        *,
        term_entry: dict[str, Any] | None,
        force: bool,
    ) -> str | None:
        """Return `'busy_rejected'` or `'busy_deferred'` if busy-guard blocks dispatch, else None."""
        if self.busy_policy == "queue":
            return None
        with self._state_lock:
            internally_busy_live = self._dispatching and self._dispatching_live
        terminal_working = self.hc.is_working(term_entry) or internally_busy_live
        if not terminal_working or force:
            return None
        if is_human_message(message):
            self._mark_delivered(message.get("id"))
            self._reply_to_message(message, format_busy_reply(self.session.alias, self.session.terminal))
            return "busy_rejected"
        return "busy_deferred"

    def _perform_interrupt(
        self,
        *,
        reason: str = "command",
        message: dict[str, Any] | None = None,
    ) -> tuple[bool, str]:
        """Hard-interrupt the terminal, clear pending follow-ups/coalesce queue, and report idle."""
        with self._coalesce_cond:
            self._interrupt_gen += 1
            self._coalesce_gen += 1
            cleared_buf = list(self._coalesce_buffer)
            self._coalesce_buffer.clear()
            self._followup_pending_msgs.clear()
            self._followup_meta.clear()
            self._coalesce_cond.notify_all()

        for buffered_msg, _ in cleared_buf:
            b_mid = buffered_msg.get("id")
            self._mark_delivered(b_mid)
            if isinstance(b_mid, int):
                with self._state_lock:
                    self._coalesce_buffered_ids.discard(b_mid)

        ok, detail = self.hc.interrupt(self.session.terminal)
        self._safe_set_activity("idle", "", force=True)
        print(
            f"[herdr-bridge:{self.session.alias}] interrupt ({reason}) terminal={self.session.terminal} ok={ok} ({detail})",
            flush=True,
        )
        if message is not None:
            self._mark_delivered(message.get("id"))
            self._reply_to_message(message, f"⏹ [{self.session.alias}] 현재 작업을 중단했습니다.")
        return ok, detail

    def _maybe_handle_hub_interrupt(self, seq: Any, *, reason: str) -> bool:
        """Deduplicate hub interrupt signal by `seq` (when > 0) and execute hard interrupt."""
        if isinstance(seq, bool):
            return False
        try:
            seq_int = int(seq) if seq is not None else 0
        except (TypeError, ValueError):
            seq_int = 0
        with self._state_lock:
            if seq_int > 0:
                if seq_int <= self._last_interrupt_seq:
                    return False
                self._last_interrupt_seq = seq_int
        self._perform_interrupt(reason=reason)
        return True

    def _inject_coalesced_followups(
        self,
        batch: list[tuple[dict[str, Any], str]],
        *,
        gen: int,
    ) -> str:
        """Merge consecutive follow-ups by `(from_id, room_id)`, inject via `hc.send`, and enqueue for turn tracking."""
        if not batch:
            return "interrupted"

        # Group consecutive messages sharing the same (from_id, room_id) so replies route cleanly.
        groups: list[list[tuple[dict[str, Any], str]]] = []
        for item in batch:
            msg, _ = item
            key = (str(msg.get("from_id") or "").strip(), str(msg.get("room_id") or "").strip())
            if groups:
                prev_msg, _ = groups[-1][-1]
                prev_key = (str(prev_msg.get("from_id") or "").strip(), str(prev_msg.get("room_id") or "").strip())
                if key == prev_key:
                    groups[-1].append(item)
                    continue
            groups.append([item])

        for group in groups:
            with self._state_lock:
                if self._stop_event.is_set() or self._coalesce_gen != gen:
                    for m, _ in group:
                        mid = m.get("id")
                        if isinstance(mid, int):
                            self._coalesce_buffered_ids.discard(mid)
                    return "interrupted"

            merged_attachments: list[dict[str, Any]] = []
            text_parts: list[str] = []
            for m, cleaned in group:
                part = cleaned.strip()
                if part:
                    text_parts.append(part)
                atts = self.hub.download_attachments(m, self.attachments_dir)
                if atts:
                    merged_attachments.extend(atts)

            base_msg = dict(group[-1][0])
            merged_text = "\n\n".join(text_parts)
            base_msg["text"] = merged_text

            prompt_text, marker = format_herdr_prompt(
                base_msg,
                text_override=merged_text,
                local_attachments=merged_attachments,
            )

            send_err: Exception | None = None
            try:
                self.hc.send(self.session.terminal, prompt_text)
            except Exception as exc:
                send_err = exc

            for m, _ in group:
                mid = m.get("id")
                self._mark_delivered(mid)
                if isinstance(mid, int):
                    with self._state_lock:
                        self._coalesce_buffered_ids.discard(mid)

            if send_err is not None:
                self._reply_to_message(
                    base_msg,
                    f"⚠️ [{self.session.alias}] 터미널({self.session.terminal}) 전송 실패: {send_err}",
                )
                continue

            with self._coalesce_cond:
                if self._coalesce_gen == gen:
                    self._followup_pending_msgs.append(base_msg)
                    self._followup_meta[id(base_msg)] = (prompt_text, marker)
                    self._coalesce_cond.notify_all()

            if self.queue_ack and any(is_human_message(m) for m, _ in group):
                self._reply_to_message(
                    base_msg,
                    f"📨 [{self.session.alias}] 현재 턴 진행 중이라 터미널({self.session.terminal}) 입력 대기열에 전달했습니다.",
                )

        return "queued_hc"

    def _enqueue_live_followup(self, message: dict[str, Any], cleaned_text: str) -> str:
        """Buffer rapid follow-ups for `coalesce_sec` while a live turn is running, then inject once."""
        msg_id = message.get("id")
        if self.coalesce_sec <= 0.0:
            with self._coalesce_cond:
                gen = self._coalesce_gen
                if isinstance(msg_id, int):
                    self._coalesce_buffered_ids.add(msg_id)
                self._coalesce_injecting = True
            try:
                return self._inject_coalesced_followups([(message, cleaned_text)], gen=gen)
            finally:
                with self._coalesce_cond:
                    self._coalesce_injecting = False
                    self._coalesce_cond.notify_all()

        with self._coalesce_cond:
            gen = self._coalesce_gen
            self._coalesce_buffer.append((message, cleaned_text))
            if isinstance(msg_id, int):
                self._coalesce_buffered_ids.add(msg_id)
            self._coalesce_deadline = time.monotonic() + self.coalesce_sec
            if self._coalesce_flushing:
                self._coalesce_cond.notify_all()
                return "queued_hc"
            self._coalesce_flushing = True
            batch: list[tuple[dict[str, Any], str]] = []
            try:
                while not self._stop_event.is_set() and self._coalesce_gen == gen:
                    rem = self._coalesce_deadline - time.monotonic()
                    if rem <= 0:
                        break
                    self._coalesce_cond.wait(timeout=rem)
                if self._stop_event.is_set() or self._coalesce_gen != gen:
                    return "interrupted"
                batch = list(self._coalesce_buffer)
                self._coalesce_buffer.clear()
                self._coalesce_injecting = True
            finally:
                self._coalesce_flushing = False
                if not self._coalesce_injecting:
                    self._coalesce_cond.notify_all()

        try:
            return self._inject_coalesced_followups(batch, gen=gen)
        finally:
            with self._coalesce_cond:
                self._coalesce_injecting = False
                self._coalesce_cond.notify_all()

    def _pop_pending_followups(self, turn_gen: int) -> tuple[dict[str, Any], str, str] | None:
        """Wait for any in-progress coalesce flush, then pop pending follow-up(s) for the next live turn."""
        with self._coalesce_cond:
            while (
                (self._coalesce_flushing or self._coalesce_injecting)
                and not self._stop_event.is_set()
                and self._interrupt_gen == turn_gen
            ):
                self._coalesce_cond.wait(timeout=0.5)
            if self._stop_event.is_set() or self._interrupt_gen != turn_gen:
                return None
            if not self._followup_pending_msgs:
                return None
            pending = list(self._followup_pending_msgs)
            self._followup_pending_msgs.clear()
            last_msg = pending[-1]
            meta = self._followup_meta.pop(id(last_msg), None)
            for m in pending[:-1]:
                self._followup_meta.pop(id(m), None)
        if meta is not None:
            fu_prompt, fu_marker = meta
        else:
            fu_prompt, fu_marker = format_herdr_prompt(last_msg)
        return last_msg, fu_prompt, fu_marker

    def handle_message(
        self,
        message: dict[str, Any],
        *,
        terminals: list[dict[str, Any]] | None = None,
    ) -> str:
        """Process one incoming message synchronously.

        Returns one of: `'dispatched_hc'`, `'dispatched_agy'`, `'queued_hc'`,
        `'interrupted'`, `'busy_rejected'`, `'busy_deferred'`, `'skipped'`.
        """
        msg_id = message.get("id")
        from_id = str(message.get("from_id") or "").strip()
        with self._state_lock:
            pid = self.peer_id
            if not from_id or from_id == pid:
                return "skipped"
            if isinstance(msg_id, int) and (msg_id in self._delivered_ids or msg_id in self._coalesce_buffered_ids):
                return "skipped"

        raw_text = str(message.get("text") or "")
        if is_human_message(message) and is_interrupt_command(raw_text):
            self._perform_interrupt(reason="command", message=message)
            return "interrupted"

        force, cleaned_text = strip_force_prefix(raw_text)

        if terminals is None:
            try:
                terminals = self.hc.list_terminals()
            except Exception as exc:
                print(f"[herdr-bridge:{self.session.alias}] hc ls failed during dispatch: {exc}", file=sys.stderr, flush=True)
                terminals = []

        term_entry = self.hc.find_terminal(self.session.terminal, terminals)
        busy_action = self._check_busy_guard(message, term_entry=term_entry, force=force)
        if busy_action is not None:
            return busy_action

        live = self.hc.is_live(term_entry)
        terminal_was_working = self.hc.is_working(term_entry)
        with self._state_lock:
            already_waiting_live = self._dispatching and self._dispatching_live
        sender_label = str(message.get("from_alias") or from_id)

        # Instant mid-work side-reply: when a human asks a quick status check ("뭐해?",
        # "진행상황", "어디까지?") while a long turn is already running, answer immediately
        # from the live screen without disturbing or queuing into the active turn.
        if (
            live
            and already_waiting_live
            and not force
            and is_human_message(message)
            and is_quick_status_query(cleaned_text)
        ):
            self._mark_delivered(msg_id)
            live_detail = ""
            with self._state_lock:
                active_cur = self._active_tx_cursor
            if self.transcript_tracker is not None and active_cur is not None:
                try:
                    st_now = self.transcript_tracker.poll(active_cur)
                    if st_now.available and st_now.live_status:
                        live_detail = st_now.live_status
                except Exception:
                    pass
            if not live_detail:
                try:
                    live_detail = extract_hc_live_status(self.hc.read(self.session.terminal))
                except Exception:
                    live_detail = ""
            status_reply = (
                f"⏳ [{self.session.alias}] 지금 작업 진행 중입니다 — {live_detail}. 끝나면 바로 답변 보낼게요!"
                if live_detail
                else f"⏳ [{self.session.alias}] 지금 이전 요청 작업 진행 중입니다. 끝나면 바로 답변 보낼게요!"
            )
            self._reply_to_message(message, status_reply)
            return "quick_status_replied"

        # In queue mode (default for coding agents), if our bridge is already waiting on
        # a previous live turn, coalesce rapid follow-ups and inject directly into the
        # coding agent's input queue so messages are never blocked or dropped.
        if live and self.busy_policy == "queue" and already_waiting_live:
            return self._enqueue_live_followup(message, cleaned_text)

        if self.queue_ack and live and self.busy_policy == "queue" and terminal_was_working and is_human_message(message):
            self._reply_to_message(
                message,
                f"📨 [{self.session.alias}] 메인 세션 작업 중이라 터미널({self.session.terminal}) 입력 대기열에 전달했습니다. 현재 턴이 끝나면 이어서 답변할게요.",
            )

        # For `!!` (or legacy `!강제`/`!force`/`/force`) override against an already-working terminal, avoid deadlocking behind an
        # in-flight `hc wait` lock; normal dispatches serialize via per-session `_dispatch_lock`.
        acquired = False
        if not (force and live and self._dispatching):
            self._dispatch_lock.acquire()
            acquired = True

        try:
            with self._state_lock:
                self._dispatching = True
                self._dispatching_live = live

            local_attachments = self.hub.download_attachments(message, self.attachments_dir)
            prompt, marker = format_herdr_prompt(
                message,
                text_override=cleaned_text if force else None,
                local_attachments=local_attachments,
            )

            if live:
                return self._dispatch_live_hc(
                    message,
                    prompt=prompt,
                    marker=marker,
                    sender_label=sender_label,
                    term_entry=term_entry,
                )
            return self._dispatch_closed_agy(
                message,
                prompt=prompt,
                sender_label=sender_label,
            )
        finally:
            if acquired:
                with self._state_lock:
                    self._dispatching = False
                    self._dispatching_live = False
                self._dispatch_lock.release()
            self._safe_set_activity("idle", "", force=True)

    @staticmethod
    def _build_transcript_needle(marker: str, prompt: str) -> str:
        """Build a unique per-turn needle (`[peers-bridge · CEO] <snippet>`) for session matching."""
        for line in str(prompt or "").splitlines():
            s = line.strip()
            if s:
                return s[:96]
        return str(marker or "").strip()

    def _snapshot_transcript_cursor(self, term_entry: dict[str, Any] | None) -> Any | None:
        if self.transcript_tracker is None:
            return None
        cli_hint = normalize_cli_kind(
            self.session.cli or (term_entry.get("agent") if isinstance(term_entry, dict) else "")
        )
        cwd = str(
            (term_entry.get("cwd") if isinstance(term_entry, dict) else "")
            or self.session.cwd
            or ""
        ).strip()
        conv_id = self.session.conversation_id.strip()
        # Without explicit CLI kind, conversation_id, or cwd, avoid auto-scanning unrelated local stores.
        if not cli_hint and not conv_id and not cwd:
            return None
        try:
            return self.transcript_tracker.snapshot_cursor(
                cli_kind=cli_hint,
                conversation_id=conv_id,
                cwd=cwd,
            )
        except Exception:
            return None

    def _poll_transcript_once(
        self,
        tx_cursor: Any | None,
        *,
        needle: str,
    ) -> Any | None:
        if self.transcript_tracker is None or tx_cursor is None:
            return None
        try:
            return self.transcript_tracker.poll(tx_cursor, prompt_marker=needle)
        except Exception:
            return None

    def _wait_for_live_reply(
        self,
        *,
        terminal: str,
        before_screen: str,
        marker: str,
        prompt: str,
        turn_gen: int,
        tx_cursor: Any | None = None,
    ) -> tuple[bool, str, str | None, str | None, Any | None]:
        """Wait for a live terminal turn to finish.

        Returns `(wait_ok, wait_err, stable_screen, structured_reply, tx_state)`.
        Prioritizes structured CLI transcripts (agy/claude/codex/pi/gemini/opencode)
        for 100% clean user-facing final output + live step/tool status relay to the
        top work bar, with `hc.wait` + `hc.read` screen stability as universal fallback.
        """
        needle = self._build_transcript_needle(marker, prompt)
        wait_result: dict[str, Any] = {"ok": False, "err": ""}
        wait_done = threading.Event()

        def _run_wait() -> None:
            try:
                ok, err = self.hc.wait(terminal, timeout_sec=self.timeout_sec)
                wait_result["ok"] = ok
                wait_result["err"] = err
            except Exception as exc:
                wait_result["ok"] = False
                wait_result["err"] = str(exc)
            finally:
                wait_done.set()

        t = threading.Thread(target=_run_wait, daemon=True, name=f"hc-wait-{terminal}")
        t.start()

        # Fast path: if `hc.wait` finishes immediately (or in unit tests), check structured transcript
        # once and return with zero extra `hc.read` calls.
        if wait_done.wait(timeout=0.05):
            tx_state = self._poll_transcript_once(tx_cursor, needle=needle)
            if tx_state is not None and tx_state.available and tx_state.final_reply and not tx_state.is_working:
                return True, "", None, tx_state.final_reply, tx_state
            return bool(wait_result["ok"]), str(wait_result["err"]), None, None, tx_state

        deadline = time.monotonic() + max(1.0, self.timeout_sec)
        poll_interval = max(0.1, self.reply_poll_sec)
        last_norm_cand = ""
        stable_hits = 0
        last_tx_state: Any | None = None

        while not wait_done.is_set():
            with self._state_lock:
                if self._interrupt_gen != turn_gen or self._stop_event.is_set():
                    return False, "interrupted", None, None, last_tx_state
            rem = deadline - time.monotonic()
            if rem <= 0:
                break
            step_wait = min(0.5 if (tx_cursor is not None and getattr(tx_cursor, "source_path", "")) else poll_interval, rem)
            if wait_done.wait(timeout=step_wait):
                break
            with self._state_lock:
                if self._interrupt_gen != turn_gen or self._stop_event.is_set():
                    return False, "interrupted", None, None, last_tx_state
                recent_sent = list(self._recent_sent_replies)

            # 1) Structured CLI transcript poll (fast, zero-noise, relays live step/tool status).
            tx_state = self._poll_transcript_once(tx_cursor, needle=needle)
            if tx_state is not None and tx_state.available:
                last_tx_state = tx_state
                if tx_state.is_working:
                    if tx_state.live_status:
                        self._safe_set_activity("working", tx_state.live_status)
                    last_norm_cand = ""
                    stable_hits = 0
                    continue
                if tx_state.final_reply:
                    return True, "", None, tx_state.final_reply, tx_state

            # 2) Universal fallback: `hc read` screen-stability check (handles unknown CLIs & background tasks).
            try:
                cur_screen = self.hc.read(terminal)
            except Exception:
                continue
            if not cur_screen or cur_screen == before_screen:
                continue
            if screen_has_foreground_activity(cur_screen):
                screen_live = extract_hc_live_status(cur_screen)
                if screen_live:
                    self._safe_set_activity("working", screen_live)
                last_norm_cand = ""
                stable_hits = 0
                continue
            cand = extract_hc_reply(before_screen, cur_screen, prompt_marker=marker, prompt_text=prompt)
            if cand and recent_sent:
                cand = strip_already_sent_reply(cand, recent_sent, suppress_full_duplicate=True)
            norm_cand = _normalize_reply_text(cand)
            if norm_cand:
                if norm_cand == last_norm_cand:
                    stable_hits += 1
                else:
                    last_norm_cand = norm_cand
                    stable_hits = 1
                if stable_hits >= 2:
                    return True, "", cur_screen, None, last_tx_state
            else:
                last_norm_cand = ""
                stable_hits = 0

        # Final transcript check once `hc.wait` exited or deadline hit.
        tx_final = self._poll_transcript_once(tx_cursor, needle=needle)
        if tx_final is not None and tx_final.available:
            last_tx_state = tx_final
            if tx_final.final_reply and not tx_final.is_working:
                return True, "", None, tx_final.final_reply, tx_final

        if wait_done.is_set():
            return bool(wait_result["ok"]), str(wait_result["err"]), None, None, last_tx_state
        return False, f"hc wait timed out after {int(self.timeout_sec)}s", None, None, last_tx_state

    def _dispatch_live_hc(
        self,
        message: dict[str, Any],
        *,
        prompt: str,
        marker: str,
        sender_label: str,
        term_entry: dict[str, Any] | None = None,
    ) -> str:
        terminal = self.session.terminal
        alias = self.session.alias
        with self._state_lock:
            turn_gen = self._interrupt_gen
        self._safe_set_activity("working", f"{sender_label} 요청 처리 중…", force=True)

        tx_cursor = self._snapshot_transcript_cursor(term_entry)
        with self._state_lock:
            self._active_tx_cursor = tx_cursor

        try:
            before_screen = self.hc.read(terminal)
        except Exception:
            before_screen = ""

        try:
            self.hc.send(terminal, prompt)
        except Exception as exc:
            self._mark_delivered(message.get("id"))
            self._reply_to_message(message, f"⚠️ [{alias}] 터미널({terminal}) 전송 실패: {exc}")
            with self._state_lock:
                self._active_tx_cursor = None
            return "dispatched_hc"

        # Mark delivered right after injection so restarts mid-turn never duplicate prompts.
        self._mark_delivered(message.get("id"))

        wait_ok, wait_err, polled_screen, structured_reply, tx_state = self._wait_for_live_reply(
            terminal=terminal,
            before_screen=before_screen,
            marker=marker,
            prompt=prompt,
            turn_gen=turn_gen,
            tx_cursor=tx_cursor,
        )
        with self._state_lock:
            if self._interrupt_gen != turn_gen:
                self._active_tx_cursor = None
                return "interrupted"

        if polled_screen is not None:
            after_screen = polled_screen
        elif structured_reply:
            try:
                after_screen = self.hc.read(terminal)
            except Exception:
                after_screen = before_screen
        else:
            try:
                after_screen = self.hc.read(terminal)
            except Exception as exc:
                self._reply_to_message(message, f"⚠️ [{alias}] 터미널({terminal}) 화면 읽기 실패: {exc}")
                with self._state_lock:
                    self._active_tx_cursor = None
                return "dispatched_hc"

        if structured_reply:
            extracted_reply = structured_reply.strip()
        else:
            extracted_reply = extract_hc_reply(before_screen, after_screen, prompt_marker=marker, prompt_text=prompt)
        with self._state_lock:
            recent_sent = list(self._recent_sent_replies)
        if extracted_reply and recent_sent and not structured_reply:
            extracted_reply = strip_already_sent_reply(
                extracted_reply,
                recent_sent,
                suppress_full_duplicate=False,
            )
        reply = extracted_reply
        still_working = False
        if not reply:
            still_working = bool(
                (tx_state is not None and tx_state.available and tx_state.is_working)
                or screen_has_foreground_activity(after_screen)
            )
            if still_working:
                live_detail = (
                    (tx_state.live_status if (tx_state is not None and tx_state.live_status) else "")
                    or extract_hc_live_status(after_screen)
                )
                reply = (
                    f"⏳ [{alias}] 아직 작업 진행 중입니다 ({live_detail}). 완료되면 바로 답변 보낼게요."
                    if live_detail
                    else f"⏳ [{alias}] 아직 작업 진행 중입니다. 완료되면 바로 답변 보낼게요."
                )
            elif not wait_ok:
                reply = f"⚠️ [{alias}] 터미널({terminal}) 응답 대기 실패: {wait_err}"
            else:
                reply = f"⚠️ [{alias}] 터미널({terminal})에서 새 응답을 감지하지 못했습니다."

        if self.transcript_tracker is not None and tx_cursor is not None:
            next_tx_cursor = (
                self.transcript_tracker.advance_cursor(tx_cursor, tx_state)
                if (tx_state is not None and tx_state.available and not still_working)
                else tx_cursor
            )
        else:
            next_tx_cursor = None

        with self._state_lock:
            self._expecting_deferred_reply = bool(still_working)
            self._last_tx_cursor = next_tx_cursor
            if tx_state is not None and tx_state.final_event_id and not still_working:
                self._last_tx_event_id = tx_state.final_event_id
            self._active_tx_cursor = None
        self._record_forwarded_context(
            message=message,
            snapshot=after_screen,
            reply=extracted_reply,
            terminal_state="running" if (not wait_ok or still_working) else "waiting",
        )
        self._reply_to_message(message, reply)

        # Continuous multi-turn reply tracking: if follow-up(s) were injected into the live
        # terminal while the previous turn was executing, automatically wait for and forward
        # each follow-up turn's reply (capped at MAX_FOLLOWUP_TURNS).
        current_screen = after_screen
        current_tx_cursor = next_tx_cursor
        for _ in range(MAX_FOLLOWUP_TURNS):
            next_fu = self._pop_pending_followups(turn_gen)
            if next_fu is None:
                break
            fu_msg, fu_prompt, fu_marker = next_fu
            fu_sender = str(fu_msg.get("from_alias") or fu_msg.get("from_id") or sender_label)
            self._safe_set_activity("working", f"{fu_sender} 후속 요청 처리 중…", force=True)
            with self._state_lock:
                self._active_tx_cursor = current_tx_cursor

            fu_before_screen = current_screen
            fu_wait_ok, fu_wait_err, fu_polled_screen, fu_structured, fu_tx_state = self._wait_for_live_reply(
                terminal=terminal,
                before_screen=fu_before_screen,
                marker=fu_marker,
                prompt=fu_prompt,
                turn_gen=turn_gen,
                tx_cursor=current_tx_cursor,
            )
            with self._state_lock:
                if self._interrupt_gen != turn_gen:
                    self._active_tx_cursor = None
                    return "interrupted"

            if fu_polled_screen is not None:
                fu_after_screen = fu_polled_screen
            elif fu_structured:
                try:
                    fu_after_screen = self.hc.read(terminal)
                except Exception:
                    fu_after_screen = fu_before_screen
            else:
                try:
                    fu_after_screen = self.hc.read(terminal)
                except Exception as exc:
                    self._reply_to_message(fu_msg, f"⚠️ [{alias}] 터미널({terminal}) 화면 읽기 실패: {exc}")
                    with self._state_lock:
                        self._active_tx_cursor = None
                    return "dispatched_hc"

            if fu_structured:
                fu_extracted = fu_structured.strip()
            else:
                fu_extracted = extract_hc_reply(
                    fu_before_screen,
                    fu_after_screen,
                    prompt_marker=fu_marker,
                    prompt_text=fu_prompt,
                )
            with self._state_lock:
                recent_sent = list(self._recent_sent_replies)
            if fu_extracted and recent_sent and not fu_structured:
                fu_extracted = strip_already_sent_reply(
                    fu_extracted,
                    recent_sent,
                    suppress_full_duplicate=False,
                )
            fu_reply = fu_extracted
            fu_still_working = False
            if not fu_reply:
                fu_still_working = bool(
                    (fu_tx_state is not None and fu_tx_state.available and fu_tx_state.is_working)
                    or screen_has_foreground_activity(fu_after_screen)
                )
                if fu_still_working:
                    live_detail = (
                        (fu_tx_state.live_status if (fu_tx_state is not None and fu_tx_state.live_status) else "")
                        or extract_hc_live_status(fu_after_screen)
                    )
                    fu_reply = (
                        f"⏳ [{alias}] 아직 작업 진행 중입니다 ({live_detail}). 완료되면 바로 답변 보낼게요."
                        if live_detail
                        else f"⏳ [{alias}] 아직 작업 진행 중입니다. 완료되면 바로 답변 보낼게요."
                    )
                elif not fu_wait_ok:
                    fu_reply = f"⚠️ [{alias}] 터미널({terminal}) 응답 대기 실패: {fu_wait_err}"
                else:
                    fu_reply = f"⚠️ [{alias}] 터미널({terminal})에서 새 응답을 감지하지 못했습니다."

            if self.transcript_tracker is not None and current_tx_cursor is not None:
                current_tx_cursor = (
                    self.transcript_tracker.advance_cursor(current_tx_cursor, fu_tx_state)
                    if (fu_tx_state is not None and fu_tx_state.available and not fu_still_working)
                    else current_tx_cursor
                )
            with self._state_lock:
                self._expecting_deferred_reply = bool(fu_still_working)
                self._last_tx_cursor = current_tx_cursor
                if fu_tx_state is not None and fu_tx_state.final_event_id and not fu_still_working:
                    self._last_tx_event_id = fu_tx_state.final_event_id
                self._active_tx_cursor = None
            self._record_forwarded_context(
                message=fu_msg,
                snapshot=fu_after_screen,
                reply=fu_extracted,
                terminal_state="running" if (not fu_wait_ok or fu_still_working) else "waiting",
            )
            self._reply_to_message(fu_msg, fu_reply)
            current_screen = fu_after_screen

        return "dispatched_hc"

    def _dispatch_closed_agy(
        self,
        message: dict[str, Any],
        *,
        prompt: str,
        sender_label: str,
    ) -> str:
        alias = self.session.alias
        self._safe_set_summary(self.effective_summary(live=False))
        self._safe_set_activity("working", f"{sender_label} 요청 처리 중 (자동 재개)…", force=True)

        reply, err = self.agy.run_resume(
            prompt,
            cwd=self.session.cwd,
            conversation_id=self.session.conversation_id,
            timeout_sec=self.timeout_sec,
        )
        self._mark_delivered(message.get("id"))
        if err and not reply:
            reply = f"⚠️ [{alias}] 자동 재개 실행 실패: {err}"
        elif not reply:
            reply = f"⚠️ [{alias}] 자동 재개 응답이 비어 있습니다."
        with self._state_lock:
            self.last_forwarded_snapshot = ""
            self.last_seen_state = "closed"
        self._reply_to_message(message, reply)
        return "dispatched_agy"

    def poll_once(self, *, terminals: list[dict[str, Any]] | None = None, async_dispatch: bool = False) -> int:
        """Poll unread messages (`mark_delivered: false`) and dispatch each one."""
        with self._state_lock:
            pid = self.peer_id
        if not pid:
            return 0
        payload = self.hub.poll_messages(pid, mark_delivered=False)
        if payload.get("reregister"):
            with self._state_lock:
                self.peer_id = ""
            self.ensure_registered()
            return 0

        # Handle hub-initiated hard interrupt signals carried on poll responses.
        poll_interrupt_seq = payload.get("interrupt_seq")
        if poll_interrupt_seq is None and isinstance(payload.get("interrupts"), dict):
            poll_interrupt_seq = payload["interrupts"].get(pid)
        if poll_interrupt_seq is not None:
            self._maybe_handle_hub_interrupt(poll_interrupt_seq, reason="poll")

        messages = payload.get("messages") or []
        if not messages:
            return 0

        handled = 0
        for msg in messages:
            if not isinstance(msg, dict):
                continue
            msg_id = msg.get("id")
            with self._state_lock:
                if isinstance(msg_id, int) and (
                    msg_id in self._delivered_ids
                    or msg_id in self._in_flight_ids
                    or msg_id in self._coalesce_buffered_ids
                ):
                    continue
                if not async_dispatch:
                    if isinstance(msg_id, int):
                        self._in_flight_ids.add(msg_id)

            raw_text = str(msg.get("text") or "")
            if is_human_message(msg) and is_interrupt_command(raw_text):
                try:
                    status = self.handle_message(msg, terminals=terminals)
                    if status == "interrupted":
                        handled += 1
                finally:
                    if not async_dispatch and isinstance(msg_id, int):
                        with self._state_lock:
                            self._in_flight_ids.discard(msg_id)
                continue

            if not async_dispatch:
                try:
                    status = self.handle_message(msg, terminals=terminals)
                    if status in ("dispatched_hc", "dispatched_agy", "busy_rejected", "queued_hc", "interrupted"):
                        handled += 1
                finally:
                    if isinstance(msg_id, int):
                        with self._state_lock:
                            self._in_flight_ids.discard(msg_id)
                continue

            # Async daemon mode: fast busy-guard on poll thread (ONLY when busy_policy == "reject")
            # so human gets instant `⏳` reply even while an earlier `hc wait` blocks the dispatch thread.
            # Under default busy_policy == "queue", fall through so handle_message() force-injects
            # directly into the live coding agent's input queue without requiring `!!`.
            force, _ = strip_force_prefix(raw_text)
            with self._state_lock:
                busy_live = self._dispatching and self._dispatching_live
            if self.busy_policy == "reject" and busy_live and not force:
                if is_human_message(msg):
                    self._mark_delivered(msg_id)
                    self._reply_to_message(msg, format_busy_reply(self.session.alias, self.session.terminal))
                    handled += 1
                continue

            if isinstance(msg_id, int):
                with self._state_lock:
                    self._in_flight_ids.add(msg_id)
            handled += 1

            def _run_msg(m: dict[str, Any], mid: Any) -> None:
                try:
                    self.handle_message(m)
                except Exception as exc:
                    print(
                        f"[herdr-bridge:{self.session.alias}] message {mid} failed: {exc}",
                        file=sys.stderr,
                        flush=True,
                    )
                finally:
                    if isinstance(mid, int):
                        with self._state_lock:
                            self._in_flight_ids.discard(mid)
                    self._wake_event.set()

            threading.Thread(
                target=_run_msg,
                args=(msg, msg_id),
                name=f"herdr-dispatch-{self.session.alias}-{msg_id}",
                daemon=True,
            ).start()

        return handled

    def _handle_sse_event(self, event_name: str, data_str: str, pid: str) -> bool:
        """Process one completed SSE event. Returns False when revoked."""
        if event_name == "revoked":
            self._handle_revoked()
            return False
        parsed: dict[str, Any] | None = None
        stripped = data_str.strip()
        if stripped.startswith("{"):
            try:
                loaded = json.loads(stripped)
                if isinstance(loaded, dict):
                    parsed = loaded
            except Exception:
                parsed = None
        if parsed and str(parsed.get("type") or "").strip().lower() == "interrupt":
            target_pid = str(parsed.get("peer_id") or "").strip()
            if not target_pid or target_pid == pid:
                self._maybe_handle_hub_interrupt(parsed.get("seq"), reason="sse")
        if event_name == "peer_update_requested":
            self._hb_wake_event.set()
            self._wake_event.set()
            if self.daemon is not None:
                self.daemon._hb_wake_event.set()
        if event_name == "wake":
            self._wake_event.set()
        return True

    def _sse_loop(self) -> None:
        backoff_idx = 0
        while not self._stop_event.is_set():
            with self._state_lock:
                pid = self.peer_id
            if not pid:
                self._stop_event.wait(0.25)
                continue
            try:
                with self.hub.open_sse(pid, timeout=65.0) as resp:
                    self.sse_connected = True
                    backoff_idx = 0
                    self._wake_event.set()
                    event_name = ""
                    data_lines: list[str] = []
                    while not self._stop_event.is_set():
                        with self._state_lock:
                            if self.peer_id != pid:
                                break
                        raw = resp.readline()
                        if not raw:
                            if event_name or data_lines:
                                if not self._handle_sse_event(event_name, "\n".join(data_lines), pid):
                                    return
                            break
                        line = raw.decode("utf-8", errors="replace").rstrip("\r\n")
                        if not line:
                            if event_name or data_lines:
                                if not self._handle_sse_event(event_name, "\n".join(data_lines), pid):
                                    return
                            event_name = ""
                            data_lines = []
                            continue
                        if line.startswith(":"):
                            continue
                        if line.startswith("event:"):
                            event_name = line[6:].strip()
                            if event_name == "revoked":
                                self._handle_revoked()
                                return
                        elif line.startswith("data:"):
                            data_lines.append(line[5:].strip())
            except urllib.error.HTTPError as exc:
                self.sse_connected = False
                if exc.code == 410:
                    self._handle_revoked()
                    return
                delay = BACKOFF_SECONDS[min(backoff_idx, len(BACKOFF_SECONDS) - 1)]
                backoff_idx += 1
                self._stop_event.wait(delay)
            except Exception:
                self.sse_connected = False
                delay = BACKOFF_SECONDS[min(backoff_idx, len(BACKOFF_SECONDS) - 1)]
                backoff_idx += 1
                self._stop_event.wait(delay)

    def _run_loop(self) -> None:
        backoff_idx = 0
        while not self._stop_event.is_set():
            try:
                pid = self.ensure_registered()
                print(
                    f"[herdr-bridge] online alias={self.session.alias} terminal={self.session.terminal} id={pid}",
                    flush=True,
                )
                break
            except Exception as exc:
                if self.revoked:
                    return
                delay = BACKOFF_SECONDS[min(backoff_idx, len(BACKOFF_SECONDS) - 1)]
                backoff_idx += 1
                print(
                    f"[herdr-bridge:{self.session.alias}] register failed ({exc}); retrying in {delay}s",
                    file=sys.stderr,
                    flush=True,
                )
                self._stop_event.wait(delay)

        if self._stop_event.is_set():
            return

        self._sse_thread = threading.Thread(
            target=self._sse_loop,
            name=f"herdr-sse-{self.session.alias}",
            daemon=True,
        )
        self._sse_thread.start()

        last_hb = time.monotonic()
        while not self._stop_event.is_set():
            now = time.monotonic()
            heartbeat_forced = self._hb_wake_event.is_set()
            if heartbeat_forced:
                self._hb_wake_event.clear()
            if heartbeat_forced or now - last_hb >= self.heartbeat_sec:
                try:
                    self.heartbeat_once()
                    last_hb = time.monotonic()
                except Exception as exc:
                    print(
                        f"[herdr-bridge:{self.session.alias}] heartbeat error: {exc}",
                        file=sys.stderr,
                        flush=True,
                    )
            try:
                self.poll_once(async_dispatch=True)
            except Exception as exc:
                print(
                    f"[herdr-bridge:{self.session.alias}] poll error: {exc}",
                    file=sys.stderr,
                    flush=True,
                )

            if self._is_followup_watch_active():
                with self._state_lock:
                    since_followup = time.monotonic() - self._last_followup_mono
                if since_followup >= self.followup_poll_sec:
                    try:
                        self.check_followup_once()
                    except Exception as exc:
                        print(
                            f"[herdr-bridge:{self.session.alias}] followup check error: {exc}",
                            file=sys.stderr,
                            flush=True,
                        )
                    finally:
                        with self._state_lock:
                            self._last_followup_mono = time.monotonic()

            wait_for = min(self.poll_sec, max(0.5, self.heartbeat_sec - (time.monotonic() - last_hb)))
            if self._is_followup_watch_active():
                with self._state_lock:
                    rem_followup = self.followup_poll_sec - (time.monotonic() - self._last_followup_mono)
                wait_for = min(wait_for, max(0.05, rem_followup))
            self._wake_event.wait(wait_for)
            self._wake_event.clear()

    def start(self) -> None:
        self._worker_thread = threading.Thread(
            target=self._run_loop,
            name=f"herdr-worker-{self.session.alias}",
            daemon=True,
        )
        self._worker_thread.start()

    def stop(self, *, unregister: bool = True) -> None:
        self._stop_event.set()
        self._wake_event.set()
        self._hb_wake_event.set()
        with self._coalesce_cond:
            self._coalesce_cond.notify_all()
        if unregister:
            with self._state_lock:
                pid = self.peer_id
                self.peer_id = ""
            if pid:
                self.hub.unregister(pid)

    def join(self, timeout: float | None = None) -> None:
        if self._worker_thread is not None:
            self._worker_thread.join(timeout=timeout)


class HerdrBridgeDaemon:
    """Runs independent per-session workers plus shared lightweight `hc ls` activity sync."""

    def __init__(
        self,
        sessions: list[SessionConfig],
        *,
        broker_url: str,
        broker_auth: str = "",
        hc_bin: str = "hc",
        agy_bin: str = "agy",
        timeout_sec: float = DEFAULT_TIMEOUT_SEC,
        state_dir: str | Path = DEFAULT_STATE_DIR,
        attachments_dir: str | Path = DEFAULT_ATTACHMENTS_DIR,
        heartbeat_sec: float = DEFAULT_HEARTBEAT_SEC,
        poll_sec: float = DEFAULT_POLL_SEC,
        status_sync_sec: float = DEFAULT_STATUS_SYNC_SEC,
        followup_poll_sec: float = DEFAULT_FOLLOWUP_POLL_SEC,
        followup_window_sec: float | None = None,
        host_name: str = "",
        host_summary: str = "",
        busy_policy: str = "queue",
        coalesce_sec: float | None = None,
        queue_ack: bool | None = None,
        transcript_tracker: Any | None = None,
    ) -> None:
        self.sessions = list(sessions)
        self.hub = HubClient(broker_url, broker_auth)
        self.hc = HcRunner(hc_bin)
        self.agy = AgyRunner(agy_bin)
        self.state_store = StateStore(state_dir)
        self.heartbeat_sec = heartbeat_sec
        self.status_sync_sec = status_sync_sec
        self.host_name = host_name.strip()
        self.host_summary = host_summary.strip() or (
            f"Herdr 세션 호스트 ({len(sessions)}개 세션)" if self.host_name else ""
        )
        self.host_id: str = ""
        self._stop_event = threading.Event()
        self._restart_for_update = False
        self._hb_wake_event = threading.Event()
        self._update_lock = threading.Lock()
        self.workers: list[HerdrSessionWorker] = [
            HerdrSessionWorker(
                sess,
                hub=self.hub,
                hc=self.hc,
                agy=self.agy,
                state_store=self.state_store,
                attachments_dir=Path(attachments_dir),
                timeout_sec=timeout_sec,
                heartbeat_sec=heartbeat_sec,
                poll_sec=poll_sec,
                followup_poll_sec=followup_poll_sec,
                followup_window_sec=followup_window_sec,
                busy_policy=busy_policy,
                coalesce_sec=coalesce_sec,
                queue_ack=queue_ack,
            )
            for sess in sessions
        ]
        for worker in self.workers:
            worker.daemon = self

    def _host_agents_payload(self) -> list[dict[str, str]]:
        return [{"id": s.terminal, "name": s.alias} for s in self.sessions]

    def ensure_host_registered(self) -> str:
        """Register or reclaim the parent `openbot-host` server group when `host_name` is set."""
        if not self.host_name:
            return ""
        state_key = f"__host__:{self.host_name}"
        agents = self._host_agents_payload()
        saved = self.state_store.get_peer_id(state_key)
        if saved:
            try:
                hb = self.hub.heartbeat(saved, {"agents": agents, "bridge_mode": "cloud"})
                if hb.get("ok") and not hb.get("reregister"):
                    self.host_id = saved
                    for w in self.workers:
                        w.host_id = saved
                    return saved
            except Exception:
                pass

        payload: dict[str, Any] = {
            "logical_name": self.host_name,
            "kind": "openbot-host",
            "pid": os.getpid(),
            "cwd": str(self.state_store.state_dir),
            "summary": self.host_summary,
            "agents": agents,
            "bridge_mode": "cloud",
        }
        try:
            res = self.hub.register(payload)
            hid = str(res.get("id") or "").strip()
        except urllib.error.HTTPError as exc:
            if exc.code != 409:
                raise
            hid = ""
            want = self.host_name.lower()
            for p in self.hub.list_peers():
                if (
                    str(p.get("alias") or "").strip().lower() == want
                    and str(p.get("kind") or "").strip().lower() == "openbot-host"
                    and str(p.get("id") or "").strip()
                ):
                    cand = str(p["id"]).strip()
                    hb = self.hub.heartbeat(cand, {"agents": agents, "bridge_mode": "cloud"})
                    if hb.get("ok") and not hb.get("reregister"):
                        hid = cand
                        break
            if not hid:
                raise
        if not hid:
            raise RuntimeError(f"host register returned no id for {self.host_name}")
        self.host_id = hid
        self.state_store.set_peer_id(state_key, hid, "host")
        for w in self.workers:
            w.host_id = hid
        print(f"[herdr-bridge] host online name={self.host_name} id={hid} ({len(agents)} sessions)", flush=True)
        return hid

    def _update_report_peer_id(self, fallback_peer_id: str = "") -> str:
        if self.host_id:
            return self.host_id
        if fallback_peer_id:
            return fallback_peer_id
        for worker in self.workers:
            if worker.peer_id:
                return worker.peer_id
        return ""

    def _report_update_status(self, status: str, detail: str = "", *, peer_id: str = "") -> None:
        target_id = self._update_report_peer_id(peer_id)
        if not target_id:
            return
        extra: dict[str, Any] = {"update_status": status}
        if detail:
            extra["update_detail"] = detail[:240]
        try:
            self.hub.heartbeat(target_id, extra)
        except Exception as exc:
            print(f"[herdr-bridge] update status report failed: {exc}", file=sys.stderr, flush=True)

    def handle_remote_update_request(self, *, peer_id: str = "") -> None:
        """Run one coordinated hub-requested self-update across all worker threads."""
        if not self._update_lock.acquire(blocking=False):
            return
        try:
            report_peer_id = self._update_report_peer_id(peer_id)
            self._report_update_status("updating", peer_id=report_peer_id)
            try:
                upd = self_update_from_hub(self.hub.broker_url, self.hub.broker_auth, force=False, sync_skill=True)
            except Exception as exc:
                detail = str(exc) or exc.__class__.__name__
                self._report_update_status("failed", detail, peer_id=report_peer_id)
                print(f"[herdr-bridge] requested update failed: {detail}", file=sys.stderr, flush=True)
                return
            reasons = _update_skip_reasons(upd, BRIDGE_ADAPTER)
            if "git_checkout" in reasons:
                self._report_update_status("failed", "git_checkout", peer_id=report_peer_id)
                print("[herdr-bridge] requested update skipped: git checkout", file=sys.stderr, flush=True)
                return
            script_updated = bool(upd.get("script_updated"))
            if script_updated or "up_to_date" in reasons:
                self._report_update_status("updated", "" if script_updated else "already_up_to_date", peer_id=report_peer_id)
                if script_updated:
                    self._restart_for_update = True
                    self._hb_wake_event.set()
                    self._stop_event.set()
                return
            self._report_update_status("failed", "update_not_applied", peer_id=report_peer_id)
        finally:
            self._update_lock.release()

    def heartbeat_host_once(self) -> None:
        if not self.host_name:
            return
        if not self.host_id:
            self.ensure_host_registered()
            return
        try:
            hb = self.hub.heartbeat(self.host_id, {"agents": self._host_agents_payload(), "bridge_mode": "cloud"})
            if hb.get("reregister"):
                self.host_id = ""
                self.ensure_host_registered()
            elif hb.get("update_requested"):
                self.handle_remote_update_request(peer_id=self.host_id)
        except urllib.error.HTTPError as exc:
            if exc.code == 404:
                self.host_id = ""
                self.ensure_host_registered()
            else:
                raise

    def sync_all_statuses_once(self) -> None:
        try:
            terminals = self.hc.list_terminals()
        except Exception as exc:
            print(f"[herdr-bridge] hc ls sync error: {exc}", file=sys.stderr, flush=True)
            terminals = []
        for worker in self.workers:
            worker.sync_terminal_status(terminals)

    def stop(self) -> None:
        self._stop_event.set()
        self._hb_wake_event.set()
        for worker in self.workers:
            worker.stop(unregister=not bool(self.host_id))
        if self.host_id:
            self.hub.unregister(self.host_id)
            self.host_id = ""

    def run_forever(self) -> int:
        def _handle_sig(_signum: int, _frame: Any) -> None:
            self._stop_event.set()
            self._hb_wake_event.set()

        for sig in (signal.SIGINT, signal.SIGTERM):
            try:
                signal.signal(sig, _handle_sig)
            except Exception:
                pass

        if self.host_name:
            backoff_idx = 0
            while not self._stop_event.is_set():
                try:
                    self.ensure_host_registered()
                    break
                except Exception as exc:
                    delay = BACKOFF_SECONDS[min(backoff_idx, len(BACKOFF_SECONDS) - 1)]
                    backoff_idx += 1
                    print(f"[herdr-bridge] host register failed ({exc}); retrying in {delay}s", file=sys.stderr, flush=True)
                    self._stop_event.wait(delay)

        if self._stop_event.is_set():
            return 0

        for worker in self.workers:
            worker.start()

        last_host_hb = time.monotonic()
        try:
            while not self._stop_event.is_set():
                host_heartbeat_forced = self._hb_wake_event.is_set()
                if host_heartbeat_forced:
                    self._hb_wake_event.clear()
                if self.host_name and (host_heartbeat_forced or time.monotonic() - last_host_hb >= self.heartbeat_sec):
                    try:
                        self.heartbeat_host_once()
                        last_host_hb = time.monotonic()
                    except Exception as exc:
                        print(f"[herdr-bridge] host heartbeat error: {exc}", file=sys.stderr, flush=True)
                self.sync_all_statuses_once()
                if all(w.revoked for w in self.workers) and self.workers:
                    break
                self._hb_wake_event.wait(self.status_sync_sec)
        finally:
            self.stop()
            for worker in self.workers:
                worker.join(timeout=3.0)
        return 0


def build_parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(
        description="Zero-dependency daemon connecting live Herdr (hc) coding-agent terminals to peers-bridge"
    )
    p.add_argument("--env-file", default=os.environ.get("PEERS_ENV_FILE", ""), help="Optional .env file path")
    p.add_argument("--broker-url", default="", help="Broker URL (or CLAUDE_PEERS_BROKER_URL)")
    p.add_argument("--broker-auth", default="", help="Broker auth token (or CLAUDE_PEERS_BROKER_AUTH / CLAUDE_PEERS_HUB_TOKEN)")
    p.add_argument("--self-update", action="store_true", help="Update herdr_bridge.py and installed SKILL.md from the hub and exit")
    p.add_argument("--force", action="store_true", help="With --self-update: overwrite even if up-to-date or inside a git checkout")
    p.add_argument("--no-skill", action="store_true", help="With --self-update: skip syncing SKILL.md")
    p.add_argument("--config", default="", help="JSON config file (array or {\"host_name\": ..., \"sessions\": [...]})")
    p.add_argument("--host-name", default="", help="Optional parent openbot-host group name (e.g. Herdr-Mac)")
    p.add_argument("--host-summary", default="", help="Optional parent host summary")
    p.add_argument("--busy-policy", default="queue", choices=("queue", "reject"), help="Behavior when main coding-agent terminal is busy (default: queue)")
    p.add_argument("--coalesce-sec", type=float, default=None, help="Follow-up coalesce window in seconds (or PEERS_HERDR_COALESCE_SEC, default: 1.2)")
    p.add_argument("--queue-ack", action="store_true", default=None, help="Send queued ack chat bubbles (or PEERS_HERDR_QUEUE_ACK=1, default: off)")
    p.add_argument("--hc-bin", default="hc", help="Path to hc binary (default: hc)")
    p.add_argument("--agy-bin", default="agy", help="Path to agy binary (default: agy)")
    p.add_argument("--timeout-sec", type=float, default=DEFAULT_TIMEOUT_SEC, help="Per-turn timeout in seconds (default: 300)")
    p.add_argument("--state-dir", default=str(DEFAULT_STATE_DIR), help="Persistent state directory")
    p.add_argument("--attachments-dir", default=str(DEFAULT_ATTACHMENTS_DIR), help="Directory for downloaded attachments")
    p.add_argument("--heartbeat-sec", type=float, default=DEFAULT_HEARTBEAT_SEC, help="Heartbeat interval in seconds")
    p.add_argument("--poll-sec", type=float, default=DEFAULT_POLL_SEC, help="Safety poll interval in seconds")
    p.add_argument("--status-sync-sec", type=float, default=DEFAULT_STATUS_SYNC_SEC, help="hc ls status sync interval in seconds")
    p.add_argument("--followup-poll-sec", type=float, default=DEFAULT_FOLLOWUP_POLL_SEC, help="Proactive follow-up poll interval in seconds (default: 8)")
    p.add_argument("--followup-window-sec", type=float, default=None, help="Follow-up watch window in seconds (or HERDR_FOLLOWUP_WINDOW_SEC, default: 3600)")
    return p


def main(argv: list[str] | None = None) -> int:
    args = build_parser().parse_args(argv)
    load_env_file(args.env_file or None)
    broker_url = (args.broker_url or os.environ.get("CLAUDE_PEERS_BROKER_URL") or DEFAULT_BROKER_URL).strip()
    broker_auth = (
        args.broker_auth
        or os.environ.get("CLAUDE_PEERS_BROKER_AUTH")
        or os.environ.get("CLAUDE_PEERS_HUB_TOKEN")
        or ""
    ).strip()

    if args.self_update:
        res = self_update_from_hub(broker_url, broker_auth, force=args.force, sync_skill=not args.no_skill)
        print(json.dumps(res, ensure_ascii=False, indent=2))
        return 0
    if not args.config:
        print("Error: --config is required (unless using --self-update)", file=sys.stderr)
        return 2

    cfg_host_name, cfg_host_summary, sessions = load_herdr_config(args.config)
    if not sessions:
        print("Error: config contains no sessions", file=sys.stderr)
        return 2

    daemon = HerdrBridgeDaemon(
        sessions,
        broker_url=broker_url,
        broker_auth=broker_auth,
        hc_bin=args.hc_bin,
        agy_bin=args.agy_bin,
        timeout_sec=args.timeout_sec,
        state_dir=args.state_dir,
        attachments_dir=args.attachments_dir,
        heartbeat_sec=args.heartbeat_sec,
        poll_sec=args.poll_sec,
        status_sync_sec=args.status_sync_sec,
        followup_poll_sec=args.followup_poll_sec,
        followup_window_sec=args.followup_window_sec,
        host_name=(args.host_name or cfg_host_name).strip(),
        host_summary=(args.host_summary or cfg_host_summary).strip(),
        busy_policy=args.busy_policy,
        coalesce_sec=args.coalesce_sec,
        queue_ack=args.queue_ack,
    )
    exit_code = daemon.run_forever()
    if getattr(daemon, "_restart_for_update", False) is True:
        os.execv(sys.executable, [sys.executable, *sys.argv])
    return exit_code


if __name__ == "__main__":
    raise SystemExit(main())
