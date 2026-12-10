"""Tests for seamless inverted-corner SVG tab header in dashboard.html."""

from __future__ import annotations

import json
import re
import shutil
import subprocess
import tempfile
import unittest
from html.parser import HTMLParser
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
DASHBOARD_PATH = ROOT / "dashboard.html"

FORBIDDEN_HEADER_EMOJIS = (
    "🔊",
    "🔔",
    "📞",
    "⏸",
    "📋",
    "✅",
    "⭐",
    "🗂",
    "◫",
    "☰",
    "🔇",
    "🔍",
    "×",
    "⚡",
    "🔕",
    "▶",
)

EXPECTED_HEADER_BUTTON_IDS = (
    "ktmNextUnreadBtn",
    "ktmTaskBoardBtn",
    "ktmAutoReadBtn",
    "ktmNotifyBtn",
    "ktmCallBtn",
    "ktmMuteBtn",
    "ktmSummarizeBtn",
    "ktmInviteBtn",
    "ktmDeleteRoomBtn",
    "ktmReactionFilterBtn",
    "ktmBookmarksBtn",
    "ktmGalleryBtn",
    "ktmSplitBtn",
    "ktmDensityBtn",
    "ktmSoundBtn",
    "ktmRoomSearchToggle",
    "ktmClose",
)

FILLET_BUTTON_IDS = (
    "ktmTaskBoardBtn",
    "ktmAutoReadBtn",
    "ktmNotifyBtn",
    "ktmCallBtn",
    "ktmMuteBtn",
    "ktmSummarizeBtn",
    "ktmInviteBtn",
    "ktmDeleteRoomBtn",
    "ktmReactionFilterBtn",
    "ktmBookmarksBtn",
    "ktmGalleryBtn",
    "ktmSplitBtn",
    "ktmDensityBtn",
    "ktmSoundBtn",
    "ktmRoomSearchToggle",
)


def _extract_scripts(html: str) -> list[str]:
    return [m.group(1) for m in re.finditer(r"<script\b[^>]*>([\s\S]*?)</script>", html, re.IGNORECASE)]


def _extract_head_acts_html(html: str) -> str:
    start = html.index('<div class="ktm-head-acts">')
    end = html.index("</header>", start)
    return html[start:end]


def _extract_style_css(html: str) -> str:
    m = re.search(r"<style>([\s\S]*?)</style>", html, re.IGNORECASE)
    assert m is not None
    return m.group(1)


def _parse_hex(color_str: str) -> tuple[int, int, int]:
    m = re.fullmatch(r"#([0-9a-f]{6})", color_str.strip().lower())
    if not m:
        raise AssertionError(f"Expected 6-digit #rrggbb color, got {color_str!r}")
    h = m.group(1)
    return (int(h[0:2], 16), int(h[2:4], 16), int(h[4:6], 16))


def _contrast(fg: tuple[int, int, int], bg: tuple[int, int, int]) -> float:
    def _lum(rgb: tuple[int, int, int]) -> float:
        def _c(v: int) -> float:
            s = v / 255.0
            return s / 12.92 if s <= 0.03928 else ((s + 0.055) / 1.055) ** 2.4

        return 0.2126 * _c(rgb[0]) + 0.7152 * _c(rgb[1]) + 0.0722 * _c(rgb[2])

    l1, l2 = _lum(fg), _lum(bg)
    return (max(l1, l2) + 0.05) / (min(l1, l2) + 0.05)


def _parse_root_vars(rule_body: str) -> dict[str, str]:
    return {
        m.group(1): m.group(2).strip()
        for m in re.finditer(r"(--[a-z0-9-]+)\s*:\s*([^;]+)", rule_body, re.IGNORECASE)
    }


def _run_node_json(js_body: str) -> dict:
    node = shutil.which("node")
    if node is None:
        raise unittest.SkipTest("node is required for JS behavior tests")
    with tempfile.NamedTemporaryFile("w", suffix=".js", encoding="utf-8", delete=True) as fh:
        fh.write(js_body)
        fh.flush()
        proc = subprocess.run([node, fh.name], capture_output=True, text=True, check=False)
    if proc.returncode != 0:
        raise AssertionError(f"Node execution failed (rc={proc.returncode}):\n{proc.stderr}")
    return json.loads(proc.stdout)


class _HeadActsParser(HTMLParser):
    def __init__(self) -> None:
        super().__init__()
        self.buttons: list[dict] = []
        self._cur_btn: dict | None = None

    def handle_starttag(self, tag: str, attrs: list[tuple[str, str | None]]) -> None:
        tag_l = tag.lower()
        amap = {k.lower(): ("" if v is None else v) for k, v in attrs}
        if tag_l == "button":
            self._cur_btn = {
                "attrs": amap,
                "svgs": [],
                "spans": [],
                "text": [],
            }
            self.buttons.append(self._cur_btn)
        elif self._cur_btn is not None:
            if tag_l == "svg":
                self._cur_btn["svgs"].append(amap)
            elif tag_l == "span":
                self._cur_btn["spans"].append(amap)

    def handle_endtag(self, tag: str) -> None:
        if tag.lower() == "button":
            self._cur_btn = None

    def handle_data(self, data: str) -> None:
        if self._cur_btn is not None and data.strip():
            self._cur_btn["text"].append(data.strip())


class ChatHeaderSvgTabsStaticTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.html = DASHBOARD_PATH.read_text(encoding="utf-8")
        cls.css = _extract_style_css(cls.html)
        cls.head_acts = _extract_head_acts_html(cls.html)
        parser = _HeadActsParser()
        parser.feed(cls.head_acts)
        cls.buttons = parser.buttons
        cls.buttons_by_id = {b["attrs"]["id"]: b for b in cls.buttons if b["attrs"].get("id")}

    def test_zero_emojis_and_uniform_currentcolor_svg_icons_in_head_acts(self) -> None:
        for emoji in FORBIDDEN_HEADER_EMOJIS:
            with self.subTest(emoji=emoji):
                self.assertNotIn(emoji, self.head_acts, f"Raw emoji {emoji!r} still present in .ktm-head-acts")

        self.assertNotRegex(
            self.head_acts,
            r'\b(?:fill|stroke)\s*=\s*"#[0-9a-fA-F]+"',
            "Hardcoded hex fill/stroke disallowed inside .ktm-head-acts SVGs",
        )

        for btn_id in EXPECTED_HEADER_BUTTON_IDS:
            with self.subTest(button_id=btn_id):
                self.assertIn(btn_id, self.buttons_by_id)
                btn = self.buttons_by_id[btn_id]
                ico_svgs = [s for s in btn["svgs"] if "ktm-ico" in s.get("class", "").split()]
                self.assertGreaterEqual(len(ico_svgs), 1, f"#{btn_id} must contain at least one .ktm-ico SVG")
                for svg in ico_svgs:
                    self.assertEqual(svg.get("viewbox"), "0 0 24 24")
                    self.assertEqual(svg.get("stroke"), "currentColor")
                    self.assertEqual(svg.get("fill"), "none")
                    self.assertEqual(svg.get("stroke-width"), "1.75")
                    self.assertEqual(svg.get("stroke-linecap"), "round")
                    self.assertEqual(svg.get("stroke-linejoin"), "round")
                    self.assertEqual(svg.get("aria-hidden"), "true")

        # Two-SVG icon swap buttons must each have both .ktm-ico-on and .ktm-ico-off
        for swap_id in ("ktmSoundBtn", "ktmNotifyBtn", "ktmMuteBtn"):
            with self.subTest(swap_button=swap_id):
                classes = [set(s.get("class", "").split()) for s in self.buttons_by_id[swap_id]["svgs"]]
                self.assertTrue(any("ktm-ico-on" in c for c in classes))
                self.assertTrue(any("ktm-ico-off" in c for c in classes))

    def test_explicit_aria_labels_and_preserved_aria_contracts(self) -> None:
        for btn_id in EXPECTED_HEADER_BUTTON_IDS:
            with self.subTest(button_id=btn_id):
                attrs = self.buttons_by_id[btn_id]["attrs"]
                self.assertTrue(attrs.get("aria-label", "").strip(), f"#{btn_id} missing explicit aria-label")

        self.assertEqual(self.buttons_by_id["ktmAutoReadBtn"]["attrs"].get("aria-pressed"), "false")
        self.assertEqual(self.buttons_by_id["ktmNotifyBtn"]["attrs"].get("aria-pressed"), "false")
        self.assertEqual(self.buttons_by_id["ktmMuteBtn"]["attrs"].get("aria-pressed"), "false")
        self.assertEqual(self.buttons_by_id["ktmSummarizeBtn"]["attrs"].get("aria-expanded"), "false")
        self.assertEqual(self.buttons_by_id["ktmSummarizeBtn"]["attrs"].get("aria-controls"), "ktmSummaryPanel")
        self.assertEqual(self.buttons_by_id["ktmReactionFilterBtn"]["attrs"].get("aria-pressed"), "false")
        self.assertEqual(self.buttons_by_id["ktmBookmarksBtn"]["attrs"].get("aria-expanded"), "false")
        self.assertEqual(self.buttons_by_id["ktmBookmarksBtn"]["attrs"].get("aria-controls"), "ktmBookmarksPopover")
        self.assertEqual(self.buttons_by_id["ktmGalleryBtn"]["attrs"].get("aria-expanded"), "false")
        self.assertEqual(self.buttons_by_id["ktmGalleryBtn"]["attrs"].get("aria-controls"), "ktmGalleryDrawer")
        self.assertEqual(self.buttons_by_id["ktmSplitBtn"]["attrs"].get("aria-pressed"), "false")
        self.assertEqual(self.buttons_by_id["ktmSplitBtn"]["attrs"].get("aria-controls"), "ktmSplitPane")
        self.assertEqual(self.buttons_by_id["ktmDensityBtn"]["attrs"].get("aria-pressed"), "false")
        self.assertEqual(self.buttons_by_id["ktmSoundBtn"]["attrs"].get("aria-pressed"), "false")
        self.assertEqual(self.buttons_by_id["ktmRoomSearchToggle"]["attrs"].get("aria-expanded"), "false")
        self.assertEqual(self.buttons_by_id["ktmRoomSearchToggle"]["attrs"].get("aria-controls"), "ktmRoomSearchBar")

    def test_concave_svg_fillets_per_state_surface_and_mobile_fallback(self) -> None:
        # Every interactive folder tab has both left and right concave SVG fillets
        for btn_id in FILLET_BUTTON_IDS:
            with self.subTest(fillet_button=btn_id):
                classes = [set(s.get("class", "").split()) for s in self.buttons_by_id[btn_id]["svgs"]]
                self.assertTrue(any({"ktm-tab-fillet", "ktm-tab-fillet-l"} <= c for c in classes))
                self.assertTrue(any({"ktm-tab-fillet", "ktm-tab-fillet-r"} <= c for c in classes))

        # #ktmScopeWrap scope buttons also include fillets
        scope_btns = [b for b in self.buttons if b["attrs"].get("data-scope") in ("online", "all")]
        self.assertEqual(len(scope_btns), 2)
        for sb in scope_btns:
            classes = [set(s.get("class", "").split()) for s in sb["svgs"]]
            self.assertTrue(any("ktm-tab-fillet-l" in c for c in classes))
            self.assertTrue(any("ktm-tab-fillet-r" in c for c in classes))

        # Header padding split: padding-bottom: 0 on .ktm-head, bottom padding on .ktm-head-left, align-self:flex-end on .ktm-head-acts
        self.assertIn(".ktm-head{display:flex;align-items:flex-end;justify-content:space-between;gap:10px;padding:10px 16px 0;", self.css)
        self.assertIn(".ktm-head-left{min-width:0;flex:1;padding-bottom:10px}", self.css)
        self.assertIn(".ktm-head-acts{display:flex;align-items:flex-end;align-self:flex-end;", self.css)

        # Per-state --ktm-tab-surface cascade in exact DOM priority order (default < goalBar < roomSearchBar)
        idx_default = self.css.index("--ktm-tab-surface:var(--kt-bg)")
        idx_goal = self.css.index(".ktm-main:has(#ktmGoalBar:not([hidden])){--ktm-tab-surface:var(--kt-goal-bg)}")
        idx_search = self.css.index(".ktm-main:has(#ktmRoomSearchBar:not([hidden])){--ktm-tab-surface:var(--panel-card-head)}")
        self.assertLess(idx_default, idx_goal)
        self.assertLess(idx_goal, idx_search)
        self.assertNotIn("ktmWorkBar", self.css[idx_default : idx_search + 120])

        # --kt-goal-bg token in both themes + .ktm-goal-bar reads var(--kt-goal-bg)
        m_dark = re.search(r":root\{([^}]+)\}", self.css)
        m_light = re.search(r':root\[data-theme="light"\]\{([^}]+)\}', self.css)
        self.assertIsNotNone(m_dark)
        self.assertIsNotNone(m_light)
        assert m_dark is not None and m_light is not None
        dark_vars = _parse_root_vars(m_dark.group(1))
        light_vars = _parse_root_vars(m_light.group(1))
        self.assertEqual(dark_vars.get("--kt-goal-bg"), "#111c2d")
        self.assertEqual(light_vars.get("--kt-goal-bg"), "#eef2ff")
        self.assertIn("background:#111c2d;background:var(--kt-goal-bg);", self.css)
        self.assertIn("background:#eef2ff;background:var(--kt-goal-bg);", self.css)

        # Fillets use var(--ktm-tab-surface) and var(--ktm-tab-border)
        self.assertIn(".ktm-fillet-fill{fill:var(--ktm-tab-surface)}", self.css)
        self.assertIn(".ktm-fillet-stroke{fill:none;stroke:var(--ktm-tab-border);", self.css)

        # Mobile fallback hides fillets & resets margin-bottom:0 cleanly
        mob_start = self.css.index("@media(max-width:760px){")
        mob_end = self.css.index(".ktm-drop-overlay{border-radius:0}", mob_start)
        mob_block = self.css[mob_start:mob_end]
        self.assertIn(".ktm-tab-fillet{display:none!important}", mob_block)
        self.assertIn("margin-bottom:0;", mob_block)
        self.assertIn("box-shadow:inset 0 -2px 0 var(--accent)", mob_block)

    def test_hover_media_guard_reduced_motion_and_compositor_transitions(self) -> None:
        # No .ktm-head-acts :hover rule may appear outside @media (hover: hover)
        css_without_hover_media = re.sub(r"@media\s*\(\s*hover\s*:\s*hover\s*\)\s*\{(?:[^{}]|\{[^{}]*\})*\}", "", self.css)
        self.assertNotRegex(
            css_without_hover_media,
            r"\.ktm-head-acts[^\{]*:hover",
            "All .ktm-head-acts :hover rules must be wrapped in @media (hover: hover)",
        )

        # vcBtnPulse on .ktm-call-btn.calling must be gated by prefers-reduced-motion: no-preference
        css_without_motion_safe = re.sub(
            r"@media\s*\(\s*prefers-reduced-motion\s*:\s*no-preference\s*\)\s*\{(?:[^{}]|\{[^{}]*\})*\}",
            "",
            self.css,
        )
        self.assertNotRegex(
            css_without_motion_safe,
            r"\.ktm-call-btn\.calling[^}]*vcBtnPulse",
            ".ktm-call-btn.calling animation must be gated under @media (prefers-reduced-motion: no-preference)",
        )
        self.assertRegex(
            self.css,
            r"@media\s*\(\s*prefers-reduced-motion\s*:\s*no-preference\s*\)\s*\{[^}]*\.ktm-call-btn\.calling\{animation:vcBtnPulse",
        )

        # Check transitions in .ktm-head-acts block & R2+ block
        head_start = self.css.index(".ktm-head-acts{")
        head_end = self.css.index("@keyframes vcBtnPulse", head_start)
        head_css = self.css[head_start:head_end]
        for m in re.finditer(r"transition\s*:\s*([^;}]+)", head_css):
            self.assertNotRegex(m.group(1), r"\b(width|height|left|right|top|bottom|margin|padding|all)\b")
            for ms in re.finditer(r"(\d+)ms", m.group(1)):
                self.assertLessEqual(int(ms.group(1)), 150)

        r2_start = self.css.index("/* --- R2 UX Polish:")
        r2_css = self.css[r2_start:]
        for m in re.finditer(r"transition\s*:\s*([^;}]+)", r2_css):
            self.assertNotRegex(m.group(1), r"\b(width|height|left|right|top|bottom|margin|padding|all)\b")
            for ms in re.finditer(r"(\d+)ms", m.group(1)):
                self.assertLessEqual(int(ms.group(1)), 180)

    def test_wcag_aa_contrast_across_all_tab_surfaces_both_themes(self) -> None:
        m_dark = re.search(r":root\{([^}]+)\}", self.css)
        m_light = re.search(r':root\[data-theme="light"\]\{([^}]+)\}', self.css)
        assert m_dark is not None and m_light is not None
        dark_vars = _parse_root_vars(m_dark.group(1))
        light_vars = _parse_root_vars(m_light.group(1))

        for theme, vmap in (("dark", dark_vars), ("light", light_vars)):
            surfaces = (
                ("head", vmap["--kt-head-bg"]),
                ("goal", vmap["--kt-goal-bg"]),
                ("search", vmap["--panel-card-head"]),
                ("log", vmap["--kt-bg"]),
            )
            fgs = (
                ("--ktm-tab-text", vmap["--ktm-tab-text"]),
                ("--ktm-tab-active-text", vmap["--ktm-tab-active-text"]),
                ("--ktm-tab-accent-teal", vmap["--ktm-tab-accent-teal"]),
                ("--ktm-tab-accent-amber", vmap["--ktm-tab-accent-amber"]),
                ("--ktm-tab-accent-green", vmap["--ktm-tab-accent-green"]),
                ("--ktm-tab-accent-rose", vmap["--ktm-tab-accent-rose"]),
            )
            for fg_name, fg_hex in fgs:
                for bg_name, bg_hex in surfaces:
                    with self.subTest(theme=theme, fg=fg_name, bg=bg_name):
                        ratio = _contrast(_parse_hex(fg_hex), _parse_hex(bg_hex))
                        self.assertGreaterEqual(
                            ratio,
                            4.5,
                            f"{theme} {fg_name}({fg_hex}) on {bg_name}({bg_hex}) = {ratio:.2f}:1 < 4.5:1",
                        )

    def test_security_settxt_untouched_and_node_check_all_scripts(self) -> None:
        for forbidden in ("innerHTML", "outerHTML", "insertAdjacentHTML", "eval(", "new Function"):
            self.assertNotIn(forbidden, self.html)
        self.assertIn(
            "const setTxt = (sel, ko, en) => { const n = document.querySelector(sel); if (n) n.textContent = t(ko, en); };",
            self.html,
        )

        # Verify applyStaticLang targets .ktm-btn-lbl with zero leading emojis
        self.assertIn("setTxt('#ktmDeleteRoomBtn .ktm-btn-lbl', '방 삭제', 'Delete room');", self.html)
        self.assertIn("setTxt('#ktmSummarizeBtn .ktm-btn-lbl', '의견 정리', 'Summarize');", self.html)
        self.assertIn("setTxt('#ktmCallBtn .ktm-btn-lbl', '통화', 'Call');", self.html)
        self.assertIn("setTxt('#ktmNotifyBtn .ktm-btn-lbl', '알림', 'Alerts');", self.html)

        node = shutil.which("node")
        if node is None:
            self.skipTest("node is required for inline script checks")
        scripts = _extract_scripts(self.html)
        self.assertGreaterEqual(len(scripts), 1)
        for idx, script in enumerate(scripts):
            if not script.strip():
                continue
            with self.subTest(script_index=idx):
                with tempfile.NamedTemporaryFile("w", suffix=".js", encoding="utf-8", delete=True) as fh:
                    fh.write(script)
                    fh.flush()
                    proc = subprocess.run([node, "--check", fh.name], capture_output=True, text=True)
                    self.assertEqual(proc.returncode, 0, f"script[{idx}] failed node --check: {proc.stderr}")


class ChatHeaderJsWritersPreservationTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.html = DASHBOARD_PATH.read_text(encoding="utf-8")

    def test_all_9_js_writers_preserve_svg_children_in_node(self) -> None:
        # Extract the exact runtime functions from dashboard.html
        fn_helpers_start = self.html.index("function setKtmBtnLabel(")
        fn_helpers_end = self.html.index("function closeApprovalsPopover(", fn_helpers_start)
        helpers_and_sound = self.html[fn_helpers_start:fn_helpers_end]

        bm_start = self.html.index("function syncBookmarksHeaderUi(")
        bm_end = self.html.index("function closeBookmarksPopover(", bm_start)
        bm_fn = self.html[bm_start:bm_end]

        hdr_start = self.html.index("function syncMessengerHeaderActions(")
        hdr_end = self.html.index("function renderMessengerMain(", hdr_start)
        hdr_fn = self.html[hdr_start:hdr_end]

        ar_start = self.html.index("function syncAutoReadBtnUi(")
        ar_end = self.html.index("function saveAutoReadTtsPref(", ar_start)
        ar_fn = self.html[ar_start:ar_end]

        res = _run_node_json(
            r"""
function makeBtn({ hasLabel = true, hasCount = false, hasSwap = false } = {}) {
 const children = {
  '.ktm-btn-lbl': hasLabel ? { textContent: 'init' } : null,
  '.ktm-btn-cnt': hasCount ? { textContent: '', hidden: true } : null,
  '.ktm-ico-on': hasSwap ? { hidden: false } : null,
  '.ktm-ico-off': hasSwap ? { hidden: true } : null,
 };
 const classes = new Set();
 const attrs = {};
 let directTextWrites = 0;
 return {
  hidden: false,
  title: '',
  get directTextWrites() { return directTextWrites; },
  get textContent() { return ''; },
  set textContent(_v) { directTextWrites += 1; },
  querySelector(sel) { return children[sel] || null; },
  setAttribute(k, v) { attrs[k] = String(v); },
  getAttribute(k) { return attrs[k]; },
  classList: {
   toggle(c, on) { if (on) classes.add(c); else classes.delete(c); },
   has(c) { return classes.has(c); },
  },
  _children: children,
  _attrs: attrs,
  _classes: () => [...classes].sort(),
 };
}

const dom = {
 ktmSoundBtn: makeBtn({ hasLabel: false, hasSwap: true }),
 ktmBookmarksBtn: makeBtn({ hasLabel: false, hasCount: true }),
 ktmTaskBoardBtn: makeBtn({ hasLabel: true }),
 ktmInviteBtn: makeBtn({ hasLabel: true }),
 ktmDeleteRoomBtn: makeBtn({ hasLabel: true }),
 ktmAutoReadBtn: makeBtn({ hasLabel: true }),
 ktmSummarizeBtn: makeBtn({ hasLabel: true }),
 ktmNotifyBtn: makeBtn({ hasLabel: true, hasSwap: true }),
 ktmCallBtn: makeBtn({ hasLabel: true }),
 ktmMuteBtn: makeBtn({ hasLabel: true, hasSwap: true }),
};
const $ = id => dom[id] || null;
const t = (ko, _en) => ko;
let soundAlertEnabled = true;
let autoReadTtsEnabled = true;
let activeRoomId = 'direct:bot1';
const bookmarksStore = { count: () => 3 };
const voiceCallState = { active: true, peerId: 'bot1' };
const isHuman = () => false;
const isNotifyMuted = () => true;
const isMuted = () => true;
const peerLabel = p => p.alias;
const taskStatusLabel = st => (st === 'in_progress' ? '진행 중' : '대기');
"""
            + "\n"
            + helpers_and_sound
            + "\n"
            + bm_fn
            + "\n"
            + hdr_fn
            + "\n"
            + ar_fn
            + r"""
syncSoundBtnUi();
syncBookmarksHeaderUi('direct:bot1');
syncMessengerHeaderActions(
 { id: 'direct:bot1', type: 'direct', isTaskRoom: true, taskId: 42, task: { status: 'in_progress' } },
 { id: 'bot1', alias: 'Alpha', effective_voice_label: 'Nova' },
 false,
 false
);
syncAutoReadBtnUi();

const directWrites = Object.fromEntries(Object.entries(dom).map(([k, v]) => [k, v.directTextWrites]));
console.log(JSON.stringify({
 directWrites,
 soundOnHidden: dom.ktmSoundBtn._children['.ktm-ico-on'].hidden,
 soundOffHidden: dom.ktmSoundBtn._children['.ktm-ico-off'].hidden,
 soundPressed: dom.ktmSoundBtn.getAttribute('aria-pressed'),
 bmCntText: dom.ktmBookmarksBtn._children['.ktm-btn-cnt'].textContent,
 bmCntHidden: dom.ktmBookmarksBtn._children['.ktm-btn-cnt'].hidden,
 taskLbl: dom.ktmTaskBoardBtn._children['.ktm-btn-lbl'].textContent,
 inviteLbl: dom.ktmInviteBtn._children['.ktm-btn-lbl'].textContent,
 notifyLbl: dom.ktmNotifyBtn._children['.ktm-btn-lbl'].textContent,
 notifyOnHidden: dom.ktmNotifyBtn._children['.ktm-ico-on'].hidden,
 notifyOffHidden: dom.ktmNotifyBtn._children['.ktm-ico-off'].hidden,
 callLbl: dom.ktmCallBtn._children['.ktm-btn-lbl'].textContent,
 callClasses: dom.ktmCallBtn._classes(),
 muteLbl: dom.ktmMuteBtn._children['.ktm-btn-lbl'].textContent,
 muteOnHidden: dom.ktmMuteBtn._children['.ktm-ico-on'].hidden,
 muteOffHidden: dom.ktmMuteBtn._children['.ktm-ico-off'].hidden,
 mutePressed: dom.ktmMuteBtn.getAttribute('aria-pressed'),
 autoReadLbl: dom.ktmAutoReadBtn._children['.ktm-btn-lbl'].textContent,
 autoReadPressed: dom.ktmAutoReadBtn.getAttribute('aria-pressed'),
}));
"""
        )

        # ZERO buttons may receive direct btn.textContent writes (which would wipe child <svg> elements)
        for btn_id, writes in res["directWrites"].items():
            with self.subTest(direct_text_writes=btn_id):
                self.assertEqual(writes, 0, f"#{btn_id} received direct textContent overwrite (would wipe SVGs)")

        self.assertFalse(res["soundOnHidden"])
        self.assertTrue(res["soundOffHidden"])
        self.assertEqual(res["soundPressed"], "true")
        self.assertEqual(res["bmCntText"], "3")
        self.assertFalse(res["bmCntHidden"])
        self.assertEqual(res["taskLbl"], "업무 #42 · 진행 중")
        self.assertEqual(res["inviteLbl"], "그룹 초대")
        self.assertEqual(res["notifyLbl"], "알림 꺼짐")
        self.assertTrue(res["notifyOnHidden"])
        self.assertFalse(res["notifyOffHidden"])
        self.assertEqual(res["callLbl"], "통화중")
        self.assertIn("calling", res["callClasses"])
        self.assertEqual(res["muteLbl"], "재개")
        self.assertTrue(res["muteOnHidden"])
        self.assertFalse(res["muteOffHidden"])
        self.assertEqual(res["mutePressed"], "true")
        self.assertEqual(res["autoReadLbl"], "자동읽기")
        self.assertEqual(res["autoReadPressed"], "true")


if __name__ == "__main__":
    unittest.main()
