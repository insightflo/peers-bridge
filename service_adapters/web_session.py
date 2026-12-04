"""Persistent-browser-profile web session adapter for SaaS bots (Muse, Pickle, etc.).

Design guarantees:
- Stores the Chromium persistent profile under <state_dir>/browser-profile/ (outside the git repo)
  so server/code updates never wipe saved cookies, IndexedDB, or OAuth sessions.
- NEVER bypasses CAPTCHAs, anti-bot gates, 2FA, or OAuth screens. Instead, `--login` opens a
  visible browser window for the human operator to authenticate once, and runtime session expiry
  or verification challenges raise NeedsLoginError so the dashboard shows an amber `waiting` badge.
"""

from __future__ import annotations

import json
import os
import time
from datetime import datetime, timezone
from pathlib import Path
from typing import Any

from .base import AdapterReply, IncomingTurn, NeedsLoginError, ProgressCallback, ServiceAdapter

PRESETS_DIR = Path(__file__).resolve().parent / "presets"

CAPTCHA_MARKERS = (
    "challenges.cloudflare.com",
    "cf-turnstile",
    "g-recaptcha",
    "h-captcha",
    "verify you are human",
    "로봇이 아닙니다",
)


def load_web_preset(preset_name: str) -> dict[str, Any]:
    if not preset_name:
        return {}
    candidate = Path(preset_name).expanduser()
    if candidate.is_file():
        return json.loads(candidate.read_text(encoding="utf-8"))
    builtin = PRESETS_DIR / f"{preset_name}.json"
    if builtin.is_file():
        return json.loads(builtin.read_text(encoding="utf-8"))
    available = sorted(p.stem for p in PRESETS_DIR.glob("*.json"))
    raise FileNotFoundError(f"Unknown web preset '{preset_name}'. Available: {', '.join(available)}")


class WebSessionAdapter(ServiceAdapter):
    """Bridges a web-login chatbot using a persistent Playwright Chromium profile."""

    adapter_type = "web"

    def __init__(self, name: str, state_dir: Path, config: dict[str, Any] | None = None) -> None:
        raw_cfg = dict(config or {})
        preset_name = str(raw_cfg.get("preset") or os.environ.get("SERVICE_WEB_PRESET", "")).strip()
        merged: dict[str, Any] = load_web_preset(preset_name) if preset_name else {}
        merged.update({k: v for k, v in raw_cfg.items() if v is not None})
        super().__init__(name, state_dir, merged)

        self.preset_name = preset_name or str(self.config.get("preset") or "web")
        self.url = str(self.config.get("url") or os.environ.get("SERVICE_WEB_URL", "")).strip()
        self.profile_dir = Path(
            str(self.config.get("profile_dir") or os.environ.get("SERVICE_WEB_PROFILE_DIR", "")).strip()
            or str(self.state_dir / "browser-profile")
        ).expanduser()
        self.session_meta_path = self.state_dir / "session.json"
        self.channel = str(self.config.get("browser_channel") or os.environ.get("SERVICE_WEB_CHANNEL", "chrome")).strip()
        self.headless = str(self.config.get("headless", os.environ.get("SERVICE_WEB_HEADLESS", "1"))).lower() not in (
            "0",
            "false",
            "no",
        )
        self.login_url_patterns = [str(p).lower() for p in (self.config.get("login_url_patterns") or [])]
        self.login_selectors = [str(s) for s in (self.config.get("login_selectors") or [])]
        self.composer_selectors = [str(s) for s in (self.config.get("composer_selectors") or ["textarea", "div[contenteditable='true']"])]
        self.send_button_selectors = [str(s) for s in (self.config.get("send_button_selectors") or [])]
        self.response_selectors = [str(s) for s in (self.config.get("response_selectors") or ["article"])]
        self.busy_selectors = [str(s) for s in (self.config.get("busy_selectors") or [])]
        self.file_input_selector = str(self.config.get("file_input_selector") or "").strip()
        self.submit_key = str(self.config.get("submit_key") or "Enter").strip()
        self.response_timeout_sec = float(self.config.get("response_timeout_seconds") or 120)
        self.stable_ms = int(self.config.get("stable_ms") or 2200)

        self._pw: Any = None
        self._context: Any = None
        self._page: Any = None

    def _require_url(self) -> None:
        if not self.url:
            raise NeedsLoginError("Missing web service URL (SERVICE_WEB_URL or preset url)")

    def _ensure_browser(self, *, headless: bool | None = None) -> Any:
        self._require_url()
        if self._page is not None:
            try:
                if not self._page.is_closed():
                    return self._page
            except Exception:
                pass
            self.close()

        try:
            from playwright.sync_api import sync_playwright
        except ImportError as exc:
            raise RuntimeError(
                "WebSessionAdapter requires Playwright (`pip install playwright`). "
                "API and Webhook adapters work with Python stdlib only."
            ) from exc

        self.profile_dir.mkdir(parents=True, exist_ok=True)
        use_headless = self.headless if headless is None else headless
        self._pw = sync_playwright().start()
        launch_kwargs: dict[str, Any] = {
            "user_data_dir": str(self.profile_dir),
            "headless": use_headless,
            "viewport": {"width": 1280, "height": 860},
        }
        if self.channel:
            launch_kwargs["channel"] = self.channel
        try:
            self._context = self._pw.chromium.launch_persistent_context(**launch_kwargs)
        except Exception:
            launch_kwargs.pop("channel", None)
            self._context = self._pw.chromium.launch_persistent_context(**launch_kwargs)
        self._page = self._context.pages[0] if self._context.pages else self._context.new_page()
        return self._page

    def _first_visible(self, page: Any, selectors: list[str]) -> Any | None:
        for sel in selectors:
            try:
                loc = page.locator(sel).first
                if loc.count() > 0 and loc.is_visible():
                    return loc
            except Exception:
                continue
        return None

    def _detect_auth_or_gate_block(self, page: Any) -> str | None:
        cur_url = str(getattr(page, "url", "") or "").lower()
        for pat in self.login_url_patterns:
            if pat and pat in cur_url:
                return f"Login redirect detected ({pat})"
        try:
            body_snippet = str(page.evaluate("() => (document.body && document.body.innerText || '').slice(0, 2000)") or "").lower()
        except Exception:
            body_snippet = ""
        for marker in CAPTCHA_MARKERS:
            if marker in cur_url or marker in body_snippet:
                return "Human verification / anti-bot challenge detected — complete it directly in the browser via --login"
        if self._first_visible(page, self.composer_selectors) is not None:
            return None
        if self._first_visible(page, self.login_selectors) is not None:
            return "Login screen visible — session expired or not signed in"
        return "Chat composer not found — session may need re-login or selector update"

    def _extract_responses(self, page: Any) -> list[str]:
        for sel in self.response_selectors:
            try:
                loc = page.locator(sel)
                cnt = loc.count()
                if cnt <= 0:
                    continue
                texts: list[str] = []
                for idx in range(cnt):
                    t = str(loc.nth(idx).inner_text() or "").strip()
                    if t:
                        texts.append(t)
                if texts:
                    return texts
            except Exception:
                continue
        return []

    def _is_busy(self, page: Any) -> bool:
        return self._first_visible(page, self.busy_selectors) is not None

    def _save_session_meta(self, status: str, detail: str = "") -> None:
        self.state_dir.mkdir(parents=True, exist_ok=True)
        payload = {
            "service": self.name,
            "preset": self.preset_name,
            "url": self.url,
            "profile_dir": str(self.profile_dir),
            "status": status,
            "detail": detail,
            "updated_at": datetime.now(timezone.utc).isoformat(),
        }
        tmp = self.session_meta_path.with_suffix(".json.tmp")
        tmp.write_text(json.dumps(payload, ensure_ascii=False, indent=2), encoding="utf-8")
        os.replace(tmp, self.session_meta_path)

    def check_auth(self) -> tuple[bool, str]:
        self._require_url()
        if not self.profile_dir.exists() or not any(self.profile_dir.iterdir()):
            return False, f"No saved browser profile — run `python3 service_bridge.py --adapter web --preset {self.preset_name} --name {self.name} --login`"
        page = self._ensure_browser(headless=self.headless)
        if not str(page.url or "").startswith(self.url.rstrip("/")):
            page.goto(self.url, wait_until="domcontentloaded", timeout=30_000)
            time.sleep(1.2)
        block = self._detect_auth_or_gate_block(page)
        if block:
            self._save_session_meta("needs_login", block)
            return False, block
        self._save_session_meta("ok", "authenticated")
        return True, f"authenticated @ {self.url}"

    def login_interactive(self) -> None:
        """Open a visible persistent Chromium window for human login (Meta/Google/Kakao/ID+PW)."""
        self._require_url()
        self.close()
        page = self._ensure_browser(headless=False)
        page.goto(self.url, wait_until="domcontentloaded", timeout=60_000)
        print(f"[login] Opened {self.url} with persistent profile: {self.profile_dir}")
        print("[login] Sign in manually (Google / Kakao / Meta / ID+PW / 2FA). Waiting until chat composer is ready...")
        deadline = time.monotonic() + 300.0
        while time.monotonic() < deadline:
            if page.is_closed():
                raise NeedsLoginError("Browser window closed before login completed")
            if self._detect_auth_or_gate_block(page) is None:
                self._save_session_meta("ok", "human login completed")
                print(f"[login] Session saved cleanly to {self.profile_dir}")
                time.sleep(1.5)
                self.close()
                return
            time.sleep(1.5)
        self.close()
        raise NeedsLoginError("Login timed out after 5 minutes")

    def _format_prompt(self, turn: IncomingTurn) -> str:
        lines: list[str] = []
        if turn.reply_to_text:
            who = turn.reply_to_from_alias or "previous"
            lines.append(f"> [{who}] {turn.reply_to_text.strip()}")
        if turn.text.strip():
            lines.append(turn.text.strip())
        return "\n".join(lines).strip() or "(attachment)"

    def _wait_for_reply(
        self,
        page: Any,
        before_responses: list[str],
        prompt_text: str,
        on_progress: ProgressCallback | None = None,
    ) -> str:
        deadline = time.monotonic() + self.response_timeout_sec
        before_count = len(before_responses)
        before_last = before_responses[-1] if before_responses else ""
        last_candidate = ""
        last_change = time.monotonic()
        stable_sec = self.stable_ms / 1000.0

        while time.monotonic() < deadline:
            block = self._detect_auth_or_gate_block(page)
            if block:
                self._save_session_meta("needs_login", block)
                raise NeedsLoginError(block, f"Run --login for {self.name}")

            current = self._extract_responses(page)
            candidate = ""
            if len(current) > before_count:
                candidate = current[-1]
            elif current and current[-1] != before_last and current[-1] != prompt_text:
                candidate = current[-1]

            if candidate and candidate != last_candidate:
                last_candidate = candidate
                last_change = time.monotonic()
                if on_progress:
                    on_progress(f"{self.name} 응답 수신 중… ({len(candidate)}자)")
            elif last_candidate and not self._is_busy(page) and (time.monotonic() - last_change) >= stable_sec:
                return last_candidate

            time.sleep(0.45)

        if last_candidate:
            return last_candidate
        raise TimeoutError(f"{self.name} did not produce a reply within {int(self.response_timeout_sec)}s")

    def handle_turn(
        self,
        turn: IncomingTurn,
        on_progress: ProgressCallback | None = None,
    ) -> AdapterReply:
        page = self._ensure_browser(headless=self.headless)
        if not str(page.url or "").startswith(self.url.rstrip("/")):
            page.goto(self.url, wait_until="domcontentloaded", timeout=30_000)
            time.sleep(1.0)

        block = self._detect_auth_or_gate_block(page)
        if block:
            self._save_session_meta("needs_login", block)
            raise NeedsLoginError(block, f"Run --login for {self.name}")

        before = self._extract_responses(page)
        prompt_text = self._format_prompt(turn)

        # Optional file attachments if service page exposes an <input type="file">
        local_files = [
            str(att.get("local_path"))
            for att in turn.attachments
            if att.get("local_path") and os.path.isfile(str(att.get("local_path")))
        ]
        if local_files and self.file_input_selector:
            try:
                file_input = page.locator(self.file_input_selector).first
                if file_input.count() > 0:
                    file_input.set_input_files(local_files)
                    time.sleep(0.6)
            except Exception:
                pass

        composer = self._first_visible(page, self.composer_selectors)
        if composer is None:
            raise NeedsLoginError("Chat composer disappeared — re-login or check selectors")

        if on_progress:
            on_progress(f"{self.name}에 메시지 입력 중…")

        composer.click()
        try:
            composer.fill(prompt_text)
        except Exception:
            page.keyboard.insert_text(prompt_text)

        send_btn = self._first_visible(page, self.send_button_selectors)
        if send_btn is not None:
            try:
                send_btn.click()
            except Exception:
                composer.press(self.submit_key)
        else:
            composer.press(self.submit_key)

        if on_progress:
            on_progress(f"{self.name} 응답 대기 중…")

        reply_text = self._wait_for_reply(page, before, prompt_text, on_progress=on_progress)
        self._save_session_meta("ok", "replied")
        return AdapterReply(text=reply_text)

    def close(self) -> None:
        try:
            if self._context is not None:
                self._context.close()
        except Exception:
            pass
        try:
            if self._pw is not None:
                self._pw.stop()
        except Exception:
            pass
        self._page = None
        self._context = None
        self._pw = None
