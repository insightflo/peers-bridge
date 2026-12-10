"""Host & Hermes Guide UX verification suite (Web Dashboard — Track 3).

Verifies:
1. Host != Bot explainer banner (KO + EN) in #registerDialog and sidebar PC/Server wizard header,
   plus direct #registerOpenHostWizardBtn entry point.
2. #registerDialog 'hermes' kind option, DOM-built prerequisite checklist
   (API_SERVER_ENABLED, API_SERVER_KEY placeholder, 8642, hermes gateway restart, --profiles default,<name>),
   and CRITICAL submit guard proving kind === 'hermes' NEVER calls POST /api/peers.
3. #onboardingDialog Step 2 5th Hermes card + Step 3 Hermes checklist, peers connect --hermes
   launcher (with includeToken masking), and peers doctor command.
4. Security (zero innerHTML sinks), WCAG AA >= 4.5:1 contrast (dark & light), ARIA labels,
   and valid JS syntax via `node --check`.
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


class HostHermesGuideWebTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.html = DASHBOARD_PATH.read_text(encoding="utf-8")
        parser = _ButtonCollector()
        parser.feed(cls.html)
        cls.buttons_by_id = parser.buttons_by_id

    def test_host_explainer_banner_ko_en_and_direct_wizard_button(self) -> None:
        ko_copy = "호스트(내 PC·서버)는 대상 기기에서 peers connect를 실행하면 자동 등록되며, 하위 봇들이 그 아래 연결됩니다."
        en_copy = "A Host (PC/Server) registers automatically when you run peers connect on that machine; child bots attach underneath it."

        self.assertIn(ko_copy, self.html)
        self.assertIn(en_copy, self.html)

        # Visible inside #registerDialog right above #openbotFields (#hostField)
        reg_start = self.html.index('<dialog id="registerDialog"')
        reg_end = self.html.index("</dialog>", reg_start)
        reg_html = self.html[reg_start:reg_end]
        self.assertIn('id="registerHostBanner"', reg_html)
        self.assertIn('id="registerHostBannerText"', reg_html)
        self.assertIn('id="registerOpenHostWizardBtn"', reg_html)
        self.assertLess(reg_html.index('id="registerHostBanner"'), reg_html.index('id="openbotFields"'))
        self.assertIn(ko_copy, reg_html)

        # Visible inside sidebar PC/Server connection wizard header
        conn_start = self.html.index('id="connectMachineTitle"')
        conn_end = self.html.index('id="installDetails"', conn_start)
        conn_html = self.html[conn_start:conn_end]
        self.assertIn('id="sidebarHostExplainer"', conn_html)
        self.assertIn(ko_copy, conn_html)

        # KO/EN i18n bindings present
        self.assertIn("setTxt('#sidebarHostExplainer'", self.html)
        self.assertIn("setTxt('#registerHostBannerText'", self.html)
        self.assertIn("setTxt('#registerOpenHostWizardBtn .kub-lbl'", self.html)
        self.assertIn("Connect PC/Server Host", self.html)

    def test_register_dialog_hermes_option_prereqs_and_submit_guard(self) -> None:
        reg_start = self.html.index('<dialog id="registerDialog"')
        reg_end = self.html.index("</dialog>", reg_start)
        reg_html = self.html[reg_start:reg_end]

        self.assertIn('<option value="hermes">', reg_html)
        self.assertIn("Hermes 에이전트 (로컬 API 브리지)", reg_html)
        self.assertIn("Hermes Agent (Local API Bridge)", self.html)
        self.assertIn('id="hermesFields"', reg_html)
        self.assertIn('id="registerOpenHermesWizardBtn"', reg_html)

        # Verify prerequisite checklist content and DOM builder (no innerHTML)
        prereq_fn = _extract_js_block(
            self.html,
            "function buildHermesPrereqSetupCommand()",
            "function openHostInstallWizard(",
        )
        for token in (
            "API_SERVER_ENABLED true",
            "API_SERVER_KEY",
            "$(openssl rand -hex 32)",
            "<strong-key-at-least-16-chars>",
            "hermes gateway restart",
            "8642",
            "--profiles default,<name>",
        ):
            self.assertIn(token, prereq_fn)
        self.assertNotIn("innerHTML", prereq_fn)

        # Behavioral Node check: setRegisterKind('hermes') + form submit NEVER calls /api/peers
        set_kind_fn = _extract_js_block(self.html, "function setRegisterKind(kind)", "function renderOpenbotRegister()")
        submit_block = _extract_js_block(
            self.html,
            "$('registerForm').addEventListener('submit',event => {",
            "function openRegisterModal(defaultKind)",
        )
        js = f"""
const elements = {{}};
function makeEl(id) {{
  const listeners = {{}};
  return {{
    id,
    value: '',
    hidden: false,
    disabled: false,
    required: false,
    textContent: '',
    attrs: {{}},
    children: [],
    elements: {{
      namedItem(name) {{
        if (!elements['field:' + name]) elements['field:' + name] = makeEl('field:' + name);
        return elements['field:' + name];
      }}
    }},
    setAttribute(k, v) {{ this.attrs[k] = v; }},
    addEventListener(ev, fn) {{ (listeners[ev] = listeners[ev] || []).push(fn); }},
    dispatch(ev, payload) {{ (listeners[ev] || []).forEach(fn => fn(payload)); }},
    replaceChildren(...kids) {{ this.children = kids; }},
    append(...kids) {{ this.children.push(...kids); }},
  }};
}}
function $(id) {{
  if (!elements[id]) elements[id] = makeEl(id);
  return elements[id];
}}
const document = {{
  createDocumentFragment() {{ const f = {{ children: [], append(...k) {{ this.children.push(...k); }} }}; return f; }},
  createElement(tag) {{ return {{ tag, className: '', textContent: '', children: [], append(...k) {{ this.children.push(...k); }} }}; }},
  createTextNode(s) {{ return {{ text: s }}; }},
}};
function el(tag, cls, txt) {{
  const node = document.createElement(tag);
  node.className = cls || '';
  if (txt !== undefined) node.textContent = txt;
  return node;
}}
function t(ko, en) {{ return en; }}
let registerKind = 'service';
let lastAutoServicePreset = '';
const statusCalls = [];
function status(id, msg) {{ statusCalls.push([id, msg]); }}
const wizardCalls = [];
function openHostInstallWizard(target) {{ wizardCalls.push(target); }}
const apiCalls = [];
async function api(path, opts) {{ apiCalls.push([path, opts]); return {{ id: 'bad' }}; }}
function submit(form, st, fn) {{ return fn(); }}
function renderOpenbotRegister() {{}}
function applyServicePreset() {{}}
function registerOpenbotPeers() {{ apiCalls.push(['openbot', null]); }}
function formBody() {{ return {{ alias: 'x', role: '', summary: '', cwd: '' }}; }}
async function syncAfterMutation() {{}}
function selectPeer() {{}}
function openMcpDialog() {{}}
function openServiceGuide() {{}}
function text(v) {{ return String(v ?? ''); }}
const SERVICE_PRESETS = {{ grok: {{ adapter: 'api', provider: 'grok', endpoint: '', role: 'grok' }} }};
{prereq_fn}
{set_kind_fn}
{submit_block}

setRegisterKind('hermes');
const submitHiddenOnHermes = $('registerSubmit').hidden;
const submitDisabledOnHermes = $('registerSubmit').disabled;
const hermesBtnHiddenOnHermes = $('registerOpenHermesWizardBtn').hidden;
const hermesFieldsHidden = $('hermesFields').hidden;

let prevented = false;
$('registerForm').dispatch('submit', {{
  preventDefault() {{ prevented = true; }},
  currentTarget: $('registerForm'),
}});

// Switching back to peer restores submit button
setRegisterKind('peer');
const submitHiddenOnPeer = $('registerSubmit').hidden;
const submitDisabledOnPeer = $('registerSubmit').disabled;

console.log(JSON.stringify({{
  registerKindAfterHermes: 'hermes',
  submitHiddenOnHermes,
  submitDisabledOnHermes,
  hermesBtnHiddenOnHermes,
  hermesFieldsHidden,
  prevented,
  wizardCalls,
  apiCalls,
  submitHiddenOnPeer,
  submitDisabledOnPeer,
  hermesPrereqChildren: $('hermesFields').children.length,
}}));
"""
        res = _run_node_json(js)
        self.assertTrue(res["submitHiddenOnHermes"])
        self.assertTrue(res["submitDisabledOnHermes"])
        self.assertFalse(res["hermesBtnHiddenOnHermes"])
        self.assertFalse(res["hermesFieldsHidden"])
        self.assertTrue(res["prevented"])
        self.assertEqual(res["wizardCalls"], ["hermes"])
        self.assertEqual(res["apiCalls"], [], "Selecting/submitting hermes MUST NEVER call /api/peers")
        self.assertFalse(res["submitHiddenOnPeer"])
        self.assertFalse(res["submitDisabledOnPeer"])
        self.assertGreaterEqual(res["hermesPrereqChildren"], 1)

    def test_onboarding_hermes_card_step3_and_launcher_token_masking(self) -> None:
        # Step 2 has 5th Hermes card
        step2 = _extract_js_block(self.html, "if (onboardingStep === 2) {", "// Step 3:")
        self.assertIn("key: 'hermes'", step2)
        self.assertIn("Hermes 에이전트", step2)
        self.assertIn("Hermes Agent", step2)

        # Step 3 has hermes branch with prereqs + peers connect --hermes + peers doctor
        step3_hermes = _extract_js_block(
            self.html,
            "} else if (onboardingChoice === 'hermes') {",
            "} else if (onboardingChoice === 'herdr') {",
        )
        self.assertIn("renderHermesPrereqCard", step3_hermes)
        self.assertIn("buildHermesPrereqSetupCommand", step3_hermes)
        self.assertIn("buildPeersHermesSnippet", step3_hermes)
        self.assertIn("buildPeersDoctorCommand", step3_hermes)
        self.assertIn("openHostInstallWizard('hermes')", step3_hermes)

        # Existing getStartedDialog, includeToken helpers, onboardingDismissed, and sidebar Hermes shortcut intact
        self.assertIn('id="getStartedDialog"', self.html)
        self.assertIn("peers_bridge.onboardingDismissed", self.html)
        self.assertIn('id="installHermesDetails"', self.html)
        self.assertIn('id="obIncludeToken"', self.html)

        # Node execution test for buildPeersHermesSnippet token include vs mask
        snippet_block = _extract_js_block(
            self.html,
            "function cleanSnippetLine",
            "function buildLegacyCliBotAgentSnippet",
        )
        js = f"""
function text(v) {{ return String(v ?? ''); }}
function shQuote(v) {{ return "'" + text(v).replace(/'/g, "'\\\\''") + "'"; }}
function stripBearerPrefix(v) {{ return text(v).replace(/^Bearer\\s+/i, '').trim(); }}
function effectiveMcpToken() {{ return 'real-secret-token-xyz'; }}
var location = {{ origin: 'https://hub.example.test' }};
{snippet_block}
console.log(JSON.stringify({{
  withToken: buildPeersHermesSnippet({{ label: 'Hermes', includeToken: true, origin: 'https://hub.example.test' }}),
  masked: buildPeersHermesSnippet({{ label: 'Hermes', includeToken: false, origin: 'https://hub.example.test' }}),
  prereq: buildHermesPrereqSetupCommand(),
  doctor: buildPeersDoctorCommand(),
}}));
"""
        res = _run_node_json(js)
        self.assertIn("connect --env-file ~/.peers-bridge/hub.env --hermes --name 'Hermes'", res["withToken"])
        self.assertIn("CLAUDE_PEERS_BROKER_AUTH=real-secret-token-xyz", res["withToken"])
        self.assertIn("chmod 600 ~/.peers-bridge/hub.env", res["withToken"])

        self.assertIn("CLAUDE_PEERS_BROKER_AUTH=<YOUR_HUB_TOKEN>", res["masked"])
        self.assertNotIn("real-secret-token-xyz", res["masked"])

        self.assertIn("hermes config set API_SERVER_ENABLED true", res["prereq"])
        self.assertIn('hermes config set API_SERVER_KEY "$(openssl rand -hex 32)"', res["prereq"])
        self.assertIn("hermes gateway restart", res["prereq"])
        self.assertIn("doctor --env-file ~/.peers-bridge/hub.env", res["doctor"])

    def test_security_a11y_contrast_and_js_syntax(self) -> None:
        for forbidden in ("innerHTML", "outerHTML", "insertAdjacentHTML", "eval(", "new Function"):
            with self.subTest(forbidden=forbidden):
                self.assertNotIn(forbidden, self.html)

        # Required ARIA labels on newly added interactive buttons
        for bid in ("registerOpenHostWizardBtn", "registerOpenHermesWizardBtn"):
            with self.subTest(button_id=bid):
                self.assertIn(bid, self.buttons_by_id)
                self.assertTrue(self.buttons_by_id[bid].get("aria-label", "").strip())

        # WCAG AA >= 4.5:1 contrast in dark & light themes on all newly added surfaces
        contrast_pairs = [
            (".host-explainer-banner", "color", "background"),
            (':root[data-theme="light"] .host-explainer-banner', "color", "background"),
            (".host-explainer-btn", "color", "background"),
            (':root[data-theme="light"] .host-explainer-btn', "color", "background"),
            (".host-explainer-note", "color", "background"),
            (':root[data-theme="light"] .host-explainer-note', "color", "background"),
            (".hermes-prereq-box", "color", "background"),
            (':root[data-theme="light"] .hermes-prereq-box', "color", "background"),
            (".hermes-prereq-code", "color", "background"),
            (':root[data-theme="light"] .hermes-prereq-code', "color", "background"),
        ]
        for sel, fg_p, bg_p in contrast_pairs:
            with self.subTest(selector=sel):
                fg = _parse_hex(_extract_css_decl(self.html, sel, fg_p))
                bg = _parse_hex(_extract_css_decl(self.html, sel, bg_p))
                ratio = _contrast(fg, bg)
                self.assertGreaterEqual(ratio, 4.5, f"{sel} contrast {ratio:.2f}:1 < 4.5:1")

        # All inline scripts pass node --check
        node = shutil.which("node")
        if node is None:
            self.skipTest("node is required for JS syntax checks")
        scripts = _extract_scripts(self.html)
        self.assertGreaterEqual(len(scripts), 1)
        for idx, script in enumerate(scripts):
            if not script.strip():
                continue
            with self.subTest(script=idx):
                with tempfile.NamedTemporaryFile("w", suffix=".js", encoding="utf-8", delete=True) as fh:
                    fh.write(script)
                    fh.flush()
                    proc = subprocess.run([node, "--check", fh.name], capture_output=True, text=True)
                    self.assertEqual(proc.returncode, 0, f"script[{idx}] failed node --check: {proc.stderr}")


if __name__ == "__main__":
    unittest.main()
