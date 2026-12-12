"""Static and behavior tests for the built-in HubBot dashboard UI."""

from __future__ import annotations

import json
import re
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
DASHBOARD_PATH = ROOT / "dashboard.html"

HELPERS_START = "// --- HubBot UI helpers (start) ---"
HELPERS_END = "// --- HubBot UI helpers (end) ---"

FORBIDDEN_HTML_WRITERS = ("innerHTML", "outerHTML", "insertAdjacentHTML")
FORBIDDEN_EVAL = ("eval(", "new Function")


def _extract_scripts(html: str) -> list[str]:
    return [m.group(1) for m in re.finditer(r"<script\b[^>]*>([\s\S]*?)</script>", html, re.IGNORECASE)]


def _extract_between(text: str, start_marker: str, end_marker: str) -> str:
    start = text.index(start_marker)
    end = text.index(end_marker, start) + len(end_marker)
    return text[start:end]


def _run_node_json(js_body: str) -> dict:
    node = shutil.which("node")
    if node is None:
        raise unittest.SkipTest("node is required for HubBot behavior tests")
    with tempfile.NamedTemporaryFile("w", suffix=".js", encoding="utf-8", delete=True) as fh:
        fh.write(js_body)
        fh.flush()
        proc = subprocess.run([node, fh.name], capture_output=True, text=True, check=False)
    if proc.returncode != 0:
        raise AssertionError(f"Node execution failed (rc={proc.returncode}):\n{proc.stderr}")
    return json.loads(proc.stdout)


class HubBotWebStaticTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.html = DASHBOARD_PATH.read_text(encoding="utf-8")
        cls.helpers = _extract_between(cls.html, HELPERS_START, HELPERS_END)

    def test_all_script_blocks_pass_node_check(self) -> None:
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

    def test_zero_innerhtml_writers_and_no_eval(self) -> None:
        for forbidden in FORBIDDEN_HTML_WRITERS + FORBIDDEN_EVAL:
            with self.subTest(forbidden=forbidden):
                self.assertNotIn(forbidden, self.html)

    def test_required_dialog_tablist_and_live_regions(self) -> None:
        for token in (
            'id="hubbotSettingsDialog"',
            'id="ktmHubBotSettingsBtn"',
            "btn.id = 'hubbotSettingsMenuBtn'",
            'id="hubbotSettingsSummary"',
            'id="hubbotAuthStatus"',
            'role="tablist"',
            'role="tabpanel"',
            'aria-live="polite"',
            'aria-controls="hubbotPanelSub"',
            'aria-controls="hubbotPanelKey"',
            'aria-controls="hubbotPanelOps"',
        ):
            with self.subTest(token=token):
                self.assertIn(token, self.html)

        self.assertEqual(self.html.count('class="hubbot-tab"'), 3)

    def test_hubbot_header_button_keeps_kub_lbl_and_never_uses_settxt(self) -> None:
        start = self.html.index('id="ktmHubBotSettingsBtn"')
        end = self.html.index("</button>", start)
        button = self.html[start:end]
        self.assertIn("kub-lbl", button)
        self.assertIn("<svg", button)
        self.assertNotIn("setTxt('#ktmHubBotSettingsBtn", self.html)
        self.assertIn("setKubBtnLabel(btn, t('AI 두뇌 설정'", self.html)
        self.assertIn("#hubbotSettingsMenuBtn .kub-lbl", self.html)

    def test_top_level_hubbot_settings_entry_buttons(self) -> None:
        app_start = self.html.index('<button type="button" id="hubbotAppBtn"')
        app_button = self.html[app_start : self.html.index("</button>", app_start)]
        self.assertIn('type="button"', app_button)
        self.assertIn('class="mob-secondary"', app_button)
        self.assertIn('aria-label="허브봇 AI 두뇌 설정"', app_button)
        self.assertIn('aria-haspopup="dialog"', app_button)
        self.assertIn('aria-controls="hubbotSettingsDialog"', app_button)
        self.assertIn('id="hubbotAppBtnLabel"', app_button)
        self.assertIn('class="btn-lbl kub-lbl"', app_button)

        token_start = self.html.index('<button type="button" id="openHubBotSettingsFromToken"')
        token_button = self.html[token_start : self.html.index("</button>", token_start)]
        self.assertIn('type="button"', token_button)
        self.assertIn('class="kub-lbl"', token_button)
        self.assertIn("허브봇 AI 두뇌 설정", token_button)

        for wiring in (
            "openHubBotSettingsDialog($('hubbotAppBtn'))",
            "openHubBotSettingsDialog($('openHubBotSettingsFromToken'))",
            "$('hubbotAppBtn').addEventListener('click'",
            "$('openHubBotSettingsFromToken').addEventListener('click'",
        ):
            with self.subTest(wiring=wiring):
                self.assertIn(wiring, self.html)

        autoclose_start = self.html.index("const MORE_TOOLS_AUTOCLOSE_IDS = new Set([")
        autoclose_block = self.html[autoclose_start : self.html.index("]", autoclose_start)]
        self.assertIn("'hubbotAppBtn'", autoclose_block)

        for marker in (
            "setTxt('#hubbotAppBtnLabel', '허브봇 설정', 'HubBot')",
            "setTitle('hubbotAppBtn'",
            "setAria('hubbotAppBtn'",
            "setTxt('#openHubBotSettingsFromToken .kub-lbl'",
        ):
            with self.subTest(marker=marker):
                self.assertIn(marker, self.html)

        self.assertIn('id="ktmHubBotSettingsBtn"', self.html)
        for forbidden in FORBIDDEN_HTML_WRITERS:
            with self.subTest(forbidden=forbidden):
                self.assertNotIn(forbidden, self.html)

    def test_i18n_ko_en_pairs_present(self) -> None:
        pairs = (
            ("'허브봇과 시작하기', 'Start with HubBot'", True),
            ("'구독 연결 시작', 'Start subscription sign-in'", True),
            ("'AI Brain Settings'", True),
            ("'AI 자율', 'AI Auto'", True),
            ("'기본 모드 (무키)', 'Basic mode (no key)'", True),
            ("'코드 제출', 'Submit code'", True),
            ("'연결 테스트', 'Test connection'", True),
            ("'기본 모드로 초기화', 'Reset to basic mode'", True),
        )
        for needle, _ in pairs:
            with self.subTest(needle=needle):
                self.assertIn(needle, self.html)

    def test_api_contract_endpoints_are_wired(self) -> None:
        for endpoint in (
            "/api/hubbot/welcome",
            "/api/hubbot/config",
            "/api/hubbot/test",
            "/api/hubbot/auth/start",
            "/api/hubbot/auth/status?flow_id=",
            "/api/hubbot/auth/submit-code",
            "/api/hubbot/auth/cancel",
            "/api/hubbot/auth/signout",
        ):
            with self.subTest(endpoint=endpoint):
                self.assertIn(endpoint, self.html)

        self.assertIn("{ method: 'PUT'", self.html)
        self.assertIn("{ method: 'DELETE'", self.html)

    def test_auth_polling_is_disposed_on_close_and_cancel(self) -> None:
        self.assertIn("function stopHubBotAuthPolling()", self.html)
        stop_start = self.html.index("function stopHubBotAuthPolling()")
        stop_end = self.html.index("function setHubBotSettingsStatus(", stop_start)
        stop_fn = self.html[stop_start:stop_end]
        self.assertIn("clearInterval(hubBotAuthTimer)", stop_fn)
        self.assertIn("hubBotAuthTimer = null", stop_fn)

        close_start = self.html.index("$('hubbotSettingsDialog').addEventListener('close'")
        close_end = self.html.index("for (const id of HUBBOT_TAB_IDS)", close_start)
        close_fn = self.html[close_start:close_end]
        self.assertIn("stopHubBotAuthPolling()", close_fn)

        cancel_start = self.html.index("$('hubbotSettingsDialog').addEventListener('cancel'")
        cancel_end = self.html.index("$('hubbotSettingsDialog').addEventListener('close'", cancel_start)
        self.assertIn("stopHubBotAuthPolling()", self.html[cancel_start:cancel_end])

        self.assertIn("hubBotAuthTimer = setInterval", self.html)
        self.assertIn("}, 2000);", self.html)

    def test_sidebar_pin_mode_pill_and_working_indicator_contract(self) -> None:
        self.assertIn("section: 'hub'", self.html)
        self.assertIn("hubBotModeLabel(hbSidebar)", self.html)
        self.assertIn("ktm-room-mode-pill", self.html)
        self.assertIn("ktm-room-working-dot", self.html)
        self.assertIn("hubBotSidebarSignature(hbSidebar)", self.html)

    def test_provider_dropdown_is_dynamic_and_has_expanded_fallback(self) -> None:
        for token in (
            "renderHubBotApiProviderOptions",
            "hubBotProviderCatalog",
            "HUBBOT_API_PROVIDER_FALLBACK",
            "document.createElement('option')",
            "option.textContent",
            "sel.replaceChildren()",
            "hubBotProviderDefaultsFor",
            "applyHubBotProviderPreset",
            "ocx-proxy",
            "gemini-sub",
        ):
            with self.subTest(token=token):
                self.assertIn(token, self.html)
        for provider_id in (
            "openai",
            "anthropic",
            "gemini",
            "zai",
            "deepseek",
            "xai",
            "moonshot",
            "kimi-coding",
            "qwen-cloud",
            "groq",
            "ollama",
            "anthropic-compat",
        ):
            with self.subTest(provider=provider_id):
                self.assertIn(f"value=\"{provider_id}\"", self.html)
        # The dynamic builder must never fall back to HTML string writers.
        for forbidden in FORBIDDEN_HTML_WRITERS:
            self.assertNotIn(forbidden, self.html)

    def test_older_hub_null_tolerance_guards(self) -> None:
        self.assertIn("function hubBotSnapshot()", self.html)
        snapshot_start = self.html.index("function hubBotSnapshot()")
        snapshot_end = self.html.index("function hubBotPeer(", snapshot_start)
        snapshot_fn = self.html[snapshot_start:snapshot_end]
        self.assertIn("normalizeHubBotSnapshot", snapshot_fn)
        self.assertIn("return normalizeHubBotSnapshot(fromLatest)", snapshot_fn)
        # HubBot UI must not be forced visible on hubs without snapshot.hubbot.
        self.assertIn("menuBtn.hidden = !hb", self.html)
        self.assertIn("onboardBtn.hidden = !hb", self.html)


class HubBotWebBehaviorTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.html = DASHBOARD_PATH.read_text(encoding="utf-8")
        cls.helpers = _extract_between(cls.html, HELPERS_START, HELPERS_END)

    def _run_helpers(self, assertions: str) -> dict:
        script = (
            "const t = (ko, en) => ko;\n"
            "const text = value => value == null ? '' : String(value);\n"
            "function clipText(value, max) { const s = text(value); return s.length > max ? s.slice(0, max) + '…' : s; }\n"
            + self.helpers
            + "\n"
            + assertions
        )
        return _run_node_json(script)

    def test_null_and_valid_snapshot_normalization(self) -> None:
        result = self._run_helpers(
            """
const out = {};
out.nullState = hubBotUiState(null);
out.undefinedState = hubBotUiState(undefined);
out.validState = hubBotUiState({ id: 'hubbot', display_name: '허브봇', mode: 'autonomous', activity: 'working', online: true });
out.labels = [hubBotModeLabel(out.validState.snapshot), hubBotModeStatusLine(out.validState.snapshot), hubBotActivityLine(out.validState.snapshot)];
console.log(JSON.stringify(out));
"""
        )
        self.assertFalse(result["nullState"]["available"])
        self.assertFalse(result["undefinedState"]["showSidebarRow"])
        self.assertTrue(result["validState"]["available"])
        self.assertEqual(result["validState"]["snapshot"]["avatar_id"], "spark")
        self.assertEqual(result["validState"]["snapshot"]["avatar_color"], "teal")
        self.assertEqual(result["labels"][0], "AI 자율")
        self.assertIn("AI 자율", result["labels"][1])

    def test_config_payload_key_preservation_and_clear(self) -> None:
        result = self._run_helpers(
            """
const out = {};
out.saveKey = buildHubBotConfigPayload({ provider: 'openai', baseUrl: 'https://api.openai.com/v1', model: 'gpt-4o-mini', apiKey: 'sk-test', confirmBeforeAction: false, autoWelcome: false, systemPromptExtra: ' 팀 규칙 ' }, {});
out.keepKey = buildHubBotConfigPayload({ provider: 'anthropic', baseUrl: '', model: '', apiKey: '', confirmBeforeAction: true, autoWelcome: true }, { auth_type: 'api_key' });
out.clearKey = buildHubBotConfigPayload({ provider: 'openai', clearApiKey: true }, { auth_type: 'api_key' });
out.oauth = buildHubBotConfigPayload({ provider: 'openai', oauthBaseUrl: 'https://x/v1', oauthModel: 'm', oauthToken: 'tok' }, {});
console.log(JSON.stringify(out));
"""
        )
        self.assertEqual(result["saveKey"]["auth_type"], "api_key")
        self.assertEqual(result["saveKey"]["api_key"], "sk-test")
        self.assertFalse(result["saveKey"]["confirm_before_action"])
        self.assertFalse(result["saveKey"]["auto_welcome"])
        self.assertEqual(result["saveKey"]["system_prompt_extra"], "팀 규칙")
        self.assertNotIn("api_key", result["keepKey"])
        self.assertEqual(result["keepKey"]["auth_type"], "api_key")
        self.assertTrue(result["clearKey"]["clear_api_key"])
        self.assertEqual(result["clearKey"]["auth_type"], "api_key")
        self.assertEqual(result["oauth"]["oauth_token"], "tok")
        self.assertEqual(result["oauth"]["oauth_base_url"], "https://x/v1")

    def test_auth_flow_and_tab_keyboard_helpers(self) -> None:
        result = self._run_helpers(
            """
const flow = hubBotAuthFlowFromResponse({ flow_id: 'f1', status: 'awaiting_code', verification_uri: 'https://example.com/device', user_code: 'ABCD-1234', accepts_code_paste: true }, 'claude-sub');
const tabs = [hubBotNextTabIndex(0, 'ArrowRight', 3), hubBotNextTabIndex(2, 'ArrowRight', 3), hubBotNextTabIndex(0, 'ArrowLeft', 3), hubBotNextTabIndex(1, 'Home', 3), hubBotNextTabIndex(1, 'End', 3)];
console.log(JSON.stringify({ flow, terminal: ['succeeded','failed','cancelled','expired','pending'].map(hubBotIsTerminalAuthStatus), tabs, body: buildHubBotAuthStartBody('grok-sub') }));
"""
        )
        self.assertEqual(result["flow"]["flow_id"], "f1")
        self.assertEqual(result["flow"]["authorization_url"], "https://example.com/device")
        self.assertEqual(result["flow"]["user_code"], "ABCD-1234")
        self.assertTrue(result["flow"]["accepts_code_paste"])
        self.assertEqual(result["terminal"], [True, True, True, True, False])
        self.assertEqual(result["tabs"], [1, 0, 2, 0, 2])
        self.assertEqual(result["body"], {"provider": "grok-sub"})

    def test_provider_catalog_and_defaults_are_dynamic(self) -> None:
        result = self._run_helpers(
            """
const broker = {
 providers: [
  { id: 'zai', label: 'Z.AI', auth_type: 'api_key', default_base_url: 'https://api.z.ai/api/coding/paas/v4', default_model: 'glm-5.3' },
  { id: 'ollama', label: 'Ollama', auth_type: 'api_key', default_base_url: 'http://127.0.0.1:11434/v1', default_model: 'llama3.1' },
  { id: 'chatgpt-sub', label: 'ChatGPT', auth_type: 'subscription', default_base_url: '', default_model: 'gpt-5-codex' },
 ],
};
const fallbackCatalog = hubBotProviderCatalog({});
const brokerCatalog = hubBotProviderCatalog(broker);
const out = {
 fallbackIds: fallbackCatalog.map(p => p.id),
 brokerIds: brokerCatalog.map(p => p.id),
 zaiFromBroker: hubBotProviderDefaultsFor(broker, 'zai'),
 ollamaFromBroker: hubBotProviderDefaultsFor(broker, 'ollama'),
 zaiFallback: hubBotProviderDefaultsFor({}, 'zai'),
 ollamaFallback: hubBotProviderDefaultsFor({}, 'ollama'),
 ocxFallback: hubBotProviderDefaultsFor({}, 'ocx-proxy'),
};
console.log(JSON.stringify(out));
"""
        )
        self.assertIn("zai", result["fallbackIds"])
        self.assertIn("ollama", result["fallbackIds"])
        self.assertIn("anthropic-compat", result["fallbackIds"])
        self.assertEqual(result["brokerIds"], ["zai", "ollama"])
        self.assertEqual(result["zaiFromBroker"], {"baseUrl": "https://api.z.ai/api/coding/paas/v4", "model": "glm-5.3"})
        self.assertEqual(result["ollamaFromBroker"], {"baseUrl": "http://127.0.0.1:11434/v1", "model": "llama3.1"})
        self.assertEqual(result["zaiFallback"]["baseUrl"], "https://api.z.ai/api/coding/paas/v4")
        self.assertEqual(result["zaiFallback"]["model"], "glm-5.3")
        self.assertEqual(result["ollamaFallback"]["baseUrl"], "http://127.0.0.1:11434/v1")
        self.assertEqual(result["ocxFallback"]["baseUrl"], "http://127.0.0.1:8080/v1")
        self.assertEqual(result["ocxFallback"]["model"], "glm-zcode/glm-5.3")

    def test_provider_status_and_settings_summary(self) -> None:
        result = self._run_helpers(
            """
const cfg = { mode: 'autonomous', provider: 'claude', model: 'claude-3-5-sonnet', subscriptions: { 'claude-sub': { installed: true, logged_in: true }, 'grok-sub': { installed: false } } };
const out = {
 summary: hubBotSettingsSummaryText(cfg, null),
 claude: hubBotProviderStatus(cfg, 'claude-sub'),
 grok: hubBotProviderStatus(cfg, 'grok-sub'),
 unknown: hubBotProviderStatus(cfg, 'chatgpt-sub'),
};
console.log(JSON.stringify(out));
"""
        )
        self.assertIn("AI 자율 운영", result["summary"])
        self.assertIn("claude/claude-3-5-sonnet", result["summary"])
        self.assertEqual(result["claude"]["tone"], "is-ok")
        self.assertEqual(result["grok"]["tone"], "is-off")
        self.assertEqual(result["unknown"]["tone"], "")


class HubBotCanonicalBrokerContractTests(unittest.TestCase):
    """Locks the dashboard to the canonical broker payloads merged in hubbot_auth.ts."""

    @classmethod
    def setUpClass(cls) -> None:
        cls.html = DASHBOARD_PATH.read_text(encoding="utf-8")
        cls.helpers = _extract_between(cls.html, HELPERS_START, HELPERS_END)

    def _run_helpers(self, assertions: str) -> dict:
        script = (
            "const t = (ko, en) => ko;\n"
            "const text = value => value == null ? '' : String(value);\n"
            "function clipText(value, max) { const s = text(value); return s.length > max ? s.slice(0, max) + '…' : s; }\n"
            + self.helpers
            + "\n"
            + assertions
        )
        return _run_node_json(script)

    def test_config_response_merges_top_level_envelopes(self) -> None:
        result = self._run_helpers(
            """
const canonical = hubBotConfigFromResponse({
 ok: true,
 config: { mode: 'autonomous', provider: 'oauth-bearer', auth_type: 'subscription', model: 'gpt-5', base_url: 'https://chatgpt.com/backend-api/codex', has_api_key: false, api_key_hint: '', has_oauth_token: true, oauth_token_hint: 'sk-...9', oauth_refresh_url: 'https://auth.openai.com/oauth/token', confirm_before_action: true, auto_welcome: false, system_prompt_extra: 'rules' },
 providers: [{ id: 'openai' }, { id: 'anthropic' }],
 subscription_clis: { codex: { installed: true, logged_in: true, detail: 'v1.2' }, claude: { installed: false, logged_in: false, detail: '' }, grok: { installed: true, logged_in: false, detail: '' } },
 active_auth_flow: { flow_id: 'flow-9', provider: 'chatgpt-sub', phase: 'waiting' },
});
const flat = hubBotConfigFromResponse({ mode: 'autonomous', provider: 'openai', model: 'gpt-4o-mini', has_api_key: true });
const nested = hubBotConfigFromResponse({ config: { provider: 'anthropic' }, subscription_clis: { claude: { installed: true, logged_in: true } } });
console.log(JSON.stringify({ canonical, flat, nested }));
"""
        )
        cfg = result["canonical"]
        self.assertEqual(cfg["provider"], "oauth-bearer")
        self.assertEqual(cfg["auth_type"], "subscription")
        self.assertEqual(cfg["model"], "gpt-5")
        self.assertTrue(cfg["has_oauth_token"])
        self.assertEqual(cfg["oauth_token_hint"], "sk-...9")
        self.assertEqual(cfg["oauth_refresh_url"], "https://auth.openai.com/oauth/token")
        self.assertFalse(cfg["auto_welcome"])
        self.assertTrue(cfg["subscription_clis"]["codex"]["logged_in"])
        self.assertEqual(cfg["providers"], [{"id": "openai"}, {"id": "anthropic"}])
        self.assertEqual(cfg["active_auth_flow"]["flow_id"], "flow-9")
        self.assertNotIn("ok", cfg)
        # Backward compat: flat objects still pass through untouched.
        self.assertEqual(result["flat"]["provider"], "openai")
        self.assertTrue(result["flat"]["has_api_key"])
        self.assertEqual(result["nested"]["provider"], "anthropic")
        self.assertTrue(result["nested"]["subscription_clis"]["claude"]["installed"])

    def test_provider_status_reads_subscription_clis_with_aliases(self) -> None:
        result = self._run_helpers(
            """
const cfg = hubBotConfigFromResponse({
 config: { mode: 'autonomous' },
 subscription_clis: { codex: { installed: true, logged_in: true, detail: 'v1' }, claude: { installed: true, logged_in: false, detail: '' }, grok: { installed: false, logged_in: false, detail: '' } },
});
const legacy = { subscriptions: { 'claude-sub': { installed: true, logged_in: true } } };
const out = {
 chatgpt: hubBotProviderStatus(cfg, 'chatgpt-sub'),
 claude: hubBotProviderStatus(cfg, 'claude-sub'),
 grok: hubBotProviderStatus(cfg, 'grok-sub'),
 directCodex: hubBotProviderStatus(cfg, 'codex'),
 directClaude: hubBotProviderStatus(cfg, 'claude'),
 legacy: hubBotProviderStatus(legacy, 'claude-sub'),
 missing: hubBotProviderStatus(cfg, 'nope'),
};
console.log(JSON.stringify(out));
"""
        )
        self.assertEqual(result["chatgpt"]["tone"], "is-ok")
        self.assertTrue(result["chatgpt"]["loggedIn"])
        self.assertEqual(result["claude"]["tone"], "is-warn")
        self.assertFalse(result["claude"]["loggedIn"])
        self.assertEqual(result["grok"]["tone"], "is-off")
        self.assertEqual(result["directCodex"]["tone"], "is-ok")
        self.assertEqual(result["directClaude"]["tone"], "is-warn")
        self.assertEqual(result["legacy"]["tone"], "is-ok")
        self.assertEqual(result["missing"]["tone"], "")

    def test_auth_flow_unwraps_canonical_flow_and_syncs_phase(self) -> None:
        result = self._run_helpers(
            """
const start = hubBotAuthFlowFromResponse({
 ok: true,
 flow: { flow_id: 'f-canon', provider: 'chatgpt-sub', phase: 'waiting', authorization_url: 'https://auth.openai.com/device', user_code: 'WXYZ-9876', accepts_code_paste: true, cli_installed: true, message: 'Waiting for authorization' },
 subscription_clis: { codex: { installed: true, logged_in: false, detail: '' } },
}, 'chatgpt-sub');
const statusDone = hubBotAuthFlowFromResponse({ ok: true, flow: { flow_id: 'f-canon', provider: 'chatgpt-sub', phase: 'succeeded', message: 'Signed in' } }, 'chatgpt-sub');
const statusFailed = hubBotAuthFlowFromResponse({ ok: true, flow: { flow_id: 'f-canon', phase: 'failed' } }, 'claude-sub');
const activeOnly = hubBotAuthFlowFromResponse({ ok: true, config: {}, active_auth_flow: { flow_id: 'f-active', provider: 'grok-sub', phase: 'waiting' } }, 'grok-sub');
const legacy = hubBotAuthFlowFromResponse({ flow_id: 'f-old', status: 'awaiting_code', verification_uri: 'https://example.com/d', user_code: 'AAAA' }, 'claude-sub');
const empty = hubBotAuthFlowFromResponse({}, 'grok-sub');
console.log(JSON.stringify({
 start, statusDone, statusFailed, activeOnly, legacy, empty,
 terminal: ['waiting', 'pending', 'succeeded', 'failed', 'cancelled', 'expired'].map(hubBotIsTerminalAuthStatus),
}));
"""
        )
        start = result["start"]
        self.assertEqual(start["flow_id"], "f-canon")
        self.assertEqual(start["provider"], "chatgpt-sub")
        self.assertEqual(start["phase"], "waiting")
        self.assertEqual(start["status"], "waiting")
        self.assertEqual(start["authorization_url"], "https://auth.openai.com/device")
        self.assertEqual(start["user_code"], "WXYZ-9876")
        self.assertTrue(start["accepts_code_paste"])
        self.assertTrue(start["cli_installed"])
        self.assertEqual(start["message"], "Waiting for authorization")
        self.assertEqual(result["statusDone"]["phase"], "succeeded")
        self.assertEqual(result["statusDone"]["status"], "succeeded")
        self.assertEqual(result["statusFailed"]["status"], "failed")
        self.assertEqual(result["statusFailed"]["provider"], "claude-sub")
        self.assertEqual(result["activeOnly"]["flow_id"], "f-active")
        self.assertEqual(result["activeOnly"]["phase"], "waiting")
        self.assertEqual(result["legacy"]["status"], "awaiting_code")
        self.assertEqual(result["legacy"]["phase"], "awaiting_code")
        self.assertEqual(result["legacy"]["authorization_url"], "https://example.com/d")
        self.assertEqual(result["empty"]["status"], "waiting")
        self.assertEqual(result["empty"]["phase"], "waiting")
        self.assertEqual(result["terminal"], [False, False, True, True, True, True])

    def test_oauth_payload_matches_canonical_oauth_bearer_contract(self) -> None:
        result = self._run_helpers(
            """
const existing = { provider: 'oauth-bearer', auth_type: 'subscription', base_url: 'https://old/v1', model: 'old-model', has_oauth_token: true };
const oauthSave = buildHubBotConfigPayload({ provider: 'openai', baseUrl: 'https://api.openai.com/v1', model: 'gpt-4o-mini', oauthBaseUrl: 'https://chatgpt.com/backend-api/codex', oauthModel: 'gpt-5', oauthToken: 'tok-123', oauthRefreshUrl: 'https://auth.openai.com/oauth/token', oauthRefreshToken: 'refresh-123', confirmBeforeAction: false, autoWelcome: true, systemPromptExtra: ' rules ' }, existing);
const oauthNoBaseUrl = buildHubBotConfigPayload({ oauthToken: 'tok-only' }, {});
const apiKeySave = buildHubBotConfigPayload({ provider: 'openai', baseUrl: 'https://api.openai.com/v1', model: 'gpt-4o-mini', apiKey: 'sk-live' }, {});
const keepKey = buildHubBotConfigPayload({ provider: 'anthropic' }, { auth_type: 'api_key', has_api_key: true });
const clearKey = buildHubBotConfigPayload({ provider: 'openai', clearApiKey: true }, { auth_type: 'api_key', has_api_key: true });
const emptySave = buildHubBotConfigPayload({ provider: 'openai' }, {});
console.log(JSON.stringify({ oauthSave, oauthNoBaseUrl, apiKeySave, keepKey, clearKey, emptySave }));
"""
        )
        oauth = result["oauthSave"]
        self.assertEqual(oauth["provider"], "oauth-bearer")
        self.assertEqual(oauth["auth_type"], "subscription")
        self.assertEqual(oauth["base_url"], "https://chatgpt.com/backend-api/codex")
        self.assertEqual(oauth["model"], "gpt-5")
        self.assertEqual(oauth["oauth_token"], "tok-123")
        self.assertEqual(oauth["oauth_refresh_url"], "https://auth.openai.com/oauth/token")
        self.assertEqual(oauth["oauth_refresh_token"], "refresh-123")
        self.assertFalse(oauth["confirm_before_action"])
        self.assertTrue(oauth["auto_welcome"])
        self.assertEqual(oauth["system_prompt_extra"], "rules")
        self.assertNotIn("api_key", oauth)
        # OAuth without an explicit OAuth base URL falls back to the API-key tab base URL.
        self.assertEqual(result["oauthNoBaseUrl"]["provider"], "oauth-bearer")
        self.assertEqual(result["oauthNoBaseUrl"]["auth_type"], "subscription")
        self.assertEqual(result["oauthNoBaseUrl"]["oauth_token"], "tok-only")
        # Non-OAuth saves stay on the api_key contract.
        self.assertEqual(result["apiKeySave"]["provider"], "openai")
        self.assertEqual(result["apiKeySave"]["auth_type"], "api_key")
        self.assertEqual(result["apiKeySave"]["api_key"], "sk-live")
        self.assertNotIn("oauth_token", result["apiKeySave"])
        self.assertEqual(result["emptySave"]["auth_type"], "none")
        self.assertEqual(result["keepKey"]["auth_type"], "api_key")
        self.assertNotIn("api_key", result["keepKey"])
        self.assertTrue(result["clearKey"]["clear_api_key"])
        self.assertEqual(result["clearKey"]["auth_type"], "api_key")

    def test_dashboard_wires_canonical_envelope_fields(self) -> None:
        for token in (
            "subscription_clis",
            "active_auth_flow",
            "source.flow",
            "src.phase || src.status",
            "'oauth-bearer'",
            "auth_type = 'subscription'",
        ):
            with self.subTest(token=token):
                self.assertIn(token, self.html)


DECISION_SECTION_TOKEN = 'id="hubbotDecisionSection"'


class HubBotDecisionWebTests(unittest.TestCase):
    """Locks the 3-stage HubBot decision-model settings UI to the shared API contract."""

    @classmethod
    def setUpClass(cls) -> None:
        cls.html = DASHBOARD_PATH.read_text(encoding="utf-8")
        cls.helpers = _extract_between(cls.html, HELPERS_START, HELPERS_END)

    def _run_helpers(self, assertions: str) -> dict:
        script = (
            "const t = (ko, en) => ko;\n"
            "const text = value => value == null ? '' : String(value);\n"
            "function clipText(value, max) { const s = text(value); return s.length > max ? s.slice(0, max) + '…' : s; }\n"
            + self.helpers
            + "\n"
            + assertions
        )
        return _run_node_json(script)

    def test_decision_section_markup_lives_in_settings_modal_only(self) -> None:
        for element_id in (
            "hubbotDecisionSection",
            "hubbotDecisionMode",
            "hubbotDecisionEnabled",
            "hubbotDecisionProvider",
            "hubbotDecisionModel",
            "hubbotDecisionBaseUrl",
            "hubbotDecisionApiKey",
            "hubbotDecisionThreshold",
            "hubbotDecisionStats",
            "hubbotDecisionTestBtn",
            "hubbotDecisionStatus",
            "hubbotDecisionLocalPanel",
        ):
            with self.subTest(element_id=element_id):
                self.assertIn(f'id="{element_id}"', self.html)
        self.assertIn('id="hubbotDecisionFields"', self.html)
        # The section stays inside the HubBot settings dialog, never in the chat header.
        section = self.html.index(DECISION_SECTION_TOKEN)
        self.assertGreater(section, self.html.index('id="hubbotSettingsDialog"'))
        self.assertGreater(section, self.html.index('id="hubbotPanelOps"'))
        self.assertLess(section, self.html.index('id="hubbotPanelMemories"'))
        self.assertLess(section, self.html.index('id="ktmHubBotSettingsBtn"'))
        block = self.html[section : self.html.index("</section>", section)]
        for value in ("off", "shadow", "on"):
            with self.subTest(mode=value):
                self.assertIn(f'<option value="{value}"', block)
        for name in (
            'name="decision_mode"',
            'name="decision_provider"',
            'name="decision_model"',
            'name="decision_base_url"',
            'name="decision_api_key"',
            'name="decision_confidence_threshold"',
        ):
            with self.subTest(name=name):
                self.assertIn(name, block)
        for forbidden in FORBIDDEN_HTML_WRITERS + FORBIDDEN_EVAL:
            with self.subTest(forbidden=forbidden):
                self.assertNotIn(forbidden, self.html)
                self.assertNotIn(forbidden, block)

    def test_fallback_provider_catalog_and_three_stage_modes(self) -> None:
        result = self._run_helpers(
            """
const fallback = hubBotDecisionProviderCatalog({});
const broker = hubBotDecisionProviderCatalog({ decision_providers: [{ id: 'local-ollama', label: 'Local Ollama', default_model: 'tev1:0.8b' }] });
const out = {
 fallbackIds: fallback.map(p => p.id),
 jevTypesafeModel: hubBotDecisionProviderDefaultsFor({}, 'jev-typesafe').model,
 jevTypesafeBaseUrl: hubBotDecisionProviderDefaultsFor({}, 'jev-typesafe').baseUrl,
 jevOpenrouterBaseUrl: hubBotDecisionProviderDefaultsFor({}, 'jev-openrouter').baseUrl,
 jevModel: hubBotDecisionProviderDefaultsFor({}, 'jev-openrouter').model,
 googleModel: hubBotDecisionProviderDefaultsFor({}, 'google-decision').model,
 googleBaseUrl: hubBotDecisionProviderDefaultsFor({}, 'google-decision').baseUrl,
 nanoModel: hubBotDecisionProviderDefaultsFor({}, 'openai-nano').model,
 zaiModel: hubBotDecisionProviderDefaultsFor({}, 'zai-flash').model,
 ocxModel: hubBotDecisionProviderDefaultsFor({}, 'ocx-proxy').model,
 localModel: hubBotDecisionProviderDefaultsFor({}, 'local-ollama').model,
 localBaseUrl: hubBotDecisionProviderDefaultsFor({}, 'local-ollama').baseUrl,
 localNeedsKey: hubBotDecisionProviderNeedsKey({}, 'local-ollama'),
 ollayaModel: hubBotDecisionProviderDefaultsFor({}, 'local-ollaya').model,
 ollayaBaseUrl: hubBotDecisionProviderDefaultsFor({}, 'local-ollaya').baseUrl,
 ollayaNeedsKey: hubBotDecisionProviderNeedsKey({}, 'local-ollaya'),
 jevNeedsKey: hubBotDecisionProviderNeedsKey({}, 'jev-openrouter'),
 customNeedsKey: hubBotDecisionProviderNeedsKey({}, 'custom-openai'),
 brokerIds: broker.map(p => p.id),
 brokerModel: hubBotDecisionProviderDefaultsFor({ decision_providers: [{ id: 'local-ollama', default_model: 'tev1:0.8b' }] }, 'local-ollama').model,
 jevDescription: hubBotDecisionProviderDescription({}, 'jev-openrouter'),
 localDescription: hubBotDecisionProviderDescription({}, 'local-ollama'),
 ollayaDescription: hubBotDecisionProviderDescription({}, 'local-ollaya'),
 isLocal: ['local-ollaya', ' Local-Ollama ', 'local-ollama', 'jev-openrouter', ''].map(isHubBotLocalDecisionProvider),
 ollayaModels: hubBotDecisionLocalModelCatalog('local-ollaya').map(m => m.model),
 ollamaModels: hubBotDecisionLocalModelCatalog('local-ollama').map(m => m.model),
 ollayaSizes: hubBotDecisionLocalModelCatalog('local-ollaya').map(m => m.size),
 noLocalCatalog: [hubBotDecisionLocalModelCatalog('jev-openrouter').length, hubBotDecisionLocalModelCatalog(null).length],
 modes: ['off', 'shadow', 'on', '', null, 'SHADOW'].map(m => hubBotDecisionMode(m)),
 legacyOff: hubBotDecisionModeFromConfig({ decision_enabled: false }),
 legacyOn: hubBotDecisionModeFromConfig({ decision_enabled: true }),
 explicitShadow: hubBotDecisionModeFromConfig({ decision_mode: 'shadow', decision_enabled: true }),
 enabledForMode: ['off', 'shadow', 'on'].map(hubBotDecisionEnabledForMode),
};
console.log(JSON.stringify(out));
"""
        )
        self.assertEqual(
            result["fallbackIds"],
            [
                "jev-typesafe",
                "jev-openrouter",
                "google-decision",
                "google-flash-lite",
                "openai-nano",
                "anthropic-haiku",
                "zai-flash",
                "ocx-proxy",
                "local-ollaya",
                "local-ollama",
                "custom-openai",
            ],
        )
        self.assertEqual(len(result["fallbackIds"]), 11)
        self.assertEqual(result["jevTypesafeModel"], "jev-1.13.0")
        self.assertEqual(result["jevTypesafeBaseUrl"], "https://api.typesafe.ai/v1/systemone")
        self.assertEqual(result["jevOpenrouterBaseUrl"], "https://openrouter.ai/api/alpha/decisions")
        self.assertEqual(result["jevModel"], "typesafe/jev-1.14")
        self.assertEqual(result["googleModel"], "gemini-decision-1")
        self.assertEqual(
            result["googleBaseUrl"],
            "https://generativelanguage.googleapis.com/v1beta/decisions",
        )
        self.assertEqual(result["nanoModel"], "gpt-5-nano")
        self.assertEqual(result["zaiModel"], "glm-5.3-flash")
        self.assertEqual(result["ocxModel"], "google/gemini-decision-1")
        self.assertEqual(result["localModel"], "tev1:0.8b")
        self.assertEqual(result["localBaseUrl"], "http://127.0.0.1:11434/v1/systemone")
        self.assertFalse(result["localNeedsKey"])
        self.assertEqual(result["ollayaModel"], "laya:multilingual")
        self.assertEqual(result["ollayaBaseUrl"], "http://127.0.0.1:11435/v1/systemone")
        self.assertFalse(result["ollayaNeedsKey"])
        self.assertTrue(result["jevNeedsKey"])
        self.assertFalse(result["customNeedsKey"])
        self.assertEqual(result["brokerIds"], ["local-ollama"])
        self.assertEqual(result["brokerModel"], "tev1:0.8b")
        self.assertEqual(result["jevDescription"], "출력 토큰 0 · 네이티브 디시전")
        self.assertEqual(result["localDescription"], "출력 토큰 0 · 로컬 Ollama /v1/systemone")
        self.assertEqual(
            result["ollayaDescription"],
            "출력 토큰 0 · 로컬 System-1 (Laya/Decima/Largha)",
        )
        self.assertEqual(result["isLocal"], [True, True, True, False, False])
        self.assertEqual(
            result["ollayaModels"],
            [
                "laya:multilingual",
                "decima:agent",
                "largha",
                "decima:small",
                "winnow:e4b",
                "clef",
            ],
        )
        self.assertEqual(
            result["ollamaModels"],
            [
                "tev1:0.8b",
                "tev1:4b",
                "pplx-decider:flash",
                "d1-omni",
                "nimble",
                "clef-flash",
            ],
        )
        self.assertEqual(result["ollayaSizes"][0], "~680MB")
        self.assertEqual(result["noLocalCatalog"], [0, 0])
        self.assertEqual(result["modes"], ["off", "shadow", "on", "off", "off", "shadow"])
        self.assertEqual(result["legacyOff"], "off")
        self.assertEqual(result["legacyOn"], "on")
        self.assertEqual(result["explicitShadow"], "shadow")
        self.assertEqual(result["enabledForMode"], [False, True, True])
        # Generative leftovers from the pre-System-1 local catalog are gone.
        self.assertNotIn("qwen3:1.7b", self.html)
        self.assertNotIn("qwen3:4b", self.html)
        self.assertNotIn("gemma3:4b", self.html)
        self.assertNotIn("llama3.2:3b", self.html)
        # The static first-paint select mirrors all 11 providers.
        select_start = self.html.index('id="hubbotDecisionProvider"')
        select_block = self.html[select_start : self.html.index("</select>", select_start)]
        for provider_id in (
            "jev-typesafe",
            "jev-openrouter",
            "google-decision",
            "google-flash-lite",
            "openai-nano",
            "anthropic-haiku",
            "zai-flash",
            "ocx-proxy",
            "local-ollaya",
            "local-ollama",
            "custom-openai",
        ):
            with self.subTest(option=provider_id):
                self.assertEqual(select_block.count(f'<option value="{provider_id}"'), 1)
        self.assertIn("<option value=\"local-ollaya\">", select_block)

    def test_decision_payload_matches_shared_api_contract(self) -> None:
        result = self._run_helpers(
            """
const out = {
 shadow: buildHubBotDecisionPayload({ mode: 'shadow', provider: 'local-ollama', model: 'tev1:0.8b', baseUrl: 'http://127.0.0.1:11434/v1/systemone', threshold: '0.82', apiKey: '  sk-dec  ' }),
 off: buildHubBotDecisionPayload({ mode: 'off', provider: 'jev-openrouter', model: 'typesafe/jev-1.14' }),
 legacy: buildHubBotDecisionPayload({ enabled: true, provider: 'openai-nano' }),
 clear: buildHubBotDecisionPayload({ mode: 'on', provider: 'openai-nano', clearApiKey: true }),
 thresholds: [0.1, 0.4, 0.7, 0.95, 2, 'x', null].map(hubBotDecisionThreshold),
};
console.log(JSON.stringify(out));
"""
        )
        shadow = result["shadow"]
        self.assertEqual(shadow["decision_mode"], "shadow")
        self.assertTrue(shadow["decision_enabled"])
        self.assertEqual(shadow["decision_provider"], "local-ollama")
        self.assertEqual(shadow["decision_model"], "tev1:0.8b")
        self.assertEqual(shadow["decision_base_url"], "http://127.0.0.1:11434/v1/systemone")
        self.assertEqual(shadow["decision_confidence_threshold"], 0.82)
        self.assertEqual(shadow["decision_api_key"], "sk-dec")
        self.assertEqual(result["off"]["decision_mode"], "off")
        self.assertFalse(result["off"]["decision_enabled"])
        self.assertEqual(result["off"]["decision_provider"], "jev-openrouter")
        self.assertNotIn("decision_api_key", result["off"])
        self.assertEqual(result["legacy"]["decision_mode"], "on")
        self.assertTrue(result["legacy"]["decision_enabled"])
        self.assertTrue(result["clear"]["clear_decision_api_key"])
        self.assertEqual(result["thresholds"], [0.4, 0.4, 0.7, 0.95, 0.95, 0.7, 0.7])

    def test_telemetry_stats_and_test_summary(self) -> None:
        result = self._run_helpers(
            """
const stats = hubBotDecisionStats({ total_calls: 12, fast_path_hits: 7, compressed_llm_hits: 2, shadow_calls: 3, local_skips: 1, abstains: 2, fallbacks: 1, avg_latency_ms: 84.6, estimated_tokens_saved: 1520 });
console.log(JSON.stringify({
 stats,
 emptyText: hubBotDecisionStatsText({}),
 text: hubBotDecisionStatsText(stats),
 items: hubBotDecisionStatsItems(stats).map(item => item.label + '=' + item.value),
 summary: hubBotDecisionTestSummary({ verdict: 'fast', local_prob: 0.87, latency_ms: 41.4 }),
 failed: [hubBotDecisionTestFailed({ ok: false }), hubBotDecisionTestFailed({ verdict: 'fast' }), hubBotDecisionTestFailed({ error: 'boom' })],
 localStatus: hubBotDecisionLocalStatus({ installed: true, running: true, models: [{ model: 'tev1:0.8b' }, 'laya:multilingual'] }, 'local-ollama'),
 localMissing: hubBotDecisionLocalStatus({}, 'local-ollama'),
 serverStatus: hubBotDecisionLocalStatus({
  runtime_installed: true,
  runtime_running: true,
  installed_models: ['largha:latest', 'tev1:0.8b'],
  recommended_models: [
   { id: 'largha', label: 'Largha 144M · 초경량 CPU', size_hint: '~330MB' },
   { model: 'laya:preview', size: '~700MB' },
  ],
 }, 'local-ollaya'),
 legacyShape: hubBotDecisionLocalStatus({ ollama_installed: true, ollama_running: false, installed_models: ['decima:agent'] }),
 fallbackRecommended: hubBotDecisionLocalStatus({ installed_models: ['tev1:0.8b'] }, 'local-ollama').recommended.map(m => m.model),
 ollayaFallbackRecommended: hubBotDecisionLocalStatus({}, 'local-ollaya').recommended.map(m => m.model),
 noProviderRecommended: hubBotDecisionLocalStatus({}).recommended.length,
 installed: hubBotDecisionLocalModelInstalled({ models: ['tev1:0.8b'] }, 'tev1:0.8b', 'local-ollama'),
 latestMatch: hubBotDecisionLocalModelInstalled({ installed_models: ['largha:latest'] }, 'largha', 'local-ollaya'),
 notInstalled: hubBotDecisionLocalModelInstalled({ models: ['laya:multilingual'] }, 'decima:agent', 'local-ollaya'),
 jevSpec: hubBotDecisionModelSpec('jev-1.13.0', 'local-ollaya'),
}));
"""
        )
        stats = result["stats"]
        self.assertEqual(stats["total_calls"], 12)
        self.assertEqual(stats["fast_path_hits"], 7)
        self.assertEqual(stats["shadow_calls"], 3)
        self.assertEqual(stats["avg_latency_ms"], 85)
        self.assertEqual(stats["estimated_tokens_saved"], 1520)
        self.assertIn("관찰 모드", result["emptyText"])
        self.assertIn("12", result["text"])
        self.assertIn("85ms", result["text"])
        self.assertIn("1520", result["text"])
        self.assertIn("호출=12", result["items"])
        self.assertIn("즉시 응답=7", result["items"])
        self.assertIn("평균 응답=85ms", result["items"])
        self.assertIn("절감 토큰=1520", result["items"])
        self.assertIn("fast", result["summary"])
        self.assertIn("0.87", result["summary"])
        self.assertIn("41ms", result["summary"])
        self.assertEqual(result["failed"], [True, False, True])
        self.assertEqual(result["localStatus"]["models"], ["tev1:0.8b", "laya:multilingual"])
        self.assertIn("설치됨", result["localStatus"]["label"])
        self.assertEqual(result["localStatus"]["tone"], "is-ok")
        self.assertEqual(result["localMissing"]["label"], "미설치")
        # Server recommended_models wins over the provider fallback list.
        self.assertEqual(
            result["serverStatus"]["recommended"],
            [
                {"model": "largha", "label": "Largha 144M · 초경량 CPU", "size": "~330MB"},
                {"model": "laya:preview", "label": "laya:preview", "size": "~700MB"},
            ],
        )
        self.assertTrue(result["serverStatus"]["installed"])
        self.assertTrue(result["serverStatus"]["running"])
        self.assertEqual(result["serverStatus"]["models"], ["largha:latest", "tev1:0.8b"])
        # Legacy runtime_*/ollama_* aliases still resolve.
        self.assertEqual(result["legacyShape"]["models"], ["decima:agent"])
        self.assertTrue(result["legacyShape"]["installed"])
        self.assertFalse(result["legacyShape"]["running"])
        # Per-provider fallback catalogs when the server omits recommended_models.
        self.assertEqual(
            result["fallbackRecommended"],
            ["tev1:0.8b", "tev1:4b", "pplx-decider:flash", "d1-omni", "nimble", "clef-flash"],
        )
        self.assertEqual(
            result["ollayaFallbackRecommended"],
            ["laya:multilingual", "decima:agent", "largha", "decima:small", "winnow:e4b", "clef"],
        )
        self.assertEqual(result["noProviderRecommended"], 0)
        self.assertTrue(result["installed"])
        self.assertTrue(result["latestMatch"])
        self.assertFalse(result["notInstalled"])
        self.assertEqual(result["jevSpec"]["label"], "jev-1.13.0")

    def test_local_install_requires_explicit_user_confirmation(self) -> None:
        start = self.html.index("async function installHubBotDecisionLocalModel(")
        end = self.html.index("async function resetHubBotConfig(", start)
        install_fn = self.html[start:end]
        self.assertIn("async function installHubBotDecisionLocalModel(model, providerId)", install_fn)
        self.assertIn("window.confirm(hubBotDecisionInstallConfirmText(name, pid))", install_fn)
        self.assertIn("if (!confirmed) {", install_fn)
        self.assertIn("hubBotDecisionInstallBody(name, pid)", install_fn)
        post_index = install_fn.index("/api/hubbot/decision/local-install")
        self.assertLess(install_fn.index("window.confirm("), post_index)
        self.assertLess(install_fn.index("if (!confirmed) {"), post_index)
        self.assertIn("return;", install_fn[install_fn.index("if (!confirmed) {") : post_index])
        # The confirmed flag is only produced by the helper invoked after the prompt.
        self.assertNotIn("confirmed: true", install_fn)
        self.assertIn("function hubBotDecisionInstallBody(model, providerId)", self.helpers)
        result = self._run_helpers(
            """
console.log(JSON.stringify({
 body: hubBotDecisionInstallBody(' tev1:0.8b ', 'local-ollama'),
 ollayaBody: hubBotDecisionInstallBody('laya:multilingual', 'local-ollaya'),
 legacyBody: hubBotDecisionInstallBody('largha'),
 confirm: hubBotDecisionInstallConfirmText('tev1:0.8b', 'local-ollama'),
 ollayaConfirm: hubBotDecisionInstallConfirmText('largha', 'local-ollaya'),
 unknown: hubBotDecisionInstallConfirmText('mystery:1b'),
 spec: hubBotDecisionModelSpec('tev1:0.8b', 'local-ollama'),
 ollayaSpec: hubBotDecisionModelSpec('laya:multilingual', 'local-ollaya'),
}));
"""
        )
        self.assertEqual(
            result["body"],
            {"provider": "local-ollama", "model": "tev1:0.8b", "confirmed": True},
        )
        self.assertEqual(
            result["ollayaBody"],
            {"provider": "local-ollaya", "model": "laya:multilingual", "confirmed": True},
        )
        self.assertEqual(result["legacyBody"], {"model": "largha", "confirmed": True})
        self.assertEqual(
            result["confirm"],
            "Tev1 0.8B · 초경량 라우팅 (~600MB) 로컬 모델을 서버에 다운로드·설치할까요?",
        )
        self.assertEqual(
            result["ollayaConfirm"],
            "Largha 144M · 초경량 CPU (~330MB) 로컬 모델을 서버에 다운로드·설치할까요?",
        )
        self.assertEqual(result["spec"]["model"], "tev1:0.8b")
        self.assertEqual(result["spec"]["size"], "~600MB")
        self.assertEqual(result["ollayaSpec"]["model"], "laya:multilingual")
        self.assertIn("mystery:1b", result["unknown"])

    def test_decision_endpoints_and_dom_wiring(self) -> None:
        for endpoint in (
            "/api/hubbot/config",
            "/api/hubbot/decision/test",
            "/api/hubbot/decision/local-status",
            "/api/hubbot/decision/local-install",
        ):
            with self.subTest(endpoint=endpoint):
                self.assertIn(endpoint, self.html)
        for token in (
            "decision_mode:",
            "decision_enabled:",
            "decision_provider:",
            "decision_model:",
            "decision_base_url:",
            "decision_confidence_threshold:",
            "decision_api_key",
            "clear_decision_api_key",
            "decision_providers",
            "decision_stats",
            "decision_api_key_hint",
            "function renderHubBotDecisionProviderOptions()",
            "function renderHubBotDecisionSection()",
            "function renderHubBotDecisionStats()",
            "function renderHubBotDecisionLocalPanel()",
            "function testHubBotDecision()",
            "function installHubBotDecisionLocalModel(model, providerId)",
            "function isHubBotLocalDecisionProvider(providerId)",
            "function hubBotDecisionLocalModelCatalog(providerId)",
            "hubBotDecisionProviderCatalog(hubBotConfigCache)",
            "renderHubBotDecisionSection();",
            "buildHubBotDecisionPayload(collectHubBotDecisionFormValues())",
            "hubBotOptionalGet('/api/hubbot/decision/local-status?provider=' + encodeURIComponent(pid))",
        ):
            with self.subTest(token=token):
                self.assertIn(token, self.html)
        # Both local System-1 providers page the same provider-scoped local panel.
        panel_start = self.html.index("function renderHubBotDecisionLocalPanel()")
        panel_fn = self.html[panel_start : self.html.index("async function loadHubBotDecisionLocalStatus(", panel_start)]
        self.assertIn("isHubBotLocalDecisionProvider(provider)", panel_fn)
        self.assertIn("로컬 Ollaya (System-1 · 승인 후 설치)", panel_fn)
        self.assertIn("로컬 Ollama (/v1/systemone · 승인 후 설치)", panel_fn)
        self.assertIn("hubBotDecisionLocalStatusCache.provider === pid", panel_fn)
        self.assertIn("cache.recommended", panel_fn)
        self.assertIn("hubBotDecisionLocalModelCatalog(pid)", panel_fn)
        self.assertIn("installHubBotDecisionLocalModel(spec.model, pid)", panel_fn)
        self.assertNotIn("provider !== 'local-ollama'", panel_fn)
        load_start = self.html.index("async function loadHubBotDecisionLocalStatus(")
        load_fn = self.html[load_start : self.html.index("function applyHubBotDecisionProviderDefaults(", load_start)]
        self.assertIn("encodeURIComponent(pid)", load_fn)
        self.assertIn("hubBotDecisionLocalStatus(res, pid)", load_fn)
        self.assertIn("provider: pid", load_fn)
        for forbidden in FORBIDDEN_HTML_WRITERS:
            with self.subTest(forbidden=forbidden):
                self.assertNotIn(forbidden, panel_fn)
                self.assertNotIn(forbidden, load_fn)
        self.assertIn("textContent", panel_fn)
        self.assertIn("isHubBotLocalDecisionProvider(provider)", self.html)
        # Options and telemetry rows are built with DOM APIs only.
        stats_start = self.html.index("function renderHubBotDecisionStats()")
        stats_fn = self.html[stats_start : self.html.index("function renderHubBotDecisionLocalPanel(", stats_start)]
        self.assertIn("host.replaceChildren();", stats_fn)
        self.assertIn("createElement", self.html[: stats_start])
        self.assertIn("sel.replaceChildren();", self.html)
        for forbidden in FORBIDDEN_HTML_WRITERS:
            with self.subTest(forbidden=forbidden):
                self.assertNotIn(forbidden, stats_fn)
        for wiring in (
            "$('hubbotDecisionMode').addEventListener('change', syncHubBotDecisionModeUi)",
            "$('hubbotDecisionProvider').addEventListener('change', applyHubBotDecisionProviderDefaults)",
            "$('hubbotDecisionTestBtn').addEventListener('click'",
        ):
            with self.subTest(wiring=wiring):
                self.assertIn(wiring, self.html)
        # HubBot chat header helpers must stay untouched by the decision section.
        self.assertIn("function renderMessengerMain(", self.html)

    def test_decision_inline_scripts_pass_node_check(self) -> None:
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


CARD_BLOCK_START = "// --- HubBot report card parser & renderer (start) ---"
CARD_BLOCK_END = "// --- HubBot report card parser & renderer (end) ---"
CARD_CSS_MARKER = "/* --- Chat document cards:"
KUB_CSS_MARKER = "/* --- Global Kubai Duotone Icons & Unified Menus/Tabs --- */"
R6_CSS_MARKER = "/* --- Onboarding R6 (#155-#164):"


class HubBotReportCardWebTests(unittest.TestCase):
    """Shared hubbot-card contract: parser, zero-innerHTML renderer, document chat layout."""

    @classmethod
    def setUpClass(cls) -> None:
        cls.html = DASHBOARD_PATH.read_text(encoding="utf-8")
        cls.card_block = _extract_between(cls.html, CARD_BLOCK_START, CARD_BLOCK_END)

    def test_card_parser_and_renderer_are_single_top_level_definitions(self) -> None:
        for definition in ("function parseHubBotReportCard(rawText) {", "function renderHubBotReportCard(spec, handlers) {"):
            with self.subTest(definition=definition):
                self.assertEqual(self.html.count(definition), 1)
        self.assertIn("function sendHubBotCardPrompt(promptText) {", self.html)

    def test_card_block_stays_zero_innerhtml(self) -> None:
        for forbidden in FORBIDDEN_HTML_WRITERS + FORBIDDEN_EVAL:
            with self.subTest(forbidden=forbidden):
                self.assertNotIn(forbidden, self.card_block)
        self.assertIn("document.createElementNS(", self.card_block)
        self.assertIn("textContent", self.card_block)
        self.assertNotIn("onclick", self.card_block)

    def test_document_style_is_wired_into_the_chat_renderer(self) -> None:
        renderer_start = self.html.index("function renderMessengerMain(")
        renderer_end = self.html.index("\nfunction ", renderer_start + 10)
        renderer = self.html[renderer_start:renderer_end]
        for token in (
            "parseHubBotReportCard(item.text)",
            "renderHubBotReportCard(hrcSpec",
            "msg-doc-bot",
            "msg-doc-quote",
            "msg-doc-row",
            "msg-doc-actions",
        ):
            with self.subTest(token=token):
                self.assertIn(token, renderer)

    def test_document_css_precedes_r6_and_kubai_markers(self) -> None:
        style = re.search(r"<style>([\s\S]*?)</style>", self.html, re.IGNORECASE)
        self.assertIsNotNone(style)
        assert style is not None
        css = style.group(1)
        start = css.index(CARD_CSS_MARKER)
        self.assertLess(start, css.index(R6_CSS_MARKER))
        self.assertLess(start, css.index(KUB_CSS_MARKER))
        for token in (
            ".msg-doc-bot",
            ".msg-doc-quote",
            ".hrc-card",
            ".hrc-task-list",
            ".hrc-callout",
            ".hrc-cta-row",
            "--msg-doc-bg:#F7F9FC",
            "--kt-right-bg:#DCEBFF",
        ):
            with self.subTest(token=token):
                self.assertIn(token, css)

    def test_parser_behavior_through_node(self) -> None:
        card_start = self.html.index(CARD_BLOCK_START)
        choices_start = self.html.index("function extractMessageChoices(rawText) {")
        choices_end = self.html.index("\n" + CARD_BLOCK_START, choices_start)
        program = (
            "const text = value => value == null ? '' : String(value);\n"
            + self.html[choices_start:choices_end]
            + "\n"
            + self.card_block
            + r"""
const sample = '📊 업무 배분 점검 결과\n\n- #6 카드 UI — 진행 중 · 지수\n- #31 문서 — 리뷰 중\n\n⚠️ 문제점: #31 담당자 없음\n\n[선택지]\n- 배정하기\n- 넘어가기';
const spec = parseHubBotReportCard(sample);
console.log(JSON.stringify({
  plain: parseHubBotReportCard('그냥 잡담입니다.'),
  malformed: parseHubBotReportCard('```hubbot-card\n{oops}\n```'),
  ids: spec.items.map(row => row.id),
  tones: spec.items.map(row => row.tone),
  callout: spec.callout,
  actions: spec.actions.map(action => [action.label, action.primary]),
}));
"""
        )
        self.assertLess(choices_start, card_start)
        result = _run_node_json(program)
        self.assertIsNone(result["plain"])
        self.assertIsNone(result["malformed"])
        self.assertEqual(result["ids"], ["6", "31"])
        self.assertEqual(result["tones"], ["info", "review"])
        self.assertEqual(result["callout"]["title"], "문제점")
        self.assertEqual(result["actions"], [["배정하기", True], ["넘어가기", False]])


if __name__ == "__main__":
    unittest.main()
