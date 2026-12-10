"""Unit, WCAG AA contrast, and headless Chrome CDP geometry/behavior tests for task card footer button groups."""

from __future__ import annotations

import json
import os
import re
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
DASHBOARD_PATH = ROOT / "dashboard.html"


def _extract_styles(html: str) -> list[str]:
    return [m.group(1) for m in re.finditer(r"<style\b[^>]*>([\s\S]*?)</style>", html, re.IGNORECASE)]


def _extract_scripts(html: str) -> list[str]:
    return [m.group(1) for m in re.finditer(r"<script\b[^>]*>([\s\S]*?)</script>", html, re.IGNORECASE)]


def _extract_balanced_js(src: str, anchor: str) -> str:
    idx = src.find(anchor)
    if idx < 0:
        raise AssertionError(f"Could not locate JS anchor: {anchor!r}")
    brace_start = (idx + len(anchor) - 1) if anchor.endswith("{") else src.index("{", idx)
    depth = 0
    in_str: str | None = None
    escaped = False
    for i in range(brace_start, len(src)):
        ch = src[i]
        if in_str is not None:
            if escaped:
                escaped = False
            elif ch == "\\":
                escaped = True
            elif ch == in_str:
                in_str = None
            continue
        if ch in ("'", '"', "`"):
            in_str = ch
        elif ch == "{":
            depth += 1
        elif ch == "}":
            depth -= 1
            if depth == 0:
                end = i + 1
                if end < len(src) and src[end] == ";":
                    end += 1
                return src[idx:end]
    raise AssertionError(f"Unbalanced braces starting from {anchor!r}")


def _parse_css_vars(css: str, selector_prefix: str) -> dict[str, str]:
    m = re.search(re.escape(selector_prefix) + r"\{([^}]*)\}", css)
    if m is None:
        raise AssertionError(f"Could not find CSS token block for {selector_prefix!r}")
    tokens: dict[str, str] = {}
    for pair in m.group(1).split(";"):
        if ":" not in pair:
            continue
        k, v = pair.split(":", 1)
        k = k.strip()
        if k.startswith("--"):
            tokens[k] = v.strip()
    return tokens


def _hex_to_rgb(hex_color: str) -> tuple[int, int, int]:
    h = hex_color.strip().lstrip("#")
    if len(h) == 3:
        h = "".join(c * 2 for c in h)
    if len(h) != 6:
        raise ValueError(f"Expected 6-digit hex color, got {hex_color!r}")
    return (int(h[0:2], 16), int(h[2:4], 16), int(h[4:6], 16))


def _mix_srgb(fg: tuple[int, int, int], bg: tuple[int, int, int], alpha: float) -> tuple[int, int, int]:
    return (
        round(fg[0] * alpha + bg[0] * (1.0 - alpha)),
        round(fg[1] * alpha + bg[1] * (1.0 - alpha)),
        round(fg[2] * alpha + bg[2] * (1.0 - alpha)),
    )


def _relative_luminance(rgb: tuple[int, int, int]) -> float:
    def _channel(c: int) -> float:
        s = c / 255.0
        return s / 12.92 if s <= 0.04045 else ((s + 0.055) / 1.055) ** 2.4

    r, g, b = rgb
    return 0.2126 * _channel(r) + 0.7152 * _channel(g) + 0.0722 * _channel(b)


def _contrast_ratio(rgb1: tuple[int, int, int], rgb2: tuple[int, int, int]) -> float:
    l1 = _relative_luminance(rgb1)
    l2 = _relative_luminance(rgb2)
    hi, lo = (l1, l2) if l1 >= l2 else (l2, l1)
    return (hi + 0.05) / (lo + 0.05)


def _find_chrome_binary() -> str | None:
    env_bin = os.environ.get("CHROME_BIN") or os.environ.get("CHROMIUM_BIN")
    if env_bin and Path(env_bin).is_file():
        return env_bin
    candidates = [
        "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome",
        "/Applications/Chromium.app/Contents/MacOS/Chromium",
        "/Applications/Microsoft Edge.app/Contents/MacOS/Microsoft Edge",
        shutil.which("google-chrome"),
        shutil.which("google-chrome-stable"),
        shutil.which("chromium"),
        shutil.which("chromium-browser"),
    ]
    for cand in candidates:
        if cand and Path(cand).is_file():
            return str(cand)
    return None


class TaskCardFooterStaticContractTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.html = DASHBOARD_PATH.read_text(encoding="utf-8")
        cls.styles = _extract_styles(cls.html)
        cls.css = "\n".join(cls.styles)
        cls.scripts = _extract_scripts(cls.html)
        cls.main_js = cls.scripts[1]
        cls.create_card_js = _extract_balanced_js(cls.main_js, "const createBoardCard = tk => {")
        cls.kub_icons_js = _extract_balanced_js(cls.main_js, "const KUB_ICONS = {")
        # Extract the .task-acts CSS block (between .task-acts{ and .task-log{)
        m = re.search(r"(\.task-acts\{[\s\S]*?)(?=\n\.task-log\{)", cls.css)
        if m is None:
            raise AssertionError("Could not find .task-acts CSS section before .task-log")
        cls.task_acts_css = m.group(1)

    def test_three_functional_groups_aria_and_uniform_status_buttons(self) -> None:
        # Three functional group modifiers + role="group" + KO/EN aria-labels
        self.assertIn("grp.setAttribute('role', 'group')", self.create_card_js)
        self.assertIn("'task-act-group--comm', '대화 및 지시', 'Chat & Follow-up', '대화', 'Chat'", self.create_card_js)
        self.assertIn("'task-act-group--status', '상태 변경', 'Change status', '상태', 'Status'", self.create_card_js)
        self.assertIn("'task-act-group--manage', '업무 관리', 'Manage task'", self.create_card_js)
        self.assertIn("lbl.setAttribute('aria-hidden', 'true')", self.create_card_js)

        # Legacy .task-spacer completely removed from task-acts
        self.assertNotIn("task-spacer", self.task_acts_css)
        self.assertNotIn("task-spacer", self.create_card_js)

        # Zero .primary on any status transition button (all share identical class)
        self.assertIn("const b = el('button', 'task-act-btn task-act-status-btn');", self.create_card_js)
        acts_start = self.create_card_js.index("const acts = el('div','task-acts');")
        acts_end = self.create_card_js.index("card.append(acts);", acts_start)
        acts_js = self.create_card_js[acts_start:acts_end]
        self.assertNotIn("'primary'", acts_js)
        self.assertNotIn('"primary"', acts_js)
        self.assertNotIn("el('button','danger'", acts_js)

        # Review orders 진행/In Progress BEFORE 완료/Done so 완료/Done sits consistently at right end
        idx_review_inprog = acts_js.index("moveBtn('refresh', t('진행','In Progress'), 'in_progress')")
        idx_review_done = acts_js.index("moveBtn('check', t('완료','Done'), 'done')", idx_review_inprog)
        self.assertLess(idx_review_inprog, idx_review_done)

        # goChat updates ONLY .kub-lbl textContent so SVG icon is never erased
        self.assertIn("const prevLabel = goChatLbl.textContent;", acts_js)
        self.assertIn("goChatLbl.textContent = t('여는 중…','Opening…');", acts_js)
        self.assertIn("goChatLbl.textContent = prevLabel;", acts_js)
        self.assertNotIn("goChat.textContent =", acts_js)

        # Exact click-ignore selector preserved verbatim
        self.assertIn(
            "if (ev.target.closest('button, input, label, a, summary, details, .task-acts, .task-followup-form, .task-select-cb')) return;",
            self.create_card_js,
        )

    def test_all_eight_kub_icons_present_in_kub_icons(self) -> None:
        required_keys = ("chat", "reply", "play", "eye", "check", "refresh", "edit", "trash")
        for key in required_keys:
            with self.subTest(icon=key):
                self.assertRegex(
                    self.kub_icons_js,
                    rf"(?:^|\s)(?:'{re.escape(key)}'|{re.escape(key)})\s*:",
                    f"Missing KUB_ICONS key {key!r}",
                )

    def test_css_craft_concentric_radii_hover_guard_reduced_motion_and_tokens(self) -> None:
        # Concentric radii: outer 9px = inner 6px + padding 2px + border 1px
        self.assertIn("padding:2px;border-radius:9px;border:1px solid var(--border-subtle)", self.task_acts_css)
        self.assertIn("border-radius:6px;border:1px solid transparent", self.task_acts_css)
        self.assertIn("flex-wrap:wrap", self.task_acts_css)
        self.assertIn("min-width:0;max-width:100%", self.task_acts_css)
        self.assertIn(".task-act-group--manage{margin-left:auto}", self.task_acts_css)

        # Named transition properties only — NEVER transition: all
        self.assertNotRegex(self.task_acts_css, r"transition\s*:\s*all\b")
        self.assertIn(
            "transition:background-color .14s ease-out,border-color .14s ease-out,color .14s ease-out",
            self.task_acts_css,
        )

        # Zero undefined variables (--card-bg, --danger-bg)
        self.assertNotIn("--card-bg", self.task_acts_css)
        self.assertNotIn("--danger-bg", self.task_acts_css)

        # Explicit :disabled and :focus-visible rules
        self.assertIn(".task-acts .task-act-btn:disabled{opacity:.55;cursor:not-allowed}", self.task_acts_css)
        self.assertIn(".task-acts .task-act-btn:focus-visible{outline:2px solid var(--cyan);outline-offset:-1px}", self.task_acts_css)

        # Light theme label & danger hover contrast wiring
        self.assertIn(':root[data-theme="light"] .task-act-label{color:#475569}', self.task_acts_css)
        self.assertIn(
            ':root[data-theme="light"] .task-acts .task-act-btn.task-act-danger:not(:disabled):hover{color:#be123c}',
            self.task_acts_css,
        )

        # All .task-act-btn :hover rules strictly inside @media (hover: hover)
        css_without_hover_media = re.sub(
            r"@media\s*\(\s*hover\s*:\s*hover\s*\)\s*\{(?:[^{}]|\{[^{}]*\})*\}",
            "",
            self.task_acts_css,
        )
        self.assertNotIn(":hover", css_without_hover_media)

        # Active scale gated inside @media (prefers-reduced-motion: no-preference)
        self.assertRegex(
            self.task_acts_css,
            r"@media\s*\(\s*prefers-reduced-motion\s*:\s*no-preference\s*\)\s*\{[^}]*\.task-acts\s+\.task-act-btn:not\(:disabled\):active\{transform:scale\(\.96\)\}",
        )

    def test_security_syntax_and_no_unintended_css_drift(self) -> None:
        # Zero unsafe DOM sinks
        for forbidden in ("innerHTML", "outerHTML", "insertAdjacentHTML", "eval(", "new Function"):
            self.assertNotIn(forbidden, self.html)

        # Chat header & mobile media queries remain intact
        self.assertIn(".ktm-head{display:flex;align-items:flex-end;justify-content:space-between;gap:10px;padding:10px 16px 0;", self.css)
        self.assertIn("@media(max-width:760px){\n dialog.kt-messenger[open]", self.css)

        # Both <script> blocks pass node --check
        self.assertEqual(len(self.scripts), 2, f"Expected 2 <script> blocks, found {len(self.scripts)}")
        node = shutil.which("node")
        self.assertIsNotNone(node, "node binary is required for syntax check")
        for idx, script in enumerate(self.scripts):
            with self.subTest(script_index=idx):
                with tempfile.NamedTemporaryFile("w", suffix=".js", encoding="utf-8", delete=True) as fh:
                    fh.write(script)
                    fh.flush()
                    proc = subprocess.run([node, "--check", fh.name], capture_output=True, text=True)
                    self.assertEqual(proc.returncode, 0, f"script[{idx}] failed node --check: {proc.stderr}")


class TaskCardFooterWCAGContrastTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        html = DASHBOARD_PATH.read_text(encoding="utf-8")
        css = "\n".join(_extract_styles(html))
        cls.dark = _parse_css_vars(css, ":root")
        cls.light = _parse_css_vars(css, ':root[data-theme="light"]')

    def test_dark_theme_wcag_aa_contrast(self) -> None:
        tray_bg = _hex_to_rgb(self.dark["--panel-card-head"])
        btn_hover_bg = _hex_to_rgb(self.dark["--btn-bg"])
        selected_bg = _hex_to_rgb(self.dark["--card-selected-bg"])
        text_fg = _hex_to_rgb(self.dark["--text"])
        label_fg = _hex_to_rgb("#94a3b8")
        rose = _hex_to_rgb(self.dark["--rose"])
        danger_hover_bg = _mix_srgb(rose, tray_bg, 0.12)

        self.assertGreaterEqual(_contrast_ratio(label_fg, tray_bg), 4.5)
        self.assertGreaterEqual(_contrast_ratio(text_fg, tray_bg), 4.5)
        self.assertGreaterEqual(_contrast_ratio(text_fg, btn_hover_bg), 4.5)
        self.assertGreaterEqual(_contrast_ratio(text_fg, selected_bg), 4.5)
        self.assertGreaterEqual(_contrast_ratio(rose, danger_hover_bg), 4.5)

    def test_light_theme_wcag_aa_contrast(self) -> None:
        tray_bg = _hex_to_rgb(self.light["--panel-card-head"])
        btn_hover_bg = _hex_to_rgb(self.light["--btn-bg"])
        selected_bg = _hex_to_rgb(self.light["--card-selected-bg"])
        text_fg = _hex_to_rgb(self.light["--text"])
        label_fg = _hex_to_rgb("#475569")
        rose = _hex_to_rgb(self.light["--rose"])
        danger_hover_fg = _hex_to_rgb("#be123c")
        danger_hover_bg = _mix_srgb(rose, tray_bg, 0.12)

        self.assertGreaterEqual(_contrast_ratio(label_fg, tray_bg), 4.5)
        self.assertGreaterEqual(_contrast_ratio(text_fg, tray_bg), 4.5)
        self.assertGreaterEqual(_contrast_ratio(text_fg, btn_hover_bg), 4.5)
        self.assertGreaterEqual(_contrast_ratio(text_fg, selected_bg), 4.5)
        self.assertGreaterEqual(_contrast_ratio(danger_hover_fg, danger_hover_bg), 4.5)


_CDP_HARNESS_JS = r"""
const { spawn } = require('child_process');
const fs = require('fs');
const os = require('os');
const path = require('path');

const chromeBin = process.argv[2];
const htmlPath = process.argv[3];
const htmlUrl = 'file://' + encodeURI(htmlPath);

function launchChrome(userDataDir) {
  return new Promise((resolve, reject) => {
    const args = [
      '--headless=new',
      '--disable-gpu',
      '--no-first-run',
      '--no-default-browser-check',
      '--disable-extensions',
      '--disable-background-networking',
      '--remote-debugging-port=0',
      `--user-data-dir=${userDataDir}`,
      'about:blank',
    ];
    if (process.platform === 'linux') args.push('--no-sandbox');
    const proc = spawn(chromeBin, args, { stdio: ['ignore', 'pipe', 'pipe'] });
    let stderr = '';
    const timer = setTimeout(() => {
      try { proc.kill('SIGKILL'); } catch {}
      reject(new Error('Chrome startup timed out. stderr=' + stderr));
    }, 15000);
    proc.stderr.on('data', chunk => {
      stderr += chunk.toString('utf8');
      const m = stderr.match(/DevTools listening on (ws:\/\/[^\s]+)/);
      if (m) {
        clearTimeout(timer);
        resolve({ proc, wsBrowserUrl: m[1] });
      }
    });
    proc.on('exit', code => {
      clearTimeout(timer);
      reject(new Error('Chrome exited early code=' + code + ' stderr=' + stderr));
    });
  });
}

class CDP {
  constructor(ws) {
    this.ws = ws;
    this.id = 0;
    this.pending = new Map();
    ws.addEventListener('message', ev => {
      const msg = JSON.parse(typeof ev.data === 'string' ? ev.data : ev.data.toString('utf8'));
      if (msg.id && this.pending.has(msg.id)) {
        const { resolve, reject } = this.pending.get(msg.id);
        this.pending.delete(msg.id);
        if (msg.error) reject(new Error(JSON.stringify(msg.error)));
        else resolve(msg.result);
      }
    });
  }
  send(method, params = {}, sessionId = undefined) {
    const id = ++this.id;
    const payload = { id, method, params };
    if (sessionId) payload.sessionId = sessionId;
    return new Promise((resolve, reject) => {
      this.pending.set(id, { resolve, reject });
      this.ws.send(JSON.stringify(payload));
    });
  }
}

function connectWs(url) {
  return new Promise((resolve, reject) => {
    const ws = new WebSocket(url);
    ws.addEventListener('open', () => resolve(ws));
    ws.addEventListener('error', err => reject(new Error('WebSocket error: ' + err.message)));
  });
}

const CASES = [
  { theme: 'dark', lang: 'ko', cardContentWidth: 900 },
  { theme: 'dark', lang: 'en', cardContentWidth: 900 },
  { theme: 'light', lang: 'ko', cardContentWidth: 900 },
  { theme: 'light', lang: 'en', cardContentWidth: 900 },
  { theme: 'dark', lang: 'ko', cardContentWidth: 206 },
  { theme: 'dark', lang: 'en', cardContentWidth: 206 },
  { theme: 'light', lang: 'ko', cardContentWidth: 206 },
  { theme: 'light', lang: 'en', cardContentWidth: 206 },
];

(async () => {
  const userDataDir = fs.mkdtempSync(path.join(os.tmpdir(), 'task-footer-cdp-'));
  let proc = null;
  try {
    const launched = await launchChrome(userDataDir);
    proc = launched.proc;
    const ws = await connectWs(launched.wsBrowserUrl);
    const cdp = new CDP(ws);

    const { targetId } = await cdp.send('Target.createTarget', { url: 'about:blank' });
    const { sessionId } = await cdp.send('Target.attachToTarget', { targetId, flatten: true });
    await cdp.send('Page.enable', {}, sessionId);
    await cdp.send('Runtime.enable', {}, sessionId);
    await cdp.send('DOM.enable', {}, sessionId);
    await cdp.send('CSS.enable', {}, sessionId);

    await cdp.send('Emulation.setDeviceMetricsOverride', {
      width: 1280,
      height: 1200,
      deviceScaleFactor: 1,
      mobile: false,
    }, sessionId);

    await cdp.send('Page.navigate', { url: htmlUrl }, sessionId);
    for (let i = 0; i < 40; i++) {
      const ready = await cdp.send('Runtime.evaluate', {
        expression: 'document.readyState === "complete" && typeof window.__renderSuite === "function"',
        returnByValue: true,
      }, sessionId);
      if (ready.result && ready.result.value) break;
      await new Promise(r => setTimeout(r, 50));
    }

    const results = { cases: {}, hoverChecks: {}, goChatChecks: {} };

    for (const c of CASES) {
      const key = `${c.theme}_${c.lang}_${c.cardContentWidth}`;
      const evalRes = await cdp.send('Runtime.evaluate', {
        expression: `window.__renderSuite(${JSON.stringify(c)})`,
        returnByValue: true,
      }, sessionId);
      if (evalRes.exceptionDetails) {
        throw new Error(`Case ${key} failed: ` + JSON.stringify(evalRes.exceptionDetails));
      }
      results.cases[key] = evalRes.result.value;
    }

    // Verify async goChat loading & SVG icon preservation in both KO and EN
    for (const lang of ['ko', 'en']) {
      const evalRes = await cdp.send('Runtime.evaluate', {
        expression: `window.__testGoChatAsync(${JSON.stringify(lang)})`,
        awaitPromise: true,
        returnByValue: true,
      }, sessionId);
      if (evalRes.exceptionDetails) {
        throw new Error(`goChat async (${lang}) failed: ` + JSON.stringify(evalRes.exceptionDetails));
      }
      results.goChatChecks[lang] = evalRes.result.value;
    }

    // Verify hover behavior: touch (hover: none) vs desktop (hover: hover) in dark & light themes
    for (const theme of ['dark', 'light']) {
      await cdp.send('Runtime.evaluate', {
        expression: `window.__renderSuite({ theme: ${JSON.stringify(theme)}, lang: 'en', cardContentWidth: 900 })`,
        returnByValue: true,
      }, sessionId);

      const { root } = await cdp.send('DOM.getDocument', { depth: -1 }, sessionId);
      const statusBtnNode = await cdp.send('DOM.querySelector', {
        nodeId: root.nodeId,
        selector: '#card-in_progress .task-act-group--status .task-act-status-btn',
      }, sessionId);
      const dangerBtnNode = await cdp.send('DOM.querySelector', {
        nodeId: root.nodeId,
        selector: '#card-in_progress .task-act-group--manage .task-act-danger',
      }, sessionId);

      // 1) Touch emulation: mobile + touch enabled -> (hover: hover) is false, forced :hover MUST keep transparent border/bg (no cyan leakage)
      await cdp.send('Emulation.setDeviceMetricsOverride', {
        width: 390,
        height: 844,
        deviceScaleFactor: 2,
        mobile: true,
      }, sessionId);
      await cdp.send('Emulation.setTouchEmulationEnabled', {
        enabled: true,
        maxTouchPoints: 5,
      }, sessionId);
      await cdp.send('CSS.forcePseudoState', {
        nodeId: statusBtnNode.nodeId,
        forcedPseudoClasses: ['hover'],
      }, sessionId);
      await new Promise(r => setTimeout(r, 220));
      const touchStyle = await cdp.send('Runtime.evaluate', {
        expression: `(() => {
          const b = document.querySelector('#card-in_progress .task-act-group--status .task-act-status-btn');
          const cs = getComputedStyle(b);
          return {
            matchesHover: window.matchMedia('(hover: hover)').matches,
            bg: cs.backgroundColor,
            border: cs.borderTopColor,
            color: cs.color,
          };
        })()`,
        returnByValue: true,
      }, sessionId);

      // 2) Desktop emulation: mobile=false + touch disabled -> enable desktop hover via CDP where supported;
      //    also inspect parsed @media (hover: hover) CSSOM rules + live resolved CSS variables so Ubuntu
      //    headless Chrome without a physical mouse (where (hover: hover) stays false) still verifies exact RGB tokens.
      await cdp.send('Emulation.setTouchEmulationEnabled', { enabled: false }, sessionId);
      try {
        await cdp.send('Emulation.setEmitTouchEventsForMouse', { enabled: false }, sessionId);
      } catch {}
      await cdp.send('Emulation.setDeviceMetricsOverride', {
        width: 1280,
        height: 1200,
        deviceScaleFactor: 1,
        mobile: false,
      }, sessionId);
      try {
        await cdp.send('Input.dispatchMouseEvent', {
          type: 'mouseMoved',
          x: 10,
          y: 10,
          pointerType: 'mouse',
        }, sessionId);
      } catch {}
      await cdp.send('CSS.forcePseudoState', {
        nodeId: statusBtnNode.nodeId,
        forcedPseudoClasses: ['hover'],
      }, sessionId);
      await cdp.send('CSS.forcePseudoState', {
        nodeId: dangerBtnNode.nodeId,
        forcedPseudoClasses: ['hover'],
      }, sessionId);
      await new Promise(r => setTimeout(r, 220));
      const desktopStyle = await cdp.send('Runtime.evaluate', {
        expression: `(() => {
          const sb = document.querySelector('#card-in_progress .task-act-group--status .task-act-status-btn');
          const db = document.querySelector('#card-in_progress .task-act-group--manage .task-act-danger');
          const scs = getComputedStyle(sb);
          const dcs = getComputedStyle(db);

          let statusBgDecl = '';
          let statusBorderDecl = '';
          let dangerColorDecl = '';
          let statusRuleMatched = false;
          let dangerRuleMatched = false;
          for (const sheet of Array.from(document.styleSheets)) {
            let rules;
            try { rules = sheet.cssRules; } catch { continue; }
            for (const rule of Array.from(rules)) {
              if (rule.type !== CSSRule.MEDIA_RULE) continue;
              const cond = (rule.conditionText || (rule.media && rule.media.mediaText) || '').replace(/\\s+/g, ' ').trim();
              if (!/^\\(\\s*hover\\s*:\\s*hover\\s*\\)$/i.test(cond)) continue;
              for (const inner of Array.from(rule.cssRules)) {
                if (inner.type !== CSSRule.STYLE_RULE) continue;
                const selectors = inner.selectorText.split(',').map(s => s.trim()).filter(Boolean);
                const matchesWithoutHover = (el) => selectors.some(sel => {
                  if (!sel.includes(':hover')) return false;
                  const baseSel = sel.replace(/:hover\\b/g, '');
                  try { return el.matches(baseSel); } catch { return false; }
                });
                if (matchesWithoutHover(sb)) {
                  const bg = inner.style.getPropertyValue('background-color').trim() || inner.style.getPropertyValue('background').trim();
                  const bd = inner.style.getPropertyValue('border-top-color').trim() || inner.style.getPropertyValue('border-color').trim();
                  if (bg) statusBgDecl = bg;
                  if (bd) statusBorderDecl = bd;
                  if (bg || bd) statusRuleMatched = true;
                }
                if (matchesWithoutHover(db)) {
                  const col = inner.style.getPropertyValue('color').trim();
                  if (col) {
                    dangerColorDecl = col;
                    dangerRuleMatched = true;
                  }
                }
              }
            }
          }

          const probe = document.createElement('span');
          probe.style.display = 'inline-block';
          probe.style.border = '1px solid transparent';
          if (statusBgDecl) probe.style.background = statusBgDecl;
          if (statusBorderDecl) probe.style.borderColor = statusBorderDecl;
          if (dangerColorDecl) probe.style.color = dangerColorDecl;
          sb.parentElement.appendChild(probe);
          const pcs = getComputedStyle(probe);
          const resolvedHoverRules = {
            statusRuleMatched,
            dangerRuleMatched,
            statusBgDecl,
            statusBorderDecl,
            dangerColorDecl,
            status: { bg: pcs.backgroundColor, border: pcs.borderTopColor },
            danger: { color: pcs.color },
          };
          probe.remove();

          return {
            matchesHover: window.matchMedia('(hover: hover)').matches,
            status: { bg: scs.backgroundColor, border: scs.borderTopColor, color: scs.color },
            danger: { bg: dcs.backgroundColor, border: dcs.borderTopColor, color: dcs.color },
            resolvedHoverRules,
          };
        })()`,
        returnByValue: true,
      }, sessionId);

      // Clear forced states
      await cdp.send('CSS.forcePseudoState', { nodeId: statusBtnNode.nodeId, forcedPseudoClasses: [] }, sessionId);
      await cdp.send('CSS.forcePseudoState', { nodeId: dangerBtnNode.nodeId, forcedPseudoClasses: [] }, sessionId);

      results.hoverChecks[theme] = {
        touchHoverStatus: touchStyle.result.value,
        desktopMatchesHover: desktopStyle.result.value.matchesHover,
        desktopHoverStatus: desktopStyle.result.value.status,
        desktopHoverDanger: desktopStyle.result.value.danger,
        resolvedHoverRules: desktopStyle.result.value.resolvedHoverRules,
      };
    }

    ws.close();
    console.log(JSON.stringify(results));
  } finally {
    if (proc) {
      try { proc.kill('SIGTERM'); } catch {}
      await new Promise(r => setTimeout(r, 150));
      try { proc.kill('SIGKILL'); } catch {}
    }
    try { fs.rmSync(userDataDir, { recursive: true, force: true }); } catch {}
  }
})().catch(err => {
  console.error(err && err.stack ? err.stack : String(err));
  process.exit(1);
});
"""


def _build_browser_test_html() -> str:
    html = DASHBOARD_PATH.read_text(encoding="utf-8")
    styles = _extract_styles(html)
    main_js = _extract_scripts(html)[1]
    kub_icons_js = _extract_balanced_js(main_js, "const KUB_ICONS = {")
    kub_aliases_js = _extract_balanced_js(main_js, "const KUB_ICON_ALIASES = {")
    create_icon_js = _extract_balanced_js(main_js, "function createKubaiIcon(name, opts = {}) {")
    create_card_js = _extract_balanced_js(main_js, "const createBoardCard = tk => {")

    runner_js = f"""
const text = v => (v == null ? '' : String(v));
function el(tag, className, content) {{
  const node = document.createElement(tag);
  if (className) node.className = className;
  if (content != null) node.textContent = text(content);
  return node;
}}
const KUB_SVG_NS = 'http://www.w3.org/2000/svg';
{kub_icons_js}
{kub_aliases_js}
{create_icon_js}

let __lang = 'ko';
const t = (ko, en) => (__lang === 'en' ? en : ko);
const $ = id => document.getElementById(id);
const selectedTaskIds = {{ has: () => false, setSelected: () => {{}} }};
let draggedTaskId = null;
let lastDragEndAt = 0;
let openFollowupTaskId = null;
let activeRoomId = 'all';
let focusedFollowup = null;
const expandedTaskLogs = new Set();
const boardGroupBy = 'status';
const peerById = new Map([['bot-1', {{ id: 'bot-1', name: 'OpenBot' }}]]);
const peerActivity = () => ({{ state: 'idle' }});
const colorForEndpoint = () => '#2dd4bf';
const displayName = id => (id === 'bot-1' ? 'OpenBot' : id);
const relative = () => '1m';
const localHourMinute = () => '12:00';
const parseMarkdownChecklist = () => ({{ total: 0, done: 0 }});
const isTaskRoomId = id => String(id).startsWith('task:');
const openMessengerRoom = () => {{}};
const jumpToMessageBubble = () => {{}};
const showToast = () => {{}};
const openTaskInspector = () => {{}};
const openTaskDialog = () => {{}};
const renderBoard = () => {{}};
const renderBoardBulkBar = () => {{}};
const adjacentBoardStatus = () => null;
const moveTaskStatus = async () => {{}};
const mePeer = () => ({{ id: 'me' }});
let __apiResolver = null;
let api = async () => new Promise(resolve => {{ __apiResolver = resolve; }});
const refresh = async () => {{}};

{create_card_js}

const TASKS = [
  {{ key: 'queued', id: 101, status: 'queued', title: 'Queued task sample', assignees: ['bot-1'], responded: [], updates: [], room_id: '' }},
  {{ key: 'in_progress', id: 102, status: 'in_progress', title: 'In-progress task sample', assignees: ['bot-1'], responded: [], updates: [], room_id: 'task:102' }},
  {{ key: 'review', id: 103, status: 'review', title: 'Review task sample', assignees: ['bot-1'], responded: [], updates: [], room_id: 'task:103' }},
  {{ key: 'done', id: 104, status: 'done', title: 'Done task sample', assignees: ['bot-1'], responded: [], updates: [], room_id: 'task:104' }},
  {{ key: 'unassigned', id: 105, status: 'queued', title: 'Unassigned no-room task', assignees: [], responded: [], updates: [], room_id: '' }},
];

const rectObj = node => {{
  const b = node.getBoundingClientRect();
  return {{ left: b.left, right: b.right, top: b.top, bottom: b.bottom, width: b.width, height: b.height }};
}};

window.__renderSuite = function({{ theme, lang, cardContentWidth }}) {{
  __lang = lang;
  document.documentElement.lang = lang;
  if (theme === 'light') document.documentElement.dataset.theme = 'light';
  else delete document.documentElement.dataset.theme;

  const host = document.getElementById('host');
  host.replaceChildren();

  // .board-col has 1px border (2px) + .board-col-body 10px padding (20px) + .task-card 1px border (2px) + 12px horiz padding (24px) = 48px chrome around card content box
  const colOuterWidth = cardContentWidth + 48;
  const col = el('section', 'board-col');
  col.style.width = colOuterWidth + 'px';
  const body = el('div', 'board-col-body');
  col.append(body);
  host.append(col);

  const out = {{ col: rectObj(col), colScrollWidth: col.scrollWidth, colClientWidth: col.clientWidth, cards: {{}} }};

  for (const tk of TASKS) {{
    const card = createBoardCard(tk);
    card.id = 'card-' + tk.key;
    body.append(card);
  }}

  for (const tk of TASKS) {{
    const card = document.getElementById('card-' + tk.key);
    const acts = card.querySelector('.task-acts');
    const cardCs = getComputedStyle(card);
    const cardRect = rectObj(card);
    const padL = parseFloat(cardCs.paddingLeft) + parseFloat(cardCs.borderLeftWidth);
    const padR = parseFloat(cardCs.paddingRight) + parseFloat(cardCs.borderRightWidth);
    const contentLeft = cardRect.left + padL;
    const contentRight = cardRect.right - padR;

    const groups = [];
    for (const grp of acts.querySelectorAll('.task-act-group')) {{
      const gcs = getComputedStyle(grp);
      const lbl = grp.querySelector('.task-act-label');
      const btns = [];
      for (const b of grp.querySelectorAll('button')) {{
        const bcs = getComputedStyle(b);
        const svg = b.querySelector('svg.kub-ico');
        const lblSpan = b.querySelector('.kub-lbl');
        btns.push({{
          classes: Array.from(b.classList),
          text: lblSpan ? lblSpan.textContent : b.textContent,
          ariaLabel: b.getAttribute('aria-label'),
          ariaPressed: b.getAttribute('aria-pressed'),
          hasSvg: Boolean(svg),
          svgRect: svg ? rectObj(svg) : null,
          rect: rectObj(b),
          style: {{
            bg: bcs.backgroundColor,
            border: bcs.borderTopColor,
            color: bcs.color,
            radius: bcs.borderTopLeftRadius,
          }},
        }});
      }}
      groups.push({{
        classes: Array.from(grp.classList),
        role: grp.getAttribute('role'),
        ariaLabel: grp.getAttribute('aria-label'),
        labelText: lbl ? lbl.textContent : null,
        labelAriaHidden: lbl ? lbl.getAttribute('aria-hidden') : null,
        rect: rectObj(grp),
        style: {{
          radius: gcs.borderTopLeftRadius,
          paddingTop: gcs.paddingTop,
          borderTopWidth: gcs.borderTopWidth,
          bg: gcs.backgroundColor,
        }},
        buttons: btns,
      }});
    }}

    out.cards[tk.key] = {{
      contentWidth: contentRight - contentLeft,
      contentLeft,
      contentRight,
      actsRect: rectObj(acts),
      actsScrollWidth: acts.scrollWidth,
      actsClientWidth: acts.clientWidth,
      groups,
    }};
  }}
  return out;
}};

window.__testGoChatAsync = async function(lang) {{
  window.__renderSuite({{ theme: 'dark', lang, cardContentWidth: 900 }});
  const card = document.getElementById('card-queued');
  const goChat = card.querySelector('.task-act-group--comm .task-act-btn');
  const before = {{
    disabled: goChat.disabled,
    label: goChat.querySelector('.kub-lbl').textContent,
    hasSvg: Boolean(goChat.querySelector('svg.kub-ico')),
  }};
  __apiResolver = null;
  goChat.click();
  await new Promise(r => setTimeout(r, 15));
  const svgDuring = goChat.querySelector('svg.kub-ico');
  const during = {{
    disabled: goChat.disabled,
    label: goChat.querySelector('.kub-lbl').textContent,
    hasSvg: Boolean(svgDuring),
    svgRect: svgDuring ? rectObj(svgDuring) : null,
  }};
  if (__apiResolver) __apiResolver({{ room_id: 'task:101' }});
  await new Promise(r => setTimeout(r, 25));
  const svgAfter = goChat.querySelector('svg.kub-ico');
  const after = {{
    disabled: goChat.disabled,
    label: goChat.querySelector('.kub-lbl').textContent,
    hasSvg: Boolean(svgAfter),
    svgRect: svgAfter ? rectObj(svgAfter) : null,
  }};
  return {{ before, during, after }};
}};
"""

    return (
        "<!doctype html>\n"
        '<html lang="ko"><head><meta charset="utf-8">'
        '<meta name="viewport" content="width=device-width,initial-scale=1">'
        + "".join(f"<style>{s}</style>" for s in styles)
        + "</head><body>"
        + '<div id="host" style="padding:16px"></div>'
        + f"<script>{runner_js}</script>"
        + "</body></html>"
    )


class TaskCardFooterBrowserGeometryTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        chrome = _find_chrome_binary()
        node = shutil.which("node")
        if chrome is None or node is None:
            raise AssertionError(f"Headless Chrome and node are required for CDP tests (chrome={chrome!r}, node={node!r})")

        doc = _build_browser_test_html()
        with tempfile.TemporaryDirectory(prefix="task_footer_geom_") as tmp:
            html_path = Path(tmp) / "task_footer_harness.html"
            js_path = Path(tmp) / "run_cdp.js"
            html_path.write_text(doc, encoding="utf-8")
            js_path.write_text(_CDP_HARNESS_JS, encoding="utf-8")

            proc = subprocess.run(
                [node, str(js_path), chrome, str(html_path)],
                capture_output=True,
                text=True,
                timeout=45,
                check=False,
            )
        if proc.returncode != 0:
            raise AssertionError(
                f"Headless Chrome CDP harness failed (rc={proc.returncode}):\n"
                f"STDOUT:\n{proc.stdout}\nSTDERR:\n{proc.stderr}"
            )
        cls.results = json.loads(proc.stdout)

    def test_all_statuses_unassigned_uniform_status_tone_and_geometry(self) -> None:
        expected_labels = {
            "ko": {
                "comm_aria": "대화 및 지시",
                "comm_lbl": "대화",
                "status_aria": "상태 변경",
                "status_lbl": "상태",
                "manage_aria": "업무 관리",
                "statuses": {
                    "queued": ["시작", "완료"],
                    "in_progress": ["확인", "완료"],
                    "review": ["진행", "완료"],
                    "done": ["재오픈"],
                    "unassigned": ["시작", "완료"],
                },
            },
            "en": {
                "comm_aria": "Chat & Follow-up",
                "comm_lbl": "Chat",
                "status_aria": "Change status",
                "status_lbl": "Status",
                "manage_aria": "Manage task",
                "statuses": {
                    "queued": ["Start", "Done"],
                    "in_progress": ["Review", "Done"],
                    "review": ["In Progress", "Done"],
                    "done": ["Reopen"],
                    "unassigned": ["Start", "Done"],
                },
            },
        }

        for theme in ("dark", "light"):
            for lang in ("ko", "en"):
                exp = expected_labels[lang]
                for width in (900, 206):
                    case_key = f"{theme}_{lang}_{width}"
                    data = self.results["cases"][case_key]
                    with self.subTest(case=case_key):
                        self.assertLessEqual(
                            data["colScrollWidth"],
                            data["colClientWidth"] + 1,
                            f"{case_key}: .board-col overflowed horizontally",
                        )

                        for status_key in ("queued", "in_progress", "review", "done", "unassigned"):
                            card = data["cards"][status_key]
                            groups = card["groups"]
                            self.assertLessEqual(
                                card["actsScrollWidth"],
                                card["actsClientWidth"] + 1,
                                f"{case_key}/{status_key}: .task-acts overflowed horizontally",
                            )

                            # Zero clipping for every group and every button (critical at 206px EN!)
                            for grp in groups:
                                self.assertEqual(grp["role"], "group")
                                self.assertEqual(grp["style"]["radius"], "9px")
                                self.assertEqual(grp["style"]["paddingTop"], "2px")
                                self.assertEqual(grp["style"]["borderTopWidth"], "1px")
                                self.assertGreaterEqual(grp["rect"]["left"], card["contentLeft"] - 1.5)
                                self.assertLessEqual(grp["rect"]["right"], card["contentRight"] + 1.5)
                                for btn in grp["buttons"]:
                                    self.assertNotIn("primary", btn["classes"])
                                    self.assertNotIn("danger", btn["classes"])
                                    self.assertTrue(btn["hasSvg"], f"{case_key}/{status_key}: missing SVG icon")
                                    self.assertEqual(btn["style"]["radius"], "6px")
                                    self.assertGreater(btn["rect"]["width"], 0.0)
                                    self.assertGreaterEqual(btn["rect"]["height"], 25.5)
                                    self.assertGreaterEqual(btn["rect"]["left"], card["contentLeft"] - 1.5)
                                    self.assertLessEqual(btn["rect"]["right"], card["contentRight"] + 1.5)

                            if status_key == "unassigned":
                                # No comm group when unassigned + no room_id
                                self.assertEqual(len(groups), 2)
                                status_grp, manage_grp = groups
                                self.assertIn("task-act-group--status", status_grp["classes"])
                                self.assertIn("task-act-group--manage", manage_grp["classes"])
                                self.assertEqual(status_grp["ariaLabel"], exp["status_aria"])
                                self.assertEqual(manage_grp["ariaLabel"], exp["manage_aria"])
                                self.assertIsNone(manage_grp["labelText"])
                                # Manage group right-aligned
                                self.assertAlmostEqual(
                                    manage_grp["rect"]["right"],
                                    card["actsRect"]["right"],
                                    delta=2.0,
                                )
                                if width == 900:
                                    self.assertLess(status_grp["rect"]["right"], manage_grp["rect"]["left"])
                            else:
                                self.assertEqual(len(groups), 3)
                                comm_grp, status_grp, manage_grp = groups
                                self.assertIn("task-act-group--comm", comm_grp["classes"])
                                self.assertIn("task-act-group--status", status_grp["classes"])
                                self.assertIn("task-act-group--manage", manage_grp["classes"])

                                self.assertEqual(comm_grp["ariaLabel"], exp["comm_aria"])
                                self.assertEqual(comm_grp["labelText"], exp["comm_lbl"])
                                self.assertEqual(comm_grp["labelAriaHidden"], "true")

                                self.assertEqual(status_grp["ariaLabel"], exp["status_aria"])
                                self.assertEqual(status_grp["labelText"], exp["status_lbl"])
                                self.assertEqual(status_grp["labelAriaHidden"], "true")

                                self.assertEqual(manage_grp["ariaLabel"], exp["manage_aria"])
                                self.assertIsNone(manage_grp["labelText"])

                                if width == 900:
                                    # 3 distinct horizontally separated groups on one row
                                    self.assertAlmostEqual(comm_grp["rect"]["top"], status_grp["rect"]["top"], delta=2.0)
                                    self.assertAlmostEqual(status_grp["rect"]["top"], manage_grp["rect"]["top"], delta=2.0)
                                    self.assertLess(comm_grp["rect"]["right"], status_grp["rect"]["left"])
                                    self.assertLess(status_grp["rect"]["right"], manage_grp["rect"]["left"])
                                    self.assertAlmostEqual(
                                        manage_grp["rect"]["right"],
                                        card["actsRect"]["right"],
                                        delta=2.0,
                                    )

                            # Status button order & IDENTICAL resting tone across sibling status buttons
                            status_grp = groups[0] if status_key == "unassigned" else groups[1]
                            actual_texts = [b["text"] for b in status_grp["buttons"]]
                            self.assertEqual(actual_texts, exp["statuses"][status_key])
                            if len(status_grp["buttons"]) >= 2:
                                b0, b1 = status_grp["buttons"][0], status_grp["buttons"][1]
                                self.assertEqual(
                                    b0["style"]["bg"],
                                    b1["style"]["bg"],
                                    f"{case_key}/{status_key}: status buttons must share identical resting background",
                                )
                                self.assertEqual(
                                    b0["style"]["border"],
                                    b1["style"]["border"],
                                    f"{case_key}/{status_key}: status buttons must share identical resting border",
                                )
                                self.assertEqual(
                                    b0["style"]["color"],
                                    b1["style"]["color"],
                                    f"{case_key}/{status_key}: status buttons must share identical resting color",
                                )

                            # Manage group: Edit & Delete share identical neutral resting style
                            manage_grp = groups[-1]
                            self.assertEqual(len(manage_grp["buttons"]), 2)
                            edit_b, del_b = manage_grp["buttons"]
                            self.assertEqual(edit_b["style"]["bg"], del_b["style"]["bg"])
                            self.assertEqual(edit_b["style"]["border"], del_b["style"]["border"])
                            self.assertEqual(edit_b["style"]["color"], del_b["style"]["color"])

    def test_go_chat_preserves_svg_icon_during_async_loading_and_restore(self) -> None:
        expected = {
            "ko": ("주제 대화방", "여는 중…"),
            "en": ("Topic Chat", "Opening…"),
        }
        for lang, (rest_lbl, loading_lbl) in expected.items():
            chk = self.results["goChatChecks"][lang]
            with self.subTest(lang=lang):
                self.assertFalse(chk["before"]["disabled"])
                self.assertEqual(chk["before"]["label"], rest_lbl)
                self.assertTrue(chk["before"]["hasSvg"])

                self.assertTrue(chk["during"]["disabled"])
                self.assertEqual(chk["during"]["label"], loading_lbl)
                self.assertTrue(chk["during"]["hasSvg"], f"{lang}: SVG icon erased during Opening… state")
                self.assertGreater(chk["during"]["svgRect"]["width"], 0.0)

                self.assertFalse(chk["after"]["disabled"])
                self.assertEqual(chk["after"]["label"], rest_lbl)
                self.assertTrue(chk["after"]["hasSvg"], f"{lang}: SVG icon missing after restore")
                self.assertGreater(chk["after"]["svgRect"]["width"], 0.0)

    def test_touch_hover_suppression_and_desktop_hover_tokens(self) -> None:
        expected_themes = (
            ("dark", "rgb(20, 30, 45)", "rgb(38, 50, 72)", "rgb(251, 113, 133)"),
            # Light theme (Gate 1 R2 Advisor polish: #be123c = rgb(190, 18, 60) exceeds WCAG AA 4.5:1)
            ("light", "rgb(255, 255, 255)", "rgb(214, 224, 236)", "rgb(190, 18, 60)"),
        )
        for theme, exp_bg, exp_border, exp_danger_color in expected_themes:
            with self.subTest(theme=theme):
                data = self.results["hoverChecks"][theme]

                # Touch hover suppression ALWAYS runs and is asserted strictly
                self.assertFalse(data["touchHoverStatus"]["matchesHover"])
                self.assertEqual(data["touchHoverStatus"]["border"], "rgba(0, 0, 0, 0)")
                self.assertEqual(data["touchHoverStatus"]["bg"], "rgba(0, 0, 0, 0)")

                # Parsed @media (hover: hover) CSSOM rules + live resolved CSS variables ALWAYS verified
                resolved = data["resolvedHoverRules"]
                self.assertTrue(
                    resolved["statusRuleMatched"],
                    f"{theme}: missing @media (hover: hover) status hover rule",
                )
                self.assertTrue(
                    resolved["dangerRuleMatched"],
                    f"{theme}: missing @media (hover: hover) danger hover rule",
                )
                self.assertEqual(resolved["status"]["bg"], exp_bg)
                self.assertEqual(resolved["status"]["border"], exp_border)
                self.assertEqual(resolved["danger"]["color"], exp_danger_color)

                # Direct :hover computed styles asserted strictly whenever (hover: hover) matches (e.g. macOS);
                # Ubuntu headless Chrome with no physical mouse can report desktopMatchesHover === False.
                if data["desktopMatchesHover"]:
                    self.assertEqual(data["desktopHoverStatus"]["bg"], exp_bg)
                    self.assertEqual(data["desktopHoverStatus"]["border"], exp_border)
                    self.assertEqual(data["desktopHoverDanger"]["color"], exp_danger_color)


if __name__ == "__main__":
    unittest.main()
