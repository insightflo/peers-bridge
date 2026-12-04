"""Persistent web-session adapter for SaaS bots (muse.ai, Pickle, etc.).

Supports two browser drivers:
1. `ego` (default when `ego-browser` / Ego Lite is installed): drives the user's own
   signed-in Ego Lite browser via `ego-browser nodejs`, reusing existing cookies/OAuth
   sessions and handing off cleanly (`task.handOff()`) if manual login/2FA is needed.
2. `playwright`: launches a dedicated persistent Chromium profile under
   `<state_dir>/browser-profile/` (outside the git repo so code updates never wipe it).

Neither driver ever attempts to bypass CAPTCHAs, anti-bot gates, 2FA, or OAuth screens.
"""

from __future__ import annotations

import json
import os
import shutil
import subprocess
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


def detect_ego_browser_bin() -> str | None:
    override = os.environ.get("EGO_BROWSER_BIN", "").strip()
    if override and os.path.isfile(override):
        return override
    found = shutil.which("ego-browser")
    if found:
        return found
    fallback = Path.home() / ".local" / "bin" / "ego-browser"
    return str(fallback) if fallback.is_file() else None


class WebSessionAdapter(ServiceAdapter):
    """Bridges a web-login chatbot using Ego Lite (`ego-browser`) or persistent Playwright."""

    adapter_type = "web"

    def __init__(self, name: str, state_dir: Path, config: dict[str, Any] | None = None) -> None:
        raw_cfg = dict(config or {})
        preset_name = str(raw_cfg.get("preset") or os.environ.get("SERVICE_WEB_PRESET", "")).strip()
        merged: dict[str, Any] = load_web_preset(preset_name) if preset_name else {}
        merged.update({k: v for k, v in raw_cfg.items() if v is not None})
        super().__init__(name, state_dir, merged)

        self.preset_name = preset_name or str(self.config.get("preset") or "web")
        self.url = str(self.config.get("url") or os.environ.get("SERVICE_WEB_URL", "")).strip()
        req_driver = str(self.config.get("driver") or os.environ.get("SERVICE_WEB_DRIVER", "auto")).strip().lower()
        self.ego_bin = detect_ego_browser_bin()
        if req_driver in ("auto", "default"):
            self.driver = "ego" if self.ego_bin else "playwright"
        elif req_driver in ("ego", "playwright"):
            self.driver = req_driver
        else:
            raise ValueError(f"Unsupported web driver '{req_driver}' (use auto, default, ego, or playwright)")

        self.profile_dir = Path(
            str(self.config.get("profile_dir") or os.environ.get("SERVICE_WEB_PROFILE_DIR", "")).strip()
            or str(self.state_dir / "browser-profile")
        ).expanduser()
        self.session_meta_path = self.state_dir / "session.json"
        self.ego_space_path = self.state_dir / "ego-space.json"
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

    def _save_session_meta(self, status: str, detail: str = "") -> None:
        self.state_dir.mkdir(parents=True, exist_ok=True)
        payload = {
            "service": self.name,
            "preset": self.preset_name,
            "driver": self.driver,
            "url": self.url,
            "profile_dir": str(self.profile_dir),
            "status": status,
            "detail": detail,
            "updated_at": datetime.now(timezone.utc).isoformat(),
        }
        tmp = self.session_meta_path.with_suffix(".json.tmp")
        tmp.write_text(json.dumps(payload, ensure_ascii=False, indent=2), encoding="utf-8")
        os.replace(tmp, self.session_meta_path)

    # --- Ego Lite (`ego-browser`) driver ---

    def _load_ego_space_id(self) -> int | None:
        if not self.ego_space_path.is_file():
            return None
        try:
            data = json.loads(self.ego_space_path.read_text(encoding="utf-8"))
            sid = data.get("space_id")
            return int(sid) if sid is not None else None
        except Exception:
            return None

    def _save_ego_space_id(self, space_id: int) -> None:
        self.state_dir.mkdir(parents=True, exist_ok=True)
        tmp = self.ego_space_path.with_suffix(".json.tmp")
        tmp.write_text(json.dumps({"space_id": space_id, "name": self.name, "url": self.url}, indent=2), encoding="utf-8")
        os.replace(tmp, self.ego_space_path)

    def _run_ego_script(self, script: str, timeout: float = 150.0) -> dict[str, Any]:
        ego_bin = self.ego_bin or detect_ego_browser_bin()
        if not ego_bin:
            raise RuntimeError("ego-browser CLI not found. Install Ego Lite or pass --driver playwright.")
        proc = subprocess.run(
            [ego_bin, "nodejs"],
            input=script,
            text=True,
            capture_output=True,
            timeout=timeout,
        )
        combined = (proc.stdout or "") + "\n" + (proc.stderr or "")
        for line in reversed(combined.splitlines()):
            line = line.strip()
            if line.startswith("PEERS_EGO_JSON:"):
                return json.loads(line[len("PEERS_EGO_JSON:"):])
        if proc.returncode != 0:
            raise RuntimeError(f"ego-browser exited {proc.returncode}: {combined.strip()[-400:]}")
        raise RuntimeError(f"ego-browser returned no structured result: {combined.strip()[-300:]}")

    def _ego_check_auth(self) -> tuple[bool, str]:
        self._require_url()
        space_id = self._load_ego_space_id()
        cfg_json = json.dumps({
            "spaceId": space_id,
            "spaceName": f"peers-bridge: {self.name}",
            "url": self.url,
            "loginPatterns": self.login_url_patterns,
            "captchaMarkers": list(CAPTCHA_MARKERS),
            "composerSelectors": self.composer_selectors,
            "loginSelectors": self.login_selectors,
        })
        script = f"""
const CFG = {cfg_json};
const spaces = await listTaskSpaces();
const entry = CFG.spaceId === null ? spaces.find((s) => s.name === CFG.spaceName) : spaces.find((s) => s.id === CFG.spaceId);
const task = !entry
  ? await taskSpace(CFG.spaceName)
  : entry.ownership === "user"
    ? await claimTaskSpace(entry.id)
    : entry.ownership === "agentDelegatedToUser"
      ? await takeOverTaskSpace(entry.id)
      : await taskSpace(entry.id);
const existing = await task.pages();
const tabs = await task.tabs();
const page = existing[0] ?? (tabs[0] ? await task.adopt(tabs[0].page) : await task.newPage());
const cur = await page.url();
if (!cur || !cur.startsWith(CFG.url.replace(/\\/+$/, ""))) {{
  await page.goto(CFG.url);
  await page.waitForTimeout(1500);
}}
const state = await page.evaluate((c) => {{
  const u = (location.href || "").toLowerCase();
  const body = ((document.body && document.body.innerText) || "").slice(0, 2000).toLowerCase();
  for (const p of c.loginPatterns) if (p && u.includes(p)) return {{ ok: false, reason: "Login redirect (" + p + ")" }};
  for (const m of c.captchaMarkers) if (u.includes(m) || body.includes(m)) return {{ ok: false, reason: "Human verification required in Ego Lite" }};
  const vis = (sel) => {{
    try {{
      const el = document.querySelector(sel);
      if (!el) return false;
      const r = el.getBoundingClientRect();
      return r.width > 0 && r.height > 0;
    }} catch {{ return false; }}
  }};
  const hasComposer = c.composerSelectors.some(vis);
  if (hasComposer) return {{ ok: true, reason: "authenticated @ " + location.href }};
  return {{ ok: false, reason: "Chat composer not visible — sign in to " + c.url + " in Ego Lite" }};
}}, CFG);
await task.finish({{ keep: [page.label] }});
console.log("PEERS_EGO_JSON:" + JSON.stringify({{ spaceId: task.spaceId, ...state }}));
"""
        res = self._run_ego_script(script, timeout=45.0)
        if res.get("spaceId") is not None:
            self._save_ego_space_id(int(res["spaceId"]))
        ok = bool(res.get("ok"))
        reason = str(res.get("reason") or "")
        self._save_session_meta("ok" if ok else "needs_login", reason)
        return ok, reason

    def _ego_login_interactive(self) -> None:
        self._require_url()
        space_id = self._load_ego_space_id()
        cfg_json = json.dumps({
            "spaceId": space_id,
            "spaceName": f"peers-bridge: {self.name}",
            "url": self.url,
        })
        script = f"""
const CFG = {cfg_json};
const spaces = await listTaskSpaces();
const entry = CFG.spaceId === null ? spaces.find((s) => s.name === CFG.spaceName) : spaces.find((s) => s.id === CFG.spaceId);
const task = !entry
  ? await taskSpace(CFG.spaceName)
  : entry.ownership === "user"
    ? await claimTaskSpace(entry.id)
    : entry.ownership === "agentDelegatedToUser"
      ? await takeOverTaskSpace(entry.id)
      : await taskSpace(entry.id);
const existing = await task.pages();
const tabs = await task.tabs();
const page = existing[0] ?? (tabs[0] ? await task.adopt(tabs[0].page) : await task.newPage());
await page.goto(CFG.url);
await task.handOff();
console.log("PEERS_EGO_JSON:" + JSON.stringify({{ spaceId: task.spaceId, url: CFG.url, handedOff: true }}));
"""
        res = self._run_ego_script(script, timeout=45.0)
        if res.get("spaceId") is not None:
            self._save_ego_space_id(int(res["spaceId"]))
        self._save_session_meta("handoff", f"Handed off {self.url} to user in Ego Lite")
        print(f"[ego-login] Opened {self.url} in Ego Lite (space #{res.get('spaceId')}). Sign in directly in Ego Lite, then start service_bridge.py.")

    def _ego_handle_turn(
        self,
        turn: IncomingTurn,
        on_progress: ProgressCallback | None = None,
    ) -> AdapterReply:
        self._require_url()
        if on_progress:
            on_progress(f"Ego Lite ({self.name})에 전달 중…")
        space_id = self._load_ego_space_id()
        prompt_text = self._format_prompt(turn)
        cfg_json = json.dumps({
            "spaceId": space_id,
            "spaceName": f"peers-bridge: {self.name}",
            "url": self.url,
            "prompt": prompt_text,
            "loginPatterns": self.login_url_patterns,
            "captchaMarkers": list(CAPTCHA_MARKERS),
            "composerSelectors": self.composer_selectors,
            "sendSelectors": self.send_button_selectors,
            "responseSelectors": self.response_selectors,
            "busySelectors": self.busy_selectors,
            "submitKey": self.submit_key,
            "timeoutMs": int(self.response_timeout_sec * 1000),
            "stableMs": self.stable_ms,
        })
        script = f"""
const CFG = {cfg_json};
const spaces = await listTaskSpaces();
const entry = CFG.spaceId === null ? spaces.find((s) => s.name === CFG.spaceName) : spaces.find((s) => s.id === CFG.spaceId);
const task = !entry
  ? await taskSpace(CFG.spaceName)
  : entry.ownership === "user"
    ? await claimTaskSpace(entry.id)
    : entry.ownership === "agentDelegatedToUser"
      ? await takeOverTaskSpace(entry.id)
      : await taskSpace(entry.id);
const existing = await task.pages();
const tabs = await task.tabs();
const page = existing[0] ?? (tabs[0] ? await task.adopt(tabs[0].page) : await task.newPage());
const cur = await page.url();
if (!cur || !cur.startsWith(CFG.url.replace(/\\/+$/, ""))) {{
  await page.goto(CFG.url);
  await page.waitForTimeout(1500);
}}
const checkGate = () => page.evaluate((c) => {{
  const u = (location.href || "").toLowerCase();
  const body = ((document.body && document.body.innerText) || "").slice(0, 2000).toLowerCase();
  for (const p of c.loginPatterns) if (p && u.includes(p)) return "Login redirect (" + p + ")";
  for (const m of c.captchaMarkers) if (u.includes(m) || body.includes(m)) return "Human verification required in Ego Lite";
  const vis = (sel) => {{
    try {{
      const el = document.querySelector(sel);
      if (!el) return false;
      const r = el.getBoundingClientRect();
      return r.width > 0 && r.height > 0;
    }} catch {{ return false; }}
  }};
  for (const s of c.composerSelectors) if (vis(s)) return null;
  return "Chat composer not visible — sign in to " + c.url + " in Ego Lite";
}}, CFG);
const readResponses = () => page.evaluate((sels) => {{
  const IGNORE_BTN = /^(?:예약된 작업 보기|업그레이드|upgrade|복사|copy|다시 시도|retry|공유|share|좋아요|싫어요|like|dislike|더 보기|more|닫기|close|취소|cancel|편집|edit|삭제|delete|작업 중지|stop)$/i;
  const extractChoices = (node) => {{
    const seen = new Set();
    const out = [];
    for (const btn of node.querySelectorAll("button")) {{
      try {{
        if (btn.disabled) continue;
        const r = btn.getBoundingClientRect();
        if (r.width <= 0 || r.height <= 0) continue;
        const cs = getComputedStyle(btn);
        if (cs.display === "none" || cs.visibility === "hidden" || parseFloat(cs.opacity) <= 0.05) continue;
        const label = (btn.innerText || btn.textContent || "").replace(/\\s+/g, " ").trim();
        if (!label || label.length > 100 || IGNORE_BTN.test(label) || seen.has(label)) continue;
        seen.add(label);
        out.push(label);
      }} catch {{}}
    }}
    return out.length <= 8 ? out : [];
  }};
  const cleanText = (node) => {{
    const choices = extractChoices(node);
    const allBtns = [...node.querySelectorAll("button")];
    const removeIdx = new Set();
    const choiceSet = new Set(choices);
    allBtns.forEach((btn, idx) => {{
      const label = (btn.innerText || btn.textContent || "").replace(/\\s+/g, " ").trim();
      if (choiceSet.has(label) || IGNORE_BTN.test(label)) removeIdx.add(idx);
    }});
    let body = "";
    if (removeIdx.size) {{
      const host = document.createElement("div");
      host.style.cssText = "position:fixed;left:-99999px;top:0;visibility:hidden;pointer-events:none;white-space:normal;";
      const clone = node.cloneNode(true);
      const cloneBtns = [...clone.querySelectorAll("button")];
      for (const idx of removeIdx) if (cloneBtns[idx]) cloneBtns[idx].remove();
      clone.querySelectorAll("[data-message-accessibility-surrogate], .sr-only").forEach((s) => s.remove());
      host.appendChild(clone);
      document.body.appendChild(host);
      try {{
        body = (clone.innerText || clone.textContent || "").replace(/^(?:어시스턴트 메시지|Assistant message):\\s*/i, "").trim();
      }} finally {{
        host.remove();
      }}
    }} else {{
      body = (node.innerText || "").replace(/^(?:어시스턴트 메시지|Assistant message):\\s*/i, "").trim();
      if (!body) {{
        try {{
          const clone = node.cloneNode(true);
          clone.querySelectorAll("[data-message-accessibility-surrogate], .sr-only").forEach((s) => s.remove());
          body = (clone.textContent || "").trim();
        }} catch {{ body = ""; }}
      }}
    }}
    if (choices.length) {{
      const block = "[선택지]\\n" + choices.map((c) => "- " + c).join("\\n");
      return body ? body + "\\n\\n" + block : block;
    }}
    return body;
  }};
  for (const s of sels) {{
    try {{
      const nodes = [...document.querySelectorAll(s)].map(cleanText).filter(Boolean);
      if (nodes.length) return nodes;
    }} catch {{}}
  }}
  return [];
}}, CFG.responseSelectors);
const isBusy = () => page.evaluate((sels) => {{
  const trulyActive = (el) => {{
    if (!el || el.disabled) return false;
    const r = el.getBoundingClientRect();
    if (r.width <= 0 || r.height <= 0) return false;
    let cur = el;
    for (let depth = 0; cur && depth < 6; depth++, cur = cur.parentElement) {{
      if (cur.getAttribute && cur.getAttribute("aria-hidden") === "true") return false;
      const cs = getComputedStyle(cur);
      if (cs.display === "none" || cs.visibility === "hidden") return false;
      if (parseFloat(cs.opacity) <= 0.05) return false;
      if (depth === 0 && cs.pointerEvents === "none") return false;
    }}
    return true;
  }};
  for (const s of sels) {{
    try {{
      for (const el of document.querySelectorAll(s)) {{
        if (trulyActive(el)) return true;
      }}
    }} catch {{}}
  }}
  return false;
}}, CFG.busySelectors);

const gate = await checkGate();
if (gate) {{
  await task.handOff();
  console.log("PEERS_EGO_JSON:" + JSON.stringify({{ spaceId: task.spaceId, needsLogin: true, reason: gate }}));
}} else {{
  const before = await readResponses();
  const composerSel = await page.evaluate((sels) => {{
    for (const s of sels) {{
      try {{
        const el = document.querySelector(s);
        if (!el) continue;
        const r = el.getBoundingClientRect();
        if (r.width > 0 && r.height > 0) return s;
      }} catch {{}}
    }}
    return null;
  }}, CFG.composerSelectors);
  if (!composerSel) {{
    await task.handOff();
    console.log("PEERS_EGO_JSON:" + JSON.stringify({{ spaceId: task.spaceId, needsLogin: true, reason: "Composer disappeared" }}));
  }} else {{
    await page.click(composerSel, {{ label: "Focus service chat input" }});
    try {{
      await page.fill(composerSel, CFG.prompt);
    }} catch {{
      await page.keyboard.insertText(CFG.prompt);
    }}
    await page.press(composerSel, CFG.submitKey);
    const start = Date.now();
    let lastText = "", lastChange = Date.now();
    const beforeLast = before.length ? before[before.length - 1] : "";
    while (Date.now() - start < CFG.timeoutMs) {{
      await page.waitForTimeout(500);
      const curList = await readResponses();
      let cand = "";
      if (curList.length > before.length) cand = curList.slice(before.length).join("\\n\\n");
      else if (curList.length && curList[curList.length - 1] !== beforeLast && curList[curList.length - 1] !== CFG.prompt) cand = curList[curList.length - 1];
      if (cand && cand !== lastText) {{ lastText = cand; lastChange = Date.now(); }}
      else if (lastText) {{
        const idleMs = Date.now() - lastChange;
        if ((!(await isBusy()) && idleMs >= CFG.stableMs) || idleMs >= Math.max(CFG.stableMs * 3, 7000)) break;
      }}
    }}
    await task.finish({{ keep: [page.label] }});
    console.log("PEERS_EGO_JSON:" + JSON.stringify({{ spaceId: task.spaceId, ok: !!lastText, reply: lastText }}));
  }}
}}
"""
        res = self._run_ego_script(script, timeout=self.response_timeout_sec + 30.0)
        if res.get("spaceId") is not None:
            self._save_ego_space_id(int(res["spaceId"]))
        if res.get("needsLogin"):
            reason = str(res.get("reason") or "Sign in required in Ego Lite")
            self._save_session_meta("needs_login", reason)
            raise NeedsLoginError(reason, f"Ego Lite 창에서 {self.url} 로그인을 완료해 주세요.")
        reply = str(res.get("reply") or "").strip()
        if not reply:
            raise TimeoutError(f"{self.name} (Ego Lite) did not produce a reply within {int(self.response_timeout_sec)}s")
        self._save_session_meta("ok", "replied via Ego Lite")
        return AdapterReply(text=reply)

    # --- Playwright persistent profile driver ---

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
                "Playwright driver requires `pip install playwright` (or use `--driver ego` with Ego Lite)."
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
        js = r"""(sels) => {
  const IGNORE_BTN = /^(?:예약된 작업 보기|업그레이드|upgrade|복사|copy|다시 시도|retry|공유|share|좋아요|싫어요|like|dislike|더 보기|more|닫기|close|취소|cancel|편집|edit|삭제|delete|작업 중지|stop)$/i;
  const extractChoices = (node) => {
    const seen = new Set();
    const out = [];
    for (const btn of node.querySelectorAll("button")) {
      try {
        if (btn.disabled) continue;
        const r = btn.getBoundingClientRect();
        if (r.width <= 0 || r.height <= 0) continue;
        const cs = getComputedStyle(btn);
        if (cs.display === "none" || cs.visibility === "hidden" || parseFloat(cs.opacity) <= 0.05) continue;
        const label = (btn.innerText || btn.textContent || "").replace(/\s+/g, " ").trim();
        if (!label || label.length > 100 || IGNORE_BTN.test(label) || seen.has(label)) continue;
        seen.add(label);
        out.push(label);
      } catch {}
    }
    return out.length <= 8 ? out : [];
  };
  const cleanText = (node) => {
    const choices = extractChoices(node);
    const allBtns = [...node.querySelectorAll("button")];
    const removeIdx = new Set();
    const choiceSet = new Set(choices);
    allBtns.forEach((btn, idx) => {
      const label = (btn.innerText || btn.textContent || "").replace(/\s+/g, " ").trim();
      if (choiceSet.has(label) || IGNORE_BTN.test(label)) removeIdx.add(idx);
    });
    let body = "";
    if (removeIdx.size) {
      const host = document.createElement("div");
      host.style.cssText = "position:fixed;left:-99999px;top:0;visibility:hidden;pointer-events:none;white-space:normal;";
      const clone = node.cloneNode(true);
      const cloneBtns = [...clone.querySelectorAll("button")];
      for (const idx of removeIdx) if (cloneBtns[idx]) cloneBtns[idx].remove();
      clone.querySelectorAll("[data-message-accessibility-surrogate], .sr-only").forEach((s) => s.remove());
      host.appendChild(clone);
      document.body.appendChild(host);
      try {
        body = (clone.innerText || clone.textContent || "").replace(/^(?:어시스턴트 메시지|Assistant message):\s*/i, "").trim();
      } finally {
        host.remove();
      }
    } else {
      body = (node.innerText || "").replace(/^(?:어시스턴트 메시지|Assistant message):\s*/i, "").trim();
    }
    if (choices.length) {
      const block = "[선택지]\n" + choices.map((c) => "- " + c).join("\n");
      return body ? body + "\n\n" + block : block;
    }
    return body;
  };
  for (const s of sels) {
    try {
      const nodes = [...document.querySelectorAll(s)].map(cleanText).filter(Boolean);
      if (nodes.length) return nodes;
    } catch {}
  }
  return [];
}"""
        try:
            res = page.evaluate(js, self.response_selectors)
            if isinstance(res, list):
                return [str(x) for x in res if str(x).strip()]
        except Exception:
            pass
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
        js = r"""(sels) => {
  const trulyActive = (el) => {
    if (!el || el.disabled) return false;
    const r = el.getBoundingClientRect();
    if (r.width <= 0 || r.height <= 0) return false;
    let cur = el;
    for (let depth = 0; cur && depth < 6; depth++, cur = cur.parentElement) {
      if (cur.getAttribute && cur.getAttribute("aria-hidden") === "true") return false;
      const cs = getComputedStyle(cur);
      if (cs.display === "none" || cs.visibility === "hidden") return false;
      if (parseFloat(cs.opacity) <= 0.05) return false;
      if (depth === 0 && cs.pointerEvents === "none") return false;
    }
    return true;
  };
  for (const s of sels) {
    try {
      for (const el of document.querySelectorAll(s)) {
        if (trulyActive(el)) return true;
      }
    } catch {}
  }
  return false;
}"""
        try:
            res = page.evaluate(js, self.busy_selectors)
            if isinstance(res, bool):
                return res
        except Exception:
            pass
        return self._first_visible(page, self.busy_selectors) is not None

    def _wait_composer_ready(self, page: Any, timeout_sec: float = 6.0) -> str | None:
        deadline = time.monotonic() + timeout_sec
        block: str | None = None
        while time.monotonic() < deadline:
            block = self._detect_auth_or_gate_block(page)
            if block is None:
                return None
            if "Login redirect" in block or "Human verification" in block or "Login screen" in block:
                return block
            time.sleep(0.5)
        return block

    def check_auth(self) -> tuple[bool, str]:
        if self.driver == "ego":
            return self._ego_check_auth()
        self._require_url()
        if not self.profile_dir.exists() or not any(self.profile_dir.iterdir()):
            return False, f"No saved browser profile — run `python3 service_bridge.py --adapter web --preset {self.preset_name} --name {self.name} --login`"
        page = self._ensure_browser(headless=self.headless)
        if not str(page.url or "").startswith(self.url.rstrip("/")):
            page.goto(self.url, wait_until="domcontentloaded", timeout=30_000)
        block = self._wait_composer_ready(page, timeout_sec=6.0)
        if block:
            self._save_session_meta("needs_login", block)
            return False, block
        self._save_session_meta("ok", "authenticated")
        return True, f"authenticated @ {self.url}"

    def login_interactive(self) -> None:
        if self.driver == "ego":
            self._ego_login_interactive()
            return
        self._require_url()
        self.close()
        page = self._ensure_browser(headless=False)
        page.goto(self.url, wait_until="domcontentloaded", timeout=60_000)
        print(f"[login] Opened {self.url} with persistent profile: {self.profile_dir}")
        print("[login] Sign in manually (Google / Kakao / ID+PW / 2FA). Waiting until chat composer is ready...")
        deadline = time.monotonic() + 300.0
        while time.monotonic() < deadline:
            if page.is_closed():
                raise NeedsLoginError("Browser window closed before login completed")
            if (
                self._detect_auth_or_gate_block(page) is None
                and self._first_visible(page, self.login_selectors) is None
            ):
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
            if block and ("Login redirect" in block or "Human verification" in block or "Login screen" in block):
                self._save_session_meta("needs_login", block)
                raise NeedsLoginError(block, f"Run --login for {self.name}")

            current = self._extract_responses(page)
            candidate = ""
            if len(current) > before_count:
                candidate = "\n\n".join(x for x in current[before_count:] if x.strip()).strip()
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
        if self.driver == "ego":
            return self._ego_handle_turn(turn, on_progress=on_progress)

        page = self._ensure_browser(headless=self.headless)
        if not str(page.url or "").startswith(self.url.rstrip("/")):
            page.goto(self.url, wait_until="domcontentloaded", timeout=30_000)

        block = self._wait_composer_ready(page, timeout_sec=5.0)
        if block and "Chat composer not found" in block:
            # Stale SPA tab after long idle — reload once and re-check before declaring needs_login.
            try:
                page.goto(self.url, wait_until="domcontentloaded", timeout=30_000)
                block = self._wait_composer_ready(page, timeout_sec=8.0)
            except Exception:
                pass
        if block:
            self._save_session_meta("needs_login", block)
            raise NeedsLoginError(block, f"Run --login for {self.name}")

        before = self._extract_responses(page)
        prompt_text = self._format_prompt(turn)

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
