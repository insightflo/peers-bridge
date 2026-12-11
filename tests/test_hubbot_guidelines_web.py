"""Static, behavior, and HTTP contract tests for the HubBot default guidelines UI.

Covers the read-only ``기본 탑재 운영 지침`` card inside the ``운영 동작`` panel,
the one-click ``기본 지침 불러오기`` seed button inside the ``공유 규칙`` panel,
strict DOM-construction safety (zero ``innerHTML``-family writers), older-hub
fail-open wiring, and ``/dashboard`` serving the updated markup cleanly.
"""

from __future__ import annotations

import json
import os
import re
import shutil
import subprocess
import tempfile
import threading
import unittest
import urllib.error
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
DASHBOARD_PATH = ROOT / "dashboard.html"

HELPERS_START = "// --- HubBot UI helpers (start) ---"
HELPERS_END = "// --- HubBot UI helpers (end) ---"

FORBIDDEN_HTML_WRITERS = ("innerHTML", "outerHTML", "insertAdjacentHTML")
FORBIDDEN_EVAL = ("eval(", "new Function")

NEW_IDS = (
    "hubbotDefaultGuidelinesDetails",
    "hubbotDefaultGuidelinesCount",
    "hubbotDefaultGuidelinesList",
    "hubbotSeedDefaultGuidelinesBtn",
    "hubbotSeedDefaultGuidelinesStatus",
)

FIVE_TABS = (
    "hubbotTabSub",
    "hubbotTabKey",
    "hubbotTabOps",
    "hubbotTabMemories",
    "hubbotTabMissions",
)


def _extract_scripts(html: str) -> list[str]:
    return [m.group(1) for m in re.finditer(r"<script\b[^>]*>([\s\S]*?)</script>", html, re.IGNORECASE)]


def _extract_between(text: str, start_marker: str, end_marker: str) -> str:
    start = text.index(start_marker)
    end = text.index(end_marker, start) + len(end_marker)
    return text[start:end]


def _run_node_json(js_body: str) -> dict:
    node = shutil.which("node")
    if node is None:
        raise unittest.SkipTest("node is required for HubBot guidelines behavior tests")
    with tempfile.NamedTemporaryFile("w", suffix=".js", encoding="utf-8", delete=True) as fh:
        fh.write(js_body)
        fh.flush()
        proc = subprocess.run([node, fh.name], capture_output=True, text=True, check=False)
    if proc.returncode != 0:
        raise AssertionError(f"Node execution failed (rc={proc.returncode}):\n{proc.stderr}")
    return json.loads(proc.stdout)


class HubBotGuidelinesStaticTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.html = DASHBOARD_PATH.read_text(encoding="utf-8")
        dialog_start = cls.html.index('id="hubbotSettingsDialog"')
        cls.dialog = cls.html[dialog_start : cls.html.index("</dialog>", dialog_start)]

    def test_zero_html_writer_primitives(self) -> None:
        for forbidden in FORBIDDEN_HTML_WRITERS + FORBIDDEN_EVAL:
            with self.subTest(forbidden=forbidden):
                self.assertNotIn(forbidden, self.html)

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
                    proc = subprocess.run([node, "--check", fh.name], capture_output=True, text=True, check=False)
                    self.assertEqual(proc.returncode, 0, f"script[{idx}] failed node --check: {proc.stderr}")

    def test_new_elements_live_inside_settings_dialog(self) -> None:
        for element_id in NEW_IDS:
            with self.subTest(element_id=element_id):
                self.assertIn(f'id="{element_id}"', self.dialog)

    def test_five_tabs_are_preserved(self) -> None:
        # The tab bar is untouched and never gains a 6th tab.
        self.assertEqual(self.dialog.count('class="hubbot-tab"'), 3)
        for tab_id in FIVE_TABS:
            with self.subTest(tab_id=tab_id):
                self.assertIn(f'id="{tab_id}"', self.dialog)
        self.assertIn('role="tablist"', self.dialog)

    def test_guidelines_card_sits_above_system_prompt_extra_in_ops_panel(self) -> None:
        ops_start = self.dialog.index('id="hubbotPanelOps"')
        memories_start = self.dialog.index('id="hubbotPanelMemories"')
        card_idx = self.dialog.index('id="hubbotDefaultGuidelinesDetails"')
        prompt_idx = self.dialog.index('id="hubbotSystemPromptExtra"')
        self.assertLess(ops_start, card_idx)
        self.assertLess(card_idx, memories_start)
        self.assertLess(card_idx, prompt_idx)
        self.assertLess(prompt_idx, memories_start)
        self.assertIn('id="hubbotDefaultGuidelinesList"', self.dialog[ops_start:memories_start])

    def test_guidelines_card_defaults_to_hidden_for_older_hubs(self) -> None:
        start = self.dialog.index('id="hubbotDefaultGuidelinesDetails"')
        block = self.dialog[start : self.dialog.index("</details>", start)]
        self.assertIn("hidden", block)
        self.assertIn("hubbot-guidelines-box", block)

    def test_seed_button_lives_inside_memories_panel(self) -> None:
        memories_start = self.dialog.index('id="hubbotPanelMemories"')
        missions_start = self.dialog.index('id="hubbotPanelMissions"')
        memory_panel = self.dialog[memories_start:missions_start]
        self.assertIn('id="hubbotSeedDefaultGuidelinesBtn"', memory_panel)
        # Available even when the memory list renders its empty state.
        self.assertLess(
            memory_panel.index('id="hubbotSeedDefaultGuidelinesBtn"'),
            memory_panel.index('id="hubbotMemList"'),
        )
        self.assertIn('id="hubbotSeedDefaultGuidelinesStatus"', memory_panel)

    def test_config_top_level_keys_include_default_fields(self) -> None:
        keys_start = self.html.index("const HUBBOT_CONFIG_TOP_LEVEL_KEYS")
        keys_end = self.html.index(";", keys_start)
        keys_line = self.html[keys_start:keys_end]
        for key in ("default_guidelines", "default_system_prompt"):
            with self.subTest(key=key):
                self.assertIn(f"'{key}'", keys_line)

    def test_guidelines_and_seed_wiring_and_fail_open(self) -> None:
        for token in (
            "function hubBotDefaultGuidelines(cfg)",
            "function hubBotDefaultSystemPrompt(cfg)",
            "function renderHubBotDefaultGuidelines()",
            "async function seedHubBotDefaultGuidelines()",
            "hubBotDefaultGuidelines(hubBotConfigCache)",
            "card.classList.toggle('hidden', !show)",
            "host.replaceChildren()",
            "'/api/hubbot/memories/seed-defaults'",
            "method: 'POST', body: JSON.stringify({})",
            "if (isHubBotEndpointMissing(error))",
            "hubBotDefaultGuidelinesSeedAvailable = false",
            "btn.classList.add('hidden')",
            "renderHubBotDefaultGuidelines();",
            "seedHubBotDefaultGuidelines();",
        ):
            with self.subTest(token=token):
                self.assertIn(token, self.html)
        # Older hubs must degrade silently, never with an unhandled rejection.
        self.assertIn("function isHubBotEndpointMissing(error)", self.html)
        self.assertIn("code === 404 || code === 405 || code === 501", self.html)
        # The seed path is a POST and must not be routed through the GET-only helper.
        self.assertNotIn("hubBotOptionalGet('/api/hubbot/memories/seed-defaults'", self.html)

    def test_empty_state_mentions_default_guidelines(self) -> None:
        self.assertIn("공용 기본 운영 지침 ' + defaults.length + '개가 이미 자동 적용 중입니다", self.html)
        self.assertIn("모든 공용 기본 지침이 이미 등록되어 있습니다.", self.html)
        self.assertIn("공용 기본 지침 ' + created + '건을 공유 규칙으로 추가했습니다.", self.html)

    def test_ko_en_i18n_pairs(self) -> None:
        for fragment in (
            "'기본 탑재 운영 지침 (공용 · 항상 적용)'",
            "'Built-in operating guidelines (public · always on)'",
            "'기본 지침 불러오기'",
            "'Load Default Guidelines'",
            "위의 기본 탑재 운영 지침은 항상 자동 적용됩니다",
            "The built-in operating guidelines above always apply",
        ):
            with self.subTest(fragment=fragment):
                self.assertIn(fragment, self.html)


class HubBotGuidelinesBehaviorTests(unittest.TestCase):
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

    def test_config_nested_and_top_level_defaults_survive(self) -> None:
        result = self._run_helpers(
            """
const nested = hubBotConfigFromResponse({
 config: { model: 'm', default_guidelines: [{ id: 'a', title: 'A', rule: 'r', category: 'c', tags: [] }], default_system_prompt: 'nested' },
 default_guidelines: [{ id: 'b', title: 'B', rule: 'r2' }],
 default_system_prompt: 'top',
});
const flat = hubBotConfigFromResponse({
 default_guidelines: [{ id: 'b', title: 'B', rule: 'r2', category: 'ops', tags: ['x'] }],
 default_system_prompt: 'top',
});
console.log(JSON.stringify({
 nestedIds: (nested.default_guidelines || []).map(g => g.id),
 nestedPrompt: nested.default_system_prompt,
 flatIds: (flat.default_guidelines || []).map(g => g.id),
 flatPrompt: flat.default_system_prompt,
 flatLen: (flat.default_guidelines || []).length,
}));
"""
        )
        self.assertEqual(result["nestedIds"], ["a"])
        self.assertEqual(result["nestedPrompt"], "nested")
        self.assertEqual(result["flatIds"], ["b"])
        self.assertEqual(result["flatPrompt"], "top")
        self.assertEqual(result["flatLen"], 1)

    def test_default_guideline_normalization(self) -> None:
        result = self._run_helpers(
            """
const cfg = { default_guidelines: [
 { id: 'g1', category: 'safety', title: '승인', rule: '배포 전 승인', tags: ['x'] },
 { id: '', category: '', title: '', rule: 'rule only' },
 { id: 'skip', title: '  ', rule: '   ' },
 'not-an-object',
 null,
] };
console.log(JSON.stringify({
 list: hubBotDefaultGuidelines(cfg),
 empty: hubBotDefaultGuidelines(null),
 missing: hubBotDefaultGuidelines({}),
 prompt: hubBotDefaultSystemPrompt({ default_system_prompt: '  hello  ' }),
 promptEmpty: hubBotDefaultSystemPrompt(null),
}));
"""
        )
        self.assertEqual([g["id"] for g in result["list"]], ["g1", ""])
        self.assertEqual(result["list"][0]["category"], "safety")
        self.assertEqual(result["list"][0]["rule"], "배포 전 승인")
        self.assertEqual(result["list"][1]["title"], "rule only")
        self.assertEqual(result["empty"], [])
        self.assertEqual(result["missing"], [])
        self.assertEqual(result["prompt"], "hello")
        self.assertEqual(result["promptEmpty"], "")


class _DashboardHandler(BaseHTTPRequestHandler):
    html = b""

    def do_GET(self) -> None:  # noqa: N802 - http.server contract
        if self.path.split("?", 1)[0] != "/dashboard":
            self.send_response(404)
            self.end_headers()
            return
        self.send_response(200)
        self.send_header("Content-Type", "text/html; charset=utf-8")
        self.send_header("Content-Length", str(len(self.html)))
        self.end_headers()
        self.wfile.write(self.html)

    def log_message(self, format: str, *args: object) -> None:
        return


class HubBotGuidelinesHttpContractTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.raw = DASHBOARD_PATH.read_bytes()
        handler = type("DashboardHandler", (_DashboardHandler,), {"html": cls.raw})
        cls.server = ThreadingHTTPServer(("127.0.0.1", 0), handler)
        cls.thread = threading.Thread(target=cls.server.serve_forever, daemon=True)
        cls.thread.start()
        cls.base = f"http://127.0.0.1:{cls.server.server_address[1]}"

    @classmethod
    def tearDownClass(cls) -> None:
        cls.server.shutdown()
        cls.server.server_close()
        cls.thread.join(timeout=5)

    def _get_dashboard(self, base: str) -> tuple[int, str]:
        try:
            with urllib.request.urlopen(f"{base}/dashboard", timeout=10) as response:
                return response.status, response.read().decode("utf-8")
        except urllib.error.HTTPError as error:  # pragma: no cover - defensive
            return error.code, error.read().decode("utf-8", "replace")

    def test_dashboard_serves_updated_html_cleanly(self) -> None:
        status, body = self._get_dashboard(self.base)
        self.assertEqual(status, 200)
        self.assertEqual(body, self.raw.decode("utf-8"))
        for element_id in NEW_IDS:
            with self.subTest(element_id=element_id):
                self.assertIn(f'id="{element_id}"', body)
        for forbidden in FORBIDDEN_HTML_WRITERS:
            with self.subTest(forbidden=forbidden):
                self.assertNotIn(forbidden, body)

    def test_live_broker_dashboard_contract(self) -> None:
        base = (os.environ.get("PEERS_BRIDGE_TEST_BASE") or os.environ.get("HUBBOT_LIVE_BASE") or "").strip()
        if not base:
            self.skipTest("set PEERS_BRIDGE_TEST_BASE to run the live broker contract test")
        status, body = self._get_dashboard(base.rstrip("/"))
        self.assertEqual(status, 200)
        for element_id in NEW_IDS:
            with self.subTest(element_id=element_id):
                self.assertIn(f'id="{element_id}"', body)

    def test_live_playwright_render_when_available(self) -> None:
        base = (os.environ.get("PEERS_BRIDGE_TEST_BASE") or os.environ.get("HUBBOT_LIVE_BASE") or "").strip()
        if not base:
            self.skipTest("set PEERS_BRIDGE_TEST_BASE to run the live Playwright render test")
        try:
            from playwright.sync_api import sync_playwright  # type: ignore
        except Exception:  # noqa: BLE001 - optional dependency
            self.skipTest("playwright is not installed")
        with sync_playwright() as playwright:
            try:
                browser = playwright.chromium.launch()
            except Exception as error:  # noqa: BLE001 - optional browser binary
                self.skipTest(f"playwright chromium unavailable: {error}")
            try:
                page = browser.new_page()
                page.goto(f"{base.rstrip('/')}/dashboard", wait_until="domcontentloaded")
                page.wait_for_selector("#hubbotSettingsDialog", state="attached", timeout=10000)
                for element_id in NEW_IDS:
                    with self.subTest(element_id=element_id):
                        self.assertIsNotNone(page.query_selector(f"#{element_id}"))
            finally:
                browser.close()


if __name__ == "__main__":
    unittest.main()
