"""Regression & real-markup headless browser geometry tests for portrait/narrow desktop chat header."""

from __future__ import annotations

import json
import os
import re
import shutil
import subprocess
import tempfile
import unittest
from html.parser import HTMLParser
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
DASHBOARD_PATH = ROOT / "dashboard.html"


def _extract_styles(html: str) -> list[str]:
    return [m.group(1) for m in re.finditer(r"<style\b[^>]*>([\s\S]*?)</style>", html, re.IGNORECASE)]


def _extract_scripts(html: str) -> list[str]:
    return [m.group(1) for m in re.finditer(r"<script\b[^>]*>([\s\S]*?)</script>", html, re.IGNORECASE)]


def _extract_messenger_dialog_html(html: str) -> str:
    m = re.search(
        r'<dialog\s+id="messengerDialog"[^>]*>[\s\S]*?</dialog>',
        html,
        re.IGNORECASE,
    )
    if m is None:
        raise AssertionError('Could not find <dialog id="messengerDialog"> in dashboard.html')
    return m.group(0)


def _extract_balanced_block(css: str, header_pattern: str) -> str:
    m = re.search(header_pattern, css)
    if m is None:
        raise AssertionError(f"Could not find CSS block matching {header_pattern!r}")
    brace_start = css.index("{", m.start())
    depth = 0
    for i in range(brace_start, len(css)):
        ch = css[i]
        if ch == "{":
            depth += 1
        elif ch == "}":
            depth -= 1
            if depth == 0:
                return css[m.start() : i + 1]
    raise AssertionError(f"Unbalanced braces for CSS block matching {header_pattern!r}")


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


class _IdClassParser(HTMLParser):
    def __init__(self) -> None:
        super().__init__()
        self.attrs_by_id: dict[str, dict[str, str]] = {}

    def handle_starttag(self, tag: str, attrs: list[tuple[str, str | None]]) -> None:
        amap = {k.lower(): ("" if v is None else v) for k, v in attrs}
        if amap.get("id"):
            self.attrs_by_id[amap["id"]] = amap


class ChatHeaderPortraitStaticContractTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.html = DASHBOARD_PATH.read_text(encoding="utf-8")
        cls.styles = _extract_styles(cls.html)
        cls.css = "\n".join(cls.styles)
        cls.desktop_media_block = _extract_balanced_block(
            cls.css,
            r"@media\s*\(\s*min-width\s*:\s*761px\s*\)\s*\{",
        )
        cls.cq_980_block = _extract_balanced_block(
            cls.desktop_media_block,
            r"@container\s+ktm-main\s*\(\s*max-width\s*:\s*980px\s*\)\s*\{",
        )
        cls.cq_520_block = _extract_balanced_block(
            cls.desktop_media_block,
            r"@container\s+ktm-main\s*\(\s*max-width\s*:\s*520px\s*\)\s*\{",
        )
        parser = _IdClassParser()
        parser.feed(_extract_messenger_dialog_html(cls.html))
        cls.dialog_attrs = parser.attrs_by_id

    def test_desktop_responsive_rules_and_container_queries_scoped_to_min_width_761px(self) -> None:
        # Placed cleanly after @keyframes vcBtnPulse (L343) and before messenger @media(max-width:760px)
        idx_keyframes = self.css.index("@keyframes vcBtnPulse")
        idx_desktop = self.css.index(self.desktop_media_block)
        idx_mobile = self.css.index("@media(max-width:760px){\n dialog.kt-messenger[open]")
        self.assertLess(idx_keyframes, idx_desktop)
        self.assertLess(idx_desktop, idx_mobile)

        # Ensure container-type / @container ktm-main do NOT leak outside @media (min-width: 761px)
        css_without_desktop = self.css.replace(self.desktop_media_block, "", 1)
        self.assertNotIn("container-name:ktm-main", css_without_desktop)
        self.assertNotIn("@container ktm-main", css_without_desktop)

        # Desktop grid column fluid clamping + container declaration
        self.assertIn(
            "dialog.kt-messenger[open]{grid-template-columns:clamp(208px,27%,276px) minmax(0,1fr)}",
            self.desktop_media_block,
        )
        self.assertIn(
            ".ktm-main{container-type:inline-size;container-name:ktm-main}",
            self.desktop_media_block,
        )

        # Desktop safe flex-wrap & single-line title ellipsis
        self.assertIn(".ktm-head{flex-wrap:wrap;row-gap:4px}", self.desktop_media_block)
        self.assertIn(".ktm-head-left{flex:1 1 160px;min-width:min(160px,100%)}", self.desktop_media_block)
        self.assertIn(
            ".ktm-head-title{display:block;white-space:nowrap;overflow:hidden;text-overflow:ellipsis;flex-wrap:nowrap;max-width:100%}",
            self.desktop_media_block,
        )
        self.assertIn(
            ".ktm-head-title .kub-ico-slot{display:inline-flex;vertical-align:-2px;margin-right:6px}",
            self.desktop_media_block,
        )
        self.assertIn(".ktm-bot-relay-badge{flex-shrink:0}", self.desktop_media_block)
        self.assertIn(".ktm-head-acts{flex:0 1 auto;max-width:100%;margin-left:auto}", self.desktop_media_block)

    def test_container_query_980_and_520_contracts(self) -> None:
        # 2-row compact stack, degraded chip protection, WCAG 2.4.11 scroll-padding-inline-end, sticky close, focus outline, fillet suppression
        self.assertIn(".ktm-head{padding:8px 12px 0;gap:4px 8px}", self.cq_980_block)
        self.assertIn(".ktm-head-left{flex:1 1 100%;min-width:0;padding-bottom:4px}", self.cq_980_block)
        self.assertIn(".ktm-head-title{font-size:14px}", self.cq_980_block)
        self.assertIn(
            ".ktm-chips{flex-wrap:nowrap;overflow-x:auto;overflow-y:hidden;scrollbar-width:none;margin-top:4px}",
            self.cq_980_block,
        )
        self.assertIn(".ktm-chips::-webkit-scrollbar{display:none}", self.cq_980_block)
        self.assertIn(".ktm-chip,.ktm-degraded-chip{flex-shrink:0;white-space:nowrap}", self.cq_980_block)
        self.assertIn("scroll-padding-inline-end:40px", self.cq_980_block)
        self.assertIn("overflow-x:auto;overflow-y:hidden", self.cq_980_block)
        self.assertIn("width:100%;justify-content:flex-start", self.cq_980_block)
        self.assertIn(".ktm-head .ktm-head-acts button:focus-visible{outline-offset:-2px}", self.cq_980_block)
        self.assertIn(".ktm-head .ktm-head-acts .ktm-tab-fillet{display:none!important}", self.cq_980_block)
        self.assertIn("box-shadow:inset 0 -2px 0 var(--accent)", self.cq_980_block)
        self.assertIn(
            ".ktm-head .ktm-head-acts .ktm-close-btn{position:sticky;right:0;margin-left:auto;z-index:3;background:var(--kt-head-bg);box-shadow:-6px 0 8px -4px var(--kt-head-bg)}",
            self.cq_980_block,
        )

        # Ultra-narrow 520px rules
        self.assertIn(".ktm-head .ktm-head-acts button{padding:4px 6px 5px}", self.cq_520_block)
        self.assertIn(".ktm-head .ktm-head-acts button.ktm-icon-tab{padding:4px 6px 5px;min-width:28px}", self.cq_520_block)

        # Confirm #ktmClose carries .ktm-close-btn
        close_classes = set(self.dialog_attrs["ktmClose"].get("class", "").split())
        self.assertIn("ktm-close-btn", close_classes)

    def test_existing_literal_css_preserved_hover_guard_and_script_security(self) -> None:
        # Original desktop CSS lines remain untouched
        self.assertIn(".ktm-head{display:flex;align-items:flex-end;justify-content:space-between;gap:10px;padding:10px 16px 0;", self.css)
        self.assertIn(".ktm-head-left{min-width:0;flex:1;padding-bottom:10px}", self.css)
        self.assertIn(".ktm-head-acts{display:flex;align-items:flex-end;align-self:flex-end;gap:2px;flex-shrink:0}", self.css)

        # Zero .ktm-head-acts :hover rules outside @media (hover: hover)
        css_no_hover = re.sub(r"@media\s*\(\s*hover\s*:\s*hover\s*\)\s*\{(?:[^{}]|\{[^{}]*\})*\}", "", self.css)
        self.assertNotRegex(css_no_hover, r"\.ktm-head-acts[^\{]*:hover")

        # Zero unsafe DOM sinks
        for forbidden in ("innerHTML", "outerHTML", "insertAdjacentHTML", "eval(", "new Function"):
            self.assertNotIn(forbidden, self.html)

        # Exactly 2 <script> blocks passing node --check
        scripts = _extract_scripts(self.html)
        self.assertEqual(len(scripts), 2, f"Expected exactly 2 <script> blocks, found {len(scripts)}")
        node = shutil.which("node")
        if node is None:
            self.skipTest("node is required for script syntax verification")
        for idx, script in enumerate(scripts):
            with self.subTest(script_index=idx):
                with tempfile.NamedTemporaryFile("w", suffix=".js", encoding="utf-8", delete=True) as fh:
                    fh.write(script)
                    fh.flush()
                    proc = subprocess.run([node, "--check", fh.name], capture_output=True, text=True)
                    self.assertEqual(proc.returncode, 0, f"script[{idx}] failed node --check: {proc.stderr}")


_HARNESS_JS = r"""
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

const EVAL_SETUP_AND_MEASURE = (scenario) => `(() => {
  const dlg = document.getElementById('messengerDialog');
  if (!dlg.open) dlg.showModal();
  dlg.style.width = ${JSON.stringify(scenario.dialogWidth || '')};
  dlg.style.height = ${JSON.stringify(scenario.dialogHeight || '')};

  // Populate realistic task-room header markup using real DOM nodes
  const titleEl = document.getElementById('ktmRoomTitle');
  titleEl.classList.add('editable');
  titleEl.replaceChildren();
  const icoSlot = document.createElement('span');
  icoSlot.className = 'kub-ico-slot';
  icoSlot.setAttribute('data-kub-ico', 'board');
  icoSlot.setAttribute('aria-hidden', 'true');
  const svg = document.createElementNS('http://www.w3.org/2000/svg', 'svg');
  svg.setAttribute('class', 'kub-ico');
  svg.setAttribute('viewBox', '0 0 24 24');
  icoSlot.appendChild(svg);
  titleEl.appendChild(icoSlot);
  titleEl.appendChild(document.createTextNode('#5 업무 정리 및 배부'));

  const renameBtn = document.getElementById('ktmRenameBtn');
  renameBtn.hidden = false;
  const renameSlot = renameBtn.querySelector('.kub-ico-slot');
  if (renameSlot && !renameSlot.querySelector('svg')) {
    const rSvg = document.createElementNS('http://www.w3.org/2000/svg', 'svg');
    rSvg.setAttribute('class', 'kub-ico kub-ico--sm');
    rSvg.setAttribute('viewBox', '0 0 24 24');
    renameSlot.appendChild(rSvg);
  }

  const chips = document.getElementById('ktmChips');
  chips.replaceChildren();
  const members = [
    { name: 'Grok', degraded: false },
    { name: 'Muse', degraded: false },
    { name: 'OpenBot', degraded: true },
    { name: 'Hermes', degraded: false },
    { name: 'Claude', degraded: false },
  ];
  for (const m of members) {
    const sp = document.createElement('span');
    sp.className = m.degraded ? 'ktm-chip ktm-degraded-chip' : 'ktm-chip';
    const dot = document.createElement('i');
    dot.style.background = m.degraded ? 'var(--amber)' : 'var(--live-dot)';
    sp.appendChild(dot);
    sp.appendChild(document.createTextNode(m.degraded ? (m.name + ' · API 끊김') : m.name));
    chips.appendChild(sp);
  }

  // Unhide all 13 task-room header action buttons
  const taskRoomIds = [
    'ktmNextUnreadBtn',
    'ktmTaskBoardBtn',
    'ktmAutoReadBtn',
    'ktmSummarizeBtn',
    'ktmInviteBtn',
    'ktmReactionFilterBtn',
    'ktmBookmarksBtn',
    'ktmGalleryBtn',
    'ktmSplitBtn',
    'ktmDensityBtn',
    'ktmSoundBtn',
    'ktmRoomSearchToggle',
    'ktmClose',
  ];
  for (const btn of document.querySelectorAll('.ktm-head-acts > button, .ktm-head-acts > div')) {
    btn.hidden = !taskRoomIds.includes(btn.id);
  }
  const nextLbl = document.getElementById('ktmNextUnreadLabel');
  if (nextLbl) nextLbl.textContent = '다음 확인: 오대표';
  const nextCnt = document.getElementById('ktmNextUnreadCount');
  if (nextCnt) nextCnt.textContent = '1';
  const taskLbl = document.querySelector('#ktmTaskBoardBtn .ktm-btn-lbl');
  if (taskLbl) taskLbl.textContent = '업무 #5 · 진행 중';

  // Mark one tab active for fillet verification
  const soundBtn = document.getElementById('ktmSoundBtn');
  soundBtn.setAttribute('aria-pressed', 'true');

  // Force layout
  const main = document.querySelector('.ktm-main');
  const head = document.querySelector('.ktm-head');
  const left = document.querySelector('.ktm-head-left');
  const acts = document.querySelector('.ktm-head-acts');
  const closeBtn = document.getElementById('ktmClose');
  const degChip = document.querySelector('.ktm-degraded-chip');
  const activeFillet = soundBtn.querySelector('.ktm-tab-fillet-l');

  acts.scrollLeft = 0;
  const r = el => {
    const b = el.getBoundingClientRect();
    return { left: b.left, right: b.right, top: b.top, bottom: b.bottom, width: b.width, height: b.height };
  };

  const base = {
    viewport: { w: window.innerWidth, h: window.innerHeight },
    dialog: r(dlg),
    main: r(main),
    head: r(head),
    left: r(left),
    title: r(titleEl),
    renameBtn: r(renameBtn),
    chips: r(chips),
    degChip: r(degChip),
    acts: r(acts),
    closeBtn: r(closeBtn),
    actsScrollWidth: acts.scrollWidth,
    actsClientWidth: acts.clientWidth,
    styles: {
      mainContainerType: getComputedStyle(main).containerType,
      chipsDisplay: getComputedStyle(chips).display,
      degChipWhiteSpace: getComputedStyle(degChip).whiteSpace,
      degChipFlexShrink: getComputedStyle(degChip).flexShrink,
      actsOverflowX: getComputedStyle(acts).overflowX,
      actsScrollPaddingInlineEnd: getComputedStyle(acts).scrollPaddingInlineEnd,
      closePosition: getComputedStyle(closeBtn).position,
      closeMinWidth: getComputedStyle(closeBtn).minWidth,
      activeFilletDisplay: getComputedStyle(activeFillet).display,
      activeFilletOpacity: getComputedStyle(activeFillet).opacity,
      titleWhiteSpace: getComputedStyle(titleEl).whiteSpace,
      titleTextOverflow: getComputedStyle(titleEl).textOverflow,
    },
  };

  // Test scrolling action strip keeps sticky #ktmClose inside .ktm-head right bound
  let closeAfterScroll = null;
  if (acts.scrollWidth > acts.clientWidth) {
    acts.scrollLeft = Math.min(120, acts.scrollWidth - acts.clientWidth);
    closeAfterScroll = r(closeBtn);
    acts.scrollLeft = 0;
  }
  base.closeAfterScroll = closeAfterScroll;

  // Test popovers render cleanly unclipped when unhidden
  const scanVisibleFixed = (root) => {
    const found = [];
    for (const el of root.querySelectorAll('*')) {
      if (el.hidden || el.closest('[hidden]')) continue;
      const cs = getComputedStyle(el);
      if (cs.display === 'none' || cs.visibility === 'hidden') continue;
      if (cs.position === 'fixed') {
        found.push({
          tag: el.tagName,
          id: el.id || null,
          className: typeof el.className === 'string' ? el.className : '',
          rect: r(el),
        });
      }
    }
    return found;
  };

  const popovers = {};
  const fixedDescendants = scanVisibleFixed(main);
  for (const pid of ['ktmBookmarksPopover', 'ktmApprovalsPopover', 'ktmComposerToolsPopover']) {
    const pop = document.getElementById(pid);
    pop.hidden = false;
    const pr = r(pop);
    const mr = r(main);
    const computedPosition = getComputedStyle(pop).position;
    popovers[pid] = {
      rect: pr,
      computedPosition,
      withinMainHoriz: pr.left >= mr.left - 1 && pr.right <= mr.right + 1,
      withinDialogVert: pr.top >= base.dialog.top - 1 && pr.bottom <= base.dialog.bottom + 1,
      withinViewport: pr.left >= 0 && pr.top >= 0 && pr.right <= window.innerWidth + 1 && pr.bottom <= window.innerHeight + 1,
    };
    if (computedPosition === 'fixed') {
      fixedDescendants.push({
        tag: pop.tagName,
        id: pop.id || null,
        className: typeof pop.className === 'string' ? pop.className : '',
        rect: pr,
      });
    }
    for (const f of scanVisibleFixed(pop)) {
      fixedDescendants.push(f);
    }
    pop.hidden = true;
  }
  base.popovers = popovers;
  base.fixedDescendants = fixedDescendants;
  return base;
})()`;

const SCENARIOS = [
  { name: 'portrait_desktop_1000x950', width: 1000, height: 950, mobile: false },
  { name: 'narrow_portrait_desktop_820x1100', width: 820, height: 1100, mobile: false },
  { name: 'resized_narrow_dialog_680x900_in_1440x1000', width: 1440, height: 1000, mobile: false, dialogWidth: '680px', dialogHeight: '900px' },
  { name: 'wide_desktop_1440x900_dialog_1320x820', width: 1440, height: 900, mobile: false, dialogWidth: '1320px', dialogHeight: '820px' },
  { name: 'mobile_390x844', width: 390, height: 844, mobile: true },
];

(async () => {
  const userDataDir = fs.mkdtempSync(path.join(os.tmpdir(), 'ktm-cdp-'));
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

    const results = {};
    for (const sc of SCENARIOS) {
      await cdp.send('Emulation.setDeviceMetricsOverride', {
        width: sc.width,
        height: sc.height,
        deviceScaleFactor: 1,
        mobile: sc.mobile,
      }, sessionId);

      await cdp.send('Page.navigate', { url: htmlUrl }, sessionId);
      // Wait for DOM ready + layout stabilization
      for (let i = 0; i < 40; i++) {
        const ready = await cdp.send('Runtime.evaluate', {
          expression: 'document.readyState === "complete" && !!document.getElementById("messengerDialog")',
          returnByValue: true,
        }, sessionId);
        if (ready.result && ready.result.value) break;
        await new Promise(r => setTimeout(r, 50));
      }

      const evalRes = await cdp.send('Runtime.evaluate', {
        expression: EVAL_SETUP_AND_MEASURE(sc),
        returnByValue: true,
      }, sessionId);
      if (evalRes.exceptionDetails) {
        throw new Error(`Scenario ${sc.name} failed: ` + JSON.stringify(evalRes.exceptionDetails));
      }
      results[sc.name] = evalRes.result.value;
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


class ChatHeaderPortraitBrowserGeometryTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        chrome = _find_chrome_binary()
        node = shutil.which("node")
        if chrome is None or node is None:
            reason = f"Headless browser geometry tests skipped (chrome={chrome!r}, node={node!r})"
            print(reason)
            raise unittest.SkipTest(reason)

        html = DASHBOARD_PATH.read_text(encoding="utf-8")
        styles = _extract_styles(html)
        dialog_html = _extract_messenger_dialog_html(html)

        doc = (
            "<!doctype html>\n"
            '<html lang="ko"><head><meta charset="utf-8">'
            '<meta name="viewport" content="width=device-width,initial-scale=1">'
            + "".join(f"<style>{s}</style>" for s in styles)
            + "</head><body>"
            + dialog_html
            + "</body></html>"
        )

        with tempfile.TemporaryDirectory(prefix="ktm_geom_") as tmp:
            html_path = Path(tmp) / "real_messenger.html"
            js_path = Path(tmp) / "run_cdp.js"
            html_path.write_text(doc, encoding="utf-8")
            js_path.write_text(_HARNESS_JS, encoding="utf-8")

            proc = subprocess.run(
                [node, str(js_path), chrome, str(html_path)],
                capture_output=True,
                text=True,
                timeout=45,
                check=False,
            )
        if proc.returncode != 0:
            raise AssertionError(
                f"Headless Chrome CDP geometry harness failed (rc={proc.returncode}):\n"
                f"STDOUT:\n{proc.stdout}\nSTDERR:\n{proc.stderr}"
            )
        cls.results = json.loads(proc.stdout)

    def _assert_compact_2row_invariants(self, r: dict, label: str) -> None:
        self.assertLessEqual(r["main"]["width"], 980.5, f"{label}: expected .ktm-main <= 980px, got {r['main']}")
        self.assertLessEqual(r["title"]["height"], 32.0, f"{label}: title wrapped vertically: {r['title']}")
        # On Ubuntu headless Chrome without macOS Korean fonts, the single-line uncrushed title
        # measures ~133.64px wide (vs ~148px on macOS and ~16px when crushed horizontally).
        self.assertGreaterEqual(r["title"]["width"], 100.0, f"{label}: title crushed horizontally: {r['title']}")
        self.assertGreater(r["renameBtn"]["width"], 0.0, f"{label}: #ktmRenameBtn invisible")
        self.assertGreater(r["renameBtn"]["height"], 0.0, f"{label}: #ktmRenameBtn zero height")
        self.assertLessEqual(r["renameBtn"]["right"], r["head"]["right"] + 1.0, f"{label}: #ktmRenameBtn overflowed header")
        self.assertLessEqual(r["head"]["height"], 115.0, f"{label}: header inflated: {r['head']}")

        # Zero vertical overlap between .ktm-head-left / .ktm-chips and .ktm-head-acts
        self.assertLessEqual(
            r["left"]["bottom"],
            r["acts"]["top"] + 1.0,
            f"{label}: .ktm-head-left overlapped .ktm-head-acts: left={r['left']} acts={r['acts']}",
        )
        self.assertLessEqual(
            r["chips"]["bottom"],
            r["acts"]["top"] + 1.0,
            f"{label}: .ktm-chips overlapped .ktm-head-acts: chips={r['chips']} acts={r['acts']}",
        )

        # Degraded chip never wraps or gets crushed
        self.assertEqual(r["styles"]["degChipWhiteSpace"], "nowrap")
        self.assertEqual(r["styles"]["degChipFlexShrink"], "0")
        self.assertLessEqual(r["degChip"]["height"], 28.0, f"{label}: degraded chip wrapped: {r['degChip']}")
        self.assertGreater(r["degChip"]["width"], 40.0, f"{label}: degraded chip crushed: {r['degChip']}")

        # WCAG 2.4.11 scroll-padding-inline-end & sticky #ktmClose inside .ktm-head right bound
        self.assertEqual(r["styles"]["actsScrollPaddingInlineEnd"], "40px")
        self.assertEqual(r["styles"]["closePosition"], "sticky")
        self.assertGreaterEqual(r["closeBtn"]["width"], 24.0)
        self.assertLessEqual(
            r["closeBtn"]["right"],
            r["head"]["right"] + 1.0,
            f"{label}: #ktmClose clipped past header right edge: close={r['closeBtn']} head={r['head']}",
        )
        self.assertGreaterEqual(r["closeBtn"]["left"], r["head"]["left"] - 1.0)
        if r["closeAfterScroll"] is not None:
            self.assertLessEqual(
                r["closeAfterScroll"]["right"],
                r["head"]["right"] + 1.0,
                f"{label}: sticky #ktmClose moved outside header after scroll",
            )
            self.assertGreaterEqual(r["closeAfterScroll"]["left"], r["head"]["left"] - 1.0)

        # Fillets suppressed in scrollable compact mode
        self.assertEqual(r["styles"]["activeFilletDisplay"], "none")

    def _assert_popovers_unclipped(self, r: dict, label: str) -> None:
        self.assertEqual(
            r["fixedDescendants"],
            [],
            f"{label}: unexpected position:fixed descendants inside .ktm-main (would be trapped by container-type:inline-size): {r['fixedDescendants']}",
        )
        for pid in ("ktmBookmarksPopover", "ktmApprovalsPopover", "ktmComposerToolsPopover"):
            with self.subTest(label=label, popover=pid):
                pop = r["popovers"][pid]
                self.assertEqual(
                    pop["computedPosition"],
                    "absolute",
                    f"{label} {pid}: expected position:absolute (not fixed), got {pop}",
                )
                self.assertGreater(pop["rect"]["width"], 120.0, f"{label} {pid} collapsed: {pop}")
                self.assertGreater(pop["rect"]["height"], 30.0, f"{label} {pid} zero height: {pop}")
                self.assertTrue(pop["withinMainHoriz"], f"{label} {pid} clipped horizontally: {pop}")
                self.assertTrue(pop["withinDialogVert"], f"{label} {pid} clipped vertically: {pop}")
                self.assertTrue(pop["withinViewport"], f"{label} {pid} clipped by viewport: {pop}")

    def test_1_portrait_desktop_1000x950(self) -> None:
        r = self.results["portrait_desktop_1000x950"]
        self._assert_compact_2row_invariants(r, "portrait_desktop_1000x950")
        self._assert_popovers_unclipped(r, "portrait_desktop_1000x950")

    def test_2_narrow_portrait_desktop_820x1100(self) -> None:
        r = self.results["narrow_portrait_desktop_820x1100"]
        self._assert_compact_2row_invariants(r, "narrow_portrait_desktop_820x1100")

    def test_3_resized_narrow_dialog_680x900_in_wide_1440x1000_viewport(self) -> None:
        r = self.results["resized_narrow_dialog_680x900_in_1440x1000"]
        self.assertEqual(r["viewport"]["w"], 1440)
        self.assertLessEqual(r["main"]["width"], 520.0, f"Expected .ktm-main <= 520px, got {r['main']}")
        self._assert_compact_2row_invariants(r, "resized_narrow_dialog_680x900")
        # Proves @container ktm-main (max-width: 520px) fired inside 1440px viewport
        self.assertEqual(r["styles"]["closeMinWidth"], "28px")
        self._assert_popovers_unclipped(r, "resized_narrow_dialog_680x900")

    def test_4_wide_desktop_1440x900_dialog_1320x820_stays_single_row_with_fillets(self) -> None:
        r = self.results["wide_desktop_1440x900_dialog_1320x820"]
        self.assertGreater(r["main"]["width"], 980.0, f"Expected .ktm-main > 980px, got {r['main']}")
        self.assertLessEqual(r["title"]["height"], 32.0, f"Wide desktop title wrapped: {r['title']}")
        self.assertLessEqual(
            r["left"]["right"],
            r["acts"]["left"] + 1.0,
            f"Wide desktop should stay 1 single row: left={r['left']} acts={r['acts']}",
        )
        self.assertEqual(r["styles"]["actsOverflowX"], "visible")
        self.assertNotEqual(r["styles"]["activeFilletDisplay"], "none")
        self.assertEqual(r["styles"]["activeFilletOpacity"], "1")

    def test_5_mobile_390x844_zero_desktop_leakage(self) -> None:
        r = self.results["mobile_390x844"]
        self.assertEqual(r["styles"]["mainContainerType"], "normal")
        self.assertEqual(r["styles"]["chipsDisplay"], "none")
        self.assertLessEqual(r["title"]["height"], 32.0, f"Mobile title wrapped: {r['title']}")
        self.assertGreaterEqual(r["closeBtn"]["width"], 24.0)
        self.assertGreater(r["closeBtn"]["height"], 0.0)


if __name__ == "__main__":
    unittest.main()
