"""Web Dashboard Onboarding Round 7 (#165-#174) verification suite.

Covers:
  - #165 #tokenInput accessible show/hide inline SVG toggle + close reset
  - #166 10-second clipboard auto-clear countdown on #copySavedToken (focus-guarded, zero leak on close)
  - #167 Sanitized Copy Error Details (#tokenCopyErrorBtn) & Copy peers doctor (#tokenCopyDoctorBtn)
  - #168 Probe attempt counter & last-success timestamp in runTokenProbe (tokenProbeMeta)
  - #169 Focus trap & required-auth ESC/cancel guard on openToken(true)
  - #170 Token Included warning badge (#installTokenWarnBadge) & <YOUR_HUB_TOKEN> masked preview + reveal toggle
  - #171 Empty-token guard on #installCopyHubToken -> openToken(false) & Switch Hub (#tokenSwitchHubBtn)
  - #172 Unified accessible failure toasts (role="status" aria-live="polite" + announceSr preserved)
  - #173 onboarding.* i18n namespace, static data-i18n headers, FOIC reduction & #langToggle audit
  - #174 Onboarding all-done .empty-state, 0-peer Open Setup Guide CTA, #gsTemplateGrid aria-pressed & :focus-visible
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


class WebOnboardingR7StaticAndSecurityTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.html = DASHBOARD_PATH.read_text(encoding="utf-8")
        collector = _TagCollector()
        collector.feed(cls.html)
        cls.elements = collector.by_id

    def test_required_r7_ids_attributes_and_dom_order(self) -> None:
        required_ids = [
            "tokenInputRevealBtn",
            "tokenFlowStep2",
            "tokenCopyErrorBtn",
            "tokenCopyDoctorBtn",
            "tokenStep2DiagMeta",
            "tokenConnBannerText",
            "tokenConnBannerMeta",
            "tokenSwitchHubBtn",
            "installTokenWarnBadge",
            "installRevealSnippetBtn",
        ]
        for el_id in required_ids:
            with self.subTest(id=el_id):
                self.assertIn(el_id, self.elements, f"Missing element #{el_id}")

        # #165: #tokenInputRevealBtn has aria-pressed="false", aria-label, inline SVG, zero emoji
        btn_tag, btn_attrs = self.elements["tokenInputRevealBtn"]
        self.assertEqual(btn_tag, "button")
        self.assertEqual(btn_attrs.get("aria-pressed"), "false")
        self.assertTrue((btn_attrs.get("aria-label") or "").strip())
        reveal_markup = _extract_block(self.html, '<button type="button" id="tokenInputRevealBtn"', "</button>")
        self.assertIn("<svg", reveal_markup)
        self.assertNotRegex(reveal_markup, r"[\U0001F300-\U0001FAFF\u2600-\u27BF]")

        # #169: #mcpDialog remains strictly BEFORE #tokenDialog in DOM order
        self.assertLess(
            self.html.index('<dialog id="mcpDialog"'),
            self.html.index('<dialog id="tokenDialog"'),
        )

        # #173: #langToggle stays inside mtmTitlePrefs section
        prefs_sec = _extract_block(self.html, '<div id="mtmTitlePrefs"', "</div>\n     </div>")
        self.assertIn('id="langToggle"', prefs_sec)

        # #172: Status banners and toasts carry role="status" and aria-live="polite"
        for live_id in (
            "toastNotice",
            "ktmToast",
            "tokenConnBanner",
            "obConnBadge",
            "obMeStatus",
            "obLiveBanner",
            "installTokenWarnBadge",
        ):
            with self.subTest(live_region=live_id):
                _, attrs = self.elements[live_id]
                self.assertEqual(attrs.get("role"), "status")
                self.assertEqual(attrs.get("aria-live"), "polite")

        # #173: Static onboarding dialog headers carry data-i18n="onboarding.*"
        expected_i18n_ids = {
            "obTitle": "onboarding.dialog.title",
            "obStepTab1": "onboarding.step1.tab",
            "obStepTab2": "onboarding.step2.tab",
            "obStepTab3": "onboarding.step3.tab",
            "gsDialogTitle": "onboarding.gs.title",
            "gsQuickTitle": "onboarding.gs.quick_title",
            "tokenDescription": "onboarding.token.description",
        }
        for el_id, expected_key in expected_i18n_ids.items():
            with self.subTest(i18n_el=el_id):
                _, attrs = self.elements[el_id]
                self.assertEqual(attrs.get("data-i18n"), expected_key)

    def test_security_zero_inner_html_zero_query_tokens_zero_hub_token_and_scripts_valid(self) -> None:
        # Zero innerHTML / XSS sinks across dashboard.html
        for forbidden in ("innerHTML", "outerHTML", "insertAdjacentHTML", "eval(", "new Function"):
            with self.subTest(forbidden=forbidden):
                self.assertNotIn(forbidden, self.html)

        # CRITICAL (#170): NEVER write <HUB_TOKEN> in dashboard.html (use <YOUR_HUB_TOKEN>)
        self.assertNotIn("<HUB_TOKEN>", self.html)

        # Zero ?token= or &token= in R7 sections
        r7_helpers = _extract_block(
            self.html,
            "// --- Onboarding R7 Pure Helpers (#165-#174) ---",
            "// --- End Onboarding R7 Pure Helpers ---",
        )
        token_dialog_html = _extract_block(self.html, '<dialog id="tokenDialog"', "</dialog>")
        install_html = _extract_block(self.html, '<details id="installDetails"', "</details>")
        for label, chunk in (
            ("r7_helpers", r7_helpers),
            ("token_dialog_html", token_dialog_html),
            ("install_html", install_html),
        ):
            with self.subTest(section=label):
                self.assertNotRegex(chunk, r"[?&]token=", f"Forbidden query-string token in {label}")

        # setTxt definition untouched (required by test_dashboard_i18n.py)
        self.assertIn(
            "const setTxt = (sel, ko, en) => { const n = document.querySelector(sel);",
            self.html,
        )

        # announceSr preserved inside showToast (required by test_dashboard_ux_r6_10.py)
        toast_fn = _extract_block(self.html, "function showToast(", "// --- R1 UX Pure Helpers ---")
        self.assertIn("announceSr(", toast_fn)
        self.assertIn("node.setAttribute('role', 'status')", toast_fn)
        self.assertIn("node.setAttribute('aria-live', 'polite')", toast_fn)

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

    def test_onboarding_i18n_namespace_complete(self) -> None:
        i18n_block = _extract_block(self.html, "const I18N = Object.freeze({", "});")
        entries = dict(
            re.findall(
                r"'([^']+)':\s*\{\s*ko:\s*'([^']+)',\s*en:\s*'([^']+)',\s*\}",
                i18n_block,
                re.S,
            )
            and [
                (m.group(1), (m.group(2), m.group(3)))
                for m in re.finditer(
                    r"'([^']+)':\s*\{\s*ko:\s*'([^']+)',\s*en:\s*'([^']+)',\s*\}",
                    i18n_block,
                    re.S,
                )
            ]
        )
        # Preserve existing chat.history.* keys
        self.assertIn("chat.history.footer", entries)
        self.assertIn("chat.history.open_all_room", entries)

        # Verify onboarding.* keys exist with non-empty KO and EN copy
        onboarding_keys = [k for k in entries if k.startswith("onboarding.")]
        self.assertGreaterEqual(len(onboarding_keys), 10)
        for key in onboarding_keys:
            ko, en = entries[key]
            with self.subTest(key=key):
                self.assertTrue(ko.strip(), f"Empty KO copy for {key}")
                self.assertTrue(en.strip(), f"Empty EN copy for {key}")

        # Every data-i18n="onboarding.*" in HTML must exist in I18N
        for ref_key in set(re.findall(r'data-i18n="(onboarding\.[^"]+)"', self.html)):
            with self.subTest(referenced_key=ref_key):
                self.assertIn(ref_key, entries, f"Referenced data-i18n key missing from I18N: {ref_key}")

    def test_css_transitions_hover_guard_focus_visible_and_wcag_aa_contrast(self) -> None:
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

        r7_css = _extract_block(
            self.html,
            "/* --- Onboarding R7 (#165-#174):",
            "@media (prefers-reduced-motion: no-preference)",
        )
        for m in re.finditer(r"transition\s*:\s*([^;}]+)", r7_css):
            for ms in re.finditer(r"(\d+)ms", m.group(1)):
                self.assertLessEqual(int(ms.group(1)), 150, f"R7 transition exceeds 150ms: {m.group(1)!r}")

        # Zero raw :hover rules in R7 block
        self.assertNotIn(":hover", r7_css)

        # High-contrast :focus-visible outline on .empty-state-cta
        self.assertIn(".empty-state-cta:focus-visible{", r7_css)
        self.assertIn(':root[data-theme="light"] .empty-state-cta:focus-visible{', r7_css)

        # WCAG AA >= 4.5:1 on all new dark & light surfaces/badges/buttons
        contrast_pairs = [
            (".token-reveal-btn", "color", "background"),
            (':root[data-theme="light"] .token-reveal-btn', "color", "background"),
            (".token-switch-hub-btn", "color", "background"),
            (':root[data-theme="light"] .token-switch-hub-btn', "color", "background"),
            (".token-probe-meta", "color", "background"),
            (':root[data-theme="light"] .token-probe-meta', "color", "background"),
            (".token-flow-err-btn", "color", "background"),
            (':root[data-theme="light"] .token-flow-err-btn', "color", "background"),
            (".install-token-warn-badge", "color", "background"),
            (':root[data-theme="light"] .install-token-warn-badge', "color", "background"),
            (".install-reveal-btn", "color", "background"),
            (':root[data-theme="light"] .install-reveal-btn', "color", "background"),
            (".toast-notice.error", "color", "background"),
            (':root[data-theme="light"] .toast-notice.error', "color", "background"),
            (".ob-complete-state", "color", "background"),
            (':root[data-theme="light"] .ob-complete-state', "color", "background"),
        ]
        for sel, fg_p, bg_p in contrast_pairs:
            with self.subTest(selector=sel):
                fg = _parse_hex(_extract_css_decl(self.html, sel, fg_p))
                bg = _parse_hex(_extract_css_decl(self.html, sel, bg_p))
                ratio = _contrast(fg, bg)
                self.assertGreaterEqual(ratio, 4.5, f"{sel} contrast {ratio:.2f}:1 < 4.5:1")

    def test_runtime_contracts_for_r7_behaviors(self) -> None:
        # #166: 10-second clipboard auto-clear countdown + focus guard + close cleanup
        copy_saved_block = _extract_block(
            self.html,
            "if ($('copySavedToken')) $('copySavedToken').addEventListener('click'",
            "if ($('tokenInputRevealBtn'))",
        )
        self.assertIn("savedTokenClearRemaining = 10", copy_saved_block)
        self.assertIn("document.hasFocus()", copy_saved_block)
        self.assertIn("navigator.clipboard.writeText('')", copy_saved_block)

        close_block = _extract_block(
            self.html,
            "$('tokenDialog').addEventListener('close', () => {",
            "function syncOnlineState()",
        )
        self.assertIn("resetTokenInputReveal()", close_block)
        self.assertIn("clearSavedTokenCountdown(true)", close_block)

        # #168: Probe counter & lastSuccessAt inside runTokenProbe
        probe_block = _extract_block(self.html, "async function runTokenProbe(", "function openToken(")
        self.assertIn("tokenProbeMeta.attempts += 1", probe_block)
        self.assertIn("tokenProbeMeta.lastSuccessAt = new Date().toISOString()", probe_block)

        # #169: Focus trap & required-auth ESC/cancel guard on #tokenDialog
        trap_block = _extract_block(
            self.html,
            "$('tokenDialog').addEventListener('cancel',",
            "$('tokenDialog').addEventListener('close',",
        )
        self.assertIn("if (tokenDialogRequired)", trap_block)
        self.assertIn("event.key === 'Escape' && tokenDialogRequired", trap_block)
        self.assertIn("nextFocusTrapIndex(", trap_block)

        # #171: Empty-token guard on #installCopyHubToken -> openToken(false)
        install_copy_block = _extract_block(
            self.html,
            "if ($('installCopyHubToken'))",
            "function saveToken(",
        )
        self.assertIn("openToken(false)", install_copy_block)

        # #174: Completion .empty-state in renderOnboardingChecklistCard + aria-pressed on #gsTemplateGrid
        card_fn = _extract_block(
            self.html,
            "function renderOnboardingChecklistCard()",
            "function markOnboardingMilestone(",
        )
        self.assertIn("empty-state ob-complete-state", card_fn)
        self.assertIn("onboardingCompleteDismissBtn", card_fn)

        gs_grid_block = _extract_block(
            self.html,
            "const grid = $('gsTemplateGrid');",
            "function renderGetStartedIfOpen()",
        )
        self.assertIn("card.setAttribute('aria-pressed'", gs_grid_block)
        self.assertIn("useBtn.setAttribute('aria-pressed'", gs_grid_block)


class WebOnboardingR7NodeBehavioralTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        html = DASHBOARD_PATH.read_text(encoding="utf-8")
        cls.i18n_js = _extract_block(html, "const I18N = Object.freeze({", "// Untrusted strings")
        cls.r7_js = _extract_block(
            html,
            "// --- Onboarding R7 Pure Helpers (#165-#174) ---",
            "// --- End Onboarding R7 Pure Helpers ---",
        )

    def test_token_input_reveal_toggle_and_close_reset(self) -> None:
        res = _run_node_json(
            self.r7_js
            + r"""
function makeEl(initType = 'password') {
 const attrs = { 'aria-pressed': 'false', 'aria-label': '토큰 표시' };
 return {
  type: initType,
  title: '',
  setAttribute(k, v) { attrs[k] = String(v); },
  getAttribute(k) { return attrs[k]; },
  attrs,
 };
}
const inp = makeEl('password');
const btn = makeEl();

setTokenInputVisibility(inp, btn, true, 'ko');
const shownKo = { type: inp.type, pressed: btn.getAttribute('aria-pressed'), aria: btn.getAttribute('aria-label') };

setTokenInputVisibility(inp, btn, true, 'en');
const shownEn = { type: inp.type, pressed: btn.getAttribute('aria-pressed'), aria: btn.getAttribute('aria-label') };

// Simulate dialog close reset
setTokenInputVisibility(inp, btn, false, 'ko');
const afterClose = { type: inp.type, pressed: btn.getAttribute('aria-pressed'), aria: btn.getAttribute('aria-label') };

console.log(JSON.stringify({ shownKo, shownEn, afterClose }));
"""
        )
        self.assertEqual(res["shownKo"], {"type": "text", "pressed": "true", "aria": "토큰 숨기기"})
        self.assertEqual(res["shownEn"], {"type": "text", "pressed": "true", "aria": "Hide token"})
        self.assertEqual(res["afterClose"], {"type": "password", "pressed": "false", "aria": "토큰 표시"})

    def test_token_error_report_sanitization_and_doctor_cmd(self) -> None:
        res = _run_node_json(
            self.r7_js
            + r"""
const secret = 'tok-super-secret-value-98765';
const report = buildSanitizedTokenErrorReport(
 {
  candidate: secret,
  errorCode: 'auth',
  errorHttp: 401,
  errorDetail: 'Rejected Authorization: Bearer ' + secret + ' and token=' + secret,
 },
 { attempts: 3, lastSuccessAt: '2026-12-10T01:02:03.000Z' },
 '2026-12-10T01:05:00.000Z'
);
const metaKo = formatTokenProbeMeta({ attempts: 3, lastSuccessAt: '2026-12-10T01:02:03.000Z' }, 'ko');
const metaEn = formatTokenProbeMeta({ attempts: 1, lastSuccessAt: null }, 'en');
console.log(JSON.stringify({
 doctorCmd: PEERS_DOCTOR_CMD,
 report,
 containsSecret: report.includes(secret),
 metaKo,
 metaEn,
}));
"""
        )
        self.assertEqual(res["doctorCmd"], "peers doctor --env-file ~/.peers-bridge/hub.env")
        self.assertFalse(res["containsSecret"], "Error report MUST NEVER contain any token value")
        self.assertIn("error_code: auth", res["report"])
        self.assertIn("http_status: 401", res["report"])
        self.assertIn("attempts: 3", res["report"])
        self.assertIn("timestamp: 2026-12-10T01:05:00.000Z", res["report"])
        self.assertIn("[REDACTED]", res["report"])
        self.assertIn("시도 3회", res["metaKo"])
        self.assertIn("Attempts: 1", res["metaEn"])
        self.assertIn("none", res["metaEn"])

    def test_clipboard_countdown_snippet_masking_and_focus_trap(self) -> None:
        res = _run_node_json(
            self.r7_js
            + r"""
const secret = 'real-hub-secret-42';
const rawCmd = 'CLAUDE_PEERS_BROKER_AUTH=' + secret + ' peers connect --url https://hub.example';
const masked = maskTokenInSnippet(rawCmd, 'Bearer ' + secret);
console.log(JSON.stringify({
 cdKo10: formatTokenCopyCountdown(10, 'ko'),
 cdEn7: formatTokenCopyCountdown(7, 'en'),
 cdKo0: formatTokenCopyCountdown(0, 'ko'),
 masked,
 rawStillIntact: rawCmd.includes(secret),
 maskedLeaksSecret: masked.includes(secret),
 trapFwdWrap: nextFocusTrapIndex(2, 3, false),
 trapFwdNext: nextFocusTrapIndex(0, 3, false),
 trapBackWrap: nextFocusTrapIndex(0, 3, true),
 trapBackPrev: nextFocusTrapIndex(2, 3, true),
}));
"""
        )
        self.assertEqual(res["cdKo10"], "복사됨 · 10초 후 지움")
        self.assertEqual(res["cdEn7"], "Copied · clearing in 7s")
        self.assertEqual(res["cdKo0"], "클립보드 지움")
        self.assertTrue(res["rawStillIntact"])
        self.assertFalse(res["maskedLeaksSecret"])
        self.assertIn("<YOUR_HUB_TOKEN>", res["masked"])
        self.assertNotIn("<HUB_TOKEN>", res["masked"])
        self.assertEqual(res["trapFwdWrap"], 0)
        self.assertEqual(res["trapFwdNext"], 1)
        self.assertEqual(res["trapBackWrap"], 2)
        self.assertEqual(res["trapBackPrev"], 1)

    def test_onboarding_i18n_and_lang_toggle_pass(self) -> None:
        res = _run_node_json(
            self.i18n_js
            + "\n"
            + self.r7_js
            + r"""
const keys = Object.keys(I18N).filter(k => k.startsWith('onboarding.'));
function simulatePass(targetLang) {
 const out = {};
 for (const k of keys) {
  out[k] = targetLang === 'en' ? I18N[k].en : I18N[k].ko;
 }
 return out;
}
console.log(JSON.stringify({
 keyCount: keys.length,
 koPass: simulatePass('ko'),
 enPass: simulatePass('en'),
 toggleWhenKo: resolveLangToggleMeta('ko'),
 toggleWhenEn: resolveLangToggleMeta('en'),
}));
"""
        )
        self.assertGreaterEqual(res["keyCount"], 10)
        for key, val in res["koPass"].items():
            self.assertTrue(val.strip(), f"Empty KO i18n render for {key}")
        for key, val in res["enPass"].items():
            self.assertTrue(val.strip(), f"Empty EN i18n render for {key}")
        self.assertIn("모든 단계 완료", res["koPass"]["onboarding.checklist.all_done"])
        self.assertEqual(res["toggleWhenKo"]["label"], "EN")
        self.assertIn("English", res["toggleWhenKo"]["ariaLabel"])
        self.assertEqual(res["toggleWhenEn"]["label"], "한국어")
        self.assertIn("Korean", res["toggleWhenEn"]["ariaLabel"])


if __name__ == "__main__":
    unittest.main()
