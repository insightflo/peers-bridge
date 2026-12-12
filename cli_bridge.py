#!/usr/bin/env python3
"""Clean-room peers-bridge CLI bot agent daemon.

This file intentionally uses only the Python 3 standard library.  It adapts
local coding CLIs to a peers-bridge hub as autonomous bots, either as one
quick-start bot or as a host serving several configured child bots.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import queue
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any, Callable, Iterable

BRIDGE_VERSION = "0.8.19"
BRIDGE_ADAPTER = "cli_bridge.py"
USER_AGENT = "peers-cli-bridge/1.0"
CLI_DETECT_ORDER = ("claude", "codex", "agy", "pi", "gemini", "opencode")
BACKOFF_SECONDS = (0.5, 1.0, 2.0, 4.0, 8.0, 15.0)
RESET_COMMANDS = {"!초기화", "!reset", "/new"}
INTERRUPT_COMMANDS = {"!중단", "!stop", "/stop"}
MAX_ATTACHMENT_NAME = 120
MAX_CLI_BOT_CWD_LENGTH = 512
_CLI_BOT_CWD_FORBIDDEN_RE = re.compile(r"""[\x00-\x1f\x7f;&|`$<>(){}\[\]*?'"!\\]""")
_CLI_VERSION_CACHE: dict[tuple[str, str], str] = {}
_CLI_VERSION_CACHE_LOCK = threading.Lock()


@dataclass
class CliInvocation:
    argv: list[str]
    cwd: str
    env: dict[str, str] = field(default_factory=dict)
    stdin_text: str | None = None
    stdin_devnull: bool = True


@dataclass
class CliResult:
    text: str
    session_id: str | None = None
    is_error: bool = False
    raw: Any = None


def normalize_broker_auth(value: str | None) -> str:
    """Return a canonical Authorization value, or an empty string for no-auth hubs."""
    trimmed = (value or "").strip()
    if not trimmed:
        return ""
    if trimmed.lower().startswith("bearer "):
        token = trimmed[7:].strip()
        return f"Bearer {token}" if token else ""
    return f"Bearer {trimmed}"


def discover_env_file(
    explicit: str | None,
    *,
    environ: dict[str, str] | None = None,
    home: Path | None = None,
) -> Path | None:
    """Discover hub.env using the stable filesystem locations before env fallbacks."""
    env = os.environ if environ is None else environ
    root = Path.home() if home is None else home
    if explicit:
        return Path(explicit).expanduser()
    for candidate in (
        root / ".peers-bridge" / "hub.env",
        root / ".config" / "peers-bridge" / "hub.env",
    ):
        if candidate.exists():
            return candidate
    for key in ("PEERS_ENV_FILE", "PEERS_BRIDGE_ENV_FILE"):
        value = str(env.get(key) or "").strip()
        if value:
            return Path(value).expanduser()
    return None


def load_env_file(path: str | Path | None) -> dict[str, str]:
    if not path:
        return {}
    env_path = Path(path).expanduser()
    if not env_path.exists():
        return {}
    values: dict[str, str] = {}
    for raw_line in env_path.read_text(encoding="utf-8", errors="replace").splitlines():
        line = raw_line.strip()
        if not line or line.startswith("#"):
            continue
        if line.startswith("export "):
            line = line[7:].lstrip()
        if "=" not in line:
            continue
        key, value = line.split("=", 1)
        key = key.strip()
        if not key:
            continue
        value = value.strip()
        if len(value) >= 2 and value[0] == value[-1] and value[0] in {"'", '"'}:
            value = value[1:-1]
        values[key] = value
    return values


def detect_cli(cli: str) -> str:
    requested = (cli or "auto").strip().lower()
    if requested != "auto":
        if requested not in CLI_DETECT_ORDER:
            raise ValueError(f"unsupported CLI: {requested}")
        return requested
    for name in CLI_DETECT_ORDER:
        if shutil.which(name):
            return name
    raise RuntimeError("no supported coding CLI found (claude, codex, agy, pi, gemini, opencode)")


def build_cli_invocation(
    cli: str,
    prompt: str,
    *,
    cwd: str,
    persona: str = "",
    model: str = "",
    session_id: str | None = None,
    auto_approve: bool = False,
    output_path: str | Path | None = None,
    session_file: str | Path | None = None,
) -> CliInvocation:
    """Build a safe argv invocation for one supported CLI (never a shell string)."""
    kind = cli.strip().lower()
    env: dict[str, str] = {}
    stdin_text: str | None = None
    stdin_devnull = True

    if kind == "claude":
        argv = ["claude", "-p", "--output-format", "json"]
        if persona:
            argv += ["--append-system-prompt", persona]
        if model:
            argv += ["--model", model]
        if auto_approve:
            argv += ["--permission-mode", "bypassPermissions"]
        if session_id:
            argv += ["--resume", session_id]
        argv += ["--", prompt]
    elif kind == "codex":
        out = str(output_path or (Path(tempfile.gettempdir()) / "peers-codex-last.txt"))
        argv = ["codex", "exec"]
        if session_id:
            argv += ["resume", session_id]
        argv += ["--json", "--skip-git-repo-check"]
        if not session_id:
            argv += ["-C", cwd]
        argv += ["-o", out]
        if model:
            argv += ["--model", model]
        if auto_approve:
            argv += ["--dangerously-bypass-approvals-and-sandbox"]
        argv += ["-"]
        stdin_text = prompt
        stdin_devnull = False
    elif kind == "agy":
        argv = ["agy", "--output-format", "json", "--disable-slash-commands"]
        if model:
            argv += ["--model", model]
        if session_id:
            argv += ["--resume", session_id]
        if auto_approve:
            argv += ["--dangerously-skip-permissions"]
        argv += ["-p", prompt]
    elif kind == "pi":
        if session_file is None:
            raise ValueError("pi requires a real per-room session file")
        argv = ["pi", "--mode", "json"]
        argv += ["-p", "--session", str(session_file)]
        if persona:
            argv += ["--append-system-prompt", persona]
        if model:
            argv += ["--model", model]
        argv += ["--", prompt]
    elif kind == "gemini":
        argv = ["gemini", "--output-format", "json"]
        if model:
            argv += ["--model", model]
        if session_id:
            argv += ["--resume", session_id]
        if auto_approve:
            argv += ["--yolo"]
        argv += ["-p", prompt]
        env["GEMINI_CLI_TRUST_WORKSPACE"] = "true"
    elif kind == "opencode":
        argv = ["opencode", "run", "--format", "json"]
        if model:
            argv += ["--model", model]
        if session_id:
            argv += ["--session", session_id]
        if auto_approve:
            argv += ["--dangerously-skip-permissions"]
        argv += ["--", prompt]
    else:
        raise ValueError(f"unsupported CLI: {cli}")

    return CliInvocation(argv=argv, cwd=cwd, env=env, stdin_text=stdin_text, stdin_devnull=stdin_devnull)


def _json_values(stdout: str) -> list[Any]:
    text = (stdout or "").strip()
    if not text:
        return []
    try:
        return [json.loads(text)]
    except Exception:
        pass
    values: list[Any] = []
    for line in text.splitlines():
        stripped = line.strip()
        if not stripped or not stripped.startswith(("{", "[")):
            continue
        try:
            values.append(json.loads(stripped))
        except Exception:
            continue
    return values


def _content_text(content: Any) -> str:
    if isinstance(content, str):
        return content
    if isinstance(content, list):
        parts: list[str] = []
        for item in content:
            if isinstance(item, str):
                parts.append(item)
            elif isinstance(item, dict):
                if isinstance(item.get("text"), str):
                    parts.append(str(item["text"]))
                elif item.get("type") == "text" and isinstance(item.get("content"), str):
                    parts.append(str(item["content"]))
        return "".join(parts)
    if isinstance(content, dict):
        if isinstance(content.get("text"), str):
            return str(content["text"])
        if isinstance(content.get("content"), str):
            return str(content["content"])
    return ""


def _friendly_cli_error(text: str) -> str:
    cleaned = (text or "").strip()
    lower = cleaned.lower()
    if "401" in lower or "unauthorized" in lower or "login" in lower or "not logged in" in lower:
        if "login" not in lower:
            cleaned = f"{cleaned}\n로그인이 필요합니다. 해당 CLI에서 먼저 로그인해 주세요.".strip()
    return cleaned or "CLI 실행에 실패했습니다."


def parse_cli_output(cli: str, stdout: str, *, output_file_text: str = "") -> CliResult:
    """Parse the documented JSON/NDJSON output shape of each supported CLI."""
    kind = cli.strip().lower()
    values = _json_values(stdout)

    if kind == "claude":
        obj = next((v for v in reversed(values) if isinstance(v, dict)), {})
        text = str(obj.get("result") or obj.get("response") or "").strip()
        is_error = bool(obj.get("is_error"))
        session_id = str(obj.get("session_id") or "").strip() or None
        if is_error:
            session_id = None
            text = _friendly_cli_error(text)
        return CliResult(text=text, session_id=session_id, is_error=is_error, raw=obj)

    if kind == "codex":
        thread_id: str | None = None
        fallback_messages: list[str] = []
        for value in values:
            if not isinstance(value, dict):
                continue
            typ = str(value.get("type") or "")
            if typ == "thread.started":
                cand = value.get("thread_id") or value.get("threadId") or value.get("id")
                if cand:
                    thread_id = str(cand)
            if typ == "agent_message" and isinstance(value.get("message"), str):
                fallback_messages.append(str(value["message"]))
            item = value.get("item")
            if isinstance(item, dict) and str(item.get("type") or "") == "agent_message":
                msg = item.get("message") or item.get("text")
                if isinstance(msg, str):
                    fallback_messages.append(msg)
        text = output_file_text.strip()
        if not text and fallback_messages:
            text = fallback_messages[-1].strip()
        return CliResult(text=text, session_id=thread_id, is_error=False, raw=values)

    if kind == "agy":
        obj = next((v for v in reversed(values) if isinstance(v, dict)), {})
        text = str(obj.get("response") or obj.get("result") or obj.get("text") or "").strip()
        status = str(obj.get("status") or "").strip().lower()
        is_error = status in {"error", "failed", "failure"} or bool(obj.get("is_error"))
        session_id = str(obj.get("conversation_id") or obj.get("session_id") or "").strip() or None
        if is_error:
            session_id = None
            text = _friendly_cli_error(text or status)
        return CliResult(text=text, session_id=session_id, is_error=is_error, raw=obj)

    if kind == "pi":
        latest = ""
        for value in values:
            if not isinstance(value, dict):
                continue
            if str(value.get("type") or "") not in {"turn_end", "message_end"}:
                continue
            message = value.get("message")
            if not isinstance(message, dict) or message.get("role") != "assistant":
                continue
            text = _content_text(message.get("content")).strip()
            if text:
                latest = text
        return CliResult(text=latest, session_id=None, is_error=False, raw=values)

    if kind == "gemini":
        obj = next((v for v in reversed(values) if isinstance(v, dict)), {})
        text = str(obj.get("response") or obj.get("result") or obj.get("text") or "").strip()
        session_id = str(obj.get("session_id") or obj.get("sessionId") or "").strip() or None
        is_error = bool(obj.get("is_error")) or str(obj.get("status") or "").lower() == "error"
        if is_error:
            session_id = None
            text = _friendly_cli_error(text)
        return CliResult(text=text, session_id=session_id, is_error=is_error, raw=obj)

    if kind == "opencode":
        session_id: str | None = None
        parts: list[str] = []
        for value in values:
            if not isinstance(value, dict):
                continue
            sid = value.get("sessionID") or value.get("session_id")
            if sid and not session_id:
                session_id = str(sid)
            if str(value.get("type") or "") == "message_part":
                part = value.get("part")
                if isinstance(part, dict) and part.get("type") == "text" and isinstance(part.get("text"), str):
                    parts.append(str(part["text"]))
        return CliResult(text="".join(parts).strip(), session_id=session_id, is_error=False, raw=values)

    raise ValueError(f"unsupported CLI: {cli}")


def is_reset_command(text: str | None) -> bool:
    return (text or "").strip().lower() in RESET_COMMANDS


def is_interrupt_command(text: str | None) -> bool:
    return (text or "").strip().lower() in INTERRUPT_COMMANDS


def slugify(value: str, fallback: str = "bot") -> str:
    slug = re.sub(r"[^a-z0-9]+", "-", (value or "").strip().lower()).strip("-")
    return slug or fallback


def sanitize_attachment_name(raw: str | None) -> str:
    name = (raw or "").replace("\\", "/").split("/")[-1]
    cleaned = []
    for ch in name:
        if ch.isalnum() or ch in {".", "-", "_", "(", ")", "[", "]", " ", "+"} or ord(ch) >= 128:
            cleaned.append(ch)
        else:
            cleaned.append("_")
    result = "".join(cleaned).strip().strip(".")
    if not result or result in {".", ".."}:
        result = "attachment"
    if len(result) > MAX_ATTACHMENT_NAME:
        stem, ext = os.path.splitext(result)
        keep = max(1, MAX_ATTACHMENT_NAME - len(ext))
        result = stem[:keep] + ext
    return result


def coalesce_messages(messages: Iterable[dict[str, Any]]) -> list[dict[str, Any]]:
    """Coalesce same-sender/same-room pending messages while preserving first-seen order."""
    grouped: dict[tuple[str, str], dict[str, Any]] = {}
    order: list[tuple[tuple[str, str] | None, dict[str, Any]]] = []
    for original in messages:
        if not isinstance(original, dict):
            continue
        msg = dict(original)
        ids = msg.get("ids")
        if not isinstance(ids, list):
            ids = [msg.get("id")] if isinstance(msg.get("id"), int) else []
        msg["ids"] = ids
        text = str(msg.get("text") or "")
        if is_reset_command(text) or is_interrupt_command(text):
            order.append((None, msg))
            continue
        key = (str(msg.get("room_id") or ""), str(msg.get("from_id") or ""))
        existing = grouped.get(key)
        if existing is None:
            grouped[key] = msg
            order.append((key, msg))
            continue
        left = str(existing.get("text") or "").strip()
        right = str(msg.get("text") or "").strip()
        existing["text"] = "\n\n".join(part for part in (left, right) if part)
        existing["ids"] = list(existing.get("ids") or []) + list(msg.get("ids") or [])
        existing["attachments"] = list(existing.get("attachments") or []) + list(msg.get("attachments") or [])
        existing["id"] = msg.get("id", existing.get("id"))
    return [item for _, item in order]


class StateStore:
    """Small atomic JSON store for peer ids and per-room CLI sessions."""

    def __init__(self, state_dir: str | Path):
        self.state_dir = Path(state_dir).expanduser()
        self.state_dir.mkdir(parents=True, exist_ok=True)
        self.path = self.state_dir / "state.json"
        self._lock = threading.RLock()
        self._data = self._load()

    def _load(self) -> dict[str, Any]:
        if not self.path.exists():
            return {"sessions": {}, "peer_ids": {}}
        try:
            data = json.loads(self.path.read_text(encoding="utf-8"))
            if not isinstance(data, dict):
                raise ValueError("state is not an object")
            if not isinstance(data.get("sessions"), dict):
                data["sessions"] = {}
            if not isinstance(data.get("peer_ids"), dict):
                data["peer_ids"] = {}
            return data
        except Exception:
            return {"sessions": {}, "peer_ids": {}}

    def _save(self) -> None:
        tmp = self.path.with_name(f".{self.path.name}.{os.getpid()}.tmp")
        tmp.write_text(json.dumps(self._data, ensure_ascii=False, indent=2, sort_keys=True) + "\n", encoding="utf-8")
        os.replace(tmp, self.path)

    def get_session(self, agent_key: str, room_id: str) -> dict[str, Any]:
        with self._lock:
            value = self._data.get("sessions", {}).get(agent_key, {}).get(room_id, {})
            return dict(value) if isinstance(value, dict) else {}

    def set_session(self, agent_key: str, room_id: str, session: dict[str, Any]) -> None:
        with self._lock:
            rooms = self._data.setdefault("sessions", {}).setdefault(agent_key, {})
            rooms[room_id] = dict(session)
            self._save()

    def reset_session(self, agent_key: str, room_id: str) -> None:
        with self._lock:
            rooms = self._data.setdefault("sessions", {}).setdefault(agent_key, {})
            rooms.pop(room_id, None)
            self._save()

    def set_peer_id(self, key: str, peer_id: str, agent_id: str | None = None) -> None:
        del agent_id  # Kept for compatibility with other bridge state-store call shapes.
        with self._lock:
            self._data.setdefault("peer_ids", {})[key] = peer_id
            self._save()

    def get_peer_id(self, key: str) -> str:
        with self._lock:
            value = self._data.get("peer_ids", {}).get(key, "")
            return str(value or "")


class HubClient:
    def __init__(self, broker_url: str, broker_auth: str | None = ""):
        self.broker_url = (broker_url or "").rstrip("/")
        self.broker_auth = normalize_broker_auth(broker_auth)

    def headers(self, *, json_body: bool = False, accept: str | None = None) -> dict[str, str]:
        headers = {"User-Agent": USER_AGENT}
        if self.broker_auth:
            headers["Authorization"] = self.broker_auth
        if json_body:
            headers["Content-Type"] = "application/json"
        if accept:
            headers["Accept"] = accept
        return headers

    def _url(self, path: str) -> str:
        if not self.broker_url:
            raise ValueError("broker URL is not configured")
        return f"{self.broker_url}{path}"

    def request_bytes(
        self,
        method: str,
        path: str,
        body: dict[str, Any] | None = None,
        *,
        timeout: float = 15.0,
        accept: str | None = None,
    ) -> bytes:
        data = None if body is None else json.dumps(body, ensure_ascii=False).encode("utf-8")
        req = urllib.request.Request(
            self._url(path),
            data=data,
            headers=self.headers(json_body=body is not None, accept=accept),
            method=method,
        )
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            return resp.read()

    def request(
        self,
        method: str,
        path: str,
        body: dict[str, Any] | None = None,
        *,
        timeout: float = 15.0,
    ) -> dict[str, Any]:
        raw = self.request_bytes(method, path, body, timeout=timeout)
        if not raw.strip():
            return {}
        try:
            value = json.loads(raw.decode("utf-8"))
        except Exception:
            return {}
        return value if isinstance(value, dict) else {"value": value}

    def post_json(self, path: str, body: dict[str, Any], *, timeout: float = 15.0) -> dict[str, Any]:
        return self.request("POST", path, body, timeout=timeout)

    def open_sse(self, peer_id: str, *, timeout: float = 65.0):
        query = urllib.parse.urlencode({"id": peer_id})
        req = urllib.request.Request(
            self._url(f"/events?{query}"),
            headers=self.headers(accept="text/event-stream"),
            method="GET",
        )
        return urllib.request.urlopen(req, timeout=timeout)

    def download_attachment(self, attachment_id: str, *, timeout: float = 30.0) -> bytes:
        quoted = urllib.parse.quote(attachment_id, safe="")
        req = urllib.request.Request(self._url(f"/attachments/{quoted}"), headers=self.headers(), method="GET")
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            return resp.read()


def _file_sha256(path: Path) -> str:
    try:
        h = hashlib.sha256()
        with path.open("rb") as fh:
            for chunk in iter(lambda: fh.read(1024 * 1024), b""):
                h.update(chunk)
        return h.hexdigest()
    except OSError:
        return ""


def _self_sha256() -> str:
    try:
        return _file_sha256(Path(__file__).resolve())
    except Exception:
        return ""


def client_meta() -> dict[str, str]:
    return {
        "client_version": BRIDGE_VERSION,
        "client_adapter": BRIDGE_ADAPTER,
        "client_sha256": _self_sha256(),
    }


def _is_git_checkout(path: Path) -> bool:
    try:
        resolved = path.expanduser().resolve()
    except Exception:
        resolved = path.expanduser()
    for parent in (resolved, *resolved.parents):
        if (parent / ".git").exists():
            return True
    return False


def _atomic_write_verified(path: Path, raw: bytes, *, expected_sha256: str = "", verify_python: bool = False) -> None:
    if expected_sha256 and hashlib.sha256(raw).hexdigest().lower() != expected_sha256.lower():
        raise RuntimeError("sha256_mismatch")
    if verify_python:
        try:
            source = raw.decode("utf-8")
            compile(source, str(path), "exec")
        except Exception as exc:
            raise RuntimeError(f"python_syntax_verification_failed: {exc}") from exc
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_name(f".{path.name}.{os.getpid()}.tmp")
    tmp.write_bytes(raw)
    if path.exists():
        try:
            shutil.copymode(path, tmp)
        except OSError:
            pass
    os.replace(tmp, path)


def _discover_skill_targets(skill_paths: list[Path] | None = None) -> list[Path]:
    if skill_paths is not None:
        return skill_paths
    home = Path.home()
    return [
        home / ".peers-bridge" / "SKILL.md",
        home / ".agents" / "skills" / "peers" / "SKILL.md",
    ]


def self_update_from_hub(
    broker_url: str,
    broker_auth: str | None,
    *,
    force: bool = False,
    sync_skill: bool = True,
    target_path: Path | None = None,
    skill_paths: list[Path] | None = None,
) -> dict[str, Any]:
    """Download this adapter (and optionally the peers skill) after SHA+syntax verification."""
    client = HubClient(broker_url, broker_auth)

    def _request_manifest(path: str) -> dict[str, Any]:
        raw = client.request_bytes("GET", path, None, timeout=15.0)
        value = json.loads(raw.decode("utf-8"))
        if not isinstance(value, dict):
            raise ValueError(f"bundle manifest at {path} is not a JSON object")
        return value

    manifest: dict[str, Any] | None = None
    manifest_error: Exception | None = None
    for path in ("/bundle/manifest", "/api/bundle/manifest"):
        try:
            manifest = _request_manifest(path)
            break
        except urllib.error.HTTPError as exc:
            if exc.code != 404:
                raise
            manifest_error = exc
        except ValueError as exc:
            manifest_error = exc
    if manifest is None:
        raise ValueError("bundle manifest unavailable from direct and API routes") from manifest_error
    files = manifest.get("files") if isinstance(manifest.get("files"), dict) else {}
    result: dict[str, Any] = {
        "ok": True,
        "current_version": BRIDGE_VERSION,
        "hub_version": str(manifest.get("version") or ""),
        "script_updated": False,
        "updated": [],
        "skipped": [],
    }

    def fetch(name: str) -> bytes:
        quoted = urllib.parse.quote(name, safe="")
        direct_path = f"/bundle/{quoted}"
        fallback_path = f"/api/bundle/{quoted}"
        try:
            raw = client.request_bytes("GET", direct_path, None, timeout=20.0)
        except urllib.error.HTTPError as exc:
            if exc.code != 404:
                raise
            return client.request_bytes("GET", fallback_path, None, timeout=20.0)
        if raw.strip() == b"claude-peers broker":
            return client.request_bytes("GET", fallback_path, None, timeout=20.0)
        return raw

    script_target = (target_path or Path(__file__)).expanduser().resolve()
    entry = files.get(BRIDGE_ADAPTER)
    if isinstance(entry, dict):
        want_sha = str(entry.get("sha256") or "").strip().lower()
        cur_sha = _file_sha256(script_target)
        if not force and _is_git_checkout(script_target):
            result["skipped"].append({"path": str(script_target), "file": BRIDGE_ADAPTER, "reason": "git_checkout"})
        elif want_sha and cur_sha == want_sha and not force:
            result["skipped"].append({"path": str(script_target), "file": BRIDGE_ADAPTER, "reason": "up_to_date"})
        else:
            raw = fetch(BRIDGE_ADAPTER)
            _atomic_write_verified(script_target, raw, expected_sha256=want_sha, verify_python=True)
            result["script_updated"] = True
            result["updated"].append({"path": str(script_target), "file": BRIDGE_ADAPTER, "sha256": want_sha})

    skill_entry = files.get("SKILL.md")
    if sync_skill and isinstance(skill_entry, dict):
        want_sha = str(skill_entry.get("sha256") or "").strip().lower()
        raw_skill: bytes | None = None
        for target in _discover_skill_targets(skill_paths):
            expanded = target.expanduser()
            resolved = expanded.resolve() if expanded.exists() else expanded
            if not force and _is_git_checkout(resolved):
                result["skipped"].append({"path": str(resolved), "file": "SKILL.md", "reason": "git_checkout"})
                continue
            if want_sha and _file_sha256(resolved) == want_sha and not force:
                result["skipped"].append({"path": str(resolved), "file": "SKILL.md", "reason": "up_to_date"})
                continue
            if raw_skill is None:
                raw_skill = fetch("SKILL.md")
            _atomic_write_verified(resolved, raw_skill, expected_sha256=want_sha, verify_python=False)
            result["updated"].append({"path": str(resolved), "file": "SKILL.md", "sha256": want_sha})
    return result


def _update_skip_reasons(update_result: dict[str, Any], file_name: str) -> set[str]:
    reasons: set[str] = set()
    skipped = update_result.get("skipped")
    if not isinstance(skipped, list):
        return reasons
    for item in skipped:
        if not isinstance(item, dict):
            continue
        item_file = str(item.get("file") or "").strip()
        path_name = Path(str(item.get("path") or "")).name
        if item_file == file_name or (not item_file and path_name == file_name):
            reason = str(item.get("reason") or "").strip()
            if reason:
                reasons.add(reason)
    return reasons


def restart_process() -> None:
    print("[cli-bridge] update applied; restarting process", flush=True)
    os.execv(sys.executable, [sys.executable, *sys.argv])


class RemoteUpdater:
    def __init__(
        self,
        hub: HubClient,
        report_peer_id: Callable[[], str],
        restart_callback: Callable[[], None] = restart_process,
    ):
        self.hub = hub
        self.report_peer_id = report_peer_id
        self.restart_callback = restart_callback
        self._lock = threading.Lock()

    def _report(self, status: str, detail: str = "") -> None:
        peer_id = self.report_peer_id()
        if not peer_id:
            return
        body: dict[str, Any] = {
            "id": peer_id,
            "bridge_mode": "cloud",
            **client_meta(),
            "update_status": status,
        }
        if detail:
            body["update_detail"] = detail[:240]
        try:
            self.hub.post_json("/heartbeat", body, timeout=8.0)
        except Exception as exc:
            print(f"[cli-bridge] update status report failed: {exc}", file=sys.stderr, flush=True)

    def request(self) -> None:
        if not self._lock.acquire(blocking=False):
            return
        thread = threading.Thread(target=self._run_locked, name="cli-bridge-update", daemon=True)
        thread.start()

    def _run_locked(self) -> None:
        try:
            self._report("updating")
            try:
                result = self_update_from_hub(self.hub.broker_url, self.hub.broker_auth, force=False, sync_skill=True)
            except Exception as exc:
                detail = str(exc) or exc.__class__.__name__
                self._report("failed", detail)
                print(f"[cli-bridge] requested update failed: {detail}", file=sys.stderr, flush=True)
                return
            reasons = _update_skip_reasons(result, BRIDGE_ADAPTER)
            if "git_checkout" in reasons:
                self._report("failed", "git_checkout")
                return
            if bool(result.get("script_updated")) or "up_to_date" in reasons:
                self._report("updated", "" if result.get("script_updated") else "already_up_to_date")
                if result.get("script_updated"):
                    self.restart_callback()
                return
            self._report("failed", "update_not_applied")
        finally:
            self._lock.release()


def build_agent_persona(alias: str, cli: str, extra_persona: str = "") -> str:
    base = (
        f"You are {alias}, an autonomous AI bot agent connected through peers-bridge. "
        "Respond concisely in the user's language with clean Markdown. "
        "When choices are useful, offer them as [선택지] items. "
        "Inspect downloaded attachments when paths are provided. "
        "You may collaborate with other peers through the peers-bridge MCP/skill when it is available. "
        "If human confirmation or approval is needed, call MCP request_approval or run `peers_client.py approval-request`, or send `[승인요청]` directly to the human operator. "
        f"Your local execution CLI is {cli}."
    )
    extra = (extra_persona or "").strip()
    return f"{base}\n{extra}" if extra else base


def room_key_for_message(msg: dict[str, Any]) -> str:
    room = str(msg.get("room_id") or "").strip()
    if room:
        return room
    sender = str(msg.get("from_id") or "dashboard").strip() or "dashboard"
    return f"direct:{sender}"


def _merge_batch(batch: list[dict[str, Any]]) -> dict[str, Any]:
    if len(batch) == 1:
        return batch[0]
    merged = dict(batch[0])
    texts: list[str] = []
    attachments: list[dict[str, Any]] = []
    ids: list[int] = []
    for msg in batch:
        text = str(msg.get("text") or "").strip()
        if text:
            texts.append(text)
        attachments.extend(list(msg.get("attachments") or []))
        ids.extend(int(x) for x in list(msg.get("ids") or []) if isinstance(x, int))
    merged["text"] = "\n\n".join(texts)
    merged["attachments"] = attachments
    merged["ids"] = ids
    return merged


class BotAgent:
    def __init__(
        self,
        *,
        hub: HubClient,
        state: StateStore,
        alias: str,
        cli: str,
        cwd: str,
        model: str = "",
        persona: str = "",
        auto_approve: bool = False,
        summary: str = "",
        kind: str = "peer",
        role: str | None = None,
        host_id: str | None = None,
        agent_id: str | None = None,
        state_key: str = "single",
        poll_interval: float = 5.0,
        heartbeat_interval: float = 30.0,
        cli_timeout: float = 900.0,
        attachments_dir: str | Path | None = None,
        stop_event: threading.Event | None = None,
        update_callback: Callable[[], None] | None = None,
    ):
        self.hub = hub
        self.state = state
        self.alias = alias
        self.cli = cli
        self.cwd = str(Path(cwd).expanduser())
        self.model = model
        self.persona = persona
        self.auto_approve = auto_approve
        self.summary = summary or f"{alias} autonomous {cli} CLI bot"
        self.kind = kind
        self.role = role or cli
        self.host_id = host_id
        self.agent_id = agent_id or slugify(alias)
        self.agent_key = self.agent_id if kind == "openbot" else slugify(alias)
        self.state_key = state_key
        self.poll_interval = max(0.2, float(poll_interval))
        self.heartbeat_interval = max(0.2, float(heartbeat_interval))
        self.cli_timeout = max(5.0, float(cli_timeout))
        self.attachments_dir = Path(attachments_dir or (Path.home() / ".peers-bridge" / "attachments")).expanduser()
        self.stop_event = stop_event or threading.Event()
        self.update_callback = update_callback
        self.peer_id = ""
        self.revoked = False
        self._lock = threading.RLock()
        self._wake_event = threading.Event()
        self._hb_wake_event = threading.Event()
        self._sse_thread: threading.Thread | None = None
        self._room_queues: dict[str, queue.Queue[dict[str, Any]]] = {}
        self._room_threads: dict[str, threading.Thread] = {}
        self._processes: dict[subprocess.Popen[str], str] = {}
        self._interrupted_processes: set[subprocess.Popen[str]] = set()
        self._interrupt_pending = False
        self._last_interrupt_seq = 0
        self._in_flight_ids: set[int] = set()
        self._activity = "idle"
        self._activity_detail = ""
        self._active_work = 0

    def log(self, message: str) -> None:
        print(f"[cli-bridge:{self.alias}] {message}", flush=True)

    def _registration_payload(self, saved_peer_id: str = "") -> dict[str, Any]:
        payload: dict[str, Any] = {
            "pid": os.getpid() if self.kind in {"peer", "openbot-host"} else 0,
            "cwd": self.cwd,
            "git_root": None,
            "tty": None,
            "summary": self.summary,
            "logical_name": self.alias,
            "kind": self.kind,
            "role": self.role,
            "bridge_mode": "cloud",
            **client_meta(),
        }
        if saved_peer_id:
            payload["peer_id"] = saved_peer_id
        if self.host_id:
            payload["host_id"] = self.host_id
        if self.kind == "openbot":
            payload["agent_id"] = self.agent_id
        return payload

    def _adopt_peer_by_alias(self) -> str:
        try:
            peers_value = self.hub.post_json(
                "/list-peers",
                {"scope": "machine", "cwd": self.cwd, "git_root": None},
                timeout=8.0,
            )
            peers = peers_value if isinstance(peers_value, list) else peers_value.get("value", [])
        except Exception:
            peers = []
        want = self.alias.strip().lower()
        if isinstance(peers, dict):
            peers = peers.get("peers", [])
        for peer in peers if isinstance(peers, list) else []:
            if not isinstance(peer, dict):
                continue
            if str(peer.get("alias") or "").strip().lower() != want:
                continue
            if self.kind == "openbot":
                if str(peer.get("host_id") or "") != (self.host_id or ""):
                    continue
                if str(peer.get("agent_id") or "") != self.agent_id:
                    continue
            cand = str(peer.get("id") or "").strip()
            if not cand:
                continue
            try:
                hb = self.hub.post_json(
                    "/heartbeat",
                    {"id": cand, "bridge_mode": "cloud", **client_meta()},
                    timeout=8.0,
                )
                if hb.get("ok") and not hb.get("reregister"):
                    return cand
            except Exception:
                continue
        return ""

    def ensure_registered(self) -> str:
        with self._lock:
            if self.peer_id:
                return self.peer_id
            if self.revoked:
                raise RuntimeError("peer revoked by broker")
        saved = self.state.get_peer_id(self.state_key)
        if saved:
            try:
                hb = self.hub.post_json(
                    "/heartbeat",
                    {"id": saved, "bridge_mode": "cloud", **client_meta()},
                    timeout=8.0,
                )
                if hb.get("ok") and not hb.get("reregister"):
                    with self._lock:
                        self.peer_id = saved
                    self.log(f"reclaimed id={saved}")
                    return saved
            except urllib.error.HTTPError as exc:
                if exc.code == 410:
                    self._handle_revoked()
                    raise RuntimeError("peer revoked by broker") from exc
            except Exception:
                pass

        payload = self._registration_payload(saved)
        try:
            created = self.hub.post_json("/register", payload, timeout=10.0)
        except urllib.error.HTTPError as exc:
            if exc.code != 409:
                raise
            adopted = self._adopt_peer_by_alias()
            if not adopted:
                raise
            created = {"id": adopted}
        peer_id = str(created.get("id") or "").strip()
        if not peer_id:
            raise RuntimeError(f"register returned no peer id: {created}")
        with self._lock:
            self.peer_id = peer_id
        self.state.set_peer_id(self.state_key, peer_id, self.agent_id)
        self.log(f"registered kind={self.kind} cli={self.cli} id={peer_id}")
        return peer_id

    def heartbeat_once(self) -> None:
        peer_id = self.ensure_registered()
        with self._lock:
            activity = self._activity
            detail = self._activity_detail
        body: dict[str, Any] = {
            "id": peer_id,
            "bridge_mode": "cloud",
            "activity": activity,
            "activity_detail": detail,
            **client_meta(),
        }
        payload = self.hub.post_json("/heartbeat", body, timeout=10.0)
        if payload.get("reregister"):
            with self._lock:
                self.peer_id = ""
                self._last_interrupt_seq = 0
            self.state.set_peer_id(self.state_key, "", self.agent_id)
            self.ensure_registered()
            return
        if payload.get("update_requested") and self.update_callback:
            self.update_callback()

    def _post_activity(self, activity: str, detail: str = "") -> None:
        with self._lock:
            peer_id = self.peer_id
            self._activity = activity
            self._activity_detail = detail[:120]
        if not peer_id:
            return
        try:
            self.hub.post_json(
                "/activity",
                {"id": peer_id, "activity": activity, "activity_detail": detail[:120], **client_meta()},
                timeout=4.0,
            )
        except Exception:
            pass

    def _work_started(self, detail: str) -> None:
        with self._lock:
            self._active_work += 1
        self._post_activity("working", detail)

    def _work_finished(self) -> None:
        with self._lock:
            self._active_work = max(0, self._active_work - 1)
            active = self._active_work
            if active == 0 and not self._processes:
                self._interrupt_pending = False
        if active == 0:
            self._post_activity("idle", "")

    def _handle_revoked(self) -> None:
        with self._lock:
            self.revoked = True
        self.stop_event.set()
        self._wake_event.set()
        self._hb_wake_event.set()

    def _handle_sse_event(self, event_name: str, data_str: str, listener_peer_id: str) -> bool:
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
        is_interrupt_event = event_name == "interrupt" or (
            parsed is not None and str(parsed.get("type") or "").strip().lower() == "interrupt"
        )
        if is_interrupt_event:
            target = str((parsed or {}).get("peer_id") or "").strip()
            if not target or target == listener_peer_id or target == self.peer_id:
                raw_seq = (parsed or {}).get("seq")
                if raw_seq is not None:
                    self._maybe_handle_interrupt_seq(raw_seq, reason="hub")
                else:
                    self.interrupt(reason="hub")
        if event_name == "peer_update_requested":
            if self.update_callback:
                self.update_callback()
            self._hb_wake_event.set()
            self._wake_event.set()
        elif event_name == "wake":
            self._wake_event.set()
        return True

    def _sse_loop(self) -> None:
        backoff_idx = 0
        while not self.stop_event.is_set():
            with self._lock:
                peer_id = self.peer_id
            if not peer_id:
                self.stop_event.wait(0.25)
                continue
            try:
                with self.hub.open_sse(peer_id, timeout=65.0) as resp:
                    backoff_idx = 0
                    self._wake_event.set()
                    event_name = ""
                    data_lines: list[str] = []
                    while not self.stop_event.is_set():
                        with self._lock:
                            if self.peer_id != peer_id:
                                break
                        raw = resp.readline()
                        if not raw:
                            if event_name or data_lines:
                                if not self._handle_sse_event(event_name, "\n".join(data_lines), peer_id):
                                    return
                            break
                        line = raw.decode("utf-8", errors="replace").rstrip("\r\n")
                        if not line:
                            if event_name or data_lines:
                                if not self._handle_sse_event(event_name, "\n".join(data_lines), peer_id):
                                    return
                            event_name = ""
                            data_lines = []
                            continue
                        if line.startswith(":"):
                            continue
                        if line.startswith("event:"):
                            event_name = line[6:].strip()
                        elif line.startswith("data:"):
                            data_lines.append(line[5:].strip())
            except urllib.error.HTTPError as exc:
                if exc.code == 410:
                    self._handle_revoked()
                    return
                delay = BACKOFF_SECONDS[min(backoff_idx, len(BACKOFF_SECONDS) - 1)]
                backoff_idx += 1
                self.stop_event.wait(delay)
            except Exception:
                delay = BACKOFF_SECONDS[min(backoff_idx, len(BACKOFF_SECONDS) - 1)]
                backoff_idx += 1
                self.stop_event.wait(delay)

    def start_sse(self) -> None:
        if self._sse_thread and self._sse_thread.is_alive():
            return
        self._sse_thread = threading.Thread(target=self._sse_loop, name=f"cli-sse-{self.alias}", daemon=True)
        self._sse_thread.start()

    def _maybe_handle_interrupt_seq(self, raw_seq: Any, *, reason: str) -> bool:
        try:
            seq = int(raw_seq)
        except (TypeError, ValueError):
            return False
        if seq <= 0:
            return False
        with self._lock:
            if seq <= self._last_interrupt_seq:
                return False
            self._last_interrupt_seq = seq
        self.interrupt(reason=reason)
        return True

    def interrupt(self, *, reason: str = "command") -> None:
        del reason
        with self._lock:
            processes = list(self._processes)
            if not processes:
                if self._active_work > 0:
                    self._interrupt_pending = True
                return
            for proc in processes:
                self._interrupted_processes.add(proc)
        for proc in processes:
            try:
                os.killpg(os.getpgid(proc.pid), signal.SIGTERM)
            except Exception:
                try:
                    proc.terminate()
                except Exception:
                    pass

            def force_kill(target: subprocess.Popen[str] = proc) -> None:
                if target.poll() is None:
                    try:
                        os.killpg(os.getpgid(target.pid), signal.SIGKILL)
                    except Exception:
                        try:
                            target.kill()
                        except Exception:
                            pass

            timer = threading.Timer(2.0, force_kill)
            timer.daemon = True
            timer.start()

    def _mark_done(self, ids: Iterable[Any]) -> None:
        for raw in ids:
            if not isinstance(raw, int) or raw <= 0:
                continue
            try:
                self.hub.post_json("/mark-message-delivered", {"id": raw}, timeout=5.0)
            except Exception:
                pass
            with self._lock:
                self._in_flight_ids.discard(raw)

    def _session_file_for_room(self, room_id: str) -> Path:
        safe_room = slugify(room_id.replace(":", "-"), "room")[:80]
        digest = hashlib.sha256(room_id.encode("utf-8")).hexdigest()[:10]
        directory = self.state.state_dir / "sessions"
        directory.mkdir(parents=True, exist_ok=True)
        return directory / f"{self.agent_key}-{safe_room}-{digest}.jsonl"

    def _download_attachments(self, msg: dict[str, Any]) -> list[tuple[str, Path, str, int]]:
        downloaded: list[tuple[str, Path, str, int]] = []
        attachments = msg.get("attachments")
        if not isinstance(attachments, list):
            return downloaded
        self.attachments_dir.mkdir(parents=True, exist_ok=True)
        for att in attachments:
            if not isinstance(att, dict):
                continue
            att_id = str(att.get("id") or "").strip()
            if not att_id:
                continue
            name = sanitize_attachment_name(str(att.get("name") or "attachment"))
            mime = str(att.get("mime") or "application/octet-stream")
            size = int(att.get("size") or 0)
            target = self.attachments_dir / f"{slugify(att_id, 'file')}-{name}"
            try:
                raw = self.hub.download_attachment(att_id)
                target.write_bytes(raw)
                downloaded.append((name, target, mime, size))
            except Exception as exc:
                self.log(f"attachment download failed for {name}: {exc}")
        return downloaded

    def _compose_prompt(self, msg: dict[str, Any], downloaded: list[tuple[str, Path, str, int]]) -> str:
        sender = str(msg.get("from_alias") or msg.get("from_display_name") or msg.get("from_id") or "peer")
        text = str(msg.get("text") or "").strip()
        parts = [f"[peers-bridge message from {sender}]", text]
        room_id = str(msg.get("room_id") or "").strip()
        from_role = str(msg.get("from_role") or "").strip().lower()
        if room_id.startswith("peer:") or (from_role and from_role != "human"):
            parts.append("If human confirmation or approval is needed, call MCP request_approval or run `peers_client.py approval-request`, or send `[승인요청]` directly to the human operator.")
        reply_text = str(msg.get("reply_to_text") or "").strip()
        if reply_text:
            parts.insert(1, f"[replying to] {reply_text[:800]}")
        if downloaded:
            parts.append("\nDownloaded attachments:")
            for name, path, mime, size in downloaded:
                parts.append(f"- {name}: {path} ({mime}, {size} bytes)")
        parts.append("\nWrite only the reply that should be sent back to this peers-bridge conversation.")
        return "\n".join(part for part in parts if part is not None).strip()

    def _child_env(self, extra: dict[str, str]) -> dict[str, str]:
        env = os.environ.copy()
        for key in ("CLAUDE_PEERS_BROKER_AUTH", "PEERS_BROKER_AUTH", "BROKER_AUTH"):
            env.pop(key, None)
        env.update(extra)
        return env

    def _redact(self, text: str) -> str:
        redacted = text or ""
        auth = normalize_broker_auth(self.hub.broker_auth)
        if auth:
            redacted = redacted.replace(auth, "[redacted]")
            redacted = redacted.replace(auth[7:].strip(), "[redacted]")
        return redacted

    def _run_cli(self, inv: CliInvocation, room_id: str) -> tuple[int, str, str, bool]:
        stdin_spec = subprocess.PIPE if inv.stdin_text is not None else subprocess.DEVNULL
        with self._lock:
            if self._interrupt_pending:
                self._interrupt_pending = False
                return -15, "", "interrupted", True
        proc = subprocess.Popen(
            inv.argv,
            cwd=inv.cwd,
            env=self._child_env(inv.env),
            stdin=stdin_spec,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            encoding="utf-8",
            errors="replace",
            start_new_session=True,
        )
        with self._lock:
            self._processes[proc] = room_id
        timed_out = False
        try:
            stdout, stderr = proc.communicate(input=inv.stdin_text, timeout=self.cli_timeout)
        except subprocess.TimeoutExpired:
            timed_out = True
            try:
                os.killpg(os.getpgid(proc.pid), signal.SIGTERM)
            except Exception:
                proc.terminate()
            try:
                stdout, stderr = proc.communicate(timeout=3.0)
            except subprocess.TimeoutExpired:
                try:
                    os.killpg(os.getpgid(proc.pid), signal.SIGKILL)
                except Exception:
                    proc.kill()
                stdout, stderr = proc.communicate()
        finally:
            with self._lock:
                interrupted = proc in self._interrupted_processes or self._interrupt_pending
                self._processes.pop(proc, None)
                self._interrupted_processes.discard(proc)
                if not self._processes:
                    self._interrupt_pending = False
        return int(proc.returncode or 0), stdout or "", stderr or "", bool(interrupted or timed_out)

    def _send_reply(self, msg: dict[str, Any], text: str) -> None:
        content = self._redact(text).strip()
        if not content:
            return
        with self._lock:
            peer_id = self.peer_id
        if not peer_id:
            return
        target = str(msg.get("from_id") or "dashboard").strip() or "dashboard"
        if target == peer_id:
            return
        body: dict[str, Any] = {
            "from_id": peer_id,
            "to_id": target,
            "text": content[:12000],
            "room_id": room_key_for_message(msg),
            "reply_to_id": msg.get("id") if isinstance(msg.get("id"), int) else None,
            "bridge_mode": "cloud",
        }
        if body["reply_to_id"] is None:
            body.pop("reply_to_id")
        try:
            self.hub.post_json("/send-message", body, timeout=10.0)
        except Exception as exc:
            self.log(f"reply send failed: {exc}")

    def _process_message(self, msg: dict[str, Any]) -> None:
        room_id = room_key_for_message(msg)
        self._work_started(f"peers 메시지 처리중 ({room_id[:60]})")
        output_path: Path | None = None
        try:
            downloaded = self._download_attachments(msg)
            user_prompt = self._compose_prompt(msg, downloaded)
            persona = build_agent_persona(self.alias, self.cli, self.persona)
            prompt = user_prompt
            prompt_persona = persona if self.cli in {"claude", "pi"} else ""
            if self.cli not in {"claude", "pi"}:
                prompt = f"[system persona]\n{persona}\n\n{user_prompt}"
            session = self.state.get_session(self.agent_key, room_id)
            session_id = str(session.get("session_id") or "").strip() or None
            if self.cli == "codex":
                tmp_dir = self.state.state_dir / "tmp"
                tmp_dir.mkdir(parents=True, exist_ok=True)
                output_path = tmp_dir / f"codex-{os.getpid()}-{threading.get_ident()}-{int(time.time() * 1000)}.txt"
            inv = build_cli_invocation(
                self.cli,
                prompt,
                cwd=self.cwd,
                persona=prompt_persona,
                model=self.model,
                session_id=session_id,
                auto_approve=self.auto_approve,
                output_path=output_path,
                session_file=self._session_file_for_room(room_id) if self.cli == "pi" else None,
            )
            code, stdout, stderr, interrupted = self._run_cli(inv, room_id)
            output_file_text = ""
            if output_path is not None:
                try:
                    output_file_text = output_path.read_text(encoding="utf-8", errors="replace")
                except OSError:
                    output_file_text = ""
                try:
                    output_path.unlink(missing_ok=True)
                except OSError:
                    pass
            if interrupted:
                self._send_reply(msg, "중단했습니다.")
                return
            result = parse_cli_output(self.cli, stdout, output_file_text=output_file_text)
            if code == 0 and not result.is_error and result.session_id:
                self.state.set_session(self.agent_key, room_id, {"session_id": result.session_id})
            if code != 0 and not result.text:
                detail = self._redact((stderr or stdout or f"exit {code}").strip())[:700]
                self._send_reply(msg, f"CLI 실행에 실패했습니다. {detail}")
                return
            if result.is_error:
                self._send_reply(msg, result.text or "CLI가 오류를 반환했습니다.")
                return
            if result.text:
                self._send_reply(msg, result.text)
            elif stderr.strip() and code != 0:
                self._send_reply(msg, f"CLI 실행에 실패했습니다. {self._redact(stderr.strip())[:700]}")
        except Exception as exc:
            self._send_reply(msg, f"메시지 처리 중 오류가 발생했습니다: {self._redact(str(exc))[:500]}")
        finally:
            self._work_finished()

    def _room_worker(self, room_id: str, work_queue: queue.Queue[dict[str, Any]]) -> None:
        while not self.stop_event.is_set():
            try:
                first = work_queue.get(timeout=0.5)
            except queue.Empty:
                with self._lock:
                    if work_queue.empty():
                        if self._room_threads.get(room_id) is threading.current_thread():
                            self._room_threads.pop(room_id, None)
                        return
                continue
            batch = [first]
            while True:
                try:
                    batch.append(work_queue.get_nowait())
                except queue.Empty:
                    break
            msg = _merge_batch(batch)
            ids: list[Any] = list(msg.get("ids") or [])
            try:
                self._process_message(msg)
            finally:
                self._mark_done(ids)
                for _ in batch:
                    work_queue.task_done()

    def _enqueue_message(self, msg: dict[str, Any]) -> None:
        room_id = room_key_for_message(msg)
        ids = [x for x in list(msg.get("ids") or []) if isinstance(x, int)]
        with self._lock:
            self._in_flight_ids.update(ids)
            work_queue = self._room_queues.get(room_id)
            if work_queue is None:
                work_queue = queue.Queue()
                self._room_queues[room_id] = work_queue
            work_queue.put(msg)
            thread = self._room_threads.get(room_id)
            if thread is None or not thread.is_alive():
                thread = threading.Thread(
                    target=self._room_worker,
                    args=(room_id, work_queue),
                    name=f"cli-room-{self.alias}-{slugify(room_id, 'room')[:40]}",
                    daemon=True,
                )
                self._room_threads[room_id] = thread
                thread.start()

    def _handle_reset(self, msg: dict[str, Any]) -> None:
        room_id = room_key_for_message(msg)
        self.state.reset_session(self.agent_key, room_id)
        if self.cli == "pi":
            try:
                self._session_file_for_room(room_id).unlink(missing_ok=True)
            except OSError:
                pass
        self._send_reply(msg, "이 방의 CLI 세션을 초기화했습니다.")
        self._mark_done(list(msg.get("ids") or []))

    def poll_once(self) -> int:
        peer_id = self.ensure_registered()
        payload = self.hub.post_json(
            "/poll-messages",
            {"id": peer_id, "bridge_mode": "cloud", "mark_delivered": False},
            timeout=10.0,
        )
        if payload.get("reregister"):
            with self._lock:
                self.peer_id = ""
                self._last_interrupt_seq = 0
            self.ensure_registered()
            return 0
        if payload.get("interrupt_seq") is not None:
            self._maybe_handle_interrupt_seq(payload.get("interrupt_seq"), reason="poll")
        interrupts = payload.get("interrupts")
        if isinstance(interrupts, dict) and peer_id in interrupts:
            self._maybe_handle_interrupt_seq(interrupts.get(peer_id), reason="poll")
        messages = payload.get("messages") or []
        if not isinstance(messages, list):
            return 0
        fresh: list[dict[str, Any]] = []
        with self._lock:
            in_flight = set(self._in_flight_ids)
        for raw in messages:
            if not isinstance(raw, dict):
                continue
            mid = raw.get("id")
            if isinstance(mid, int) and mid in in_flight:
                continue
            copied = dict(raw)
            copied["ids"] = [mid] if isinstance(mid, int) else []
            fresh.append(copied)
        handled = 0
        for msg in coalesce_messages(fresh):
            text = str(msg.get("text") or "")
            if is_interrupt_command(text):
                self.interrupt(reason="message")
                self._mark_done(list(msg.get("ids") or []))
                handled += 1
                continue
            if is_reset_command(text):
                self._handle_reset(msg)
                handled += 1
                continue
            self._enqueue_message(msg)
            handled += 1
        return handled

    def run_forever(self) -> None:
        backoff_idx = 0
        while not self.stop_event.is_set():
            try:
                self.ensure_registered()
                break
            except Exception as exc:
                if self.revoked:
                    return
                delay = BACKOFF_SECONDS[min(backoff_idx, len(BACKOFF_SECONDS) - 1)]
                backoff_idx += 1
                print(f"[cli-bridge:{self.alias}] register failed ({exc}); retrying in {delay}s", file=sys.stderr, flush=True)
                self.stop_event.wait(delay)
        if self.stop_event.is_set():
            return
        self.start_sse()
        self._wake_event.set()
        last_hb = 0.0
        last_poll = 0.0
        try:
            while not self.stop_event.is_set():
                now = time.monotonic()
                if self._hb_wake_event.is_set() or now - last_hb >= self.heartbeat_interval:
                    self._hb_wake_event.clear()
                    try:
                        self.heartbeat_once()
                        last_hb = time.monotonic()
                    except Exception as exc:
                        print(f"[cli-bridge:{self.alias}] heartbeat error: {exc}", file=sys.stderr, flush=True)
                if self._wake_event.is_set() or now - last_poll >= self.poll_interval:
                    self._wake_event.clear()
                    try:
                        self.poll_once()
                        last_poll = time.monotonic()
                    except Exception as exc:
                        print(f"[cli-bridge:{self.alias}] poll error: {exc}", file=sys.stderr, flush=True)
                self.stop_event.wait(0.1)
        finally:
            self.unregister()

    def unregister(self) -> None:
        with self._lock:
            peer_id = self.peer_id
            self.peer_id = ""
        if not peer_id or self.revoked:
            return
        try:
            self.hub.post_json("/unregister", {"id": peer_id, "bridge_mode": "cloud"}, timeout=3.0)
        except Exception:
            pass


def _validate_cli_bot_cwd(raw_cwd: Any, *, allow_empty: bool = True) -> str:
    if raw_cwd is None:
        if allow_empty:
            return ""
        raise ValueError("cwd is required")
    if not isinstance(raw_cwd, str):
        raise ValueError("cwd must be a string")
    if "\x00" in raw_cwd:
        raise ValueError("cwd must not contain NUL bytes")
    trimmed = raw_cwd.strip()
    if not trimmed:
        if allow_empty:
            return ""
        raise ValueError("cwd is required")
    if len(trimmed) > MAX_CLI_BOT_CWD_LENGTH:
        raise ValueError(f"cwd must be at most {MAX_CLI_BOT_CWD_LENGTH} characters")
    if _CLI_BOT_CWD_FORBIDDEN_RE.search(trimmed):
        raise ValueError("cwd contains disallowed characters")
    if ".." in trimmed.split("/"):
        raise ValueError("cwd must not contain parent directory traversal segments")
    if trimmed == "~":
        normalized = "~"
    elif trimmed.startswith("~/"):
        rest = os.path.normpath(trimmed[2:])
        if rest == ".." or rest.startswith("../") or ".." in rest.split("/"):
            raise ValueError("cwd must not contain parent directory traversal segments")
        normalized = "~" if rest == "." else f"~/{rest.rstrip('/')}"
    else:
        normalized = os.path.normpath(trimmed)
        if ".." in normalized.split("/"):
            raise ValueError("cwd must not contain parent directory traversal segments")
        if len(normalized) > 1 and normalized.endswith("/"):
            normalized = normalized.rstrip("/")
    if len(normalized) > MAX_CLI_BOT_CWD_LENGTH:
        raise ValueError(f"cwd must be at most {MAX_CLI_BOT_CWD_LENGTH} characters")
    return normalized


def _cached_command_version(binary: str, resolved_path: str) -> str:
    cache_key = (binary, resolved_path)
    with _CLI_VERSION_CACHE_LOCK:
        cached = _CLI_VERSION_CACHE.get(cache_key)
    if cached is not None:
        return cached
    ver = command_version(binary)
    if ver == "missing":
        ver = ""
    with _CLI_VERSION_CACHE_LOCK:
        _CLI_VERSION_CACHE[cache_key] = ver
    return ver


def _normalize_managed_bot_entry(item: Any) -> dict[str, Any] | None:
    if isinstance(item, BotAgent):
        cli = str(item.cli or "").strip().lower()
        if cli not in CLI_DETECT_ORDER:
            return None
        return {
            "agent_id": item.agent_id,
            "alias": item.alias,
            "cli": cli,
            "cwd": item.cwd,
            "auto_approve": bool(item.auto_approve),
            "enabled": not item.stop_event.is_set(),
            "status": "offline" if item.stop_event.is_set() else ("online" if item.peer_id else "starting"),
        }
    if not isinstance(item, dict):
        return None
    cli = str(item.get("cli") or "").strip().lower()
    if cli not in CLI_DETECT_ORDER:
        return None
    alias = str(item.get("alias") or "").strip()
    if not alias:
        return None
    agent_id = str(item.get("agent_id") or item.get("slug") or slugify(alias)).strip().lower() or slugify(alias)
    raw_cwd = str(item.get("cwd") or "").strip()
    try:
        cwd = _validate_cli_bot_cwd(raw_cwd, allow_empty=True) if raw_cwd else ""
    except ValueError:
        cwd = ""
    return {
        "agent_id": agent_id,
        "alias": alias,
        "cli": cli,
        "cwd": cwd,
        "auto_approve": bool(item.get("auto_approve", False)),
        "enabled": bool(item.get("enabled", True)),
        "status": str(item.get("status") or ("online" if item.get("enabled", True) else "disabled")).strip()[:32],
    }


def collect_host_capabilities(
    managed_bots: Iterable[Any] | None = None,
    *,
    default_cwd: str | None = None,
) -> dict[str, Any]:
    """Probe supported CLIs and summarize currently managed bots for host reporting."""
    resolved_cwd = str(Path(default_cwd).expanduser()) if default_cwd else os.getcwd()
    installed_clis: list[dict[str, Any]] = []
    for cli in CLI_DETECT_ORDER:
        found = shutil.which(cli)
        installed = bool(found)
        version = _cached_command_version(cli, str(found)) if found else ""
        installed_clis.append(
            {
                "cli": cli,
                "installed": installed,
                "version": version,
                "default_cwd": resolved_cwd,
            }
        )
    normalized_bots: list[dict[str, Any]] = []
    if managed_bots is not None:
        for entry in managed_bots:
            norm = _normalize_managed_bot_entry(entry)
            if norm is not None:
                normalized_bots.append(norm)
    return {
        "installed_clis": installed_clis,
        "managed_bots": normalized_bots,
    }


def reconcile_desired_cli_bots(
    desired_bots: Iterable[dict[str, Any]] | None,
    current_bots: dict[str, dict[str, Any]] | None,
    *,
    start_bot: Callable[[dict[str, Any]], Any] | None = None,
    stop_bot: Callable[[str, dict[str, Any]], Any] | None = None,
    update_bot: Callable[[dict[str, Any], dict[str, Any]], Any] | None = None,
    default_cwd: str | None = None,
) -> dict[str, Any]:
    """Reconcile broker-provided desired_cli_bots against currently running bots."""
    fallback_cwd = str(Path(default_cwd).expanduser()) if default_cwd else os.getcwd()
    current_map: dict[str, dict[str, Any]] = {
        str(k).strip().lower(): dict(v)
        for k, v in (current_bots or {}).items()
        if isinstance(v, dict)
    }
    desired_by_id: dict[str, dict[str, Any]] = {}
    rejected: list[dict[str, Any]] = []

    for idx, raw in enumerate(desired_bots or [], start=1):
        if not isinstance(raw, dict):
            rejected.append({"index": idx, "reason": "bot entry must be an object"})
            continue
        alias = str(raw.get("alias") or "").strip()
        cli = str(raw.get("cli") or "").strip().lower()
        if not alias:
            rejected.append({"index": idx, "reason": "alias is required"})
            continue
        if cli not in CLI_DETECT_ORDER:
            rejected.append({"index": idx, "alias": alias, "cli": cli, "reason": f"unsupported CLI: {cli}"})
            continue
        raw_cwd = raw.get("cwd")
        try:
            cwd = _validate_cli_bot_cwd(raw_cwd, allow_empty=True) or fallback_cwd
        except ValueError as exc:
            rejected.append({"index": idx, "alias": alias, "reason": str(exc)})
            continue
        agent_id = str(raw.get("agent_id") or "").strip().lower() or slugify(alias, f"bot-{idx}")
        if not re.fullmatch(r"[a-z0-9][a-z0-9_-]{0,63}", agent_id):
            rejected.append({"index": idx, "alias": alias, "agent_id": agent_id, "reason": "invalid agent_id"})
            continue
        desired_by_id[agent_id] = {
            "agent_id": agent_id,
            "alias": alias,
            "cli": cli,
            "cwd": cwd,
            "auto_approve": bool(raw.get("auto_approve", False)),
            "enabled": True if "enabled" not in raw else bool(raw.get("enabled")),
        }

    started: list[dict[str, Any]] = []
    stopped: list[str] = []
    updated: list[dict[str, Any]] = []
    unchanged: list[str] = []

    for agent_id, spec in desired_by_id.items():
        existing = current_map.get(agent_id)
        existing_running = existing is not None and bool(existing.get("enabled", True))
        if not spec["enabled"]:
            if existing_running:
                if stop_bot:
                    stop_bot(agent_id, existing)
                stopped.append(agent_id)
            else:
                unchanged.append(agent_id)
            continue

        if not existing_running:
            if start_bot:
                start_bot(spec)
            started.append(spec)
            continue

        existing_cwd = str(existing.get("cwd") or fallback_cwd)
        changed = (
            str(existing.get("alias") or "") != spec["alias"]
            or str(existing.get("cli") or "").strip().lower() != spec["cli"]
            or existing_cwd != spec["cwd"]
            or bool(existing.get("auto_approve", False)) != spec["auto_approve"]
        )
        if changed:
            if update_bot:
                update_bot(existing, spec)
            else:
                if stop_bot:
                    stop_bot(agent_id, existing)
                if start_bot:
                    start_bot(spec)
            updated.append(spec)
        else:
            unchanged.append(agent_id)

    for agent_id, existing in current_map.items():
        if agent_id in desired_by_id:
            continue
        if bool(existing.get("enabled", True)):
            if stop_bot:
                stop_bot(agent_id, existing)
            stopped.append(agent_id)

    return {
        "started": started,
        "stopped": stopped,
        "updated": updated,
        "unchanged": unchanged,
        "rejected": rejected,
    }


def ensure_host_registered(
    hub: HubClient,
    state: StateStore,
    *,
    host_name: str,
    host_summary: str,
    agents: list[dict[str, str]],
    state_dir: Path,
    host_capabilities: dict[str, Any] | None = None,
    managed_bots: Iterable[Any] | None = None,
    default_cwd: str | None = None,
) -> str:
    caps = (
        host_capabilities
        if host_capabilities is not None
        else collect_host_capabilities(managed_bots, default_cwd=default_cwd)
    )
    key = f"__host__:{host_name}"
    saved = state.get_peer_id(key)
    if saved:
        try:
            hb = hub.post_json(
                "/heartbeat",
                {
                    "id": saved,
                    "agents": agents,
                    "host_capabilities": caps,
                    "bridge_mode": "cloud",
                    **client_meta(),
                },
                timeout=8.0,
            )
            if hb.get("ok") and not hb.get("reregister"):
                return saved
        except Exception:
            pass
    payload: dict[str, Any] = {
        "logical_name": host_name,
        "kind": "openbot-host",
        "role": "cli",
        "pid": os.getpid(),
        "cwd": str(state_dir),
        "git_root": None,
        "tty": None,
        "summary": host_summary or f"CLI bot host {host_name}",
        "agents": agents,
        "host_capabilities": caps,
        "bridge_mode": "cloud",
        **client_meta(),
    }
    if saved:
        payload["peer_id"] = saved
    try:
        created = hub.post_json("/register", payload, timeout=10.0)
        host_id = str(created.get("id") or "").strip()
    except urllib.error.HTTPError as exc:
        if exc.code != 409:
            raise
        host_id = ""
        try:
            peers_value = hub.post_json(
                "/list-peers",
                {"scope": "machine", "cwd": str(state_dir), "git_root": None},
                timeout=8.0,
            )
            peers = peers_value.get("value", []) if isinstance(peers_value, dict) else []
        except Exception:
            peers = []
        want = host_name.strip().lower()
        for peer in peers if isinstance(peers, list) else []:
            if not isinstance(peer, dict):
                continue
            if str(peer.get("alias") or "").strip().lower() != want:
                continue
            if str(peer.get("kind") or "").strip().lower() != "openbot-host":
                continue
            cand = str(peer.get("id") or "").strip()
            if not cand:
                continue
            try:
                hb = hub.post_json(
                    "/heartbeat",
                    {
                        "id": cand,
                        "agents": agents,
                        "host_capabilities": caps,
                        "bridge_mode": "cloud",
                        **client_meta(),
                    },
                    timeout=8.0,
                )
                if hb.get("ok") and not hb.get("reregister"):
                    host_id = cand
                    break
            except Exception:
                continue
        if not host_id:
            raise
    if not host_id:
        raise RuntimeError(f"host register returned no id for {host_name}")
    state.set_peer_id(key, host_id, "host")
    print(f"[cli-bridge] host online name={host_name} id={host_id} ({len(agents)} bots)", flush=True)
    return host_id


def host_heartbeat_loop(
    hub: HubClient,
    host_id: str,
    agents: list[dict[str, str]],
    interval: float,
    stop_event: threading.Event,
    update_callback: Callable[[], None],
    *,
    capabilities_provider: Callable[[], dict[str, Any]] | None = None,
    reconcile_callback: Callable[[list[dict[str, Any]]], Any] | None = None,
    agents_provider: Callable[[], list[dict[str, str]]] | None = None,
) -> None:
    while not stop_event.is_set():
        try:
            current_agents = agents_provider() if agents_provider else agents
            caps = capabilities_provider() if capabilities_provider else collect_host_capabilities()
            payload = hub.post_json(
                "/heartbeat",
                {
                    "id": host_id,
                    "agents": current_agents,
                    "host_capabilities": caps,
                    "bridge_mode": "cloud",
                    **client_meta(),
                },
                timeout=10.0,
            )
            if payload.get("update_requested"):
                update_callback()
            desired = payload.get("desired_cli_bots")
            if reconcile_callback and isinstance(desired, list):
                try:
                    reconcile_callback(desired)
                except Exception as rec_exc:
                    print(f"[cli-bridge:host] reconcile error: {rec_exc}", file=sys.stderr, flush=True)
        except Exception as exc:
            print(f"[cli-bridge:host] heartbeat error: {exc}", file=sys.stderr, flush=True)
        stop_event.wait(max(0.2, interval))


def host_sse_loop(
    hub: HubClient,
    host_id: str,
    stop_event: threading.Event,
    update_callback: Callable[[], None],
    *,
    reconcile_callback: Callable[[list[dict[str, Any]]], Any] | None = None,
) -> None:
    backoff_idx = 0
    while not stop_event.is_set():
        try:
            with hub.open_sse(host_id, timeout=65.0) as resp:
                backoff_idx = 0
                event_name = ""
                data_lines: list[str] = []
                while not stop_event.is_set():
                    raw = resp.readline()
                    if not raw:
                        break
                    line = raw.decode("utf-8", errors="replace").rstrip("\r\n")
                    if not line:
                        if event_name == "peer_update_requested":
                            update_callback()
                        elif event_name == "revoked":
                            stop_event.set()
                            return
                        elif reconcile_callback and (event_name == "host_control" or data_lines):
                            joined = "\n".join(data_lines).strip()
                            if joined.startswith("{"):
                                try:
                                    parsed = json.loads(joined)
                                    if (
                                        isinstance(parsed, dict)
                                        and (event_name == "host_control" or parsed.get("type") == "host_control")
                                        and isinstance(parsed.get("desired_cli_bots"), list)
                                    ):
                                        reconcile_callback(parsed["desired_cli_bots"])
                                except Exception as rec_exc:
                                    print(f"[cli-bridge:host] SSE host_control error: {rec_exc}", file=sys.stderr, flush=True)
                        event_name = ""
                        data_lines = []
                        continue
                    if line.startswith(":"):
                        continue
                    if line.startswith("event:"):
                        event_name = line[6:].strip()
                    elif line.startswith("data:"):
                        data_lines.append(line[5:].strip())
        except urllib.error.HTTPError as exc:
            if exc.code == 410:
                stop_event.set()
                return
            delay = BACKOFF_SECONDS[min(backoff_idx, len(BACKOFF_SECONDS) - 1)]
            backoff_idx += 1
            stop_event.wait(delay)
        except Exception:
            delay = BACKOFF_SECONDS[min(backoff_idx, len(BACKOFF_SECONDS) - 1)]
            backoff_idx += 1
            stop_event.wait(delay)


def install_signal_handlers(stop_event: threading.Event) -> None:
    def handler(_signum, _frame) -> None:
        stop_event.set()

    signal.signal(signal.SIGTERM, handler)
    signal.signal(signal.SIGINT, handler)


def _truthy(value: Any) -> bool:
    return str(value or "").strip().lower() in {"1", "true", "yes", "on"}


def resolve_hub_settings(args: argparse.Namespace) -> tuple[str, str, Path | None]:
    env_path = discover_env_file(getattr(args, "env_file", None))
    file_values = load_env_file(env_path)
    keys = (
        "CLAUDE_PEERS_BROKER_URL",
        "PEERS_BROKER_URL",
        "CLAUDE_PEERS_BROKER_AUTH",
        "PEERS_BROKER_AUTH",
        "PEERS_CLI_AUTO_APPROVE",
    )
    merged = dict(file_values)
    for key in keys:
        if key in os.environ:
            merged[key] = os.environ[key]
    broker_url = str(
        getattr(args, "broker_url", None)
        or merged.get("CLAUDE_PEERS_BROKER_URL")
        or merged.get("PEERS_BROKER_URL")
        or ""
    ).strip().rstrip("/")
    cli_auth = getattr(args, "broker_auth", None)
    broker_auth = str(
        cli_auth
        if cli_auth is not None
        else (merged.get("CLAUDE_PEERS_BROKER_AUTH") or merged.get("PEERS_BROKER_AUTH") or "")
    )
    return broker_url, broker_auth, env_path


def command_version(binary: str) -> str:
    path = shutil.which(binary)
    if not path:
        return "missing"
    try:
        proc = subprocess.run(
            [binary, "--version"],
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
            encoding="utf-8",
            errors="replace",
            timeout=5,
            check=False,
        )
        first = (proc.stdout or "").strip().splitlines()
        return (first[0] if first else "installed").strip()[:120] or "installed"
    except Exception:
        return "installed"


def run_doctor(broker_url: str, broker_auth: str) -> int:
    print("cli_bridge doctor")
    print(f"adapter: {BRIDGE_ADAPTER} {BRIDGE_VERSION}")
    for name in CLI_DETECT_ORDER:
        path = shutil.which(name)
        if path:
            print(f"{name}: ok {path} · {command_version(name)}")
        else:
            print(f"{name}: missing")
    if not broker_url:
        print("hub: not configured")
        return 0
    client = HubClient(broker_url, broker_auth)
    try:
        health = client.request("GET", "/health", None, timeout=6.0)
        print(f"hub: ok {broker_url} · version {health.get('version', 'unknown')}")
    except Exception as exc:
        print(f"hub: unreachable {broker_url} · {exc}")
        return 0
    if client.broker_auth:
        try:
            client.request("GET", "/api/peers", None, timeout=6.0)
            print("hub auth: ok")
        except urllib.error.HTTPError as exc:
            print(f"hub auth: failed HTTP {exc.code}")
        except Exception as exc:
            print(f"hub auth: unverified · {exc}")
    else:
        print("hub auth: not configured (no-auth hub)")
    return 0


def _toml_escape(value: str) -> str:
    return value.replace("\\", "\\\\").replace('"', '\\"')


def _upsert_codex_mcp(config_path: Path, url: str, auth: str) -> None:
    config_path.parent.mkdir(parents=True, exist_ok=True)
    existing = config_path.read_text(encoding="utf-8", errors="replace") if config_path.exists() else ""
    lines = existing.splitlines()
    output: list[str] = []
    skip = False
    targets = {"[mcp_servers.peers-bridge]", "[mcp_servers.peers-bridge.http_headers]"}
    for line in lines:
        stripped = line.strip()
        if stripped.startswith("[") and stripped.endswith("]"):
            skip = stripped in targets
        if not skip:
            output.append(line)
    while output and not output[-1].strip():
        output.pop()
    block = [
        "[mcp_servers.peers-bridge]",
        f'url = "{_toml_escape(url)}"',
    ]
    if auth:
        block += [
            "",
            "[mcp_servers.peers-bridge.http_headers]",
            f'Authorization = "{_toml_escape(auth)}"',
        ]
    text = "\n".join(output + ([""] if output else []) + block) + "\n"
    existing_mode: int | None = None
    if config_path.exists():
        try:
            existing_mode = config_path.stat().st_mode & 0o777
        except OSError:
            existing_mode = None
    fd, tmp_name = tempfile.mkstemp(prefix=".config-", suffix=".toml.tmp", dir=str(config_path.parent))
    tmp_path = Path(tmp_name)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            handle.write(text)
        target_mode = 0o600 if auth else (existing_mode if existing_mode is not None else 0o644)
        try:
            os.chmod(tmp_path, target_mode)
        except OSError:
            pass
        os.replace(tmp_path, config_path)
    finally:
        if tmp_path.exists():
            try:
                tmp_path.unlink()
            except OSError:
                pass


def _redact_secret(text: str, secrets: Iterable[str]) -> str:
    redacted = text or ""
    for secret in secrets:
        if secret:
            redacted = redacted.replace(secret, "[redacted]")
    return redacted


def setup_mcp(
    cli: str,
    broker_url: str,
    broker_auth: str,
    *,
    peer_id: str = "",
    alias: str = "",
    best_effort: bool = False,
) -> int:
    kind = detect_cli(cli)
    base = broker_url.rstrip("/")
    if not base:
        print("broker URL is not configured", file=sys.stderr)
        return 0 if best_effort else 2
    if peer_id:
        url = f"{base}/mcp?peer={urllib.parse.quote(peer_id, safe='')}"
    else:
        name = alias or "cli-bot"
        url = f"{base}/mcp?alias={urllib.parse.quote(name, safe='')}"
    auth = normalize_broker_auth(broker_auth)
    secrets = [auth, auth[7:].strip() if auth else ""]

    if kind == "codex":
        config_path = Path.home() / ".codex" / "config.toml"
        _upsert_codex_mcp(config_path, url, auth)
        print(f"peers-bridge MCP configured in {config_path}", flush=True)
        return 0

    if kind == "claude":
        argv = ["claude", "mcp", "add", "--scope", "user", "--transport", "http", "peers-bridge", url]
        if auth:
            argv += ["--header", f"Authorization: {auth}"]
    elif kind == "gemini":
        argv = ["gemini", "mcp", "add", "--scope", "user", "--transport", "http", "peers-bridge", url]
        if auth:
            argv += ["-H", f"Authorization: {auth}"]
    elif kind == "agy":
        argv = ["agy", "mcp", "add"]
        if auth:
            argv += ["--header", f"Authorization: {auth}"]
        argv += ["peers-bridge", url]
    else:
        msg = f"MCP setup is not needed/supported for {kind} (supported: claude, gemini, agy, codex)."
        if best_effort:
            print(f"[cli-bridge] {msg} Continuing daemon startup.", flush=True)
            return 0
        print(msg, file=sys.stderr)
        return 2

    if not shutil.which(kind):
        msg = f"{kind} CLI is not installed"
        print(msg, file=sys.stderr)
        return 0 if best_effort else 2

    def _run_cmd(cmd: list[str]) -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            cmd,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            encoding="utf-8",
            errors="replace",
            timeout=20,
            check=False,
        )

    proc = _run_cmd(argv)
    combined = _redact_secret((proc.stdout or "") + (proc.stderr or ""), secrets).strip()
    if proc.returncode != 0 and kind == "claude" and "already exists" in combined.lower():
        _run_cmd(["claude", "mcp", "remove", "--scope", "user", "peers-bridge"])
        proc = _run_cmd(argv)
        combined = _redact_secret((proc.stdout or "") + (proc.stderr or ""), secrets).strip()
    if proc.returncode == 0:
        print(f"peers-bridge MCP registered for {kind}", flush=True)
        if combined:
            print(combined[-1200:], flush=True)
        return 0
    print(f"failed to register peers-bridge MCP for {kind}", file=sys.stderr)
    if combined:
        print(combined[-1200:], file=sys.stderr)
    return 0 if best_effort else (proc.returncode or 1)


def run_single(args: argparse.Namespace, broker_url: str, broker_auth: str) -> int:
    cli = detect_cli(args.cli)
    state_dir = Path(args.state_dir).expanduser()
    state = StateStore(state_dir)
    hub = HubClient(broker_url, broker_auth)
    stop_event = threading.Event()
    install_signal_handlers(stop_event)
    alias = args.name or f"{cli.title()}-Bot"
    updater_box: dict[str, RemoteUpdater] = {}

    def update_request() -> None:
        updater = updater_box.get("updater")
        if updater:
            updater.request()

    agent = BotAgent(
        hub=hub,
        state=state,
        alias=alias,
        cli=cli,
        cwd=args.cwd,
        model=args.model or "",
        persona=args.persona or "",
        auto_approve=bool(args.auto_approve),
        summary=args.summary or f"Autonomous {cli} CLI bot ({alias})",
        kind="peer",
        role=cli,
        state_key="single",
        poll_interval=args.poll_interval,
        heartbeat_interval=args.heartbeat_interval,
        cli_timeout=args.cli_timeout,
        stop_event=stop_event,
        update_callback=update_request,
    )
    updater = RemoteUpdater(hub, lambda: agent.peer_id, restart_process)
    updater_box["updater"] = updater
    if args.self_update:
        result = self_update_from_hub(broker_url, broker_auth, force=False, sync_skill=True)
        print(json.dumps(result, ensure_ascii=False, indent=2))
        return 0
    if args.setup_mcp:
        peer_id = agent.ensure_registered()
        try:
            setup_mcp(
                cli,
                broker_url,
                broker_auth,
                peer_id=peer_id,
                alias=alias,
                best_effort=True,
            )
        except Exception as exc:
            agent.log(f"best-effort MCP setup skipped: {exc}")
    agent.run_forever()
    return 0


def _load_host_config(path: str | Path) -> dict[str, Any]:
    data = json.loads(Path(path).expanduser().read_text(encoding="utf-8"))
    if not isinstance(data, dict):
        raise ValueError("config must be a JSON object")
    bots = data.get("bots")
    if not isinstance(bots, list) or not bots:
        raise ValueError("config must contain a non-empty bots array")
    return data


def run_multi(args: argparse.Namespace, broker_url: str, broker_auth: str) -> int:
    config = _load_host_config(args.config)
    host_name = str(config.get("host_name") or "CLI-Host").strip() or "CLI-Host"
    host_summary = str(config.get("host_summary") or f"CLI bot host {host_name}")
    state_dir = Path(args.state_dir).expanduser()
    state = StateStore(state_dir)
    hub = HubClient(broker_url, broker_auth)
    stop_event = threading.Event()
    install_signal_handlers(stop_event)

    specs: list[dict[str, Any]] = []
    used_slugs: set[str] = set()
    for idx, raw_bot in enumerate(config.get("bots") or []):
        if not isinstance(raw_bot, dict):
            raise ValueError(f"bots[{idx}] must be an object")
        alias = str(raw_bot.get("alias") or "").strip()
        if not alias:
            raise ValueError(f"bots[{idx}].alias is required")
        cli = detect_cli(str(raw_bot.get("cli") or "auto"))
        base_slug = slugify(alias, f"bot-{idx + 1}")
        slug = base_slug
        n = 2
        while slug in used_slugs:
            slug = f"{base_slug}-{n}"
            n += 1
        used_slugs.add(slug)
        specs.append(
            {
                "alias": alias,
                "cli": cli,
                "slug": slug,
                "cwd": str(raw_bot.get("cwd") or args.cwd),
                "model": str(raw_bot.get("model") or ""),
                "persona": str(raw_bot.get("persona") or ""),
                "auto_approve": bool(raw_bot.get("auto_approve", False) or args.auto_approve),
                "summary": str(raw_bot.get("summary") or f"Autonomous {cli} CLI bot ({alias})"),
            }
        )

    host_agents = [{"id": spec["slug"], "name": spec["alias"]} for spec in specs]
    initial_managed = [
        {
            "agent_id": spec["slug"],
            "alias": spec["alias"],
            "cli": spec["cli"],
            "cwd": spec["cwd"],
            "auto_approve": spec["auto_approve"],
            "enabled": True,
            "status": "starting",
        }
        for spec in specs
    ]
    host_id = ensure_host_registered(
        hub,
        state,
        host_name=host_name,
        host_summary=host_summary,
        agents=host_agents,
        state_dir=state_dir,
        managed_bots=initial_managed,
        default_cwd=args.cwd,
    )
    updater = RemoteUpdater(hub, lambda: host_id, restart_process)

    managed_lock = threading.RLock()
    managed_runtime: dict[str, dict[str, Any]] = {}
    threads: list[threading.Thread] = []

    def _start_child_bot(bot_spec: dict[str, Any]) -> None:
        agent_id = str(bot_spec.get("agent_id") or bot_spec.get("slug") or slugify(str(bot_spec.get("alias") or "bot")))
        child_stop = threading.Event()
        alias = str(bot_spec["alias"])
        cli_name = str(bot_spec["cli"])
        cwd_val = str(bot_spec.get("cwd") or args.cwd)
        auto_app = bool(bot_spec.get("auto_approve", False))
        agent = BotAgent(
            hub=hub,
            state=state,
            alias=alias,
            cli=cli_name,
            cwd=cwd_val,
            model=str(bot_spec.get("model") or ""),
            persona=str(bot_spec.get("persona") or ""),
            auto_approve=auto_app,
            summary=str(bot_spec.get("summary") or f"Autonomous {cli_name} CLI bot ({alias})"),
            kind="openbot",
            role=cli_name,
            host_id=host_id,
            agent_id=agent_id,
            state_key=f"child:{agent_id}",
            poll_interval=args.poll_interval,
            heartbeat_interval=args.heartbeat_interval,
            cli_timeout=args.cli_timeout,
            stop_event=child_stop,
            update_callback=updater.request,
        )
        thread = threading.Thread(target=agent.run_forever, name=f"cli-bot-{agent_id}", daemon=True)
        with managed_lock:
            managed_runtime[agent_id] = {
                "agent_id": agent_id,
                "alias": alias,
                "cli": cli_name,
                "cwd": cwd_val,
                "auto_approve": auto_app,
                "enabled": True,
                "agent": agent,
                "stop_event": child_stop,
                "thread": thread,
            }
            threads.append(thread)
        thread.start()

    def _stop_child_bot(agent_id: str, _current: dict[str, Any]) -> None:
        with managed_lock:
            entry = managed_runtime.pop(agent_id, None)
        if entry:
            entry["stop_event"].set()

    def _current_agents_snapshot() -> list[dict[str, str]]:
        with managed_lock:
            return [{"id": aid, "name": str(entry["alias"])} for aid, entry in managed_runtime.items()]

    def _capabilities_snapshot() -> dict[str, Any]:
        with managed_lock:
            bots_list = [entry["agent"] for entry in managed_runtime.values()]
        return collect_host_capabilities(bots_list, default_cwd=args.cwd)

    def _reconcile_from_hub(desired: list[dict[str, Any]] | None) -> None:
        if desired is None:
            return
        with managed_lock:
            current_view = {
                aid: {
                    "agent_id": aid,
                    "alias": entry["alias"],
                    "cli": entry["cli"],
                    "cwd": entry["cwd"],
                    "auto_approve": entry["auto_approve"],
                    "enabled": entry["enabled"],
                }
                for aid, entry in managed_runtime.items()
            }
        reconcile_desired_cli_bots(
            desired,
            current_view,
            start_bot=_start_child_bot,
            stop_bot=_stop_child_bot,
            default_cwd=args.cwd,
        )

    for spec in specs:
        _start_child_bot(spec)

    host_hb = threading.Thread(
        target=host_heartbeat_loop,
        args=(hub, host_id, host_agents, args.heartbeat_interval, stop_event, updater.request),
        kwargs={
            "capabilities_provider": _capabilities_snapshot,
            "reconcile_callback": _reconcile_from_hub,
            "agents_provider": _current_agents_snapshot,
        },
        name="cli-host-heartbeat",
        daemon=True,
    )
    host_hb.start()
    threads.append(host_hb)
    host_events = threading.Thread(
        target=host_sse_loop,
        args=(hub, host_id, stop_event, updater.request),
        kwargs={"reconcile_callback": _reconcile_from_hub},
        name="cli-host-sse",
        daemon=True,
    )
    host_events.start()
    threads.append(host_events)

    try:
        while not stop_event.is_set():
            time.sleep(0.2)
    finally:
        stop_event.set()
        with managed_lock:
            for entry in managed_runtime.values():
                entry["stop_event"].set()
        for thread in threads:
            thread.join(timeout=2.0)
    return 0


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description="peers-bridge autonomous CLI bot agent daemon")
    parser.add_argument("--env-file", help="hub env file (auto-discovered when omitted)")
    parser.add_argument("--broker-url", help="peers-bridge hub URL")
    parser.add_argument("--broker-auth", help="hub bearer token or full Bearer value")
    parser.add_argument("--cli", default="auto", help="claude, codex, agy, pi, gemini, opencode, or auto")
    parser.add_argument("--name", help="bot display alias for single-bot mode")
    parser.add_argument("--cwd", default=os.getcwd(), help="working directory for CLI subprocesses")
    parser.add_argument("--state-dir", default=str(Path.home() / ".peers-bridge" / "cli-bridge"), help="daemon state directory")
    parser.add_argument("--model", default="", help="optional model passed to the CLI")
    parser.add_argument("--persona", default="", help="additional bot persona/system prompt")
    parser.add_argument("--summary", default="", help="peer summary shown on the hub")
    parser.add_argument("--auto-approve", action="store_true", help="explicitly allow CLI permission-bypass flags")
    parser.add_argument("--config", help="multi-bot host JSON config")
    parser.add_argument("--poll-interval", type=float, default=5.0, help="fallback poll interval seconds")
    parser.add_argument("--heartbeat-interval", type=float, default=30.0, help="heartbeat interval seconds")
    parser.add_argument("--cli-timeout", type=float, default=900.0, help="maximum seconds for one CLI turn")
    parser.add_argument("--doctor", action="store_true", help="check CLI binaries and hub connectivity")
    parser.add_argument("--setup-mcp", action="store_true", help="register peers-bridge MCP for this bot on startup before running the daemon")
    parser.add_argument("--setup-mcp-only", action="store_true", help="register peers-bridge MCP in the selected CLI and exit")
    parser.add_argument("--self-update", action="store_true", help="download and verify the latest cli_bridge.py from the hub")
    parser.add_argument("--version", action="version", version=f"%(prog)s {BRIDGE_VERSION}")
    return parser


def main(argv: list[str] | None = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)
    broker_url, broker_auth, _env_path = resolve_hub_settings(args)
    if _truthy(os.environ.get("PEERS_CLI_AUTO_APPROVE")):
        args.auto_approve = True

    if args.doctor:
        return run_doctor(broker_url, broker_auth)

    if not broker_url:
        parser.error("broker URL missing (use --broker-url, CLAUDE_PEERS_BROKER_URL, or a hub.env file)")

    if args.setup_mcp_only:
        state = StateStore(Path(args.state_dir).expanduser())
        peer_id = state.get_peer_id("single")
        return setup_mcp(args.cli, broker_url, broker_auth, peer_id=peer_id, alias=args.name or "", best_effort=False)

    if args.self_update and not args.config:
        # Single-mode handles this before starting the daemon so the flag also works
        # as a one-shot maintenance command.
        return run_single(args, broker_url, broker_auth)

    if args.config:
        return run_multi(args, broker_url, broker_auth)
    return run_single(args, broker_url, broker_auth)


if __name__ == "__main__":
    raise SystemExit(main())
