"""Base interfaces and update-safe persistent state helpers for service adapters."""

from __future__ import annotations

import json
import os
import re
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any, Callable


class NeedsLoginError(RuntimeError):
    """Raised when a service session/token is missing, expired, or requires human login."""

    def __init__(self, reason: str = "Re-login required", login_hint: str = "") -> None:
        super().__init__(reason)
        self.reason = reason
        self.login_hint = login_hint


@dataclass
class IncomingTurn:
    message_id: int
    from_id: str
    from_alias: str
    text: str
    room_id: str | None = None
    reply_to_id: int | None = None
    reply_to_from_alias: str | None = None
    reply_to_text: str | None = None
    attachments: list[dict[str, Any]] = field(default_factory=list)


@dataclass
class AdapterReply:
    text: str
    files: list[str] = field(default_factory=list)


def slugify(name: str) -> str:
    clean = re.sub(r"[^a-zA-Z0-9._-]+", "-", (name or "service").strip()).strip("-").lower()
    return clean or "service"


def default_state_dir(service_name: str) -> Path:
    """Keep persistent state outside the git checkout so code updates never wipe sessions."""
    override = os.environ.get("PEERS_BRIDGE_STATE_DIR", "").strip()
    if override:
        path = Path(override).expanduser()
    else:
        path = Path.home() / ".peers-bridge" / "services" / slugify(service_name)
    path.mkdir(parents=True, exist_ok=True)
    return path


class RoomMemoryStore:
    """Tiny JSON-backed per-room conversation history that survives restarts and updates."""

    def __init__(self, path: Path, max_turns_per_room: int = 20) -> None:
        self.path = path
        self.max_turns_per_room = max(2, int(max_turns_per_room))
        self._rooms: dict[str, list[dict[str, str]]] = {}
        self._load()

    def _load(self) -> None:
        if not self.path.is_file():
            return
        try:
            data = json.loads(self.path.read_text(encoding="utf-8"))
            if isinstance(data, dict) and isinstance(data.get("rooms"), dict):
                self._rooms = {
                    str(k): [
                        {"role": str(m.get("role", "user")), "content": str(m.get("content", ""))}
                        for m in v
                        if isinstance(m, dict)
                    ]
                    for k, v in data["rooms"].items()
                    if isinstance(v, list)
                }
        except Exception:
            self._rooms = {}

    def _save(self) -> None:
        self.path.parent.mkdir(parents=True, exist_ok=True)
        tmp = self.path.with_suffix(self.path.suffix + ".tmp")
        tmp.write_text(json.dumps({"rooms": self._rooms}, ensure_ascii=False, indent=2), encoding="utf-8")
        os.replace(tmp, self.path)

    def get(self, room_key: str) -> list[dict[str, str]]:
        return list(self._rooms.get(room_key, []))

    def append(self, room_key: str, role: str, content: str) -> None:
        history = self._rooms.setdefault(room_key, [])
        history.append({"role": role, "content": content})
        max_entries = self.max_turns_per_room * 2
        if len(history) > max_entries:
            del history[: len(history) - max_entries]
        self._save()


ProgressCallback = Callable[[str], None]


class ServiceAdapter:
    """Contract implemented by every external service-bot adapter."""

    adapter_type: str = "base"

    def __init__(self, name: str, state_dir: Path, config: dict[str, Any] | None = None) -> None:
        self.name = name
        self.state_dir = state_dir
        self.config = dict(config or {})

    def check_auth(self) -> tuple[bool, str]:
        """Return (ok, detail). Fast health/auth check run at startup and periodically."""
        return True, "ready"

    def login_interactive(self) -> None:
        """Run an interactive human sign-in flow (e.g. open browser window for OAuth/Kakao)."""
        raise NotImplementedError(f"{self.adapter_type} adapter does not require interactive login")

    def handle_turn(
        self,
        turn: IncomingTurn,
        on_progress: ProgressCallback | None = None,
    ) -> AdapterReply:
        raise NotImplementedError

    def close(self) -> None:
        """Release any held resources cleanly on daemon shutdown."""
        return None
