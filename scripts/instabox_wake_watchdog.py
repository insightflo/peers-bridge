#!/usr/bin/env python3
"""Cooldown-aware Instabox wake-on-ready watchdog.

Watches the peers-bridge hub for the ``OpenBot-Instabox`` peer.  While the peer
is online (and not degraded) this script never touches SSH.  When the peer is
offline it may wake the sandbox over SSH, but only outside of any Instabox
free-plan cooldown window reported by the server (``can wake again at ...``)
and outside of its own exponential backoff / post-wake grace windows.

Design constraints:
  * Python 3.9+ standard library only.
  * Zero SSH while online, cooling down, or backing off.
  * Authorization tokens are never logged, printed, or persisted.
  * State file is written atomically with mode ``0600``.

Exit codes: 0 normally (even for transient SSH errors, so launchd/systemd
timers do not throttle), 1 for SSH errors only with ``--strict-exit``,
2 for invalid configuration / unexpected internal failures.
"""

from __future__ import annotations

import argparse
import datetime
import fcntl
import json
import math
import os
import pathlib
import re
import signal
import subprocess
import sys
import time
import urllib.error
import urllib.request
from dataclasses import dataclass, field
from typing import Any, Callable, Dict, List, Optional, Sequence

USER_AGENT = "peers-bridge-watchdog/1.0"
DEFAULT_PEER_ID = "fjylcxmj"
DEFAULT_PEER_ALIAS = "OpenBot-Instabox"
DEFAULT_SSH_HOST = "instabox-openbot01"
DEFAULT_SSH_TIMEOUT = 12
DEFAULT_SERVICE_USER = "openbot"
DEFAULT_SERVICE_UID = "990"
DEFAULT_SERVICE_NAME = "peers-openbot-bridge.service"
DEFAULT_STATE_FILE = "~/.peers-bridge/instabox-watchdog-state.json"
DEFAULT_WAKE_BUFFER = 20
DEFAULT_POST_WAKE_GRACE = 45
DEFAULT_INTERVAL = 60
DEFAULT_HUB_TIMEOUT = 10
MAX_BACKOFF_SECONDS = 600
BASE_BACKOFF_SECONDS = 60
SSH_TIMEOUT_SLACK = 20

# Values interpolated into a remote shell command MUST match these patterns.
SERVICE_USER_RE = re.compile(r"^[A-Za-z0-9._@-]+$")
SERVICE_NAME_RE = re.compile(r"^[A-Za-z0-9._@-]+$")
SERVICE_UID_RE = re.compile(r"^\d+$")

COOLDOWN_RE = re.compile(
    r"can\s+wake\s+again\s+at\s+"
    r"(\d{4}-\d{2}-\d{2}[T ]\d{2}:\d{2}:\d{2}(?:\.\d+)?(?:Z|[+-]\d{2}:?\d{2})?)",
    re.IGNORECASE,
)
WAKE_OK_RE = re.compile(r"WAKE_OK\b.*?restarted=(\d)", re.IGNORECASE)

# Environment variable name bundles (process env, then --env-file fallback).
ENV_HUB_URL = ("CLAUDE_PEERS_BROKER_URL", "CLAUDE_PEERS_HUB_URL", "PEERS_INSTABOX_HUB_URL")
ENV_TOKEN = ("CLAUDE_PEERS_BROKER_AUTH", "CLAUDE_PEERS_TOKEN", "PEERS_INSTABOX_TOKEN")


class HubError(Exception):
    """Transient/structural failure while querying the hub."""


class ConfigError(Exception):
    """Configuration is unusable (unsafe or missing values)."""


# --------------------------------------------------------------------------- #
# small helpers
# --------------------------------------------------------------------------- #
def _truncate(text: Any, limit: int = 300) -> str:
    value = "" if text is None else str(text)
    value = value.replace("\r", " ").replace("\n", " ").strip()
    return value if len(value) <= limit else value[: limit - 3] + "..."


def normalize_authorization(token: str) -> str:
    """Return an Authorization header value; preserve an existing scheme."""
    value = (token or "").strip()
    if not value:
        return ""
    parts = value.split(None, 1)
    if len(parts) == 2 and re.fullmatch(r"[A-Za-z][A-Za-z0-9+._-]*", parts[0]):
        # Already carries an auth scheme (Bearer, Basic, Token, ...).
        return value
    return "Bearer " + value


def _normalize_iso(value: str) -> Optional[str]:
    """Turn Instabox/ISO8601 variants into something fromisoformat accepts."""
    text = (value or "").strip()
    if not text:
        return None
    if text.endswith(("Z", "z")):
        text = text[:-1] + "+00:00"
    # +0900 / -0530 -> +09:00 / -05:30
    m = re.search(r"([+-])(\d{2})(\d{2})$", text)
    if m:
        text = text[: m.start()] + "%s%s:%s" % (m.group(1), m.group(2), m.group(3))
    return text


def parse_iso8601(value: Any) -> Optional[datetime.datetime]:
    """Parse an ISO8601 timestamp into an aware UTC datetime (or None)."""
    normalized = _normalize_iso(str(value or ""))
    if not normalized:
        return None
    try:
        parsed = datetime.datetime.fromisoformat(normalized)
    except ValueError:
        return None
    if parsed.tzinfo is None:
        parsed = parsed.replace(tzinfo=datetime.timezone.utc)
    return parsed.astimezone(datetime.timezone.utc)


def parse_cooldown_until(text: Any) -> Optional[datetime.datetime]:
    """Extract ``can wake again at <ISO8601>`` from server output (UTC aware)."""
    if not text:
        return None
    match = COOLDOWN_RE.search(str(text))
    if not match:
        return None
    return parse_iso8601(match.group(1))


def format_timestamp(ts: Optional[float]) -> Optional[str]:
    if ts is None:
        return None
    return datetime.datetime.fromtimestamp(float(ts), datetime.timezone.utc).strftime(
        "%Y-%m-%dT%H:%M:%SZ"
    )


def parse_timestamp(value: Any) -> Optional[float]:
    parsed = parse_iso8601(value)
    return None if parsed is None else parsed.timestamp()


def validate_remote_targets(user: str, uid: str, service: str) -> List[str]:
    """Return a list of validation problems (empty when safe to interpolate)."""
    problems: List[str] = []
    if not SERVICE_USER_RE.fullmatch(user or ""):
        problems.append("invalid service_user")
    if not SERVICE_UID_RE.fullmatch(uid or ""):
        problems.append("invalid service_uid")
    if not SERVICE_NAME_RE.fullmatch(service or ""):
        problems.append("invalid service_name")
    return problems


def build_remote_command(user: str, uid: str, service: str) -> str:
    """Build the remote wake command; caller MUST validate first."""
    problems = validate_remote_targets(user, uid, service)
    if problems:
        raise ConfigError("; ".join(problems))
    return (
        "TARGET_USER={user}; TARGET_UID={uid}; SERVICE={service}; "
        'systemctl_user() {{ sudo -n -u "$TARGET_USER" env '
        'XDG_RUNTIME_DIR="/run/user/$TARGET_UID" systemctl --user "$@"; }}; '
        'if systemctl_user is-active --quiet "$SERVICE"; then '
        'echo "WAKE_OK service=active restarted=0"; exit 0; fi; '
        'systemctl_user restart "$SERVICE" || exit 1; '
        'if systemctl_user is-active --quiet "$SERVICE"; then '
        'echo "WAKE_OK service=active restarted=1"; exit 0; fi; '
        'echo "WAKE_FAIL service=inactive"; exit 1'
    ).format(user=user, uid=uid, service=service)


# --------------------------------------------------------------------------- #
# configuration
# --------------------------------------------------------------------------- #
@dataclass
class Config:
    hub_url: str = ""
    token: str = ""
    peer_id: str = DEFAULT_PEER_ID
    peer_alias: str = DEFAULT_PEER_ALIAS
    ssh_host: str = DEFAULT_SSH_HOST
    ssh_timeout: int = DEFAULT_SSH_TIMEOUT
    service_user: str = DEFAULT_SERVICE_USER
    service_uid: str = DEFAULT_SERVICE_UID
    service_name: str = DEFAULT_SERVICE_NAME
    state_file: str = DEFAULT_STATE_FILE
    wake_buffer: int = DEFAULT_WAKE_BUFFER
    post_wake_grace: int = DEFAULT_POST_WAKE_GRACE
    interval: int = DEFAULT_INTERVAL
    hub_timeout: int = DEFAULT_HUB_TIMEOUT
    skip_hub_check: bool = False
    dry_run: bool = False
    json_output: bool = False
    strict_exit: bool = False
    once: bool = False
    daemon: bool = False
    status: bool = False
    env_file: Optional[str] = None

    @property
    def authorization(self) -> str:
        return normalize_authorization(self.token)

    @property
    def state_path(self) -> pathlib.Path:
        return pathlib.Path(os.path.expanduser(self.state_file)).resolve()


def parse_env_file(path: str) -> Dict[str, str]:
    """Parse simple ``KEY=VALUE`` env files (comments, blanks, quotes)."""
    values: Dict[str, str] = {}
    try:
        text = pathlib.Path(os.path.expanduser(path)).read_text(encoding="utf-8")
    except OSError:
        return values
    for raw_line in text.splitlines():
        line = raw_line.strip()
        if not line or line.startswith("#"):
            continue
        if line.startswith("export "):
            line = line[len("export ") :].strip()
        if "=" not in line:
            continue
        key, value = line.split("=", 1)
        key = key.strip()
        value = value.strip()
        if len(value) >= 2 and value[0] == value[-1] and value[0] in "\"'":
            value = value[1:-1]
        if key:
            values[key] = value
    return values


def _resolve(cli_value: Any, env_keys: Sequence[str], file_values: Dict[str, str], default: Any) -> Any:
    """Precedence: CLI > process env > --env-file > default."""
    if cli_value is not None:
        return cli_value
    for key in env_keys:
        value = os.environ.get(key)
        if value not in (None, ""):
            return value
    for key in env_keys:
        value = file_values.get(key)
        if value not in (None, ""):
            return value
    return default


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        prog="instabox_wake_watchdog.py",
        description=(
            "Cooldown-aware Instabox wake-on-ready watchdog. Queries the hub "
            "before touching SSH, honours Instabox cooldown windows and applies "
            "exponential backoff on transient failures."
        ),
        epilog=(
            "Environment: CLAUDE_PEERS_BROKER_URL / CLAUDE_PEERS_HUB_URL, "
            "CLAUDE_PEERS_BROKER_AUTH / CLAUDE_PEERS_TOKEN, plus PEERS_INSTABOX_* "
            "overrides. Tokens are never printed or persisted."
        ),
    )
    parser.add_argument("--env-file", default=None, help="KEY=VALUE env file (CLI > env > env-file > defaults)")
    parser.add_argument("--hub-url", default=None, help="peers-bridge hub base URL")
    parser.add_argument("--token", default=None, help="hub auth token (never logged)")
    parser.add_argument("--peer-id", default=None, help="peer id to watch (default %s)" % DEFAULT_PEER_ID)
    parser.add_argument("--peer-alias", default=None, help="peer alias fallback (default %s)" % DEFAULT_PEER_ALIAS)
    parser.add_argument("--ssh-host", default=None, help="SSH host/alias (default %s)" % DEFAULT_SSH_HOST)
    parser.add_argument("--ssh-timeout", type=int, default=None, help="SSH connect timeout seconds (default %d)" % DEFAULT_SSH_TIMEOUT)
    parser.add_argument("--service-user", default=None, help="remote service user (default %s)" % DEFAULT_SERVICE_USER)
    parser.add_argument("--service-uid", default=None, help="remote service uid (default %s)" % DEFAULT_SERVICE_UID)
    parser.add_argument("--service-name", default=None, help="remote systemd unit (default %s)" % DEFAULT_SERVICE_NAME)
    parser.add_argument("--state-file", default=None, help="state file path (default %s)" % DEFAULT_STATE_FILE)
    parser.add_argument("--wake-buffer", type=int, default=None, help="seconds added after cooldown expiry (default %d)" % DEFAULT_WAKE_BUFFER)
    parser.add_argument("--post-wake-grace", type=int, default=None, help="seconds to wait after a wake (default %d)" % DEFAULT_POST_WAKE_GRACE)
    parser.add_argument("--hub-timeout", type=float, default=None, help="hub HTTP timeout seconds (default %d)" % DEFAULT_HUB_TIMEOUT)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--once", action="store_true", help="run a single tick (default)")
    mode.add_argument("--daemon", action="store_true", help="loop forever")
    parser.add_argument("--interval", type=int, default=None, help="daemon interval seconds (default %d)" % DEFAULT_INTERVAL)
    parser.add_argument("--status", action="store_true", help="print the saved state as JSON and exit")
    parser.add_argument("--dry-run", action="store_true", help="no SSH and no state writes")
    parser.add_argument("--json", dest="json_output", action="store_true", help="single-line JSON output")
    parser.add_argument("--skip-hub-check", action="store_true", help="skip the hub query (manual SSH recovery)")
    parser.add_argument("--strict-exit", action="store_true", help="exit 1 on SSH errors")
    return parser


def build_config(args: argparse.Namespace) -> Config:
    file_values: Dict[str, str] = {}
    if args.env_file:
        file_values = parse_env_file(args.env_file)
    cfg = Config()
    cfg.env_file = args.env_file
    cfg.hub_url = str(
        _resolve(args.hub_url, ENV_HUB_URL, file_values, "") or ""
    ).strip()
    cfg.token = str(_resolve(args.token, ENV_TOKEN, file_values, "") or "").strip()
    cfg.peer_id = str(_resolve(args.peer_id, ("PEERS_INSTABOX_PEER_ID",), file_values, DEFAULT_PEER_ID))
    cfg.peer_alias = str(_resolve(args.peer_alias, ("PEERS_INSTABOX_PEER_ALIAS",), file_values, DEFAULT_PEER_ALIAS))
    cfg.ssh_host = str(_resolve(args.ssh_host, ("PEERS_INSTABOX_SSH_HOST",), file_values, DEFAULT_SSH_HOST))
    cfg.ssh_timeout = int(_resolve(args.ssh_timeout, ("PEERS_INSTABOX_SSH_TIMEOUT",), file_values, DEFAULT_SSH_TIMEOUT))
    cfg.service_user = str(_resolve(args.service_user, ("PEERS_INSTABOX_SERVICE_USER",), file_values, DEFAULT_SERVICE_USER))
    cfg.service_uid = str(_resolve(args.service_uid, ("PEERS_INSTABOX_SERVICE_UID",), file_values, DEFAULT_SERVICE_UID))
    cfg.service_name = str(_resolve(args.service_name, ("PEERS_INSTABOX_SERVICE_NAME",), file_values, DEFAULT_SERVICE_NAME))
    cfg.state_file = str(_resolve(args.state_file, ("PEERS_INSTABOX_WATCHDOG_STATE",), file_values, DEFAULT_STATE_FILE))
    cfg.wake_buffer = int(_resolve(args.wake_buffer, ("PEERS_INSTABOX_WAKE_BUFFER_SECONDS",), file_values, DEFAULT_WAKE_BUFFER))
    cfg.post_wake_grace = int(_resolve(args.post_wake_grace, ("PEERS_INSTABOX_POST_WAKE_GRACE",), file_values, DEFAULT_POST_WAKE_GRACE))
    cfg.interval = int(_resolve(args.interval, ("PEERS_INSTABOX_INTERVAL",), file_values, DEFAULT_INTERVAL))
    cfg.hub_timeout = float(_resolve(args.hub_timeout, ("PEERS_INSTABOX_HUB_TIMEOUT",), file_values, DEFAULT_HUB_TIMEOUT))
    cfg.skip_hub_check = bool(args.skip_hub_check)
    cfg.dry_run = bool(args.dry_run)
    cfg.json_output = bool(args.json_output)
    cfg.strict_exit = bool(args.strict_exit)
    cfg.once = bool(args.once)
    cfg.daemon = bool(args.daemon)
    cfg.status = bool(args.status)
    if not cfg.daemon:
        cfg.once = True
    if cfg.daemon and cfg.interval < 1:
        raise ConfigError("--interval must be >= 1")
    return cfg


# --------------------------------------------------------------------------- #
# state file
# --------------------------------------------------------------------------- #
def load_state(path: pathlib.Path) -> Dict[str, Any]:
    try:
        raw = path.read_text(encoding="utf-8")
    except OSError:
        return {}
    try:
        parsed = json.loads(raw)
    except (ValueError, TypeError):
        return {}
    return parsed if isinstance(parsed, dict) else {}


def save_state(path: pathlib.Path, state: Dict[str, Any]) -> None:
    """Atomically persist ``state`` with mode 0600."""
    state = dict(state)
    state.pop("token", None)
    state.pop("auth", None)
    path.parent.mkdir(parents=True, exist_ok=True)
    payload = json.dumps(state, ensure_ascii=False, sort_keys=True) + "\n"
    tmp_path = path.with_name("%s.tmp.%d" % (path.name, os.getpid()))
    fd = os.open(str(tmp_path), os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            handle.write(payload)
            handle.flush()
            os.fsync(handle.fileno())
        os.chmod(str(tmp_path), 0o600)
        os.replace(str(tmp_path), str(path))
    finally:
        if os.path.exists(str(tmp_path)):
            try:
                os.unlink(str(tmp_path))
            except OSError:
                pass
    os.chmod(str(path), 0o600)


def acquire_state_lock(state_path: pathlib.Path) -> Optional[int]:
    """Non-blocking flock on ``<state-file>.lock``; None when contended."""
    lock_path = state_path.with_name(state_path.name + ".lock")
    lock_path.parent.mkdir(parents=True, exist_ok=True)
    fd = os.open(str(lock_path), os.O_CREAT | os.O_RDWR, 0o600)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError:
        os.close(fd)
        return None
    return fd


def release_state_lock(fd: Optional[int]) -> None:
    if fd is None:
        return
    try:
        fcntl.flock(fd, fcntl.LOCK_UN)
    except OSError:
        pass
    try:
        os.close(fd)
    except OSError:
        pass


# --------------------------------------------------------------------------- #
# hub query
# --------------------------------------------------------------------------- #
def _hub_headers(cfg: Config, include_content_type: bool) -> Dict[str, str]:
    headers = {
        "Accept": "application/json",
        "User-Agent": USER_AGENT,
    }
    if include_content_type:
        headers["Content-Type"] = "application/json"
    auth = cfg.authorization
    if auth:
        headers["Authorization"] = auth
    return headers


def _read_json_body(raw: bytes) -> Any:
    try:
        text = raw.decode("utf-8", "replace").strip()
    except Exception:  # pragma: no cover - defensive
        raise HubError("hub returned undecodable body")
    if not text:
        raise HubError("hub returned empty body")
    if text[0] not in "[{":
        raise HubError("hub returned non-JSON response")
    try:
        return json.loads(text)
    except ValueError:
        raise HubError("hub returned malformed JSON")


def _extract_peers(payload: Any) -> List[Dict[str, Any]]:
    if isinstance(payload, list):
        peers = payload
    elif isinstance(payload, dict):
        peers = payload.get("peers")
        if peers is None:
            peers = payload.get("data")
        if peers is None:
            raise HubError("hub JSON payload has no peers list")
    else:
        raise HubError("hub JSON payload has unexpected type")
    if not isinstance(peers, list):
        raise HubError("hub peers value is not a list")
    return [peer for peer in peers if isinstance(peer, dict)]


def _request(url: str, method: str, headers: Dict[str, str], data: Optional[bytes], timeout: float) -> Any:
    request = urllib.request.Request(url, data=data, headers=headers, method=method)
    try:
        with urllib.request.urlopen(request, timeout=timeout) as response:  # noqa: S310 (operator URL)
            return _read_json_body(response.read())
    except urllib.error.HTTPError as exc:
        code = getattr(exc, "code", "error")
        exc.close()
        raise HubError("hub HTTP %s" % code)
    except HubError:
        raise
    except urllib.error.URLError as exc:
        raise HubError("hub unreachable: %s" % _truncate(getattr(exc, "reason", exc), 120))
    except (TimeoutError, OSError) as exc:
        raise HubError("hub request failed: %s" % _truncate(exc, 120))


def fetch_peers(
    cfg: Config,
    opener: Optional[Callable[..., Any]] = None,
    timeout: Optional[float] = None,
) -> List[Dict[str, Any]]:
    """POST ``/list-peers``; fall back to ``GET /api/snapshot`` on 404/405."""
    if not cfg.hub_url:
        raise HubError("no hub URL configured")
    base = cfg.hub_url.rstrip("/")
    request_timeout = float(cfg.hub_timeout if timeout is None else timeout)
    headers = _hub_headers(cfg, include_content_type=True)
    list_url = base + "/list-peers"

    request = urllib.request.Request(
        list_url, data=b"{}", headers=headers, method="POST"
    )
    try:
        opener_func = opener or urllib.request.urlopen
        with opener_func(request, timeout=request_timeout) as response:
            payload = _read_json_body(response.read())
        return _extract_peers(payload)
    except urllib.error.HTTPError as exc:
        code = getattr(exc, "code", None)
        exc.close()
        if code not in (404, 405):
            raise HubError("hub HTTP %s" % code)
    except HubError:
        raise
    except urllib.error.URLError as exc:
        raise HubError("hub unreachable: %s" % _truncate(getattr(exc, "reason", exc), 120))
    except (TimeoutError, OSError) as exc:
        raise HubError("hub request failed: %s" % _truncate(exc, 120))

    # Fallback path carries the SAME Authorization + User-Agent headers.
    fallback_url = base + "/api/snapshot"
    fallback_headers = _hub_headers(cfg, include_content_type=False)
    return _extract_peers(
        _request(fallback_url, "GET", fallback_headers, None, request_timeout)
    )


def find_peer(peers: Sequence[Dict[str, Any]], cfg: Config) -> Optional[Dict[str, Any]]:
    for peer in peers:
        for key in ("id", "peer_id", "peerId"):
            if str(peer.get(key) or "") == cfg.peer_id:
                return peer
    alias = (cfg.peer_alias or "").strip().lower()
    if not alias:
        return None
    for peer in peers:
        for key in ("alias", "display_name", "displayName", "summary", "name"):
            if alias in str(peer.get(key) or "").strip().lower():
                return peer
    return None


def peer_is_online(peer: Dict[str, Any]) -> bool:
    status = str(peer.get("status") or "").strip().lower()
    backend = str(peer.get("backend_status") or peer.get("backendStatus") or "").strip().lower()
    return status == "online" and backend != "degraded"


# --------------------------------------------------------------------------- #
# SSH wake
# --------------------------------------------------------------------------- #
def default_ssh_runner(host: str, remote_command: str, timeout: int) -> Dict[str, Any]:
    """Run ``ssh`` with the host strictly as an argv element (no shell)."""
    if not host or host.startswith("-"):
        return {"returncode": None, "stdout": "", "stderr": "", "error": "invalid ssh host"}
    argv = [
        "ssh",
        "-o",
        "BatchMode=yes",
        "-o",
        "ConnectTimeout=%d" % int(timeout),
        "-o",
        "ServerAliveInterval=10",
        host,
        remote_command,
    ]
    try:
        completed = subprocess.run(
            argv,
            capture_output=True,
            text=True,
            timeout=int(timeout) + SSH_TIMEOUT_SLACK,
            check=False,
        )
    except subprocess.TimeoutExpired:
        return {"returncode": None, "stdout": "", "stderr": "", "error": "ssh timed out"}
    except FileNotFoundError:
        return {"returncode": None, "stdout": "", "stderr": "", "error": "ssh binary not found"}
    except OSError as exc:
        return {"returncode": None, "stdout": "", "stderr": "", "error": _truncate(exc, 200)}
    return {
        "returncode": completed.returncode,
        "stdout": completed.stdout or "",
        "stderr": completed.stderr or "",
        "error": None,
    }


# --------------------------------------------------------------------------- #
# watchdog
# --------------------------------------------------------------------------- #
@dataclass
class TickResult:
    action: str
    state: str = ""
    detail: str = ""
    extra: Dict[str, Any] = field(default_factory=dict)
    exit_code: int = 0

    def to_dict(self) -> Dict[str, Any]:
        payload: Dict[str, Any] = {"action": self.action}
        if self.state:
            payload["state"] = self.state
        if self.detail:
            payload["detail"] = self.detail
        for key, value in self.extra.items():
            payload[key] = value
        return payload


class Watchdog:
    def __init__(
        self,
        cfg: Config,
        clock: Callable[[], float] = time.time,
        ssh_runner: Optional[Callable[[str, str, int], Dict[str, Any]]] = None,
        hub_fetcher: Optional[Callable[[], List[Dict[str, Any]]]] = None,
    ) -> None:
        self.cfg = cfg
        self.clock = clock
        self.ssh_runner = ssh_runner or default_ssh_runner
        self.hub_fetcher = hub_fetcher or (lambda: fetch_peers(cfg))
        self.state_path = cfg.state_path

    # -- state helpers -----------------------------------------------------
    def get_state(self) -> Dict[str, Any]:
        return load_state(self.state_path)

    def _persist(self, state: Dict[str, Any]) -> None:
        if self.cfg.dry_run:
            return
        save_state(self.state_path, state)

    # -- tick --------------------------------------------------------------
    def tick(self) -> TickResult:
        cfg = self.cfg
        now = float(self.clock())
        state = self.get_state()
        hub_error: Optional[str] = None

        if not cfg.skip_hub_check:
            try:
                peers = self.hub_fetcher()
            except HubError as exc:
                hub_error = _truncate(exc, 200)
                state["last_hub_error"] = hub_error
                state["last_hub_checked_at"] = format_timestamp(now)
            else:
                peer = find_peer(peers, cfg)
                if peer is not None and peer_is_online(peer):
                    state.update(
                        {
                            "state": "online",
                            "peer_id": cfg.peer_id,
                            "last_online_at": format_timestamp(now),
                            "updated_at": format_timestamp(now),
                            "consecutive_errors": 0,
                        }
                    )
                    state.pop("cooldown_until", None)
                    state.pop("next_retry_at", None)
                    state.pop("last_hub_error", None)
                    state["last_hub_checked_at"] = format_timestamp(now)
                    self._persist(state)
                    return TickResult(
                        action="already_online",
                        state="online",
                        detail="peer %s online; no SSH needed" % cfg.peer_id,
                    )
                state["last_hub_checked_at"] = format_timestamp(now)
                if peer is None:
                    state["peer_found"] = False
                else:
                    state["peer_found"] = True
                    state["peer_status"] = str(peer.get("status") or "unknown")

        # --- zero-SSH guards ---------------------------------------------
        cooldown_until = parse_timestamp(state.get("cooldown_until"))
        if cooldown_until is not None and now < cooldown_until:
            return TickResult(
                action="cooldown_wait",
                state="cooldown",
                detail="cooldown active; no SSH",
                extra={
                    "remaining_seconds": int(math.ceil(cooldown_until - now)),
                    "cooldown_until": format_timestamp(cooldown_until),
                    "hub_error": hub_error,
                },
            )

        next_retry_at = parse_timestamp(state.get("next_retry_at"))
        if next_retry_at is not None and now < next_retry_at:
            return TickResult(
                action="backoff_wait",
                state=str(state.get("state") or "backoff"),
                detail="backoff/grace active; no SSH",
                extra={
                    "remaining_seconds": int(math.ceil(next_retry_at - now)),
                    "next_retry_at": format_timestamp(next_retry_at),
                    "hub_error": hub_error,
                },
            )

        problems = validate_remote_targets(cfg.service_user, cfg.service_uid, cfg.service_name)
        if problems:
            return TickResult(
                action="invalid_config",
                state=str(state.get("state") or "error"),
                detail="; ".join(problems),
                extra={"hub_error": hub_error},
                exit_code=2,
            )

        try:
            remote_command = build_remote_command(cfg.service_user, cfg.service_uid, cfg.service_name)
        except ConfigError as exc:  # pragma: no cover - guarded above
            return TickResult(action="invalid_config", detail=str(exc), exit_code=2)

        if cfg.dry_run:
            return TickResult(
                action="dry_run",
                state=str(state.get("state") or "unknown"),
                detail="dry-run: no SSH, no state write",
                extra={"ssh_host": cfg.ssh_host, "remote_command": remote_command,
                       "hub_error": hub_error},
            )

        # --- SSH probe ----------------------------------------------------
        outcome = self.ssh_runner(cfg.ssh_host, remote_command, cfg.ssh_timeout)
        stdout = str(outcome.get("stdout") or "")
        stderr = str(outcome.get("stderr") or "")
        error = outcome.get("error")
        combined = "\n".join(part for part in (stdout, stderr, error or "") if part)
        returncode = outcome.get("returncode")

        wake_at = parse_cooldown_until(combined)
        if wake_at is not None:
            cooldown_until_ts = wake_at.timestamp() + float(cfg.wake_buffer)
            state.update(
                {
                    "state": "cooldown",
                    "peer_id": cfg.peer_id,
                    "cooldown_until": format_timestamp(cooldown_until_ts),
                    "last_error": _truncate(combined),
                    "consecutive_errors": 0,
                    "updated_at": format_timestamp(now),
                }
            )
            state.pop("next_retry_at", None)
            self._persist(state)
            return TickResult(
                action="cooldown_detected",
                state="cooldown",
                detail="Instabox cooldown saved",
                extra={
                    "cooldown_until": state["cooldown_until"],
                    "cooldown_seconds": int(math.ceil(cooldown_until_ts - now)),
                    "hub_error": hub_error,
                },
            )

        wake_ok = WAKE_OK_RE.search(combined)
        restarted = bool(wake_ok and wake_ok.group(1) == "1")
        if returncode == 0 and wake_ok:
            grace_until = now + float(cfg.post_wake_grace)
            state.update(
                {
                    "state": "woken",
                    "peer_id": cfg.peer_id,
                    "last_wake_at": format_timestamp(now),
                    "next_retry_at": format_timestamp(grace_until),
                    "consecutive_errors": 0,
                    "updated_at": format_timestamp(now),
                }
            )
            state.pop("cooldown_until", None)
            state.pop("last_error", None)
            self._persist(state)
            return TickResult(
                action="woken",
                state="woken",
                detail="sandbox awake; service active",
                extra={
                    "restarted": restarted,
                    "ssh_host": cfg.ssh_host,
                    "post_wake_grace_until": format_timestamp(grace_until),
                    "hub_error": hub_error,
                },
            )

        errors = int(state.get("consecutive_errors") or 0) + 1
        backoff = min(MAX_BACKOFF_SECONDS, BASE_BACKOFF_SECONDS * (2 ** (errors - 1)))
        next_retry = now + backoff
        detail = _truncate(error or stderr or stdout or ("ssh exit %s" % returncode))
        state.update(
            {
                "state": "error",
                "peer_id": cfg.peer_id,
                "consecutive_errors": errors,
                "next_retry_at": format_timestamp(next_retry),
                "last_error": detail,
                "updated_at": format_timestamp(now),
            }
        )
        self._persist(state)
        return TickResult(
            action="ssh_error",
            state="error",
            detail=detail,
            extra={
                "consecutive_errors": errors,
                "backoff_seconds": backoff,
                "next_retry_at": state["next_retry_at"],
                "strict_exit": cfg.strict_exit,
                "hub_error": hub_error,
            },
            exit_code=1 if cfg.strict_exit else 0,
        )


# --------------------------------------------------------------------------- #
# output / CLI
# --------------------------------------------------------------------------- #
def format_human(result: TickResult) -> str:
    bits = ["action=%s" % result.action]
    if result.state:
        bits.append("state=%s" % result.state)
    if result.detail:
        bits.append(result.detail)
    for key in sorted(result.extra):
        if key == "remote_command":
            continue
        value = result.extra[key]
        if value is None:
            continue
        bits.append("%s=%s" % (key, value))
    return " ".join(bits)


def emit(result: TickResult, as_json: bool) -> None:
    if as_json:
        print(json.dumps(result.to_dict(), ensure_ascii=False, sort_keys=True))
    else:
        print(format_human(result))


def run_status(cfg: Config, as_json: bool) -> int:
    state = load_state(cfg.state_path)
    payload = {
        "state_file": str(cfg.state_path),
        "hub_url": cfg.hub_url,
        "peer_id": cfg.peer_id,
        "peer_alias": cfg.peer_alias,
        "ssh_host": cfg.ssh_host,
        "service_name": cfg.service_name,
        "skip_hub_check": cfg.skip_hub_check,
        "state": state,
    }
    if as_json:
        print(json.dumps(payload, ensure_ascii=False, sort_keys=True))
    else:
        print(json.dumps(payload, ensure_ascii=False, indent=2, sort_keys=True))
    return 0


def _locked_result() -> TickResult:
    return TickResult(
        action="locked_skip",
        state="locked",
        detail="another watchdog instance holds the lock",
    )


def run_once(cfg: Config) -> TickResult:
    watchdog = Watchdog(cfg)
    lock_fd = acquire_state_lock(watchdog.state_path)
    if lock_fd is None:
        return _locked_result()
    try:
        return watchdog.tick()
    finally:
        release_state_lock(lock_fd)


def run_daemon(cfg: Config, as_json: bool) -> int:
    watchdog = Watchdog(cfg)
    stop = {"flag": False}

    def _handle(signum, _frame):  # noqa: ANN001 - signal handler signature
        stop["flag"] = True
        print("received signal %s; shutting down" % signum, file=sys.stderr)

    previous: Dict[int, Any] = {}
    for sig in (signal.SIGINT, signal.SIGTERM):
        try:
            previous[sig] = signal.signal(sig, _handle)
        except (ValueError, OSError):  # pragma: no cover - non-main thread
            pass
    try:
        while not stop["flag"]:
            lock_fd = acquire_state_lock(watchdog.state_path)
            if lock_fd is None:
                result = _locked_result()
            else:
                try:
                    result = watchdog.tick()
                except Exception as exc:  # pragma: no cover - defensive
                    result = TickResult(action="internal_error", detail=_truncate(exc), exit_code=2)
                finally:
                    release_state_lock(lock_fd)
            emit(result, as_json)
            if result.exit_code == 2:
                return result.exit_code
            deadline = time.time() + max(1, int(cfg.interval))
            while not stop["flag"] and time.time() < deadline:
                time.sleep(min(1.0, max(0.0, deadline - time.time())))
    finally:
        for sig, handler in previous.items():
            try:
                signal.signal(sig, handler)
            except (ValueError, OSError):  # pragma: no cover
                pass
    return 0


def main(argv: Optional[Sequence[str]] = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)
    try:
        cfg = build_config(args)
    except (ConfigError, ValueError) as exc:
        print("error: %s" % exc, file=sys.stderr)
        return 2

    if cfg.status:
        return run_status(cfg, cfg.json_output)

    if cfg.daemon:
        return run_daemon(cfg, cfg.json_output)

    result = run_once(cfg)
    emit(result, cfg.json_output)
    return result.exit_code


if __name__ == "__main__":
    sys.exit(main())
