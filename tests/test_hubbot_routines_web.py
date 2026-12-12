"""Static and behavior tests for the HubBot routines dashboard UI.

Covers the new ``루틴 (Routines)`` tab inside ``dialog#hubbotSettingsDialog``:

1. every inline ``<script>`` block still passes ``node --check``,
2. the routines panel/form/list markup and the ``#hubbotNeedsYouRoutineBtn`` pill exist,
3. ``HUBBOT_TAB_IDS`` / ``HUBBOT_PANEL_IDS`` keep their exact literals and gain the
   routines ids through the required ``.push(...)`` call,
4. the new rendering/management functions stay zero-``innerHTML`` (DOM builders only),
5. ``normalizeHubBotRoutine`` / schedule summaries / status pills behave deterministically,
6. the routines API contract (GET, POST, PATCH, DELETE, run with a ``{}`` JSON body)
   and KO/EN labels are wired.
"""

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

ROUTINES_START = "// --- HubBot routines: scheduled self-check routines (start) ---"
ROUTINES_END = "// --- HubBot routines (end) ---"

FORBIDDEN_DOM_WRITERS = ("innerHTML", "outerHTML", "insertAdjacentHTML", "document.write")

TAB_IDS_LITERAL = "const HUBBOT_TAB_IDS = ['hubbotTabSub', 'hubbotTabKey', 'hubbotTabOps', 'hubbotTabMemories', 'hubbotTabMissions'];"
PANEL_IDS_LITERAL = "const HUBBOT_PANEL_IDS = ['hubbotPanelSub', 'hubbotPanelKey', 'hubbotPanelOps', 'hubbotPanelMemories', 'hubbotPanelMissions'];"

ROUTINE_FIELD_IDS = (
    "hubbotRoutineTitle",
    "hubbotRoutinePrompt",
    "hubbotRoutineKind",
    "hubbotRoutineInterval",
    "hubbotRoutineTime",
    "hubbotRoutineDays",
    "hubbotRoutineNotify",
    "hubbotRoutineOutreach",
    "hubbotRoutineQuietStart",
    "hubbotRoutineQuietEnd",
    "hubbotRoutineCreateBtn",
    "hubbotRoutineStatus",
    "hubbotRoutineList",
)


def _extract_scripts(html: str) -> list[str]:
    return [m.group(1) for m in re.finditer(r"<script\b[^>]*>([\s\S]*?)</script>", html, re.IGNORECASE)]


def _extract_between(text: str, start_marker: str, end_marker: str) -> str:
    start = text.index(start_marker)
    end = text.index(end_marker, start) + len(end_marker)
    return text[start:end]


def _extract_dialog(html: str) -> str:
    start = html.index('<dialog id="hubbotSettingsDialog"')
    end = html.index("</dialog>", start)
    return html[start:end]


def _run_node_json(js_body: str) -> dict:
    node = shutil.which("node")
    if node is None:
        raise unittest.SkipTest("node is required for HubBot routines behavior tests")
    with tempfile.NamedTemporaryFile("w", suffix=".js", encoding="utf-8", delete=True) as fh:
        fh.write(js_body)
        fh.flush()
        proc = subprocess.run([node, fh.name], capture_output=True, text=True, check=False)
    if proc.returncode != 0:
        raise AssertionError(f"Node execution failed (rc={proc.returncode}):\n{proc.stderr}")
    return json.loads(proc.stdout)


NODE_STUBS = r"""
const text = value => (value == null ? '' : String(value));
const t = (ko, en) => ko;
const hubBotPlainObject = value => (value && typeof value === 'object' && !Array.isArray(value)) ? value : null;
const hubBotCount = value => {
 const n = Number(value);
 return Number.isFinite(n) && n > 0 ? Math.floor(n) : 0;
};
const clipText = (value, max) => {
 const clean = text(value).replace(/\s+/g, ' ').trim();
 const limit = Number(max) || 24;
 return clean.length > limit ? clean.slice(0, Math.max(1, limit - 1)) + '…' : clean;
};
"""


class HubBotRoutinesStaticTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.html = DASHBOARD_PATH.read_text(encoding="utf-8")
        cls.dialog = _extract_dialog(cls.html)
        cls.routines_block = _extract_between(cls.html, ROUTINES_START, ROUTINES_END)

    def test_all_script_blocks_pass_node_check(self) -> None:
        node = shutil.which("node")
        if node is None:
            self.skipTest("node is required for inline script checks")
        scripts = _extract_scripts(self.html)
        self.assertGreaterEqual(len(scripts), 2)
        for idx, script in enumerate(scripts):
            if not script.strip():
                continue
            with self.subTest(script_index=idx):
                with tempfile.NamedTemporaryFile("w", suffix=".js", encoding="utf-8", delete=True) as fh:
                    fh.write(script)
                    fh.flush()
                    proc = subprocess.run([node, "--check", fh.name], capture_output=True, text=True, check=False)
                    self.assertEqual(proc.returncode, 0, f"script[{idx}] failed node --check: {proc.stderr}")

    def test_routines_tab_and_panel_are_inside_the_settings_dialog(self) -> None:
        for token in (
            'id="hubbotTabRoutines"',
            'aria-controls="hubbotPanelRoutines"',
            'id="hubbotPanelRoutines"',
            'aria-labelledby="hubbotTabRoutines"',
            'role="tabpanel"',
            'class="hubbot-panel"',
        ):
            with self.subTest(token=token):
                self.assertIn(token, self.dialog)
        panel_tag = re.search(r'<div id="hubbotPanelRoutines"[^>]*>', self.dialog)
        self.assertIsNotNone(panel_tag)
        self.assertIn("hidden", panel_tag.group(0))
        # The routines tab sits right next to 공유 규칙 / 미션 without adding a 4th plain tab.
        self.assertEqual(self.dialog.count('class="hubbot-tab"'), 3)
        missions_tab = self.dialog.index('id="hubbotTabMissions"')
        routines_tab = self.dialog.index('id="hubbotTabRoutines"')
        self.assertLess(missions_tab, routines_tab)
        # Panels stay ordered: missions panel precedes the routines panel.
        self.assertLess(self.dialog.index('id="hubbotPanelMissions"'), self.dialog.index('id="hubbotPanelRoutines"'))

    def test_tab_registry_literals_are_preserved_and_extended_with_push(self) -> None:
        self.assertIn(TAB_IDS_LITERAL, self.html)
        self.assertIn(PANEL_IDS_LITERAL, self.html)
        self.assertLess(self.html.index(TAB_IDS_LITERAL), self.html.index("HUBBOT_TAB_IDS.push('hubbotTabRoutines');"))
        self.assertLess(self.html.index(PANEL_IDS_LITERAL), self.html.index("HUBBOT_PANEL_IDS.push('hubbotPanelRoutines');"))
        self.assertRegex(
            self.html,
            r"const HUBBOT_TAB_IDS = \[[^\]]*\];\nHUBBOT_TAB_IDS\.push\('hubbotTabRoutines'\);",
        )
        self.assertRegex(
            self.html,
            r"const HUBBOT_PANEL_IDS = \[[^\]]*\];\nHUBBOT_PANEL_IDS\.push\('hubbotPanelRoutines'\);",
        )
        for stale in (
            "'hubbotTabSub', 'hubbotTabKey', 'hubbotTabOps', 'hubbotTabMemories', 'hubbotTabMissions', 'hubbotTabRoutines'",
            "'hubbotPanelSub', 'hubbotPanelKey', 'hubbotPanelOps', 'hubbotPanelMemories', 'hubbotPanelMissions', 'hubbotPanelRoutines'",
        ):
            with self.subTest(stale=stale):
                self.assertNotIn(stale, self.html)

    def test_routines_form_fields_and_defaults(self) -> None:
        panel = self.dialog[self.dialog.index('id="hubbotPanelRoutines"') : self.dialog.index('id="hubbotSettingsStatus"')]
        for element_id in ROUTINE_FIELD_IDS:
            with self.subTest(element_id=element_id):
                self.assertIn(f'id="{element_id}"', panel)
        self.assertIn('value="interval"', panel)
        self.assertIn('value="daily"', panel)
        self.assertIn('value="weekly"', panel)
        self.assertIn('value="changes_only"', panel)
        self.assertIn('value="always"', panel)
        self.assertIn('value="on_blocker"', panel)
        self.assertIn('maxlength="120"', panel)
        interval_tag = re.search(r'<input id="hubbotRoutineInterval"[^>]*>', panel)
        self.assertIsNotNone(interval_tag)
        self.assertIn('value="120"', interval_tag.group(0))
        self.assertIn('min="5"', interval_tag.group(0))
        time_tag = re.search(r'<input id="hubbotRoutineTime"[^>]*>', panel)
        self.assertIsNotNone(time_tag)
        self.assertIn('value="09:00"', time_tag.group(0))
        outreach_tag = re.search(r'<input id="hubbotRoutineOutreach"[^>]*>', panel)
        self.assertIsNotNone(outreach_tag)
        self.assertIn("checked", outreach_tag.group(0))
        quiet_start = re.search(r'<input id="hubbotRoutineQuietStart"[^>]*>', panel)
        quiet_end = re.search(r'<input id="hubbotRoutineQuietEnd"[^>]*>', panel)
        self.assertIn('value="00:00"', quiet_start.group(0))
        self.assertIn('value="07:00"', quiet_end.group(0))
        # Mon–Sun weekday toggles, one checkbox per day.
        self.assertEqual(panel.count('data-routine-day='), 7)
        for day in range(7):
            with self.subTest(day=day):
                self.assertIn(f'data-routine-day="{day}"', panel)
        # The creation button is a non-submitting button with the exact bilingual label.
        create_btn = re.search(r'<button type="button" id="hubbotRoutineCreateBtn"[^>]*>(.*?)</button>', panel, re.S)
        self.assertIsNotNone(create_btn)
        self.assertIn("루틴 추가", create_btn.group(1))
        # Inline error/status line lives next to the action.
        self.assertIn('id="hubbotRoutineStatus" class="inline-status" role="status" aria-live="polite" hidden', panel)

    def test_needs_you_pill_deep_links_to_the_routines_tab(self) -> None:
        self.assertIn('id="hubbotNeedsYouRoutineBtn"', self.html)
        self.assertIn("cqtOpenHubBotTab('hubbotTabRoutines')", self.html)
        pill = re.search(r'<button type="button" id="hubbotNeedsYouRoutineBtn"[^>]*>(.*?)</button>', self.html, re.S)
        self.assertIsNotNone(pill)
        self.assertIn("루틴 (0)", pill.group(1))
        bar_start = self.html.index('id="hubbotNeedsYouBar"')
        bar_end = self.html.index('id="ktmLogWrap"' if 'id="ktmLogWrap"' in self.html else 'class="ktm-log-wrap"', bar_start)
        self.assertIn('id="hubbotNeedsYouRoutineBtn"', self.html[bar_start:bar_end])
        self.assertIn(
            "setKubBtnLabel('hubbotNeedsYouRoutineBtn', t('루틴 (' + hubBotRoutinesCache.length + ')', 'Routines (' + hubBotRoutinesCache.length + ')'));",
            self.html,
        )

    def test_tab_activation_loads_routines_without_double_loading(self) -> None:
        self.assertIn("if (target === 'hubbotTabRoutines') void loadHubBotRoutines();", self.html)
        activate_start = self.html.index("function activateHubBotTab(tabId, moveFocus = false)")
        activate_end = self.html.index("async function loadHubBotConfig(", activate_start)
        self.assertIn("void loadHubBotRoutines();", self.html[activate_start:activate_end])
        open_start = self.html.index("async function openHubBotSettingsDialog(")
        open_end = self.html.index("function closeHubBotSettingsDialog(", open_start)
        open_fn = self.html[open_start:open_end]
        self.assertIn("activateHubBotTab(tabId, false);", open_fn)
        self.assertIn("renderHubBotRoutines();", open_fn)
        self.assertNotIn("void loadHubBotRoutines(true)", open_fn)

    def test_zero_html_writers_in_routines_code(self) -> None:
        for forbidden in FORBIDDEN_DOM_WRITERS:
            with self.subTest(forbidden=forbidden):
                self.assertNotIn(forbidden, self.routines_block)
        self.assertNotIn("onclick=", self.routines_block)
        # Rendering goes through the shared DOM helpers only.
        self.assertIn("host.replaceChildren();", self.routines_block)
        self.assertIn("el('div', 'hubbot-ops-item'", self.routines_block)
        self.assertIn("createKubaiIcon('play'", self.routines_block)
        self.assertIn("setAttribute('aria-label'", self.routines_block)

    def test_routine_api_contract_is_wired(self) -> None:
        for token in (
            "hubBotOptionalGet('/api/hubbot/routines')",
            "api('/api/hubbot/routines', { method: 'POST', body: JSON.stringify(payload) })",
            "api('/api/hubbot/routines/' + encodeURIComponent(routine.id), { method: 'PATCH', body: JSON.stringify({ enabled: next }) })",
            "api('/api/hubbot/routines/' + encodeURIComponent(routine.id), { method: 'DELETE' })",
            "api('/api/hubbot/routines/' + encodeURIComponent(routine.id) + '/run', { method: 'POST', body: JSON.stringify({}) })",
        ):
            with self.subTest(token=token):
                self.assertIn(token, self.routines_block)
        for payload_key in (
            "title:",
            "prompt,",
            "schedule_kind:",
            "interval_minutes:",
            "time_of_day:",
            "days_of_week:",
            "timezone:",
            "notify_policy:",
            "allow_bot_outreach:",
            "quiet_hours_start:",
            "quiet_hours_end:",
            "enabled:",
        ):
            with self.subTest(payload_key=payload_key):
                self.assertIn(payload_key, self.routines_block)

    def test_destructive_delete_requires_confirmation(self) -> None:
        delete_start = self.routines_block.index("async function deleteHubBotRoutine(")
        delete_end = self.routines_block.index("function renderHubBotRoutines()", delete_start)
        delete_fn = self.routines_block[delete_start:delete_end]
        self.assertIn("window.confirm(t(", delete_fn)
        self.assertLess(delete_fn.index("window.confirm(t("), delete_fn.index("{ method: 'DELETE' }"))
        self.assertIn("if (!confirmed) return;", delete_fn)

    def test_older_hub_404_falls_back_to_a_calm_empty_state(self) -> None:
        self.assertIn("if (isHubBotEndpointMissing(error)) {", self.routines_block)
        self.assertIn("hubBotRoutinesAvailable = false;", self.routines_block)
        load_start = self.routines_block.index("async function loadHubBotRoutines(")
        load_end = self.routines_block.index("async function createHubBotRoutine(", load_start)
        load_fn = self.routines_block[load_start:load_end]
        self.assertIn("hubBotRoutinesAvailable = res != null;", load_fn)
        render_start = self.routines_block.index("function renderHubBotRoutines()")
        render_fn = self.routines_block[render_start:]
        self.assertIn("이 허브는 루틴을 지원하지 않습니다", render_fn)
        self.assertIn("This hub does not support routines", render_fn)

    def test_empty_state_offers_a_next_action(self) -> None:
        render_start = self.routines_block.index("function renderHubBotRoutines()")
        render_fn = self.routines_block[render_start:]
        self.assertIn("아직 루틴이 없습니다.", render_fn)
        self.assertIn("No routines yet.", render_fn)
        self.assertIn("cta.addEventListener('click', focusHubBotRoutineTitle);", render_fn)
        self.assertIn("첫 루틴 만들기", render_fn)
        self.assertIn("Create the first routine", render_fn)

    def test_card_shows_schedule_next_run_and_last_summary(self) -> None:
        render_start = self.routines_block.index("function renderHubBotRoutines()")
        render_fn = self.routines_block[render_start:]
        for token in (
            "hubBotRoutineStatusLabel(statusKey)",
            "hubBotRoutineNotifyLabel(routine.notify_policy)",
            "hubBotRoutineScheduleText(routine)",
            "hubBotRoutineNextRunText(routine)",
            "hubBotRoutineLastRunText(routine)",
            "hubbot-routine-schedule",
            "hubbot-routine-next",
            "hubbot-routine-meta",
            "hubbot-routine-last",
        ):
            with self.subTest(token=token):
                self.assertIn(token, render_fn)

    def test_bilingual_labels_are_registered(self) -> None:
        for token in (
            "setTxt('#hubbotTabRoutines', '루틴', 'Routines');",
            "setTxt('#hubbotNeedsYouRoutineBtn .kub-lbl', '루틴 (0)', 'Routines (0)');",
            "setPh('hubbotRoutineTitle',",
            "setPh('hubbotRoutinePrompt',",
            "setTxt('#hubbotRoutineCreateBtn .kub-lbl', '루틴 추가', 'Add routine');",
            "setTxt('#hubbotRoutineKind option[value=\"interval\"]'",
            "setTxt('#hubbotRoutineNotify option[value=\"changes_only\"]'",
            "setTxt('#hubbotRoutineDayMon', '월', 'Mon');",
            "setTxt('#hubbotRoutineQuietHint'",
        ):
            with self.subTest(token=token):
                self.assertIn(token, self.html)
        for pair in (
            "지금 실행",
            "Run now",
            "일시정지",
            "Pause",
            "재개",
            "Resume",
            "다음 실행",
            "Next run",
        ):
            with self.subTest(pair=pair):
                self.assertIn(pair, self.routines_block)

    def test_routines_styles_use_existing_tokens_and_tabular_numbers(self) -> None:
        css_start = self.html.index(".hubbot-routine-meta{")
        css_end = self.html.index("@media(prefers-reduced-motion:reduce){.hubbot-needs-bar{transition:none}}", css_start)
        block = self.html[css_start:css_end]
        self.assertIn("font-variant-numeric:tabular-nums", block)
        self.assertIn("var(--border)", block)
        self.assertIn("var(--cyan)", block)
        self.assertNotIn("gradient", block)
        self.assertNotIn("box-shadow", block)


class HubBotRoutinesBehaviorTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.html = DASHBOARD_PATH.read_text(encoding="utf-8")
        cls.routines_block = _extract_between(cls.html, ROUTINES_START, ROUTINES_END)

    def _run(self, body: str) -> dict:
        return _run_node_json(NODE_STUBS + self.routines_block + "\n" + body)

    def test_normalize_routine_defaults_and_aliases(self) -> None:
        result = self._run(
            """
const interval = normalizeHubBotRoutine({ id: 'r1', title: 'T', prompt: 'P', schedule_kind: 'interval', interval_minutes: 120, timezone: 'Asia/Seoul' });
const weekly = normalizeHubBotRoutine({ id: 'r2', schedule_kind: 'weekly', days_of_week: [1, 3, 5], time_of_day: '09:00' });
const daily = normalizeHubBotRoutine({ id: 'r3', schedule_kind: 'daily', time_of_day: '18:30', enabled: false });
const aliased = normalizeHubBotRoutine({ routine_id: 'r4', request: 'check', notify: 'always', allow_bot_outreach: false, days: [9, -1, '2'] });
console.log(JSON.stringify({ interval, weekly, daily, aliased }));
"""
        )
        self.assertEqual(result["interval"]["schedule_kind"], "interval")
        self.assertEqual(result["interval"]["interval_minutes"], 120)
        self.assertEqual(result["interval"]["time_of_day"], "09:00")
        self.assertTrue(result["interval"]["enabled"])
        self.assertEqual(result["interval"]["notify_policy"], "changes_only")
        self.assertTrue(result["interval"]["allow_bot_outreach"])
        self.assertEqual(result["weekly"]["days_of_week"], [1, 3, 5])
        self.assertFalse(result["daily"]["enabled"])
        self.assertEqual(result["daily"]["time_of_day"], "18:30")
        self.assertEqual(result["aliased"]["id"], "r4")
        self.assertEqual(result["aliased"]["prompt"], "check")
        self.assertEqual(result["aliased"]["notify_policy"], "always")
        self.assertEqual(result["aliased"]["days_of_week"], [2])
        self.assertFalse(result["aliased"]["allow_bot_outreach"])

    def test_schedule_summaries_are_human_readable(self) -> None:
        result = self._run(
            """
const interval = normalizeHubBotRoutine({ id: 'r1', schedule_kind: 'interval', interval_minutes: 120, timezone: 'Asia/Seoul' });
const hours = normalizeHubBotRoutine({ id: 'r2', schedule_kind: 'interval', interval_minutes: 60, timezone: 'Asia/Seoul' });
const minutes = normalizeHubBotRoutine({ id: 'r3', schedule_kind: 'interval', interval_minutes: 30, timezone: 'Asia/Seoul' });
const odd = normalizeHubBotRoutine({ id: 'r4', schedule_kind: 'interval', interval_minutes: 90, timezone: 'Asia/Seoul' });
const daily = normalizeHubBotRoutine({ id: 'r5', schedule_kind: 'daily', time_of_day: '09:00' });
const weekly = normalizeHubBotRoutine({ id: 'r6', schedule_kind: 'weekly', days_of_week: [1, 3, 5], time_of_day: '09:00' });
console.log(JSON.stringify({
 interval: hubBotRoutineScheduleText(interval),
 hours: hubBotRoutineScheduleText(hours),
 minutes: hubBotRoutineScheduleText(minutes),
 odd: hubBotRoutineScheduleText(odd),
 daily: hubBotRoutineScheduleText(daily),
 weekly: hubBotRoutineScheduleText(weekly),
 otherZone: hubBotRoutineScheduleText(normalizeHubBotRoutine({ id: 'r7', timezone: 'America/New_York', interval_minutes: 120 })),
}));
"""
        )
        self.assertEqual(result["interval"], "2시간마다 · KST")
        self.assertEqual(result["hours"], "1시간마다 · KST")
        self.assertEqual(result["minutes"], "30분마다 · KST")
        self.assertEqual(result["odd"], "90분마다 · KST")
        self.assertEqual(result["daily"], "매일 09:00 · KST")
        self.assertEqual(result["weekly"], "매주 월·수·금 09:00 · KST")
        self.assertEqual(result["otherZone"], "2시간마다 · America/New_York")

    def test_status_pills_notify_labels_and_time_values(self) -> None:
        result = self._run(
            """
const keys = [
 hubBotRoutineStatusKey({ enabled: true }),
 hubBotRoutineStatusKey({ enabled: false }),
 hubBotRoutineStatusKey({ enabled: true, running: true }),
 hubBotRoutineStatusKey({ enabled: true, error: 'boom' }),
];
console.log(JSON.stringify({
 keys,
 labels: keys.map(hubBotRoutineStatusLabel),
 notify: ['changes_only', 'always', 'on_blocker', 'other'].map(hubBotRoutineNotifyLabel),
 times: ['09:00', '23:59', '7:5', '24:00', ''].map(hubBotRoutineTimeValue),
 intervals: [120, 60, 90, 5, 0, 'abc', 99999].map(hubBotClampRoutineInterval),
 zoneLabels: ['Asia/Seoul', 'KST', '', 'Europe/Paris'].map(hubBotRoutineTimezoneLabel),
}));
"""
        )
        self.assertEqual(result["keys"], ["active", "paused", "running", "error"])
        self.assertEqual(result["labels"], ["활성", "일시정지", "실행 중", "오류"])
        self.assertEqual(
            result["notify"],
            ["변경·막힘 시만", "항상 보고", "막힘 시만", "변경·막힘 시만"],
        )
        self.assertEqual(result["times"], ["09:00", "23:59", "09:00", "09:00", "09:00"])
        self.assertEqual(result["intervals"], [120, 60, 90, 5, 120, 120, 10080])
        self.assertEqual(result["zoneLabels"], ["KST", "KST", "KST", "Europe/Paris"])

    def test_list_normalizer_accepts_all_response_shapes(self) -> None:
        result = self._run(
            """
console.log(JSON.stringify({
 wrapped: hubBotRoutineList({ ok: true, routines: [{ id: 'a', prompt: 'pa' }, { id: 'b', prompt: 'pb' }] }),
 array: hubBotRoutineList([{ id: 'c', title: 'tc' }, { id: 'd', prompt: 'pd' }]),
 items: hubBotRoutineList({ items: [{ id: 'e', title: 'te' }] }),
 data: hubBotRoutineList({ data: [{ id: 'f', prompt: 'pf' }] }),
 filtered: hubBotRoutineList({ routines: [{}, { id: '' }, { id: 'g', prompt: 'pg' }] }),
 empty: hubBotRoutineList(null),
 fromResponse: hubBotRoutineFromResponse({ ok: true, routine: { id: 'h', title: 'x' } }),
 missingResponse: hubBotRoutineFromResponse({ ok: true }),
}));
"""
        )
        self.assertEqual([r["id"] for r in result["wrapped"]], ["a", "b"])
        self.assertEqual([r["id"] for r in result["array"]], ["c", "d"])
        self.assertEqual([r["id"] for r in result["items"]], ["e"])
        self.assertEqual([r["id"] for r in result["data"]], ["f"])
        self.assertEqual([r["id"] for r in result["filtered"]], ["g"])
        self.assertEqual(result["empty"], [])
        self.assertEqual(result["fromResponse"]["id"], "h")
        self.assertEqual(result["fromResponse"]["title"], "x")
        self.assertIsNone(result["missingResponse"])

    def test_next_run_and_last_run_lines(self) -> None:
        result = self._run(
            """
console.log(JSON.stringify({
 noNext: hubBotRoutineNextRunText({ next_run_at: '' }),
 withNext: hubBotRoutineNextRunText({ next_run_at: '2026-03-04T05:06:00Z' }),
 noLast: hubBotRoutineLastRunText({}),
 lastOk: hubBotRoutineLastRunText({ last_status: 'ok', last_run_at: '2026-03-04T05:06:00Z', last_summary: 'all clear' }),
 lastFailed: hubBotRoutineLastRunText({ last_status: 'failed', last_summary: 'boom' }),
 longSummary: hubBotRoutineLastRunText({ last_status: 'ok', last_summary: 'x'.repeat(400) }),
}));
"""
        )
        self.assertEqual(result["noNext"], "다음 실행: 아직 없음")
        self.assertTrue(result["withNext"].startswith("다음 실행: "))
        self.assertEqual(result["noLast"], "")
        self.assertTrue(result["lastOk"].startswith("최근 실행: 성공"))
        self.assertIn("all clear", result["lastOk"])
        self.assertTrue(result["lastFailed"].startswith("최근 실행: 오류"))
        self.assertLessEqual(len(result["longSummary"]), 200)
        self.assertIn("…", result["longSummary"])


if __name__ == "__main__":
    unittest.main()
