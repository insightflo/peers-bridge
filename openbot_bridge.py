#!/usr/bin/env python3
"""Standalone zero-dependency SSE bridge daemon connecting OpenBot to peers-bridge."""

from __future__ import annotations

import hashlib
import json
import mimetypes
import os
import re
import shutil
import signal
import sqlite3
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

USER_AGENT = "peers-bridge/1.0"
BRIDGE_VERSION = "0.8.17"
BRIDGE_ADAPTER = "openbot_bridge.py"
AUTO_UPDATE_CHECK_INTERVAL_SECONDS = 600.0
DEFAULT_ATTACHMENT_DIR = Path.home() / ".peers-bridge" / "attachments"
DEFAULT_ATTACHMENT_KEEP_HOURS = 168.0
ATTACHMENT_DOWNLOAD_TIMEOUT_SECONDS = 30.0
ATTACHMENT_UPLOAD_TIMEOUT_SECONDS = 60.0
MAX_ATTACHMENT_NAME_LENGTH = 128
BACKOFF_SECONDS = (1.0, 2.0, 5.0, 15.0)
DEFAULT_AGENTS_REFRESH_SECONDS = 300.0
LIST_AGENTS_TIMEOUT_SECONDS = 15.0
ACTIVITY_POLL_SECONDS = 2.5
ACTIVITY_IDLE_SCAN_SECONDS = 6.0
ACTIVITY_MAX_TRACK_SECONDS = 900.0
ENDED_DELIVERY_STATES = frozenset({"completed", "failed", "interrupted", "cancelled"})
MAX_HOST_AGENTS = 200
MAX_AGENT_FIELD_LENGTH = 128
DEFAULT_ROUTINE_STATE_DIR = Path.home() / ".config" / "peers-bridge"
MAX_REPORTED_ROUTINE_IDS = 500
DEFAULT_ROUTINE_MAX_CHARS = 4000
ZERO_WIDTH_CHARS = "\u200b\u200c\u200d\ufeff"


def _strip_zero_width(text: Any) -> str:
    raw = str(text or "")
    for ch in ZERO_WIDTH_CHARS:
        raw = raw.replace(ch, "")
    return raw.strip()


def _parse_bool_env(name: str, default: bool) -> bool:
    raw = os.environ.get(name, "").strip().lower()
    if not raw:
        return default
    if raw in ("1", "true", "yes", "on"):
        return True
    if raw in ("0", "false", "no", "off"):
        return False
    return default


def _file_sha256(path: Path) -> str:
    try:
        return hashlib.sha256(path.read_bytes()).hexdigest()
    except OSError:
        return ""


def _self_sha256() -> str:
    return _file_sha256(Path(__file__).resolve())


def _parse_semver(v: str) -> tuple[int, int, int]:
    cleaned = str(v or "").strip().lstrip("vV").split("-", 1)[0].split("+", 1)[0]
    parts = cleaned.split(".")
    nums: list[int] = []
    for i in range(3):
        try:
            nums.append(int(parts[i]))
        except (IndexError, ValueError):
            nums.append(0)
    return (nums[0], nums[1], nums[2])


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
    broker_auth: str | None,
    *,
    force: bool = False,
    sync_skill: bool = True,
    target_path: Path | None = None,
    skill_paths: list[Path] | None = None,
) -> dict[str, Any]:
    """Download latest openbot_bridge.py and SKILL.md from the hub with SHA-256 + syntax verification."""
    manifest = _api_request(
        broker_url,
        broker_auth,
        "GET",
        "/bundle/manifest",
        None,
        timeout=15.0,
        fallback_path="/api/bundle/manifest",
        require_dict=True,
    )
    hub_version = str(manifest.get("version") or "")
    files = manifest.get("files") if isinstance(manifest.get("files"), dict) else {}
    headers = {"User-Agent": USER_AGENT}
    if broker_auth:
        headers["Authorization"] = broker_auth

    def _fetch(name: str) -> bytes:
        quoted = urllib.parse.quote(name, safe="")

        def _fetch_path(path: str) -> bytes:
            req = urllib.request.Request(
                f"{broker_url.rstrip('/')}{path}",
                headers=headers,
                method="GET",
            )
            with urllib.request.urlopen(req, timeout=20.0) as resp:
                return resp.read()

        direct_path = f"/bundle/{quoted}"
        fallback_path = f"/api/bundle/{quoted}"
        try:
            raw = _fetch_path(direct_path)
        except urllib.error.HTTPError as exc:
            if exc.code != 404:
                raise
            return _fetch_path(fallback_path)
        if raw.strip() == b"claude-peers broker":
            return _fetch_path(fallback_path)
        return raw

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
        cur_sha = _file_sha256(script_target)
        if not force and _is_git_checkout(script_target):
            result["skipped"].append({"path": str(script_target), "file": BRIDGE_ADAPTER, "reason": "git_checkout"})
        elif want_sha and cur_sha == want_sha and not force:
            result["skipped"].append({"path": str(script_target), "file": BRIDGE_ADAPTER, "reason": "up_to_date"})
        else:
            raw = _fetch(BRIDGE_ADAPTER)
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
                raw_skill = _fetch("SKILL.md")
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


def sanitize_attachment_name(raw: str) -> str:
    """Reduce a broker-supplied attachment name to a safe file basename.

    Path components (both separators) are dropped so `../../x.png` cannot escape
    the per-message directory; control characters are removed and the length is
    capped. Never returns an empty string.
    """
    name = str(raw or "").replace("\\", "/").rsplit("/", 1)[-1]
    name = "".join(ch for ch in name if ch.isprintable() and not ch.isspace() or ch == " ")
    name = name.strip().strip(".")[:MAX_ATTACHMENT_NAME_LENGTH]
    return name or "attachment"


def _format_task(
    message: dict[str, Any],
    self_alias: str | None = None,
    local_attachments: list[dict[str, Any]] | None = None,
) -> str:
    """Build the prompt handed to the OpenBot agent on stdin.

    `local_attachments` lists already-downloaded files (`path`, `name`, `mime`,
    `size`) or failed downloads (`name`, `error`). Without it the output is
    byte-identical to the pre-attachment prompt.
    """
    from_id = str(message.get("from_id") or "unknown")
    from_alias = str(message.get("from_alias") or from_id)
    from_display_name = str(message.get("from_display_name") or "").strip()
    from_host_alias = str(message.get("from_host_alias") or "").strip()
    from_kind = str(message.get("from_kind") or "peer")
    from_role = str(message.get("from_role") or "").strip().lower()
    sent_at = str(message.get("sent_at") or "")
    room_id = str(message.get("room_id") or "").strip()
    msg_id = message.get("id")
    reply_to_id = message.get("reply_to_id")
    reply_to_alias = str(message.get("reply_to_alias") or message.get("reply_to_from_id") or "").strip()
    reply_to_text = str(message.get("reply_to_text") or "").strip()
    text = str(message.get("text") or "")
    has_attachments = bool(local_attachments)
    # The agent replies through `peers-send`, which resolves its own peer id from
    # the CLAUDE_PEERS_NAME alias. Host mode must name the child peer here so the
    # reply is attributed to the agent, not to the host daemon.
    if from_kind == "peer":
        reply_hint = f'Reply command: peers-send "{from_alias}" "<your reply>"'
        if self_alias:
            # The agent runs this later in its own process, without the daemon's
            # env, so the sending identity must be explicit on the command line.
            reply_hint += f' --as "{self_alias}"'
        reply_hint += " [--file <path>]..."
        if room_id:
            reply_hint += f' --room "{room_id}"'
        if isinstance(msg_id, int) and not isinstance(msg_id, bool) and msg_id > 0:
            reply_hint += f" --reply-to {msg_id}"
        reply_hint += "\n(When sharing files/images/videos/HTML/docs, attach them with --file <local_path> — up to 5 files, 100 MB each — instead of only pasting a local path.)"
    else:
        reply_hint = "This message was sent from the dashboard/system."
    if room_id.startswith("peer:") or (from_role and from_role != "human"):
        reply_hint += "\nIf human confirmation or approval is needed, call MCP request_approval or run `peers_client.py approval-request`, or send `[승인요청]` directly to the human operator."
    header = f"[peers-bridge] Incoming peer message\n"
    if self_alias:
        header += f"self_alias: {self_alias}\n"
    if room_id:
        header += f"room_id: {room_id}\n"
    if reply_to_id:
        header += f"reply_to_id: {reply_to_id}\n"
    quote_block = ""
    if reply_to_text:
        quoted_sender = reply_to_alias or "previous message"
        quoted_line = " ".join(reply_to_text.splitlines())[:200]
        quote_block = f"> [{quoted_sender}] {quoted_line}\n\n"
    from_name_line = ""
    if from_display_name and from_display_name != from_alias:
        host_suffix = f" ({from_host_alias})" if from_host_alias else ""
        from_name_line = f"from_name: {from_display_name}{host_suffix}\n"
    prompt = (
        header
        + from_name_line
        + f"from_alias: {from_alias}\n"
        f"from_id: {from_id}\n"
        f"from_kind: {from_kind}\n"
        f"sent_at: {sent_at}\n\n"
        f"{quote_block}{text}\n\n"
        f"{reply_hint}\n"
    )
    if has_attachments:
        prompt += "\nAttachments:\n"
        for item in local_attachments:
            if item.get("error"):
                prompt += f"- {item.get('name')}: download failed ({item['error']})\n"
            else:
                prompt += f"- {item['path']} ({item.get('name')}, {item.get('mime')}, {item.get('size')} bytes)\n"
    return prompt


def _load_env_defaults() -> None:
    candidates = []
    explicit = os.environ.get("PEERS_BRIDGE_ENV_FILE", "").strip()
    if explicit:
        candidates.append(Path(explicit))
    candidates.extend(
        [
            Path.home() / ".config" / "peers-bridge" / "hub.env",
            Path.home() / ".config" / "peers-bridge" / "openbot-mac.env",
            Path("/etc/openbot-peers-bridge.env"),
        ]
    )
    for path in candidates:
        if not path.is_file():
            continue
        try:
            lines = path.read_text(encoding="utf-8").splitlines()
        except OSError:
            continue
        for raw in lines:
            line = raw.strip()
            if not line or line.startswith("#") or "=" not in line:
                continue
            key, val = line.split("=", 1)
            key = key.strip()
            val = val.strip()
            if len(val) >= 2 and val[0] == val[-1] and val[0] in ("'", '"'):
                val = val[1:-1]
            os.environ.setdefault(key, val)
        break


def default_automation_dir() -> Path:
    """OpenBot's per-user automation folder (`url`, `token`, `headers`), same rule as openbot-cli."""
    if sys.platform == "darwin":
        base = Path.home() / "Library" / "Application Support"
    elif os.name == "nt":
        base = Path(os.environ.get("APPDATA") or Path.home() / "AppData" / "Roaming")
    else:
        base = Path(os.environ.get("XDG_CONFIG_HOME") or Path.home() / ".config")
    return base / "OpenBot" / "automation"


def _default_cli_path() -> str:
    candidates = [
        "/Applications/OpenBot.app/Contents/Resources/cli/openbot-cli.mjs",
        "/opt/OpenBot/app/resources/cli/openbot-cli.mjs",
    ]
    for path in candidates:
        if Path(path).is_file():
            return path
    return candidates[0]


class OpenBotApiError(Exception):
    """A failed call to OpenBot's local API.

    `stale`: the url/token may be old (OpenBot restarted, new port) → re-read once.
    `incompatible`: OpenBot answered, but not the way openbot-cli expects → fall back to the CLI.
    """

    def __init__(self, message: str, *, stale: bool = False, incompatible: bool = False) -> None:
        super().__init__(message)
        self.stale = stale
        self.incompatible = incompatible


def _sanitise_agents(raw_agents: Any) -> list[dict[str, str]]:
    """Normalise `[{id, name}]`: trim, drop entries without an id, de-duplicate, cap to the broker's limits."""
    agents: list[dict[str, str]] = []
    seen: set[str] = set()
    for entry in raw_agents if isinstance(raw_agents, list) else []:
        if not isinstance(entry, dict):
            continue
        agent_id = str(entry.get("id") or "").strip()
        if not agent_id or agent_id in seen:
            continue
        name = str(entry.get("name") or "").strip()[:MAX_AGENT_FIELD_LENGTH] or agent_id
        seen.add(agent_id)
        agents.append({"id": agent_id[:MAX_AGENT_FIELD_LENGTH], "name": name})
        if len(agents) >= MAX_HOST_AGENTS:
            break
    return agents


def _find_agent(agents: Any, reference: str) -> dict[str, str]:
    """The agent with this id, or the single agent with this name (case-insensitive) — openbot-cli's rule."""
    if not isinstance(agents, list) or not all(isinstance(entry, dict) for entry in agents):
        raise OpenBotApiError("OpenBot API GET /v1/agents returned no list", incompatible=True)
    by_id = next((entry for entry in agents if str(entry.get("id") or "") == reference), None)
    if by_id is not None:
        return {"id": str(by_id["id"]), "name": str(by_id.get("name") or "")}
    wanted = reference.strip().casefold()
    named = [entry for entry in agents if str(entry.get("name") or "").strip().casefold() == wanted]
    if len(named) == 1:
        return {"id": str(named[0].get("id") or ""), "name": str(named[0].get("name") or "")}
    if len(named) > 1:
        raise OpenBotApiError(f'{len(named)} agents are named "{reference}". Use the agent ID.')
    raise OpenBotApiError(f'No agent "{reference}" with Local scripts on.')


class OpenBotClient:
    """Calls this machine's OpenBot: the local automation API first, `openbot-cli` as the fallback.

    The API is what `openbot-cli.mjs` calls itself: OpenBot writes `url` and `token`
    into its automation folder on every start and expects `Authorization: Bearer`.
    Both files are re-read per call (and once more after an unreachable/401 answer)
    because the port changes between runs. Unlike the CLI this spawns no process,
    so there is no node start-up, no exit-code parsing and no console encoding.

    `transport`: "api" (never run the CLI), "cli" (always run it, the pre-API
    behaviour) or "auto" (API, CLI only when the API answered in an unexpected
    shape, i.e. an OpenBot update changed the routes). An unreachable OpenBot is
    reported as-is in every mode: the CLI would fail the same way.
    """

    TRANSPORTS = ("auto", "api", "cli")

    def __init__(
        self,
        *,
        cli_path: str = "",
        node_bin: str = "",
        automation_dir: Path | str | None = None,
        transport: str | None = None,
        opener: Any = None,
    ) -> None:
        self.cli_path = cli_path.strip() or os.environ.get("OPENBOT_CLI_PATH", "").strip() or _default_cli_path()
        self.node_bin = node_bin.strip() or os.environ.get("OPENBOT_NODE_BIN", "").strip() or "node"
        self.automation_dir = Path(
            automation_dir or os.environ.get("OPENBOT_AUTOMATION_DIR", "").strip() or default_automation_dir()
        ).expanduser()
        chosen = (transport or os.environ.get("OPENBOT_TRANSPORT", "")).strip().lower()
        self.transport = chosen if chosen in self.TRANSPORTS else "auto"
        # Injectable for tests; the production opener is urllib's global one.
        self._opener = opener or urllib.request.urlopen
        self.last_delivery_id: str | None = None
        self.last_delivery_error: str | None = None

    def _connection(self) -> tuple[str, str]:
        try:
            url = (self.automation_dir / "url").read_text(encoding="utf-8").strip()
            token = (self.automation_dir / "token").read_text(encoding="utf-8").strip()
        except OSError as exc:
            raise OpenBotApiError(f"OpenBot automation folder {self.automation_dir} unreadable: {exc}") from exc
        if not url or not token:
            raise OpenBotApiError(f"OpenBot automation folder {self.automation_dir} has no url/token yet")
        return url, token

    def _request(self, method: str, path: str, body: dict[str, Any] | None, timeout: float) -> Any:
        """One API call; when the url/token were stale, re-read them and try once more."""
        url, token = self._connection()
        try:
            return self._request_once(url, token, method, path, body, timeout)
        except OpenBotApiError as exc:
            if not exc.stale:
                raise
            fresh_url, fresh_token = self._connection()
            if (fresh_url, fresh_token) == (url, token):
                raise
            return self._request_once(fresh_url, fresh_token, method, path, body, timeout)

    def _request_once(
        self, url: str, token: str, method: str, path: str, body: dict[str, Any] | None, timeout: float
    ) -> Any:
        headers = {"User-Agent": USER_AGENT, "Accept": "application/json", "Authorization": f"Bearer {token}"}
        data: bytes | None = None
        if body is not None:
            data = json.dumps(body).encode("utf-8")
            headers["Content-Type"] = "application/json"
        req = urllib.request.Request(url.rstrip("/") + path, data=data, headers=headers, method=method)
        try:
            with self._opener(req, timeout=timeout) as resp:
                raw = resp.read()
        except urllib.error.HTTPError as exc:
            reason = f"HTTP {exc.code}"
            try:
                err_body = json.loads(exc.read().decode("utf-8", errors="replace") or "null")
                if isinstance(err_body, dict) and isinstance(err_body.get("error"), str):
                    reason += f" {err_body['error']}"
            except ValueError:
                pass
            raise OpenBotApiError(
                f"OpenBot API {method} {path}: {reason}",
                stale=exc.code == 401,
                incompatible=exc.code in (400, 404, 405, 415, 422),
            ) from exc
        except OSError as exc:  # URLError, timeouts, dropped connections
            raise OpenBotApiError(f"OpenBot API unreachable at {url}: {exc}", stale=True) from exc
        try:
            return json.loads(raw.decode("utf-8")) if raw else None
        except (ValueError, UnicodeDecodeError) as exc:
            raise OpenBotApiError(f"OpenBot API {method} {path}: invalid JSON", incompatible=True) from exc

    def _cli_fallback(self, exc: OpenBotApiError, what: str) -> bool:
        if self.transport != "auto" or not exc.incompatible:
            return False
        print(f"[openbot-bridge] {what}: {exc}; retrying through openbot-cli", file=sys.stderr, flush=True)
        return True

    def list_agents(self, timeout: float = LIST_AGENTS_TIMEOUT_SECONDS) -> tuple[list[dict[str, str]], str | None]:
        """Return `({id, name}, ...)` and an error message; never raises (`([], error)` on failure)."""
        if self.transport != "cli":
            try:
                return _sanitise_agents(self._request("GET", "/v1/agents", None, timeout)), None
            except OpenBotApiError as exc:
                if not self._cli_fallback(exc, "agent list"):
                    return [], str(exc)
        return self._cli_list(timeout)

    def send(
        self,
        agent_ref: str,
        text: str,
        *,
        client_message_id: str,
        env: dict[str, str] | None = None,
        timeout: float = 30.0,
    ) -> tuple[str, str | None]:
        """Queue `text` for the agent → `(agent_id, None)` or `("", error)`; never raises.

        `client_message_id` is OpenBot's retry key, so a re-dispatch of the same
        broker message carries the same id. `env` only reaches the CLI fallback.
        """
        self.last_delivery_id = None
        if self.transport != "cli":
            try:
                agent = _find_agent(self._request("GET", "/v1/agents", None, timeout), agent_ref)
                path = f"/v1/agents/{urllib.parse.quote(agent['id'], safe='')}/messages"
                receipt = self._request("POST", path, {"text": text, "clientMessageId": client_message_id}, timeout)
                if not isinstance(receipt, dict):
                    raise OpenBotApiError("OpenBot API POST messages returned no receipt", incompatible=True)
                deliveries = receipt.get("deliveries")
                matched = next(
                    (
                        item
                        for item in (deliveries if isinstance(deliveries, list) else [])
                        if isinstance(item, dict) and item.get("recipientAgentId") == agent["id"]
                    ),
                    None,
                )
                if matched is None:
                    return "", "OpenBot did not queue the message"
                delivery_id = str(matched.get("id") or "").strip()
                self.last_delivery_id = delivery_id or None
                return agent["id"], None
            except OpenBotApiError as exc:
                if not self._cli_fallback(exc, f"message to {agent_ref}"):
                    return "", str(exc)
        return self._cli_run(agent_ref, text, client_message_id, env, timeout)

    def delivery_status(self, agent_id: str, delivery_id: str, timeout: float = 5.0) -> tuple[str | None, str | None]:
        """Query OpenBot delivery state (`queued`, `running`, `completed`, `failed`, ...)."""
        self.last_delivery_error = None
        if self.transport == "cli" or not agent_id or not delivery_id:
            return None, None
        path = (
            f"/v1/agents/{urllib.parse.quote(agent_id, safe='')}"
            f"/deliveries/{urllib.parse.quote(delivery_id, safe='')}"
        )
        try:
            data = self._request("GET", path, None, timeout)
        except OpenBotApiError as exc:
            return None, str(exc)
        if not isinstance(data, dict):
            return None, "invalid delivery payload"
        raw = str(data.get("status") or "").strip().lower()
        err_detail = str(data.get("error") or "").strip()
        if err_detail:
            self.last_delivery_error = err_detail
        return raw or None, None

    def read_delivery_error(self, delivery_id: str) -> str:
        """Read-only fallback lookup of delivery error text from OpenBot's local SQLite DB."""
        if not delivery_id:
            return ""
        db_path = self.automation_dir.parent / "openbot.db"
        if not db_path.is_file():
            return ""
        con: sqlite3.Connection | None = None
        try:
            con = sqlite3.connect(f"file:{db_path}?mode=ro", uri=True, timeout=0.5)
            row = con.execute(
                "SELECT error FROM projection_deliveries WHERE delivery_id = ? LIMIT 1",
                (delivery_id,),
            ).fetchone()
            return str(row[0] or "").strip() if row else ""
        except sqlite3.Error:
            return ""
        finally:
            if con is not None:
                try:
                    con.close()
                except Exception:
                    pass

    def has_pending(self, agent_id: str, timeout: float = 5.0) -> bool:
        """Return True when the OpenBot agent is waiting on user approval/prompt/takeover."""
        if self.transport == "cli" or not agent_id:
            return False
        path = f"/v1/agents/{urllib.parse.quote(agent_id, safe='')}/pending"
        try:
            data = self._request("GET", path, None, timeout)
        except OpenBotApiError:
            return False
        if not isinstance(data, dict):
            return False
        for key in ("prompts", "approvals", "browserTakeovers"):
            val = data.get(key)
            if isinstance(val, list) and len(val) > 0:
                return True
        return False

    def _find_active_thread_id(self, agent_id: str) -> str | None:
        """Read-only lookup of an active thread_id for `agent_id` in OpenBot's local SQLite DB."""
        if not agent_id:
            return None
        db_path = self.automation_dir.parent / "openbot.db"
        if not db_path.is_file():
            return None
        con: sqlite3.Connection | None = None
        try:
            con = sqlite3.connect(f"file:{db_path}?mode=ro", uri=True, timeout=0.5)
            tables = {r[0] for r in con.execute("SELECT name FROM sqlite_master WHERE type='table'")}
            if "projection_turns" not in tables:
                return None
            thread_tbl = (
                "projection_threads"
                if "projection_threads" in tables
                else ("projection_agent_threads" if "projection_agent_threads" in tables else None)
            )
            if thread_tbl and "projection_agents" in tables:
                row = con.execute(
                    f"""
                    SELECT pt.thread_id
                    FROM projection_turns pt
                    LEFT JOIN projection_agents pa ON pa.thread_id = pt.thread_id
                    LEFT JOIN {thread_tbl} pat ON pat.thread_id = pt.thread_id
                    WHERE pt.status IN ('running', 'queued', 'pending')
                      AND COALESCE(pa.agent_id, pat.agent_id) = ?
                    LIMIT 1
                    """,
                    (agent_id,),
                ).fetchone()
                if row and row[0]:
                    return str(row[0]).strip()
            elif "projection_agents" in tables:
                row = con.execute(
                    """
                    SELECT pt.thread_id
                    FROM projection_turns pt
                    JOIN projection_agents pa ON pa.thread_id = pt.thread_id
                    WHERE pt.status IN ('running', 'queued', 'pending')
                      AND pa.agent_id = ?
                    LIMIT 1
                    """,
                    (agent_id,),
                ).fetchone()
                if row and row[0]:
                    return str(row[0]).strip()
        except sqlite3.Error:
            return None
        finally:
            if con is not None:
                try:
                    con.close()
                except Exception:
                    pass
        return None

    def interrupt(self, agent: str, timeout: float = 8.0) -> tuple[bool, str]:
        """Best-effort abort/stop of an active OpenBot agent turn via local automation API.

        Never raises; returns `(ok, detail)` safely even if candidate endpoints return 404.
        """
        agent_ref = str(agent or "").strip()
        if not agent_ref:
            return False, "missing agent"
        if self.transport == "cli":
            return False, "interrupt unsupported in cli transport"

        agent_id = agent_ref
        try:
            resolved = _find_agent(self._request("GET", "/v1/agents", None, timeout), agent_ref)
            if resolved.get("id"):
                agent_id = resolved["id"]
        except OpenBotApiError as exc:
            if not exc.incompatible and "No agent" not in str(exc) and "agents are named" not in str(exc):
                return False, str(exc)
        except Exception as exc:
            return False, str(exc)

        q_id = urllib.parse.quote(agent_id, safe="")
        candidates: list[tuple[str, str, dict[str, Any] | None]] = [
            ("POST", f"/v1/agents/{q_id}/abort", {}),
            ("POST", f"/v1/agents/{q_id}/stop", {}),
            ("POST", f"/v1/agents/{q_id}/interrupt", {}),
            ("POST", f"/v1/agents/{q_id}/cancel", {}),
            ("POST", f"/api/agents/{q_id}/abort", {}),
            ("POST", f"/api/agents/{q_id}/stop", {}),
        ]
        thread_id = self._find_active_thread_id(agent_id)
        if thread_id:
            q_th = urllib.parse.quote(thread_id, safe="")
            candidates.extend(
                [
                    ("POST", f"/v1/threads/{q_th}/cancel", {}),
                    ("POST", f"/v1/threads/{q_th}/abort", {}),
                    ("POST", f"/api/threads/{q_th}/cancel", {}),
                ]
            )

        last_err = "no supported interrupt endpoint"
        for method, path, body in candidates:
            try:
                self._request(method, path, body, timeout)
                return True, f"{method} {path}"
            except OpenBotApiError as exc:
                last_err = str(exc)
                if exc.incompatible:
                    continue
                return False, last_err
            except Exception as exc:
                return False, str(exc)
        return False, last_err

    def read_active_agents(self) -> dict[str, tuple[str, str]]:
        """Read-only scan of OpenBot's local SQLite WAL (`openbot.db`) for ALL active agents.

        Detects every running/queued turn, delivery, or routine across ALL internal
        sub-agents on this host (not only peers-bridge representative bots). Never
        writes and gracefully returns `{}` if `openbot.db` is absent or unavailable.
        """
        db_path = self.automation_dir.parent / "openbot.db"
        if not db_path.is_file():
            return {}
        active: dict[str, tuple[str, str]] = {}
        con: sqlite3.Connection | None = None
        now_utc = datetime.now(timezone.utc)

        def _is_recent(iso_ts: Any, max_age_sec: float) -> bool:
            if not iso_ts:
                return False
            try:
                raw = str(iso_ts).strip()
                if raw.endswith("Z"):
                    raw = raw[:-1] + "+00:00"
                dt = datetime.fromisoformat(raw)
                if dt.tzinfo is None:
                    dt = dt.replace(tzinfo=timezone.utc)
                age = (now_utc - dt).total_seconds()
                return -60.0 <= age <= max_age_sec
            except Exception:
                return False

        try:
            con = sqlite3.connect(f"file:{db_path}?mode=ro", uri=True, timeout=0.5)
            # 1) Active turns (main agent chats + sub-threads) — ignore orphaned stale rows
            try:
                tables = {r[0] for r in con.execute("SELECT name FROM sqlite_master WHERE type='table'")}
                turn_cols = {r[1] for r in con.execute("PRAGMA table_info(projection_turns)")}
                thread_tbl = (
                    "projection_threads"
                    if "projection_threads" in tables
                    else ("projection_agent_threads" if "projection_agent_threads" in tables else None)
                )
                has_turn_msgs = "projection_thread_messages" in tables
                if thread_tbl and "started_at" in turn_cols:
                    turn_rows = list(con.execute(
                        f"""
                        SELECT COALESCE(pa.agent_id, pat.agent_id) AS aid, pt.status, pat.title, pt.started_at, pt.turn_id
                        FROM projection_turns pt
                        LEFT JOIN projection_agents pa ON pa.thread_id = pt.thread_id
                        LEFT JOIN {thread_tbl} pat ON pat.thread_id = pt.thread_id
                        WHERE pt.status IN ('running', 'queued', 'pending')
                        """
                    ))
                elif thread_tbl:
                    turn_rows = [
                        (aid, status, title, None, turn_id)
                        for aid, status, title, turn_id in con.execute(
                            f"""
                            SELECT COALESCE(pa.agent_id, pat.agent_id) AS aid, pt.status, pat.title, pt.turn_id
                            FROM projection_turns pt
                            LEFT JOIN projection_agents pa ON pa.thread_id = pt.thread_id
                            LEFT JOIN {thread_tbl} pat ON pat.thread_id = pt.thread_id
                            WHERE pt.status IN ('running', 'queued', 'pending')
                            """
                        )
                    ]
                else:
                    turn_rows = []
                for aid, status, title, started_at, turn_id in turn_rows:
                    if not aid:
                        continue
                    max_age = 900.0 if status == "running" else 300.0
                    if started_at is not None and not _is_recent(started_at, max_age):
                        continue
                    live_step = ""
                    if has_turn_msgs and turn_id and status == "running":
                        try:
                            for item_type, msg_json in con.execute(
                                """
                                SELECT item_type, message_json
                                FROM projection_thread_messages
                                WHERE turn_id = ? AND author = 'assistant'
                                ORDER BY ordinal DESC LIMIT 4
                                """,
                                (turn_id,),
                            ):
                                if not msg_json:
                                    continue
                                try:
                                    parsed_msg = json.loads(msg_json)
                                except Exception:
                                    continue
                                cand = str(parsed_msg.get("text") or parsed_msg.get("title") or "").strip()
                                if cand:
                                    first_line = " ".join(cand.splitlines()[0].split())
                                    if first_line:
                                        live_step = first_line[:90]
                                        break
                        except sqlite3.Error:
                            pass
                    if live_step:
                        detail = live_step
                    elif title and str(title).strip():
                        detail = str(title).strip()[:80]
                    else:
                        detail = "작업중" if status == "running" else "대기열 처리중"
                    active[str(aid)] = ("working", detail or "작업중")
            except sqlite3.Error:
                pass
            # 2) Active deliveries (local scripts / messages) — ignore stale queued backlog & count queued
            try:
                deliv_cols = {r[1] for r in con.execute("PRAGMA table_info(projection_deliveries)")}
                if "created_at" in deliv_cols:
                    deliv_rows = list(con.execute(
                        "SELECT recipient_agent_id, status, created_at FROM projection_deliveries WHERE status IN ('running', 'queued')"
                    ))
                else:
                    deliv_rows = [
                        (aid, status, None)
                        for aid, status in con.execute(
                            "SELECT recipient_agent_id, status FROM projection_deliveries WHERE status IN ('running', 'queued')"
                        )
                    ]
                queued_counts: dict[str, int] = {}
                for aid, status, created_at in deliv_rows:
                    if not aid:
                        continue
                    max_age = 900.0 if status == "running" else 300.0
                    if created_at is not None and not _is_recent(created_at, max_age):
                        continue
                    aid_s = str(aid)
                    if status == "queued":
                        queued_counts[aid_s] = queued_counts.get(aid_s, 0) + 1
                    active.setdefault(aid_s, ("working", "작업중" if status == "running" else "대기열 처리중"))
                for aid_s, qcnt in queued_counts.items():
                    if aid_s in active and qcnt > 0:
                        st, det = active[aid_s]
                        if "대기" not in det:
                            active[aid_s] = (st, f"{det} (대기 {qcnt}건)")
            except sqlite3.Error:
                pass
            # 3) Active scheduled routine runs
            try:
                rr_cols = {r[1] for r in con.execute("PRAGMA table_info(projection_routine_runs)")}
                if "updated_at" in rr_cols and "created_at" in rr_cols:
                    rr_rows = con.execute(
                        "SELECT agent_id, routine_name, status, updated_at, created_at FROM projection_routine_runs WHERE status IN ('running', 'queued')"
                    )
                else:
                    rr_rows = (
                        (aid, rname, status, None, None)
                        for aid, rname, status in con.execute(
                            "SELECT agent_id, routine_name, status FROM projection_routine_runs WHERE status IN ('running', 'queued')"
                        )
                    )
                for aid, rname, status, updated_at, created_at in rr_rows:
                    if not aid:
                        continue
                    ts = updated_at or created_at
                    if ts is not None and not _is_recent(ts, 900.0):
                        continue
                    label = f"루틴: {str(rname).strip()[:60]}" if rname else "루틴 실행중"
                    active[str(aid)] = ("working", label)
            except sqlite3.Error:
                pass
        except sqlite3.Error:
            return {}
        finally:
            if con is not None:
                try:
                    con.close()
                except Exception:
                    pass
        # Upgrade active agents waiting on human approval/prompt/takeover to `waiting`.
        for aid in list(active):
            if self.has_pending(aid, timeout=2.0):
                active[aid] = ("waiting", "승인/입력 대기")
        return active

    def read_completed_routine_runs(self, limit: int = 50) -> list[dict[str, Any]]:
        """Read-only scan of completed/failed OpenBot routine runs in `openbot.db`.

        Extracts the routine output from `routine_flow_steps.output` or the final
        assistant message in `projection_thread_messages` (matching `turn_id = delivery_id`),
        and tags quiet no-op checks (`item_type == 'routine_quiet_answer'` or zero-width/empty
        text) with `is_quiet=True` so bridges can avoid spamming idle heartbeat checks.
        """
        db_path = self.automation_dir.parent / "openbot.db"
        if not db_path.is_file():
            return []
        con: sqlite3.Connection | None = None
        results: list[dict[str, Any]] = []
        try:
            con = sqlite3.connect(f"file:{db_path}?mode=ro", uri=True, timeout=0.8)
            tables = {r[0] for r in con.execute("SELECT name FROM sqlite_master WHERE type='table'")}
            if "projection_routine_runs" not in tables:
                return []
            rr_cols = {r[1] for r in con.execute("PRAGMA table_info(projection_routine_runs)")}
            if not {"run_id", "agent_id", "status"}.issubset(rr_cols):
                return []
            sel_routine_id = "routine_id" if "routine_id" in rr_cols else "''"
            sel_routine_name = "routine_name" if "routine_name" in rr_cols else "''"
            sel_delivery_id = "delivery_id" if "delivery_id" in rr_cols else "NULL"
            sel_error = "error" if "error" in rr_cols else "NULL"
            sel_updated = "updated_at" if "updated_at" in rr_cols else ("created_at" if "created_at" in rr_cols else "''")
            sel_created = "created_at" if "created_at" in rr_cols else "''"
            order_expr = "COALESCE(updated_at, created_at)" if ("updated_at" in rr_cols and "created_at" in rr_cols) else sel_updated
            rows = list(
                con.execute(
                    f"""
                    SELECT run_id, {sel_routine_id}, {sel_routine_name}, agent_id,
                           {sel_delivery_id}, status, {sel_error}, {sel_updated}, {sel_created}
                    FROM projection_routine_runs
                    WHERE status IN ('succeeded', 'failed', 'error')
                    ORDER BY {order_expr} DESC, rowid DESC
                    LIMIT ?
                    """,
                    (max(1, int(limit)),),
                )
            )
            rows.reverse()  # chronological order (oldest -> newest)

            has_steps = "routine_flow_steps" in tables
            step_cols = {r[1] for r in con.execute("PRAGMA table_info(routine_flow_steps)")} if has_steps else set()
            has_msgs = "projection_thread_messages" in tables
            msg_cols = {r[1] for r in con.execute("PRAGMA table_info(projection_thread_messages)")} if has_msgs else set()

            for run_id, routine_id, routine_name, agent_id, delivery_id, status, run_err, updated_at, created_at in rows:
                if not run_id or not agent_id:
                    continue
                status_s = str(status or "").strip().lower()
                output_text = ""
                step_err = ""
                saw_quiet_marker = False

                if has_steps and {"run_id", "output"}.issubset(step_cols):
                    step_order = "COALESCE(updated_at, created_at) DESC, rowid DESC" if {"updated_at", "created_at"}.issubset(step_cols) else "rowid DESC"
                    step_err_col = "error" if "error" in step_cols else "NULL"
                    try:
                        for s_out, s_err in con.execute(
                            f"SELECT output, {step_err_col} FROM routine_flow_steps WHERE run_id = ? ORDER BY {step_order}",
                            (run_id,),
                        ):
                            cleaned_out = _strip_zero_width(s_out)
                            if cleaned_out and not output_text:
                                output_text = cleaned_out
                            cleaned_err = _strip_zero_width(s_err)
                            if cleaned_err and not step_err:
                                step_err = cleaned_err
                            if output_text and step_err:
                                break
                    except sqlite3.Error:
                        pass

                if not output_text and delivery_id and has_msgs and {"turn_id", "author", "message_json"}.issubset(msg_cols):
                    item_col = "item_type" if "item_type" in msg_cols else "''"
                    ord_col = "ordinal DESC, rowid DESC" if "ordinal" in msg_cols else "rowid DESC"
                    try:
                        for item_type, msg_json in con.execute(
                            f"""
                            SELECT {item_col}, message_json
                            FROM projection_thread_messages
                            WHERE turn_id = ? AND author = 'assistant'
                            ORDER BY {ord_col}
                            LIMIT 12
                            """,
                            (delivery_id,),
                        ):
                            it_s = str(item_type or "").strip()
                            parsed: dict[str, Any] = {}
                            if msg_json:
                                try:
                                    loaded = json.loads(msg_json)
                                    if isinstance(loaded, dict):
                                        parsed = loaded
                                except Exception:
                                    parsed = {}
                            if it_s == "routine_quiet_answer" or str(parsed.get("itemType") or "").strip() == "routine_quiet_answer":
                                saw_quiet_marker = True
                                continue
                            cand = _strip_zero_width(parsed.get("text") or "")
                            if cand:
                                output_text = cand
                                break
                    except sqlite3.Error:
                        pass

                error_text = _strip_zero_width(run_err) or step_err
                is_failed = status_s in ("failed", "error")
                is_quiet = (not is_failed) and (saw_quiet_marker or not output_text)
                results.append(
                    {
                        "run_id": str(run_id),
                        "routine_id": str(routine_id or ""),
                        "routine_name": str(routine_name or "").strip() or "루틴",
                        "agent_id": str(agent_id),
                        "delivery_id": str(delivery_id or ""),
                        "status": status_s,
                        "output": output_text,
                        "error": error_text,
                        "is_quiet": is_quiet,
                        "updated_at": str(updated_at or created_at or ""),
                    }
                )
        except sqlite3.Error:
            return []
        finally:
            if con is not None:
                try:
                    con.close()
                except Exception:
                    pass
        return results

    # --- openbot-cli fallback (node start-up per call; kept for API drift) ---------------------

    def _cli_list(self, timeout: float) -> tuple[list[dict[str, str]], str | None]:
        argv = [self.node_bin, self.cli_path, "list", "--json"]
        try:
            proc = subprocess.run(
                argv,
                text=True,
                encoding="utf-8",  # openbot-cli prints UTF-8; console code pages (cp949) would break Korean names
                errors="replace",
                shell=False,
                capture_output=True,
                timeout=timeout,
            )
        except Exception as exc:
            return [], f"openbot-cli list failed: {exc}"
        if proc.returncode != 0:
            err = (proc.stderr or proc.stdout or "").strip()
            return [], f"openbot-cli list exit {proc.returncode}: {err[:200]}"
        try:
            data = json.loads(proc.stdout.decode("utf-8", errors="replace") if isinstance(proc.stdout, bytes) else proc.stdout)
            raw_agents = data.get("agents") if isinstance(data, dict) else None
        except ValueError as exc:
            return [], f"openbot-cli list returned invalid JSON: {exc}"
        return _sanitise_agents(raw_agents), None

    def _cli_run(
        self, agent_ref: str, text: str, client_message_id: str, env: dict[str, str] | None, timeout: float
    ) -> tuple[str, str | None]:
        argv = [self.node_bin, self.cli_path, "run", agent_ref, "-", "--id", client_message_id]
        try:
            proc = subprocess.run(
                argv,
                input=text,
                text=True,
                encoding="utf-8",
                errors="replace",
                shell=False,
                capture_output=True,
                timeout=timeout,
                env=env,
            )
        except Exception as exc:
            return "", f"openbot-cli execution failed: {exc}"
        if proc.returncode != 0:
            err = (proc.stderr or proc.stdout or "").strip()
            return "", f"openbot-cli exit {proc.returncode}: {err[:200]}"
        return agent_ref, None


def client_message_id_for(message: dict[str, Any]) -> str:
    """OpenBot retry key for a broker message: stable per (recipient, message id), random without an id.

    The id must be short and identifier-safe (`requiredString` in OpenBot) and must
    not leak the hub token, so only the ids are hashed.
    """
    to_id = str(message.get("to_id") or "")
    msg_id = message.get("id")
    if msg_id is None or str(msg_id) == "":
        return f"pb-{uuid.uuid4().hex}"
    return f"pb-{uuid.uuid5(uuid.NAMESPACE_URL, f'peers-bridge:{to_id}:{msg_id}').hex}"

def _is_human_message(message: dict[str, Any]) -> bool:
    """Return True when a broker message originated from a human operator."""
    from_id = str(message.get("from_id") or "").strip().lower()
    if from_id == "dashboard":
        return True
    if str(message.get("from_role") or "").strip().lower() == "human":
        return True
    if str(message.get("from_kind") or "").strip().lower() in ("system", "human"):
        return True
    from_alias = str(message.get("from_alias") or "").strip().lower()
    if from_alias in ("ceo", "me", "나", "operator"):
        return True
    room_id = str(message.get("room_id") or "").strip()
    if room_id.startswith("direct:") and from_id and from_id != str(message.get("to_id") or "").strip().lower():
        return True
    return False


FORCE_PREFIX_RE = re.compile(
    r"^\s*(?:!!\s*|(?:!강제|\[예약\])(?:\s*[:：]?\s*|\s+|$)|(?:!force|/force|/queue)(?:[\s:：]+|$))",
    re.IGNORECASE,
)
INTERRUPT_CMD_RE = re.compile(
    r"^\s*(?:!중단|!멈춰|!stop|/stop|/cancel|/interrupt)\s*$",
    re.IGNORECASE,
)


def _strip_force_queue_prefix(text: str) -> tuple[bool, str]:
    """Recognize explicit user force-send prefixes (`!!`, and aliases `!강제`, `!force`, `/force`, `/queue`, `[예약]`)."""
    raw = str(text or "")
    match = FORCE_PREFIX_RE.match(raw)
    if not match:
        return False, raw
    return True, raw[match.end():].strip()


def _is_interrupt_command(text: str) -> bool:
    """Return True when `text` is a standalone human interrupt/stop command."""
    return bool(INTERRUPT_CMD_RE.match(str(text or "")))


class OpenBotPeersDaemon:
    """Maintain SSE connection to peers-bridge hub and dispatch messages to OpenBot (see `OpenBotClient`)."""

    def __init__(
        self,
        *,
        broker_url: str,
        broker_auth: str | None,
        alias: str,
        summary: str,
        agent: str | None,
        client: "OpenBotClient",
        heartbeat_interval: float = 15.0,
        safety_poll_interval: float = 30.0,
        run_timeout: float = 30.0,
        agents_refresh_seconds: float = DEFAULT_AGENTS_REFRESH_SECONDS,
        attachment_dir: Path | str | None = None,
        attachment_keep_hours: float | None = None,
        busy_policy: str = "queue",
        report_routines: bool | None = None,
        report_quiet_routines: bool | None = None,
        routine_state_path: Path | str | None = None,
        routine_max_chars: int = DEFAULT_ROUTINE_MAX_CHARS,
    ) -> None:
        """`agent` set → legacy single-agent daemon; `agent` None → host mode.

        Host mode registers as kind "openbot-host", reports the machine's OpenBot
        agents, and dispatches messages to the child peers the dashboard attached
        to this host (`served`: child peer id → agent id).
        """
        self.broker_url = broker_url.rstrip("/")
        self.broker_auth = broker_auth
        self.alias = alias
        self.summary = summary
        self.agent = (agent or "").strip() or None
        self.client = client
        self.heartbeat_interval = heartbeat_interval
        self.safety_poll_interval = safety_poll_interval
        self.run_timeout = run_timeout
        self.agents_refresh_seconds = agents_refresh_seconds
        normalized_policy = str(busy_policy or "queue").strip().lower()
        self.busy_policy = normalized_policy if normalized_policy in ("reject", "queue-notify", "queue") else "queue"
        # Local cache of received attachments, one directory per message id.
        self.attachment_dir = Path(
            attachment_dir or os.environ.get("PEERS_BRIDGE_ATTACHMENT_DIR", "").strip() or DEFAULT_ATTACHMENT_DIR
        ).expanduser()
        if attachment_keep_hours is None:
            try:
                attachment_keep_hours = float(os.environ.get("PEERS_BRIDGE_ATTACHMENT_KEEP_HOURS", "").strip() or DEFAULT_ATTACHMENT_KEEP_HOURS)
            except ValueError:
                attachment_keep_hours = DEFAULT_ATTACHMENT_KEEP_HOURS
        self.attachment_keep_hours = max(0.0, attachment_keep_hours)

        self.cwd = os.getcwd()
        self.peer_id: str | None = None
        self.sse_connected = False
        self.revoked = False
        self.last_error: str | None = None

        # Host-mode state (unused in legacy mode).
        self.agents: list[dict[str, str]] = []
        self.served: dict[str, str] = {}  # child peer id -> agent id
        self.served_alias: dict[str, str] = {}  # child peer id -> alias
        self._agents_dirty = True  # include `agents` in the next register/heartbeat
        self._last_agents_refresh = 0.0
        self._unknown_target_warned: set[Any] = set()

        self._lock = threading.RLock()
        self._stop_event = threading.Event()
        self._wake_event = threading.Event()
        self._hb_wake_event = threading.Event()
        self._update_lock = threading.Lock()
        self._delivered_ids: set[int] = set()
        self._sse_thread: threading.Thread | None = None
        # Live delivery activity tracking: target_peer_id -> (agent_id, delivery_id, started_monotonic)
        self._active_deliveries: dict[str, tuple[str, str, float]] = {}
        # Delivery origin metadata for automatic failure reporting back to the sender/room:
        # delivery_id -> {from_id, to_id, room_id, reply_to_id, alias}
        self._delivery_origins: dict[str, dict[str, Any]] = {}
        self._reported_failed_deliveries: set[str] = set()
        self._activity_state: dict[str, tuple[str, str]] = {}
        self._agent_activity: dict[str, tuple[str, str]] = {}
        self._last_interrupt_seqs: dict[str, int] = {}
        # Automatic proactive reporting of completed/failed OpenBot routine runs.
        self.report_routines = _parse_bool_env("OPENBOT_REPORT_ROUTINES", True) if report_routines is None else bool(report_routines)
        self.report_quiet_routines = (
            _parse_bool_env("OPENBOT_REPORT_QUIET_ROUTINES", False)
            if report_quiet_routines is None
            else bool(report_quiet_routines)
        )
        self.routine_max_chars = max(200, int(routine_max_chars))
        if routine_state_path is not None:
            self.routine_state_path = Path(routine_state_path).expanduser()
        else:
            safe_alias = re.sub(r"[^a-zA-Z0-9._-]+", "_", self.alias or "openbot").strip("_") or "openbot"
            self.routine_state_path = DEFAULT_ROUTINE_STATE_DIR / f"routine-reported-{safe_alias}.json"
        self._routine_state_initialized = False
        self._reported_routine_order: list[str] = []
        self._reported_routine_set: set[str] = set()
        self.auto_update = _parse_bool_env("OPENBOT_AUTO_UPDATE", False) or _parse_bool_env("PEERS_AUTO_UPDATE", False)
        self._last_auto_update_check = 0.0
        self._restart_for_update = False

    def _headers(self, *, json_body: bool = False, accept_sse: bool = False) -> dict[str, str]:
        headers = {"User-Agent": USER_AGENT}
        if json_body:
            headers["Content-Type"] = "application/json"
        if accept_sse:
            headers["Accept"] = "text/event-stream"
        if self.broker_auth:
            headers["Authorization"] = self.broker_auth
        return headers

    def _post_json(self, path: str, body: dict[str, Any], timeout: float = 8.0) -> dict[str, Any]:
        req = urllib.request.Request(
            f"{self.broker_url}{path}",
            data=json.dumps(body).encode("utf-8"),
            headers=self._headers(json_body=True),
            method="POST",
        )
        try:
            with urllib.request.urlopen(req, timeout=timeout) as resp:
                return json.loads(resp.read().decode("utf-8"))
        except urllib.error.HTTPError as exc:
            if path == "/heartbeat" and exc.code == 410:
                self._revoke()
                raise RuntimeError("peer revoked by broker") from exc
            detail = exc.read().decode("utf-8", errors="replace")
            raise RuntimeError(f"broker {path} failed: HTTP {exc.code} {detail}") from exc

    def _revoke(self) -> None:
        with self._lock:
            self.revoked = True
            self.peer_id = None
            self.sse_connected = False
            self._delivered_ids.clear()
            self.last_error = "peer revoked by broker"
        self._stop_event.set()
        self._wake_event.set()
        self._hb_wake_event.set()

    @property
    def host_mode(self) -> bool:
        return self.agent is None

    def _reset_session(self) -> None:
        with self._lock:
            self.peer_id = None
            self._delivered_ids.clear()
            self.served = {}
            self.served_alias = {}
            self._agents_dirty = True

    def refresh_agents(self, *, force: bool = False) -> None:
        """Host mode: refresh the OpenBot agent list when the refresh interval elapsed.

        Failures keep the previous list (the broker treats an omitted `agents` as
        "unchanged") and only record `last_error`, so a transient OpenBot outage
        never unregisters the agents.
        """
        if not self.host_mode:
            return
        now = time.monotonic()
        if not force and self._last_agents_refresh and now - self._last_agents_refresh < self.agents_refresh_seconds:
            return
        self._last_agents_refresh = now
        agents, error = self.client.list_agents()
        if error:
            self.last_error = error
            print(f"[openbot-bridge] {error}", file=sys.stderr, flush=True)
            return
        self.agents = agents
        self._agents_dirty = True

    def register(self) -> str:
        with self._lock:
            if self.revoked:
                raise RuntimeError("peer revoked by broker")
            if self.peer_id:
                return self.peer_id
        body: dict[str, Any] = {
            "pid": os.getpid(),
            "parent_pid": os.getppid(),
            "logical_name": self.alias,
            "cwd": self.cwd,
            "git_root": None,
            "tty": None,
            "summary": self.summary,
            "client_version": BRIDGE_VERSION,
            "client_adapter": BRIDGE_ADAPTER,
            "client_sha256": _self_sha256(),
        }
        if self.host_mode:
            self.refresh_agents(force=True)
            body["kind"] = "openbot-host"
            body["agents"] = list(self.agents)
        payload = self._post_json("/register", body)
        peer_id = payload.get("id")
        if not isinstance(peer_id, str) or not peer_id:
            raise RuntimeError(f"register failed: {payload}")
        with self._lock:
            self.peer_id = peer_id
            self._delivered_ids.clear()
            if self.host_mode:
                self._agents_dirty = False
        if self.host_mode:
            print(
                f"[openbot-bridge] registered host alias={self.alias} id={peer_id} agents={len(self.agents)}",
                flush=True,
            )
        else:
            print(f"[openbot-bridge] registered alias={self.alias} id={peer_id}", flush=True)
        return peer_id

    def heartbeat(self) -> None:
        with self._lock:
            peer_id = self.peer_id
        if not peer_id:
            return
        body: dict[str, Any] = {
            "id": peer_id,
            "client_version": BRIDGE_VERSION,
            "client_adapter": BRIDGE_ADAPTER,
            "client_sha256": _self_sha256(),
        }
        if self.host_mode:
            self.refresh_agents()
            with self._lock:
                if self._agents_dirty:
                    body["agents"] = list(self.agents)
                    self._agents_dirty = False
        self._attach_activity_fields(body)
        self._send_heartbeat(body)

    def _agent_display_name(self, agent_id: str) -> str:
        for entry in self.agents:
            if entry.get("id") == agent_id:
                return str(entry.get("name") or agent_id)
        return agent_id

    def _attach_activity_fields(self, body: dict[str, Any]) -> bool:
        """Add active work states to a heartbeat or /activity payload; returns True if non-empty."""
        with self._lock:
            snapshot = dict(self._activity_state)
            agent_snap = dict(self._agent_activity)
            peer_id = self.peer_id
        if (not snapshot and not agent_snap) or not peer_id:
            return False
        if self.host_mode:
            children = {
                cid: {"state": st, "detail": detail}
                for cid, (st, detail) in snapshot.items()
                if cid != peer_id
            }
            agents_map = {
                aid: {"state": st, "detail": detail}
                for aid, (st, detail) in agent_snap.items()
            }
            if not children and not agents_map:
                return False
            if children:
                body["child_activities"] = children
            if agents_map:
                body["agent_activities"] = agents_map
            active_names: list[str] = []
            has_waiting = False
            has_working = False
            for aid, entry in agents_map.items():
                st = entry["state"]
                if st == "waiting":
                    has_waiting = True
                    active_names.append(self._agent_display_name(aid))
                elif st == "working":
                    has_working = True
                    active_names.append(self._agent_display_name(aid))
            for entry in children.values():
                if entry["state"] == "waiting":
                    has_waiting = True
                elif entry["state"] == "working":
                    has_working = True
            if has_waiting:
                body["activity"] = "waiting"
                body["activity_detail"] = ("승인대기: " + ", ".join(active_names[:3]))[:100] if active_names else "승인 대기"
            elif has_working:
                body["activity"] = "working"
                body["activity_detail"] = ("작업중: " + ", ".join(active_names[:3]))[:100] if active_names else f"{sum(1 for e in children.values() if e['state'] == 'working')}개 작업중"
            else:
                body["activity"] = "idle"
                body["activity_detail"] = ""
            return True
        st, detail = snapshot.get(peer_id, ("idle", ""))
        body["activity"] = st
        body["activity_detail"] = detail
        return True

    def _push_activity(self) -> None:
        with self._lock:
            peer_id = self.peer_id
        if not peer_id:
            return
        body: dict[str, Any] = {
            "id": peer_id,
            "client_version": BRIDGE_VERSION,
            "client_adapter": BRIDGE_ADAPTER,
            "client_sha256": _self_sha256(),
        }
        if not self._attach_activity_fields(body):
            return
        try:
            self._post_json("/activity", body, timeout=4.0)
        except Exception:
            pass  # Older brokers without /activity or transient errors are non-fatal.

    def poll_activity(self) -> bool:
        """Poll OpenBot for active deliveries AND all internal sub-agents, pushing state transitions."""
        with self._lock:
            tracked = list(self._active_deliveries.items())
            served_map = dict(self.served)
            prev_agents = dict(self._agent_activity)
        now = time.monotonic()
        changed = False
        next_agent_map: dict[str, tuple[str, str]] = {}

        # 1) Read-only scan of OpenBot's local DB for ALL internal sub-agents (including non-rep agents & routines).
        if self.host_mode:
            for aid, pair in self.client.read_active_agents().items():
                next_agent_map[aid] = pair

        # 2) Tracked peers-bridge deliveries (works even without openbot.db).
        failed_reports: list[tuple[str, str]] = []
        for target_id, (agent_id, delivery_id, started_at) in tracked:
            next_state: str | None = None
            next_detail = ""
            status: str | None = None
            if now - started_at >= ACTIVITY_MAX_TRACK_SECONDS:
                next_state = "idle"
            else:
                status, err = self.client.delivery_status(agent_id, delivery_id)
                if err is not None:
                    if "HTTP 404" in err:
                        next_state = "idle"
                elif status in ENDED_DELIVERY_STATES:
                    next_state = "idle"
                    if status in ("failed", "error", "errored"):
                        err_text = (
                            getattr(self.client, "last_delivery_error", None)
                            or self.client.read_delivery_error(delivery_id)
                            or f"delivery {status}"
                        )
                        failed_reports.append((delivery_id, err_text))
                elif status in ("running", "queued"):
                    if self.client.has_pending(agent_id):
                        next_state = "waiting"
                        next_detail = "승인/입력 대기"
                    else:
                        next_state = "working"
                        next_detail = "작업중" if status == "running" else "대기열 처리중"
            if next_state is None:
                continue
            if next_state != "idle":
                next_agent_map[agent_id] = (next_state, next_detail)
            with self._lock:
                prev = self._activity_state.get(target_id)
                if prev != (next_state, next_detail):
                    self._activity_state[target_id] = (next_state, next_detail)
                    changed = True
                if next_state == "idle":
                    self._active_deliveries.pop(target_id, None)
                    if status not in ("failed", "error", "errored"):
                        self._delivery_origins.pop(delivery_id, None)

        for delivery_id, err_text in failed_reports:
            self._report_delivery_failure(delivery_id, err_text)

        # 3) Sync DB-observed activity onto served child peers AND host_agents map.
        if self.host_mode:
            with self._lock:
                for cid, aid in served_map.items():
                    if cid in self._active_deliveries:
                        continue
                    db_pair = next_agent_map.get(aid)
                    prev_child = self._activity_state.get(cid)
                    if db_pair:
                        if prev_child != db_pair:
                            self._activity_state[cid] = db_pair
                            changed = True
                    elif prev_child and prev_child[0] != "idle":
                        self._activity_state[cid] = ("idle", "")
                        changed = True

                # Build transition payload for host_agents (include newly-idle agents once so broker clears them).
                merged_agents: dict[str, tuple[str, str]] = dict(next_agent_map)
                for old_aid, (old_st, _) in prev_agents.items():
                    if old_st != "idle" and old_aid not in merged_agents:
                        merged_agents[old_aid] = ("idle", "")
                if merged_agents != prev_agents:
                    self._agent_activity = merged_agents
                    changed = True

        if changed:
            self._push_activity()
            # Drop idle entries after reporting them once so future heartbeats stay compact.
            with self._lock:
                for tid in [k for k, (st, _) in self._activity_state.items() if st == "idle" and k not in self._active_deliveries]:
                    self._activity_state.pop(tid, None)
                for aid in [k for k, (st, _) in self._agent_activity.items() if st == "idle"]:
                    self._agent_activity.pop(aid, None)
        return changed

    def _report_delivery_failure(self, delivery_id: str, err_text: str) -> None:
        with self._lock:
            if delivery_id in self._reported_failed_deliveries:
                return
            origin = self._delivery_origins.pop(delivery_id, None)
            if not origin:
                return
            self._reported_failed_deliveries.add(delivery_id)
            if len(self._reported_failed_deliveries) > 256:
                self._reported_failed_deliveries = set(list(self._reported_failed_deliveries)[-128:])
        to_id = str(origin.get("to_id") or "").strip()
        from_id = str(origin.get("from_id") or "").strip()
        if not to_id or not from_id:
            return
        alias = str(origin.get("alias") or from_id)
        detail = " ".join(str(err_text or "").splitlines()).strip()[:400]
        body: dict[str, Any] = {
            "from_id": from_id,
            "to_id": to_id,
            "text": f"⚠️ [{alias}] 처리 실패: {detail}",
        }
        room_id = str(origin.get("room_id") or "").strip()
        if room_id:
            body["room_id"] = room_id
        reply_to_id = origin.get("reply_to_id")
        if isinstance(reply_to_id, int) and reply_to_id > 0:
            body["reply_to_id"] = reply_to_id
        try:
            self._post_json("/send-message", body, timeout=5.0)
            print(f"[openbot-bridge] reported delivery failure for {alias}: {detail[:120]}", flush=True)
        except Exception as exc:
            print(f"[openbot-bridge] failed to report delivery error: {exc}", file=sys.stderr, flush=True)

    def _load_or_seed_routine_state(self, runs: list[dict[str, Any]]) -> bool:
        """Load persisted reported run IDs, or seed existing completed runs on first boot.

        Returns True when first-boot seeding happened (so callers skip replaying history).
        """
        if self._routine_state_initialized:
            return False
        self._routine_state_initialized = True
        if self.routine_state_path.is_file():
            try:
                raw = json.loads(self.routine_state_path.read_text(encoding="utf-8"))
                ids = raw.get("reported") if isinstance(raw, dict) else None
                if isinstance(ids, list):
                    cleaned = [str(x).strip() for x in ids if str(x).strip()]
                    self._reported_routine_order = cleaned[-MAX_REPORTED_ROUTINE_IDS:]
                    self._reported_routine_set = set(self._reported_routine_order)
                    return False
            except Exception as exc:
                print(f"[openbot-bridge] failed to read routine state: {exc}", file=sys.stderr, flush=True)
        # First boot on this machine/alias: seed all already-finished runs so upgrading
        # never replays historical routine outputs into the chat room.
        for run in runs:
            rid = str(run.get("run_id") or "").strip()
            if rid and rid not in self._reported_routine_set:
                self._reported_routine_order.append(rid)
                self._reported_routine_set.add(rid)
        self._reported_routine_order = self._reported_routine_order[-MAX_REPORTED_ROUTINE_IDS:]
        self._reported_routine_set = set(self._reported_routine_order)
        self._save_routine_state()
        return True

    def _save_routine_state(self) -> None:
        try:
            ensure_private_dir(self.routine_state_path.parent)
            payload = {"version": 1, "reported": self._reported_routine_order[-MAX_REPORTED_ROUTINE_IDS:]}
            tmp = self.routine_state_path.with_suffix(".tmp")
            tmp.write_text(json.dumps(payload, ensure_ascii=False, indent=2), encoding="utf-8")
            os.replace(tmp, self.routine_state_path)
        except Exception as exc:
            print(f"[openbot-bridge] failed to save routine state: {exc}", file=sys.stderr, flush=True)

    def _mark_routine_reported(self, run_id: str) -> None:
        if run_id not in self._reported_routine_set:
            self._reported_routine_order.append(run_id)
            self._reported_routine_set.add(run_id)
            if len(self._reported_routine_order) > MAX_REPORTED_ROUTINE_IDS:
                overflow = len(self._reported_routine_order) - MAX_REPORTED_ROUTINE_IDS
                for old in self._reported_routine_order[:overflow]:
                    self._reported_routine_set.discard(old)
                self._reported_routine_order = self._reported_routine_order[overflow:]
        self._save_routine_state()

    def _resolve_routine_sender(self, agent_id: str) -> tuple[str | None, str]:
        """Map an OpenBot agent_id to `(from_peer_id, sub_agent_label)` for proactive posting."""
        with self._lock:
            peer_id = self.peer_id
            served = dict(self.served)
            agents = list(self.agents)
        if not peer_id:
            return None, ""
        if self.host_mode:
            for child_peer_id, child_agent_id in served.items():
                if child_agent_id == agent_id:
                    return child_peer_id, ""
            if served:
                fallback_peer = next(iter(served))
                agent_name = ""
                for entry in agents:
                    if entry.get("id") == agent_id:
                        agent_name = str(entry.get("name") or "").strip()
                        break
                return fallback_peer, agent_name or agent_id
            return None, ""
        # Legacy single-agent mode: only report routines belonging to this bridge's agent.
        if self.agent and agent_id != self.agent:
            matched_name = False
            for entry in agents:
                if entry.get("id") == agent_id and str(entry.get("name") or "").strip().lower() == self.agent.lower():
                    matched_name = True
                    break
            if not matched_name:
                return None, ""
        return peer_id, ""

    def poll_routine_results(self) -> int:
        """Detect newly completed/failed OpenBot routines and proactively report them to the human operator."""
        if not self.report_routines:
            return 0
        reader = getattr(self.client, "read_completed_routine_runs", None)
        if not callable(reader):
            return 0
        try:
            runs = reader(limit=200 if not self._routine_state_initialized else 50)
        except Exception as exc:
            print(f"[openbot-bridge] routine scan failed: {exc}", file=sys.stderr, flush=True)
            return 0
        if not isinstance(runs, list):
            return 0
        if self._load_or_seed_routine_state(runs):
            return 0
        sent_count = 0
        for run in runs:
            run_id = str(run.get("run_id") or "").strip()
            if not run_id or run_id in self._reported_routine_set:
                continue
            status = str(run.get("status") or "").strip().lower()
            is_failed = status in ("failed", "error")
            is_quiet = bool(run.get("is_quiet"))
            if not is_failed and is_quiet and not self.report_quiet_routines:
                self._mark_routine_reported(run_id)
                continue
            agent_id = str(run.get("agent_id") or "").strip()
            from_peer_id, sub_agent_label = self._resolve_routine_sender(agent_id)
            if not from_peer_id:
                continue
            routine_name = str(run.get("routine_name") or "").strip() or "루틴"
            suffix = f" · {sub_agent_label}" if sub_agent_label else ""
            if is_failed:
                detail = str(run.get("error") or run.get("output") or "").strip() or "실행 중 오류가 발생했습니다."
                if len(detail) > self.routine_max_chars:
                    detail = detail[: self.routine_max_chars].rstrip() + "\n\n… (이하 생략)"
                text = f"⚠️ [루틴 실패 · {routine_name}{suffix}]\n{detail}"
            else:
                body_text = str(run.get("output") or "").strip()
                if not body_text:
                    body_text = "(이상 없음 · 조용히 완료)"
                elif len(body_text) > self.routine_max_chars:
                    body_text = body_text[: self.routine_max_chars].rstrip() + "\n\n… (이하 생략)"
                text = f"⏰ [루틴 완료 · {routine_name}{suffix}]\n\n{body_text}"
            try:
                res = self._post_json(
                    "/send-message",
                    {
                        "from_id": from_peer_id,
                        "to_id": "human",
                        "room_id": f"direct:{from_peer_id}",
                        "text": text,
                        "proactive": True,
                    },
                    timeout=5.0,
                )
                if res.get("ok"):
                    self._mark_routine_reported(run_id)
                    sent_count += 1
                    print(
                        f"[openbot-bridge] proactively reported routine={routine_name!r} run={run_id} via {from_peer_id}",
                        flush=True,
                    )
            except Exception as exc:
                print(f"[openbot-bridge] failed to report routine {run_id}: {exc}", file=sys.stderr, flush=True)
        return sent_count

    def refresh_served(self) -> None:
        """Heartbeat without the agent-list refresh (no OpenBot call).

        Used when a poll reveals a child id that is not in `served` yet, so a
        freshly registered agent is served immediately instead of after the
        next scheduled heartbeat."""
        with self._lock:
            peer_id = self.peer_id
        if peer_id:
            self._send_heartbeat({"id": peer_id})

    def _send_heartbeat(self, body: dict[str, Any]) -> None:
        payload = self._post_json("/heartbeat", body)
        if payload.get("reregister"):
            self._reset_session()
            self.register()
            return
        served = payload.get("served_peers")
        if self.host_mode and isinstance(served, list):
            self._set_served(served)
        bundle_ver = str(payload.get("bundle_version") or "").strip()
        if payload.get("update_requested"):
            self._handle_remote_update_request()
        elif (
            self.auto_update
            and bundle_ver
            and _parse_semver(bundle_ver) > _parse_semver(BRIDGE_VERSION)
            and (time.monotonic() - self._last_auto_update_check) >= AUTO_UPDATE_CHECK_INTERVAL_SECONDS
        ):
            self._last_auto_update_check = time.monotonic()
            try:
                upd = self_update_from_hub(self.broker_url, self.broker_auth, force=False, sync_skill=True)
                if upd.get("script_updated"):
                    print(
                        f"[openbot-bridge] auto-updated {BRIDGE_VERSION} -> {bundle_ver}; restarting...",
                        flush=True,
                    )
                    self._restart_for_update = True
                    self._stop_event.set()
                    self._wake_event.set()
                    self._hb_wake_event.set()
            except Exception as exc:
                print(f"[openbot-bridge] auto-update check failed: {exc}", file=sys.stderr, flush=True)

    def _report_update_status(self, status: str, detail: str = "") -> None:
        with self._lock:
            peer_id = self.peer_id
        if not peer_id:
            return
        body: dict[str, Any] = {
            "id": peer_id,
            "client_version": BRIDGE_VERSION,
            "client_adapter": BRIDGE_ADAPTER,
            "client_sha256": _self_sha256(),
            "update_status": status,
        }
        if detail:
            body["update_detail"] = detail[:240]
        try:
            self._post_json("/heartbeat", body, timeout=8.0)
        except Exception as exc:
            print(f"[openbot-bridge] update status report failed: {exc}", file=sys.stderr, flush=True)

    def _handle_remote_update_request(self) -> None:
        """Run a hub-requested self-update once and report its lifecycle back."""
        if not self._update_lock.acquire(blocking=False):
            return
        try:
            self._report_update_status("updating")
            try:
                upd = self_update_from_hub(self.broker_url, self.broker_auth, force=False, sync_skill=True)
            except Exception as exc:
                detail = str(exc) or exc.__class__.__name__
                self._report_update_status("failed", detail)
                print(f"[openbot-bridge] requested update failed: {detail}", file=sys.stderr, flush=True)
                return
            reasons = _update_skip_reasons(upd, BRIDGE_ADAPTER)
            if "git_checkout" in reasons:
                self._report_update_status("failed", "git_checkout")
                print("[openbot-bridge] requested update skipped: git checkout", file=sys.stderr, flush=True)
                return
            script_updated = bool(upd.get("script_updated"))
            if script_updated or "up_to_date" in reasons:
                self._report_update_status("updated", "" if script_updated else "already_up_to_date")
                if script_updated:
                    self._restart_for_update = True
                    self._stop_event.set()
                    self._wake_event.set()
                    self._hb_wake_event.set()
                return
            self._report_update_status("failed", "update_not_applied")
        finally:
            self._update_lock.release()

    def _set_served(self, served_peers: list[Any]) -> None:
        """Replace `served`/`served_alias` wholesale from a heartbeat response."""
        served: dict[str, str] = {}
        served_alias: dict[str, str] = {}
        for entry in served_peers:
            if not isinstance(entry, dict):
                continue
            child_id = str(entry.get("id") or "").strip()
            agent_id = str(entry.get("agent_id") or "").strip()
            if not child_id or not agent_id:
                continue
            served[child_id] = agent_id
            served_alias[child_id] = str(entry.get("alias") or "").strip() or self.alias
        with self._lock:
            self.served = served
            self.served_alias = served_alias
            self._unknown_target_warned.clear()

    def unregister(self) -> None:
        with self._lock:
            peer_id = self.peer_id
            self.peer_id = None
            self.sse_connected = False
        if not peer_id:
            return
        try:
            self._post_json("/unregister", {"id": peer_id}, timeout=3.0)
        except Exception:
            pass

    def poll_and_deliver(self) -> int:
        with self._lock:
            peer_id = self.peer_id
        if not peer_id:
            return 0
        payload = self._post_json(
            "/poll-messages",
            {"id": peer_id, "mark_delivered": False},
        )
        if payload.get("reregister"):
            self._reset_session()
            self.register()
            return 0

        # Handle hub-level interrupt signals returned on poll responses.
        if payload.get("interrupt_seq") is not None:
            self._handle_hub_interrupt(peer_id, payload.get("interrupt_seq"), reason="poll")
        poll_interrupts = payload.get("interrupts")
        if isinstance(poll_interrupts, dict):
            for int_pid, int_seq in poll_interrupts.items():
                self._handle_hub_interrupt(str(int_pid or "").strip(), int_seq, reason="poll")

        messages = payload.get("messages") or []
        # A child registered from the dashboard is only learned through the
        # heartbeat response; refresh immediately instead of waiting up to the
        # next scheduled heartbeat (15 s) when a message targets an unknown peer.
        if self.host_mode and self._has_unknown_target(messages):
            self.refresh_served()

        ready: list[dict[str, Any]] = []
        for message in messages:
            if not isinstance(message, dict):
                continue
            msg_id = message.get("id")
            if isinstance(msg_id, int) and msg_id in self._delivered_ids:
                continue
            if not self._resolve_target(message):
                continue
            ready.append(message)

        # Coalesce multiple non-interrupt messages in the same poll batch sharing
        # (to_id, from_id, room_id) into one client.send() call while preserving
        # the last message's id / reply_to_id for routing.
        batches: list[list[dict[str, Any]]] = []
        key_to_batch: dict[tuple[str, str, str], list[dict[str, Any]]] = {}
        for message in ready:
            raw_text = str(message.get("text") or "")
            if _is_human_message(message) and _is_interrupt_command(raw_text):
                msg_to = str(message.get("to_id") or "")
                for k in [k for k in key_to_batch if k[0] == msg_to]:
                    key_to_batch.pop(k, None)
                batches.append([message])
                continue
            key = (
                str(message.get("to_id") or ""),
                str(message.get("from_id") or ""),
                str(message.get("room_id") or ""),
            )
            existing = key_to_batch.get(key)
            if existing is not None:
                existing.append(message)
            else:
                grp = [message]
                batches.append(grp)
                key_to_batch[key] = grp

        delivered = 0
        for group in batches:
            if len(group) == 1:
                message = group[0]
                local_attachments = self._download_attachments(message)
                dispatched_msg = message
            else:
                local_attachments = []
                text_parts: list[str] = []
                any_force = False
                for m in group:
                    atts = self._download_attachments(m)
                    if atts:
                        local_attachments.extend(atts)
                    raw_part = str(m.get("text") or "")
                    is_forced, stripped = _strip_force_queue_prefix(raw_part)
                    if is_forced:
                        any_force = True
                        part = stripped.strip()
                    else:
                        part = raw_part.strip()
                    if part:
                        text_parts.append(part)
                dispatched_msg = dict(group[-1])
                merged_text = "\n\n".join(text_parts)
                if any_force:
                    merged_text = f"!! {merged_text}" if merged_text else "!!"
                dispatched_msg["text"] = merged_text

            if self.dispatch_to_openbot(dispatched_msg, local_attachments=local_attachments):
                for m in group:
                    mid = m.get("id")
                    if isinstance(mid, int):
                        self._post_json("/mark-message-delivered", {"id": mid})
                        self._delivered_ids.add(mid)
                delivered += len(group)
        try:
            cleanup_attachment_dirs(self.attachment_dir, self.attachment_keep_hours)
        except Exception as exc:  # retention sweep must never break delivery
            print(f"[openbot-bridge] attachment cleanup failed: {exc}", file=sys.stderr, flush=True)
        return delivered

    def _download_attachments(self, message: dict[str, Any]) -> list[dict[str, Any]]:
        """Fetch the message's attachments into `<attachment_dir>/<msg_id>/<name>`.

        Returns one entry per attachment: `{path, name, mime, size}` on success
        (or when an identical-size file is already cached) or `{name, error}` when
        the download failed. Never raises; failures are logged and recorded in
        `last_error` while the message still gets delivered.
        """
        raw = message.get("attachments")
        if not isinstance(raw, list) or not raw:
            return []
        key = str(message.get("id") or message.get("to_id") or "unknown")
        try:
            msg_dir = self.attachment_dir / key
            ensure_private_dir(msg_dir)
        except OSError as exc:
            self.last_error = f"attachment dir {msg_dir} unavailable: {exc}"
            print(f"[openbot-bridge] {self.last_error}", file=sys.stderr, flush=True)
            return [
                {"name": sanitize_attachment_name(att.get("name") or "attachment"), "error": str(exc)}
                for att in raw if isinstance(att, dict)
            ]
        results: list[dict[str, Any]] = []
        for att in raw:
            if not isinstance(att, dict):
                continue
            name = sanitize_attachment_name(att.get("name") or "attachment")
            size = att.get("size")
            dest = msg_dir / name
            if dest.is_file() and (not isinstance(size, int) or dest.stat().st_size == size):
                results.append({"path": str(dest.resolve()), "name": name, "mime": att.get("mime"), "size": dest.stat().st_size})
                continue
            try:
                written = download_attachment(self.broker_url, self.broker_auth, str(att.get("id") or ""), dest)
            except Exception as exc:
                reason = _http_error_detail(exc) if isinstance(exc, urllib.error.HTTPError) else str(exc) or exc.__class__.__name__
                self.last_error = f"attachment download failed ({name}): {reason}"
                print(f"[openbot-bridge] {self.last_error}", file=sys.stderr, flush=True)
                results.append({"name": name, "error": reason})
                continue
            results.append({"path": str(dest.resolve()), "name": name, "mime": att.get("mime"), "size": written})
        return results

    def _has_unknown_target(self, messages: list[dict[str, Any]]) -> bool:
        with self._lock:
            own_id = self.peer_id
            return any(
                str(message.get("to_id") or "") not in (own_id, "")
                and str(message.get("to_id") or "") not in self.served
                for message in messages
            )

    def _resolve_target(self, message: dict[str, Any]) -> bool:
        """Decide whether `message` can be dispatched now.

        Legacy mode dispatches everything to `self.agent`. Host mode routes by
        `to_id`: own id → drop + mark delivered; a served child → its agent; an
        unknown id → leave undelivered (poll_and_deliver has already refreshed
        the served list once, so it resolves on a later poll).
        """
        if not self.host_mode:
            return True
        to_id = str(message.get("to_id") or "")
        msg_id = message.get("id")
        with self._lock:
            own_id = self.peer_id
            known = to_id in self.served
        if to_id == own_id:
            print(
                f"[openbot-bridge] warning: message addressed to host, not an agent; dropping msg={msg_id}",
                file=sys.stderr,
                flush=True,
            )
            if isinstance(msg_id, int):
                self._post_json("/mark-message-delivered", {"id": msg_id})
                self._delivered_ids.add(msg_id)
            return False
        if not known:
            if msg_id not in self._unknown_target_warned:
                self._unknown_target_warned.add(msg_id)
                print(
                    f"[openbot-bridge] message msg={msg_id} targets unknown peer {to_id!r}; waiting for heartbeat",
                    file=sys.stderr,
                    flush=True,
                )
            return False
        return True

    def _active_busy_detail(self, target_id: str, agent_ref: str) -> str | None:
        """Return a short status detail if `agent_ref` is actively running a turn/delivery right now."""
        if hasattr(self.client, "read_active_agents"):
            try:
                live = self.client.read_active_agents()
                if agent_ref and agent_ref in live:
                    st, detail = live[agent_ref]
                    if st in ("working", "waiting"):
                        return detail or ("승인/입력 대기" if st == "waiting" else "작업중")
            except Exception:
                pass
        with self._lock:
            tracked = self._active_deliveries.get(target_id)
        if tracked and hasattr(self.client, "delivery_status"):
            aid, did, started = tracked
            # Ignore stale tracked entries older than 15 minutes
            if time.monotonic() - started > 900.0:
                with self._lock:
                    self._active_deliveries.pop(target_id, None)
                return None
            status, err = self.client.delivery_status(aid, did, timeout=3.0)
            if err is None and status in ("running", "queued"):
                elapsed_min = int((time.monotonic() - started) // 60)
                suffix = f" · 경과 {elapsed_min}분" if elapsed_min >= 1 else ""
                return f"{'작업중' if status == 'running' else '대기열 처리중'}{suffix}"
            if err is None and status in ("completed", "done", "succeeded", "failed", "error", "cancelled", "canceled"):
                with self._lock:
                    self._active_deliveries.pop(target_id, None)
        return None

    def _send_busy_notice(
        self,
        *,
        from_id: str,
        display_name: str,
        message: dict[str, Any],
        busy_detail: str,
        queued: bool = False,
    ) -> None:
        orig_from = str(message.get("from_id") or "").strip()
        if not from_id or not orig_from:
            return
        if queued:
            text = (
                f"📨 [{display_name}] 현재 다른 작업 진행 중({busy_detail})이라 입력 대기열에 전달했습니다. "
                "진행 중인 작업이 끝나면 바로 처리할게요."
            )
        else:
            text = (
                f"⏳ [{display_name}] 현재 다른 작업 진행 중이라 지금은 새 대화를 받을 수 없습니다 ({busy_detail}).\n"
                "작업이 끝나면 다시 보내주세요 (바로 보내려면 앞에 !! 입력 · prefix with !! to force)."
            )
        body: dict[str, Any] = {
            "from_id": from_id,
            "to_id": orig_from,
            "text": text,
        }
        room_id = str(message.get("room_id") or "").strip()
        if room_id:
            body["room_id"] = room_id
        msg_id = message.get("id")
        if isinstance(msg_id, int) and msg_id > 0:
            body["reply_to_id"] = msg_id
        try:
            self._post_json("/send-message", body, timeout=5.0)
            print(f"[openbot-bridge] sent busy notice for {display_name} ({busy_detail}, queued={queued})", flush=True)
        except Exception as exc:
            print(f"[openbot-bridge] failed to send busy notice: {exc}", file=sys.stderr, flush=True)

    def _resolve_interrupt_targets(self, target_peer_id: str) -> list[tuple[str, str, str]]:
        """Resolve a hub interrupt peer_id to `[(target_peer_id, agent_ref, display_name)]`."""
        wanted = str(target_peer_id or "").strip()
        with self._lock:
            own_id = self.peer_id or ""
            served_snap = dict(self.served)
            alias_snap = dict(self.served_alias)
            active_deliveries = set(self._active_deliveries.keys())
            active_states = {
                cid for cid, (st, _) in self._activity_state.items() if st != "idle"
            }

        if not self.host_mode:
            if not wanted or wanted == own_id:
                return [(own_id, self.agent or "", self.alias)]
            return []

        if wanted and wanted in served_snap:
            aid = served_snap[wanted]
            dname = self._agent_display_name(aid) or alias_snap.get(wanted) or self.alias
            return [(wanted, aid, dname)]

        if not wanted or wanted == own_id:
            active_children = [cid for cid in served_snap if cid in active_deliveries or cid in active_states]
            chosen = active_children if active_children else list(served_snap.keys())
            return [
                (cid, served_snap[cid], self._agent_display_name(served_snap[cid]) or alias_snap.get(cid) or self.alias)
                for cid in chosen
            ]
        return []

    def _perform_interrupt_for_target(
        self,
        target_id: str,
        agent: str,
        display_name: str,
        *,
        message: dict[str, Any] | None = None,
        reason: str = "command",
    ) -> tuple[bool, str]:
        ok, detail = (False, "no interrupt method")
        if agent and hasattr(self.client, "interrupt"):
            ok, detail = self.client.interrupt(agent)

        with self._lock:
            if target_id:
                self._active_deliveries.pop(target_id, None)
                self._activity_state[target_id] = ("idle", "")
            if agent and agent in self._agent_activity:
                self._agent_activity[agent] = ("idle", "")

        if self.peer_id:
            self._push_activity()

        print(
            f"[openbot-bridge] interrupt ({reason}) target={target_id} agent={agent} ok={ok} ({detail})",
            flush=True,
        )

        if message is not None:
            orig_from = str(message.get("from_id") or "").strip()
            from_peer = target_id or (self.peer_id or "")
            if from_peer and orig_from:
                body: dict[str, Any] = {
                    "from_id": from_peer,
                    "to_id": orig_from,
                    "text": f"⏹ [{display_name}] 현재 작업을 중단했습니다.",
                }
                room_id = str(message.get("room_id") or "").strip()
                if room_id:
                    body["room_id"] = room_id
                msg_id = message.get("id")
                if isinstance(msg_id, int) and msg_id > 0:
                    body["reply_to_id"] = msg_id
                try:
                    self._post_json("/send-message", body, timeout=5.0)
                except Exception as exc:
                    print(f"[openbot-bridge] failed to send interrupt reply: {exc}", file=sys.stderr, flush=True)
        return ok, detail

    def _handle_hub_interrupt(self, target_peer_id: str, seq: Any, *, reason: str) -> bool:
        """Deduplicate and execute a hub-initiated interrupt for host or any served child peer."""
        if isinstance(seq, bool):
            return False
        try:
            seq_int = int(seq) if seq is not None else 0
        except (TypeError, ValueError):
            seq_int = 0
        targets = self._resolve_interrupt_targets(target_peer_id)
        if not targets:
            return False
        dedupe_key = str(target_peer_id or "").strip() or (self.peer_id or "__self__")
        with self._lock:
            if seq_int > 0:
                if seq_int <= self._last_interrupt_seqs.get(dedupe_key, 0):
                    return False
                self._last_interrupt_seqs[dedupe_key] = seq_int
        for tid, aid, dname in targets:
            self._perform_interrupt_for_target(tid, aid, dname, reason=reason)
        return True

    def dispatch_to_openbot(
        self,
        message: dict[str, Any],
        local_attachments: list[dict[str, Any]] | None = None,
    ) -> bool:
        """Queue the formatted prompt for the agent; `local_attachments` come from `_download_attachments`."""
        to_id = str(message.get("to_id") or "")
        with self._lock:
            served = self.served.get(to_id)
            reply_alias = self.served_alias.get(to_id)
        if self.host_mode and served:
            agent = served
            reply_alias = reply_alias or self.alias
        else:
            agent = self.agent or ""
            reply_alias = self.alias
        target_id = to_id if (self.host_mode and to_id) else (self.peer_id or "")
        display_name = self._agent_display_name(agent) or reply_alias or self.alias

        raw_text = str(message.get("text") or "")
        if _is_human_message(message) and _is_interrupt_command(raw_text):
            self._perform_interrupt_for_target(
                target_id,
                agent,
                display_name,
                message=message,
                reason="command",
            )
            return True

        force_queue, cleaned_text = _strip_force_queue_prefix(raw_text)
        effective_msg = {**message, "text": cleaned_text} if force_queue else message

        busy_detail: str | None = None
        if self.busy_policy != "queue" and not force_queue and _is_human_message(message):
            busy_detail = self._active_busy_detail(target_id, agent)
            if busy_detail and self.busy_policy == "reject":
                self._send_busy_notice(
                    from_id=target_id,
                    display_name=display_name,
                    message=message,
                    busy_detail=busy_detail,
                    queued=False,
                )
                return True

        prompt = _format_task(
            effective_msg,
            self_alias=reply_alias if self.host_mode else None,
            local_attachments=local_attachments,
        )
        # The CLI fallback only: identity for an agent-side `peers-send` started from that
        # process (broker access plus the child alias). The API path needs none of this.
        env = os.environ.copy()
        env["CLAUDE_PEERS_BROKER_URL"] = self.broker_url
        if self.broker_auth:
            env["CLAUDE_PEERS_BROKER_AUTH"] = self.broker_auth
        else:
            env.pop("CLAUDE_PEERS_BROKER_AUTH", None)
        env["CLAUDE_PEERS_NAME"] = reply_alias
        agent_id, error = self.client.send(
            agent,
            prompt,
            client_message_id=client_message_id_for(message),
            env=env,
            timeout=self.run_timeout,
        )
        if error:
            self.last_error = error
            print(f"[openbot-bridge] {error}", file=sys.stderr, flush=True)
            return False
        print(
            f"[openbot-bridge] delivered msg={message.get('id')} to agent={agent_id}",
            flush=True,
        )
        if busy_detail and self.busy_policy == "queue-notify":
            self._send_busy_notice(
                from_id=target_id,
                display_name=display_name,
                message=message,
                busy_detail=busy_detail,
                queued=True,
            )
        delivery_id = getattr(self.client, "last_delivery_id", None)
        if delivery_id:
            with self._lock:
                target_id = to_id if (self.host_mode and to_id) else (self.peer_id or "")
                if target_id:
                    self._active_deliveries[target_id] = (agent_id, delivery_id, time.monotonic())
                    self._activity_state[target_id] = ("working", "작업중")
                    orig_from = str(message.get("from_id") or "").strip()
                    if orig_from:
                        self._delivery_origins[delivery_id] = {
                            "from_id": target_id,
                            "to_id": orig_from,
                            "room_id": str(message.get("room_id") or "").strip(),
                            "reply_to_id": message.get("id"),
                            "alias": reply_alias or target_id,
                        }
                        if len(self._delivery_origins) > 128:
                            oldest = next(iter(self._delivery_origins))
                            self._delivery_origins.pop(oldest, None)
            if self.peer_id:
                self._push_activity()
        return True

    def _handle_sse_event(self, event_name: str, data: str) -> bool:
        """Process one completed SSE event. Returns False when revoked."""
        if event_name == "revoked":
            self._revoke()
            return False
        stripped = data.strip()
        if stripped.startswith("{"):
            try:
                parsed = json.loads(stripped)
            except Exception:
                parsed = None
            if isinstance(parsed, dict) and str(parsed.get("type") or "").strip().lower() == "interrupt":
                req_peer_id = str(parsed.get("peer_id") or "").strip()
                self._handle_hub_interrupt(req_peer_id, parsed.get("seq"), reason="sse")
        if event_name == "peer_update_requested":
            self._hb_wake_event.set()
            self._wake_event.set()
        if event_name == "wake" or '"messages"' in data:
            self._wake_event.set()
        return True

    def _sse_loop(self) -> None:
        backoff_idx = 0
        while not self._stop_event.is_set():
            with self._lock:
                peer_id = self.peer_id
            if not peer_id:
                self._stop_event.wait(0.25)
                continue
            url = f"{self.broker_url}/events?id={urllib.parse.quote(peer_id, safe='')}"
            req = urllib.request.Request(url, headers=self._headers(accept_sse=True), method="GET")
            try:
                with urllib.request.urlopen(req, timeout=45.0) as resp:
                    self.sse_connected = True
                    backoff_idx = 0
                    self._wake_event.set()
                    event_name = ""
                    data_lines: list[str] = []
                    while not self._stop_event.is_set():
                        with self._lock:
                            if self.peer_id != peer_id:
                                break
                        raw = resp.readline()
                        if not raw:
                            if event_name or data_lines:
                                if not self._handle_sse_event(event_name, "\n".join(data_lines)):
                                    return
                            break
                        line = raw.decode("utf-8", errors="replace").rstrip("\r\n")
                        if line == "":
                            data = "\n".join(data_lines)
                            if not self._handle_sse_event(event_name, data):
                                return
                            event_name = ""
                            data_lines = []
                        elif line.startswith(":"):
                            continue
                        elif line.startswith("event:"):
                            event_name = line[6:].strip()
                        elif line.startswith("data:"):
                            data_lines.append(line[5:].strip())
            except urllib.error.HTTPError as exc:
                self.sse_connected = False
                if exc.code == 410:
                    self._revoke()
                    return
                if exc.code == 404:
                    self._reset_session()
                    self._wake_event.set()
                self.last_error = f"sse HTTP {exc.code}"
            except Exception as exc:
                self.sse_connected = False
                self.last_error = f"sse error: {exc}"
            finally:
                self.sse_connected = False
            delay = BACKOFF_SECONDS[min(backoff_idx, len(BACKOFF_SECONDS) - 1)]
            backoff_idx += 1
            self._stop_event.wait(delay)

    def stop(self) -> None:
        self._stop_event.set()
        self._wake_event.set()
        self._hb_wake_event.set()
        if self._sse_thread and self._sse_thread.is_alive():
            self._sse_thread.join(timeout=2.0)
        self.unregister()

    def run_forever(self) -> None:
        self._sse_thread = threading.Thread(
            target=self._sse_loop,
            name=f"openbot-sse-{self.alias}",
            daemon=True,
        )
        self._sse_thread.start()
        last_heartbeat = 0.0
        last_poll = 0.0
        last_activity_poll = 0.0
        try:
            while not self._stop_event.is_set():
                try:
                    self.register()
                    now = time.monotonic()
                    heartbeat_forced = self._hb_wake_event.is_set()
                    if heartbeat_forced:
                        self._hb_wake_event.clear()
                    if heartbeat_forced or now - last_heartbeat >= self.heartbeat_interval:
                        self.heartbeat()
                        last_heartbeat = now
                    should_poll = self._wake_event.is_set() or (
                        now - last_poll >= (self.safety_poll_interval if self.sse_connected else 2.0)
                    )
                    if should_poll:
                        self._wake_event.clear()
                        self.poll_and_deliver()
                        last_poll = time.monotonic()
                    with self._lock:
                        has_active = bool(self._active_deliveries or self._agent_activity)
                    act_gap = ACTIVITY_POLL_SECONDS if has_active else ACTIVITY_IDLE_SCAN_SECONDS
                    if (has_active or self.host_mode or self.report_routines) and time.monotonic() - last_activity_poll >= act_gap:
                        if has_active or self.host_mode:
                            self.poll_activity()
                        if self.report_routines:
                            self.poll_routine_results()
                        last_activity_poll = time.monotonic()
                except Exception as exc:
                    self.last_error = str(exc)
                    print(f"[openbot-bridge] loop error: {exc}", file=sys.stderr, flush=True)
                    if self.revoked:
                        break
                    self._stop_event.wait(2.0)
                    continue
                next_hb = max(0.2, self.heartbeat_interval - (time.monotonic() - last_heartbeat))
                poll_gap = self.safety_poll_interval if self.sse_connected else 2.0
                next_poll = max(0.2, poll_gap - (time.monotonic() - last_poll))
                wait_for = min(next_hb, next_poll)
                with self._lock:
                    has_active = bool(self._active_deliveries or self._agent_activity)
                if has_active or self.host_mode or self.report_routines:
                    act_gap = ACTIVITY_POLL_SECONDS if has_active else ACTIVITY_IDLE_SCAN_SECONDS
                    next_act = max(0.2, act_gap - (time.monotonic() - last_activity_poll))
                    wait_for = min(wait_for, next_act)
                self._wake_event.wait(wait_for)
        finally:
            self.stop()


def _api_request(
    broker_url: str,
    broker_auth: str | None,
    method: str,
    path: str,
    body: dict[str, Any] | None = None,
    timeout: float = 8.0,
    fallback_path: str | None = None,
    require_dict: bool = False,
) -> dict[str, Any]:
    headers = {"User-Agent": USER_AGENT}
    if broker_auth:
        headers["Authorization"] = broker_auth
    data = None
    if body is not None:
        headers["Content-Type"] = "application/json"
        data = json.dumps(body).encode("utf-8")
    req = urllib.request.Request(
        f"{broker_url.rstrip('/')}{path}",
        data=data,
        headers=headers,
        method=method,
    )
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            raw = resp.read().decode("utf-8")
        try:
            value = json.loads(raw)
        except ValueError:
            if fallback_path is not None:
                return _api_request(
                    broker_url,
                    broker_auth,
                    method,
                    fallback_path,
                    body,
                    timeout=timeout,
                    require_dict=require_dict,
                )
            raise
        if require_dict and not isinstance(value, dict):
            if fallback_path is not None:
                return _api_request(
                    broker_url,
                    broker_auth,
                    method,
                    fallback_path,
                    body,
                    timeout=timeout,
                    require_dict=require_dict,
                )
            raise ValueError(f"broker {path} did not return a JSON object")
        return value
    except urllib.error.HTTPError as exc:
        if exc.code == 404 and fallback_path is not None:
            return _api_request(
                broker_url,
                broker_auth,
                method,
                fallback_path,
                body,
                timeout=timeout,
                require_dict=require_dict,
            )
        detail = exc.read().decode("utf-8", errors="replace")
        raise RuntimeError(f"broker {path} failed: HTTP {exc.code} {detail}") from exc


def _broker_headers(broker_auth: str | None, **extra: str) -> dict[str, str]:
    headers = {"User-Agent": USER_AGENT}
    if broker_auth:
        headers["Authorization"] = broker_auth
    headers.update(extra)
    return headers


def _http_error_detail(exc: urllib.error.HTTPError) -> str:
    try:
        detail = exc.read().decode("utf-8", errors="replace").strip()
    except Exception:  # body already consumed or unreadable
        detail = ""
    return f"HTTP {exc.code} {detail}".strip()


def download_attachment(
    broker_url: str,
    broker_auth: str | None,
    attachment_id: str,
    dest_path: Path,
    timeout: float = ATTACHMENT_DOWNLOAD_TIMEOUT_SECONDS,
) -> int:
    """GET `/attachments/:id` from the broker and write it atomically to `dest_path`.

    Returns the number of bytes written. Raises `RuntimeError` on HTTP errors and
    whatever `urllib` raises on network/timeout failures so callers can mark the
    attachment as failed without crashing the poll loop.
    """
    url = f"{broker_url.rstrip('/')}/attachments/{urllib.parse.quote(str(attachment_id), safe='')}"
    req = urllib.request.Request(url, headers=_broker_headers(broker_auth), method="GET")
    part_path = dest_path.with_name(dest_path.name + ".part")
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            with open(part_path, "wb") as fh:
                shutil.copyfileobj(resp, fh)
                written = fh.tell()
        if written == 0:
            raise RuntimeError("broker returned an empty attachment body")
        os.replace(part_path, dest_path)
    except BaseException:
        # Never leave a partial file behind where a later poll could mistake it for a complete one.
        try:
            part_path.unlink()
        except OSError:
            pass
        raise
    return written


def _multipart_part(boundary: str, name: str, value: bytes | str, *, filename: str | None = None, content_type: str | None = None) -> bytes:
    disposition = f'Content-Disposition: form-data; name="{name}"'
    if filename is not None:
        disposition += f'; filename="{str(filename).replace(chr(34), chr(39))}"'
    lines = [f"--{boundary}", disposition]
    if content_type:
        lines.append(f"Content-Type: {content_type}")
    data = value.encode("utf-8") if isinstance(value, str) else value
    return ("\r\n".join(lines) + "\r\n\r\n").encode("utf-8") + data + b"\r\n"


def upload_attachment(
    broker_url: str,
    broker_auth: str | None,
    path: str,
    from_id: str | None = None,
    timeout: float = ATTACHMENT_UPLOAD_TIMEOUT_SECONDS,
) -> dict[str, Any]:
    """POST a local file to `/attachments` (hand-built multipart, stdlib only).

    Returns the broker's 201 body `{id, name, size, mime, sha256}`. Raises
    `OSError` when the file cannot be read and `RuntimeError` on HTTP errors.
    """
    src = Path(path)
    data = src.read_bytes()
    if not data:
        raise RuntimeError(f"attachment {src} is empty")
    name = src.name
    # Only declare a Content-Type the broker allowlist certainly accepts; otherwise
    # let the broker infer it from the file extension.
    guessed, _ = mimetypes.guess_type(name)
    if guessed is not None and not re.match(r"^(image/|text/|application/(pdf|json)$)", guessed):
        guessed = None
    boundary = "----peers-bridge-" + uuid.uuid4().hex
    body = _multipart_part(boundary, "file", data, filename=name, content_type=guessed)
    if from_id:
        body += _multipart_part(boundary, "from_id", str(from_id))
    body += f"--{boundary}--\r\n".encode("ascii")
    url = f"{broker_url.rstrip('/')}/attachments"
    req = urllib.request.Request(
        url,
        data=body,
        headers=_broker_headers(broker_auth, **{"Content-Type": f"multipart/form-data; boundary={boundary}"}),
        method="POST",
    )
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            payload = json.loads(resp.read().decode("utf-8"))
    except urllib.error.HTTPError as exc:
        raise RuntimeError(f"broker /attachments failed: {_http_error_detail(exc)}") from exc
    if not isinstance(payload, dict) or not payload.get("id"):
        raise RuntimeError(f"broker /attachments returned no id: {payload}")
    return payload


def ensure_private_dir(path: Path) -> None:
    """Create `path` and any missing parents with mode 0700 (each new level only)."""
    missing: list[Path] = []
    current = path.expanduser()
    while not current.exists():
        missing.append(current)
        if current.parent == current:
            break
        current = current.parent
    for directory in reversed(missing):
        try:
            os.mkdir(directory, 0o700)
        except FileExistsError:
            pass


def cleanup_attachment_dirs(base_dir: Path, keep_hours: float, *, now: float | None = None) -> int:
    """Delete per-message attachment directories older than `keep_hours`.

    Opportunistic and non-fatal: returns the number of directories removed and
    swallows individual removal errors.
    """
    if keep_hours < 0 or not base_dir.is_dir():
        return 0
    cutoff = (time.time() if now is None else now) - keep_hours * 3600
    removed = 0
    try:
        entries = list(base_dir.iterdir())
    except OSError:
        return 0
    for entry in entries:
        try:
            if not entry.is_dir() or entry.is_symlink() or entry.stat().st_mtime > cutoff:
                continue
            shutil.rmtree(entry, ignore_errors=True)
            if not entry.exists():
                removed += 1
        except OSError:
            continue
    return removed


def cli_list(broker_url: str, broker_auth: str | None) -> int:
    peers = _api_request(broker_url, broker_auth, "POST", "/list-peers", {"scope": "machine"})
    if not isinstance(peers, list) or not peers:
        print("No peers registered.")
        return 0
    for peer in peers:
        alias = peer.get("alias") or peer.get("id")
        status = peer.get("status") or "unknown"
        tag = peer.get("role") or "peer"
        summary = peer.get("summary") or ""
        print(f"{alias}\t{status}\t[{tag}]\t{summary}")
    return 0


def cli_send(
    broker_url: str,
    broker_auth: str | None,
    self_alias: str,
    to_id: str,
    message: str,
    files: list[str] | None = None,
    as_alias: str | None = None,
    room_id: str | None = None,
    proactive: bool = False,
    reply_to_id: int | None = None,
) -> int:
    """Send `message` to `to_id`, optionally uploading `files` as attachments.

    `as_alias` overrides `self_alias` (the sender identity); host mode uses it so
    an agent replies as its own child peer rather than as the host.

    Every file is uploaded first; any failure (unreadable file, rejected upload)
    aborts with exit 1 before the message is sent, so peers never see a message
    that references attachments that do not exist.
    """
    if as_alias is not None and str(as_alias).strip() == "":
        print("Sender alias must not be empty", file=sys.stderr)
        return 1
    explicit_as_alias = as_alias is not None
    self_alias = (as_alias or "").strip() or self_alias
    from_id = self_alias or "cli"
    if self_alias:
        try:
            peers = _api_request(broker_url, broker_auth, "POST", "/list-peers", {"scope": "machine"})
            if isinstance(peers, list):
                matched = False
                for peer in peers:
                    if not isinstance(peer, dict):
                        continue
                    peer_id = str(peer.get("id") or "")
                    peer_alias = str(peer.get("alias") or "")
                    if peer_id == self_alias or peer_alias.lower() == self_alias.lower():
                        from_id = peer_id or self_alias
                        matched = True
                        break
                if explicit_as_alias and not matched:
                    print(f"Unknown sender alias {as_alias!r}: not a registered peer id or alias", file=sys.stderr)
                    return 1
        except Exception:
            pass
    attachment_ids: list[str] = []
    for path in files or []:
        try:
            uploaded = upload_attachment(broker_url, broker_auth, path, from_id=str(from_id))
        except (OSError, RuntimeError, ValueError) as exc:
            print(f"Attachment upload failed for {path!r}: {exc}", file=sys.stderr)
            return 1
        attachment_ids.append(str(uploaded["id"]))
        print(f"Uploaded {Path(path).name} ({uploaded.get('size')} bytes) as attachment {uploaded['id']}", file=sys.stderr)
    body: dict[str, Any] = {
        "from_id": from_id,
        "from_pid": os.getpid(),
        "to_id": to_id,
        "text": message,
    }
    if attachment_ids:
        body["attachments"] = attachment_ids
    if room_id and room_id.strip():
        body["room_id"] = room_id.strip()
    if proactive:
        body["proactive"] = True
    if reply_to_id is not None and reply_to_id > 0:
        body["reply_to_id"] = reply_to_id
    result = _api_request(broker_url, broker_auth, "POST", "/send-message", body)
    if not result.get("ok"):
        print(json.dumps(result, ensure_ascii=False), file=sys.stderr)
        return 1
    target = result.get("to_alias") or result.get("to_id") or to_id
    print(f"Sent to {target} ({result.get('to_id')})")
    return 0


def _normalize_broker_auth(value: str) -> str | None:
    """Accept a bare hub token or a full header value (`Bearer <token>`)."""
    value = value.strip()
    if not value:
        return None
    if " " in value:
        return value
    return f"Bearer {value}"


def main(argv: list[str] | None = None) -> int:
    _load_env_defaults()
    args = list(sys.argv[1:] if argv is None else argv)
    broker_url = os.environ.get("CLAUDE_PEERS_BROKER_URL", "http://127.0.0.1:7899").strip()
    broker_auth = _normalize_broker_auth(os.environ.get("CLAUDE_PEERS_BROKER_AUTH", ""))
    alias = os.environ.get("CLAUDE_PEERS_NAME", "").strip()

    if args and args[0] in ("self-update", "--self-update", "update"):
        force = "--force" in args[1:]
        sync_skill = "--no-skill" not in args[1:]
        res = self_update_from_hub(broker_url, broker_auth, force=force, sync_skill=sync_skill)
        print(json.dumps(res, ensure_ascii=False, indent=2))
        return 0
    if args and args[0] in ("list", "peers-list"):
        return cli_list(broker_url, broker_auth)
    if args and args[0] in ("send", "peers-send", "notify", "peers-notify"):
        is_notify = args[0] in ("notify", "peers-notify")
        # Positionals: <to_alias_or_id> then the message words (or just <message> for notify);
        # `--file/-f <path>` (repeatable) is uploaded, `--as <alias>` sets sender identity,
        # and `--proactive` routes to the bot's 1:1 direct room with the human operator.
        files: list[str] = []
        positional: list[str] = []
        as_alias: str | None = None
        room_id: str | None = None
        reply_to_id: int | None = None
        proactive = is_notify
        usage = "Usage: peers-send <to_alias_or_id> <message> [--file <path>]... [--as <alias>|--name <alias>] [--room <room_id>|--room-id <room_id>] [--reply-to <message_id>] [--proactive]"

        def flag_error(flag: str, requirement: str) -> int:
            print(f"{usage} ({flag} needs {requirement})", file=sys.stderr)
            return 2

        idx = 1
        while idx < len(args):
            arg = args[idx]
            if arg == "--":
                positional.extend(args[idx + 1:])
                break
            if arg == "--proactive":
                proactive = True
                idx += 1
                continue
            if arg in ("--as", "--name"):
                if idx + 1 >= len(args) or args[idx + 1] == "--" or not args[idx + 1].strip():
                    return flag_error(arg, "a non-empty alias")
                as_alias = args[idx + 1]
                idx += 2
                continue
            if arg.startswith("--as=") or arg.startswith("--name="):
                flag, value = arg.split("=", 1)
                if not value.strip():
                    return flag_error(flag, "a non-empty alias")
                as_alias = value
                idx += 1
                continue
            if arg in ("--room", "--room-id"):
                if idx + 1 >= len(args) or args[idx + 1] == "--" or not args[idx + 1].strip():
                    return flag_error(arg, "a non-empty room id")
                room_id = args[idx + 1]
                idx += 2
                continue
            if arg.startswith("--room=") or arg.startswith("--room-id="):
                flag, value = arg.split("=", 1)
                if not value.strip():
                    return flag_error(flag, "a non-empty room id")
                room_id = value
                idx += 1
                continue
            if arg == "--reply-to" or arg.startswith("--reply-to="):
                if arg == "--reply-to":
                    if idx + 1 >= len(args) or args[idx + 1] == "--":
                        return flag_error(arg, "a positive integer message id")
                    raw_reply_to = args[idx + 1]
                    idx += 2
                else:
                    raw_reply_to = arg[len("--reply-to="):]
                    idx += 1
                if not re.fullmatch(r"[0-9]+", raw_reply_to):
                    return flag_error("--reply-to", "a positive integer message id")
                parsed_reply_to = int(raw_reply_to)
                if parsed_reply_to <= 0:
                    return flag_error("--reply-to", "a positive integer message id")
                reply_to_id = parsed_reply_to
                continue
            if arg == "--file" or arg == "-f":
                if idx + 1 >= len(args):
                    print(f"Usage: peers-send <to_alias_or_id> <message> [--file <path>]... ({arg} needs a path)", file=sys.stderr)
                    return 2
                files.append(args[idx + 1])
                idx += 2
                continue
            if arg.startswith("--file="):
                files.append(arg[len("--file="):])
                idx += 1
                continue
            positional.append(arg)
            idx += 1
        if is_notify:
            if len(positional) < 1:
                print("Usage: peers-notify <message> [--file <path>]... [--as <alias>] [--room <room_id>]", file=sys.stderr)
                return 2
            to_target = "human"
            msg_text = " ".join(positional)
        else:
            if len(positional) < 2:
                print("Usage: peers-send <to_alias_or_id> <message> [--file <path>]... [--as <alias>] [--room <room_id>] [--proactive]", file=sys.stderr)
                return 2
            to_target = positional[0]
            msg_text = " ".join(positional[1:])
        kwargs: dict[str, Any] = {}
        if room_id:
            kwargs["room_id"] = room_id
        if proactive:
            kwargs["proactive"] = True
        if reply_to_id is not None:
            kwargs["reply_to_id"] = reply_to_id
        return cli_send(broker_url, broker_auth, alias, to_target, msg_text, files or None, as_alias, **kwargs)

    if not alias:
        print(
            "CLAUDE_PEERS_NAME is required (OPENBOT_AGENT is optional: "
            "set it to serve one agent, omit it to run as this machine's OpenBot host)",
            file=sys.stderr,
        )
        return 2
    agent = os.environ.get("OPENBOT_AGENT", "").strip() or None
    summary = os.environ.get("CLAUDE_PEERS_SUMMARY", "").strip()
    if not summary:
        summary = f"OpenBot ({agent})" if agent else "OpenBot host"
    client = OpenBotClient()
    try:
        agents_refresh_seconds = float(os.environ.get("OPENBOT_AGENTS_REFRESH_SECONDS", "").strip() or DEFAULT_AGENTS_REFRESH_SECONDS)
    except ValueError:
        agents_refresh_seconds = DEFAULT_AGENTS_REFRESH_SECONDS
    agents_refresh_seconds = max(0.0, agents_refresh_seconds)
    busy_policy = os.environ.get("OPENBOT_BUSY_POLICY", "queue").strip().lower() or "queue"
    daemon = OpenBotPeersDaemon(
        broker_url=broker_url,
        broker_auth=broker_auth,
        alias=alias,
        summary=summary,
        agent=agent,
        client=client,
        agents_refresh_seconds=agents_refresh_seconds,
        busy_policy=busy_policy,
    )

    def _handle_sig(_signum, _frame):
        daemon._stop_event.set()
        daemon._wake_event.set()
        daemon._hb_wake_event.set()

    signal.signal(signal.SIGTERM, _handle_sig)
    signal.signal(signal.SIGINT, _handle_sig)
    daemon.run_forever()
    if getattr(daemon, "_restart_for_update", False) is True:
        os.execv(sys.executable, [sys.executable, *sys.argv])
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
