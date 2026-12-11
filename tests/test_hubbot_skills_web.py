"""Static, behavior, and HTTP contract tests for the HubBot built-in skills UI.

Covers the 5-skill toggles inside the ``운영 동작`` panel, the Dreaming
consolidation bar and RRSI evolution list inside the ``공유 규칙`` panel, strict
DOM-construction safety (zero ``innerHTML``-family writers), older-hub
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
    "hubbotSkillsSection",
    "hubbotSkillsList",
    "hubbotSkillsCount",
    "hubbotDreamBar",
    "hubbotRunDreamBtn",
    "hubbotDryRunDreamBtn",
    "hubbotDreamSummary",
    "hubbotEvolutionsSection",
    "hubbotEvolutionsList",
    "hubbotEvolutionsCount",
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


def _element_block(html: str, opening: str) -> str:
    start = html.index(opening)
    close = html.index("</div>", start)
    return html[start:close]


def _run_node_json(js_body: str) -> dict:
    node = shutil.which("node")
    if node is None:
        raise unittest.SkipTest("node is required for HubBot skills behavior tests")
    with tempfile.NamedTemporaryFile("w", suffix=".js", encoding="utf-8", delete=True) as fh:
        fh.write(js_body)
        fh.flush()
        proc = subprocess.run([node, fh.name], capture_output=True, text=True, check=False)
    if proc.returncode != 0:
        raise AssertionError(f"Node execution failed (rc={proc.returncode}):\n{proc.stderr}")
    return json.loads(proc.stdout)


class HubBotSkillsStaticTests(unittest.TestCase):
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

    def test_new_sections_live_inside_settings_dialog(self) -> None:
        for element_id in NEW_IDS:
            with self.subTest(element_id=element_id):
                self.assertIn(f'id="{element_id}"', self.dialog)
        # The 5-tab bar is untouched and never gains a 6th tab.
        self.assertEqual(self.dialog.count('class="hubbot-tab"'), 3)
        for tab_id in FIVE_TABS:
            with self.subTest(tab_id=tab_id):
                self.assertIn(f'id="{tab_id}"', self.dialog)
        self.assertIn('role="tablist"', self.dialog)

    def test_skills_section_inside_ops_panel(self) -> None:
        ops_start = self.dialog.index('id="hubbotPanelOps"')
        memories_start = self.dialog.index('id="hubbotPanelMemories"')
        skills_idx = self.dialog.index('id="hubbotSkillsSection"')
        self.assertLess(ops_start, skills_idx)
        self.assertLess(skills_idx, memories_start)
        for token in (
            'id="hubbotProactiveWatchdog"',
            'id="hubbotStallMinutes"',
        ):
            with self.subTest(token=token):
                self.assertIn(token, self.dialog)

    def test_dream_and_evolutions_inside_memory_panel(self) -> None:
        memories_start = self.dialog.index('id="hubbotPanelMemories"')
        missions_start = self.dialog.index('id="hubbotPanelMissions"')
        memory_panel = self.dialog[memories_start:missions_start]
        for element_id in (
            "hubbotDreamBar",
            "hubbotRunDreamBtn",
            "hubbotDryRunDreamBtn",
            "hubbotDreamSummary",
            "hubbotMemList",
            "hubbotEvolutionsSection",
            "hubbotEvolutionsList",
        ):
            with self.subTest(element_id=element_id):
                self.assertIn(f'id="{element_id}"', memory_panel)
        self.assertLess(
            memory_panel.index('id="hubbotDreamBar"'),
            memory_panel.index('id="hubbotMemList"'),
        )
        self.assertLess(
            memory_panel.index('id="hubbotMemList"'),
            memory_panel.index('id="hubbotEvolutionsSection"'),
        )

    def test_skill_toggle_accessibility_and_dom_construction(self) -> None:
        for token in (
            "input.dataset.skillId = skill.id",
            "input.setAttribute('aria-label', skill.name)",
            "input.type = 'checkbox'",
            "document.createElement('input')",
            "host.replaceChildren()",
            "el('label', 'hubbot-toggle-row')",
            "hubBotSkillLicensePill",
        ):
            with self.subTest(token=token):
                self.assertIn(token, self.html)

    def test_dream_buttons_send_explicit_dry_run(self) -> None:
        for token in (
            "async function runHubBotDream(dryRun)",
            "body: JSON.stringify({ dry_run: dryRun === true })",
            "runHubBotDream(false)",
            "runHubBotDream(true)",
            "'/api/hubbot/dream'",
            "'/api/hubbot/dream/history'",
            "hubBotDreamSummaryCache = text(dream.summary).trim() || hubBotDreamSummaryText(dream)",
            "summaryEl.textContent",
        ):
            with self.subTest(token=token):
                self.assertIn(token, self.html)
        # POST /dream must never omit the dry_run flag.
        self.assertNotIn("'/api/hubbot/dream', { method: 'POST' }", self.html)
        self.assertNotIn("'/api/hubbot/dream', { method: 'POST', body: JSON.stringify({}) }", self.html)

    def test_skills_and_evolution_wiring_and_fail_open(self) -> None:
        for token in (
            "'/api/hubbot/skills'",
            "method: 'PUT'",
            "'/api/hubbot/evolutions'",
            "'/api/hubbot/evolutions/' + encodeURIComponent(evo.id) + '/decide'",
            "body: JSON.stringify({ decision })",
            "async function decideHubBotEvolution(evo, decision, btn)",
            "['accept', 'reject', 'prune'].indexOf(decision) < 0",
            "async function hubBotOptionalGet(path)",
            "function isHubBotEndpointMissing(error)",
            "code === 404 || code === 405 || code === 501",
            "hubBotSkillsAvailable = res != null",
            "hubBotDreamAvailable = res != null",
            "hubBotEvolutionsAvailable = res != null",
        ):
            with self.subTest(token=token):
                self.assertIn(token, self.html)
        # PUT/POST paths must not go through hubBotOptionalGet (GET-only fail-open helper).
        self.assertNotIn("hubBotOptionalGet('/api/hubbot/skills', { method: 'PUT'", self.html)
        self.assertNotIn("hubBotOptionalGet('/api/hubbot/dream'", self.html)
        self.assertNotIn("hubBotOptionalGet('/api/hubbot/evolutions/'", self.html)

    def test_ko_en_i18n_pairs(self) -> None:
        for pair in (
            "'기본 탑재 스킬', 'Built-in skills'",
            "'지금 기억 통합', 'Run Dream Cycle'",
            "'미리보기', 'Preview'",
            "'기억 통합 (Dreaming)', 'Dream consolidation'",
            "'RRSI 자기진화 제안', 'RRSI self-evolution proposals'",
            "'승인', 'Approve'",
            "'거절', 'Reject'",
            "'정리', 'Prune'",
            "'승인됨', 'Accepted'",
            "'거절됨', 'Rejected'",
            "'정리됨', 'Pruned'",
        ):
            with self.subTest(pair=pair):
                self.assertIn(pair, self.html)


class HubBotSkillsBehaviorTests(unittest.TestCase):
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

    def test_skill_normalization_and_enabled_ids(self) -> None:
        result = self._run_helpers(
            """
const canonical = hubBotSkillList({ ok: true, skills: [
 { id: 'pstack', name: 'pstack', category: 'execution', license: 'MIT', summary: 's', enabled: true },
 { skill_id: 'rrsi', title: 'RRSI', license: '', description: 'd', enabled: false },
], enabled_skills: ['pstack', 'pstack', 'dreaming'] });
console.log(JSON.stringify({
 canonical,
 enabled: hubBotEnabledSkillIds({ enabled_skills: ['pstack', 'pstack', 'dreaming'] }),
 derived: hubBotEnabledSkillIds({ skills: [{ id: 'a', enabled: true }, { id: 'b', enabled: false }] }),
 empty: hubBotSkillList(null),
 fallback: hubBotEnabledSkillIds(null, ['x', 2, 'x', ' y ']),
 license: [hubBotSkillLicensePill('MIT'), hubBotSkillLicensePill(''), hubBotSkillLicensePill(null)],
}));
"""
        )
        self.assertEqual([s["id"] for s in result["canonical"]], ["pstack", "rrsi"])
        self.assertEqual(result["canonical"][1]["name"], "RRSI")
        self.assertEqual(result["canonical"][1]["summary"], "d")
        self.assertEqual(result["enabled"], ["pstack", "dreaming"])
        self.assertEqual(result["derived"], ["a"])
        self.assertEqual(result["empty"], [])
        self.assertEqual(result["fallback"], ["x", "y"])
        self.assertEqual(result["license"], ["MIT", "내장", "내장"])

    def test_evolution_normalization_statuses_and_scores(self) -> None:
        result = self._run_helpers(
            """
const list = hubBotEvolutionList({ ok: true, evolutions: [
 { id: 7, component: 'memory', hypothesis: 'H', hypothesis_hash: 'abcdef0123456789', diff_summary: 'D', evidence: 'E', score_before: 0.5, score_after: null, status: 'accepted', critic_note: 'C', target_memory_id: 3 },
 { evolution_id: 8, component: 'prompt', status: 'weird', score_before: '', score_after: 2 },
] });
console.log(JSON.stringify({
 list,
 statuses: ['proposed', 'accepted', 'rejected', 'pruned', 'ACCEPTED', 'nope'].map(hubBotEvolutionStatusLabel),
 empty: hubBotEvolutionList(undefined),
}));
"""
        )
        first, second = result["list"]
        self.assertEqual(first["id"], "7")
        self.assertEqual(first["status"], "accepted")
        self.assertEqual(first["score_before"], 0.5)
        self.assertIsNone(first["score_after"])
        self.assertEqual(first["target_memory_id"], 3)
        self.assertEqual(second["status"], "proposed")
        self.assertIsNone(second["score_before"])
        self.assertEqual(second["score_after"], 2)
        self.assertEqual(result["statuses"], ["제안", "승인됨", "거절됨", "정리됨", "승인됨", "제안"])
        self.assertEqual(result["empty"], [])

    def test_dream_summary_fallback_counts(self) -> None:
        result = self._run_helpers(
            """
console.log(JSON.stringify({
 real: hubBotDreamSummaryText({ dry_run: false, scanned_messages: 4, scanned_tasks: 2, scanned_approvals: 1, scanned_memories: 3, duplicates_found: 2, merged_count: 2, contradictions_found: 1, stale_rules: 0, patterns_extracted: 1 }),
 dry: hubBotDreamSummaryText({ dry_run: true, duplicates_found: 1, merged_count: 0 }),
 empty: hubBotDreamSummaryText(null),
}));
"""
        )
        self.assertIn("스캔 메시지 4", result["real"])
        self.assertIn("중복 2 (2건 병합)", result["real"])
        self.assertIn("모순 1", result["real"])
        self.assertIn("중복 1 (예정)", result["dry"])
        self.assertIn("스캔 메시지 0", result["empty"])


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


class HubBotSkillsHttpContractTests(unittest.TestCase):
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
