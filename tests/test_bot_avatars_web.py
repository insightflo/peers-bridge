"""Bot Character Avatar System & Picker Web Verification Suite:
1. Pure Node tests for resolveBotAvatar, buildBotAvatarPayload, pickRandomBotAvatar
   (explicit override, 14-archetype role/alias/kind inference, deterministic fallback, human skip)
2. Static assertions for #botAvatarDialog, 14 characters, 4 shapes, 8 color palettes,
   #inspectorAvatarBtn, #editorAvatarBtn, #ktmRoomAvatarBtn, POST /api/peers/:id/avatar,
   Peer Cards / Inspector / Messenger / Topology integration, ARIA labels, KO/EN i18n
3. WCAG AA contrast >= 4.5:1 (dark & light themes) on all avatar palettes & dialog surfaces
4. Security (zero banned APIs including state.peers), 2/2 scripts node --check,
   compositor-only transitions <= 180ms & prefers-reduced-motion.
"""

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

EXPECTED_CHARACTERS = (
    "openbot",
    "grokbot",
    "muse",
    "claude",
    "codex",
    "herdr",
    "hermes",
    "nous",
    "pickle",
    "bui",
    "radar",
    "spark",
    "shield",
    "sunbeam",
)
EXPECTED_SHAPES = ("circle", "squircle", "hex", "badge")
EXPECTED_COLORS = ("coral", "indigo", "mint", "amber", "emerald", "ocean", "rose", "slate")


def _extract_scripts(html: str) -> list[str]:
    return [m.group(1) for m in re.finditer(r"<script\b[^>]*>([\s\S]*?)</script>", html, re.IGNORECASE)]


def _extract_js_block(html: str, start_marker: str, end_marker: str) -> str:
    start = html.index(start_marker)
    end = html.index(end_marker, start)
    return html[start:end]


def _run_node_json(js_body: str) -> dict:
    node = shutil.which("node")
    if node is None:
        raise unittest.SkipTest("node is required for JS verification tests")
    with tempfile.NamedTemporaryFile("w", suffix=".js", encoding="utf-8", delete=True) as fh:
        fh.write(js_body)
        fh.flush()
        proc = subprocess.run([node, fh.name], capture_output=True, text=True, check=False)
    if proc.returncode != 0:
        raise AssertionError(f"Node execution failed (rc={proc.returncode}):\n{proc.stderr}")
    return json.loads(proc.stdout)


class _ButtonCollector(HTMLParser):
    def __init__(self) -> None:
        super().__init__()
        self.buttons_by_id: dict[str, dict[str, str]] = {}

    def handle_starttag(self, tag: str, attrs: list[tuple[str, str | None]]) -> None:
        if tag.lower() != "button":
            return
        attr_map = {k.lower(): (v or "") for k, v in attrs}
        btn_id = attr_map.get("id", "")
        if btn_id:
            self.buttons_by_id[btn_id] = attr_map


def _parse_hex(color_str: str) -> tuple[int, int, int]:
    m = re.fullmatch(r"#([0-9a-f]{6})", color_str.strip().lower())
    if not m:
        raise AssertionError(f"Expected 6-digit #rrggbb color, got: {color_str!r}")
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


def _extract_css_decl(html: str, selector: str, prop: str) -> str:
    m = re.search(rf"{re.escape(selector)}\{{([^}}]+)\}}", html)
    if m is None:
        raise AssertionError(f"Missing CSS rule for selector: {selector!r}")
    pm = re.search(rf"(?:^|;)\s*{re.escape(prop)}\s*:\s*([^;}}]+)", m.group(1))
    if pm is None:
        raise AssertionError(f"Missing CSS property {prop!r} in {selector!r}")
    return pm.group(1).strip()


class BotAvatarPureHelperTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        html = DASHBOARD_PATH.read_text(encoding="utf-8")
        cls.helpers_js = _extract_js_block(
            html,
            "// --- Bot Character Avatar Pure Helpers ---",
            "// --- End Bot Character Avatar Pure Helpers ---",
        )

    def test_contract_catalog_counts_and_ids(self) -> None:
        res = _run_node_json(
            self.helpers_js
            + r"""
console.log(JSON.stringify({
  chars: BOT_AVATAR_CHARACTERS.map(c => c.id),
  shapes: BOT_AVATAR_SHAPES.map(s => s.id),
  colors: BOT_AVATAR_COLORS.map(c => c.id),
}));
"""
        )
        self.assertEqual(tuple(res["chars"]), EXPECTED_CHARACTERS)
        self.assertEqual(tuple(res["shapes"]), EXPECTED_SHAPES)
        self.assertEqual(tuple(res["colors"]), EXPECTED_COLORS)

    def test_resolve_bot_avatar_explicit_override_inference_fallback_and_human_skip(self) -> None:
        res = _run_node_json(
            self.helpers_js
            + r"""
const humanByRole = resolveBotAvatar({ id: 'c3ibh36n', alias: 'Me', role: 'human' });
const humanByKind = resolveBotAvatar({ id: 'h2', alias: 'CEO', kind: 'human' });
const explicit = resolveBotAvatar({
  id: 'p-muse',
  alias: 'Muse',
  role: 'muse',
  avatar_character: 'spark',
  avatar_shape: 'hex',
  avatar_color: 'rose',
});
const invalidExplicit = resolveBotAvatar({
  id: 'p-muse',
  alias: 'Muse',
  role: 'muse',
  avatar_character: '../etc/passwd',
  avatar_shape: 'triangle',
  avatar_color: 'neon',
});
const inferred = {
  openbot: resolveBotAvatar({ id: 'ob1', alias: 'OpenBot-Host', kind: 'openbot-host' }),
  grokbot: resolveBotAvatar({ id: 'gb1', alias: 'GrokBot', role: 'grokbot' }),
  muse: resolveBotAvatar({ id: 'm1', alias: '뮤즈', role: 'web' }),
  claude: resolveBotAvatar({ id: 'c1', alias: 'Claude-Code', role: 'claude-code' }),
  codex: resolveBotAvatar({ id: 'cx1', alias: 'Codex', role: 'codex' }),
  herdr: resolveBotAvatar({ id: 'hd1', alias: '리드', kind: 'openbot' }),
  hermes: resolveBotAvatar({ id: 'hm1', alias: 'Hermes', role: 'hermes' }),
  hermesKo: resolveBotAvatar({ id: 'hm2', alias: '헤르메스', kind: 'openbot' }),
  nous: resolveBotAvatar({ id: 'ns1', alias: 'Nous', role: 'nous' }),
  nousKo: resolveBotAvatar({ id: 'ns2', alias: '누스', kind: 'openbot' }),
  pickle: resolveBotAvatar({ id: 'pk1', alias: '피클', role: 'pickle' }),
  bui: resolveBotAvatar({ id: 'bu1', alias: '부이', role: 'pickle' }),
  radar: resolveBotAvatar({ id: 'rd1', alias: '헌터', kind: 'openbot' }),
  spark: resolveBotAvatar({ id: 'sp1', alias: '브랜미', kind: 'openbot' }),
  shield: resolveBotAvatar({ id: 'sh1', alias: '시스', kind: 'openbot' }),
  sunbeam: resolveBotAvatar({ id: 'sb1', alias: '맥모닝', kind: 'openbot' }),
};
const fb1 = resolveBotAvatar({ id: 'custom-bot-42', alias: 'ZetaWorker', role: 'worker' });
const fb2 = resolveBotAvatar({ id: 'custom-bot-42', alias: 'ZetaWorker', role: 'worker' });
const payloadValid = buildBotAvatarPayload({ character: 'RADAR', shape: 'BADGE', color: 'OCEAN' });
const payloadInvalid = buildBotAvatarPayload({ character: 'bad', shape: 'bad', color: 'bad' });
const payloadReset = buildBotAvatarPayload({ character: '', shape: '', color: '' });
const rnd = pickRandomBotAvatar(() => 0.5);
console.log(JSON.stringify({
  humanByRole,
  humanByKind,
  explicit,
  invalidExplicit,
  inferred,
  fb1,
  fb2,
  payloadValid,
  payloadInvalid,
  payloadReset,
  rnd,
}));
"""
        )
        self.assertIsNone(res["humanByRole"])
        self.assertIsNone(res["humanByKind"])

        self.assertEqual(res["explicit"]["character"], "spark")
        self.assertEqual(res["explicit"]["shape"], "hex")
        self.assertEqual(res["explicit"]["color"], "rose")
        self.assertEqual(res["explicit"]["imageUrl"], "/assets/bot-avatars/spark.png")
        self.assertTrue(res["explicit"]["isCustom"])

        # Invalid explicit values are rejected and safely fall back to auto inference
        self.assertEqual(res["invalidExplicit"]["character"], "muse")
        self.assertEqual(res["invalidExplicit"]["shape"], "circle")
        self.assertEqual(res["invalidExplicit"]["color"], "mint")
        self.assertFalse(res["invalidExplicit"]["isCustom"])

        expected_defaults = {
            "openbot": ("openbot", "coral"),
            "grokbot": ("grokbot", "indigo"),
            "muse": ("muse", "mint"),
            "claude": ("claude", "amber"),
            "codex": ("codex", "emerald"),
            "herdr": ("herdr", "ocean"),
            "hermes": ("hermes", "ocean"),
            "hermesKo": ("hermes", "ocean"),
            "nous": ("nous", "amber"),
            "nousKo": ("nous", "amber"),
            "pickle": ("pickle", "mint"),
            "bui": ("bui", "amber"),
            "radar": ("radar", "ocean"),
            "spark": ("spark", "rose"),
            "shield": ("shield", "slate"),
            "sunbeam": ("sunbeam", "amber"),
        }
        for key, (exp_char, exp_color) in expected_defaults.items():
            with self.subTest(archetype=key):
                got = res["inferred"][key]
                self.assertEqual(got["character"], exp_char)
                self.assertEqual(got["color"], exp_color)
                self.assertEqual(got["shape"], "circle")
                self.assertEqual(got["imageUrl"], f"/assets/bot-avatars/{exp_char}.png")

        # Deterministic hash fallback for unknown bots
        self.assertEqual(res["fb1"], res["fb2"])
        self.assertIn(res["fb1"]["character"], EXPECTED_CHARACTERS)
        self.assertIn(res["fb1"]["color"], EXPECTED_COLORS)
        self.assertEqual(res["fb1"]["shape"], "circle")

        # Payload sanitization & random picker
        self.assertEqual(res["payloadValid"], {"character": "radar", "shape": "badge", "color": "ocean"})
        self.assertEqual(res["payloadInvalid"], {"character": "", "shape": "", "color": ""})
        self.assertEqual(res["payloadReset"], {"character": "", "shape": "", "color": ""})
        self.assertIn(res["rnd"]["character"], EXPECTED_CHARACTERS)
        self.assertIn(res["rnd"]["shape"], EXPECTED_SHAPES)
        self.assertIn(res["rnd"]["color"], EXPECTED_COLORS)


class BotAvatarStaticA11yAndSecurityTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.html = DASHBOARD_PATH.read_text(encoding="utf-8")
        parser = _ButtonCollector()
        parser.feed(cls.html)
        cls.buttons_by_id = parser.buttons_by_id

    def test_security_scripts_dialog_placement_and_wiring(self) -> None:
        for forbidden in ("innerHTML", "outerHTML", "insertAdjacentHTML", "state.peers", "eval(", "new Function"):
            with self.subTest(forbidden=forbidden):
                self.assertNotIn(forbidden, self.html)

        # Exactly 2 inline <script> blocks passing node --check
        scripts = _extract_scripts(self.html)
        self.assertEqual(len(scripts), 2)
        node = shutil.which("node")
        if node is not None:
            for idx, script in enumerate(scripts):
                with tempfile.NamedTemporaryFile("w", suffix=".js", encoding="utf-8", delete=True) as fh:
                    fh.write(script)
                    fh.flush()
                    proc = subprocess.run([node, "--check", fh.name], capture_output=True, text=True)
                    self.assertEqual(proc.returncode, 0, f"script[{idx}] failed node --check: {proc.stderr}")

        # #botAvatarDialog MUST be a top-level sibling AFTER #messengerDialog and use .showModal()
        m_start = self.html.index('<dialog id="messengerDialog"')
        m_end = self.html.index("</dialog>", m_start)
        av_idx = self.html.index('<dialog id="botAvatarDialog"')
        self.assertGreater(av_idx, m_end, "#botAvatarDialog must be sibling AFTER #messengerDialog")

        open_fn = _extract_js_block(self.html, "function openBotAvatarDialog(", "function closeBotAvatarDialog(")
        self.assertIn("dlg.showModal()", open_fn)

        # Required endpoints, helpers, image cache, and surfaces
        for required in (
            "'/api/peers/' + encodeURIComponent(peerId) + '/avatar'",
            "function resolveBotAvatar(peer)",
            "function createBotAvatarEl(peer,",
            "botAvatarImageCache",
            "new Image()",
            "/assets/bot-avatars/",
            'id="inspectorAvatarBtn"',
            'id="editorAvatarBtn"',
            'id="ktmRoomAvatarBtn"',
            'id="botAvatarDialog"',
            "botAvClipCircle",
            "botAvClipSquircle",
            "botAvClipHex",
            "botAvClipBadge",
        ):
            self.assertIn(required, self.html)

        # All 4 shapes & 8 colors present in CSS
        for sh in EXPECTED_SHAPES:
            self.assertIn(f".bot-av--shape-{sh}", self.html)
        for col in EXPECTED_COLORS:
            self.assertIn(f".bot-av--color-{col}", self.html)

    def test_aria_labels_i18n_transitions_and_wcag_aa_contrast(self) -> None:
        required_buttons = [
            "inspectorAvatarBtn",
            "editorAvatarBtn",
            "ktmRoomAvatarBtn",
            "botAvCloseBtn",
            "botAvRandomBtn",
            "botAvResetBtn",
            "botAvCancelBtn",
            "botAvSaveBtn",
        ]
        for bid in required_buttons:
            with self.subTest(button_id=bid):
                self.assertIn(bid, self.buttons_by_id)
                self.assertTrue(self.buttons_by_id[bid].get("aria-label", "").strip(), f"Missing aria-label on #{bid}")

        # KO/EN static language wiring in applyStaticLang()
        lang_block = _extract_js_block(self.html, "function applyStaticLang()", "function applyTheme(")
        for key in (
            "#inspectorAvatarBtn",
            "inspectorAvatarBtn",
            "ktmRoomAvatarBtn",
            "#botAvDialogTitle",
            "#botAvRandomBtn",
            "#botAvResetBtn",
            "#botAvSaveBtn",
            "#botAvCancelBtn",
        ):
            self.assertIn(key, lang_block)

        # Compositor-only transitions <= 180ms & prefers-reduced-motion in Bot Avatar CSS block
        av_css_start = self.html.index("/* --- Bot Character Avatar System & Picker (#botAvatarDialog) --- */")
        style_end = self.html.index("</style>", av_css_start)
        av_css = self.html[av_css_start:style_end]
        self.assertIn("@media (prefers-reduced-motion: reduce)", av_css)
        self.assertIn(":focus-visible", av_css)
        for m in re.finditer(r"transition\s*:\s*([^;}]+)", av_css):
            self.assertNotRegex(m.group(1), r"\b(width|height|left|right|top|bottom|margin|padding|all|border-color|background)\b")
            for ms in re.finditer(r"(\d+)ms", m.group(1)):
                self.assertLessEqual(int(ms.group(1)), 180)

        # WCAG AA >= 4.5:1 on all 8 bot avatar palettes (dark & light)
        for col in EXPECTED_COLORS:
            for sel in (f".bot-av--color-{col}", f':root[data-theme="light"] .bot-av--color-{col}'):
                with self.subTest(palette=sel):
                    fg = _parse_hex(_extract_css_decl(self.html, sel, "--bot-av-fg"))
                    bg = _parse_hex(_extract_css_decl(self.html, sel, "--bot-av-bg"))
                    ratio = _contrast(fg, bg)
                    self.assertGreaterEqual(ratio, 4.5, f"{sel} contrast {ratio:.2f}:1 < 4.5:1")

        # WCAG AA >= 4.5:1 on all dialog surfaces, tiles, buttons (dark & light)
        surface_selectors = [
            ".bot-av-trigger-btn",
            ':root[data-theme="light"] .bot-av-trigger-btn',
            "dialog.bot-av-dialog",
            ':root[data-theme="light"] dialog.bot-av-dialog',
            ".bot-av-head",
            ':root[data-theme="light"] .bot-av-head',
            ".bot-av-preview-card",
            ':root[data-theme="light"] .bot-av-preview-card',
            ".bot-av-sec-title",
            ':root[data-theme="light"] .bot-av-sec-title',
            ".bot-av-char-tile",
            ':root[data-theme="light"] .bot-av-char-tile',
            '.bot-av-char-tile[aria-pressed="true"]',
            ':root[data-theme="light"] .bot-av-char-tile[aria-pressed="true"]',
            ".bot-av-shape-btn",
            ':root[data-theme="light"] .bot-av-shape-btn',
            '.bot-av-shape-btn[aria-pressed="true"]',
            ':root[data-theme="light"] .bot-av-shape-btn[aria-pressed="true"]',
            ".bot-av-color-btn",
            ':root[data-theme="light"] .bot-av-color-btn',
            '.bot-av-color-btn[aria-pressed="true"]',
            ':root[data-theme="light"] .bot-av-color-btn[aria-pressed="true"]',
            ".bot-av-action-btn",
            ':root[data-theme="light"] .bot-av-action-btn',
            ".bot-av-primary-btn",
            ':root[data-theme="light"] .bot-av-primary-btn',
            ".bot-av-foot",
            ':root[data-theme="light"] .bot-av-foot',
        ]
        for sel in surface_selectors:
            with self.subTest(selector=sel):
                fg = _parse_hex(_extract_css_decl(self.html, sel, "color"))
                bg = _parse_hex(_extract_css_decl(self.html, sel, "background"))
                ratio = _contrast(fg, bg)
                self.assertGreaterEqual(ratio, 4.5, f"{sel} contrast {ratio:.2f}:1 < 4.5:1")


if __name__ == "__main__":
    unittest.main()
