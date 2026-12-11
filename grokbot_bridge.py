#!/usr/bin/env python3
"""Grok Bot multi-agent bridge for peers-bridge.

Connects a single logged-in Grok Bot desktop/server Electron app (via localhost CDP,
default http://127.0.0.1:9223) as an `openbot-host` peer on the peers-bridge hub.
Unlike OpenBot (where each server has its own independent agents), Grok Bot syncs
all of a user's Bots across devices from one account, so a single Grok Bot terminal
host exposes every synced Bot as a selectable agent on the topology.

Usage:
  # 1) Launch Grok Bot with localhost-only CDP:
  #    grok-bot --remote-debugging-port=9223 --remote-debugging-address=127.0.0.1
  # 2) Check connection & discovered Bots:
  #    python3 grokbot_bridge.py --env-file ~/.config/peers-bridge/hub.env --check
  # 3) Run 24/7 bridge daemon:
  #    python3 grokbot_bridge.py --env-file ~/.config/peers-bridge/hub.env
"""

from __future__ import annotations

import argparse
import base64
import hashlib
import json
import mimetypes
import os
import py_compile
import re
import shutil
import signal
import sys
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
import uuid
from datetime import datetime, timezone
from pathlib import Path
from typing import Any, Callable

USER_AGENT = "peers-bridge-grokbot/1.0"
BRIDGE_VERSION = "0.8.13"
BRIDGE_ADAPTER = "grokbot_bridge.py"
DEFAULT_BROKER_URL = "http://127.0.0.1:7899"
DEFAULT_CDP_URL = "http://127.0.0.1:9223"
DEFAULT_HEARTBEAT_SEC = 20.0
DEFAULT_SAFETY_POLL_SEC = 15.0
DEFAULT_FOLLOWUP_POLL_SEC = 2.5
DEFAULT_AGENT_REFRESH_SEC = 60.0
DEFAULT_RESPONSE_TIMEOUT_SEC = 360.0
DEFAULT_STABLE_MS = 2500
AGENT_ID_PREFIX = "grokbot:"
INTERRUPT_CMD_RE = re.compile(r"^\s*(?:!중단|!멈춰|!stop|/stop|/cancel|/interrupt)\s*$", re.IGNORECASE)


def coalesce_grokbot_messages(
    messages: list[dict[str, Any]],
    default_to_id: str = "",
) -> list[dict[str, Any]]:
    """Merge consecutive non-interrupt messages targeting the same (to_id, from_id, room_id)."""
    coalesced: list[dict[str, Any]] = []
    for raw in messages:
        msg = dict(raw)
        text = str(msg.get("text") or "").strip()
        is_interrupt = bool(INTERRUPT_CMD_RE.match(text))
        if is_interrupt:
            coalesced.append(msg)
            continue
        key = (
            str(msg.get("to_id") or default_to_id),
            str(msg.get("from_id") or ""),
            str(msg.get("room_id") or ""),
        )
        if coalesced:
            prev = coalesced[-1]
            prev_text = str(prev.get("text") or "").strip()
            prev_is_interrupt = bool(INTERRUPT_CMD_RE.match(prev_text))
            prev_key = (
                str(prev.get("to_id") or default_to_id),
                str(prev.get("from_id") or ""),
                str(prev.get("room_id") or ""),
            )
            if not prev_is_interrupt and prev_key == key:
                prev["text"] = "\n\n".join(t for t in (prev_text, text) if t)
                prev["attachments"] = list(prev.get("attachments") or []) + list(msg.get("attachments") or [])
                ids = list(prev.get("coalesced_ids") or ([int(prev["id"])] if prev.get("id") is not None else []))
                if msg.get("id") is not None:
                    ids.append(int(msg["id"]))
                    prev["id"] = msg["id"]
                prev["coalesced_ids"] = ids
                if not prev.get("reply_to_text") and msg.get("reply_to_text"):
                    prev["reply_to_text"] = msg.get("reply_to_text")
                    prev["reply_to_alias"] = msg.get("reply_to_alias")
                continue
        msg["attachments"] = list(msg.get("attachments") or [])
        if msg.get("id") is not None:
            msg["coalesced_ids"] = [int(msg["id"])]
        coalesced.append(msg)
    return coalesced


def _normalize_auth(raw: str) -> str:
    val = (raw or "").strip()
    if not val:
        return ""
    if " " not in val and not val.lower().startswith("bearer "):
        return f"Bearer {val}"
    return val


def load_env_file(env_path: str | None = None) -> str | None:
    candidates: list[Path] = []
    if env_path:
        candidates.append(Path(env_path).expanduser())
    explicit = os.environ.get("PEERS_BRIDGE_ENV_FILE", "").strip()
    if explicit:
        candidates.append(Path(explicit).expanduser())
    candidates.extend([
        Path.home() / ".config" / "peers-bridge" / "hub.env",
        Path.home() / ".config" / "peers-bridge" / "grokbot.env",
        Path.home() / ".config" / "peers-bridge" / "openbot-mac.env",
        Path("/etc/openbot-peers-bridge.env"),
    ])
    for path in candidates:
        if not path.is_file():
            continue
        for raw in path.read_text(encoding="utf-8", errors="replace").splitlines():
            line = raw.strip()
            if not line or line.startswith("#") or "=" not in line:
                continue
            key, val = line.split("=", 1)
            key = key.strip()
            val = val.strip().strip('"').strip("'")
            if key and key not in os.environ:
                os.environ[key] = val
        return str(path)
    return None


def bot_name_to_agent_id(name: str) -> str:
    clean = " ".join(str(name or "").split()).strip()
    if re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9 .@_-]{0,48}", clean):
        slug = re.sub(r"[^A-Za-z0-9._-]+", "-", clean).strip("-")
        if slug:
            return f"grokbot-{slug}"[:60]
    digest = hashlib.sha1(clean.encode("utf-8")).hexdigest()[:8]
    return f"grokbot-{digest}"


def agent_id_to_bot_name(agent_id: str, agents: list[dict[str, str]] | None = None) -> str:
    val = str(agent_id or "").strip()
    if agents:
        for item in agents:
            if str(item.get("id") or "") == val and item.get("name"):
                return str(item["name"])
    if val.startswith(AGENT_ID_PREFIX):
        return val[len(AGENT_ID_PREFIX):].strip()
    return val


_ROW_KEY_ORDER_RE = re.compile(r"^t(\d+)s(\d+)(?:@\d+)?$")


def _parse_row_key_order(key: str) -> tuple[int, int] | None:
    match = _ROW_KEY_ORDER_RE.fullmatch(str(key or "").strip())
    if not match:
        return None
    return (int(match.group(1)), int(match.group(2)))


def _max_row_key_order(rows: list[dict[str, Any]]) -> tuple[int, int] | None:
    best: tuple[int, int] | None = None
    for row in rows or []:
        parsed = _parse_row_key_order(str(row.get("key") or ""))
        if parsed is not None and (best is None or parsed > best):
            best = parsed
    return best


def _row_idx(row: dict[str, Any]) -> int:
    try:
        return int(row.get("idx", -1))
    except (TypeError, ValueError):
        return -1


def _select_new_assistant_rows(
    assistants: list[dict[str, Any]],
    *,
    before_keys: set[str] | list[str] | tuple[str, ...],
    max_key_before: tuple[int, int] | None,
    max_idx_before: int,
    sent_user_idx: int | None = None,
) -> list[dict[str, Any]]:
    before = {str(k) for k in (before_keys or set())}
    selected: list[dict[str, Any]] = []
    for row in assistants or []:
        key = str(row.get("key") or "")
        if key in before:
            continue
        idx = _row_idx(row)
        key_order = _parse_row_key_order(key)
        if key_order is not None and max_key_before is not None:
            if key_order > max_key_before:
                selected.append(row)
            continue
        if sent_user_idx is not None and idx > sent_user_idx:
            selected.append(row)
            continue
        if idx > max_idx_before:
            selected.append(row)
    return selected


class TranscriptSnapshot(tuple):
    def __new__(
        cls,
        max_idx: int,
        assistants: list[dict[str, Any]],
        busy: bool,
        busy_label: str,
        user_reactions: list[dict[str, Any]],
        *,
        max_user_idx: int = -1,
        users: list[dict[str, Any]] | None = None,
        row_keys: list[dict[str, Any]] | None = None,
    ):
        obj = super().__new__(cls, (int(max_idx), list(assistants), bool(busy), str(busy_label or ""), list(user_reactions or [])))
        obj.max_user_idx = int(max_user_idx)
        obj.users = list(users or [])
        obj.row_keys = list(row_keys or [])
        return obj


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

    def _add(path: Path) -> None:
        expanded = path.expanduser()
        if expanded not in seen:
            seen.add(expanded)
            targets.append(expanded)

    if extra_paths is not None:
        for path in extra_paths:
            _add(path)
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
    target.parent.mkdir(parents=True, exist_ok=True)
    tmp = target.with_name(f".{target.name}.tmp.{os.getpid()}")
    cfile = tmp.with_name(tmp.name + ".pyc")
    try:
        tmp.write_bytes(data)
        if verify_python:
            py_compile.compile(str(tmp), cfile=str(cfile), doraise=True)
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
    finally:
        try:
            cfile.unlink(missing_ok=True)
        except OSError:
            pass


def self_update_from_hub(
    broker_url: str,
    broker_auth: str | None,
    *,
    force: bool = False,
    sync_skill: bool = True,
    target_path: str | Path | None = None,
    skill_paths: list[Path] | None = None,
) -> dict[str, Any]:
    """Download the latest bridge script and peers skill from the hub after SHA-256 and Python syntax verification."""
    base = broker_url.rstrip("/")
    headers = {"User-Agent": USER_AGENT}
    auth_header = _normalize_auth(broker_auth or "")
    if auth_header:
        headers["Authorization"] = auth_header

    manifest_req = urllib.request.Request(f"{base}/api/bundle/manifest", headers=headers, method="GET")
    with urllib.request.urlopen(manifest_req, timeout=15.0) as resp:
        manifest = json.loads(resp.read().decode("utf-8"))
    hub_version = str(manifest.get("version") or "")
    files = manifest.get("files") if isinstance(manifest.get("files"), dict) else {}

    def _fetch(name: str) -> bytes:
        req = urllib.request.Request(
            f"{base}/api/bundle/{urllib.parse.quote(name, safe='')}",
            headers=headers,
            method="GET",
        )
        with urllib.request.urlopen(req, timeout=20.0) as resp:
            return resp.read()

    result: dict[str, Any] = {
        "ok": True,
        "current_version": BRIDGE_VERSION,
        "hub_version": hub_version,
        "script_updated": False,
        "updated": [],
        "skipped": [],
    }
    script_target = Path(target_path or Path(__file__)).expanduser().resolve()
    entry = files.get(BRIDGE_ADAPTER)
    if isinstance(entry, dict):
        want_sha = str(entry.get("sha256") or "")
        cur_sha = _file_sha256(script_target)
        if not force and _is_git_checkout(script_target):
            result["skipped"].append({"path": str(script_target), "reason": "git_checkout"})
        elif want_sha and cur_sha == want_sha and not force:
            result["skipped"].append({"path": str(script_target), "reason": "up_to_date"})
        else:
            raw = _fetch(BRIDGE_ADAPTER)
            _atomic_write_verified(script_target, raw, expected_sha256=want_sha, verify_python=True)
            result["script_updated"] = True
            result["updated"].append({"path": str(script_target), "file": BRIDGE_ADAPTER, "sha256": want_sha})

    skill_entry = files.get("SKILL.md")
    if sync_skill and isinstance(skill_entry, dict):
        want_sha = str(skill_entry.get("sha256") or "")
        raw_skill: bytes | None = None
        for skill_path in _discover_skill_targets(skill_paths):
            resolved = skill_path.expanduser().resolve() if skill_path.exists() else skill_path.expanduser()
            if not force and _is_git_checkout(resolved):
                result["skipped"].append({"path": str(resolved), "reason": "git_checkout"})
                continue
            if want_sha and _file_sha256(resolved) == want_sha and not force:
                result["skipped"].append({"path": str(resolved), "reason": "up_to_date"})
                continue
            if raw_skill is None:
                raw_skill = _fetch("SKILL.md")
            _atomic_write_verified(resolved, raw_skill, expected_sha256=want_sha, verify_python=False)
            result["updated"].append({"path": str(resolved), "file": "SKILL.md", "sha256": want_sha})

    return result


class HubClient:
    def __init__(self, broker_url: str, auth: str) -> None:
        self.broker_url = broker_url.rstrip("/")
        self.auth = _normalize_auth(auth)

    def _headers(self, content_type: str | None = "application/json") -> dict[str, str]:
        h: dict[str, str] = {"User-Agent": USER_AGENT}
        if self.auth:
            h["Authorization"] = self.auth
        if content_type:
            h["Content-Type"] = content_type
        return h

    def post_json(self, path: str, payload: dict[str, Any], timeout: float = 15.0) -> dict[str, Any]:
        req = urllib.request.Request(
            f"{self.broker_url}{path}",
            data=json.dumps(payload).encode("utf-8"),
            headers=self._headers("application/json"),
            method="POST",
        )
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            raw = resp.read().decode("utf-8")
            return json.loads(raw) if raw.strip() else {}

    def download_attachment(self, attachment_id: str, dest_path: Path, timeout: float = 120.0) -> int:
        dest_path.parent.mkdir(parents=True, exist_ok=True)
        url = f"{self.broker_url}/attachments/{urllib.parse.quote(attachment_id, safe='')}"
        req = urllib.request.Request(url, headers=self._headers(None), method="GET")
        tmp = dest_path.with_name(dest_path.name + f".part-{uuid.uuid4().hex[:8]}")
        written = 0
        try:
            with urllib.request.urlopen(req, timeout=timeout) as resp, tmp.open("wb") as fh:
                while True:
                    chunk = resp.read(262144)
                    if not chunk:
                        break
                    fh.write(chunk)
                    written += len(chunk)
            os.replace(tmp, dest_path)
            return written
        except Exception:
            try:
                tmp.unlink(missing_ok=True)
            except OSError:
                pass
            raise

    def upload_attachment_bytes(
        self,
        data: bytes,
        filename: str,
        mime: str = "application/octet-stream",
        from_id: str | None = None,
        timeout: float = 120.0,
    ) -> dict[str, Any]:
        boundary = f"----PeersGrokBoundary{uuid.uuid4().hex}"
        safe_name = re.sub(r'[\r\n"/\\]+', "_", filename or "media.bin").strip() or "media.bin"
        parts: list[bytes] = []
        if from_id:
            parts.append(
                f"--{boundary}\r\n"
                f'Content-Disposition: form-data; name="from_id"\r\n\r\n'
                f"{from_id}\r\n".encode("utf-8")
            )
        parts.append(
            f"--{boundary}\r\n"
            f'Content-Disposition: form-data; name="file"; filename="{safe_name}"\r\n'
            f"Content-Type: {mime or 'application/octet-stream'}\r\n\r\n".encode("utf-8")
            + data
            + b"\r\n"
        )
        parts.append(f"--{boundary}--\r\n".encode("utf-8"))
        body = b"".join(parts)
        headers = self._headers(f"multipart/form-data; boundary={boundary}")
        headers["Content-Length"] = str(len(body))
        req = urllib.request.Request(
            f"{self.broker_url}/api/attachments",
            data=body,
            headers=headers,
            method="POST",
        )
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            raw = resp.read().decode("utf-8")
            return json.loads(raw) if raw.strip() else {}


class GrokBotCdpClient:
    """Thread-affine Playwright CDP driver for a running Grok Bot Electron app."""

    def __init__(
        self,
        cdp_url: str = DEFAULT_CDP_URL,
        response_timeout_sec: float = DEFAULT_RESPONSE_TIMEOUT_SEC,
        stable_ms: int = DEFAULT_STABLE_MS,
    ) -> None:
        self.cdp_url = cdp_url.rstrip("/")
        self.response_timeout_sec = response_timeout_sec
        self.stable_ms = stable_ms
        self._pw: Any = None
        self._browser: Any = None
        self.last_reply_was_reaction: bool = False
        self.last_interrupted: bool = False
        self.last_delivered_keys: list[str] = []
        self.last_before_keys: list[str] = []

    def close(self) -> None:
        try:
            if self._browser is not None:
                self._browser.close()
        except Exception:
            pass
        try:
            if self._pw is not None:
                self._pw.stop()
        except Exception:
            pass
        self._browser = None
        self._pw = None

    def _get_page(self) -> Any:
        from playwright.sync_api import sync_playwright

        if self._browser is not None:
            try:
                if self._browser.contexts and self._browser.contexts[0].pages:
                    page = self._browser.contexts[0].pages[0]
                    if not page.is_closed():
                        return page
            except Exception:
                self.close()
        self._pw = sync_playwright().start()
        self._browser = self._pw.chromium.connect_over_cdp(self.cdp_url)
        for ctx in self._browser.contexts:
            for page in ctx.pages:
                if not page.is_closed() and ("Grok Bot" in (page.title() or "") or "renderer/index.html" in (page.url or "")):
                    return page
        if self._browser.contexts and self._browser.contexts[0].pages:
            return self._browser.contexts[0].pages[0]
        raise RuntimeError(f"No Grok Bot page found at {self.cdp_url}")

    def _locate_composer(self, page: Any) -> Any:
        """Find the real bottom Prompt composer, never an inline 'Your own answer' textarea."""
        for sel in (
            'div[role="textbox"][aria-label="Prompt"]:visible',
            'div[contenteditable="true"][role="textbox"]:visible',
            'textarea:not([disabled]):not([aria-label="Your own answer"]):visible',
        ):
            loc = page.locator(sel)
            try:
                if loc.count() > 0:
                    return loc.last
            except Exception:
                continue
        loc = page.locator('div[role="textbox"][aria-label="Prompt"]')
        return getattr(loc, "last", loc.first)

    def check_ready(self) -> tuple[bool, str, list[dict[str, str]]]:
        page = self._get_page()
        bots = self.list_bots()
        has_prompt = bool(page.evaluate(
            r"""() => {
              const sels = [
                'div[role="textbox"][aria-label="Prompt"]',
                'div[contenteditable="true"][role="textbox"]',
                'textarea:not([disabled]):not([aria-label="Your own answer"])'
              ];
              for (const sel of sels) {
                for (const el of document.querySelectorAll(sel)) {
                  const r = el.getBoundingClientRect();
                  const cs = getComputedStyle(el);
                  if (r.width > 0 && r.height > 0 && cs.display !== 'none' && cs.visibility !== 'hidden') return true;
                }
              }
              return false;
            }"""
        ))
        if not bots and not has_prompt:
            return False, "Grok Bot app is not signed in (no bots or prompt visible)", []
        return True, f"Grok Bot connected via {self.cdp_url} ({len(bots)} bots)", bots

    def list_bots(self) -> list[dict[str, str]]:
        page = self._get_page()
        names: list[str] = page.evaluate(
            """() => {
              const out = [];
              const seen = new Set();
              const add = (n) => {
                const clean = (n || '').replace(/\\s+/g, ' ').trim();
                if (clean && !seen.has(clean)) { seen.add(clean); out.push(clean); }
              };
              const mainBtn = document.querySelector('button[aria-label*="Main Bot"]');
              if (mainBtn) {
                const raw = (mainBtn.getAttribute('aria-label') || '').split(',')[0].trim();
                add(raw || 'Grok Bot');
              }
              for (const item of document.querySelectorAll('div[role="listitem"]')) {
                const btn = item.querySelector('button[aria-label]');
                if (!btn) continue;
                const label = (btn.getAttribute('aria-label') || '').trim();
                if (label) add(label);
              }
              return out;
            }"""
        ) or []
        return [{"id": bot_name_to_agent_id(n), "name": n} for n in names if str(n).strip()]

    def select_bot(self, bot_name: str) -> None:
        page = self._get_page()
        target = (bot_name or "Grok Bot").strip()
        clicked = page.evaluate(
            """(name) => {
              const norm = (s) => (s || '').replace(/\\s+/g, ' ').trim();
              const want = norm(name).toLowerCase();
              const mainBtn = document.querySelector('button[aria-label*="Main Bot"]');
              if (mainBtn) {
                const mainName = norm((mainBtn.getAttribute('aria-label') || '').split(',')[0]);
                if (want === 'grok bot' || want === mainName.toLowerCase()) {
                  mainBtn.click();
                  return true;
                }
              }
              for (const item of document.querySelectorAll('div[role="listitem"]')) {
                const btn = item.querySelector('button[aria-label]');
                if (!btn) continue;
                if (norm(btn.getAttribute('aria-label')).toLowerCase() === want) {
                  btn.scrollIntoView({ block: 'center' });
                  btn.click();
                  return true;
                }
              }
              return false;
            }""",
            target,
        )
        if not clicked:
            raise RuntimeError(f"Grok Bot '{target}' not found in sidebar")
        # Wait briefly for conversation view to settle
        deadline = time.monotonic() + 4.0
        while time.monotonic() < deadline:
            cur = page.evaluate(
                """() => {
                  const h = document.querySelector('.sand-chat-header__name, header [role="heading"]');
                  return h ? (h.innerText || '').trim() : '';
                }"""
            )
            if cur and cur.strip().lower() == target.lower():
                break
            time.sleep(0.15)
        time.sleep(0.35)

    def _snapshot_transcript(self) -> TranscriptSnapshot:
        page = self._get_page()
        data = page.evaluate(
            r"""() => {
              const log = document.querySelector('div[role="log"][aria-label="Conversation transcript"]');
              if (log) log.scrollTop = log.scrollHeight;
              const IGNORE_BTN = /^(?:copy|복사|copy table|표 복사|copy options|복사 옵션|download csv|csv 다운로드|retry|다시 시도|share|공유|like|dislike|좋아요|싫어요|edit|편집|delete|삭제|more|더 보기|close|닫기|stop|중지|cancel|취소|composer actions|start voice input|start voice chat|terminal\s+ran\s+\d+\s+commands?)$/i;
              const cleanTableCell = (cell) => (cell.innerText || cell.textContent || '')
                .replace(/[\r\n\t]+/g, ' ')
                .replace(/ {2,}/g, ' ')
                .trim()
                .replace(/\|/g, '\\|');
              const tableToGfm = (table) => {
                const rows = [...table.querySelectorAll('tr')]
                  .map((tr) => [...tr.querySelectorAll('th,td')].map(cleanTableCell))
                  .filter((cells) => cells.length > 0);
                const colCount = Math.max(0, ...rows.map((cells) => cells.length));
                if (!colCount) return '';
                const normalized = rows.map((cells) => {
                  const out = cells.slice(0, colCount);
                  while (out.length < colCount) out.push('');
                  return out;
                });
                const line = (cells) => '| ' + cells.join(' | ') + ' |';
                const header = normalized[0];
                const lines = [line(header), '| ' + header.map(() => '---').join(' | ') + ' |'];
                for (const cells of normalized.slice(1)) lines.push(line(cells));
                return lines.join('\n');
              };
              const convertTablesToGfm = (root) => {
                for (const table of [...root.querySelectorAll('table')]) {
                  const markdown = tableToGfm(table);
                  const pre = document.createElement('pre');
                  pre.style.cssText = 'white-space:pre-wrap;margin:0;';
                  pre.textContent = markdown ? '\n\n' + markdown + '\n\n' : '';
                  table.replaceWith(pre);
                }
              };
              const rows = [...document.querySelectorAll('div.sand-virtual-transcript__row[role="article"]')];
              let maxIdx = -1;
              let maxUserIdx = -1;
              const assistants = [];
              const users = [];
              const rowKeys = [];
              const userReactions = [];
              for (const row of rows) {
                const idx = parseInt(row.getAttribute('data-index') || '-1', 10);
                const key = row.getAttribute('data-row-key') || String(idx);
                rowKeys.push({ idx, key });
                if (Number.isFinite(idx) && idx > maxIdx) maxIdx = idx;
                if (row.getAttribute('data-role') === 'user') {
                  if (Number.isFinite(idx) && idx > maxUserIdx) maxUserIdx = idx;
                  users.push({ idx, key });
                  const emojis = [];
                  for (const rb of row.querySelectorAll('button[aria-label*="reacted with" i]')) {
                    const aria = (rb.getAttribute('aria-label') || '').trim();
                    const m = /reacted with\s+(.+)$/i.exec(aria);
                    const emoji = (m ? m[1] : (rb.innerText || rb.textContent || '')).trim();
                    if (emoji && !emojis.includes(emoji)) emojis.push(emoji);
                  }
                  if (emojis.length) userReactions.push({ idx, key, emojis });
                  continue;
                }
                if (row.querySelector('.sand-activity-mark, .sand-activity-slot') && !row.querySelector('.sand-message-prose, video, img, audio')) continue;
                const block = row.querySelector('.sand-message-block') || row;
                // Extract media attachments (<video>, <img>, <audio>) inside assistant message block
                const media = [];
                const seenMedia = new Set();
                const addMedia = (kind, rawSrc, alt) => {
                  const src = (rawSrc || '').trim();
                  if (!src || seenMedia.has(src)) return;
                  if (/^(?:sand-avatar|sand-favicon):/i.test(src)) return;
                  if (/^data:image\/svg/i.test(src)) return;
                  seenMedia.add(src);
                  media.push({ kind, src, alt: (alt || '').trim() });
                };
                for (const v of block.querySelectorAll('video')) {
                  const s = v.getAttribute('src') || v.currentSrc || (v.querySelector('source') && v.querySelector('source').getAttribute('src')) || '';
                  addMedia('video', s, v.getAttribute('title') || '');
                }
                for (const im of block.querySelectorAll('img')) {
                  const s = im.getAttribute('src') || im.currentSrc || '';
                  const w = im.naturalWidth || im.getBoundingClientRect().width || 0;
                  const h = im.naturalHeight || im.getBoundingClientRect().height || 0;
                  if (w > 0 && h > 0 && w < 36 && h < 36) continue;
                  addMedia('image', s, im.getAttribute('alt') || '');
                }
                for (const au of block.querySelectorAll('audio')) {
                  const s = au.getAttribute('src') || au.currentSrc || (au.querySelector('source') && au.querySelector('source').getAttribute('src')) || '';
                  addMedia('audio', s, au.getAttribute('title') || '');
                }
                // Extract visible choice buttons inside assistant block (never media thumb / duration buttons like "0:41")
                const DURATION_RE = /^\d{1,2}:\d{2}(?::\d{2})?$/;
                const choices = [];
                const seen = new Set();
                const removeIdx = new Set();
                const allBtns = [...block.querySelectorAll('button')];
                allBtns.forEach((btn, i) => {
                  const lbl = (btn.innerText || btn.textContent || '').replace(/\s+/g, ' ').trim();
                  const hasMediaChild = Boolean(btn.querySelector('video, img, audio, .sand-video-thumb__poster'));
                  if (hasMediaChild || DURATION_RE.test(lbl) || !lbl || IGNORE_BTN.test(lbl)) { removeIdx.add(i); return; }
                  const r = btn.getBoundingClientRect();
                  const cs = getComputedStyle(btn);
                  if (!btn.disabled && r.width > 0 && r.height > 0 && cs.display !== 'none' && cs.visibility !== 'hidden' && lbl.length <= 100 && !seen.has(lbl)) {
                    seen.add(lbl);
                    choices.push(lbl);
                    removeIdx.add(i);
                  }
                });
                let body = '';
                {
                  const host = document.createElement('div');
                  host.style.cssText = 'opacity:0;pointer-events:none;position:fixed;left:-99999px;top:0;';
                  const clone = block.cloneNode(true);
                  if (removeIdx.size) {
                    const cloneBtns = [...clone.querySelectorAll('button')];
                    for (const i of removeIdx) if (cloneBtns[i]) cloneBtns[i].remove();
                  }
                  clone.querySelectorAll('time, [data-find-skip], [hidden], .sand-activity-slot, .sand-activity-mark, .sand-video-thumb__duration, video, audio').forEach(n => n.remove());
                  host.appendChild(clone);
                  document.body.appendChild(host);
                  convertTablesToGfm(clone);
                  try { body = (clone.innerText || clone.textContent || '').trim(); } finally { host.remove(); }
                }
                if (media.length && DURATION_RE.test(body)) body = '';
                let finalText = body;
                if (choices.length && choices.length <= 8) {
                  const choiceBlock = '[선택지]\n' + choices.map(c => '- ' + c).join('\n');
                  finalText = body ? body + '\n\n' + choiceBlock : choiceBlock;
                }
                if (finalText || media.length) assistants.push({ idx, key, text: finalText, media });
              }
              assistants.sort((a, b) => a.idx - b.idx);
              userReactions.sort((a, b) => a.idx - b.idx);
              // Busy detection:
              // 1) Grok Bot renders .sand-activity-slot / .sand-activity-mark / .sand-shimmer-text
              //    while thinking or executing tools (even after posting an interim status bubble).
              // 2) Fallback: visible Stop / Cancel generation button in composer area.
              const isVisible = (el) => {
                const r = el.getBoundingClientRect();
                if (r.width <= 0 || r.height <= 0 || r.x < 240) return false;
                const cs = getComputedStyle(el);
                return cs.display !== 'none' && cs.visibility !== 'hidden' && parseFloat(cs.opacity) > 0.05;
              };
              let busy = false;
              let busyLabel = '';
              for (const el of document.querySelectorAll('.sand-activity-mark, .sand-activity-slot, .sand-shimmer-text')) {
                if (!isVisible(el)) continue;
                busy = true;
                const lblEl = el.querySelector?.('.sand-activity-mark__label, .sand-shimmer-text') || el;
                const txt = (lblEl.innerText || lblEl.textContent || '').replace(/\s+/g, ' ').trim();
                if (txt && !busyLabel) busyLabel = txt;
              }
              if (!busy) {
                for (const b of document.querySelectorAll('button[aria-label*="Stop" i], button[aria-label*="Cancel" i], button[aria-label*="중지"]')) {
                  if (b.disabled) continue;
                  const cs = getComputedStyle(b);
                  if (isVisible(b) && cs.pointerEvents !== 'none') {
                    busy = true;
                    break;
                  }
                }
              }
              return { maxIdx, assistants, busy, busyLabel, userReactions, maxUserIdx, users, rowKeys };
            }"""
        )
        return TranscriptSnapshot(
            int(data["maxIdx"]),
            list(data["assistants"]),
            bool(data["busy"]),
            str(data.get("busyLabel") or ""),
            list(data.get("userReactions") or []),
            max_user_idx=int(data.get("maxUserIdx", -1)),
            users=list(data.get("users") or []),
            row_keys=list(data.get("rowKeys") or []),
        )

    def get_active_bot_name(self) -> str:
        page = self._get_page()
        name = page.evaluate(
            """() => {
              const h = document.querySelector('.sand-chat-header__name, header [role="heading"]');
              return h ? (h.innerText || '').replace(/\\s+/g, ' ').trim() : '';
            }"""
        )
        return str(name or "").strip() or "Grok Bot"

    def snapshot_active_bot(self) -> tuple[str, list[dict[str, Any]], bool, str]:
        """Lightweight read-only snapshot of the currently visible Grok Bot chat."""
        bot_name = self.get_active_bot_name()
        snap = self._snapshot_transcript()
        return bot_name, list(snap[1]), bool(snap[2]), str(snap[3] or "")

    def fetch_media_bytes(self, src: str, fallback_kind: str = "image") -> tuple[bytes, str, str]:
        """Download sand-media://, blob:, data:, or http(s):// media via CDP Network.loadNetworkResource."""
        if src.startswith("data:"):
            header, _, b64 = src.partition(",")
            mime = header[5:].split(";")[0] or "application/octet-stream"
            data = base64.b64decode(b64) if ";base64" in header else urllib.parse.unquote_to_bytes(b64)
            ext = mimetypes.guess_extension(mime) or (".mp4" if fallback_kind == "video" else ".png")
            return data, f"grokbot-media{ext}", mime

        page = self._get_page()
        cdp = page.context.new_cdp_session(page)
        stream_handle = None
        try:
            frame_id = cdp.send("Page.getFrameTree")["frameTree"]["frame"]["id"]
            res = cdp.send(
                "Network.loadNetworkResource",
                {
                    "frameId": frame_id,
                    "url": src,
                    "options": {"disableCache": False, "includeCredentials": True},
                },
            )
            resource = res.get("resource") or {}
            if not resource.get("success") or not resource.get("stream"):
                raise RuntimeError(f"CDP loadNetworkResource failed for {src[:80]}: {resource}")
            stream_handle = resource["stream"]
            headers = {str(k).lower(): str(v) for k, v in (resource.get("headers") or {}).items()}
            mime = headers.get("content-type", "").split(";")[0].strip()
            chunks: list[bytes] = []
            total = 0
            max_bytes = 95 * 1024 * 1024
            while True:
                part = cdp.send("IO.read", {"handle": stream_handle, "size": 1048576})
                raw_chunk = part.get("data") or ""
                if raw_chunk:
                    chunk_bytes = (
                        base64.b64decode(raw_chunk)
                        if part.get("base64Encoded")
                        else raw_chunk.encode("latin1")
                    )
                    total += len(chunk_bytes)
                    if total > max_bytes:
                        raise RuntimeError(f"Media exceeds 95MB bridge cap ({total} bytes)")
                    chunks.append(chunk_bytes)
                if part.get("eof"):
                    break
            data = b"".join(chunks)
            parsed = urllib.parse.urlparse(src)
            decoded_path = urllib.parse.unquote(parsed.path or "")
            base = os.path.basename(decoded_path.rstrip("/"))
            if not mime:
                mime = mimetypes.guess_type(base)[0] or (
                    "video/mp4" if fallback_kind == "video" else ("audio/mpeg" if fallback_kind == "audio" else "image/png")
                )
            if not base or "." not in base:
                ext = mimetypes.guess_extension(mime) or (
                    ".mp4" if fallback_kind == "video" else (".mp3" if fallback_kind == "audio" else ".png")
                )
                base = f"grokbot-{hashlib.sha1(src.encode('utf-8')).hexdigest()[:10]}{ext}"
            return data, base, mime
        finally:
            if stream_handle:
                try:
                    cdp.send("IO.close", {"handle": stream_handle})
                except Exception:
                    pass
            try:
                cdp.detach()
            except Exception:
                pass

    def interrupt(self) -> bool:
        """Safely click visible Stop/Cancel button on Grok page or press Escape."""
        try:
            page = self._get_page()
        except Exception:
            return False
        stop_selectors = (
            'button[aria-label*="Stop" i]',
            'button[aria-label*="Cancel" i]',
            'button[aria-label*="중지"]',
            'button[aria-label*="중단"]',
            'button:has-text("Stop")',
            'button:has-text("중단")',
        )
        for sel in stop_selectors:
            try:
                loc = page.locator(sel)
                cnt = loc.count() if hasattr(loc, "count") else 1
                if cnt <= 0:
                    continue
                btn = loc.first if hasattr(loc, "first") else loc
                if hasattr(btn, "is_visible") and not btn.is_visible():
                    continue
                try:
                    btn.click(timeout=2000)
                except TypeError:
                    btn.click()
                return True
            except Exception:
                continue
        try:
            page.keyboard.press("Escape")
            return True
        except Exception:
            return False

    def send_and_wait(
        self,
        bot_name: str,
        prompt_text: str,
        on_progress: Callable[[str], None] | None = None,
        on_bubble: Callable[[str, str, list[dict[str, Any]]], None] | None = None,
        file_paths: list[str] | None = None,
        interrupt_event: threading.Event | None = None,
    ) -> tuple[str, list[dict[str, Any]]]:
        page = self._get_page()
        self.select_bot(bot_name)
        self.last_reply_was_reaction = False
        self.last_interrupted = False
        self.last_delivered_keys = []
        self.last_before_keys = []
        if interrupt_event is not None and interrupt_event.is_set():
            self.last_interrupted = True
            self.interrupt()
            return "", []
        snap0 = self._snapshot_transcript()
        max_idx_before = snap0[0]
        before_assistants = snap0[1]
        before_keys = {a["key"] for a in before_assistants}
        before_users = list(getattr(snap0, "users", []) or [])
        before_user_keys = {str(u.get("key") or "") for u in before_users}
        max_user_idx_before = int(getattr(snap0, "max_user_idx", -1) or -1)
        before_row_keys = list(getattr(snap0, "row_keys", []) or []) or (list(before_assistants) + before_users)
        max_key_before = _max_row_key_order(before_row_keys)
        self.last_before_keys = [str(a["key"]) for a in before_assistants]

        if file_paths:
            existing_files = [p for p in file_paths if os.path.isfile(p)]
            if existing_files:
                try:
                    file_input = page.locator('input.sand-prompt-file-input[type="file"], input[type="file"]').first
                    file_input.set_input_files(existing_files, timeout=5000)
                    time.sleep(0.6)
                except Exception as exc:
                    print(f"[grokbot-cdp] set_input_files failed: {exc}", file=sys.stderr, flush=True)

        composer = self._locate_composer(page)
        composer.click(timeout=5000)
        page.keyboard.insert_text(prompt_text)
        time.sleep(0.15)
        page.keyboard.press("Enter")

        if on_progress:
            on_progress(f"{bot_name} 응답 생성 중…")

        deadline = time.monotonic() + self.response_timeout_sec
        stable_sec = max(self.stable_ms / 1000.0, 2.5)
        post_busy_grace_sec = 2.4
        last_joined = ""
        last_change = time.monotonic()
        last_reaction = ""
        last_reaction_change = 0.0
        last_busy_at = 0.0
        last_progress_label = ""
        saw_busy = False
        row_state: dict[str, tuple[str, float, int]] = {}  # key -> (sig, last_changed_mono, idx)
        streamed_keys: set[str] = set()
        latest_new_rows: list[dict[str, Any]] = []

        def _row_sig(row: dict[str, Any]) -> str:
            txt = str(row.get("text") or "").strip()
            med = [str(m.get("src") or "") for m in (row.get("media") or [])]
            return f"{txt}|{'|'.join(med)}"

        def _flush_remaining(rows: list[dict[str, Any]]) -> None:
            if on_bubble:
                for row in rows:
                    k = str(row["key"])
                    txt = str(row.get("text") or "").strip()
                    med = list(row.get("media") or [])
                    if (txt or med) and k not in streamed_keys:
                        streamed_keys.add(k)
                        on_bubble(k, txt, med)
            self.last_delivered_keys = [
                str(r["key"])
                for r in rows
                if str(r.get("text") or "").strip() or list(r.get("media") or [])
            ]

        def _collect_all_media(rows: list[dict[str, Any]]) -> list[dict[str, Any]]:
            out_m: list[dict[str, Any]] = []
            for r in rows:
                out_m.extend(list(r.get("media") or []))
            return out_m

        sent_user_idx: int | None = None

        def _select_new_user_rows(users: list[dict[str, Any]]) -> list[dict[str, Any]]:
            selected: list[dict[str, Any]] = []
            for row in users or []:
                key = str(row.get("key") or "")
                if not key or key in before_user_keys:
                    continue
                idx = _row_idx(row)
                key_order = _parse_row_key_order(key)
                if key_order is not None and max_key_before is not None:
                    if key_order > max_key_before:
                        selected.append(row)
                    continue
                if idx > max_user_idx_before or idx > max_idx_before:
                    selected.append(row)
            return selected

        def _is_new_user_reaction(row: dict[str, Any], new_user_keys: set[str]) -> bool:
            key = str(row.get("key") or "")
            if key in before_user_keys:
                return False
            if key and key in new_user_keys:
                return True
            key_order = _parse_row_key_order(key)
            if key_order is not None and max_key_before is not None:
                return key_order > max_key_before
            idx = _row_idx(row)
            if sent_user_idx is not None and idx == sent_user_idx:
                return True
            return idx > max_idx_before

        while time.monotonic() < deadline:
            if interrupt_event is not None:
                if interrupt_event.wait(0.8):
                    self.last_interrupted = True
                    self.interrupt()
                    _flush_remaining(latest_new_rows)
                    partial_text = "\n\n".join(
                        str(a.get("text") or "").strip()
                        for a in latest_new_rows
                        if str(a.get("text") or "").strip()
                    ).strip()
                    return partial_text, _collect_all_media(latest_new_rows)
            else:
                time.sleep(0.8)
            snap = self._snapshot_transcript()
            if interrupt_event is not None and interrupt_event.is_set():
                self.last_interrupted = True
                self.interrupt()
                _flush_remaining(latest_new_rows)
                partial_text = "\n\n".join(
                    str(a.get("text") or "").strip()
                    for a in latest_new_rows
                    if str(a.get("text") or "").strip()
                ).strip()
                return partial_text, _collect_all_media(latest_new_rows)
            assistants = snap[1]
            busy = snap[2]
            busy_label = snap[3]
            user_reactions = snap[4] if len(snap) > 4 else []
            now = time.monotonic()
            if busy:
                saw_busy = True
                last_busy_at = now
                if on_progress:
                    detail = f"{bot_name}: {busy_label}" if busy_label else f"{bot_name} 작업 실행 중…"
                    if detail != last_progress_label:
                        last_progress_label = detail
                        on_progress(detail)
            users = list(getattr(snap, "users", []) or [])
            new_user_rows = _select_new_user_rows(users)
            new_user_keys = {str(u.get("key") or "") for u in new_user_rows}
            if new_user_rows:
                sent_user_idx = max(_row_idx(u) for u in new_user_rows)
            new_rows = _select_new_assistant_rows(
                assistants,
                before_keys=before_keys,
                max_key_before=max_key_before,
                max_idx_before=max_idx_before,
                sent_user_idx=sent_user_idx,
            )
            latest_new_rows = new_rows
            for row in new_rows:
                k = str(row["key"])
                sig = _row_sig(row)
                if sig == "|":
                    continue
                prev = row_state.get(k)
                if prev is None or prev[0] != sig:
                    row_state[k] = (sig, now, int(row["idx"]))

            # Stream finalized bubbles incrementally as Grok Bot emits multi-step progress updates.
            if on_bubble and new_rows:
                max_new_idx = max(int(r["idx"]) for r in new_rows)
                for row in new_rows:
                    k = str(row["key"])
                    if k in streamed_keys:
                        continue
                    state = row_state.get(k)
                    if not state:
                        continue
                    _sig, changed_at, r_idx = state
                    has_newer = r_idx < max_new_idx
                    elapsed = now - changed_at
                    if (has_newer and elapsed >= 1.0) or (busy and elapsed >= stable_sec):
                        streamed_keys.add(k)
                        on_bubble(k, str(row.get("text") or "").strip(), list(row.get("media") or []))

            joined_sigs = "\n\n".join(_row_sig(a) for a in new_rows if _row_sig(a) != "|").strip()
            joined_text = "\n\n".join(str(a.get("text") or "").strip() for a in new_rows if str(a.get("text") or "").strip()).strip()
            if joined_sigs and joined_sigs != last_joined:
                last_joined = joined_sigs
                last_change = now
                if on_progress and not busy:
                    detail = f"{bot_name} 응답 작성 중…"
                    if detail != last_progress_label:
                        last_progress_label = detail
                        on_progress(detail)
                continue
            new_rx = [
                " ".join(r.get("emojis") or [])
                for r in user_reactions
                if r.get("emojis") and _is_new_user_reaction(r, new_user_keys)
            ]
            rx_text = " ".join(x for x in new_rx if x).strip()
            if rx_text and rx_text != last_reaction:
                last_reaction = rx_text
                last_reaction_change = now
            if busy:
                continue
            quiet_after_busy = (now - last_busy_at) if saw_busy else stable_sec
            if last_joined:
                if (now - last_change) >= stable_sec and quiet_after_busy >= post_busy_grace_sec:
                    _flush_remaining(new_rows)
                    return joined_text, _collect_all_media(new_rows)
            elif last_reaction:
                if (now - last_reaction_change) >= stable_sec and quiet_after_busy >= post_busy_grace_sec:
                    self.last_reply_was_reaction = True
                    return last_reaction, []

        if last_joined:
            _flush_remaining(latest_new_rows)
            joined_text = "\n\n".join(str(a.get("text") or "").strip() for a in latest_new_rows if str(a.get("text") or "").strip()).strip()
            return joined_text, _collect_all_media(latest_new_rows)
        if last_reaction:
            self.last_reply_was_reaction = True
            return last_reaction, []
        raise TimeoutError(f"Grok Bot '{bot_name}' did not reply within {int(self.response_timeout_sec)}s")


class GrokBotBridgeDaemon:
    def __init__(
        self,
        hub: HubClient,
        cdp: GrokBotCdpClient,
        alias: str = "GrokBot",
        heartbeat_sec: float = DEFAULT_HEARTBEAT_SEC,
        safety_poll_sec: float = DEFAULT_SAFETY_POLL_SEC,
        followup_poll_sec: float = DEFAULT_FOLLOWUP_POLL_SEC,
        state_dir: Path | None = None,
    ) -> None:
        self.hub = hub
        self.cdp = cdp
        self.alias = alias
        self.heartbeat_sec = heartbeat_sec
        self.safety_poll_sec = safety_poll_sec
        self.followup_poll_sec = followup_poll_sec
        self.state_dir = state_dir or (Path.home() / ".peers-bridge" / "services" / "grokbot")
        self.state_file = self.state_dir / "bridge-state.json"

        self.host_id: str | None = None
        self._saved_host_id: str | None = None
        self._agents: list[dict[str, str]] = []
        self._served_peers: dict[str, dict[str, Any]] = {}  # peer_id -> {id, alias, agent_id}
        self._seen_ids: set[int] = set()
        self._last_bot_msg: dict[str, tuple[str, float]] = {}
        self._human_routes: dict[str, dict[str, str]] = {}  # bot_name -> {to_id, room_id, reply_from_id, updated_at}
        self._delivered_keys: dict[str, list[str]] = {}  # bot_name -> ordered unique assistant row keys (last 500)
        self._seeded_bots: set[str] = set()
        self._followup_pending: dict[tuple[str, str], tuple[str, float]] = {}  # (bot_name, key) -> (text, last_changed)
        self._followup_busy: dict[str, str] = {}  # bot_name -> last busy label reported by watcher
        self._stop = threading.Event()
        self._wake = threading.Event()
        self._hb_wake = threading.Event()
        self._interrupt_event = threading.Event()
        self._interrupt_seqs: dict[str, int] = {}
        self._revoked = False
        self._restart_for_update = False
        self._update_in_progress = False
        self._last_agent_refresh = 0.0
        self._attachment_dir = Path.home() / ".peers-bridge" / "attachments" / "grokbot"
        self._uploaded_media_cache: dict[str, str] = {}
        self._load_state()

    def _load_state(self) -> None:
        if not self.state_file.is_file():
            return
        try:
            data = json.loads(self.state_file.read_text(encoding="utf-8"))
            if isinstance(data.get("peer_id"), str) and data["peer_id"].strip():
                self._saved_host_id = data["peer_id"].strip()
            seen = data.get("seen_message_ids") or []
            self._seen_ids = {int(x) for x in seen[-500:] if isinstance(x, int)}
            routes = data.get("human_routes")
            if isinstance(routes, dict):
                for bname, info in routes.items():
                    if isinstance(bname, str) and isinstance(info, dict) and info.get("to_id"):
                        self._human_routes[bname] = {
                            "to_id": str(info["to_id"]),
                            "room_id": str(info.get("room_id") or ""),
                            "reply_from_id": str(info.get("reply_from_id") or ""),
                            "updated_at": str(info.get("updated_at") or ""),
                        }
            dkeys = data.get("delivered_keys")
            if isinstance(dkeys, dict):
                for bname, keys in dkeys.items():
                    if isinstance(bname, str) and isinstance(keys, list):
                        clean = [str(k) for k in keys if str(k).strip()]
                        self._delivered_keys[bname] = clean[-500:]
        except Exception:
            pass

    def _save_state(self) -> None:
        self.state_dir.mkdir(parents=True, exist_ok=True)
        payload = {
            "alias": self.alias,
            "peer_id": self.host_id,
            "agents": self._agents,
            "seen_message_ids": sorted(self._seen_ids)[-500:],
            "human_routes": self._human_routes,
            "delivered_keys": {k: v[-500:] for k, v in self._delivered_keys.items()},
            "updated_at": datetime.now(timezone.utc).isoformat(),
        }
        tmp = self.state_file.with_suffix(".json.tmp")
        tmp.write_text(json.dumps(payload, ensure_ascii=False, indent=2), encoding="utf-8")
        os.replace(tmp, self.state_file)

    def _record_delivered_keys(self, bot_name: str, keys: list[str]) -> None:
        if not keys:
            return
        cur = self._delivered_keys.setdefault(bot_name, [])
        existing = set(cur)
        for k in keys:
            sk = str(k or "").strip()
            if sk and sk not in existing:
                cur.append(sk)
                existing.add(sk)
        if len(cur) > 500:
            self._delivered_keys[bot_name] = cur[-500:]

    def _remember_human_route(self, bot_name: str, to_id: str, room_id: str | None, reply_from_id: str) -> None:
        if not to_id:
            return
        self._human_routes[bot_name] = {
            "to_id": str(to_id),
            "room_id": str(room_id or f"direct:{reply_from_id}"),
            "reply_from_id": str(reply_from_id),
            "updated_at": datetime.now(timezone.utc).isoformat(),
        }

    def _resolve_peer_for_bot(self, bot_name: str) -> str:
        target = (bot_name or "Grok Bot").strip().lower()
        for pid, info in self._served_peers.items():
            resolved = agent_id_to_bot_name(
                str(info.get("agent_id") or info.get("alias") or ""),
                self._agents,
            ).strip().lower()
            if resolved == target:
                return pid
        if len(self._served_peers) == 1:
            return next(iter(self._served_peers.keys()))
        return self.host_id or ""

    def _resolve_human_route(self, bot_name: str, reply_from_id: str) -> tuple[str, str]:
        """Return (human_peer_id, room_id) for owner-facing chat window outputs."""
        saved = self._human_routes.get(bot_name)
        if saved and saved.get("to_id"):
            rid = saved.get("room_id") or f"direct:{reply_from_id}"
            return saved["to_id"], rid
        if self.hub is not None:
            try:
                listed = self.hub.post_json("/list-peers", {})
                arr = listed.get("peers") if isinstance(listed, dict) else listed
                if isinstance(arr, list):
                    for p in arr:
                        if isinstance(p, dict) and str(p.get("role") or "").strip().lower() == "human" and p.get("id"):
                            hid = str(p["id"])
                            rid = f"direct:{reply_from_id}"
                            self._remember_human_route(bot_name, hid, rid, reply_from_id)
                            return hid, rid
            except Exception:
                pass
        return "", ""

    def _update_served_peers(self, served: Any) -> None:
        if not isinstance(served, list):
            return
        mapping: dict[str, dict[str, Any]] = {}
        for item in served:
            if isinstance(item, dict) and item.get("id"):
                mapping[str(item["id"])] = item
        self._served_peers = mapping

    def _client_meta(self) -> dict[str, str]:
        return {
            "client_version": BRIDGE_VERSION,
            "client_adapter": BRIDGE_ADAPTER,
            "client_sha256": _self_sha256(),
        }

    def register(self) -> str:
        self._agents = self.cdp.list_bots()
        self._last_agent_refresh = time.monotonic()

        if self._saved_host_id:
            try:
                hb = self.hub.post_json("/heartbeat", {
                    "id": self._saved_host_id,
                    "agents": self._agents,
                    **self._client_meta(),
                })
                if hb.get("ok") and not hb.get("reregister"):
                    self.host_id = self._saved_host_id
                    self._update_served_peers(hb.get("served_peers"))
                    self._save_state()
                    return self.host_id
            except Exception:
                pass

        payload = {
            "logical_name": self.alias,
            "kind": "openbot-host",
            "pid": os.getpid(),
            "cwd": str(self.state_dir),
            "summary": f"Grok Bot synced terminal host ({len(self._agents)} bots)",
            "agents": self._agents,
            **self._client_meta(),
        }
        try:
            res = self.hub.post_json("/register", payload)
        except urllib.error.HTTPError as exc:
            if exc.code == 409:
                existing_id = self._saved_host_id
                if not existing_id:
                    try:
                        listed = self.hub.post_json("/list-peers", {"scope": "machine"})
                        arr = listed.get("peers") if isinstance(listed, dict) else listed
                        if isinstance(arr, list):
                            for p in arr:
                                if isinstance(p, dict) and str(p.get("alias") or "").strip().lower() == self.alias.strip().lower():
                                    existing_id = str(p.get("id") or "").strip() or None
                                    break
                    except Exception:
                        pass
                if existing_id:
                    try:
                        hb = self.hub.post_json("/heartbeat", {"id": existing_id, "agents": self._agents, **self._client_meta()})
                        if hb.get("ok") and not hb.get("reregister"):
                            self.host_id = existing_id
                            self._saved_host_id = existing_id
                            self._update_served_peers(hb.get("served_peers"))
                            self._save_state()
                            return self.host_id
                    except Exception:
                        pass
                    try:
                        self.hub.post_json("/unregister", {"id": existing_id})
                    except Exception:
                        pass
                    res = self.hub.post_json("/register", payload)
                else:
                    raise
            else:
                raise

        self.host_id = str(res["id"])
        self._saved_host_id = self.host_id
        self._update_served_peers(res.get("served_peers"))
        self._save_state()
        return self.host_id

    def _report_activity(self, peer_id: str, state: str, detail: str = "") -> None:
        try:
            self.hub.post_json("/activity", {
                "id": peer_id,
                "activity": state,
                "activity_detail": detail[:120],
            })
        except Exception:
            pass

    def _resolve_target_bot(self, to_id: str) -> tuple[str, str]:
        """Return (reply_from_peer_id, grokbot_sidebar_name)."""
        if to_id in self._served_peers:
            info = self._served_peers[to_id]
            name = agent_id_to_bot_name(str(info.get("agent_id") or info.get("alias") or "Grok Bot"), self._agents)
            return to_id, name or "Grok Bot"
        # Refresh served_peers once via heartbeat in case a new child peer was just added
        if self.host_id:
            try:
                hb = self.hub.post_json("/heartbeat", {"id": self.host_id, **self._client_meta()})
                self._update_served_peers(hb.get("served_peers"))
                if to_id in self._served_peers:
                    info = self._served_peers[to_id]
                    name = agent_id_to_bot_name(str(info.get("agent_id") or info.get("alias") or "Grok Bot"), self._agents)
                    return to_id, name or "Grok Bot"
            except Exception:
                pass
        return self.host_id or to_id, "Grok Bot"

    def _download_incoming_attachments(self, msg: dict[str, Any]) -> list[dict[str, Any]]:
        raw = msg.get("attachments")
        if not isinstance(raw, list) or not raw:
            return []
        msg_id = str(msg.get("id") or "0")
        out: list[dict[str, Any]] = []
        used_names: set[str] = set()
        for idx, att in enumerate(raw[:10]):
            if not isinstance(att, dict):
                continue
            aid = str(att.get("id") or "").strip()
            if not aid:
                continue
            raw_name = str(att.get("name") or f"file-{idx}").strip()
            safe_name = re.sub(r"[/\\:\x00-\x1f]+", "_", os.path.basename(raw_name)) or f"file-{idx}"
            if safe_name in used_names:
                safe_name = f"{idx}-{safe_name}"
            used_names.add(safe_name)
            dest = self._attachment_dir / msg_id / safe_name
            size = att.get("size")
            if dest.is_file() and (not isinstance(size, int) or dest.stat().st_size == size):
                out.append({"path": str(dest.resolve()), "name": safe_name, "mime": att.get("mime") or "", "size": dest.stat().st_size})
                continue
            try:
                written = self.hub.download_attachment(aid, dest)
                out.append({"path": str(dest.resolve()), "name": safe_name, "mime": att.get("mime") or "", "size": written})
            except Exception as exc:
                print(f"[{self.alias}] Incoming attachment download failed ({safe_name}): {exc}", file=sys.stderr, flush=True)
                out.append({"name": safe_name, "error": str(exc)})
        return out

    def _upload_row_media(self, from_peer_id: str, media: list[dict[str, Any]]) -> list[str]:
        if not media:
            return []
        attachment_ids: list[str] = []
        for item in media[:5]:
            src = str(item.get("src") or "").strip()
            if not src:
                continue
            cached = self._uploaded_media_cache.get(src)
            if cached:
                attachment_ids.append(cached)
                continue
            try:
                data, filename, mime = self.cdp.fetch_media_bytes(src, fallback_kind=str(item.get("kind") or "image"))
                if not data:
                    continue
                uploaded = self.hub.upload_attachment_bytes(data, filename, mime=mime, from_id=from_peer_id)
                aid = str(uploaded.get("id") or "").strip()
                if aid:
                    self._uploaded_media_cache[src] = aid
                    if len(self._uploaded_media_cache) > 200:
                        self._uploaded_media_cache.pop(next(iter(self._uploaded_media_cache)))
                    attachment_ids.append(aid)
                    print(f"[{self.alias}] Uploaded outbound media {filename} ({mime}, {len(data)}B) -> {aid}", flush=True)
            except Exception as exc:
                print(f"[{self.alias}] Outbound media upload failed ({src[:80]}): {exc}", file=sys.stderr, flush=True)
        return attachment_ids

    def _format_prompt(self, msg: dict[str, Any], local_attachments: list[dict[str, Any]] | None = None) -> str:
        lines: list[str] = []
        from_id = str(msg.get("from_id") or "").strip()
        from_role = str(msg.get("from_role") or "").strip().lower()
        from_display = str(msg.get("from_display_name") or msg.get("from_alias") or from_id).strip()
        from_host = str(msg.get("from_host_alias") or "").strip()
        room_id = str(msg.get("room_id") or "").strip()
        # For bot-to-bot messages (non-human sender), always prefix who sent it so Grok Bot
        # clearly distinguishes replies when asking multiple agents in parallel.
        is_human_sender = from_role == "human" or from_id == "dashboard"
        if not is_human_sender and from_id and (from_role != "" or not room_id or str(room_id).startswith("peer:")):
            host_part = f" · {from_host}" if (from_host and from_host.lower() != from_display.lower()) else ""
            lines.append(f"[발신: {from_display}{host_part} (ID: {from_id})]")
            if (not room_id) or str(room_id).startswith("peer:"):
                lines.append("(이 대화창의 답장은 사용자(대시보드)에게 전달됩니다. 발신 봇에게 회신이 필요하면 peers 스킬로 직접 보내세요.)")
        reply_txt = str(msg.get("reply_to_text") or "").strip()
        if reply_txt:
            who = str(msg.get("reply_to_alias") or "이전 메시지")
            lines.append(f"> [{who}] {reply_txt}")
        body = str(msg.get("text") or "").strip()
        if body:
            lines.append(body)
        if local_attachments:
            lines.append("[첨부파일]")
            for att in local_attachments:
                if att.get("path"):
                    lines.append(f"- {att['name']} ({att.get('mime') or 'file'}, {att.get('size', 0)}B): {att['path']}")
                else:
                    lines.append(f"- {att.get('name', 'file')} (다운로드 실패: {att.get('error', 'unknown')})")
        return "\n".join(lines).strip() or "(empty)"

    def poll_once(self) -> int:
        if not self.host_id:
            return 0
        # Periodically sync sidebar bots so newly added Grok Bots show up automatically
        if time.monotonic() - self._last_agent_refresh >= DEFAULT_AGENT_REFRESH_SEC:
            try:
                fresh = self.cdp.list_bots()
                if fresh:
                    self._agents = fresh
                    self._last_agent_refresh = time.monotonic()
                    hb = self.hub.post_json("/heartbeat", {"id": self.host_id, "agents": self._agents, **self._client_meta()})
                    self._update_served_peers(hb.get("served_peers"))
            except Exception:
                pass

        res = self.hub.post_json("/poll-messages", {"id": self.host_id, "mark_delivered": False})

        # Handle hub-level interrupt signals (from SSE or poll response)
        hub_interrupt_peers: set[str] = set()
        raw_seq = res.get("interrupt_seq")
        if isinstance(raw_seq, int) and raw_seq > self._interrupt_seqs.get(self.host_id, 0):
            self._interrupt_seqs[self.host_id] = raw_seq
            hub_interrupt_peers.add(self.host_id)
        raw_map = res.get("interrupts")
        if isinstance(raw_map, dict):
            for pid_k, seq_v in raw_map.items():
                pid_str = str(pid_k)
                if isinstance(seq_v, int) and seq_v > self._interrupt_seqs.get(pid_str, 0):
                    self._interrupt_seqs[pid_str] = seq_v
                    hub_interrupt_peers.add(pid_str)
        if self._interrupt_event.is_set() or hub_interrupt_peers:
            self._interrupt_event.clear()
            if hasattr(self.cdp, "interrupt"):
                try:
                    self.cdp.interrupt()
                except Exception:
                    pass
            idle_targets = hub_interrupt_peers or {self.host_id}
            for pid_target in idle_targets:
                self._report_activity(pid_target, "idle", "")

        messages = res.get("messages") or []
        unseen_messages: list[dict[str, Any]] = []
        for msg in messages:
            msg_id = int(msg["id"])
            if msg_id in self._seen_ids:
                try:
                    self.hub.post_json("/mark-message-delivered", {"id": msg_id})
                except Exception:
                    pass
                continue
            self._seen_ids.add(msg_id)
            try:
                self.hub.post_json("/mark-message-delivered", {"id": msg_id})
            except Exception:
                pass
            unseen_messages.append(msg)

        coalesced_messages = coalesce_grokbot_messages(unseen_messages, default_to_id=self.host_id)
        handled = 0
        for msg in coalesced_messages:
            msg_id = int(msg["id"])
            to_id = str(msg.get("to_id") or self.host_id)
            from_id = str(msg.get("from_id") or "")
            from_role = str(msg.get("from_role") or "").strip().lower()
            from_kind = str(msg.get("from_kind") or "").strip().lower()
            room_id = msg.get("room_id")
            reply_from_id, bot_name = self._resolve_target_bot(to_id)

            is_human_sender = from_role == "human" or from_id == "dashboard"
            if is_human_sender and from_id:
                self._remember_human_route(bot_name, from_id, room_id, reply_from_id)

            # Handle explicit human interrupt command (!중단, !멈춰, !stop, /stop, /cancel, /interrupt)
            if INTERRUPT_CMD_RE.match(str(msg.get("text") or "")):
                if hasattr(self.cdp, "interrupt"):
                    try:
                        self.cdp.interrupt()
                    except Exception:
                        pass
                self._interrupt_event.clear()
                self._report_activity(reply_from_id, "idle", "")
                stop_out: dict[str, Any] = {
                    "from_id": reply_from_id,
                    "to_id": from_id,
                    "text": f"⏹ [{bot_name}] 현재 작업을 중단했습니다.",
                    "reply_to_id": msg_id,
                }
                if room_id:
                    stop_out["room_id"] = room_id
                try:
                    self.hub.post_json("/send-message", stop_out)
                except Exception:
                    pass
                self._save_state()
                handled += 1
                continue

            local_attachments = self._download_incoming_attachments(msg)
            incoming_file_paths = [str(a["path"]) for a in local_attachments if a.get("path")]
            prompt = self._format_prompt(msg, local_attachments=local_attachments)

            # Anti-loop guard for automated bot-to-bot messages (no room_id):
            # never forward repeated/quota/error notices from another bot back into Grok Bot.
            if ((not room_id) or str(room_id).startswith("peer:")) and from_id and not is_human_sender:
                raw_txt = str(msg.get("text") or "").strip()
                norm_txt = re.sub(r"\s+", " ", raw_txt).lower()
                is_alert = bool(
                    re.search(
                        r"(^⚠️|reached your usage limit|usage limit will reset|quota exceeded|rate limit exceeded|처리 중 오류|처리 실패)",
                        raw_txt,
                        re.I,
                    )
                )
                prev_norm, prev_ts = self._last_bot_msg.get(from_id, ("", 0.0))
                now_mono = time.monotonic()
                is_dup = bool(norm_txt and norm_txt == prev_norm and (now_mono - prev_ts) < 180.0)
                self._last_bot_msg[from_id] = (norm_txt, now_mono)
                if is_alert or is_dup:
                    print(
                        f"[{self.alias}] Suppressed bot-to-bot {'alert' if is_alert else 'duplicate'} from {from_id} to prevent loop",
                        flush=True,
                    )
                    self._save_state()
                    continue

            is_bot_peer_dm = ((not room_id) or str(room_id).startswith("peer:")) and (not is_human_sender) and (
                from_kind in ("openbot", "openbot-host", "service") or from_role != "human"
            )
            # Determine where Grok Bot's chat-window bubbles should be delivered:
            # - For human messages or group rooms: reply directly to (from_id, room_id).
            # - For direct bot-to-bot DMs (no room_id): Grok Bot's single chat window is its
            #   conversation with the human owner (it uses the `peers` skill to message other bots),
            #   so route owner-facing status reports to the human's active dashboard chat room.
            target_to_id = from_id
            target_room_id = room_id
            attach_reply_to: int | None = msg_id
            if is_bot_peer_dm:
                h_to, h_room = self._resolve_human_route(bot_name, reply_from_id)
                if h_to:
                    target_to_id = h_to
                    target_room_id = h_room
                    attach_reply_to = None
                else:
                    target_to_id = "human"
                    target_room_id = f"direct:{reply_from_id}"
                    attach_reply_to = None

            streamed_count = 0

            def _emit_bubble(row_key: str, text: str, media: list[dict[str, Any]] | None = None) -> None:
                nonlocal streamed_count
                clean = (text or "").strip()
                att_ids = self._upload_row_media(reply_from_id, media or [])
                if not clean and not att_ids:
                    return
                out_msg: dict[str, Any] = {
                    "from_id": reply_from_id,
                    "to_id": target_to_id,
                    "text": clean,
                }
                if att_ids:
                    out_msg["attachments"] = att_ids
                if streamed_count == 0 and attach_reply_to is not None:
                    out_msg["reply_to_id"] = attach_reply_to
                if target_room_id:
                    out_msg["room_id"] = target_room_id
                self.hub.post_json("/send-message", out_msg)
                streamed_count += 1
                self._record_delivered_keys(bot_name, [row_key])
                self._save_state()

            self._interrupt_event.clear()
            self._report_activity(reply_from_id, "working", f"{bot_name} 처리 중…")
            try:
                reply_text, reply_media = self.cdp.send_and_wait(
                    bot_name,
                    prompt,
                    on_progress=lambda d: self._report_activity(reply_from_id, "working", d),
                    on_bubble=_emit_bubble,
                    file_paths=incoming_file_paths,
                    interrupt_event=self._interrupt_event,
                )
                was_interrupted = bool(getattr(self.cdp, "last_interrupted", False)) or self._interrupt_event.is_set()
                if was_interrupted:
                    self._interrupt_event.clear()
                self._record_delivered_keys(bot_name, getattr(self.cdp, "last_before_keys", []))
                self._record_delivered_keys(bot_name, getattr(self.cdp, "last_delivered_keys", []))
                self._seeded_bots.add(bot_name)
                if was_interrupted:
                    if streamed_count == 0 and (reply_text or reply_media):
                        att_ids = self._upload_row_media(reply_from_id, reply_media)
                        if reply_text or att_ids:
                            partial_out: dict[str, Any] = {
                                "from_id": reply_from_id,
                                "to_id": target_to_id,
                                "text": reply_text,
                            }
                            if att_ids:
                                partial_out["attachments"] = att_ids
                            if attach_reply_to is not None:
                                partial_out["reply_to_id"] = attach_reply_to
                            if target_room_id:
                                partial_out["room_id"] = target_room_id
                            self.hub.post_json("/send-message", partial_out)
                    stop_notice: dict[str, Any] = {
                        "from_id": reply_from_id,
                        "to_id": target_to_id,
                        "text": f"⏹ [{bot_name}] 현재 작업을 중단했습니다.",
                    }
                    if streamed_count == 0 and not (reply_text or reply_media) and attach_reply_to is not None:
                        stop_notice["reply_to_id"] = attach_reply_to
                    if target_room_id:
                        stop_notice["room_id"] = target_room_id
                    self.hub.post_json("/send-message", stop_notice)
                elif self.cdp.last_reply_was_reaction and is_bot_peer_dm:
                    print(
                        f"[{self.alias}] Reaction-only ack ({reply_text}) to bot {from_id} — closed cleanly without echo",
                        flush=True,
                    )
                elif streamed_count == 0 and (reply_text or reply_media):
                    att_ids = self._upload_row_media(reply_from_id, reply_media)
                    if reply_text or att_ids:
                        out: dict[str, Any] = {
                            "from_id": reply_from_id,
                            "to_id": target_to_id,
                            "text": reply_text,
                        }
                        if att_ids:
                            out["attachments"] = att_ids
                        if attach_reply_to is not None:
                            out["reply_to_id"] = attach_reply_to
                        if target_room_id:
                            out["room_id"] = target_room_id
                        self.hub.post_json("/send-message", out)
                self._report_activity(reply_from_id, "idle", "")
                handled += 1
            except Exception as exc:
                self._report_activity(reply_from_id, "idle", "")
                try:
                    err_out: dict[str, Any] = {
                        "from_id": reply_from_id,
                        "to_id": target_to_id,
                        "text": f"⚠️ [{bot_name}] 처리 중 오류: {exc}",
                    }
                    if attach_reply_to is not None:
                        err_out["reply_to_id"] = attach_reply_to
                    if target_room_id:
                        err_out["room_id"] = target_room_id
                    self.hub.post_json("/send-message", err_out)
                except Exception:
                    pass
            finally:
                self._save_state()
        return handled

    def seed_active_bot(self) -> None:
        """Seed currently visible assistant rows so restarts never replay old history."""
        try:
            bot_name, assistants, _busy, _label = self.cdp.snapshot_active_bot()
        except Exception:
            return
        keys = [str(a["key"]) for a in assistants if a.get("key")]
        self._record_delivered_keys(bot_name, keys)
        self._seeded_bots.add(bot_name)
        self._save_state()

    def poll_followups(self, stable_sec: float = 2.2) -> int:
        """Watch the active Grok Bot chat for delayed/multi-step follow-up bubbles and stream them."""
        if not self.host_id:
            return 0
        try:
            bot_name, assistants, busy, busy_label = self.cdp.snapshot_active_bot()
        except Exception:
            return 0

        if bot_name not in self._seeded_bots:
            keys = [str(a["key"]) for a in assistants if a.get("key")]
            self._record_delivered_keys(bot_name, keys)
            self._seeded_bots.add(bot_name)
            self._save_state()
            return 0

        peer_id = self._resolve_peer_for_bot(bot_name)
        if peer_id:
            if busy:
                detail = f"{bot_name}: {busy_label}" if busy_label else f"{bot_name} 작업 실행 중…"
                if self._followup_busy.get(bot_name) != detail:
                    self._followup_busy[bot_name] = detail
                    self._report_activity(peer_id, "working", detail)
            elif bot_name in self._followup_busy:
                self._followup_busy.pop(bot_name, None)
                self._report_activity(peer_id, "idle", "")

        delivered_set = set(self._delivered_keys.get(bot_name, []))
        now = time.monotonic()
        max_idx = max((int(a["idx"]) for a in assistants), default=-1)
        sent_count = 0

        for row in assistants:
            key = str(row.get("key") or "").strip()
            txt = str(row.get("text") or "").strip()
            med = list(row.get("media") or [])
            sig = f"{txt}|{'|'.join(str(m.get('src') or '') for m in med)}"
            if not key or (not txt and not med) or key in delivered_set:
                continue
            pkey = (bot_name, key)
            prev = self._followup_pending.get(pkey)
            if prev is None or prev[0] != sig:
                self._followup_pending[pkey] = (sig, now)
                continue
            elapsed = now - prev[1]
            has_newer = int(row.get("idx", -1)) < max_idx
            ready = (
                (not busy and elapsed >= stable_sec)
                or (has_newer and elapsed >= 1.0)
                or (busy and elapsed >= max(stable_sec, 2.5))
            )
            if not ready:
                continue

            to_id, room_id = self._resolve_human_route(bot_name, peer_id or self.host_id)
            if to_id and peer_id:
                att_ids = self._upload_row_media(peer_id, med)
                if txt or att_ids:
                    out: dict[str, Any] = {
                        "from_id": peer_id,
                        "to_id": to_id,
                        "text": txt,
                    }
                    if att_ids:
                        out["attachments"] = att_ids
                    if room_id:
                        out["room_id"] = room_id
                    try:
                        self.hub.post_json("/send-message", out)
                        sent_count += 1
                    except Exception as exc:
                        print(f"[{self.alias}] Follow-up delivery error: {exc}", file=sys.stderr, flush=True)
                        continue
            self._followup_pending.pop(pkey, None)
            self._record_delivered_keys(bot_name, [key])
            delivered_set.add(key)
            self._save_state()

        # Drop stale pending entries that vanished from DOM
        visible_keys = {str(a.get("key") or "") for a in assistants}
        for pkey in list(self._followup_pending.keys()):
            if pkey[0] == bot_name and pkey[1] not in visible_keys:
                self._followup_pending.pop(pkey, None)

        return sent_count

    def _report_update_status(self, status: str, detail: str = "") -> None:
        if not self.host_id:
            return
        payload = {
            "id": self.host_id,
            "update_status": status,
            "update_detail": str(detail or "")[:500],
            **self._client_meta(),
        }
        try:
            self.hub.post_json("/heartbeat", payload)
        except Exception as exc:
            print(f"[{self.alias}] update status report failed ({status}): {exc}", file=sys.stderr, flush=True)

    def _handle_update_request(self) -> None:
        if self._update_in_progress or not self.host_id:
            return
        self._update_in_progress = True
        self._report_update_status("updating", f"self-update requested (current {BRIDGE_VERSION})")
        try:
            result = self_update_from_hub(self.hub.broker_url, self.hub.auth, force=False, sync_skill=True)
        except Exception as exc:
            detail = str(exc) or type(exc).__name__
            self._report_update_status("failed", detail)
            print(f"[{self.alias}] self-update failed: {detail}", file=sys.stderr, flush=True)
        else:
            skipped = result.get("skipped") if isinstance(result.get("skipped"), list) else []
            git_blocked = any(isinstance(item, dict) and item.get("reason") == "git_checkout" for item in skipped)
            detail = json.dumps(
                {
                    "hub_version": result.get("hub_version") or "",
                    "script_updated": bool(result.get("script_updated")),
                    "updated": result.get("updated") or [],
                    "skipped": skipped,
                },
                ensure_ascii=False,
                sort_keys=True,
            )
            if git_blocked and not result.get("script_updated"):
                self._report_update_status("failed", detail)
                print(f"[{self.alias}] self-update blocked by git checkout guard", file=sys.stderr, flush=True)
            else:
                self._report_update_status("updated", detail)
                if result.get("script_updated"):
                    print(f"[{self.alias}] self-update applied; restarting...", flush=True)
                    self._restart_for_update = True
                    self._stop.set()
                    self._wake.set()
        finally:
            self._update_in_progress = False

    def _process_heartbeat_response(self, hb: dict[str, Any]) -> None:
        if hb.get("reregister"):
            self._wake.set()
        else:
            self._update_served_peers(hb.get("served_peers"))
        if hb.get("update_requested"):
            self._handle_update_request()

    def _heartbeat_loop(self) -> None:
        while not self._stop.is_set():
            self._hb_wake.wait(self.heartbeat_sec)
            self._hb_wake.clear()
            if self._stop.is_set():
                break
            if not self.host_id:
                continue
            try:
                hb = self.hub.post_json("/heartbeat", {"id": self.host_id, **self._client_meta()})
                self._process_heartbeat_response(hb)
            except urllib.error.HTTPError as exc:
                if exc.code == 410:
                    self._revoked = True
                    self._stop.set()
                    self._hb_wake.set()
                    return
            except Exception:
                pass

    def _handle_sse_event(self, event_name: str, data_str: str) -> bool:
        """Process one SSE event. Returns True when the SSE loop should terminate."""
        if event_name == "revoked":
            self._revoked = True
            self._stop.set()
            self._hb_wake.set()
            return True
        if event_name == "peer_update_requested":
            self._hb_wake.set()
            self._wake.set()
            return False
        if event_name in ("wake", "interrupt"):
            payload: dict[str, Any] = {}
            if data_str:
                try:
                    parsed = json.loads(data_str)
                    if isinstance(parsed, dict):
                        payload = parsed
                except Exception:
                    pass
            if event_name == "interrupt" or payload.get("type") == "interrupt":
                seq = payload.get("seq")
                pid = str(payload.get("peer_id") or self.host_id or "")
                if isinstance(seq, int) and pid:
                    self._interrupt_seqs[pid] = max(self._interrupt_seqs.get(pid, 0), seq)
                self._interrupt_event.set()
                self._wake.set()
            elif event_name == "wake":
                self._wake.set()
        return False

    def _sse_loop(self) -> None:
        while not self._stop.is_set():
            if not self.host_id:
                time.sleep(1.0)
                continue
            url = f"{self.hub.broker_url}/events?id={urllib.parse.quote(self.host_id, safe='')}"
            req = urllib.request.Request(url, headers=self.hub._headers(None), method="GET")
            try:
                with urllib.request.urlopen(req, timeout=65.0) as resp:
                    event_name = ""
                    data_lines: list[str] = []
                    for raw_line in resp:
                        if self._stop.is_set():
                            return
                        line = raw_line.decode("utf-8", errors="replace").strip()
                        if line.startswith("event:"):
                            event_name = line[6:].strip()
                        elif line.startswith("data:"):
                            data_lines.append(line[5:].strip())
                        elif line == "":
                            if self._handle_sse_event(event_name, "\n".join(data_lines)):
                                return
                            event_name = ""
                            data_lines = []
            except urllib.error.HTTPError as exc:
                if exc.code == 410:
                    self._revoked = True
                    self._stop.set()
                    return
                time.sleep(2.0)
            except Exception:
                time.sleep(2.0)

    def run_forever(self) -> None:
        ok, detail, _ = self.cdp.check_ready()
        if not ok:
            print(f"[{self.alias}] Warning: {detail}", file=sys.stderr, flush=True)
        self.register()
        if self.host_id:
            self._report_activity(self.host_id, "idle", "")
        self.seed_active_bot()
        print(f"[{self.alias}] Online as host {self.host_id} ({len(self._agents)} bots: {[a['name'] for a in self._agents]})", flush=True)

        hb = threading.Thread(target=self._heartbeat_loop, daemon=True)
        sse = threading.Thread(target=self._sse_loop, daemon=True)
        hb.start()
        sse.start()

        last_hub_poll = 0.0
        try:
            while not self._stop.is_set():
                now_mono = time.monotonic()
                if now_mono - last_hub_poll >= self.safety_poll_sec or last_hub_poll == 0.0:
                    try:
                        self.poll_once()
                    except Exception as exc:
                        print(f"[{self.alias}] Poll error: {exc}", file=sys.stderr, flush=True)
                    last_hub_poll = time.monotonic()
                try:
                    self.poll_followups()
                except Exception as exc:
                    print(f"[{self.alias}] Follow-up poll error: {exc}", file=sys.stderr, flush=True)
                wait_sec = 1.0 if (self._followup_pending or self._followup_busy) else self.followup_poll_sec
                woken = self._wake.wait(wait_sec)
                if woken:
                    self._wake.clear()
                    last_hub_poll = 0.0
        finally:
            self.stop()

    def stop(self) -> None:
        self._stop.set()
        self._hb_wake.set()
        self._interrupt_event.set()
        self._wake.set()
        if self.host_id and not self._revoked:
            try:
                self.hub.post_json("/unregister", {"id": self.host_id})
            except Exception:
                pass
        self.cdp.close()


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Grok Bot multi-agent host bridge for peers-bridge")
    parser.add_argument("--env-file", default=None, help="Env file with CLAUDE_PEERS_BROKER_URL / CLAUDE_PEERS_BROKER_AUTH")
    parser.add_argument("--name", default=None, help="Host alias on hub (default: GrokBot)")
    parser.add_argument("--cdp-url", default=None, help=f"Grok Bot localhost CDP URL (default: {DEFAULT_CDP_URL})")
    parser.add_argument("--timeout", type=float, default=DEFAULT_RESPONSE_TIMEOUT_SEC, help="Reply timeout seconds")
    parser.add_argument("--check", action="store_true", help="Check CDP connection and print discovered bots")
    parser.add_argument("--once", action="store_true", help="Register, process pending messages once, and exit")
    parser.add_argument("--self-update", action="store_true", help="Download and apply the latest bridge script from the hub, then exit")
    parser.add_argument("--force", action="store_true", help="Force self-update even when the current file is up to date")
    parser.add_argument("--no-skill", action="store_true", help="Do not sync SKILL.md during --self-update")
    args = parser.parse_args(argv)

    load_env_file(args.env_file)
    broker_url = os.environ.get("CLAUDE_PEERS_BROKER_URL", DEFAULT_BROKER_URL)
    auth = os.environ.get("CLAUDE_PEERS_BROKER_AUTH") or os.environ.get("CLAUDE_PEERS_HUB_TOKEN", "")
    alias = args.name or os.environ.get("GROKBOT_HOST_NAME") or "GrokBot"
    cdp_url = args.cdp_url or os.environ.get("GROKBOT_CDP_URL") or DEFAULT_CDP_URL

    if args.self_update:
        result = self_update_from_hub(broker_url, auth, force=args.force, sync_skill=not args.no_skill)
        print(json.dumps(result, ensure_ascii=False, indent=2))
        return 0

    cdp = GrokBotCdpClient(cdp_url=cdp_url, response_timeout_sec=args.timeout)
    if args.check:
        try:
            ok, detail, bots = cdp.check_ready()
            print(("OK: " if ok else "NOT READY: ") + detail)
            for b in bots:
                print(f"  - {b['name']} ({b['id']})")
            return 0 if ok else 2
        finally:
            cdp.close()

    hub = HubClient(broker_url, auth)
    daemon = GrokBotBridgeDaemon(hub, cdp, alias=alias)

    def _sig(_signum: int, _frame: Any) -> None:
        daemon._stop.set()
        daemon._wake.set()

    signal.signal(signal.SIGINT, _sig)
    signal.signal(signal.SIGTERM, _sig)

    if args.once:
        daemon.register()
        daemon.poll_once()
        daemon.stop()
        return 0

    daemon.run_forever()
    if daemon._restart_for_update:
        os.execv(sys.executable, [sys.executable, *sys.argv])
    return 0


GrokBotBrowser = GrokBotCdpClient
GrokBotBridge = GrokBotBridgeDaemon


if __name__ == "__main__":
    raise SystemExit(main())
