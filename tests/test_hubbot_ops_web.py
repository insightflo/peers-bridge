"""Static and behavior tests for the HubBot ops dashboard UI.

Covers the needs-you triage strip inside ``direct:hubbot``, the 5-tab HubBot
settings dialog (watchdog + shared decision memories + missions), the pinned
sidebar badge, older-hub 404 tolerance, and KO/EN i18n.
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
        raise unittest.SkipTest("node is required for HubBot ops behavior tests")
    with tempfile.NamedTemporaryFile("w", suffix=".js", encoding="utf-8", delete=True) as fh:
        fh.write(js_body)
        fh.flush()
        proc = subprocess.run([node, fh.name], capture_output=True, text=True, check=False)
    if proc.returncode != 0:
        raise AssertionError(f"Node execution failed (rc={proc.returncode}):\n{proc.stderr}")
    return json.loads(proc.stdout)


class HubBotOpsStaticTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.html = DASHBOARD_PATH.read_text(encoding="utf-8")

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

    def test_zero_html_writer_primitives(self) -> None:
        for forbidden in FORBIDDEN_HTML_WRITERS + FORBIDDEN_EVAL:
            with self.subTest(forbidden=forbidden):
                self.assertNotIn(forbidden, self.html)

    def test_needs_you_strip_is_room_scoped(self) -> None:
        for token in (
            'id="hubbotNeedsYouBar"',
            'id="hubbotNeedsYouBadge"',
            'id="hubbotNeedsYouSummary"',
            'id="hubbotNeedsYouScanBtn"',
            'id="hubbotNeedsYouMemBtn"',
            'id="hubbotNeedsYouMissionBtn"',
            'id="hubbotNeedsYouToggle"',
            'id="hubbotNeedsYouDismissBtn"',
            "function hubBotNeedsBarVisible()",
            "activeRoomId === HUBBOT_ROOM_ID",
        ):
            with self.subTest(token=token):
                self.assertIn(token, self.html)
        # The strip is rendered from renderMessengerMain (above the message list).
        self.assertIn("renderHubBotNeedsYouBar();\n if (hbRoom) void loadHubBotBriefing();", self.html)
        self.assertLess(
            self.html.index('id="hubbotNeedsYouBar"'),
            self.html.index('id="ktmLog"'),
        )

    def test_needs_you_pill_on_pinned_hubbot_sidebar_row(self) -> None:
        for token in (
            "ktm-hubbot-needs-pill",
            "needsYouCount: hubBotNeedsCount(hbSidebar)",
            "entry.needsYouCount > 0",
            "hubBotNeedsCount(hb)",
        ):
            with self.subTest(token=token):
                self.assertIn(token, self.html)

    def test_five_tabs_and_keyboard_navigation(self) -> None:
        for token in (
            'id="hubbotTabSub"',
            'id="hubbotTabKey"',
            'id="hubbotTabOps"',
            'id="hubbotTabMemories"',
            'id="hubbotTabMissions"',
            'id="hubbotPanelMemories"',
            'id="hubbotPanelMissions"',
            'aria-controls="hubbotPanelMemories"',
            'aria-controls="hubbotPanelMissions"',
        ):
            with self.subTest(token=token):
                self.assertIn(token, self.html)
        self.assertIn(
            "const HUBBOT_TAB_IDS = ['hubbotTabSub', 'hubbotTabKey', 'hubbotTabOps', 'hubbotTabMemories', 'hubbotTabMissions'];",
            self.html,
        )
        self.assertIn(
            "const HUBBOT_PANEL_IDS = ['hubbotPanelSub', 'hubbotPanelKey', 'hubbotPanelOps', 'hubbotPanelMemories', 'hubbotPanelMissions'];",
            self.html,
        )
        # Arrow / Home / End navigation iterates all 5 tabs.
        self.assertIn("['ArrowRight', 'ArrowLeft', 'ArrowUp', 'ArrowDown', 'Home', 'End'].includes(event.key)", self.html)
        self.assertIn("hubBotNextTabIndex(idx, event.key, HUBBOT_TAB_IDS.length)", self.html)
        self.assertIn("function activateHubBotTab(tabId, moveFocus = false)", self.html)

    def test_operations_tab_watchdog_fields(self) -> None:
        for token in (
            'id="hubbotProactiveWatchdog"',
            'name="proactive_watchdog"',
            'id="hubbotStallMinutes"',
            'name="stall_threshold_minutes"',
            'min="5"',
            'max="240"',
            'value="15"',
            "proactiveWatchdog: $('hubbotProactiveWatchdog')",
            "stallThresholdMinutes: $('hubbotStallMinutes')",
            "proactive_watchdog: v.proactiveWatchdog !== false",
            "stall_threshold_minutes: hubBotClampStallMinutes(v.stallThresholdMinutes)",
            "$('hubbotProactiveWatchdog').checked = hubBotWatchdogEnabled(cfg)",
            "$('hubbotStallMinutes').value = String(hubBotClampStallMinutes(cfg.stall_threshold_minutes))",
        ):
            with self.subTest(token=token):
                self.assertIn(token, self.html)

    def test_memories_tab_form_and_crud_wiring(self) -> None:
        for token in (
            'id="hubbotMemTitle"',
            'id="hubbotMemRule"',
            'id="hubbotMemScope"',
            'id="hubbotMemAddBtn"',
            'id="hubbotMemList"',
            'value="global"',
            'value="tasks"',
            'value="bots"',
            "공유 규칙은 봇 제조사와 상관없이",
            "function addHubBotMemory()",
            "function toggleHubBotMemory(mem, btn, item)",
            "function deleteHubBotMemory(mem)",
            "function renderHubBotMemories()",
            "{ method: 'PATCH'",
            "{ method: 'DELETE' }",
        ):
            with self.subTest(token=token):
                self.assertIn(token, self.html)

    def test_missions_tab_planner_launch_cancel_wiring(self) -> None:
        for token in (
            'id="hubbotMissionGoal"',
            'id="hubbotMissionPlanBtn"',
            'id="hubbotMissionList"',
            "function planHubBotMission()",
            "function runHubBotMissionAction(mem, action)",
            "function renderHubBotMissions()",
            "auto_plan: true",
            "void runHubBotMissionAction(mission, 'launch')",
            "void runHubBotMissionAction(mission, 'cancel')",
            "'/api/hubbot/missions/' + encodeURIComponent(mem.id) + '/' + action",
            "mission.status === 'draft'",
            "mission.status === 'draft' || mission.status === 'running'",
            "hubBotMissionStatusLabel",
        ):
            with self.subTest(token=token):
                self.assertIn(token, self.html)

    def test_api_paths_and_older_hub_tolerance(self) -> None:
        for endpoint in (
            "/api/hubbot/briefing",
            "/api/hubbot/watchdog/scan",
            "/api/hubbot/memories",
            "/api/hubbot/missions",
        ):
            with self.subTest(endpoint=endpoint):
                self.assertIn(endpoint, self.html)
        for token in (
            "function isHubBotEndpointMissing(error)",
            "code === 404 || code === 405 || code === 501",
            "async function hubBotOptionalGet(path)",
            "hubBotMemoriesAvailable = res != null",
            "hubBotMissionsAvailable = res != null",
            "{ post_to_chat: true, force: true }",
        ):
            with self.subTest(token=token):
                self.assertIn(token, self.html)

    def test_ko_en_i18n_pairs(self) -> None:
        for pair in (
            "'공유 규칙', 'Shared Rules'",
            "'미션', 'Missions'",
            "'능동 멈춤·장애 감지', 'Proactive stall & failure watchdog'",
            "'멈춤 감지 기준 (분)', 'Stall threshold (minutes)'",
            "'규칙 추가', 'Add rule'",
            "'미션 계획 만들기', 'Plan mission'",
            "'지금 점검', 'Scan now'",
            "'모든 봇 정상', 'All bots healthy'",
            "'초안', 'Draft'",
            "'진행 중', 'Running'",
            "'취소됨', 'Cancelled'",
            "'전체', 'Global'",
        ):
            with self.subTest(pair=pair):
                self.assertIn(pair, self.html)


class HubBotOpsBehaviorTests(unittest.TestCase):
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

    def test_older_hub_missing_fields_default_cleanly(self) -> None:
        result = self._run_helpers(
            """
const out = {
 emptyBriefing: normalizeHubBotBriefing(null),
 nullBriefing: normalizeHubBotBriefing(undefined),
 emptyMemories: hubBotMemoryList(null),
 emptyMissions: hubBotMissionList(undefined),
 needsNull: hubBotNeedsCount(null),
 needsMissing: hubBotNeedsCount({}),
 stallMissing: hubBotClampStallMinutes(undefined),
 watchdogMissing: hubBotWatchdogEnabled({}),
 summaryEmpty: hubBotBriefingSummaryText(null),
};
console.log(JSON.stringify(out));
"""
        )
        self.assertEqual(result["emptyBriefing"]["needs_you_count"], 0)
        self.assertEqual(result["emptyBriefing"]["pending_approvals"], 0)
        self.assertEqual(result["emptyBriefing"]["summary"], "")
        self.assertEqual(result["nullBriefing"]["stalled_tasks"], 0)
        self.assertEqual(result["emptyMemories"], [])
        self.assertEqual(result["emptyMissions"], [])
        self.assertEqual(result["needsNull"], 0)
        self.assertEqual(result["needsMissing"], 0)
        self.assertEqual(result["stallMissing"], 15)
        self.assertTrue(result["watchdogMissing"])
        self.assertEqual(result["summaryEmpty"], "모든 봇 정상")

    def test_briefing_normalization_and_summary(self) -> None:
        result = self._run_helpers(
            """
const canonical = normalizeHubBotBriefing({ ok: true, briefing: { generated_at: 't0', needs_you_count: 3, summary: 's', pending_approvals: 1, stalled_tasks: 1, degraded_bots: 1, unanswered_rooms: 0, idle_bots: 2 } });
const flat = normalizeHubBotBriefing({ needs_you_count: '4' });
console.log(JSON.stringify({ canonical, flat, summary: hubBotBriefingSummaryText(canonical) }));
"""
        )
        self.assertEqual(result["canonical"]["needs_you_count"], 3)
        self.assertEqual(result["canonical"]["idle_bots"], 2)
        self.assertEqual(result["canonical"]["generated_at"], "t0")
        self.assertEqual(result["flat"]["needs_you_count"], 4)
        self.assertIn("승인 대기 1", result["summary"])
        self.assertIn("멈춘 업무 1", result["summary"])

    def test_stall_threshold_and_watchdog_normalization(self) -> None:
        result = self._run_helpers(
            """
console.log(JSON.stringify({
 values: [hubBotClampStallMinutes(5), hubBotClampStallMinutes(1), hubBotClampStallMinutes(999), hubBotClampStallMinutes('30'), hubBotClampStallMinutes('nope'), hubBotClampStallMinutes(null)],
 enabled: [hubBotWatchdogEnabled({ proactive_watchdog: true }), hubBotWatchdogEnabled({ proactive_watchdog: false }), hubBotWatchdogEnabled(null)],
}));
"""
        )
        self.assertEqual(result["values"], [5, 5, 240, 30, 15, 15])
        self.assertEqual(result["enabled"], [True, False, True])

    def test_memory_normalization_scopes_and_aliases(self) -> None:
        result = self._run_helpers(
            """
const canonical = hubBotMemoryList({ memories: [
 { id: 'm1', title: 'T', rule: 'R', scope: 'tasks', active: true },
 { memory_id: 'm2', name: 'N', content: 'C', scope: 'weird' },
 { id: 'm3', text: 'X', enabled: false },
] });
const arrayShape = hubBotMemoryList([{ id: 'a1', rule: 'r' }]);
console.log(JSON.stringify({
 canonical, arrayShape,
 scopes: ['global', 'tasks', 'bots', 'other'].map(hubBotMemoryScopeLabel),
}));
"""
        )
        first = result["canonical"][0]
        self.assertEqual(first["id"], "m1")
        self.assertEqual(first["scope"], "tasks")
        self.assertTrue(first["active"])
        self.assertEqual(result["canonical"][1]["id"], "m2")
        self.assertEqual(result["canonical"][1]["title"], "N")
        self.assertEqual(result["canonical"][1]["rule"], "C")
        self.assertEqual(result["canonical"][1]["scope"], "global")
        self.assertFalse(result["canonical"][2]["active"])
        self.assertEqual(result["arrayShape"], [{"id": "a1", "title": "", "rule": "r", "scope": "global", "active": True, "created_at": ""}])
        self.assertEqual(result["scopes"], ["전체", "업무", "봇", "전체"])

    def test_mission_normalization_statuses_and_progress(self) -> None:
        result = self._run_helpers(
            """
const canonical = hubBotMissionList({ missions: [
 { id: 'mis1', goal: 'G', status: 'in_progress', steps: [
  { id: 's1', title: 'A', bot_id: 'ops', status: 'done' },
  { title: 'B', assignee: 'research', status: 'running' },
 ] },
 { mission_id: 'mis2', title: 'T2', status: 'completed', done_count: 2, total_count: 3 },
 { id: 'mis3', goal: 'G3', status: 'canceled' },
] });
const legacy = hubBotMissionList([{ id: 'x', goal: 'X', status: 'weird' }]);
console.log(JSON.stringify({
 canonical, legacy,
 statuses: ['draft', 'running', 'done', 'cancelled', 'in_progress', 'completed', 'canceled', 'unknown'].map(hubBotMissionStatusLabel),
 aliasStatus: ['in_progress', 'completed', 'canceled', 'queued', 'nope'].map(normalizeHubBotMissionStatus),
}));
"""
        )
        first = result["canonical"][0]
        self.assertEqual(first["status"], "running")
        self.assertEqual(first["total_count"], 2)
        self.assertEqual(first["done_count"], 1)
        self.assertEqual(first["steps"][1]["bot_id"], "research")
        second = result["canonical"][1]
        self.assertEqual(second["status"], "done")
        self.assertEqual(second["done_count"], 2)
        self.assertEqual(second["total_count"], 3)
        self.assertEqual(result["canonical"][2]["status"], "cancelled")
        self.assertEqual(result["legacy"][0]["status"], "draft")
        self.assertEqual(result["statuses"], ["초안", "진행 중", "완료", "취소됨", "진행 중", "완료", "취소됨", "초안"])
        self.assertEqual(result["aliasStatus"], ["running", "done", "cancelled", "draft", "draft"])

    def test_config_payload_carries_ops_fields(self) -> None:
        result = self._run_helpers(
            """
const withOps = buildHubBotConfigPayload({ provider: 'openai', proactiveWatchdog: false, stallThresholdMinutes: 240 }, {});
const defaults = buildHubBotConfigPayload({ provider: 'openai' }, {});
const oauth = buildHubBotConfigPayload({ oauthToken: 'tok', proactiveWatchdog: true, stallThresholdMinutes: 1 }, {});
console.log(JSON.stringify({ withOps, defaults, oauth }));
"""
        )
        self.assertFalse(result["withOps"]["proactive_watchdog"])
        self.assertEqual(result["withOps"]["stall_threshold_minutes"], 240)
        self.assertTrue(result["defaults"]["proactive_watchdog"])
        self.assertEqual(result["defaults"]["stall_threshold_minutes"], 15)
        self.assertTrue(result["oauth"]["proactive_watchdog"])
        self.assertEqual(result["oauth"]["stall_threshold_minutes"], 5)
        self.assertEqual(result["oauth"]["auth_type"], "subscription")

    def test_five_tab_keyboard_helper_wraps_over_five(self) -> None:
        result = self._run_helpers(
            """
console.log(JSON.stringify({
 right: [0, 1, 2, 3, 4].map(i => hubBotNextTabIndex(i, 'ArrowRight', 5)),
 left: [0, 4].map(i => hubBotNextTabIndex(i, 'ArrowLeft', 5)),
 home: hubBotNextTabIndex(3, 'Home', 5),
 end: hubBotNextTabIndex(1, 'End', 5),
}));
"""
        )
        self.assertEqual(result["right"], [1, 2, 3, 4, 0])
        self.assertEqual(result["left"], [4, 3])
        self.assertEqual(result["home"], 0)
        self.assertEqual(result["end"], 4)


if __name__ == "__main__":
    unittest.main()
