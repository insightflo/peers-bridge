"""Web Dashboard Onboarding Round 6 (#155-#164) verification suite.

Covers:
  - #155 Mobile #fragment pairing URI builder in #tokenDialog (#mobilePairBlock)
  - #156 Pure inline SVG QR encoder (Version 1-10 byte mode, ECC L/M, DOM createElementNS)
  - #157 Unified onboarding dismiss localStorage key with one-way legacy migration
  - #158 Clickable #onboardingChecklistCard action buttons (.ob-card-item-btn)
  - #159 Unified 5-step #onboardingChecklistCard powered by computeWorkspaceOnboardingSteps
  - #160 Inline transform:scaleX progress bar & Re-open Setup Guide button
  - #161 Step 1 Hub URL copy + 1-click live connection probe badge
  - #162 Step 2 roving keyboard focus & aria-describedby on 5 bot choice cards
  - #163 Step 3 elapsed wait timer (zero leak on close), disabled chat hint & refresh toast
  - #164 #getStartedDialog 3 quick bot preset chips & unified Skip/Dismiss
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


def _extract_scripts(html: str) -> list[str]:
    return [m.group(1) for m in re.finditer(r"<script\b[^>]*>([\s\S]*?)</script>", html, re.IGNORECASE)]


def _extract_block(html: str, start_marker: str, end_marker: str) -> str:
    start = html.index(start_marker)
    end = html.index(end_marker, start)
    return html[start:end]


def _run_node_json(js_body: str) -> dict:
    node = shutil.which("node")
    if node is None:
        raise unittest.SkipTest("node is required for JS behavioral tests")
    with tempfile.NamedTemporaryFile("w", suffix=".js", encoding="utf-8", delete=True) as fh:
        fh.write(js_body)
        fh.flush()
        proc = subprocess.run([node, fh.name], capture_output=True, text=True, check=False)
    if proc.returncode != 0:
        raise AssertionError(f"Node execution failed (rc={proc.returncode}):\n{proc.stderr}")
    return json.loads(proc.stdout)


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


class _TagCollector(HTMLParser):
    def __init__(self) -> None:
        super().__init__()
        self.by_id: dict[str, tuple[str, dict[str, str | None]]] = {}

    def handle_starttag(self, tag: str, attrs: list[tuple[str, str | None]]) -> None:
        attr_map = {k.lower(): v for k, v in attrs}
        el_id = attr_map.get("id")
        if el_id:
            self.by_id[el_id] = (tag.lower(), attr_map)


class WebOnboardingR6StaticAndSecurityTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.html = DASHBOARD_PATH.read_text(encoding="utf-8")
        collector = _TagCollector()
        collector.feed(cls.html)
        cls.elements = collector.by_id

    def test_required_ids_and_defaults(self) -> None:
        required_ids = [
            "mobilePairBlock",
            "pairIncludeToken",
            "copyMobilePairUriBtn",
            "toggleMobilePairQrBtn",
            "mobilePairQrBox",
            "mobilePairQrFrame",
            "onboardingCardProgressTrack",
            "onboardingCardProgressFill",
            "onboardingReopenGuideBtn",
            "obCopyHubUrlBtn",
            "obTestConnBtn",
            "obConnBadge",
            "obLiveMeta",
            "obOpenChatHint",
            "gsQuickPresetChips",
        ]
        for el_id in required_ids:
            with self.subTest(id=el_id):
                self.assertIn(el_id, self.elements, f"Missing element #{el_id}")

        # #155: Token inclusion checkbox MUST default to OFF (unchecked)
        tag, attrs = self.elements["pairIncludeToken"]
        self.assertEqual(tag, "input")
        self.assertEqual(attrs.get("type"), "checkbox")
        self.assertNotIn("checked", attrs, "#pairIncludeToken must default OFF for safety")

        # #156: QR box starts hidden and toggle exposes aria-expanded / aria-controls
        _, qr_box_attrs = self.elements["mobilePairQrBox"]
        self.assertIn("hidden", qr_box_attrs)
        _, qr_btn_attrs = self.elements["toggleMobilePairQrBtn"]
        self.assertEqual(qr_btn_attrs.get("aria-expanded"), "false")
        self.assertEqual(qr_btn_attrs.get("aria-controls"), "mobilePairQrBox")

        # #160: Progress track uses transform:scaleX(0) and accessible progressbar role
        _, track_attrs = self.elements["onboardingCardProgressTrack"]
        self.assertEqual(track_attrs.get("role"), "progressbar")
        self.assertEqual(track_attrs.get("aria-valuemax"), "5")
        _, fill_attrs = self.elements["onboardingCardProgressFill"]
        self.assertIn("transform:scaleX(0)", fill_attrs.get("style") or "")

        # #164: 3 quick preset chips inside #gsQuickPresetChips
        chips_html = _extract_block(self.html, '<div id="gsQuickPresetChips"', "</div>")
        presets = re.findall(r'data-gs-preset="([^"]+)"', chips_html)
        self.assertEqual(presets, ["coding-cli", "openbot", "webhook"])

        # All new interactive buttons have aria-label
        for btn_id in (
            "copyMobilePairUriBtn",
            "toggleMobilePairQrBtn",
            "onboardingReopenGuideBtn",
            "obCopyHubUrlBtn",
            "obTestConnBtn",
        ):
            with self.subTest(aria_button=btn_id):
                btag, battrs = self.elements[btn_id]
                self.assertEqual(btag, "button")
                self.assertTrue((battrs.get("aria-label") or "").strip())

    def test_security_zero_inner_html_zero_pairing_query_tokens_and_scripts_valid(self) -> None:
        # Document-wide zero innerHTML / XSS sinks
        for forbidden in ("innerHTML", "outerHTML", "insertAdjacentHTML", "eval(", "new Function"):
            with self.subTest(forbidden=forbidden):
                self.assertNotIn(forbidden, self.html)

        # Zero query-string ?token= or &token= in R6 pure helpers, pairing HTML, and pairing runtime
        r6_helpers = _extract_block(
            self.html,
            "// --- Onboarding R6 Pure Helpers (#155-#164) ---",
            "// --- End Onboarding R6 Pure Helpers ---",
        )
        pair_html = _extract_block(self.html, '<div id="mobilePairBlock"', "</form>")
        pair_runtime = _extract_block(self.html, "function currentMobilePairUri()", "if ($('installCopyHubOrigin'))")
        for label, chunk in (("r6_helpers", r6_helpers), ("pair_html", pair_html), ("pair_runtime", pair_runtime)):
            with self.subTest(section=label):
                self.assertNotRegex(chunk, r"[?&]token=", f"Forbidden query-string token found in {label}")

        # QR renderer MUST use createElementNS('http://www.w3.org/2000/svg', ...)
        self.assertIn("document.createElementNS(svgNS, 'svg')", pair_runtime)
        self.assertIn("http://www.w3.org/2000/svg", pair_runtime)

        # setTxt definition untouched (required by test_dashboard_i18n.py)
        self.assertIn("const setTxt = (sel, ko, en) => { const n = document.querySelector(sel);", self.html)

        # Preserved Post-v0.80 substrings
        self.assertIn("transform:scaleX(0)", self.html)
        self.assertIn("'scaleX(' + computed.progressRatio", self.html)

        # Node syntax check on every <script> block
        scripts = _extract_scripts(self.html)
        self.assertEqual(len(scripts), 2)
        node = shutil.which("node")
        if node is not None:
            for idx, script in enumerate(scripts):
                with tempfile.NamedTemporaryFile("w", suffix=".js", encoding="utf-8", delete=True) as fh:
                    fh.write(script)
                    fh.flush()
                    proc = subprocess.run([node, "--check", fh.name], capture_output=True, text=True)
                    self.assertEqual(proc.returncode, 0, f"script[{idx}] failed node --check:\n{proc.stderr}")

    def test_css_transitions_hover_guard_and_wcag_aa_contrast(self) -> None:
        r2_start = self.html.index("/* --- R2 UX Polish:")
        style_end = self.html.index("</style>", r2_start)
        css_tail = self.html[r2_start:style_end]

        for m in re.finditer(r"transition\s*:\s*([^;}]+)", css_tail):
            val = m.group(1)
            self.assertNotRegex(
                val,
                r"\b(width|height|left|right|top|bottom|margin|padding|all)\b",
                f"Disallowed layout transition: {val!r}",
            )

        r6_css = _extract_block(
            self.html,
            "/* --- Onboarding R6 (#155-#164):",
            "@media (prefers-reduced-motion: no-preference)",
        )
        for m in re.finditer(r"transition\s*:\s*([^;}]+)", r6_css):
            for ms in re.finditer(r"(\d+)ms", m.group(1)):
                self.assertLessEqual(int(ms.group(1)), 150, f"R6 transition exceeds 150ms: {m.group(1)!r}")

        # Hover rules nested properly inside @media (prefers-reduced-motion: no-preference) { @media (hover: hover) { ... } }
        self.assertNotIn(":hover", r6_css)
        nested_hover = re.search(
            r"@media\s*\(\s*prefers-reduced-motion\s*:\s*no-preference\s*\)\s*\{\s*@media\s*\(\s*hover\s*:\s*hover\s*\)\s*\{([\s\S]*?)\}\s*\}",
            css_tail,
        )
        self.assertIsNotNone(nested_hover)
        self.assertIn(".ob-card-item-btn:hover", nested_hover.group(1))

        # WCAG AA >= 4.5:1 on new dark & light surfaces/badges/buttons
        contrast_pairs = [
            (".ob-card-reopen", "color", "background"),
            (':root[data-theme="light"] .ob-card-reopen', "color", "background"),
            (".ob-card-item-btn.is-active", "color", "background"),
            (':root[data-theme="light"] .ob-card-item-btn.is-active', "color", "background"),
            (".ob-conn-badge", "color", "background"),
            (':root[data-theme="light"] .ob-conn-badge', "color", "background"),
            (".ob-conn-badge.is-ok", "color", "background"),
            (':root[data-theme="light"] .ob-conn-badge.is-ok', "color", "background"),
            (".ob-conn-badge.is-err", "color", "background"),
            (':root[data-theme="light"] .ob-conn-badge.is-err', "color", "background"),
            (".gs-preset-chip", "color", "background"),
            (':root[data-theme="light"] .gs-preset-chip', "color", "background"),
            (".gs-preset-chip.is-selected", "color", "background"),
            (':root[data-theme="light"] .gs-preset-chip.is-selected', "color", "background"),
        ]
        for sel, fg_p, bg_p in contrast_pairs:
            with self.subTest(selector=sel):
                fg = _parse_hex(_extract_css_decl(self.html, sel, fg_p))
                bg = _parse_hex(_extract_css_decl(self.html, sel, bg_p))
                ratio = _contrast(fg, bg)
                self.assertGreaterEqual(ratio, 4.5, f"{sel} contrast {ratio:.2f}:1 < 4.5:1")

    def test_interactive_onboarding_contracts(self) -> None:
        # #158 & #159: Checklist card renders 5 steps from computeWorkspaceOnboardingSteps as .ob-card-item-btn
        card_fn = _extract_block(
            self.html,
            "function renderOnboardingChecklistCard()",
            "function markOnboardingMilestone(",
        )
        self.assertIn("computeWorkspaceOnboardingSteps(", card_fn)
        self.assertIn("ob-card-item ob-card-item-btn", card_fn)
        self.assertIn("onboardingCardProgressFill", card_fn)

        # #162: Roving tabindex & aria-describedby in #obChoiceGrid
        ob_block = _extract_block(
            self.html,
            "// --- First-Time Installer Onboarding Wizard (#onboardingDialog) ---",
            "function syncThemeButton()",
        )
        self.assertIn("aria-describedby", ob_block)
        self.assertIn("obChoiceDesc-", ob_block)
        for key_name in ("ArrowRight", "ArrowLeft", "ArrowDown", "ArrowUp", "Home", "End"):
            self.assertIn(key_name, ob_block)

        # #163: Live timer cleanup on dialog close + refresh summary toast
        self.assertIn("clearInterval(obLiveTimerId)", ob_block)
        self.assertIn("addEventListener('close', () => { stopOnboardingLiveTimer()", ob_block)
        self.assertIn("formatElapsedMmSs(", ob_block)
        self.assertIn("showToast(", ob_block)

        # #157 & #164: Unified dismiss across #obDismissBtn, #onboardingDismissBtn, and #gsSkipSetupBtn
        self.assertIn("writeUnifiedOnboardingDismissed(", ob_block)
        gs_skip = _extract_block(self.html, "if ($('gsSkipSetupBtn'))", "if ($('gsQuickInput'))")
        self.assertIn("writeUnifiedOnboardingDismissed(", gs_skip)


class WebOnboardingR6NodeBehavioralTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        html = DASHBOARD_PATH.read_text(encoding="utf-8")
        cls.r6_10_js = _extract_block(
            html,
            "// --- R6-10 UX Pure Helpers ---",
            "// --- End R6-10 UX Pure Helpers ---",
        )
        cls.post_v080_js = _extract_block(
            html,
            "// --- Post-v0.8.0 UX Pure Helpers ---",
            "// --- End Post-v0.8.0 UX Pure Helpers ---",
        )
        cls.r6_onb_js = _extract_block(
            html,
            "// --- Onboarding R6 Pure Helpers (#155-#164) ---",
            "// --- End Onboarding R6 Pure Helpers ---",
        )

    def test_mobile_pairing_fragment_uri_builder(self) -> None:
        res = _run_node_json(
            self.r6_onb_js
            + r"""
const uriNoTok = buildMobilePairingFragmentUri({
 origin: 'https://peers.insightflo.si/',
 hubName: 'Main Hub',
 includeToken: false,
 savedToken: 'tok-secret-999',
});
const uriWithTok = buildMobilePairingFragmentUri({
 origin: 'https://peers.insightflo.si',
 hubName: 'Main Hub',
 includeToken: true,
 savedToken: 'tok-secret-999',
});
const uriDefaultName = buildMobilePairingFragmentUri({
 origin: 'http://127.0.0.1:7899',
 includeToken: true,
 savedToken: '',
});
const pNo = new URLSearchParams(uriNoTok.split('#')[1] || '');
const pYes = new URLSearchParams(uriWithTok.split('#')[1] || '');
const pDef = new URLSearchParams(uriDefaultName.split('#')[1] || '');
console.log(JSON.stringify({
 uriNoTok,
 uriWithTok,
 uriDefaultName,
 noTokHasTokenParam: pNo.has('token'),
 noTokUrl: pNo.get('url'),
 noTokName: pNo.get('name'),
 yesTokUrl: pYes.get('url'),
 yesTokName: pYes.get('name'),
 yesTokVal: pYes.get('token'),
 defName: pDef.get('name'),
 defHasToken: pDef.has('token'),
}));
"""
        )
        self.assertTrue(res["uriNoTok"].startswith("peersbridge://pair#"))
        self.assertTrue(res["uriWithTok"].startswith("peersbridge://pair#"))
        self.assertNotIn("?token=", res["uriNoTok"])
        self.assertNotIn("?token=", res["uriWithTok"])
        self.assertNotIn("tok-secret-999", res["uriNoTok"])
        self.assertFalse(res["noTokHasTokenParam"])
        self.assertEqual(res["noTokUrl"], "https://peers.insightflo.si")
        self.assertEqual(res["noTokName"], "Main Hub")
        self.assertEqual(res["yesTokUrl"], "https://peers.insightflo.si")
        self.assertEqual(res["yesTokName"], "Main Hub")
        self.assertEqual(res["yesTokVal"], "tok-secret-999")
        self.assertEqual(res["defName"], "127.0.0.1:7899")
        self.assertFalse(res["defHasToken"])

    def test_pure_qr_svg_encoder_matrix_and_finder_patterns(self) -> None:
        res = _run_node_json(
            self.r6_onb_js
            + r"""
const uriShort = buildMobilePairingFragmentUri({
 origin: 'https://peers.insightflo.si',
 hubName: 'Office',
 includeToken: false,
 savedToken: '',
});
const uriLong = buildMobilePairingFragmentUri({
 origin: 'https://peers.insightflo.si',
 hubName: 'Production-Cluster-Hub',
 includeToken: true,
 savedToken: 'a1b2c3d4e5f6a7b8c9d0e1f2a3b4c5d6e7f8a9b0c1d2e3f4a5b6c7d8e9f01234',
});

function checkFinder(modules, top, left) {
 const expected = [
  [1,1,1,1,1,1,1],
  [1,0,0,0,0,0,1],
  [1,0,1,1,1,0,1],
  [1,0,1,1,1,0,1],
  [1,0,1,1,1,0,1],
  [1,0,0,0,0,0,1],
  [1,1,1,1,1,1,1],
 ];
 for (let r = 0; r < 7; r++) {
  for (let c = 0; c < 7; c++) {
   if (modules[top + r][left + c] !== expected[r][c]) return false;
  }
 }
 return true;
}

function summarize(str) {
 const m = encodeQrMatrix(str, 'M');
 if (!m) return { ok: false };
 const s = m.size;
 const isSquare = m.modules.length === s && m.modules.every(row => row.length === s);
 const tl = checkFinder(m.modules, 0, 0);
 const tr = checkFinder(m.modules, 0, s - 7);
 const bl = checkFinder(m.modules, s - 7, 0);
 const darkMod = m.modules[4 * m.version + 9][8] === 1;
 const timingOk = m.modules[6][8] === 1 && m.modules[6][9] === 0 && m.modules[8][6] === 1 && m.modules[9][6] === 0;
 const path = buildQrSvgPath(m, 4);
 return {
  ok: true,
  version: m.version,
  ecc: m.ecc,
  size: s,
  expectedSize: 4 * m.version + 17,
  isSquare,
  tl,
  tr,
  bl,
  darkMod,
  timingOk,
  pathStartsM: path.startsWith('M'),
  pathLen: path.length,
 };
}

console.log(JSON.stringify({
 shortQr: summarize(uriShort),
 longQr: summarize(uriLong),
}));
"""
        )
        for label in ("shortQr", "longQr"):
            with self.subTest(case=label):
                q = res[label]
                self.assertTrue(q["ok"])
                self.assertGreaterEqual(q["version"], 1)
                self.assertLessEqual(q["version"], 10)
                self.assertEqual(q["size"], q["expectedSize"])
                self.assertTrue(q["isSquare"])
                self.assertTrue(q["tl"], "Invalid top-left 7x7 finder pattern")
                self.assertTrue(q["tr"], "Invalid top-right 7x7 finder pattern")
                self.assertTrue(q["bl"], "Invalid bottom-left 7x7 finder pattern")
                self.assertTrue(q["darkMod"], "Missing ISO dark module at (4v+9, 8)")
                self.assertTrue(q["timingOk"], "Invalid timing pattern")
                self.assertTrue(q["pathStartsM"])
                self.assertGreater(q["pathLen"], 200)
        # Long payload with 64-char token exercises V7+ version info bits cleanly
        self.assertGreaterEqual(res["longQr"]["version"], 7)

    def test_unified_dismiss_key_migration_and_store_compatibility(self) -> None:
        res = _run_node_json(
            self.r6_10_js
            + "\n"
            + self.r6_onb_js
            + r"""
function makeStorage(initial = []) {
 const map = new Map(initial);
 return {
  getItem: k => map.has(k) ? map.get(k) : null,
  setItem: (k, v) => map.set(k, String(v)),
  removeItem: k => map.delete(k),
  dump: () => Object.fromEntries(map.entries()),
 };
}

// 1. Fresh storage is not dismissed
const sFresh = makeStorage();
const freshRead = readUnifiedOnboardingDismissed(sFresh);

// 2. Legacy key migrates one-way to peers_bridge.onboardingDismissed
const sLegacy = makeStorage([['peers_onboard_dismissed', '1']]);
const legacyRead = readUnifiedOnboardingDismissed(sLegacy);
const legacyAfter = sLegacy.dump();

// 3. createOnboardingStore respects legacy migration & preserves room/cmdk milestones
const sStore = makeStorage([['peers_onboard_dismissed', '1']]);
const store = createOnboardingStore(sStore);
store.complete('room');
store.complete('cmdk');
const storeState = store.getState();
const storeDump = sStore.dump();

// 4. writeUnifiedOnboardingDismissed writes canonical key only and removes legacy key
const sWrite = makeStorage([['peers_onboard_dismissed', '1']]);
writeUnifiedOnboardingDismissed(sWrite, true);
const writeDump = sWrite.dump();

console.log(JSON.stringify({
 freshRead,
 legacyRead,
 legacyAfter,
 storeState,
 storeDump,
 writeDump,
}));
"""
        )
        self.assertFalse(res["freshRead"])
        self.assertTrue(res["legacyRead"])
        self.assertEqual(res["legacyAfter"], {"peers_bridge.onboardingDismissed": "1"})
        self.assertTrue(res["storeState"]["dismissed"])
        self.assertEqual(res["storeState"]["done"], ["room", "cmdk"])
        self.assertEqual(res["storeDump"]["peers_bridge.onboardingDismissed"], "1")
        self.assertNotIn("peers_onboard_dismissed", res["storeDump"])
        self.assertEqual(res["writeDump"], {"peers_bridge.onboardingDismissed": "1"})

    def test_elapsed_timer_formatter_and_quick_bot_presets(self) -> None:
        res = _run_node_json(
            self.post_v080_js
            + "\n"
            + self.r6_onb_js
            + r"""
const times = [0, 900, 12000, 65400, 601000].map(formatElapsedMmSs);
const drafts = GS_QUICK_PRESETS.map(p => ({
 id: p.id,
 enDraft: parseQuickBotDraft(p.promptEn),
 koDraft: parseQuickBotDraft(p.promptKo),
}));
console.log(JSON.stringify({ times, drafts }));
"""
        )
        self.assertEqual(res["times"], ["00:00", "00:00", "00:12", "01:05", "10:01"])
        self.assertEqual([d["id"] for d in res["drafts"]], ["coding-cli", "openbot", "webhook"])
        self.assertEqual(res["drafts"][0]["enDraft"]["presetKey"], "claude")
        self.assertEqual(res["drafts"][1]["enDraft"]["presetKey"], "openbot")
        self.assertEqual(res["drafts"][2]["enDraft"]["botType"], "cloud")


if __name__ == "__main__":
    unittest.main()
