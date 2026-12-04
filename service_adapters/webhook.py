"""Generic HTTP Webhook bot adapter (stdlib only)."""

from __future__ import annotations

import json
import os
import urllib.error
import urllib.request
from pathlib import Path
from typing import Any

from .base import AdapterReply, IncomingTurn, NeedsLoginError, ProgressCallback, ServiceAdapter


class WebhookAdapter(ServiceAdapter):
    """Forwards incoming peers-bridge turns to a webhook URL and returns its JSON reply."""

    adapter_type = "webhook"

    def __init__(self, name: str, state_dir: Path, config: dict[str, Any] | None = None) -> None:
        super().__init__(name, state_dir, config)
        self.url = (
            str(self.config.get("url") or "").strip()
            or os.environ.get("SERVICE_WEBHOOK_URL", "").strip()
        )
        self.auth_header = (
            str(self.config.get("auth") or "").strip()
            or os.environ.get("SERVICE_WEBHOOK_AUTH", "").strip()
        )
        self.timeout_sec = float(self.config.get("timeout_seconds") or os.environ.get("SERVICE_TIMEOUT_SECONDS", "120"))

    def check_auth(self) -> tuple[bool, str]:
        if not self.url:
            return False, "Missing webhook URL (SERVICE_WEBHOOK_URL)"
        return True, self.url

    def handle_turn(
        self,
        turn: IncomingTurn,
        on_progress: ProgressCallback | None = None,
    ) -> AdapterReply:
        ok, detail = self.check_auth()
        if not ok:
            raise NeedsLoginError(detail, "Set SERVICE_WEBHOOK_URL in env file")
        if on_progress:
            on_progress("Webhook 호출 중…")

        payload = {
            "service": self.name,
            "message_id": turn.message_id,
            "from_id": turn.from_id,
            "from_alias": turn.from_alias,
            "room_id": turn.room_id,
            "reply_to_id": turn.reply_to_id,
            "reply_to_text": turn.reply_to_text,
            "text": turn.text,
            "attachments": turn.attachments,
        }
        headers = {
            "Content-Type": "application/json",
            "User-Agent": "peers-bridge-service/1.0",
        }
        if self.auth_header:
            headers["Authorization"] = self.auth_header

        req = urllib.request.Request(
            self.url,
            data=json.dumps(payload).encode("utf-8"),
            headers=headers,
            method="POST",
        )
        try:
            with urllib.request.urlopen(req, timeout=self.timeout_sec) as resp:
                raw = resp.read().decode("utf-8", errors="replace")
        except urllib.error.HTTPError as exc:
            body = exc.read().decode("utf-8", errors="replace")[:300]
            if exc.code in (401, 403):
                raise NeedsLoginError(f"Webhook auth rejected (HTTP {exc.code})", body) from exc
            raise RuntimeError(f"Webhook HTTP {exc.code}: {body}") from exc

        try:
            data = json.loads(raw)
        except json.JSONDecodeError:
            return AdapterReply(text=raw.strip() or "(empty webhook response)")

        if isinstance(data, dict):
            if data.get("needs_login"):
                raise NeedsLoginError(str(data.get("reason") or "Webhook requested re-login"))
            reply = str(data.get("reply") or data.get("text") or data.get("message") or "").strip()
            files = [str(f) for f in (data.get("files") or []) if f]
            return AdapterReply(text=reply or "(empty reply)", files=files)
        return AdapterReply(text=str(data).strip())
