#!/usr/bin/env python3
"""Provider-agnostic multi-VM cooldown / sleep wake-on-ready watchdog.

Watches any number of peers-bridge hub peers (Instabox, Fly.io auto-stop,
GitHub Codespaces, Render/Modal/E2B, self-hosted sleep VMs, ...) from a single
declarative JSON config.  For every tick exactly ONE hub query is issued for
ALL enabled targets; a target that is already online, still cooling down, or
backing off is never probed.

Design constraints:
  * Python 3.9+ standard library only, no third-party packages.
  * Zero wake probes while a target is online, cooling down, or backing off.
  * Both wake methods are injection-safe: SSH goes through argv only and the
    remote systemd command is built from strict allowlist-validated values;
    HTTP wake URLs must be ``https://`` unless explicitly opted out.
  * Hub tokens are never logged, printed, or persisted.
  * State file is written atomically with mode ``0600`` and guarded by a
    non-blocking ``flock`` so overlapping timers can never corrupt it.

Modes: ``--once`` (default), ``--daemon --interval N``, ``--status``,
``--dry-run``, ``--json``, ``--skip-hub-check``, ``--init-config PATH``.

Exit codes: 0 normally, 1 for wake errors only with ``--strict-exit``,
2 for invalid configuration / unexpected internal failures.
"""

from __future__ import annotations

import argparse
import base64
import datetime
import email.utils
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
import urllib.parse
import urllib.request
from dataclasses import dataclass, field
from typing import Any, Callable, Dict, List, Optional, Sequence, Tuple

USER_AGENT = "peers-bridge-watchdog/1.0"
DEFAULT_CONFIG_FILE = "~/.config/peers-bridge/vm-wake-targets.json"
DEFAULT_STATE_FILE = "~/.peers-bridge/vm-wake-watchdog-state.json"
DEFAULT_WAKE_BUFFER = 20
DEFAULT_POST_WAKE_GRACE = 45
DEFAULT_SSH_TIMEOUT = 12
DEFAULT_HTTP_TIMEOUT = 15
DEFAULT_INTERVAL = 60
DEFAULT_HUB_TIMEOUT = 10
BASE_BACKOFF_SECONDS = 60
MAX_BACKOFF_SECONDS = 600
MAX_COOLDOWN_SECONDS = 7 * 24 * 3600
SSH_TIMEOUT_SLACK = 20

# Values interpolated into a remote shell command MUST match these patterns.
SERVICE_USER_RE = re.compile(r"^[A-Za-z0-9._@-]+$")
SERVICE_NAME_RE = re.compile(r"^[A-Za-z0-9._@-]+$")
SERVICE_UID_RE = re.compile(r"^\d+$")
# Windows Scheduled Task names: letters/digits/dot/underscore/space/hyphen only.
# Deliberately rejects quotes, semicolons, backticks, ``$``, ``|``, ``&``, ``<``,
# ``>``, newlines and ``..`` so nothing can ever reach ``cmd.exe``/PowerShell
# parsing as an operator (the script itself is Base64``-EncodedCommand`` anyway).
WINDOWS_TASK_NAME_RE = re.compile(r"^[A-Za-z0-9._ -]{1,128}$")
LAUNCHD_LABEL_RE = re.compile(r"^[A-Za-z0-9._-]{1,128}$")
SERVICE_MANAGER_CHOICES = ("systemd", "windows_task", "launchd", "none")
WAKE_OK_RE = re.compile(r"WAKE_OK\b.*?restarted=(\d)", re.IGNORECASE)

_ISO = (
    r"(\d{4}-\d{2}-\d{2}[T ]\d{2}:\d{2}:\d{2}(?:\.\d+)?"
    r"(?:Z|z|[+-]\d{2}:?\d{2})?)"
)
_ISO_ANCHOR = (
    r"(?:can\s+wake\s+again\s+at|available(?:\s+again)?\s+at|retry\s+after|"
    r"cooldown(?:\s+ends|\s+until)?|resumes?\s+at|unlocks?\s+at)"
)
COOLDOWN_ISO_RE = re.compile(_ISO_ANCHOR + r"\s*:?\s*" + _ISO, re.IGNORECASE)
COOLDOWN_REL_RE = re.compile(
    r"(?:retry|try\s+again|wak(?:e|ing)(?:\s+again)?|available(?:\s+again)?|"
    r"cooling\s+down|cooldown|wait)"
    r"\s*(?:in|for|:)?\s*(\d+)\s*"
    r"(s|sec|secs|second|seconds|m|min|mins|minute|minutes|h|hr|hrs|hour|hours)\b",
    re.IGNORECASE,
)
_UNIT_SECONDS = {
    "s": 1, "sec": 1, "secs": 1, "second": 1, "seconds": 1,
    "m": 60, "min": 60, "mins": 60, "minute": 60, "minutes": 60,
    "h": 3600, "hr": 3600, "hrs": 3600, "hour": 3600, "hours": 3600,
}

# Environment variable name bundles (process env, then --env-file fallback).
ENV_HUB_URL = ("CLAUDE_PEERS_BROKER_URL", "CLAUDE_PEERS_HUB_URL", "PEERS_VM_WAKE_HUB_URL")
ENV_TOKEN = ("CLAUDE_PEERS_BROKER_AUTH", "CLAUDE_PEERS_TOKEN", "PEERS_VM_WAKE_TOKEN")
ENV_STATE = ("PEERS_VM_WAKE_STATE",)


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
        return value  # already carries an auth scheme (Bearer, Basic, Token, ...)
    return "Bearer " + value


def _normalize_iso(value: str) -> Optional[str]:
    text = (value or "").strip()
    if not text:
        return None
    if text.endswith(("Z", "z")):
        text = text[:-1] + "+00:00"
    match = re.search(r"([+-])(\d{2})(\d{2})$", text)
    if match:
        text = text[: match.start()] + "%s%s:%s" % (match.group(1), match.group(2), match.group(3))
    return text


def parse_iso8601(value: Any) -> Optional[datetime.datetime]:
    """Parse an ISO-8601 timestamp into an aware UTC datetime (or None)."""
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


def _cooldown_reference_now(now: Optional[float]) -> float:
    return time.time() if now is None else float(now)


def parse_retry_after(value: Any, now: Optional[float] = None) -> Optional[float]:
    """Parse an HTTP ``Retry-After`` header (delta-seconds or HTTP-date)."""
    text = "" if value is None else str(value).strip()
    if not text:
        return None
    if re.fullmatch(r"\d+(?:\.\d+)?", text):
        seconds = float(text)
        if seconds <= 0:
            return None
        return _cooldown_reference_now(now) + min(seconds, MAX_COOLDOWN_SECONDS)
    try:
        parsed = email.utils.parsedate_to_datetime(text)
    except (TypeError, ValueError, OverflowError):
        return None
    if parsed is None:
        return None
    if parsed.tzinfo is None:
        parsed = parsed.replace(tzinfo=datetime.timezone.utc)
    return parsed.timestamp()


def parse_cooldown_until(text: Any, now: Optional[float] = None) -> Optional[float]:
    """Extract the earliest resumable epoch from arbitrary provider output.

    Supports absolute ISO-8601 anchors ("can wake again at ...", "available
    at ...", "cooldown until ...", "retry after ...") and relative durations
    ("retry in 15 minutes", "cooling down for 300s", "try again in 2h").
    Returns an epoch timestamp or ``None`` when the text holds no cooldown.
    """
    if not text:
        return None
    body = str(text)
    candidates: List[float] = []
    for match in COOLDOWN_ISO_RE.finditer(body):
        parsed = parse_iso8601(match.group(1))
        if parsed is not None:
            candidates.append(parsed.timestamp())
    reference = _cooldown_reference_now(now)
    for match in COOLDOWN_REL_RE.finditer(body):
        amount = int(match.group(1))
        unit = _UNIT_SECONDS.get(match.group(2).lower())
        if unit is None or amount <= 0:
            continue
        delta = min(amount * unit, MAX_COOLDOWN_SECONDS)
        candidates.append(reference + delta)
    if not candidates:
        return None
    return min(candidates)


def format_timestamp(ts: Optional[float]) -> Optional[str]:
    if ts is None:
        return None
    return datetime.datetime.fromtimestamp(float(ts), datetime.timezone.utc).strftime(
        "%Y-%m-%dT%H:%M:%SZ"
    )


def parse_timestamp(value: Any) -> Optional[float]:
    parsed = parse_iso8601(value)
    return None if parsed is None else parsed.timestamp()


def _redact(text: Any, token: str) -> str:
    value = "" if text is None else str(text)
    if token:
        value = value.replace(token, "***")
        stripped = token.strip()
        if stripped and stripped != token:
            value = value.replace(stripped, "***")
    return value


def _redact_tree(value: Any, token: str) -> Any:
    """Recursively redact a secret string inside nested state payloads."""
    if not token:
        return value
    if isinstance(value, dict):
        return {key: _redact_tree(item, token) for key, item in value.items()}
    if isinstance(value, list):
        return [_redact_tree(item, token) for item in value]
    if isinstance(value, str):
        return _redact(value, token)
    return value


def _scrub(value: Any) -> Any:
    """Recursively drop any credential-looking key before persisting/printing."""
    if isinstance(value, dict):
        cleaned: Dict[str, Any] = {}
        for key, item in value.items():
            lowered = str(key).lower()
            if "token" in lowered or "auth" in lowered or "password" in lowered:
                continue
            cleaned[key] = _scrub(item)
        return cleaned
    if isinstance(value, list):
        return [_scrub(item) for item in value]
    return value


def validate_remote_targets(user: str, uid: str, service: str) -> List[str]:
    """Return validation problems (empty when safe to interpolate).

    ``user`` and ``uid`` may be empty: single-user Linux hosts run the bridge as
    the SSH user, so ``systemctl --user`` is invoked directly without ``sudo``.
    """
    problems: List[str] = []
    if str(user or "") and not SERVICE_USER_RE.fullmatch(str(user or "")):
        problems.append("invalid service_user")
    if str(uid or "") and not SERVICE_UID_RE.fullmatch(str(uid or "")):
        problems.append("invalid service_uid")
    if not SERVICE_NAME_RE.fullmatch(service or ""):
        problems.append("invalid service_name")
    return problems


def build_remote_command(user: str, uid: str, service: str) -> str:
    """Build the remote systemd wake command; caller MUST validate first."""
    problems = validate_remote_targets(user, uid, service)
    if problems:
        raise ConfigError("; ".join(problems))
    if not str(user or ""):
        # Single-user host: run ``systemctl --user`` as the SSH user, no sudo.
        runtime = "/run/user/%s" % uid if str(uid or "") else "/run/user/$(id -u)"
        return (
            "SERVICE=%s; "
            'systemctl_user() { XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-%s}" '
            'systemctl --user "$@"; }; '
            'if systemctl_user is-active --quiet "$SERVICE"; then '
            'echo "WAKE_OK service=active restarted=0"; exit 0; fi; '
            'systemctl_user restart "$SERVICE" || exit 1; '
            'if systemctl_user is-active --quiet "$SERVICE"; then '
            'echo "WAKE_OK service=active restarted=1"; exit 0; fi; '
            'echo "WAKE_FAIL service=inactive"; exit 1'
        ) % (service, runtime)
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


def validate_windows_task_name(name: str) -> List[str]:
    """Strict allow-list validation for Windows Scheduled Task names."""
    value = str(name or "").strip()
    if not value:
        return ["missing windows_task_name"]
    if not WINDOWS_TASK_NAME_RE.fullmatch(value):
        return ["invalid windows_task_name"]
    if ".." in value:
        return ["invalid windows_task_name"]
    return []


def validate_launchd_label(label: str) -> List[str]:
    """Strict allow-list validation for macOS launchd labels."""
    value = str(label or "").strip()
    if not value:
        return ["missing service_name (launchd label)"]
    if not LAUNCHD_LABEL_RE.fullmatch(value):
        return ["invalid launchd label"]
    return []


def build_windows_task_command(task_name: str) -> str:
    """Build an injection-proof Windows Scheduled Task wake command.

    The whole PowerShell program is encoded as UTF-16LE Base64 and passed via
    ``powershell -EncodedCommand``, so ``cmd.exe`` (or whatever the Windows
    OpenSSH shell is) never parses the task name, quotes or semicolons.
    """
    problems = validate_windows_task_name(task_name)
    if problems:
        raise ConfigError("; ".join(problems))
    name = str(task_name).strip()
    script = "\r\n".join([
        "$ErrorActionPreference = 'Stop'",
        "try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch { }; "
        "try { $OutputEncoding = [System.Text.Encoding]::UTF8 } catch { }",
        "$task = Get-ScheduledTask -TaskName '%s' -ErrorAction SilentlyContinue" % name,
        "if ($null -eq $task) { Write-Output 'WAKE_FAIL service=missing'; exit 1 }",
        "$proc = Get-Process -Name 'peers' -ErrorAction SilentlyContinue",
        "if ($task.State -eq 'Running' -and $null -ne $proc) "
        "{ Write-Output 'WAKE_OK service=active restarted=0'; exit 0 }",
        "Start-ScheduledTask -TaskName '%s' -ErrorAction SilentlyContinue" % name,
        "Start-Sleep -Seconds 2",
        "$task = Get-ScheduledTask -TaskName '%s' -ErrorAction SilentlyContinue" % name,
        "$proc = Get-Process -Name 'peers' -ErrorAction SilentlyContinue",
        "if ($null -ne $task -and $task.State -eq 'Running' -and $null -ne $proc) "
        "{ Write-Output 'WAKE_OK service=active restarted=1'; exit 0 }",
        "Write-Output 'WAKE_FAIL service=inactive'",
        "exit 1",
    ])
    encoded = base64.b64encode(script.encode("utf-16-le")).decode("ascii")
    return "powershell -NoProfile -NonInteractive -EncodedCommand %s" % encoded


def build_launchd_command(label: str, uid: str = "") -> str:
    """Build the macOS launchd kickstart command; label/uid MUST validate."""
    problems = validate_launchd_label(label)
    uid_value = str(uid or "").strip()
    if uid_value and not SERVICE_UID_RE.fullmatch(uid_value):
        problems.append("invalid service_uid")
    if problems:
        raise ConfigError("; ".join(problems))
    target_uid = uid_value or "$(id -u)"
    return (
        'LABEL=%s; TARGET="gui/%s/$LABEL"; '
        'if launchctl print "$TARGET" 2>/dev/null | grep -q "state = running"; then '
        'echo "WAKE_OK service=active restarted=0"; exit 0; fi; '
        'launchctl kickstart -k "$TARGET" || exit 1; '
        'sleep 2; '
        'if launchctl print "$TARGET" 2>/dev/null | grep -q "state = running"; then '
        'echo "WAKE_OK service=active restarted=1"; exit 0; fi; '
        'echo "WAKE_FAIL service=inactive"; exit 1'
    ) % (str(label).strip(), target_uid)


def build_probe_command() -> str:
    """Minimal wake probe for any SSH-accessible VM (no systemd knowledge)."""
    return "printf 'WAKE_OK service=none restarted=0\\n'"


def validate_ssh_host(host: str) -> List[str]:
    value = str(host or "").strip()
    if not value:
        return ["missing ssh_host"]
    if value.startswith("-"):
        return ["invalid ssh_host"]
    if any(ch.isspace() for ch in value):
        return ["invalid ssh_host"]
    return []


def validate_wake_url(url: str, allow_insecure_http: bool = False) -> List[str]:
    value = str(url or "").strip()
    if not value:
        return ["missing wake_url"]
    parsed = urllib.parse.urlsplit(value)
    scheme = (parsed.scheme or "").lower()
    if scheme == "https" and parsed.netloc:
        return []
    if scheme == "http" and parsed.netloc and allow_insecure_http:
        return []
    return ["wake_url must be https://"]


# --------------------------------------------------------------------------- #
# configuration
# --------------------------------------------------------------------------- #
def _as_int(value: Any, default: int, minimum: int = 0) -> int:
    if value is None or value == "":
        return default
    try:
        parsed = int(value)
    except (TypeError, ValueError):
        raise ConfigError("expected integer, got %r" % (value,))
    if parsed < minimum:
        raise ConfigError("value %r below minimum %d" % (value, minimum))
    return parsed


def _as_bool(value: Any, default: bool) -> bool:
    if value is None:
        return default
    if isinstance(value, bool):
        return value
    return str(value).strip().lower() in ("1", "true", "yes", "on")


DEFAULT_TARGET_VALUES: Dict[str, Any] = {
    "provider": "generic",
    "enabled": True,
    "wake_method": "ssh",
    "wake_buffer_seconds": DEFAULT_WAKE_BUFFER,
    "post_wake_grace_seconds": DEFAULT_POST_WAKE_GRACE,
    "ssh_timeout_seconds": DEFAULT_SSH_TIMEOUT,
    "http_timeout_seconds": DEFAULT_HTTP_TIMEOUT,
    "wake_http_method": "GET",
}


@dataclass
class Target:
    name: str
    provider: str = "generic"
    enabled: bool = True
    peer_id: str = ""
    peer_alias: str = ""
    wake_method: str = "ssh"
    ssh_host: str = ""
    service_user: str = ""
    service_uid: str = ""
    service_name: str = ""
    service_manager: str = ""
    windows_task_name: str = ""
    wake_url: str = ""
    wake_http_method: str = "GET"
    wake_buffer_seconds: int = DEFAULT_WAKE_BUFFER
    post_wake_grace_seconds: int = DEFAULT_POST_WAKE_GRACE
    ssh_timeout_seconds: int = DEFAULT_SSH_TIMEOUT
    http_timeout_seconds: int = DEFAULT_HTTP_TIMEOUT

    def effective_service_manager(self) -> str:
        """Auto mode: ``systemd`` when a unit is set, otherwise ``none``."""
        raw = str(self.service_manager or "").strip().lower()
        if raw:
            return raw
        return "systemd" if str(self.service_name or "").strip() else "none"

    def resolved_windows_task_name(self) -> str:
        """``windows_task_name`` is an alias for ``service_name``."""
        return str(self.windows_task_name or self.service_name or "").strip()

    def validate(self, allow_insecure_http: bool = False) -> List[str]:
        method = (self.wake_method or "").strip().lower()
        if method not in ("ssh", "http"):
            return ["invalid wake_method"]
        manager = str(self.service_manager or "").strip().lower()
        if manager and manager not in SERVICE_MANAGER_CHOICES:
            return ["invalid service_manager"]
        if method == "ssh":
            problems = validate_ssh_host(self.ssh_host)
            if problems:
                return problems
            manager = self.effective_service_manager()
            if manager == "systemd":
                if not str(self.service_name or "").strip():
                    if str(self.service_user or "").strip() or str(self.service_uid or "").strip():
                        problems.append("missing service_name")
                else:
                    problems.extend(
                        validate_remote_targets(
                            self.service_user, self.service_uid, self.service_name
                        )
                    )
            elif manager == "windows_task":
                problems.extend(validate_windows_task_name(self.resolved_windows_task_name()))
            elif manager == "launchd":
                problems.extend(validate_launchd_label(self.service_name))
                uid_value = str(self.service_uid or "").strip()
                if uid_value and not SERVICE_UID_RE.fullmatch(uid_value):
                    problems.append("invalid service_uid")
            return problems
        return validate_wake_url(self.wake_url, allow_insecure_http)

    def summary(self) -> Dict[str, Any]:
        return {
            "name": self.name,
            "provider": self.provider,
            "enabled": self.enabled,
            "peer_id": self.peer_id,
            "peer_alias": self.peer_alias,
            "wake_method": self.wake_method,
            "ssh_host": self.ssh_host,
            "service_manager": self.effective_service_manager(),
            "service_name": self.service_name,
            "windows_task_name": self.windows_task_name,
            "wake_url": self.wake_url,
        }


def _merge_defaults(defaults: Dict[str, Any], data: Dict[str, Any], index: int) -> Target:
    values: Dict[str, Any] = dict(DEFAULT_TARGET_VALUES)
    for key in DEFAULT_TARGET_VALUES:
        if key in defaults:
            values[key] = defaults[key]
    values.update({k: v for k, v in data.items() if k != "name"})
    name = str(data.get("name") or "").strip()
    if not name:
        name = str(values.get("peer_alias") or values.get("peer_id") or "target-%d" % (index + 1))
    return Target(
        name=name,
        provider=str(values.get("provider") or "generic"),
        enabled=_as_bool(values.get("enabled"), True),
        peer_id=str(values.get("peer_id") or "").strip(),
        peer_alias=str(values.get("peer_alias") or "").strip(),
        wake_method=str(values.get("wake_method") or "ssh").strip().lower(),
        ssh_host=str(values.get("ssh_host") or "").strip(),
        service_user=str(values.get("service_user") or "").strip(),
        service_uid=str(values.get("service_uid") or "").strip(),
        service_name=str(values.get("service_name") or "").strip(),
        service_manager=str(values.get("service_manager") or "").strip().lower(),
        windows_task_name=str(values.get("windows_task_name") or "").strip(),
        wake_url=str(values.get("wake_url") or "").strip(),
        wake_http_method=str(values.get("wake_http_method") or "GET").strip().upper(),
        wake_buffer_seconds=_as_int(values.get("wake_buffer_seconds"), DEFAULT_WAKE_BUFFER),
        post_wake_grace_seconds=_as_int(
            values.get("post_wake_grace_seconds"), DEFAULT_POST_WAKE_GRACE
        ),
        ssh_timeout_seconds=_as_int(values.get("ssh_timeout_seconds"), DEFAULT_SSH_TIMEOUT, 1),
        http_timeout_seconds=_as_int(values.get("http_timeout_seconds"), DEFAULT_HTTP_TIMEOUT, 1),
    )


def load_targets_from_file(path: pathlib.Path) -> Tuple[Dict[str, Any], List[Target]]:
    """Parse the multi-target JSON config into defaults + validated Targets."""
    try:
        raw = path.read_text(encoding="utf-8")
    except OSError as exc:
        raise ConfigError("cannot read config %s: %s" % (path, _truncate(exc, 120)))
    try:
        payload = json.loads(raw)
    except ValueError:
        raise ConfigError("config %s is not valid JSON" % path)
    if not isinstance(payload, dict):
        raise ConfigError("config %s must be a JSON object" % path)
    defaults = payload.get("defaults") or {}
    if not isinstance(defaults, dict):
        raise ConfigError("config 'defaults' must be an object")
    raw_targets = payload.get("targets")
    if raw_targets is None:
        raw_targets = []
    if not isinstance(raw_targets, list):
        raise ConfigError("config 'targets' must be a list")
    targets: List[Target] = []
    seen = set()
    for index, item in enumerate(raw_targets):
        if not isinstance(item, dict):
            raise ConfigError("config target #%d must be an object" % (index + 1))
        target = _merge_defaults(defaults, item, index)
        if target.name in seen:
            raise ConfigError("duplicate target name %r" % target.name)
        seen.add(target.name)
        targets.append(target)
    return defaults, targets


@dataclass
class Config:
    hub_url: str = ""
    token: str = ""
    state_file: str = DEFAULT_STATE_FILE
    config_file: str = ""
    interval: int = DEFAULT_INTERVAL
    hub_timeout: float = DEFAULT_HUB_TIMEOUT
    targets: List[Target] = field(default_factory=list)
    allow_insecure_http: bool = False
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
            line = line[len("export "):].strip()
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
        prog="vm_wake_watchdog.py",
        description=(
            "Provider-agnostic multi-VM cooldown & sleep wake watchdog. One "
            "shared hub query per tick, per-target cooldown/backoff state and "
            "injection-safe SSH or HTTP wake methods."
        ),
        epilog=(
            "Environment: CLAUDE_PEERS_BROKER_URL / CLAUDE_PEERS_HUB_URL, "
            "CLAUDE_PEERS_BROKER_AUTH / CLAUDE_PEERS_TOKEN, PEERS_VM_WAKE_TOKEN. "
            "Tokens are never printed or persisted."
        ),
    )
    parser.add_argument("--config", default=None, help="multi-target JSON config (default %s)" % DEFAULT_CONFIG_FILE)
    parser.add_argument("--init-config", default=None, metavar="PATH", help="write a starter config and exit")
    parser.add_argument("--force", action="store_true", help="overwrite an existing --init-config file")
    parser.add_argument("--env-file", default=None, help="KEY=VALUE env file (CLI > env > env-file > defaults)")
    parser.add_argument("--hub-url", default=None, help="peers-bridge hub base URL")
    parser.add_argument("--token", default=None, help="hub auth token (never logged)")
    parser.add_argument("--state-file", default=None, help="state file path (default %s)" % DEFAULT_STATE_FILE)
    parser.add_argument("--hub-timeout", type=float, default=None, help="hub HTTP timeout seconds (default %d)" % DEFAULT_HUB_TIMEOUT)
    parser.add_argument("--interval", type=int, default=None, help="daemon interval seconds (default %d)" % DEFAULT_INTERVAL)
    # single-target convenience flags (used when --config is omitted)
    parser.add_argument("--name", default=None, help="single target name (convenience mode)")
    parser.add_argument("--wake-method", default=None, choices=("ssh", "http"), help="single target wake method")
    parser.add_argument("--ssh-host", default=None, help="single target SSH host/alias")
    parser.add_argument("--wake-url", default=None, help="single target https:// wake URL")
    parser.add_argument("--peer-id", default=None, help="single target hub peer id")
    parser.add_argument("--peer-alias", default=None, help="single target hub peer alias")
    parser.add_argument("--service-user", default=None, help="remote service user (empty = current SSH user, no sudo)")
    parser.add_argument("--service-uid", default=None, help="remote service uid")
    parser.add_argument("--service-name", default=None, help="remote systemd unit / launchd label / task name (omit for generic SSH probe)")
    parser.add_argument(
        "--service-manager", default=None, choices=SERVICE_MANAGER_CHOICES,
        help="how to recover the service: systemd | windows_task | launchd | none "
             "(default: systemd when --service-name is set, else none)",
    )
    parser.add_argument("--windows-task-name", default=None, help="Windows Scheduled Task name (alias for --service-name)")
    parser.add_argument("--wake-buffer", type=int, default=None, help="seconds added after cooldown expiry (default %d)" % DEFAULT_WAKE_BUFFER)
    parser.add_argument("--post-wake-grace", type=int, default=None, help="seconds to wait after a wake (default %d)" % DEFAULT_POST_WAKE_GRACE)
    parser.add_argument("--ssh-timeout", type=int, default=None, help="SSH connect timeout seconds (default %d)" % DEFAULT_SSH_TIMEOUT)
    parser.add_argument("--http-timeout", type=int, default=None, help="HTTP wake timeout seconds (default %d)" % DEFAULT_HTTP_TIMEOUT)
    mode = parser.add_mutually_exclusive_group()
    mode.add_argument("--once", action="store_true", help="run a single tick (default)")
    mode.add_argument("--daemon", action="store_true", help="loop forever")
    parser.add_argument("--status", action="store_true", help="print config + saved state as JSON and exit")
    parser.add_argument("--dry-run", action="store_true", help="no wake probes and no state writes")
    parser.add_argument("--json", dest="json_output", action="store_true", help="single-line JSON output")
    parser.add_argument("--skip-hub-check", action="store_true", help="skip the hub query (manual recovery)")
    parser.add_argument("--allow-insecure-http", action="store_true", help="allow http:// wake URLs (local tests only)")
    parser.add_argument("--strict-exit", action="store_true", help="exit 1 on wake errors")
    return parser


def _single_target_from_args(args: argparse.Namespace) -> List[Target]:
    keys = (
        "name", "wake_method", "ssh_host", "wake_url", "peer_id", "peer_alias",
        "service_user", "service_uid", "service_name", "service_manager",
        "windows_task_name", "wake_buffer",
        "post_wake_grace", "ssh_timeout", "http_timeout",
    )
    if not any(getattr(args, key, None) not in (None, "") for key in keys):
        return []
    values: Dict[str, Any] = {
        "name": args.name or args.peer_alias or args.peer_id or args.ssh_host or args.wake_url or "default",
        "wake_method": args.wake_method or ("http" if args.wake_url and not args.ssh_host else "ssh"),
    }
    mapping = {
        "ssh_host": "ssh_host",
        "wake_url": "wake_url",
        "peer_id": "peer_id",
        "peer_alias": "peer_alias",
        "service_user": "service_user",
        "service_uid": "service_uid",
        "service_name": "service_name",
        "service_manager": "service_manager",
        "windows_task_name": "windows_task_name",
    }
    for key, field_name in mapping.items():
        value = getattr(args, key, None)
        if value not in (None, ""):
            values[field_name] = value
    if args.wake_buffer is not None:
        values["wake_buffer_seconds"] = args.wake_buffer
    if args.post_wake_grace is not None:
        values["post_wake_grace_seconds"] = args.post_wake_grace
    if args.ssh_timeout is not None:
        values["ssh_timeout_seconds"] = args.ssh_timeout
    if args.http_timeout is not None:
        values["http_timeout_seconds"] = args.http_timeout
    return [_merge_defaults({}, values, 0)]


def build_config(args: argparse.Namespace) -> Config:
    file_values: Dict[str, str] = {}
    if args.env_file:
        file_values = parse_env_file(args.env_file)
    cfg = Config()
    cfg.env_file = args.env_file
    cfg.hub_url = str(_resolve(args.hub_url, ENV_HUB_URL, file_values, "") or "").strip()
    cfg.token = str(_resolve(args.token, ENV_TOKEN, file_values, "") or "").strip()
    cfg.state_file = str(_resolve(args.state_file, ENV_STATE, file_values, DEFAULT_STATE_FILE))
    cfg.interval = _as_int(_resolve(args.interval, (), file_values, DEFAULT_INTERVAL), DEFAULT_INTERVAL, 1)
    cfg.hub_timeout = float(_resolve(args.hub_timeout, (), file_values, DEFAULT_HUB_TIMEOUT))
    cfg.allow_insecure_http = bool(args.allow_insecure_http)
    cfg.skip_hub_check = bool(args.skip_hub_check)
    cfg.dry_run = bool(args.dry_run)
    cfg.json_output = bool(args.json_output)
    cfg.strict_exit = bool(args.strict_exit)
    cfg.once = bool(args.once)
    cfg.daemon = bool(args.daemon)
    cfg.status = bool(args.status)
    if not cfg.daemon:
        cfg.once = True

    config_path = args.config
    if config_path:
        path = pathlib.Path(os.path.expanduser(config_path)).resolve()
        cfg.config_file = str(path)
        _defaults, cfg.targets = load_targets_from_file(path)
    else:
        convenience = _single_target_from_args(args)
        if convenience:
            cfg.targets = convenience
        else:
            default_path = pathlib.Path(os.path.expanduser(DEFAULT_CONFIG_FILE))
            if default_path.exists():
                cfg.config_file = str(default_path.resolve())
                _defaults, cfg.targets = load_targets_from_file(default_path)
    return cfg


STARTER_CONFIG: Dict[str, Any] = {
    "defaults": {
        "wake_buffer_seconds": 20,
        "post_wake_grace_seconds": 45,
        "ssh_timeout_seconds": 12,
        "http_timeout_seconds": 15,
    },
    "targets": [
        {
            "name": "my-linux-box",
            "provider": "generic",
            "enabled": False,
            "peer_id": "",
            "peer_alias": "My-Linux-Box",
            "wake_method": "ssh",
            "ssh_host": "my-linux-box",
            "service_manager": "systemd",
            "service_user": "peers",
            "service_uid": 1000,
            "service_name": "peers-bridge.service",
        },
        {
            "name": "my-windows-pc",
            "provider": "generic",
            "enabled": False,
            "peer_id": "",
            "peer_alias": "My-Windows-PC",
            "wake_method": "ssh",
            "ssh_host": "my-windows-pc",
            "service_manager": "windows_task",
            "windows_task_name": "OpenBotPeersBridge",
        },
        {
            "name": "my-mac-mini",
            "provider": "generic",
            "enabled": False,
            "peer_id": "",
            "peer_alias": "My-Mac-Mini",
            "wake_method": "ssh",
            "ssh_host": "my-mac-mini",
            "service_manager": "launchd",
            "service_name": "com.example.openbot-peers-bridge",
        },
        {
            "name": "http-webhook",
            "provider": "http",
            "enabled": False,
            "peer_id": "",
            "peer_alias": "Http-Webhook",
            "wake_method": "http",
            "wake_url": "https://hub.example.com/api/wake",
            "wake_http_method": "POST",
        },
    ],
}


def init_config(path: str, force: bool = False) -> int:
    target = pathlib.Path(os.path.expanduser(path)).resolve()
    if target.exists() and not force:
        print("error: %s already exists (use --force to overwrite)" % target, file=sys.stderr)
        return 2
    target.parent.mkdir(parents=True, exist_ok=True)
    payload = json.dumps(STARTER_CONFIG, ensure_ascii=False, indent=2) + "\n"
    tmp_path = target.with_name("%s.tmp.%d" % (target.name, os.getpid()))
    fd = os.open(str(tmp_path), os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            handle.write(payload)
            handle.flush()
            os.fsync(handle.fileno())
        os.replace(str(tmp_path), str(target))
    finally:
        if os.path.exists(str(tmp_path)):
            try:
                os.unlink(str(tmp_path))
            except OSError:
                pass
    os.chmod(str(target), 0o600)
    print(str(target))
    return 0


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
    if not isinstance(parsed, dict):
        return {}
    targets = parsed.get("targets")
    if targets is not None and not isinstance(targets, dict):
        parsed["targets"] = {}
    return parsed


def save_state(path: pathlib.Path, state: Dict[str, Any]) -> None:
    """Atomically persist ``state`` with mode 0600 (credentials scrubbed)."""
    state = _scrub(state)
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
# hub query (exactly one per tick, shared by all targets)
# --------------------------------------------------------------------------- #
def _hub_headers(cfg: Config, include_content_type: bool) -> Dict[str, str]:
    headers = {"Accept": "application/json", "User-Agent": USER_AGENT}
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
    request = urllib.request.Request(base + "/list-peers", data=b"{}", headers=headers, method="POST")
    try:
        opener_func = opener or urllib.request.urlopen
        with opener_func(request, timeout=request_timeout) as response:
            return _extract_peers(_read_json_body(response.read()))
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

    # Fallback carries the SAME Authorization + User-Agent headers.
    fallback_headers = _hub_headers(cfg, include_content_type=False)
    return _extract_peers(
        _request(base + "/api/snapshot", "GET", fallback_headers, None, request_timeout)
    )


def find_peer(peers: Sequence[Dict[str, Any]], target: Target) -> Optional[Dict[str, Any]]:
    peer_id = (target.peer_id or "").strip()
    if peer_id:
        for peer in peers:
            for key in ("id", "peer_id", "peerId"):
                if str(peer.get(key) or "") == peer_id:
                    return peer
    alias = (target.peer_alias or "").strip().lower()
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
# wake transports
# --------------------------------------------------------------------------- #
def default_ssh_runner(host: str, remote_command: str, timeout: int) -> Dict[str, Any]:
    """Run ``ssh`` with the host strictly as an argv element (no shell)."""
    problems = validate_ssh_host(host)
    if problems:
        return {"returncode": None, "stdout": "", "stderr": "", "error": problems[0]}
    argv = [
        "ssh",
        "-o", "BatchMode=yes",
        "-o", "ConnectTimeout=%d" % int(timeout),
        "-o", "ServerAliveInterval=10",
        host,
        remote_command,
    ]
    try:
        completed = subprocess.run(
            argv, capture_output=True, text=True,
            encoding="utf-8", errors="replace",
            timeout=int(timeout) + SSH_TIMEOUT_SLACK, check=False,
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


def default_http_runner(
    url: str, method: str, timeout: float, allow_insecure_http: bool = False
) -> Dict[str, Any]:
    """Bounded GET/POST wake request (no shell, no redirect downgrade)."""
    problems = validate_wake_url(url, allow_insecure_http)
    if problems:
        return {"status": None, "headers": {}, "body": "", "error": problems[0]}
    headers = {"Accept": "application/json", "User-Agent": USER_AGENT}
    data = None
    if method.upper() == "POST":
        data = b"{}"
        headers["Content-Type"] = "application/json"
    request = urllib.request.Request(url, data=data, headers=headers, method=method.upper())
    try:
        with urllib.request.urlopen(request, timeout=float(timeout)) as response:  # noqa: S310 (operator URL)
            body = response.read(4096).decode("utf-8", "replace")
            return {
                "status": int(getattr(response, "status", 0) or 0),
                "headers": {k.lower(): v for k, v in response.headers.items()},
                "body": body,
                "error": None,
            }
    except urllib.error.HTTPError as exc:
        body = b""
        try:
            body = exc.read(4096)
        except Exception:  # pragma: no cover - defensive
            pass
        finally:
            exc.close()
        return {
            "status": int(getattr(exc, "code", 0) or 0),
            "headers": {k.lower(): v for k, v in (exc.headers or {}).items()},
            "body": body.decode("utf-8", "replace"),
            "error": None,
        }
    except urllib.error.URLError as exc:
        return {"status": None, "headers": {}, "body": "", "error": _truncate(getattr(exc, "reason", exc), 200)}
    except (TimeoutError, OSError, ValueError) as exc:
        return {"status": None, "headers": {}, "body": "", "error": _truncate(exc, 200)}


# --------------------------------------------------------------------------- #
# watchdog
# --------------------------------------------------------------------------- #
@dataclass
class TargetResult:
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
            if value is not None:
                payload[key] = value
        return payload


@dataclass
class TickResult:
    action: str
    targets: Dict[str, TargetResult] = field(default_factory=dict)
    hub_error: Optional[str] = None
    exit_code: int = 0

    def to_dict(self) -> Dict[str, Any]:
        return {
            "action": self.action,
            "targets": {name: result.to_dict() for name, result in self.targets.items()},
            "hub_error": self.hub_error,
        }


class Watchdog:
    def __init__(
        self,
        cfg: Config,
        clock: Callable[[], float] = time.time,
        ssh_runner: Optional[Callable[[str, str, int], Dict[str, Any]]] = None,
        http_runner: Optional[Callable[[str, str, float], Dict[str, Any]]] = None,
        hub_fetcher: Optional[Callable[[], List[Dict[str, Any]]]] = None,
    ) -> None:
        self.cfg = cfg
        self.clock = clock
        self.ssh_runner = ssh_runner or default_ssh_runner
        self.http_runner = http_runner or (
            lambda url, method, timeout: default_http_runner(
                url, method, timeout, allow_insecure_http=cfg.allow_insecure_http
            )
        )
        self.hub_calls = 0
        self.hub_fetcher = hub_fetcher or self._fetch_from_hub
        self.state_path = cfg.state_path

    def _fetch_from_hub(self) -> List[Dict[str, Any]]:
        self.hub_calls += 1
        return fetch_peers(self.cfg)

    def get_state(self) -> Dict[str, Any]:
        return load_state(self.state_path)

    def _persist(self, state: Dict[str, Any]) -> None:
        if self.cfg.dry_run:
            return
        save_state(self.state_path, state)

    # -- per-target evaluation --------------------------------------------
    def _evaluate(
        self,
        target: Target,
        tstate: Dict[str, Any],
        peers: Optional[List[Dict[str, Any]]],
        now: float,
        hub_error: Optional[str],
    ) -> TargetResult:
        stamp = format_timestamp(now)
        if not target.enabled:
            tstate.update({"state": "disabled", "updated_at": stamp})
            return TargetResult(action="disabled", state="disabled", detail="target disabled")

        # 1. Online peers never get probed: clear cooldown/backoff immediately.
        if peers is not None:
            peer = find_peer(peers, target)
            if peer is not None and peer_is_online(peer):
                tstate.update({
                    "state": "online",
                    "peer_found": True,
                    "peer_status": str(peer.get("status") or "online"),
                    "last_online_at": stamp,
                    "consecutive_errors": 0,
                    "updated_at": stamp,
                })
                tstate.pop("cooldown_until", None)
                tstate.pop("next_retry_at", None)
                tstate.pop("last_error", None)
                return TargetResult(
                    action="already_online",
                    state="online",
                    detail="peer online; no wake probe",
                    extra={"peer_id": target.peer_id or None, "probes": 0},
                )
            tstate["peer_found"] = peer is not None
            if peer is not None:
                tstate["peer_status"] = str(peer.get("status") or "unknown")

        # 2. Zero-bypass cooldown window.
        cooldown_until = parse_timestamp(tstate.get("cooldown_until"))
        if cooldown_until is not None and now < cooldown_until:
            tstate.update({"state": "cooldown", "updated_at": stamp})
            return TargetResult(
                action="cooldown_wait",
                state="cooldown",
                detail="cooldown active; no wake probe",
                extra={
                    "probes": 0,
                    "remaining_seconds": int(math.ceil(cooldown_until - now)),
                    "cooldown_until": format_timestamp(cooldown_until),
                    "hub_error": hub_error,
                },
            )

        # 3. Backoff / post-wake grace window.
        next_retry_at = parse_timestamp(tstate.get("next_retry_at"))
        if next_retry_at is not None and now < next_retry_at:
            tstate["updated_at"] = stamp
            return TargetResult(
                action="backoff_wait",
                state=str(tstate.get("state") or "backoff"),
                detail="backoff/grace active; no wake probe",
                extra={
                    "probes": 0,
                    "remaining_seconds": int(math.ceil(next_retry_at - now)),
                    "next_retry_at": format_timestamp(next_retry_at),
                    "hub_error": hub_error,
                },
            )

        # 4. Static safety validation BEFORE any probe.
        problems = target.validate(self.cfg.allow_insecure_http)
        if problems:
            tstate.update({
                "state": "error",
                "last_error": "; ".join(problems),
                "updated_at": stamp,
            })
            return TargetResult(
                action="invalid_config",
                state="error",
                detail="; ".join(problems),
                extra={"probes": 0, "hub_error": hub_error},
                exit_code=2,
            )

        if self.cfg.dry_run:
            return TargetResult(
                action="dry_run",
                state=str(tstate.get("state") or "unknown"),
                detail="dry-run: no wake probe, no state write",
                extra={
                    "probes": 0,
                    "wake_method": target.wake_method,
                    "ssh_host": target.ssh_host or None,
                    "service_manager": target.effective_service_manager(),
                    "wake_url": target.wake_url or None,
                    "hub_error": hub_error,
                },
            )

        if target.wake_method == "http":
            return self._wake_http(target, tstate, now, hub_error)
        return self._wake_ssh(target, tstate, now, hub_error)

    def _apply_cooldown(
        self, target: Target, tstate: Dict[str, Any], now: float, expires: float,
        detail: str, hub_error: Optional[str],
    ) -> TargetResult:
        cooldown_until = min(float(expires) + float(target.wake_buffer_seconds), now + MAX_COOLDOWN_SECONDS)
        tstate.update({
            "state": "cooldown",
            "cooldown_until": format_timestamp(cooldown_until),
            "consecutive_errors": 0,
            "updated_at": format_timestamp(now),
        })
        tstate.pop("next_retry_at", None)
        tstate.pop("last_error", None)
        return TargetResult(
            action="cooldown_detected",
            state="cooldown",
            detail=detail,
            extra={
                "cooldown_until": format_timestamp(cooldown_until),
                "cooldown_seconds": int(math.ceil(cooldown_until - now)),
                "wake_buffer_seconds": target.wake_buffer_seconds,
                "hub_error": hub_error,
            },
        )

    def _apply_backoff(
        self, target: Target, tstate: Dict[str, Any], now: float, detail: str,
        hub_error: Optional[str], action: str = "wake_error",
    ) -> TargetResult:
        errors = int(tstate.get("consecutive_errors") or 0) + 1
        backoff = min(MAX_BACKOFF_SECONDS, BASE_BACKOFF_SECONDS * (2 ** (errors - 1)))
        next_retry = now + backoff
        tstate.update({
            "state": "error",
            "consecutive_errors": errors,
            "next_retry_at": format_timestamp(next_retry),
            "last_error": _truncate(detail),
            "updated_at": format_timestamp(now),
        })
        return TargetResult(
            action=action,
            state="error",
            detail=_truncate(detail),
            extra={
                "consecutive_errors": errors,
                "backoff_seconds": backoff,
                "next_retry_at": format_timestamp(next_retry),
                "wake_method": target.wake_method,
                "hub_error": hub_error,
            },
            exit_code=1 if self.cfg.strict_exit else 0,
        )

    def _mark_woken(
        self, target: Target, tstate: Dict[str, Any], now: float,
        hub_error: Optional[str], extra: Optional[Dict[str, Any]] = None,
    ) -> TargetResult:
        grace_until = now + float(target.post_wake_grace_seconds)
        tstate.update({
            "state": "woken",
            "last_wake_at": format_timestamp(now),
            "next_retry_at": format_timestamp(grace_until),
            "consecutive_errors": 0,
            "updated_at": format_timestamp(now),
        })
        tstate.pop("cooldown_until", None)
        tstate.pop("last_error", None)
        payload: Dict[str, Any] = {
            "wake_method": target.wake_method,
            "post_wake_grace_until": format_timestamp(grace_until),
            "hub_error": hub_error,
        }
        payload.update(extra or {})
        return TargetResult(action="woken", state="woken", detail="target awake", extra=payload)

    def _wake_ssh(
        self, target: Target, tstate: Dict[str, Any], now: float, hub_error: Optional[str]
    ) -> TargetResult:
        manager = target.effective_service_manager()
        if manager == "systemd" and target.service_name:
            remote_command = build_remote_command(
                target.service_user, target.service_uid, target.service_name
            )
        elif manager == "windows_task":
            remote_command = build_windows_task_command(target.resolved_windows_task_name())
        elif manager == "launchd" and target.service_name:
            remote_command = build_launchd_command(target.service_name, target.service_uid)
        else:
            remote_command = build_probe_command()
        outcome = self.ssh_runner(target.ssh_host, remote_command, target.ssh_timeout_seconds)
        stdout = str(outcome.get("stdout") or "")
        stderr = str(outcome.get("stderr") or "")
        error = outcome.get("error")
        combined = "\n".join(part for part in (stdout, stderr, error or "") if part)
        returncode = outcome.get("returncode")

        expires = parse_cooldown_until(combined, now)
        if expires is not None and expires > now:
            return self._apply_cooldown(
                target, tstate, now, expires, "provider cooldown detected over SSH", hub_error
            )

        wake_ok = WAKE_OK_RE.search(combined)
        if returncode == 0 and wake_ok:
            extra = {
                "ssh_host": target.ssh_host,
                "service_manager": manager,
                "service_name": target.service_name or None,
                "restarted": wake_ok.group(1) == "1",
            }
            if manager == "windows_task":
                extra["windows_task_name"] = (
                    target.resolved_windows_task_name() or None
                )
            return self._mark_woken(
                target, tstate, now, hub_error,
                extra=extra,
            )

        detail = error or stderr or stdout or ("ssh exit %s" % returncode)
        result = self._apply_backoff(target, tstate, now, detail, hub_error, action="ssh_error")
        result.extra["ssh_host"] = target.ssh_host
        return result

    def _wake_http(
        self, target: Target, tstate: Dict[str, Any], now: float, hub_error: Optional[str]
    ) -> TargetResult:
        outcome = self.http_runner(target.wake_url, target.wake_http_method, target.http_timeout_seconds)
        status = outcome.get("status")
        headers = {str(k).lower(): v for k, v in (outcome.get("headers") or {}).items()}
        body = str(outcome.get("body") or "")
        error = outcome.get("error")

        if error and status is None:
            return self._apply_backoff(
                target, tstate, now, error, hub_error, action="http_error"
            )

        try:
            status_code = int(status or 0)
        except (TypeError, ValueError):
            status_code = 0

        if 200 <= status_code < 300:
            return self._mark_woken(
                target, tstate, now, hub_error,
                extra={"wake_url": target.wake_url, "http_status": status_code},
            )

        if status_code in (429, 503) or status_code == 0:
            retry_after = parse_retry_after(headers.get("retry-after"), now)
            body_expires = parse_cooldown_until(body, now)
            candidates = [ts for ts in (retry_after, body_expires) if ts is not None and ts > now]
            if candidates:
                return self._apply_cooldown(
                    target, tstate, now, min(candidates),
                    "provider cooldown detected over HTTP", hub_error,
                )

        detail = error or "http status %s" % (status_code or "unknown")
        return self._apply_backoff(
            target, tstate, now, detail, hub_error, action="http_error"
        )

    # -- tick --------------------------------------------------------------
    def tick(self) -> TickResult:
        cfg = self.cfg
        now = float(self.clock())
        state = self.get_state()
        targets_state = state.get("targets")
        if not isinstance(targets_state, dict):
            targets_state = {}
        state["targets"] = targets_state

        hub_error: Optional[str] = None
        peers: Optional[List[Dict[str, Any]]] = None
        if cfg.targets and not cfg.skip_hub_check:
            try:
                peers = self.hub_fetcher()
            except HubError as exc:
                hub_error = _truncate(_redact(str(exc), cfg.token), 200)
                state["last_hub_error"] = hub_error
                state["last_hub_checked_at"] = format_timestamp(now)
            else:
                state.pop("last_hub_error", None)
                state["last_hub_checked_at"] = format_timestamp(now)
        elif cfg.skip_hub_check:
            state["last_hub_checked_at"] = format_timestamp(now)

        results: Dict[str, TargetResult] = {}
        for target in cfg.targets:
            tstate = targets_state.get(target.name)
            if not isinstance(tstate, dict):
                tstate = {}
            targets_state[target.name] = tstate
            try:
                results[target.name] = self._evaluate(target, tstate, peers, now, hub_error)
            except ConfigError as exc:
                results[target.name] = TargetResult(
                    action="invalid_config", state="error", detail=_truncate(exc, 200), exit_code=2
                )
            except Exception as exc:  # pragma: no cover - defensive
                results[target.name] = TargetResult(
                    action="internal_error", state="error", detail=_truncate(exc, 200), exit_code=2
                )

        if cfg.token:
            for result in results.values():
                result.detail = _redact(result.detail, cfg.token)
                for key, value in list(result.extra.items()):
                    if isinstance(value, str):
                        result.extra[key] = _redact(value, cfg.token)
            targets_state = _redact_tree(targets_state, cfg.token)
            state["targets"] = targets_state
            if isinstance(state.get("last_hub_error"), str):
                state["last_hub_error"] = _redact(state["last_hub_error"], cfg.token)

        state["updated_at"] = format_timestamp(now)
        state["version"] = 1
        self._persist(state)

        if not cfg.targets:
            return TickResult(action="no_targets", targets={}, hub_error=hub_error)
        priority = (
            "internal_error", "invalid_config", "ssh_error", "http_error", "woken",
            "cooldown_detected", "dry_run", "cooldown_wait", "backoff_wait",
            "already_online", "disabled",
        )
        actions = {name: result.action for name, result in results.items()}
        aggregate = min(actions.values(), key=lambda a: priority.index(a) if a in priority else 99)
        exit_code = 0
        for result in results.values():
            exit_code = max(exit_code, result.exit_code)
        return TickResult(action=aggregate, targets=results, hub_error=hub_error, exit_code=exit_code)


# --------------------------------------------------------------------------- #
# output / CLI
# --------------------------------------------------------------------------- #
def format_human(result: TickResult) -> str:
    bits = ["action=%s" % result.action]
    if not result.targets:
        bits.append("no targets configured")
    if result.hub_error:
        bits.append("hub_error=%s" % result.hub_error)
    print(" ".join(bits))
    for name in sorted(result.targets):
        target = result.targets[name]
        line = ["  ", name, "action=%s" % target.action]
        if target.state:
            line.append("state=%s" % target.state)
        for key in sorted(target.extra):
            value = target.extra[key]
            if value is None:
                continue
            line.append("%s=%s" % (key, value))
        if target.detail:
            line.append(target.detail)
        print(" ".join(line))


def emit(result: TickResult, as_json: bool) -> None:
    if as_json:
        print(json.dumps(result.to_dict(), ensure_ascii=False, sort_keys=True))
    else:
        format_human(result)


def run_status(cfg: Config, as_json: bool) -> int:
    state = load_state(cfg.state_path)
    payload = {
        "state_file": str(cfg.state_path),
        "config_file": cfg.config_file or None,
        "hub_url": cfg.hub_url,
        "hub_configured": bool(cfg.hub_url),
        "allow_insecure_http": cfg.allow_insecure_http,
        "skip_hub_check": cfg.skip_hub_check,
        "targets": [target.summary() for target in cfg.targets],
        "state": _scrub(state),
    }
    if as_json:
        print(json.dumps(payload, ensure_ascii=False, sort_keys=True))
    else:
        print(json.dumps(payload, ensure_ascii=False, indent=2, sort_keys=True))
    return 0


def _locked_result() -> TickResult:
    return TickResult(
        action="locked_skip",
        targets={"*": TargetResult(
            action="locked_skip", state="locked",
            detail="another watchdog instance holds the lock",
        )},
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
                    result = TickResult(
                        action="internal_error",
                        targets={"*": TargetResult(
                            action="internal_error", detail=_truncate(exc), exit_code=2
                        )},
                        exit_code=2,
                    )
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

    if getattr(args, "init_config", None):
        return init_config(args.init_config, force=bool(args.force))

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
