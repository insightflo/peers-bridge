#!/usr/bin/env python3
"""Universal service-bot bridge for peers-bridge.

Connects external SaaS / API / Webhook / persistent-browser bots (e.g. Grok, Muse,
Pickle, OpenAI-compatible endpoints, or custom webhooks) as first-class peers on
the peers-bridge hub with:
  - SSE zero-polling wake push + heartbeat liveness + automatic re-registration
  - Live `working` / `waiting` / `idle` activity reporting (drives dashboard `•••` typing)
  - Update-safe persistent state separated under ~/.peers-bridge/services/<name>/
  - Graceful NeedsLoginError handling (marks peer `waiting` + notifies chat instead of crashing)
  - Full room_id, reply_to_id, and up-to-100MB attachment download/upload propagation

Examples:
  # 1) API bot (Grok / OpenAI-compatible)
  python3 service_bridge.py --adapter api --preset grok --name GrokBot

  # 2) Web-login SaaS bot (Muse) — step A: one-time human login
  python3 service_bridge.py --adapter web --preset muse --name Muse --login
  # step B: run bridge daemon
  python3 service_bridge.py --adapter web --preset muse --name Muse

  # 3) Custom webhook bot
  python3 service_bridge.py --adapter webhook --name PickleBot --config pickle.json
"""

from __future__ import annotations

import argparse
import hashlib
import json
import mimetypes
import os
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
from typing import Any

from service_adapters import AdapterReply, IncomingTurn, NeedsLoginError, ServiceAdapter
from service_adapters.api_chat import ApiChatAdapter
from service_adapters.base import default_state_dir, slugify
from service_adapters.webhook import WebhookAdapter

USER_AGENT = "peers-bridge-service/1.0"
BRIDGE_VERSION = "0.3.41"
BRIDGE_ADAPTER = "service_bridge.py"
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


def self_update_from_hub(broker_url: str, broker_auth: str, *, force: bool = False) -> dict[str, Any]:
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

    manifest = json.loads(_fetch("/api/bundle/manifest").decode("utf-8"))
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
    script_target = Path(__file__).resolve()
    entry = files.get(BRIDGE_ADAPTER)
    if isinstance(entry, dict):
        want_sha = str(entry.get("sha256") or "")
        if not force and _is_git_checkout(script_target):
            result["skipped"].append({"path": str(script_target), "reason": "git_checkout"})
        elif want_sha and _file_sha256(script_target) == want_sha and not force:
            result["skipped"].append({"path": str(script_target), "reason": "up_to_date"})
        else:
            raw = _fetch(f"/api/bundle/{urllib.parse.quote(BRIDGE_ADAPTER, safe='')}")
            _atomic_write_verified(script_target, raw, expected_sha256=want_sha, verify_python=True)
            result["script_updated"] = True
            result["updated"].append({"path": str(script_target), "file": BRIDGE_ADAPTER, "sha256": want_sha})
    return result
DEFAULT_HEARTBEAT_SEC = 15.0
DEFAULT_SAFETY_POLL_SEC = 20.0
DEFAULT_ATTACHMENT_DIR = os.path.expanduser("~/.peers-bridge/attachments")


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
        Path.home() / ".config" / "peers-bridge" / "service.env",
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


class HubClient:
    """Minimal stdlib HTTP + SSE client for the peers-bridge broker."""

    def __init__(self, broker_url: str, broker_auth: str = "") -> None:
        self.broker_url = broker_url.rstrip("/")
        self.broker_auth = _normalize_auth(broker_auth)

    def _headers(self, content_type: str | None = "application/json") -> dict[str, str]:
        headers = {"User-Agent": USER_AGENT}
        if content_type:
            headers["Content-Type"] = content_type
        if self.broker_auth:
            headers["Authorization"] = self.broker_auth
        return headers

    def post_json(self, path: str, payload: dict[str, Any], timeout: float = 15.0) -> dict[str, Any]:
        req = urllib.request.Request(
            self.broker_url + path,
            data=json.dumps(payload).encode("utf-8"),
            headers=self._headers("application/json"),
            method="POST",
        )
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            raw = resp.read().decode("utf-8", errors="replace")
            return json.loads(raw) if raw.strip() else {}

    def download_attachment(self, att_id: str, dest_path: Path) -> Path:
        dest_path.parent.mkdir(parents=True, exist_ok=True)
        req = urllib.request.Request(
            f"{self.broker_url}/attachments/{urllib.parse.quote(att_id, safe='')}",
            headers=self._headers(None),
            method="GET",
        )
        with urllib.request.urlopen(req, timeout=60.0) as resp:
            dest_path.write_bytes(resp.read())
        return dest_path

    def upload_attachment(self, file_path: Path, uploaded_by: str) -> str:
        boundary = f"----PeersServiceBoundary{uuid.uuid4().hex}"
        mime = mimetypes.guess_type(file_path.name)[0] or "application/octet-stream"
        data = file_path.read_bytes()
        body = (
            f"--{boundary}\r\n"
            f'Content-Disposition: form-data; name="file"; filename="{file_path.name}"\r\n'
            f"Content-Type: {mime}\r\n\r\n"
        ).encode("utf-8") + data + f"\r\n--{boundary}--\r\n".encode("utf-8")
        req = urllib.request.Request(
            f"{self.broker_url}/attachments?uploaded_by={urllib.parse.quote(uploaded_by, safe='')}",
            data=body,
            headers=self._headers(f"multipart/form-data; boundary={boundary}"),
            method="POST",
        )
        with urllib.request.urlopen(req, timeout=120.0) as resp:
            parsed = json.loads(resp.read().decode("utf-8"))
        return str(parsed["id"])


class ServiceBridgeDaemon:
    """Runs one ServiceAdapter as a live, update-safe peer on the peers-bridge hub."""

    def __init__(
        self,
        *,
        hub: HubClient,
        adapter: ServiceAdapter,
        alias: str,
        summary: str = "",
        state_dir: Path | None = None,
        attachment_dir: str | None = None,
        heartbeat_sec: float = DEFAULT_HEARTBEAT_SEC,
        safety_poll_sec: float = DEFAULT_SAFETY_POLL_SEC,
    ) -> None:
        self.hub = hub
        self.adapter = adapter
        self.alias = alias
        self.summary = summary or f"{adapter.adapter_type} service bridge"
        self.state_dir = state_dir or adapter.state_dir
        self.state_file = self.state_dir / "bridge-state.json"
        self.attachment_dir = Path(attachment_dir or os.environ.get("PEERS_BRIDGE_ATTACHMENT_DIR") or DEFAULT_ATTACHMENT_DIR).expanduser()
        self.heartbeat_sec = heartbeat_sec
        self.safety_poll_sec = safety_poll_sec

        self.peer_id: str | None = None
        self._saved_peer_id: str | None = None
        self._stop = threading.Event()
        self._wake = threading.Event()
        self._revoked = False
        self._seen_ids: set[int] = set()
        self._last_login_notice_room: dict[str, float] = {}
        self._last_quota_notice_peer: dict[str, float] = {}
        self._load_state()

    def _load_state(self) -> None:
        if not self.state_file.is_file():
            return
        try:
            data = json.loads(self.state_file.read_text(encoding="utf-8"))
            seen = data.get("seen_message_ids") or []
            self._seen_ids = {int(x) for x in seen[-500:] if isinstance(x, int)}
            saved_id = data.get("peer_id")
            if isinstance(saved_id, str) and saved_id.strip():
                self._saved_peer_id = saved_id.strip()
        except Exception:
            self._seen_ids = set()

    def _save_state(self, auth_status: str = "ok", last_error: str = "") -> None:
        self.state_dir.mkdir(parents=True, exist_ok=True)
        payload = {
            "alias": self.alias,
            "adapter": self.adapter.adapter_type,
            "peer_id": self.peer_id,
            "auth_status": auth_status,
            "last_error": last_error,
            "seen_message_ids": sorted(self._seen_ids)[-500:],
            "updated_at": datetime.now(timezone.utc).isoformat(),
        }
        tmp = self.state_file.with_suffix(".json.tmp")
        tmp.write_text(json.dumps(payload, ensure_ascii=False, indent=2), encoding="utf-8")
        os.replace(tmp, self.state_file)

    def register(self) -> str:
        # Try adopting the saved peer_id via heartbeat first (avoids 409 Conflict when
        # the peer is already online in hybrid/cloud mode).
        if self._saved_peer_id:
            try:
                hb = self.hub.post_json("/heartbeat", {
                    "id": self._saved_peer_id,
                    "logical_name": self.alias,
                    "client_version": BRIDGE_VERSION,
                    "client_adapter": BRIDGE_ADAPTER,
                    "client_sha256": _self_sha256(),
                })
                if hb.get("ok") and not hb.get("reregister"):
                    self.peer_id = self._saved_peer_id
                    self._save_state("ok")
                    return self.peer_id
            except Exception:
                pass
        payload = {
            "logical_name": self.alias,
            "pid": os.getpid(),
            "cwd": str(self.state_dir),
            "summary": self.summary,
            "client_version": BRIDGE_VERSION,
            "client_adapter": BRIDGE_ADAPTER,
            "client_sha256": _self_sha256(),
        }
        try:
            res = self.hub.post_json("/register", payload)
        except urllib.error.HTTPError as exc:
            if exc.code == 409:
                # Reclaim an existing managed/cloud peer with the same alias (e.g. migrating machines).
                existing_id = self._saved_peer_id
                if not existing_id:
                    try:
                        listed = self.hub.post_json("/list-peers", {"scope": "machine"})
                        peers_arr = listed.get("peers") if isinstance(listed, dict) else listed
                        if isinstance(peers_arr, list):
                            for p in peers_arr:
                                if isinstance(p, dict) and str(p.get("alias") or "").strip().lower() == self.alias.strip().lower():
                                    existing_id = str(p.get("id") or "").strip() or None
                                    break
                    except Exception:
                        pass
                if existing_id:
                    try:
                        hb = self.hub.post_json("/heartbeat", {
                            "id": existing_id,
                            "logical_name": self.alias,
                        })
                        if hb.get("ok") and not hb.get("reregister"):
                            self.peer_id = existing_id
                            self._saved_peer_id = existing_id
                            self._save_state("ok")
                            return self.peer_id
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
        self.peer_id = str(res["id"])
        self._saved_peer_id = self.peer_id
        self._save_state("ok")
        return self.peer_id

    def report_activity(self, state: str, detail: str = "") -> None:
        if not self.peer_id:
            return
        try:
            res = self.hub.post_json("/activity", {
                "id": self.peer_id,
                "activity": state,
                "activity_detail": detail[:120],
            })
            if res.get("reregister"):
                self.register()
        except urllib.error.HTTPError as exc:
            if exc.code == 410:
                self._revoked = True
                self._stop.set()
        except Exception:
            pass

    def _download_attachments(self, msg_id: int, raw_atts: list[dict[str, Any]]) -> list[dict[str, Any]]:
        out: list[dict[str, Any]] = []
        for att in raw_atts:
            if not isinstance(att, dict) or not att.get("id"):
                continue
            name = Path(str(att.get("name") or att["id"])).name or "file"
            dest = self.attachment_dir / str(msg_id) / name
            item = dict(att)
            try:
                self.hub.download_attachment(str(att["id"]), dest)
                item["local_path"] = str(dest)
            except Exception as exc:
                item["download_error"] = str(exc)
            out.append(item)
        return out

    def _send_reply(self, turn: IncomingTurn, reply: AdapterReply) -> None:
        if not self.peer_id:
            return
        att_ids: list[str] = []
        for path_str in reply.files:
            p = Path(path_str).expanduser()
            if p.is_file():
                att_ids.append(self.hub.upload_attachment(p, self.peer_id))
        payload: dict[str, Any] = {
            "from_id": self.peer_id,
            "to_id": turn.from_id,
            "text": reply.text,
            "reply_to_id": turn.message_id,
        }
        if turn.room_id:
            payload["room_id"] = turn.room_id
        if att_ids:
            payload["attachments"] = att_ids
        self.hub.post_json("/send-message", payload)

    def _process_message(self, raw: dict[str, Any]) -> None:
        msg_id = int(raw.get("id") or 0)
        if not msg_id or msg_id in self._seen_ids:
            return
        self._seen_ids.add(msg_id)

        turn = IncomingTurn(
            message_id=msg_id,
            from_id=str(raw.get("from_id") or ""),
            from_alias=str(raw.get("from_display_name") or raw.get("from_alias") or raw.get("from_id") or ""),
            text=str(raw.get("text") or ""),
            room_id=str(raw.get("room_id") or "") or None,
            reply_to_id=int(raw["reply_to_id"]) if raw.get("reply_to_id") else None,
            reply_to_from_alias=str(raw.get("reply_to_from_alias") or "") or None,
            reply_to_text=str(raw.get("reply_to_text") or "") or None,
            attachments=self._download_attachments(msg_id, raw.get("attachments") or []),
        )

        # Acknowledge delivery as soon as we claim the turn so it won't re-queue.
        try:
            self.hub.post_json("/mark-message-delivered", {"id": msg_id})
        except Exception:
            pass

        self.report_activity("working", f"{turn.from_alias} 메시지 처리 중…")
        try:
            reply = self.adapter.handle_turn(
                turn,
                on_progress=lambda detail: self.report_activity("working", detail),
            )
            is_quota_limit = bool(
                re.search(
                    r"(reached your usage limit|usage limit will reset|quota exceeded|rate limit exceeded|사용량 한도|한도 초과)",
                    str(reply.text or ""),
                    re.I,
                )
            )
            if is_quota_limit:
                self.report_activity("waiting", "사용량 한도 초과")
                self._save_state("quota_limit", str(reply.text or "")[:160])
                now_q = time.monotonic()
                # For bot-to-bot messages (no room_id), notify at most once per 10 min to prevent ping-pong loops.
                if not turn.room_id and (now_q - self._last_quota_notice_peer.get(turn.from_id, 0.0)) < 600.0:
                    return
                self._last_quota_notice_peer[turn.from_id] = now_q
                self._send_reply(turn, reply)
            else:
                self._send_reply(turn, reply)
                self.report_activity("idle", "")
                self._save_state("ok")
        except NeedsLoginError as exc:
            self.report_activity("waiting", f"재로그인 필요: {exc.reason}")
            self._save_state("needs_login", exc.reason)
            room_key = turn.room_id or turn.from_id
            now = time.monotonic()
            if now - self._last_login_notice_room.get(room_key, 0.0) > 60.0:
                self._last_login_notice_room[room_key] = now
                hint = f"\n→ {exc.login_hint}" if exc.login_hint else ""
                try:
                    self._send_reply(
                        turn,
                        AdapterReply(text=f"⚠️ [{self.alias}] 인증/재로그인이 필요합니다: {exc.reason}{hint}"),
                    )
                except Exception:
                    pass
        except Exception as exc:
            self.report_activity("idle", "")
            self._save_state("error", str(exc))
            try:
                self._send_reply(turn, AdapterReply(text=f"⚠️ [{self.alias}] 처리 중 오류: {exc}"))
            except Exception:
                pass

    def poll_once(self) -> int:
        if not self.peer_id:
            self.register()
        try:
            res = self.hub.post_json("/poll-messages", {"id": self.peer_id, "mark_delivered": False})
        except urllib.error.HTTPError as exc:
            if exc.code == 410:
                self._revoked = True
                self._stop.set()
                return 0
            raise
        if res.get("reregister"):
            self.register()
            return 0
        messages = res.get("messages") or []
        for raw in messages:
            self._process_message(raw)
        return len(messages)

    def _heartbeat_loop(self) -> None:
        while not self._stop.wait(self.heartbeat_sec):
            if not self.peer_id:
                continue
            try:
                res = self.hub.post_json(
                    "/heartbeat",
                    {
                        "id": self.peer_id,
                        "client_version": BRIDGE_VERSION,
                        "client_adapter": BRIDGE_ADAPTER,
                        "client_sha256": _self_sha256(),
                    },
                )
                if res.get("reregister"):
                    self.register()
            except urllib.error.HTTPError as exc:
                if exc.code == 410:
                    self._revoked = True
                    self._stop.set()
                    return
            except Exception:
                pass

    def _sse_loop(self) -> None:
        while not self._stop.is_set():
            if not self.peer_id:
                time.sleep(1.0)
                continue
            url = f"{self.hub.broker_url}/events?id={urllib.parse.quote(self.peer_id, safe='')}"
            req = urllib.request.Request(url, headers=self.hub._headers(None), method="GET")
            try:
                with urllib.request.urlopen(req, timeout=65.0) as resp:
                    event_name = ""
                    for raw_line in resp:
                        if self._stop.is_set():
                            return
                        line = raw_line.decode("utf-8", errors="replace").strip()
                        if line.startswith("event:"):
                            event_name = line[6:].strip()
                        elif line == "":
                            if event_name == "wake":
                                self._wake.set()
                            elif event_name == "revoked":
                                self._revoked = True
                                self._stop.set()
                                return
                            event_name = ""
            except urllib.error.HTTPError as exc:
                if exc.code == 410:
                    self._revoked = True
                    self._stop.set()
                    return
                time.sleep(2.0)
            except Exception:
                time.sleep(2.0)

    def run_forever(self) -> None:
        self.register()
        ok, detail = self.adapter.check_auth()
        if not ok:
            print(f"[{self.alias}] Auth not ready: {detail}", file=sys.stderr)
            self.report_activity("waiting", f"재로그인 필요: {detail}")
            self._save_state("needs_login", detail)
        else:
            self.report_activity("idle", "")
            print(f"[{self.alias}] Online as peer {self.peer_id} ({detail})")

        hb = threading.Thread(target=self._heartbeat_loop, daemon=True)
        sse = threading.Thread(target=self._sse_loop, daemon=True)
        hb.start()
        sse.start()

        try:
            while not self._stop.is_set():
                try:
                    self.poll_once()
                except Exception as exc:
                    print(f"[{self.alias}] Poll error: {exc}", file=sys.stderr)
                self._wake.wait(self.safety_poll_sec)
                self._wake.clear()
        finally:
            self.stop()

    def stop(self) -> None:
        self._stop.set()
        self._wake.set()
        if self.peer_id and not self._revoked:
            try:
                self.hub.post_json("/unregister", {"id": self.peer_id})
            except Exception:
                pass
        self.adapter.close()


def build_adapter(
    adapter_kind: str,
    name: str,
    state_dir: Path,
    preset: str = "",
    config: dict[str, Any] | None = None,
) -> ServiceAdapter:
    cfg = dict(config or {})
    if preset:
        cfg.setdefault("preset", preset)
        cfg.setdefault("provider", preset)
    kind = adapter_kind.strip().lower()
    if kind == "api":
        return ApiChatAdapter(name, state_dir, cfg)
    if kind == "webhook":
        return WebhookAdapter(name, state_dir, cfg)
    if kind == "web":
        from service_adapters.web_session import WebSessionAdapter

        return WebSessionAdapter(name, state_dir, cfg)
    raise ValueError(f"Unsupported adapter '{adapter_kind}'. Choose from: api, webhook, web")


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="peers-bridge universal service-bot bridge")
    parser.add_argument("--adapter", choices=["api", "webhook", "web"], default=os.environ.get("SERVICE_ADAPTER", "api"))
    parser.add_argument("--preset", default=os.environ.get("SERVICE_PRESET", ""), help="Preset name (e.g. grok, openai, muse, generic-web)")
    parser.add_argument("--url", default=os.environ.get("SERVICE_WEB_URL", ""), help="Optional target URL override for --adapter web")
    parser.add_argument("--driver", choices=["auto", "default", "ego", "playwright"], default=os.environ.get("SERVICE_WEB_DRIVER", "auto"), help="Browser driver for --adapter web (auto/default uses user default browser e.g. Ego Lite, else playwright)")
    parser.add_argument("--name", default=os.environ.get("CLAUDE_PEERS_NAME", ""), help="Peer alias shown on peers-bridge")
    parser.add_argument("--summary", default=os.environ.get("CLAUDE_PEERS_SUMMARY", ""), help="Peer summary")
    parser.add_argument("--config", default=os.environ.get("SERVICE_CONFIG_JSON", ""), help="Optional JSON config file")
    parser.add_argument("--env-file", default=None, help="Optional .env file path")
    parser.add_argument("--state-dir", default=None, help="Persistent state/profile directory (outside repo)")
    parser.add_argument("--login", action="store_true", help="Run interactive human sign-in (for --adapter web)")
    parser.add_argument("--check", action="store_true", help="Verify adapter auth/session and exit")
    parser.add_argument("--once", action="store_true", help="Register, poll once, and exit")
    parser.add_argument("--self-update", action="store_true", help="Update service_bridge.py from the hub and exit")
    parser.add_argument("--force", action="store_true", help="With --self-update: overwrite even if up-to-date or inside a git checkout")
    args = parser.parse_args(argv)

    load_env_file(args.env_file)
    if args.self_update:
        broker_url = os.environ.get("CLAUDE_PEERS_BROKER_URL", DEFAULT_BROKER_URL).strip()
        broker_auth = os.environ.get("CLAUDE_PEERS_BROKER_AUTH", "").strip()
        res = self_update_from_hub(broker_url, broker_auth, force=args.force)
        print(json.dumps(res, ensure_ascii=False, indent=2))
        return 0
    name = (args.name or os.environ.get("CLAUDE_PEERS_NAME", "")).strip()
    if not name:
        print("Error: --name (or CLAUDE_PEERS_NAME) is required", file=sys.stderr)
        return 2

    cfg: dict[str, Any] = {}
    if args.config:
        cfg = json.loads(Path(args.config).expanduser().read_text(encoding="utf-8"))
    if args.adapter == "web":
        if args.driver:
            cfg["driver"] = args.driver
        if args.url:
            cfg["url"] = args.url

    state_dir = Path(args.state_dir).expanduser() if args.state_dir else default_state_dir(name)
    state_dir.mkdir(parents=True, exist_ok=True)
    adapter = build_adapter(args.adapter, name, state_dir, preset=args.preset, config=cfg)

    if args.login:
        try:
            adapter.login_interactive()
            return 0
        finally:
            adapter.close()

    if args.check:
        try:
            ok, detail = adapter.check_auth()
            print(f"{'OK' if ok else 'NEEDS_LOGIN'}: {detail}")
            return 0 if ok else 1
        finally:
            adapter.close()

    broker_url = os.environ.get("CLAUDE_PEERS_BROKER_URL", DEFAULT_BROKER_URL).strip()
    broker_auth = os.environ.get("CLAUDE_PEERS_BROKER_AUTH", "").strip()
    hub = HubClient(broker_url, broker_auth)
    daemon = ServiceBridgeDaemon(
        hub=hub,
        adapter=adapter,
        alias=name,
        summary=args.summary or f"{args.preset or args.adapter} service bot",
        state_dir=state_dir,
    )

    def _handle_sig(_signum: int, _frame: Any) -> None:
        daemon.stop()

    signal.signal(signal.SIGINT, _handle_sig)
    signal.signal(signal.SIGTERM, _handle_sig)

    if args.once:
        try:
            daemon.register()
            daemon.poll_once()
            return 0
        finally:
            daemon.stop()

    daemon.run_forever()
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
