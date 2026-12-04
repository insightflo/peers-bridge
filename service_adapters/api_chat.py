"""OpenAI-compatible / xAI Grok / custom LLM API chat adapter (stdlib only)."""

from __future__ import annotations

import base64
import json
import os
import urllib.error
import urllib.request
from pathlib import Path
from typing import Any

from .base import (
    AdapterReply,
    IncomingTurn,
    NeedsLoginError,
    ProgressCallback,
    RoomMemoryStore,
    ServiceAdapter,
)

PROVIDER_PRESETS: dict[str, dict[str, str]] = {
    "grok": {
        "base_url": "https://api.x.ai/v1",
        "model": "grok-4",
        "api_key_env": "XAI_API_KEY",
    },
    "openai": {
        "base_url": "https://api.openai.com/v1",
        "model": "gpt-4o-mini",
        "api_key_env": "OPENAI_API_KEY",
    },
    "openrouter": {
        "base_url": "https://openrouter.ai/api/v1",
        "model": "x-ai/grok-4",
        "api_key_env": "OPENROUTER_API_KEY",
    },
}

MAX_INLINE_TEXT_BYTES = 32_768
MAX_INLINE_IMAGE_BYTES = 8 * 1024 * 1024


class ApiChatAdapter(ServiceAdapter):
    """Calls any OpenAI-compatible /chat/completions API (xAI Grok, OpenAI, local proxy, etc.)."""

    adapter_type = "api"

    def __init__(self, name: str, state_dir: Path, config: dict[str, Any] | None = None) -> None:
        super().__init__(name, state_dir, config)
        preset_key = str(self.config.get("provider") or os.environ.get("SERVICE_API_PROVIDER", "")).strip().lower()
        preset = PROVIDER_PRESETS.get(preset_key, {})

        base_url = (
            str(self.config.get("base_url") or "").strip()
            or os.environ.get("SERVICE_API_BASE_URL", "").strip()
            or preset.get("base_url", "https://api.x.ai/v1")
        )
        self.endpoint = base_url.rstrip("/")
        if not self.endpoint.endswith("/chat/completions"):
            self.endpoint = self.endpoint + "/chat/completions"

        self.model = (
            str(self.config.get("model") or "").strip()
            or os.environ.get("SERVICE_API_MODEL", "").strip()
            or preset.get("model", "grok-4")
        )
        self.api_key_env = (
            str(self.config.get("api_key_env") or "").strip()
            or preset.get("api_key_env", "SERVICE_API_KEY")
        )
        self.api_key = (
            str(self.config.get("api_key") or "").strip()
            or os.environ.get("SERVICE_API_KEY", "").strip()
            or os.environ.get(self.api_key_env, "").strip()
        )
        self.system_prompt = (
            str(self.config.get("system_prompt") or "").strip()
            or os.environ.get("SERVICE_SYSTEM_PROMPT", "").strip()
            or f"You are {name}, an AI assistant connected to a multi-agent team chat via peers-bridge. Be concise, accurate, and helpful."
        )
        self.timeout_sec = float(self.config.get("timeout_seconds") or os.environ.get("SERVICE_TIMEOUT_SECONDS", "120"))
        self.vision_enabled = str(self.config.get("vision", os.environ.get("SERVICE_API_VISION", "1"))).lower() not in ("0", "false", "no")
        self.extra_headers = dict(self.config.get("headers") or {})
        max_turns = int(self.config.get("memory_turns") or os.environ.get("SERVICE_MEMORY_TURNS", "16"))
        self.memory = RoomMemoryStore(self.state_dir / "memory.json", max_turns_per_room=max_turns)

    def check_auth(self) -> tuple[bool, str]:
        if not self.api_key:
            return False, f"Missing API key ({self.api_key_env} or SERVICE_API_KEY)"
        return True, f"{self.model} @ {self.endpoint}"

    def _build_user_content(self, turn: IncomingTurn) -> str | list[dict[str, Any]]:
        parts: list[str] = []
        if turn.reply_to_text:
            who = turn.reply_to_from_alias or "previous message"
            parts.append(f"> [{who}] {turn.reply_to_text.strip()}")
        sender = turn.from_alias or turn.from_id
        parts.append(f"[{sender}]: {turn.text.strip()}" if turn.text.strip() else f"[{sender}] (attachment)")

        image_blocks: list[dict[str, Any]] = []
        for att in turn.attachments:
            local_path = str(att.get("local_path") or "")
            name = str(att.get("name") or Path(local_path).name or "file")
            mime = str(att.get("mime") or "").lower()
            size = int(att.get("size") or 0)
            if not local_path or not os.path.isfile(local_path):
                parts.append(f"[Attachment: {name} ({mime}, {size} bytes)]")
                continue
            if self.vision_enabled and mime.startswith("image/") and size <= MAX_INLINE_IMAGE_BYTES and mime != "image/svg+xml":
                raw = Path(local_path).read_bytes()
                b64 = base64.b64encode(raw).decode("ascii")
                image_blocks.append({"type": "image_url", "image_url": {"url": f"data:{mime};base64,{b64}"}})
                parts.append(f"[Attached image: {name}]")
            elif (mime.startswith("text/") or mime in ("application/json",)) and size <= MAX_INLINE_TEXT_BYTES:
                snippet = Path(local_path).read_text(encoding="utf-8", errors="replace")
                parts.append(f"--- Attachment: {name} ---\n{snippet}\n--- End {name} ---")
            else:
                parts.append(f"[Attachment: {name} ({mime}, {size} bytes, saved at {local_path})]")

        text_body = "\n".join(parts)
        if not image_blocks:
            return text_body
        return [{"type": "text", "text": text_body}, *image_blocks]

    def handle_turn(
        self,
        turn: IncomingTurn,
        on_progress: ProgressCallback | None = None,
    ) -> AdapterReply:
        ok, detail = self.check_auth()
        if not ok:
            raise NeedsLoginError(detail, f"Set {self.api_key_env} or SERVICE_API_KEY in env file")

        room_key = turn.room_id or f"direct:{turn.from_id}"
        messages: list[dict[str, Any]] = []
        if self.system_prompt:
            messages.append({"role": "system", "content": self.system_prompt})
        messages.extend(self.memory.get(room_key))
        user_content = self._build_user_content(turn)
        messages.append({"role": "user", "content": user_content})

        if on_progress:
            on_progress(f"{self.model} 응답 생성 중…")

        payload = {"model": self.model, "messages": messages}
        if "temperature" in self.config:
            payload["temperature"] = self.config["temperature"]
        if "max_tokens" in self.config:
            payload["max_tokens"] = self.config["max_tokens"]

        headers = {
            "Content-Type": "application/json",
            "Authorization": f"Bearer {self.api_key}",
            "User-Agent": "peers-bridge-service/1.0",
            **self.extra_headers,
        }
        req = urllib.request.Request(
            self.endpoint,
            data=json.dumps(payload).encode("utf-8"),
            headers=headers,
            method="POST",
        )
        try:
            with urllib.request.urlopen(req, timeout=self.timeout_sec) as resp:
                data = json.loads(resp.read().decode("utf-8"))
        except urllib.error.HTTPError as exc:
            body = exc.read().decode("utf-8", errors="replace")[:300]
            if exc.code in (401, 403):
                raise NeedsLoginError(f"API auth rejected (HTTP {exc.code})", body) from exc
            raise RuntimeError(f"API HTTP {exc.code}: {body}") from exc

        choices = data.get("choices") or []
        if not choices or not isinstance(choices[0], dict):
            raise RuntimeError(f"Unexpected API response: {str(data)[:240]}")
        msg = choices[0].get("message") or {}
        reply_text = str(msg.get("content") or "").strip()
        if not reply_text:
            raise RuntimeError("API returned empty reply")

        plain_user = user_content if isinstance(user_content, str) else next(
            (b["text"] for b in user_content if b.get("type") == "text"), turn.text
        )
        self.memory.append(room_key, "user", plain_user)
        self.memory.append(room_key, "assistant", reply_text)
        return AdapterReply(text=reply_text)
