"""Tests for sleek chat composer, floating tools popover, and Kubai line-duo animated SVG icons."""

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

FORBIDDEN_COMPOSER_EMOJIS = ("📎", "🎙️", "⏹", "👁", "📌")

COMPOSER_SVG_BUTTON_IDS = (
    "ktmAttachBtn",
    "ktmFmtToggleBtn",
    "ktmComposerToolsBtn",
    "ktmComposerSlashQuickBtn",
    "ktmVoiceBtn",
    "ktmSend",
    "ktmTaskToggle",
    "ktmMdPreviewToggle",
)

EXPECTED_TOOL_SWITCH_IDS = (
    "ktmToolSwitchTask",
    "ktmToolSwitchPreview",
    "ktmToolSwitchAutoRead",
    "ktmToolSwitchSound",
)

EXPECTED_KUBAI_KEYFRAMES = (
    "ktmIcoBellSwing",
    "ktmIcoWavePulse",
    "ktmIcoPhoneRing",
    "ktmIcoStarPop",
    "ktmIcoSearchLean",
    "ktmIcoSplitNudge",
    "ktmIcoGalleryLift",
    "ktmIcoCheckLift",
    "ktmIcoTrashLid",
    "ktmIcoGearSpin",
    "ktmIcoClipTilt",
    "ktmIcoMicPulse",
    "ktmIcoPlaneLaunch",
    "ktmIcoPromptNudge",
)


def _extract_style_css(html: str) -> str:
    m = re.search(r"<style>([\s\S]*?)</style>", html, re.IGNORECASE)
    assert m is not None
    return m.group(1)


def _extract_scripts(html: str) -> list[str]:
    return [m.group(1) for m in re.finditer(r"<script\b[^>]*>([\s\S]*?)</script>", html, re.IGNORECASE)]


def _parse_root_vars(rule_body: str) -> dict[str, str]:
    return {
        m.group(1): m.group(2).strip()
        for m in re.finditer(r"(--[a-z0-9-]+)\s*:\s*([^;]+)", rule_body, re.IGNORECASE)
    }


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


class _ButtonAuditParser(HTMLParser):
    def __init__(self) -> None:
        super().__init__()
        self.buttons: dict[str, dict] = {}
        self._cur_btn: dict | None = None
        self._in_svg: bool = False

    def handle_starttag(self, tag: str, attrs: list[tuple[str, str | None]]) -> None:
        tag_l = tag.lower()
        amap = {k.lower(): ("" if v is None else v) for k, v in attrs}
        if tag_l == "button":
            self._cur_btn = {
                "attrs": amap,
                "svgs": [],
                "duo_children": [],
                "spans": [],
                "text_nodes": [],
            }
            if amap.get("id"):
                self.buttons[amap["id"]] = self._cur_btn
        elif self._cur_btn is not None:
            if tag_l == "svg":
                self._in_svg = True
                self._cur_btn["svgs"].append(amap)
            elif self._in_svg and "ktm-ico-duo" in amap.get("class", "").split():
                self._cur_btn["duo_children"].append((tag_l, amap))
            elif tag_l == "span":
                self._cur_btn["spans"].append(amap)

    def handle_endtag(self, tag: str) -> None:
        tag_l = tag.lower()
        if tag_l == "svg":
            self._in_svg = False
        elif tag_l == "button":
            self._cur_btn = None

    def handle_data(self, data: str) -> None:
        if self._cur_btn is not None and data.strip():
            self._cur_btn["text_nodes"].append(data.strip())


class ComposerPopoverAndKubaiStaticTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.html = DASHBOARD_PATH.read_text(encoding="utf-8")
        cls.css = _extract_style_css(cls.html)

        form_start = cls.html.index('<form id="ktmForm" class="ktm-compose">')
        form_end = cls.html.index("</form>", form_start) + len("</form>")
        cls.form_html = cls.html[form_start:form_end]

        head_start = cls.html.index('<div class="ktm-head-acts">')
        head_end = cls.html.index("</header>", head_start)
        cls.head_acts_html = cls.html[head_start:head_end]

        form_parser = _ButtonAuditParser()
        form_parser.feed(cls.form_html)
        cls.form_buttons = form_parser.buttons

        head_parser = _ButtonAuditParser()
        head_parser.feed(cls.head_acts_html)
        cls.head_buttons = head_parser.buttons

    def test_popover_structure_z_index_and_r2_input_row_contract(self) -> None:
        # 1. #ktmComposerToolsPopover sits directly inside #ktmForm, OUTSIDE .ktm-input-row
        pop_start = self.form_html.index('<div id="ktmComposerToolsPopover"')
        pop_open_end = self.form_html.index(">", pop_start)
        pop_open = self.form_html[pop_start : pop_open_end + 1]
        self.assertIn('role="dialog"', pop_open)
        self.assertRegex(pop_open, r"\bhidden\b")
        self.assertIn('aria-label="채팅 도구"', pop_open)

        input_row_start = self.form_html.index('<div class="ktm-input-row">')
        input_row_end = self.form_html.index("</div>", input_row_start)
        input_row_slice = self.form_html[input_row_start:input_row_end]

        # Popover must be outside .ktm-input-row
        self.assertLess(pop_start, input_row_start)
        self.assertNotIn('id="ktmComposerToolsPopover"', input_row_slice)

        # Non-div .ktm-compose-util-strip and .ktm-compose-box inside <div class="ktm-input-row">
        # with ZERO </div> before #ktmInput (strict R2 contract)
        self.assertIn('<span class="ktm-compose-util-strip" role="toolbar"', input_row_slice)
        self.assertIn('<span class="ktm-compose-box">', input_row_slice)
        self.assertIn('id="ktmFmtToggleBtn"', input_row_slice)
        self.assertIn('id="ktmComposerToolsBtn"', input_row_slice)
        self.assertIn('id="ktmComposerSlashQuickBtn"', input_row_slice)
        self.assertIn('id="ktmVoiceBtn"', input_row_slice)
        self.assertIn('id="ktmAttachBtn"', input_row_slice)
        self.assertRegex(input_row_slice, r'<textarea\b[^>]*id="ktmInput"[^>]*rows="1"')
        self.assertIn('id="ktmSend"', input_row_slice)
        self.assertNotIn("</div>", input_row_slice)
        self.assertNotIn('id="ktmTaskToggle"', input_row_slice)

        # Popover z-index: 22 > slash (21) > mention (20) + mobile safety + count + 4 switches
        self.assertRegex(self.css, r"\.ktm-tools-popover\{[^}]*bottom:calc\(100% \+ 6px\)[^}]*z-index:22")
        self.assertIn(".ktm-tools-popover[hidden]{display:none!important}", self.css)
        self.assertIn(
            ".ktm-tools-popover{left:8px;right:auto;max-width:calc(100vw - 24px);max-height:min(62vh,360px);overflow-y:auto}",
            self.css,
        )
        self.assertIn('id="ktmToolsActiveCount"', self.form_html)
        for sw_id in EXPECTED_TOOL_SWITCH_IDS:
            with self.subTest(switch=sw_id):
                self.assertIn(sw_id, self.form_buttons)
                attrs = self.form_buttons[sw_id]["attrs"]
                self.assertEqual(attrs.get("role"), "switch")
                self.assertEqual(attrs.get("aria-checked"), "false")
                self.assertIn("ktm-pill-switch", attrs.get("class", "").split())

        # Preserve exact mobile textarea height substring for R2
        self.assertIn(".ktm-input-row textarea{min-height:38px;max-height:84px;", self.css)

    def test_zero_raw_emojis_in_composer_button_text_nodes_and_kubai_duotone_svgs(self) -> None:
        # Check strictly button text nodes (so #ktmFmtToggleBtn's R2 title attribute stays intact)
        for btn_id in ("ktmAttachBtn", "ktmFmtToggleBtn", "ktmComposerToolsBtn", "ktmComposerSlashQuickBtn", "ktmVoiceBtn", "ktmSend", "ktmTaskToggle", "ktmMdPreviewToggle"):
            with self.subTest(text_audit=btn_id):
                btn = self.form_buttons[btn_id]
                joined_text = " ".join(btn["text_nodes"])
                for emoji in FORBIDDEN_COMPOSER_EMOJIS:
                    self.assertNotIn(emoji, joined_text, f"Raw emoji {emoji!r} found in #{btn_id} text nodes")

        # Composer & toolbar Kubai line-duo SVGs
        for btn_id in COMPOSER_SVG_BUTTON_IDS:
            with self.subTest(composer_svg=btn_id):
                btn = self.form_buttons[btn_id]
                ico_svgs = [s for s in btn["svgs"] if "ktm-ico" in s.get("class", "").split()]
                self.assertGreaterEqual(len(ico_svgs), 1)
                for svg in ico_svgs:
                    self.assertEqual(svg.get("viewbox"), "0 0 24 24")
                    self.assertEqual(svg.get("fill"), "none")
                    self.assertEqual(svg.get("stroke"), "currentColor")
                    self.assertEqual(svg.get("stroke-width"), "1.75")
                    self.assertEqual(svg.get("stroke-linecap"), "round")
                    self.assertEqual(svg.get("stroke-linejoin"), "round")
                    self.assertEqual(svg.get("aria-hidden"), "true")
                self.assertGreaterEqual(len(btn["duo_children"]), 1, f"#{btn_id} missing .ktm-ico-duo layer")
                for _tag, damap in btn["duo_children"]:
                    self.assertEqual(damap.get("fill"), "currentColor")
                    self.assertEqual(damap.get("fill-opacity"), "0.14")

        # Voice button has .ktm-ico-off (mic) and .ktm-ico-on (stop, hidden)
        voice_svg_classes = [set(s.get("class", "").split()) for s in self.form_buttons["ktmVoiceBtn"]["svgs"]]
        self.assertTrue(any("ktm-ico-off" in c for c in voice_svg_classes))
        self.assertTrue(any("ktm-ico-on" in c for c in voice_svg_classes))

        # #ktmSend has .sr-only label + aria-label; #ktmMdPreviewToggle has .ktm-btn-lbl
        self.assertTrue(any("sr-only" in s.get("class", "").split() for s in self.form_buttons["ktmSend"]["spans"]))
        self.assertTrue(self.form_buttons["ktmSend"]["attrs"].get("aria-label", "").strip())
        self.assertTrue(
            any("ktm-btn-lbl" in s.get("class", "").split() for s in self.form_buttons["ktmMdPreviewToggle"]["spans"])
        )

        # Header .ktm-head-acts buttons also carry .ktm-ico-duo layers with zero hardcoded hex fills/strokes
        self.assertNotRegex(self.form_html, r'<svg[\s\S]*?(?:fill|stroke)\s*=\s*"#[0-9a-fA-F]+"')
        self.assertNotRegex(self.head_acts_html, r'\b(?:fill|stroke)\s*=\s*"#[0-9a-fA-F]+"')
        for btn_id, btn in self.head_buttons.items():
            if not btn["svgs"]:
                continue
            with self.subTest(header_duo=btn_id):
                self.assertGreaterEqual(len(btn["duo_children"]), 1, f"Header #{btn_id} missing .ktm-ico-duo layer")
                for _tag, damap in btn["duo_children"]:
                    self.assertEqual(damap.get("fill"), "currentColor")
                    self.assertEqual(damap.get("fill-opacity"), "0.14")

    def test_js_svg_safe_writers_i18n_mutual_exclusion_and_security(self) -> None:
        # Security: zero HTML injection sinks, setTxt untouched
        for forbidden in ("innerHTML", "outerHTML", "insertAdjacentHTML", "eval(", "new Function"):
            self.assertNotIn(forbidden, self.html)
        self.assertIn(
            "const setTxt = (sel, ko, en) => { const n = document.querySelector(sel); if (n) n.textContent = t(ko, en); };",
            self.html,
        )

        # 1. #ktmSend writer targets .sr-only + aria-label
        self.assertIn("setTxt('#ktmSend .sr-only', '전송', 'Send');", self.html)
        self.assertIn("setAria('ktmSend', '전송', 'Send');", self.html)
        self.assertNotIn("setTxt('#ktmSend',", self.html)

        # 2. #ktmMdPreviewToggle writer targets .ktm-btn-lbl without emoji
        self.assertIn("setTxt('#ktmMdPreviewToggle .ktm-btn-lbl', '미리보기', 'Preview');", self.html)
        self.assertNotIn("setTxt('#ktmMdPreviewToggle',", self.html)

        # 3. updateVoiceUiState uses setKtmBtnIconSwap instead of overwriting btn.textContent
        v_start = self.html.index("function updateVoiceUiState(")
        v_end = self.html.index("function applyTranscriptToInput(", v_start)
        voice_fn = self.html[v_start:v_end]
        self.assertIn("setKtmBtnIconSwap(btn, voiceActive)", voice_fn)
        self.assertNotIn("btn.textContent =", voice_fn)
        self.assertIn("btn.setAttribute('aria-label',", voice_fn)

        # applyStaticLang calls both syncKtmTaskToggleIndicator() and syncKtmComposerToolsPopover()
        lang_start = self.html.index("function applyStaticLang()")
        lang_end = self.html.index("function applyTheme(", lang_start)
        lang_block = self.html[lang_start:lang_end]
        self.assertIn("syncKtmTaskToggleIndicator()", lang_block)
        self.assertIn("syncKtmComposerToolsPopover()", lang_block)

        # Mutual exclusion in renderSlashMenu & renderMentionMenu
        slash_start = self.html.index("function renderSlashMenu()")
        slash_end = self.html.index("function syncSlashFromInput(", slash_start)
        self.assertIn("closeKtmComposerToolsPopover(false)", self.html[slash_start:slash_end])
        mention_start = self.html.index("function renderMentionMenu()")
        mention_end = self.html.index("function syncMentionFromInput(", mention_start)
        self.assertIn("closeKtmComposerToolsPopover(false)", self.html[mention_start:mention_end])

        # node --check on every extracted <script> block
        node = shutil.which("node")
        if node is None:
            self.skipTest("node is required for script syntax verification")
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

    def test_motion_guard_gpu_only_keyframes_transition_caps_and_wcag_contrast(self) -> None:
        # Verify @media (prefers-reduced-motion: no-preference) wraps @media (hover: hover)
        nested_match = re.search(
            r"@media\s*\(\s*prefers-reduced-motion\s*:\s*no-preference\s*\)\s*\{\s*@media\s*\(\s*hover\s*:\s*hover\s*\)\s*\{([\s\S]*?)\}\s*\}",
            self.css,
        )
        self.assertIsNotNone(nested_match, "Kubai hover animations must nest @media (hover: hover) inside @media (prefers-reduced-motion: no-preference)")
        assert nested_match is not None
        nested_body = nested_match.group(1)
        self.assertIn("fill-opacity:.22", nested_body)

        # Verify every Kubai @keyframes modifies ONLY transform and opacity
        for kf in EXPECTED_KUBAI_KEYFRAMES:
            with self.subTest(keyframe=kf):
                self.assertIn(kf, nested_body, f"{kf} must be triggered inside motion-safe hover block")
                m = re.search(rf"@keyframes\s+{kf}\s*\{{([\s\S]*?)\}}\s*(?=@|\.|#|:|\s)", self.css)
                self.assertIsNotNone(m, f"Missing @keyframes {kf}")
                assert m is not None
                props = re.findall(r"([a-z-]+)\s*:", m.group(1))
                self.assertTrue(props, f"@keyframes {kf} has no properties")
                for p in props:
                    self.assertIn(p, ("transform", "opacity"), f"@keyframes {kf} mutates non-GPU property {p!r}")

        # Verify transitions in Track D/E block & composer rules are <= 150ms and never transition layout properties
        track_start = self.css.index("/* --- Track D/E:")
        track_css = self.css[track_start:]
        compose_start = self.css.index(".ktm-input-row{")
        compose_end = self.css.index("@media(max-width:760px){", compose_start)
        compose_css = self.css[compose_start:compose_end]
        for label, block in (("composer", compose_css), ("track_de", track_css)):
            for m in re.finditer(r"transition\s*:\s*([^;}]+)", block):
                tr = m.group(1)
                with self.subTest(block=label, transition=tr):
                    self.assertNotRegex(tr, r"\b(width|height|left|right|top|bottom|margin|padding|all)\b")
                    for ms in re.finditer(r"(\d+)ms", tr):
                        self.assertLessEqual(int(ms.group(1)), 150)

        # WCAG AA contrast verification in both light & dark themes
        m_dark = re.search(r":root\{([^}]+)\}", self.css)
        m_light = re.search(r':root\[data-theme="light"\]\{([^}]+)\}', self.css)
        assert m_dark is not None and m_light is not None
        dark_vars = _parse_root_vars(m_dark.group(1))
        light_vars = _parse_root_vars(m_light.group(1))

        for theme, vmap, card_hex in (("dark", dark_vars, "#141b29"), ("light", light_vars, "#ffffff")):
            self.assertEqual(vmap["--ktm-tools-bg"].lower(), card_hex)
            # Icon strokes >= 3:1 against --kt-foot-bg and --ktm-compose-box-bg
            for bg_tok in ("--kt-foot-bg", "--ktm-compose-box-bg"):
                with self.subTest(theme=theme, check=f"ico_on_{bg_tok}"):
                    ratio = _contrast(_parse_hex(vmap["--ktm-compose-ico"]), _parse_hex(vmap[bg_tok]))
                    self.assertGreaterEqual(ratio, 3.0, f"{theme} icon stroke on {bg_tok} = {ratio:.2f}:1 < 3:1")

            # Pill switch off-state track/border & thumb >= 3:1
            with self.subTest(theme=theme, check="switch_off_track_on_card"):
                ratio = _contrast(_parse_hex(vmap["--ktm-switch-off-bg"]), _parse_hex(card_hex))
                self.assertGreaterEqual(ratio, 3.0, f"{theme} off-track on card = {ratio:.2f}:1 < 3:1")
            with self.subTest(theme=theme, check="switch_off_border_on_card"):
                ratio = _contrast(_parse_hex(vmap["--ktm-switch-off-border"]), _parse_hex(card_hex))
                self.assertGreaterEqual(ratio, 3.0, f"{theme} off-border on card = {ratio:.2f}:1 < 3:1")
            with self.subTest(theme=theme, check="switch_off_thumb_on_track"):
                ratio = _contrast(_parse_hex(vmap["--ktm-switch-off-thumb"]), _parse_hex(vmap["--ktm-switch-off-bg"]))
                self.assertGreaterEqual(ratio, 3.0, f"{theme} off-thumb on track = {ratio:.2f}:1 < 3:1")

            # Pill switch on-state track & thumb >= 3:1
            with self.subTest(theme=theme, check="switch_on_track_on_card"):
                ratio = _contrast(_parse_hex(vmap["--ktm-switch-on-bg"]), _parse_hex(card_hex))
                self.assertGreaterEqual(ratio, 3.0, f"{theme} on-track on card = {ratio:.2f}:1 < 3:1")
            with self.subTest(theme=theme, check="switch_on_thumb_on_track"):
                ratio = _contrast(_parse_hex(vmap["--ktm-switch-on-thumb"]), _parse_hex(vmap["--ktm-switch-on-bg"]))
                self.assertGreaterEqual(ratio, 3.0, f"{theme} on-thumb on track = {ratio:.2f}:1 < 3:1")

            # Popover muted count & description text >= 4.5:1 on card
            with self.subTest(theme=theme, check="popover_muted_text_on_card"):
                ratio = _contrast(_parse_hex(vmap["--ktm-tools-muted"]), _parse_hex(card_hex))
                self.assertGreaterEqual(ratio, 4.5, f"{theme} popover muted text on {card_hex} = {ratio:.2f}:1 < 4.5:1")


class ComposerPopoverBehavioralNodeTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.html = DASHBOARD_PATH.read_text(encoding="utf-8")

    def test_popover_open_escape_outside_click_mutual_exclusion_and_two_way_sync(self) -> None:
        tools_start = self.html.index("function closeKtmComposerToolsPopover(")
        tools_end = self.html.index("async function dispatchOptimisticMessage(", tools_start)
        tools_src = self.html[tools_start:tools_end]

        swap_start = self.html.index("function setKtmBtnIconSwap(")
        swap_end = self.html.index("function syncSoundBtnUi(", swap_start)
        swap_src = self.html[swap_start:swap_end]

        voice_start = self.html.index("function updateVoiceUiState(")
        voice_end = self.html.index("function applyTranscriptToInput(", voice_start)
        voice_src = self.html[voice_start:voice_end]

        res = _run_node_json(
            r"""
function makeClassList() {
 const s = new Set();
 return {
  toggle(c, f) { const n = f === undefined ? !s.has(c) : Boolean(f); if (n) s.add(c); else s.delete(c); return n; },
  contains(c) { return s.has(c); },
 };
}
function makeEl(id, extra = {}) {
 const attrs = {};
 const listeners = {};
 const children = extra.childrenMap || {};
 let directTextWrites = 0;
 let _text = '';
 const node = Object.assign({
  id,
  hidden: false,
  focused: 0,
  classList: makeClassList(),
  setAttribute(k, v) { attrs[k] = String(v); },
  getAttribute(k) { return k in attrs ? attrs[k] : null; },
  addEventListener(type, fn) { (listeners[type] ||= []).push(fn); },
  dispatch(type, ev = {}) { for (const fn of (listeners[type] || [])) fn(ev); },
  click() { this.dispatch('click', { target: this }); },
  focus() { this.focused += 1; },
  contains(target) { return target === node || Boolean(extra._inside && extra._inside.has(target)); },
  querySelector(sel) { return children[sel] || null; },
  get directTextWrites() { return directTextWrites; },
  get textContent() { return _text; },
  set textContent(v) { directTextWrites += 1; _text = String(v); },
 }, extra);
 return node;
}

const insideChild = { id: 'inside-child' };
const outsideNode = { id: 'outside-node' };
const docListeners = {};
const document = {
 addEventListener(type, fn) { (docListeners[type] ||= []).push(fn); },
 dispatch(type, ev) { for (const fn of (docListeners[type] || [])) fn(ev); },
};

const dom = {
 ktmComposerToolsPopover: makeEl('ktmComposerToolsPopover', { hidden: true, _inside: new Set([insideChild]) }),
 ktmComposerToolsBtn: makeEl('ktmComposerToolsBtn'),
 ktmComposerToolsBadge: makeEl('ktmComposerToolsBadge', { hidden: true }),
 ktmToolsActiveCount: makeEl('ktmToolsActiveCount'),
 ktmComposerSlashQuickBtn: makeEl('ktmComposerSlashQuickBtn'),
 ktmToolSwitchTask: makeEl('ktmToolSwitchTask'),
 ktmToolSwitchPreview: makeEl('ktmToolSwitchPreview'),
 ktmToolSwitchAutoRead: makeEl('ktmToolSwitchAutoRead'),
 ktmToolSwitchSound: makeEl('ktmToolSwitchSound'),
 ktmTaskToggle: makeEl('ktmTaskToggle'),
 ktmMdPreviewToggle: makeEl('ktmMdPreviewToggle'),
 ktmAutoReadBtn: makeEl('ktmAutoReadBtn'),
 ktmSoundBtn: makeEl('ktmSoundBtn'),
 ktmInput: makeEl('ktmInput'),
 ktmVoiceBtn: makeEl('ktmVoiceBtn', {
  childrenMap: { '.ktm-ico-on': { hidden: true }, '.ktm-ico-off': { hidden: false } },
 }),
 ktmVoiceBar: makeEl('ktmVoiceBar', { hidden: true }),
 ktmVoiceEngineToggle: makeEl('ktmVoiceEngineToggle'),
 ktmVoiceStatusText: makeEl('ktmVoiceStatusText'),
};
dom.ktmComposerToolsBtn.setAttribute('aria-expanded', 'false');
dom.ktmTaskToggle.setAttribute('aria-pressed', 'false');
dom.ktmMdPreviewToggle.setAttribute('aria-pressed', 'false');
dom.ktmAutoReadBtn.setAttribute('aria-pressed', 'false');
dom.ktmSoundBtn.setAttribute('aria-pressed', 'false');

const $ = id => dom[id] || null;
let curLang = 'ko';
const t = (ko, en) => (curLang === 'ko' ? ko : en);
let ktmMdPreviewOpen = false;
let autoReadTtsEnabled = false;
let soundAlertEnabled = false;
let voiceActive = false;
let slashState = { open: false };
let slashClosedCalls = 0;
let mentionClosedCalls = 0;
let slashOpenedCalls = 0;
let metaSyncedCalls = 0;
let taskIndSyncedCalls = 0;

function closeSlashMenu() { slashClosedCalls += 1; slashState.open = false; }
function closeMentionMenu() { mentionClosedCalls += 1; }
function syncSlashFromInput(force) { if (force) { slashOpenedCalls += 1; slashState.open = true; } }
function syncKtmComposerMeta() { metaSyncedCalls += 1; }
function syncKtmTaskToggleIndicator() { taskIndSyncedCalls += 1; }
function effectiveVoiceEngine() { return 'device'; }
function hasCloudVoiceConfigured() { return false; }
function voiceProviderShortLabel() { return 'Device'; }

dom.ktmAutoReadBtn.addEventListener('click', () => {
 autoReadTtsEnabled = !autoReadTtsEnabled;
 dom.ktmAutoReadBtn.setAttribute('aria-pressed', String(autoReadTtsEnabled));
});
dom.ktmSoundBtn.addEventListener('click', () => {
 soundAlertEnabled = !soundAlertEnabled;
 dom.ktmSoundBtn.setAttribute('aria-pressed', String(soundAlertEnabled));
});
"""
            + "\n"
            + swap_src
            + "\n"
            + tools_src
            + "\n"
            + voice_src
            + r"""
// 1. Open via #ktmComposerToolsBtn -> closes slash & mention menus, sets aria-expanded=true
dom.ktmComposerToolsBtn.click();
const afterOpen = {
 popHidden: dom.ktmComposerToolsPopover.hidden,
 expanded: dom.ktmComposerToolsBtn.getAttribute('aria-expanded'),
 slashClosedCalls,
 mentionClosedCalls,
 countText: dom.ktmToolsActiveCount.textContent,
 badgeHidden: dom.ktmComposerToolsBadge.hidden,
};

// 2. Click inside popover keeps it open; Escape closes and returns focus to #ktmComposerToolsBtn
document.dispatch('click', { target: insideChild });
const stillOpenAfterInsideClick = !dom.ktmComposerToolsPopover.hidden;
let escPrevented = false;
dom.ktmComposerToolsPopover.dispatch('keydown', {
 key: 'Escape',
 preventDefault() { escPrevented = true; },
 stopPropagation() {},
});
const afterEscape = {
 popHidden: dom.ktmComposerToolsPopover.hidden,
 expanded: dom.ktmComposerToolsBtn.getAttribute('aria-expanded'),
 btnFocused: dom.ktmComposerToolsBtn.focused,
 escPrevented,
};

// 3. Open again, then outside click closes & resets aria-expanded
dom.ktmComposerToolsBtn.click();
document.dispatch('click', { target: outsideNode });
const afterOutsideClick = {
 popHidden: dom.ktmComposerToolsPopover.hidden,
 expanded: dom.ktmComposerToolsBtn.getAttribute('aria-expanded'),
};

// 4. Open popover then click #ktmComposerSlashQuickBtn -> closes popover & opens slash menu
dom.ktmComposerToolsBtn.click();
dom.ktmComposerSlashQuickBtn.click();
const afterSlashQuick = {
 popHidden: dom.ktmComposerToolsPopover.hidden,
 expanded: dom.ktmComposerToolsBtn.getAttribute('aria-expanded'),
 slashOpenedCalls,
 slashOpen: slashState.open,
};

// 5. Two-way toggle sync (Task + Preview + AutoRead + Sound) & live active count (KO + EN)
dom.ktmToolSwitchTask.click();
dom.ktmToolSwitchPreview.click();
const afterTwoSwitches = {
 taskPressed: dom.ktmTaskToggle.getAttribute('aria-pressed'),
 previewPressed: dom.ktmMdPreviewToggle.getAttribute('aria-pressed'),
 previewFlag: ktmMdPreviewOpen,
 taskChecked: dom.ktmToolSwitchTask.getAttribute('aria-checked'),
 previewChecked: dom.ktmToolSwitchPreview.getAttribute('aria-checked'),
 countKo: dom.ktmToolsActiveCount.textContent,
 badgeText: dom.ktmComposerToolsBadge.textContent,
 badgeHidden: dom.ktmComposerToolsBadge.hidden,
 hasActiveClass: dom.ktmComposerToolsBtn.classList.contains('has-active'),
 taskIndSyncedCalls,
 metaSyncedCalls,
};

// External state mutations synced back into popover
dom.ktmToolSwitchAutoRead.click();
dom.ktmSoundBtn.click();
curLang = 'en';
syncKtmComposerToolsPopover();
const afterFourAndEn = {
 autoReadChecked: dom.ktmToolSwitchAutoRead.getAttribute('aria-checked'),
 soundChecked: dom.ktmToolSwitchSound.getAttribute('aria-checked'),
 countEn: dom.ktmToolsActiveCount.textContent,
 badgeText: dom.ktmComposerToolsBadge.textContent,
};

// 6. Voice SVG swap preserves child SVGs (zero direct textContent overwrite)
voiceActive = true;
updateVoiceUiState('Listening');
const voiceOn = {
 directWrites: dom.ktmVoiceBtn.directTextWrites,
 onHidden: dom.ktmVoiceBtn.querySelector('.ktm-ico-on').hidden,
 offHidden: dom.ktmVoiceBtn.querySelector('.ktm-ico-off').hidden,
 recording: dom.ktmVoiceBtn.classList.contains('recording'),
 pressed: dom.ktmVoiceBtn.getAttribute('aria-pressed'),
 aria: dom.ktmVoiceBtn.getAttribute('aria-label'),
};
voiceActive = false;
updateVoiceUiState('');
const voiceOff = {
 directWrites: dom.ktmVoiceBtn.directTextWrites,
 onHidden: dom.ktmVoiceBtn.querySelector('.ktm-ico-on').hidden,
 offHidden: dom.ktmVoiceBtn.querySelector('.ktm-ico-off').hidden,
 recording: dom.ktmVoiceBtn.classList.contains('recording'),
 pressed: dom.ktmVoiceBtn.getAttribute('aria-pressed'),
 aria: dom.ktmVoiceBtn.getAttribute('aria-label'),
};

console.log(JSON.stringify({
 afterOpen,
 stillOpenAfterInsideClick,
 afterEscape,
 afterOutsideClick,
 afterSlashQuick,
 afterTwoSwitches,
 afterFourAndEn,
 voiceOn,
 voiceOff,
}));
"""
        )

        self.assertFalse(res["afterOpen"]["popHidden"])
        self.assertEqual(res["afterOpen"]["expanded"], "true")
        self.assertEqual(res["afterOpen"]["slashClosedCalls"], 1)
        self.assertEqual(res["afterOpen"]["mentionClosedCalls"], 1)
        self.assertEqual(res["afterOpen"]["countText"], "0개 활성")
        self.assertTrue(res["afterOpen"]["badgeHidden"])

        self.assertTrue(res["stillOpenAfterInsideClick"])
        self.assertTrue(res["afterEscape"]["popHidden"])
        self.assertEqual(res["afterEscape"]["expanded"], "false")
        self.assertEqual(res["afterEscape"]["btnFocused"], 1)
        self.assertTrue(res["afterEscape"]["escPrevented"])

        self.assertTrue(res["afterOutsideClick"]["popHidden"])
        self.assertEqual(res["afterOutsideClick"]["expanded"], "false")

        self.assertTrue(res["afterSlashQuick"]["popHidden"])
        self.assertEqual(res["afterSlashQuick"]["expanded"], "false")
        self.assertEqual(res["afterSlashQuick"]["slashOpenedCalls"], 1)
        self.assertTrue(res["afterSlashQuick"]["slashOpen"])

        self.assertEqual(res["afterTwoSwitches"]["taskPressed"], "true")
        self.assertEqual(res["afterTwoSwitches"]["previewPressed"], "true")
        self.assertTrue(res["afterTwoSwitches"]["previewFlag"])
        self.assertEqual(res["afterTwoSwitches"]["taskChecked"], "true")
        self.assertEqual(res["afterTwoSwitches"]["previewChecked"], "true")
        self.assertEqual(res["afterTwoSwitches"]["countKo"], "2개 활성")
        self.assertEqual(res["afterTwoSwitches"]["badgeText"], "2")
        self.assertFalse(res["afterTwoSwitches"]["badgeHidden"])
        self.assertTrue(res["afterTwoSwitches"]["hasActiveClass"])
        self.assertGreaterEqual(res["afterTwoSwitches"]["taskIndSyncedCalls"], 1)
        self.assertGreaterEqual(res["afterTwoSwitches"]["metaSyncedCalls"], 1)

        self.assertEqual(res["afterFourAndEn"]["autoReadChecked"], "true")
        self.assertEqual(res["afterFourAndEn"]["soundChecked"], "true")
        self.assertEqual(res["afterFourAndEn"]["countEn"], "4 active")
        self.assertEqual(res["afterFourAndEn"]["badgeText"], "4")

        self.assertEqual(res["voiceOn"]["directWrites"], 0)
        self.assertFalse(res["voiceOn"]["onHidden"])
        self.assertTrue(res["voiceOn"]["offHidden"])
        self.assertTrue(res["voiceOn"]["recording"])
        self.assertEqual(res["voiceOn"]["pressed"], "true")
        self.assertIn("Stop", res["voiceOn"]["aria"])

        self.assertEqual(res["voiceOff"]["directWrites"], 0)
        self.assertTrue(res["voiceOff"]["onHidden"])
        self.assertFalse(res["voiceOff"]["offHidden"])
        self.assertFalse(res["voiceOff"]["recording"])
        self.assertEqual(res["voiceOff"]["pressed"], "false")
        self.assertIn("Start", res["voiceOff"]["aria"])


if __name__ == "__main__":
    unittest.main()
