#!/usr/bin/env python3
"""Zero-dependency 1-file peers-bridge client & daemon for cloud-agent VMs.

Designed for personal cloud-agent sandboxes such as Muse (muse.ai), GrokBot,
Pickle, or any Linux/macOS host that may periodically reset ephemeral files on
platform updates.

Features:
- Pure Python 3 stdlib (zero pip packages) — easy to re-fetch with one `curl`
  command after a container/OS reset.
- Persistent state outside the repo (`PEERS_STATE_DIR` or `~/.peers-bridge/client/<name>/`).
- Reclaims its saved `peer_id` automatically on 409 Conflict after restarts.
- Supports BOTH operating modes:
  1. Routine / Cron mode (works on every cloud agent with scheduled tasks):
     `peers_client.py inbox` -> agent reads JSON/text -> `peers_client.py reply <id> "..."`
  2. Real-time SSE daemon mode (for sandboxes with a local agent CLI):
     `peers_client.py listen --exec "your-agent-cli --prompt-stdin"`
"""

from __future__ import annotations

import argparse
import hashlib
import http.client
import json
import mimetypes
import os
import re
import shutil
import signal
import subprocess
import sys
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
import uuid
from datetime import datetime, timezone
from pathlib import Path
from typing import Any

DEFAULT_BROKER_URL = "http://127.0.0.1:7899"
CLIENT_VERSION = "0.8.23"
CLIENT_ADAPTER = "peers_client.py"
GITHUB_RAW_BUNDLE_URLS = {
    CLIENT_ADAPTER: "https://raw.githubusercontent.com/insightflo/peers-bridge/main/peers_client.py",
    "SKILL.md": "https://raw.githubusercontent.com/insightflo/peers-bridge/main/skills/peers/SKILL.md",
}
INTERRUPT_CMD_RE = re.compile(r"^\s*(?:!중단|!멈춰|!stop|/stop|/cancel|/interrupt)\s*$", re.IGNORECASE)


def coalesce_messages(messages: list[dict[str, Any]]) -> list[dict[str, Any]]:
    """Merge consecutive non-interrupt messages sharing (from_id, room_id)."""
    coalesced: list[dict[str, Any]] = []
    for raw in messages:
        msg = dict(raw)
        text = str(msg.get("text") or "").strip()
        is_interrupt = bool(INTERRUPT_CMD_RE.match(text))
        if is_interrupt:
            coalesced.append(msg)
            continue
        key = (str(msg.get("from_id") or ""), str(msg.get("room_id") or ""))
        if coalesced:
            prev = coalesced[-1]
            prev_text = str(prev.get("text") or "").strip()
            prev_is_interrupt = bool(INTERRUPT_CMD_RE.match(prev_text))
            prev_key = (str(prev.get("from_id") or ""), str(prev.get("room_id") or ""))
            if not prev_is_interrupt and prev_key == key:
                prev["text"] = "\n\n".join(t for t in (prev_text, text) if t)
                prev["attachments"] = list(prev.get("attachments") or []) + list(msg.get("attachments") or [])
                if prev.get("local_files") or msg.get("local_files"):
                    prev["local_files"] = list(prev.get("local_files") or []) + list(msg.get("local_files") or [])
                ids = list(prev.get("coalesced_ids") or ([prev["id"]] if prev.get("id") is not None else []))
                if msg.get("id") is not None:
                    ids.append(msg["id"])
                    prev["id"] = msg["id"]
                prev["coalesced_ids"] = ids
                if msg.get("sent_at"):
                    prev["sent_at"] = msg["sent_at"]
                continue
        msg["attachments"] = list(msg.get("attachments") or [])
        if msg.get("id") is not None:
            msg.setdefault("coalesced_ids", [msg["id"]])
        coalesced.append(msg)
    return coalesced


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


def slugify(name: str) -> str:
    normalized = name.strip().lower()
    has_non_ascii = any(ord(ch) > 127 for ch in normalized)
    s = re.sub(r"[^a-zA-Z0-9._-]+", "-", normalized).strip("-")
    out = s or "agent"
    if has_non_ascii:
        digest = hashlib.sha256(normalized.encode("utf-8")).hexdigest()[:8]
        out = f"{out}-{digest}"
    return out


_SAFE_TERMINAL_ID_RE = re.compile(r"^[A-Za-z0-9._-]+$")


def _is_safe_terminal_id(tid: str) -> bool:
    return bool(tid) and tid not in (".", "..") and bool(_SAFE_TERMINAL_ID_RE.match(tid))


def _resolve_herdr_terminal_state() -> tuple[Path | None, str]:
    home = Path.home()
    for key in ("HC_TERMINAL_ID", "HERDR_TERMINAL_ID"):
        tid = os.environ.get(key, "").strip()
        if not _is_safe_terminal_id(tid):
            continue
        candidate = home / ".peers-bridge" / "herdr-state" / "children" / tid
        state_file = candidate / "state.json"
        if not state_file.is_file():
            continue
        alias = ""
        try:
            data = json.loads(state_file.read_text(encoding="utf-8"))
            if isinstance(data, dict):
                alias = str(data.get("alias") or "").strip()
        except Exception:
            pass
        return candidate, alias
    return None, ""


def _resolve_default_state_dir(name: str) -> Path:
    env_state = (os.environ.get("PEERS_STATE_DIR") or os.environ.get("CLAUDE_PEERS_STATE_DIR") or "").strip()
    if env_state:
        return Path(env_state).expanduser()
    clean_name = name.strip()
    herdr_dir, herdr_alias = _resolve_herdr_terminal_state()
    if herdr_dir is not None:
        if not clean_name or not herdr_alias or clean_name.lower() == herdr_alias.lower():
            return herdr_dir
    if not clean_name:
        agent_id = (os.environ.get("OPENBOT_AGENT_ID") or os.environ.get("PEERS_BRIDGE_AGENT_ID") or "").strip()
        if agent_id:
            return Path.home() / ".peers-bridge" / "agents" / slugify(agent_id)
        return Path.home() / ".peers-bridge" / "client"
    return Path.home() / ".peers-bridge" / "client" / slugify(clean_name)


def load_env_file(path: str | None) -> None:
    if not path:
        return
    p = Path(path).expanduser()
    if not p.is_file():
        return
    for raw in p.read_text(encoding="utf-8").splitlines():
        line = raw.strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        k, v = line.split("=", 1)
        k = k.strip()
        v = v.strip()
        if len(v) >= 2 and v[0] == v[-1] and v[0] in ("'", '"'):
            v = v[1:-1]
        if k and k not in os.environ:
            os.environ[k] = v


def _filter_rooms(
    rooms: list[dict[str, Any]] | None,
    kind: str | None = None,
    query: str | None = None,
) -> list[dict[str, Any]]:
    """Client-side room filter so legacy hubs (which ignore kind/q) behave the same.

    ``kind`` accepts ``grp`` (room ids starting with ``grp:``), ``task`` (room
    ids starting with ``task:``), or ``all``/empty for every room. ``query`` is a
    case-insensitive substring match on the room id or name.
    """
    kind_norm = str(kind or "").strip().lower()
    query_norm = str(query or "").strip().lower()
    out: list[dict[str, Any]] = []
    for room in rooms or []:
        if not isinstance(room, dict):
            continue
        room_id = str(room.get("id") or "")
        room_name = str(room.get("name") or "")
        if kind_norm == "grp" and not room_id.startswith("grp:"):
            continue
        if kind_norm == "task" and not room_id.startswith("task:"):
            continue
        if query_norm and query_norm not in room_id.lower() and query_norm not in room_name.lower():
            continue
        out.append(room)
    return out


def _rooms_from_response(res: Any) -> list[dict[str, Any]]:
    if isinstance(res, list):
        return res
    if isinstance(res, dict):
        rooms = res.get("rooms")
        if isinstance(rooms, list):
            return rooms
        value = res.get("value")
        if isinstance(value, list):
            return value
    return []


class PeersClient:
    def __init__(
        self,
        broker_url: str,
        broker_auth: str,
        name: str,
        summary: str = "",
        state_dir: Path | None = None,
        timeout: float = 15.0,
        is_host: bool = False,
        agents: list[str] | None = None,
        retry_delays: tuple[float, ...] = (0.4, 1.0),
        peer_id: str = "",
    ) -> None:
        self.broker_url = broker_url.rstrip("/")
        auth = broker_auth.strip()
        if auth and not auth.lower().startswith("bearer "):
            auth = f"Bearer {auth}"
        self.broker_auth = auth
        self.name = name.strip()
        self.summary = summary.strip() or f"{self.name} cloud-agent peer"
        self.timeout = timeout
        self.retry_delays = tuple(retry_delays)
        self.is_host = bool(is_host or agents)
        self.agents: list[dict[str, str]] = [
            {"id": slugify(a), "name": a.strip()}
            for a in (agents or [])
            if a and a.strip()
        ]
        base_state = Path(state_dir).expanduser() if state_dir is not None else _resolve_default_state_dir(self.name)
        self.state_dir = base_state
        self.state_dir.mkdir(parents=True, exist_ok=True)
        self.state_file = self.state_dir / "state.json"
        self.attachments_dir = self.state_dir / "attachments"
        self.state: dict[str, Any] = self._load_state()
        if not self.name and str(self.state.get("alias") or "").strip():
            self.name = str(self.state["alias"]).strip()
            self.summary = summary.strip() or f"{self.name} cloud-agent peer"
        fallback_peer_id = (peer_id or os.environ.get("PEERS_BRIDGE_PEER_ID") or "").strip()
        if fallback_peer_id and not str(self.state.get("peer_id") or "").strip():
            self.state["peer_id"] = fallback_peer_id
        self.last_poll_meta: dict[str, Any] = {}

    def _load_state(self) -> dict[str, Any]:
        candidates = [self.state_file]
        shared_state = Path.home() / ".peers-bridge" / "state.json"
        if shared_state != self.state_file:
            candidates.append(shared_state)
        for path in candidates:
            if not path.is_file():
                continue
            try:
                data = json.loads(path.read_text(encoding="utf-8"))
                if not isinstance(data, dict):
                    continue
                if path != self.state_file:
                    saved_alias = str(data.get("alias") or "").strip().lower()
                    if not saved_alias or saved_alias != self.name.strip().lower():
                        continue
                    if not str(data.get("peer_id") or "").strip():
                        continue
                return data
            except Exception:
                pass
        return {"peer_id": "", "alias": self.name, "inbox_index": {}}

    def _save_state(self) -> None:
        self.state["alias"] = self.name
        self.state["updated_at"] = datetime.now(timezone.utc).isoformat()
        idx = self.state.get("inbox_index") or {}
        if isinstance(idx, dict) and len(idx) > 200:
            # Keep newest 200 message routes for `reply <msg_id>`.
            keys = sorted(idx.keys(), key=lambda x: int(x) if str(x).isdigit() else 0)[-200:]
            self.state["inbox_index"] = {k: idx[k] for k in keys}
        tmp = self.state_file.with_suffix(".json.tmp")
        tmp.write_text(json.dumps(self.state, ensure_ascii=False, indent=2), encoding="utf-8")
        os.replace(tmp, self.state_file)

    @property
    def peer_id(self) -> str:
        return str(self.state.get("peer_id") or "")

    def _headers(self, json_body: bool = True) -> dict[str, str]:
        h = {"User-Agent": "peers-client/1.0"}
        if json_body:
            h["Content-Type"] = "application/json"
        if self.broker_auth:
            h["Authorization"] = self.broker_auth
        return h

    def request_json(self, method: str, path: str, payload: dict[str, Any] | None = None) -> dict[str, Any]:
        data = json.dumps(payload).encode("utf-8") if payload is not None else None
        transient_http = {502, 503, 504}
        for attempt in range(len(self.retry_delays) + 1):
            req = urllib.request.Request(
                f"{self.broker_url}{path}",
                data=data,
                headers=self._headers(json_body=data is not None),
                method=method,
            )
            try:
                with urllib.request.urlopen(req, timeout=self.timeout) as resp:
                    raw = resp.read().decode("utf-8", errors="replace").strip()
                    return json.loads(raw) if raw else {}
            except urllib.error.HTTPError as exc:
                if exc.code in transient_http and attempt < len(self.retry_delays):
                    time.sleep(self.retry_delays[attempt])
                    continue
                raise
            except (urllib.error.URLError, TimeoutError, OSError, http.client.HTTPException):
                if attempt < len(self.retry_delays):
                    time.sleep(self.retry_delays[attempt])
                    continue
                raise
        raise RuntimeError("unreachable retry state")

    def _request_json_with_fallback(
        self,
        method: str,
        primary_path: str,
        fallback_path: str,
        payload: dict[str, Any] | None = None,
    ) -> dict[str, Any]:
        try:
            return self.request_json(method, primary_path, payload)
        except urllib.error.HTTPError as exc:
            if exc.code != 404:
                raise
        return self.request_json(method, fallback_path, payload)

    def upload_file(self, file_path: Path, from_id: str = "") -> str:
        if not file_path.is_file():
            raise FileNotFoundError(f"Attachment not found: {file_path}")
        boundary = f"----PeersClient{uuid.uuid4().hex}"
        mime = mimetypes.guess_type(file_path.name)[0] or "application/octet-stream"
        raw = file_path.read_bytes()
        parts: list[bytes] = []
        sender_id = from_id.strip() or self.peer_id
        if sender_id:
            parts.append(
                f"--{boundary}\r\n"
                f'Content-Disposition: form-data; name="from_id"\r\n\r\n'
                f"{sender_id}\r\n".encode("utf-8")
            )
        safe_name = file_path.name.replace('"', "_")
        parts.append(
            f"--{boundary}\r\n"
            f'Content-Disposition: form-data; name="file"; filename="{safe_name}"\r\n'
            f"Content-Type: {mime}\r\n\r\n".encode("utf-8")
            + raw
            + b"\r\n"
        )
        parts.append(f"--{boundary}--\r\n".encode("utf-8"))
        body = b"".join(parts)
        headers = {
            "Content-Type": f"multipart/form-data; boundary={boundary}",
            "User-Agent": "peers-client/1.0",
        }
        if self.broker_auth:
            headers["Authorization"] = self.broker_auth
        req = urllib.request.Request(f"{self.broker_url}/attachments", data=body, headers=headers, method="POST")
        with urllib.request.urlopen(req, timeout=60.0) as resp:
            return str(json.loads(resp.read().decode("utf-8"))["id"])

    def download_attachments(self, msg: dict[str, Any]) -> list[str]:
        atts = msg.get("attachments") or []
        if not atts:
            return []
        msg_id = str(msg.get("id") or "msg")
        target_dir = self.attachments_dir / msg_id
        target_dir.mkdir(parents=True, exist_ok=True)
        paths: list[str] = []
        for att in atts:
            att_id = str(att.get("id") or "").strip()
            if not att_id:
                continue
            name = Path(str(att.get("name") or f"{att_id}.bin")).name
            dest = target_dir / name
            if not dest.exists():
                req = urllib.request.Request(
                    f"{self.broker_url}/attachments/{urllib.parse.quote(att_id, safe='')}",
                    headers=self._headers(json_body=False),
                    method="GET",
                )
                with urllib.request.urlopen(req, timeout=60.0) as resp:
                    dest.write_bytes(resp.read())
            paths.append(str(dest))
        return paths

    def ensure_online(self) -> str:
        """Heartbeat existing peer_id, or register/reclaim cleanly."""
        if self.peer_id:
            try:
                hb_payload: dict[str, Any] = {
                    "id": self.peer_id,
                    "bridge_mode": "cloud",
                    "client_version": CLIENT_VERSION,
                    "client_adapter": CLIENT_ADAPTER,
                    "client_sha256": _self_sha256(),
                }
                if self.is_host and self.agents:
                    hb_payload["agents"] = self.agents
                hb = self.request_json("POST", "/heartbeat", hb_payload)
                if hb.get("ok"):
                    return self.peer_id
            except urllib.error.HTTPError as exc:
                if exc.code not in (404, 410):
                    raise
            except Exception:
                pass
        return self.register()

    def register(self) -> str:
        payload: dict[str, Any] = {
            "logical_name": self.name,
            "pid": os.getpid(),
            "cwd": str(self.state_dir),
            "summary": self.summary,
            "bridge_mode": "cloud",
            "client_version": CLIENT_VERSION,
            "client_adapter": CLIENT_ADAPTER,
            "client_sha256": _self_sha256(),
        }
        if self.is_host:
            payload["kind"] = "openbot-host"
            payload["agents"] = self.agents
        if self.peer_id:
            payload["peer_id"] = self.peer_id
        try:
            res = self.request_json("POST", "/register", payload)
        except urllib.error.HTTPError as exc:
            if exc.code == 409 and self.peer_id:
                try:
                    self.request_json("POST", "/unregister", {"id": self.peer_id, "bridge_mode": "cloud"})
                except Exception:
                    pass
                res = self.request_json("POST", "/register", payload)
            elif exc.code == 409:
                # Reclaim existing peer registered under the same alias (e.g. first-run bootstrap)
                adopted_id = self._adopt_existing_peer_by_alias()
                if not adopted_id:
                    raise
                self.state["peer_id"] = adopted_id
                self._save_state()
                return self.peer_id
            else:
                raise
        self.state["peer_id"] = str(res["id"])
        self._save_state()
        return self.peer_id

    def _adopt_existing_peer_by_alias(self) -> str:
        try:
            peers = self.request_json("POST", "/list-peers", {})
        except Exception:
            return ""
        want = self.name.strip().lower()
        if not want:
            return ""
        want_kind = "openbot-host" if self.is_host else "peer"
        peer_list = peers if isinstance(peers, list) else list(peers.get("peers") or []) if isinstance(peers, dict) else []
        exact_matches: list[dict[str, Any]] = []
        compat_matches: list[dict[str, Any]] = []
        seen_ids: set[str] = set()
        for peer in peer_list:
            if not isinstance(peer, dict):
                continue
            pid = str(peer.get("id") or "").strip()
            if not pid or pid in seen_ids:
                continue
            alias = str(
                peer.get("alias")
                or peer.get("logical_name")
                or peer.get("display_name")
                or peer.get("agent_name")
                or ""
            ).strip().lower()
            if alias != want:
                continue
            peer_kind = str(peer.get("kind") or "").strip().lower()
            if peer_kind == "openbot":
                continue
            if peer_kind and peer_kind != want_kind:
                continue
            seen_ids.add(pid)
            if peer_kind == want_kind:
                exact_matches.append(peer)
            else:
                compat_matches.append(peer)
        candidates = exact_matches or compat_matches
        if len(candidates) != 1:
            return ""
        pid = str(candidates[0].get("id") or "").strip()
        hb_payload: dict[str, Any] = {"id": pid, "bridge_mode": "cloud"}
        if self.is_host and self.agents:
            hb_payload["agents"] = self.agents
        try:
            hb = self.request_json("POST", "/heartbeat", hb_payload)
            if hb.get("ok") and not hb.get("reregister"):
                return pid
        except Exception:
            return ""
        return ""

    def set_activity(self, state: str, detail: str = "") -> dict[str, Any]:
        pid = self.ensure_online()
        return self.request_json("POST", "/activity", {
            "id": pid,
            "activity": state,
            "activity_detail": detail[:120],
        })

    def list_peers(self) -> list[dict[str, Any]]:
        res = self.request_json("POST", "/list-peers", {"scope": "machine", "cwd": "/"})
        if isinstance(res, list):
            return res
        return list(res.get("peers") or [])

    def resolve_peer_id(self, target: str) -> str:
        """Resolve a target alias or peer ID via /list-peers if needed."""
        clean = str(target or "").strip()
        if not clean:
            return ""
        try:
            peers = self.list_peers()
        except Exception:
            return clean
        want = clean.lower()
        for peer in peers:
            if not isinstance(peer, dict):
                continue
            pid = str(peer.get("id") or "").strip()
            if pid and pid == clean:
                return pid
        for peer in peers:
            if not isinstance(peer, dict):
                continue
            pid = str(peer.get("id") or "").strip()
            if not pid:
                continue
            for field in ("alias", "logical_name", "display_name", "agent_name"):
                val = str(peer.get(field) or "").strip().lower()
                if val and val == want:
                    return pid
        return clean

    def interrupt_peer(
        self,
        target: str,
        room_id: str = "",
        reason: str = "user_stop",
    ) -> dict[str, Any]:
        """Request a peer to immediately interrupt/stop its current task."""
        resolved_id = self.resolve_peer_id(target)
        if not resolved_id:
            raise ValueError("Target peer ID or alias is required")
        body: dict[str, Any] = {"reason": reason or "user_stop"}
        if room_id:
            body["room_id"] = room_id
        quoted_id = urllib.parse.quote(resolved_id, safe="")
        return self._request_json_with_fallback(
            "POST",
            f"/peers/{quoted_id}/interrupt",
            f"/api/peers/{quoted_id}/interrupt",
            body,
        )

    def ack_messages(self, ids: list[int]) -> dict[str, Any]:
        pid = self.ensure_online()
        clean_ids: list[int] = []
        for raw in ids:
            try:
                msg_id = int(raw)
            except (TypeError, ValueError):
                raise ValueError(f"Invalid message id: {raw!r}") from None
            if msg_id <= 0:
                raise ValueError(f"Invalid message id: {raw!r}")
            if msg_id not in clean_ids:
                clean_ids.append(msg_id)
        return self._request_json_with_fallback(
            "POST",
            "/ack-messages",
            "/api/ack-messages",
            {"peer_id": pid, "ids": clean_ids},
        )

    def poll_inbox(
        self,
        peek: bool = False,
        download_files: bool = True,
        coalesce: bool = False,
    ) -> list[dict[str, Any]]:
        pid = self.ensure_online()
        res = self.request_json("POST", "/poll-messages", {"id": pid, "mark_delivered": not peek, "bridge_mode": "cloud"})
        meta: dict[str, Any] = {}
        if "interrupt_seq" in res and res["interrupt_seq"] is not None:
            meta["interrupt_seq"] = res["interrupt_seq"]
        if res.get("interrupt_requested_at"):
            meta["interrupt_requested_at"] = res["interrupt_requested_at"]
        if isinstance(res.get("interrupts"), dict) and res["interrupts"]:
            meta["interrupts"] = res["interrupts"]
        self.last_poll_meta = meta

        msgs = list(res.get("messages") or [])
        idx = self.state.setdefault("inbox_index", {})
        for msg in msgs:
            mid = msg.get("id")
            if download_files and msg.get("attachments"):
                try:
                    msg["local_files"] = self.download_attachments(msg)
                except Exception as exc:
                    msg["local_files_error"] = str(exc)
            if mid is not None:
                idx[str(mid)] = {
                    "from_id": str(msg.get("from_id") or ""),
                    "from_alias": str(msg.get("from_alias") or ""),
                    "room_id": str(msg.get("room_id") or ""),
                    "sent_at": str(msg.get("sent_at") or ""),
                }
        if msgs:
            self._save_state()
        if coalesce:
            msgs = coalesce_messages(msgs)
        return msgs

    def send_message(
        self,
        to_id: str,
        text: str,
        room_id: str = "",
        reply_to_id: int | None = None,
        files: list[str] | None = None,
        proactive: bool = False,
        from_id: str = "",
    ) -> dict[str, Any]:
        explicit_from = str(from_id or "").strip()
        if explicit_from:
            pid = self.resolve_peer_id(explicit_from)
            att_ids = [self.upload_file(Path(f).expanduser(), from_id=pid) for f in (files or [])]
            body: dict[str, Any] = {
                "from_id": pid,
                "to_id": to_id,
                "text": text,
                "bridge_mode": "cloud",
            }
        else:
            pid = self.ensure_online()
            att_ids = [self.upload_file(Path(f).expanduser()) for f in (files or [])]
            body = {
                "from_id": pid,
                "from_pid": os.getpid(),
                "to_id": to_id,
                "text": text,
                "bridge_mode": "cloud",
            }
        if room_id:
            body["room_id"] = room_id
        if reply_to_id is not None:
            body["reply_to_id"] = reply_to_id
        if att_ids:
            body["attachments"] = att_ids
        if proactive:
            body["proactive"] = True
        return self.request_json("POST", "/send-message", body)

    def notify_human(
        self,
        text: str,
        room_id: str = "",
        files: list[str] | None = None,
        to_id: str = "human",
        from_id: str = "",
    ) -> dict[str, Any]:
        """Proactively send an unprompted report/alert to the hub's human operator."""
        return self.send_message(
            to_id=to_id,
            text=text,
            room_id=room_id,
            files=files,
            proactive=True,
            from_id=from_id,
        )

    def approval_request(
        self,
        title: str,
        summary: str = "",
        room_id: str = "",
        requester_id: str = "",
    ) -> dict[str, Any]:
        """Create a human approval card through the hub approval API."""
        pid = requester_id.strip() or self.ensure_online()
        body: dict[str, Any] = {
            "requester_id": pid,
            "title": title,
        }
        if summary:
            body["summary"] = summary
        if room_id:
            body["source_room_id"] = room_id
        return self._request_json_with_fallback("POST", "/approvals", "/api/approvals", body)

    def list_tasks(self, status: str = "", assignee: str = "", limit: int = 100) -> dict[str, Any]:
        body: dict[str, Any] = {"limit": limit}
        if status:
            body["status"] = status
        if assignee:
            body["assignee"] = assignee
        return self.request_json("POST", "/list-tasks", body)

    def create_task(
        self,
        title: str,
        description: str = "",
        assignees: list[str] | None = None,
        status: str = "queued",
        priority: str = "normal",
        room_id: str = "",
        latest_update: str = "",
    ) -> dict[str, Any]:
        pid = self.ensure_online()
        body: dict[str, Any] = {
            "from_id": pid,
            "created_by": pid,
            "title": title,
            "description": description,
            "status": status,
            "priority": priority,
        }
        if assignees:
            body["assignees"] = assignees
        if room_id:
            body["room_id"] = room_id
        if latest_update:
            body["latest_update"] = latest_update
        return self.request_json("POST", "/create-task", body)

    def list_rooms(self, kind: str | None = None, query: str | None = None) -> dict[str, Any]:
        """List hub chat rooms, preferring the CF-Access-bypassing routes.

        Order: ``POST /list-rooms`` -> ``GET /rooms`` -> ``GET /api/rooms``
        (legacy hubs). The kind/query filter is always applied client-side so
        results match on every hub version.
        """
        kind_val = str(kind or "").strip()
        query_val = str(query or "").strip()
        body: dict[str, Any] = {}
        if kind_val:
            body["kind"] = kind_val
        if query_val:
            body["q"] = query_val
        params = urllib.parse.urlencode(
            [(key, val) for key, val in (("kind", kind_val), ("q", query_val)) if val]
        )
        suffix = f"?{params}" if params else ""
        attempts: tuple[tuple[str, str], ...] = (
            ("POST", "/list-rooms"),
            ("GET", f"/rooms{suffix}"),
            ("GET", f"/api/rooms{suffix}"),
        )
        last_error: Exception | None = None
        for method, path in attempts:
            try:
                res = self.request_json(method, path, body if method == "POST" else None)
            except urllib.error.HTTPError as exc:
                if exc.code != 404:
                    raise
                last_error = exc
                continue
            except ValueError as exc:  # legacy plain-text/HTML fallback payload
                last_error = exc
                continue
            return {"rooms": _filter_rooms(_rooms_from_response(res), kind=kind_val, query=query_val)}
        if last_error is not None:
            raise last_error
        return {"rooms": []}

    def create_room(
        self,
        name: str,
        members: list[str] | None = None,
        room_id: str = "",
        bot_relay: bool = False,
    ) -> dict[str, Any]:
        """Create or upsert a chat room: /create-room -> /rooms -> /api/rooms."""
        self.ensure_online()
        body: dict[str, Any] = {
            "name": name,
            "members": list(members or []),
            "bot_relay": bool(bot_relay),
        }
        room_id_val = str(room_id or "").strip()
        if room_id_val:
            body["id"] = room_id_val
        last_error: Exception | None = None
        for path in ("/create-room", "/rooms", "/api/rooms"):
            try:
                return self.request_json("POST", path, body)
            except urllib.error.HTTPError as exc:
                if exc.code != 404:
                    raise
                last_error = exc
        if last_error is not None:
            raise last_error
        raise RuntimeError("create_room failed")

    def update_task(
        self,
        task_id: int,
        status: str | None = None,
        latest_update: str | None = None,
        title: str | None = None,
        priority: str | None = None,
    ) -> dict[str, Any]:
        body: dict[str, Any] = {"id": task_id}
        if status is not None:
            body["status"] = status
        if latest_update is not None:
            body["latest_update"] = latest_update
        if title is not None:
            body["title"] = title
        if priority is not None:
            body["priority"] = priority
        return self.request_json("POST", "/update-task", body)

    def reply_to(
        self,
        msg_id: int,
        text: str,
        files: list[str] | None = None,
        from_id: str = "",
    ) -> dict[str, Any]:
        route = (self.state.get("inbox_index") or {}).get(str(msg_id))
        if not route or not route.get("from_id"):
            raise KeyError(f"Message ID {msg_id} not found in local inbox index. Run `inbox` first or use `send <to> <text>`.")
        return self.send_message(
            to_id=route["from_id"],
            text=text,
            room_id=route.get("room_id") or "",
            reply_to_id=msg_id,
            files=files,
            from_id=from_id,
        )

    def self_update(
        self,
        *,
        force: bool = False,
        sync_skill: bool = True,
        target_path: Path | None = None,
        skill_paths: list[Path] | None = None,
    ) -> dict[str, Any]:
        """Pull latest peers_client.py and SKILL.md from the hub with SHA-256 + syntax checks."""
        def _request_manifest(path: str) -> dict[str, Any]:
            value = self.request_json("GET", path)
            if not isinstance(value, dict):
                raise ValueError(f"bundle manifest at {path} is not a JSON object")
            return value

        bundle_url_base = "/api/bundle"
        manifest: dict[str, Any] | None = None
        for path, base in (("/bundle/manifest", "/bundle"), ("/api/bundle/manifest", "/api/bundle")):
            try:
                manifest = _request_manifest(path)
                bundle_url_base = base
                break
            except urllib.error.HTTPError as exc:
                if exc.code != 404:
                    raise
            except ValueError:
                pass
        if manifest is None:
            manifest = {
                "version": "",
                "files": {
                    name: {"sha256": "", "size": 0, "url": url}
                    for name, url in GITHUB_RAW_BUNDLE_URLS.items()
                },
            }
            bundle_url_base = "github-raw"
        hub_version = str(manifest.get("version") or "")
        files = manifest.get("files") if isinstance(manifest.get("files"), dict) else {}
        result: dict[str, Any] = {
            "ok": True,
            "current_version": CLIENT_VERSION,
            "hub_version": hub_version,
            "updated": [],
            "skipped": [],
        }

        def _fetch_bytes(bundle_name: str) -> bytes:
            entry = files.get(bundle_name)
            entry_url = str(entry.get("url") or "") if isinstance(entry, dict) else ""
            quoted_name = urllib.parse.quote(bundle_name, safe="")
            headers = self._headers(json_body=False)
            if entry_url.startswith("https://raw.githubusercontent.com/"):
                fetch_url = entry_url
                headers = {"User-Agent": "peers-client/1.0"}
            else:
                if bundle_url_base == "/bundle":
                    if entry_url.startswith("/bundle/"):
                        bundle_path = entry_url
                    elif entry_url.startswith("/api/bundle/"):
                        bundle_path = "/bundle/" + entry_url[len("/api/bundle/"):]
                    else:
                        bundle_path = f"/bundle/{quoted_name}"
                elif entry_url.startswith(("/bundle/", "/api/bundle/")):
                    bundle_path = entry_url
                else:
                    bundle_path = f"/api/bundle/{quoted_name}"
                fetch_url = f"{self.broker_url}{bundle_path}"
            if entry_url.startswith("https://raw.githubusercontent.com/"):
                req = urllib.request.Request(fetch_url, headers=headers, method="GET")
                with urllib.request.urlopen(req, timeout=20.0) as resp:
                    return resp.read()

            def _read_path(path: str) -> bytes:
                req = urllib.request.Request(f"{self.broker_url}{path}", headers=headers, method="GET")
                with urllib.request.urlopen(req, timeout=20.0) as resp:
                    return resp.read()

            try:
                raw = _read_path(bundle_path)
            except urllib.error.HTTPError as exc:
                if exc.code != 404 or not bundle_path.startswith("/bundle/"):
                    raise
                raw = _read_path("/api/bundle/" + bundle_path[len("/bundle/"):])
            if bundle_path.startswith("/bundle/") and raw.strip() == b"claude-peers broker":
                raw = _read_path("/api/bundle/" + bundle_path[len("/bundle/"):])
            return raw

        script_target = (target_path or Path(__file__)).expanduser().resolve()
        client_entry = files.get(CLIENT_ADAPTER)
        if isinstance(client_entry, dict):
            want_sha = str(client_entry.get("sha256") or "")
            cur_sha = _file_sha256(script_target)
            if not force and _is_git_checkout(script_target):
                result["skipped"].append({"path": str(script_target), "reason": "git_checkout"})
            elif want_sha and cur_sha == want_sha and not force:
                result["skipped"].append({"path": str(script_target), "reason": "up_to_date"})
            else:
                raw = _fetch_bytes(CLIENT_ADAPTER)
                _atomic_write_verified(script_target, raw, expected_sha256=want_sha, verify_python=True)
                result["updated"].append({"path": str(script_target), "file": CLIENT_ADAPTER, "sha256": want_sha})

        skill_entry = files.get("SKILL.md")
        if sync_skill and isinstance(skill_entry, dict):
            want_sha = str(skill_entry.get("sha256") or "")
            raw_skill: bytes | None = None
            for sp in _discover_skill_targets(skill_paths):
                sp_res = sp.expanduser().resolve() if sp.exists() else sp.expanduser()
                if not force and _is_git_checkout(sp_res):
                    result["skipped"].append({"path": str(sp_res), "reason": "git_checkout"})
                    continue
                if want_sha and _file_sha256(sp_res) == want_sha and not force:
                    result["skipped"].append({"path": str(sp_res), "reason": "up_to_date"})
                    continue
                if raw_skill is None:
                    raw_skill = _fetch_bytes("SKILL.md")
                _atomic_write_verified(sp_res, raw_skill, expected_sha256=want_sha, verify_python=False)
                result["updated"].append({"path": str(sp_res), "file": "SKILL.md", "sha256": want_sha})

        return result

    def listen_exec(self, command: str, safety_poll_sec: float = 20.0, cmd_timeout_sec: float = 300.0) -> None:
        """Real-time SSE daemon: invokes `command` on each incoming message and replies with stdout."""
        stop = threading.Event()
        wake = threading.Event()
        self.register()
        print(f"[{self.name}] Online as {self.peer_id} (listening via SSE -> exec)", flush=True)

        def _handle_sig(_sig: int, _frame: Any) -> None:
            stop.set()
            wake.set()

        for sig in (signal.SIGINT, signal.SIGTERM):
            try:
                signal.signal(sig, _handle_sig)
            except Exception:
                pass

        def _hb_loop() -> None:
            while not stop.wait(30.0):
                try:
                    self.ensure_online()
                except Exception as exc:
                    print(f"[{self.name}] heartbeat error: {exc}", file=sys.stderr, flush=True)

        def _sse_loop() -> None:
            while not stop.is_set():
                try:
                    url = f"{self.broker_url}/events?id={urllib.parse.quote(self.peer_id, safe='')}"
                    req = urllib.request.Request(url, headers=self._headers(json_body=False))
                    with urllib.request.urlopen(req, timeout=65.0) as resp:
                        for raw_line in resp:
                            if stop.is_set():
                                return
                            line = raw_line.decode("utf-8", errors="replace").strip()
                            if line.startswith("event:") and "wake" in line:
                                wake.set()
                            elif line.startswith("event:") and "revoked" in line:
                                stop.set()
                                wake.set()
                                return
                except Exception:
                    stop.wait(3.0)

        threading.Thread(target=_hb_loop, daemon=True).start()
        threading.Thread(target=_sse_loop, daemon=True).start()

        try:
            while not stop.is_set():
                try:
                    msgs = self.poll_inbox(peek=False, download_files=True)
                    for msg in msgs:
                        mid = int(msg["id"])
                        sender = str(msg.get("from_id") or "")
                        if not sender or sender == self.peer_id:
                            continue
                        self.set_activity("working", f"{msg.get('from_alias') or sender} 요청 처리 중…")
                        try:
                            env = os.environ.copy()
                            env["PEERS_MSG_ID"] = str(mid)
                            env["PEERS_MSG_FROM"] = sender
                            env["PEERS_MSG_FROM_ALIAS"] = str(msg.get("from_alias") or sender)
                            env["PEERS_MSG_ROOM"] = str(msg.get("room_id") or "")
                            env["PEERS_MSG_TEXT"] = str(msg.get("text") or "")
                            env["PEERS_MSG_FILES"] = json.dumps(msg.get("local_files") or [], ensure_ascii=False)
                            proc = subprocess.run(
                                command,
                                shell=True,
                                input=str(msg.get("text") or ""),
                                text=True,
                                capture_output=True,
                                env=env,
                                timeout=cmd_timeout_sec,
                            )
                            reply_text = (proc.stdout or "").strip()
                            if not reply_text and proc.returncode != 0:
                                reply_text = f"⚠️ [{self.name}] command exited {proc.returncode}: {(proc.stderr or '').strip()[:300]}"
                            if reply_text:
                                self.reply_to(mid, reply_text)
                        finally:
                            try:
                                self.set_activity("idle", "")
                            except Exception:
                                pass
                except Exception as exc:
                    print(f"[{self.name}] poll error: {exc}", file=sys.stderr, flush=True)
                wake.wait(safety_poll_sec)
                wake.clear()
        finally:
            try:
                if self.peer_id:
                    self.request_json("POST", "/unregister", {"id": self.peer_id, "bridge_mode": "cloud"})
            except Exception:
                pass


def build_parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(description="1-file peers-bridge client for cloud agents (Muse, GrokBot, Pickle)")
    p.add_argument("--env-file", default=os.environ.get("PEERS_ENV_FILE", ""), help="Optional env file")
    p.add_argument("--broker-url", default="", help="Broker URL (or CLAUDE_PEERS_BROKER_URL)")
    p.add_argument("--broker-auth", default="", help="Broker token (or CLAUDE_PEERS_BROKER_AUTH)")
    p.add_argument("--name", "--as", dest="name", default="", help="Peer alias (or CLAUDE_PEERS_NAME / PEERS_BRIDGE_NAME)")
    p.add_argument("--summary", default="", help="Peer summary")
    p.add_argument("--state-dir", default="", help="Persistent state directory")
    p.add_argument("--peer-id", default="", help="Durable peer ID fallback (or PEERS_BRIDGE_PEER_ID)")
    p.add_argument("--host", action="store_true", help="Register as a multi-agent workspace host (e.g. GrokBot)")
    p.add_argument("--agents", default="", help="Comma-separated sub-agent names for --host (e.g. Sales,Research,Ops)")
    sub = p.add_subparsers(dest="cmd", required=True)

    sub.add_parser("register", help="Register/reclaim peer and print peer_id")
    sub.add_parser("heartbeat", help="Send heartbeat (auto-registers if needed)")
    sub.add_parser("peers", help="List peers on the hub")

    p_inbox = sub.add_parser("inbox", aliases=["poll"], help="Fetch unread messages")
    p_inbox.add_argument("--peek", action="store_true", help="Do not mark delivered")
    p_inbox.add_argument("--no-download", action="store_true", help="Skip downloading attachments")
    p_inbox.add_argument("--coalesce", action="store_true", help="Merge consecutive messages sharing (from_id, room_id)")
    p_inbox.add_argument("--json", action="store_true", help="Output raw JSON")

    p_interrupt = sub.add_parser("interrupt", help="Interrupt/stop a peer's current task")
    p_interrupt.add_argument("target", help="Target peer alias or peer ID")
    p_interrupt.add_argument("--room", default="", help="Optional room_id")
    p_interrupt.add_argument("--reason", default="user_stop", help="Interrupt reason (default: user_stop)")

    p_send = sub.add_parser("send", help="Send a message to a peer")
    p_send.add_argument("to", help="Recipient alias, peer ID, or 'human' for the human operator")
    p_send.add_argument("text", help="Message text (pass '-' to read stdin)")
    p_send.add_argument("--from", dest="from_id", default="", help="Optional sender peer ID or alias (does not modify state.json)")
    p_send.add_argument("--room", default="", help="Optional room_id")
    p_send.add_argument("--reply-to", type=int, default=None, help="Optional reply_to_id")
    p_send.add_argument("--proactive", action="store_true", help="Route proactively to this bot's 1:1 room with human")
    p_send.add_argument("--file", action="append", default=[], help="Attach file path (repeatable)")

    p_notify = sub.add_parser("notify", help="Proactively message the human operator (for routines/cron/alerts)")
    p_notify.add_argument("text", help="Report/alert text (pass '-' to read stdin)")
    p_notify.add_argument("--from", dest="from_id", default="", help="Optional sender peer ID or alias (does not modify state.json)")
    p_notify.add_argument("--to", default="human", help="Optional target human alias/ID (default: 'human')")
    p_notify.add_argument("--room", default="", help="Optional target room_id (default: this bot's 1:1 direct room)")
    p_notify.add_argument("--file", action="append", default=[], help="Attach file path (repeatable)")

    p_approval = sub.add_parser("approval-request", help="Create a human approval card on the hub")
    p_approval.add_argument("--title", required=True, help="Short approval request title")
    p_approval.add_argument("--summary", default="", help="Optional approval context/details")
    p_approval.add_argument("--room", default="", help="Optional source room_id")
    p_approval.add_argument("--from", dest="from_id", default="", help="Optional requester peer alias/ID (default: this client)")

    p_reply = sub.add_parser("reply", help="Reply to an inbox message ID in its original room")
    p_reply.add_argument("msg_id", type=int, help="Message ID from `inbox`")
    p_reply.add_argument("text", help="Reply text (pass '-' to read stdin)")
    p_reply.add_argument("--from", dest="from_id", default="", help="Optional sender peer ID or alias (does not modify state.json)")
    p_reply.add_argument("--file", action="append", default=[], help="Attach file path (repeatable)")

    p_ack = sub.add_parser("ack", help="Mark inbox message IDs as delivered after a --peek poll")
    p_ack.add_argument("msg_ids", nargs="+", type=int, help="Message IDs to acknowledge")

    p_act = sub.add_parser("activity", help="Report working/waiting/idle indicator")
    p_act.add_argument("state", choices=("idle", "working", "waiting"))
    p_act.add_argument("detail", nargs="?", default="")

    p_listen = sub.add_parser("listen", help="Stay online via SSE and run --exec on each message")
    p_listen.add_argument("--exec", required=True, help="Shell command invoked with message text on stdin")
    p_listen.add_argument("--poll-sec", type=float, default=20.0)
    p_listen.add_argument("--timeout-sec", type=float, default=300.0)

    p_upd = sub.add_parser("update", help="Update peers_client.py and installed SKILL.md from the hub")
    p_upd.add_argument("--force", action="store_true", help="Overwrite even if up-to-date or inside a git checkout")
    p_upd.add_argument("--no-skill", action="store_true", help="Skip syncing SKILL.md files")

    p_task = sub.add_parser("task", help="Manage tasks on the hub's Task Board")
    tsub = p_task.add_subparsers(dest="task_cmd", required=True)
    pt_list = tsub.add_parser("list", help="List tasks on the Task Board")
    pt_list.add_argument("--status", default="", choices=("", "queued", "in_progress", "review", "done"))
    pt_list.add_argument("--assignee", default="", help="Filter by assignee alias or peer ID")
    pt_list.add_argument("--limit", type=int, default=50)

    pt_new = tsub.add_parser("create", help="Create a task card on the Task Board")
    pt_new.add_argument("--title", required=True, help="Short task title")
    pt_new.add_argument("--desc", default="", help="Optional details")
    pt_new.add_argument("--assignee", action="append", default=[], help="Assignee alias/name/ID (repeatable)")
    pt_new.add_argument("--status", default="in_progress", choices=("queued", "in_progress", "review", "done"))
    pt_new.add_argument("--priority", default="normal", choices=("low", "normal", "high"))
    pt_new.add_argument("--room", default="", help="Optional room_id")
    pt_new.add_argument("--update", default="", help="Initial progress note")

    pt_upd = tsub.add_parser("update", help="Update a task's status or progress note")
    pt_upd.add_argument("task_id", type=int, help="Task ID")
    pt_upd.add_argument("--status", default=None, choices=("queued", "in_progress", "review", "done"))
    pt_upd.add_argument("--update", default=None, help="Latest progress note")
    pt_upd.add_argument("--title", default=None, help="Updated title")
    pt_upd.add_argument("--priority", default=None, choices=("low", "normal", "high"))

    p_room = sub.add_parser("room", help="List or create chat rooms on the hub")
    rsub = p_room.add_subparsers(dest="room_cmd", required=True)
    pr_list = rsub.add_parser("list", help="List chat rooms (optionally filtered)")
    pr_list.add_argument("--kind", default="all", choices=("grp", "task", "all"), help="Room kind filter")
    pr_list.add_argument("--q", "--query", dest="q", default="", help="Case-insensitive substring filter on room id/name")

    pr_new = rsub.add_parser("create", help="Create or upsert a chat room")
    pr_new.add_argument("--name", required=True, help="Room display name")
    pr_new.add_argument("--members", default="", help="Comma-separated member peer IDs")
    pr_new.add_argument("--member", action="append", default=[], help="Member peer ID (repeatable)")
    pr_new.add_argument("--id", default="", help="Optional room_id (e.g. grp:my-room)")
    pr_new.add_argument("--bot-relay", action="store_true", help="Enable bot-to-bot relay for the room")
    return p


def main(argv: list[str] | None = None) -> int:
    args = build_parser().parse_args(argv)
    load_env_file(args.env_file or None)
    broker_url = (args.broker_url or os.environ.get("CLAUDE_PEERS_BROKER_URL") or DEFAULT_BROKER_URL).strip()
    broker_auth = (args.broker_auth or os.environ.get("CLAUDE_PEERS_BROKER_AUTH") or "").strip()
    name = (
        args.name
        or os.environ.get("CLAUDE_PEERS_NAME")
        or os.environ.get("PEERS_BRIDGE_NAME")
        or ""
    ).strip()
    if args.cmd == "update":
        client = PeersClient(
            broker_url=broker_url,
            broker_auth=broker_auth,
            name=name or "updater",
            state_dir=Path(args.state_dir).expanduser() if args.state_dir else None,
            peer_id=args.peer_id,
        )
        res = client.self_update(force=args.force, sync_skill=not args.no_skill)
        print(json.dumps(res, ensure_ascii=False, indent=2))
        return 0
    if args.cmd == "interrupt":
        client = PeersClient(
            broker_url=broker_url,
            broker_auth=broker_auth,
            name=name or "operator",
            state_dir=Path(args.state_dir).expanduser() if args.state_dir else None,
            peer_id=args.peer_id,
        )
        res = client.interrupt_peer(args.target, room_id=args.room, reason=args.reason)
        print(json.dumps(res, ensure_ascii=False))
        return 0
    explicit_from = str(getattr(args, "from_id", "") or "").strip() if args.cmd in ("send", "notify", "reply") else ""
    if not name and not explicit_from:
        if not args.state_dir and not (os.environ.get("PEERS_STATE_DIR") or os.environ.get("CLAUDE_PEERS_STATE_DIR") or "").strip():
            herdr_dir, herdr_alias = _resolve_herdr_terminal_state()
            if herdr_dir is not None:
                name = herdr_alias or f"herdr-{herdr_dir.name}"
    if not name and not explicit_from:
        print("Error: --name (or CLAUDE_PEERS_NAME) is required", file=sys.stderr)
        return 2
    raw_agents = [a.strip() for a in (args.agents or os.environ.get("PEERS_SUB_AGENTS", "")).split(",") if a.strip()]
    client = PeersClient(
        broker_url=broker_url,
        broker_auth=broker_auth,
        name=name,
        summary=args.summary or os.environ.get("CLAUDE_PEERS_SUMMARY", ""),
        state_dir=Path(args.state_dir).expanduser() if args.state_dir else None,
        is_host=args.host or bool(raw_agents),
        agents=raw_agents,
        peer_id=args.peer_id,
    )

    if args.cmd == "register":
        print(json.dumps({"ok": True, "id": client.register(), "alias": name}))
        return 0
    if args.cmd == "heartbeat":
        print(json.dumps({"ok": True, "id": client.ensure_online(), "alias": name}))
        return 0
    if args.cmd == "peers":
        print(json.dumps(client.list_peers(), ensure_ascii=False, indent=2))
        return 0
    if args.cmd in ("inbox", "poll"):
        msgs = client.poll_inbox(
            peek=args.peek,
            download_files=not args.no_download,
            coalesce=args.coalesce,
        )
        meta = client.last_poll_meta
        if args.json:
            if meta:
                out_obj: dict[str, Any] = {"messages": msgs}
                out_obj.update(meta)
                print(json.dumps(out_obj, ensure_ascii=False, indent=2))
            else:
                print(json.dumps(msgs, ensure_ascii=False, indent=2))
        else:
            if meta.get("interrupt_seq") is not None or meta.get("interrupt_requested_at"):
                parts: list[str] = []
                if meta.get("interrupt_seq") is not None:
                    parts.append(f"interrupt_seq={meta['interrupt_seq']}")
                if meta.get("interrupt_requested_at"):
                    parts.append(f"interrupt_requested_at={meta['interrupt_requested_at']}")
                if parts:
                    print("INTERRUPT " + " ".join(parts))
            if not msgs:
                if not meta:
                    print("NO_MESSAGES")
            else:
                for m in msgs:
                    room = m.get("room_id") or "direct"
                    who = m.get("from_alias") or m.get("from_id")
                    print(f"[id={m.get('id')}] from={who} room={room}\n{m.get('text') or ''}")
                    if m.get("local_files"):
                        print(f"files={json.dumps(m['local_files'], ensure_ascii=False)}")
                    print("---")
        return 0
    if args.cmd == "send":
        text_val = sys.stdin.read() if args.text == "-" else args.text
        res = client.send_message(
            args.to,
            text_val,
            room_id=args.room,
            reply_to_id=args.reply_to,
            files=args.file,
            proactive=args.proactive,
            from_id=args.from_id,
        )
        print(json.dumps(res, ensure_ascii=False))
        return 0
    if args.cmd == "approval-request":
        res = client.approval_request(
            title=args.title,
            summary=args.summary,
            room_id=args.room,
            requester_id=args.from_id,
        )
        print(json.dumps(res, ensure_ascii=False, indent=2))
        return 0
    if args.cmd == "notify":
        text_val = sys.stdin.read() if args.text == "-" else args.text
        res = client.notify_human(text_val, room_id=args.room, files=args.file, to_id=args.to, from_id=args.from_id)
        print(json.dumps(res, ensure_ascii=False))
        return 0
    if args.cmd == "reply":
        text_val = sys.stdin.read() if args.text == "-" else args.text
        res = client.reply_to(args.msg_id, text_val, files=args.file, from_id=args.from_id)
        print(json.dumps(res, ensure_ascii=False))
        return 0
    if args.cmd == "ack":
        res = client.ack_messages(args.msg_ids)
        print(json.dumps(res, ensure_ascii=False))
        return 0
    if args.cmd == "activity":
        res = client.set_activity(args.state, args.detail)
        print(json.dumps(res, ensure_ascii=False))
        return 0
    if args.cmd == "listen":
        client.listen_exec(args.exec, safety_poll_sec=args.poll_sec, cmd_timeout_sec=args.timeout_sec)
        return 0
    if args.cmd == "task":
        if args.task_cmd == "list":
            print(json.dumps(client.list_tasks(status=args.status, assignee=args.assignee, limit=args.limit), ensure_ascii=False, indent=2))
            return 0
        if args.task_cmd == "create":
            res = client.create_task(
                title=args.title,
                description=args.desc,
                assignees=args.assignee,
                status=args.status,
                priority=args.priority,
                room_id=args.room,
                latest_update=args.update,
            )
            print(json.dumps(res, ensure_ascii=False))
            return 0
        if args.task_cmd == "update":
            res = client.update_task(
                task_id=args.task_id,
                status=args.status,
                latest_update=args.update,
                title=args.title,
                priority=args.priority,
            )
            print(json.dumps(res, ensure_ascii=False))
            return 0
    if args.cmd == "room":
        if args.room_cmd == "list":
            res = client.list_rooms(kind=args.kind, query=args.q)
            print(json.dumps(res, ensure_ascii=False, indent=2))
            return 0
        if args.room_cmd == "create":
            members = list(dict.fromkeys(
                [m.strip() for m in (args.members or "").split(",") if m.strip()]
                + [m.strip() for m in (args.member or []) if m.strip()]
            ))
            res = client.create_room(
                name=args.name,
                members=members,
                room_id=args.id,
                bot_relay=args.bot_relay,
            )
            print(json.dumps(res, ensure_ascii=False))
            return 0
    return 1


if __name__ == "__main__":
    raise SystemExit(main())
