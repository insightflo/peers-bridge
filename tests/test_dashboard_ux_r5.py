"""Round-5 Web Dashboard Timeline View, Activity Feed, Task Templates, Room Goal & Catch-Up tests (Issues #45-#49)."""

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


def _extract_r5_pure_helpers(html: str) -> str:
    start = html.index("// --- R5 UX Pure Helpers ---")
    end = html.index("// --- End R5 UX Pure Helpers ---", start)
    return html[start:end]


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


def _run_node_json(js_body: str) -> dict:
    node = shutil.which("node")
    if node is None:
        raise unittest.SkipTest("node is required for JS logic tests")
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


class DashboardUxR5StaticA11yTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.html = DASHBOARD_PATH.read_text(encoding="utf-8")
        parser = _ButtonCollector()
        parser.feed(cls.html)
        cls.buttons_by_id = parser.buttons_by_id

    def test_security_scripts_markers_and_anchor_ordering(self) -> None:
        for forbidden in ("innerHTML", "outerHTML", "insertAdjacentHTML", "state.peers", "eval(", "new Function"):
            with self.subTest(forbidden=forbidden):
                self.assertNotIn(forbidden, self.html)
        for marker in (
            "// --- End R1 UX Pure Helpers ---",
            "// --- End R2 UX Pure Helpers ---",
            "// --- End R3 UX Pure Helpers ---",
            "// --- End R4 UX Pure Helpers ---",
            "// --- R5 UX Pure Helpers ---",
            "// --- End R5 UX Pure Helpers ---",
        ):
            self.assertIn(marker, self.html)

        sv = self.html.index('id="boardSavedViewsBar"')
        ba = self.html.index('id="boardAnalyticsStrip"')
        bf = self.html.index('id="boardFilters"')
        self.assertLess(sv, ba)
        self.assertLess(ba, bf)

        scripts = _extract_scripts(self.html)
        self.assertEqual(len(scripts), 2)
        node = shutil.which("node")
        if node is None:
            self.skipTest("node is required")
        for idx, script in enumerate(scripts):
            with tempfile.NamedTemporaryFile("w", suffix=".js", encoding="utf-8", delete=True) as fh:
                fh.write(script)
                fh.flush()
                proc = subprocess.run([node, "--check", fh.name], capture_output=True, text=True)
                self.assertEqual(proc.returncode, 0, f"script[{idx}] failed node --check: {proc.stderr}")

    def test_dom_structure_dialogs_storage_keys_and_shortcuts(self) -> None:
        # #45 Timeline view mode switcher & storage key
        self.assertIn('id="boardViewTimeline"', self.html)
        self.assertIn('id="boardTimelineWrap"', self.html)
        self.assertIn("peers_bridge.boardViewMode", self.html)

        # #46 Activity feed sibling dialog AFTER #messengerDialog, opened with showModal(), close-before-jump
        m_start = self.html.index('<dialog id="messengerDialog"')
        m_end = self.html.index("</dialog>", m_start)
        af_idx = self.html.index('<dialog id="activityFeedDialog"')
        self.assertGreater(af_idx, m_end, "#activityFeedDialog must be a sibling AFTER #messengerDialog")
        self.assertIn('id="activityFeedBtn"', self.html)
        self.assertNotRegex(self.html, r"activityFeedDialog[^;]*\.show\(\)")
        fn_open = self.html[self.html.index("function openActivityFeedDialog(") : self.html.index("function closeActivityFeedDialog(")]
        self.assertIn("dlg.showModal()", fn_open)
        fn_jump = self.html[self.html.index("function jumpFromActivityFeed(") : self.html.index("if ($('activityFeedBtn'))")]
        self.assertLess(fn_jump.index("closeActivityFeedDialog(false)"), fn_jump.index("openMessengerRoom("))

        # #47 Task templates inside #taskDialog
        t_start = self.html.index('<dialog id="taskDialog"')
        t_end = self.html.index("</dialog>", t_start)
        t_block = self.html[t_start:t_end]
        for req_id in ("taskTemplateSelect", "taskTemplateSaveBtn", "taskTemplateConfirmSaveBtn", "taskTemplateDelBtn"):
            self.assertIn(f'id="{req_id}"', t_block)
        self.assertIn("peers_bridge.taskTemplates", self.html)

        # #48 Room Goal bar & #49 Next Unread pill inside #messengerDialog
        m_block = self.html[m_start:m_end]
        for req_id in ("ktmGoalBar", "ktmGoalToggleBtn", "ktmGoalEditBtn", "ktmGoalClearBtn", "ktmGoalSaveBtn", "ktmNextUnreadBtn"):
            self.assertIn(f'id="{req_id}"', m_block)
        self.assertIn("peers_bridge.roomGoals", self.html)

        # #49 Alt+Shift+ArrowDown shortcut guarded against IME/inputs
        kd_start = self.html.index("event.altKey && event.shiftKey")
        kd_block = self.html[kd_start : kd_start + 600]
        self.assertIn("event.isComposing", kd_block)
        self.assertIn("isTypingElement(document.activeElement)", kd_block)
        self.assertIn("jumpToNextNeedsYouRoom", kd_block)

    def test_aria_labels_transitions_and_wcag_aa_contrast_both_themes(self) -> None:
        r5_button_ids = [
            "boardViewTimeline",
            "activityFeedBtn",
            "activityFeedCloseBtn",
            "afTabAll",
            "afTabMessages",
            "afTabTasks",
            "afTabApprovals",
            "taskTemplateSaveBtn",
            "taskTemplateDelBtn",
            "taskTemplateConfirmSaveBtn",
            "taskTemplateCancelSaveBtn",
            "ktmGoalToggleBtn",
            "ktmGoalEditBtn",
            "ktmGoalClearBtn",
            "ktmGoalSaveBtn",
            "ktmGoalCancelBtn",
            "ktmNextUnreadBtn",
        ]
        for bid in r5_button_ids:
            with self.subTest(button_id=bid):
                self.assertIn(bid, self.buttons_by_id)
                self.assertTrue(self.buttons_by_id[bid].get("aria-label", "").strip(), f"Missing aria-label on #{bid}")

        r2_start = self.html.index("/* --- R2 UX Polish:")
        style_end = self.html.index("</style>", r2_start)
        css_tail = self.html[r2_start:style_end]
        for m in re.finditer(r"transition\s*:\s*([^;}]+)", css_tail):
            self.assertNotRegex(m.group(1), r"\b(width|height|left|right|top|bottom|margin|padding|all)\b")
            for ms in re.finditer(r"(\d+)ms", m.group(1)):
                self.assertLessEqual(int(ms.group(1)), 180)

        contrast_pairs = [
            (".btl-bucket", "color", "background"),
            (":root[data-theme=\"light\"] .btl-bucket", "color", "background"),
            (".btl-bucket-cnt", "color", "background"),
            (":root[data-theme=\"light\"] .btl-bucket-cnt", "color", "background"),
            (".btl-status-btn", "color", "background"),
            (".btl-status-btn.st-in_progress", "color", "background"),
            (".btl-status-btn.st-review", "color", "background"),
            (".btl-status-btn.st-done", "color", "background"),
            (":root[data-theme=\"light\"] .btl-status-btn", "color", "background"),
            (":root[data-theme=\"light\"] .btl-status-btn.st-in_progress", "color", "background"),
            (":root[data-theme=\"light\"] .btl-status-btn.st-review", "color", "background"),
            (":root[data-theme=\"light\"] .btl-status-btn.st-done", "color", "background"),
            (".btl-prio-high", "color", "background"),
            (":root[data-theme=\"light\"] .btl-prio-high", "color", "background"),
            (".btl-age", "color", "background"),
            (":root[data-theme=\"light\"] .btl-age", "color", "background"),
            ("dialog.activity-feed-dialog", "color", "background"),
            (":root[data-theme=\"light\"] dialog.activity-feed-dialog", "color", "background"),
            (".af-tab", "color", "background"),
            (".af-tab[aria-selected=\"true\"]", "color", "background"),
            (":root[data-theme=\"light\"] .af-tab", "color", "background"),
            (":root[data-theme=\"light\"] .af-tab[aria-selected=\"true\"]", "color", "background"),
            (".af-item", "color", "background"),
            (":root[data-theme=\"light\"] .af-item", "color", "background"),
            (".af-item-badge.is-urgent", "color", "background"),
            (":root[data-theme=\"light\"] .af-item-badge.is-urgent", "color", "background"),
            (".task-tpl-bar", "color", "background"),
            (":root[data-theme=\"light\"] .task-tpl-bar", "color", "background"),
            (".ktm-goal-bar", "color", "background"),
            (":root[data-theme=\"light\"] .ktm-goal-bar", "color", "background"),
            (".ktm-goal-act", "color", "background"),
            (":root[data-theme=\"light\"] .ktm-goal-act", "color", "background"),
            (".ktm-next-unread-btn", "color", "background"),
            (":root[data-theme=\"light\"] .ktm-next-unread-btn", "color", "background"),
            (".ktm-next-unread-cnt", "color", "background"),
            (":root[data-theme=\"light\"] .ktm-next-unread-cnt", "color", "background"),
        ]
        for sel, fg_p, bg_p in contrast_pairs:
            with self.subTest(selector=sel):
                fg = _parse_hex(_extract_css_decl(self.html, sel, fg_p))
                bg = _parse_hex(_extract_css_decl(self.html, sel, bg_p))
                ratio = _contrast(fg, bg)
                self.assertGreaterEqual(ratio, 4.5, f"{sel} contrast {ratio:.2f}:1 < 4.5:1")

    def test_room_goal_editor_buttons_layout_prevents_shrink_and_wrap(self) -> None:
        self.assertEqual(_extract_css_decl(self.html, ".ktm-goal-act", "flex"), "0 0 auto")
        self.assertEqual(_extract_css_decl(self.html, ".ktm-goal-act", "display"), "inline-flex")
        self.assertEqual(_extract_css_decl(self.html, ".ktm-goal-act", "align-items"), "center")
        self.assertEqual(_extract_css_decl(self.html, ".ktm-goal-act", "justify-content"), "center")
        self.assertEqual(_extract_css_decl(self.html, ".ktm-goal-act", "gap"), "4px")
        self.assertEqual(_extract_css_decl(self.html, ".ktm-goal-act", "white-space"), "nowrap")
        self.assertEqual(_extract_css_decl(self.html, ".ktm-goal-act", "word-break"), "keep-all")
        self.assertEqual(_extract_css_decl(self.html, ".ktm-goal-act", "line-height"), "1.2")

        self.assertEqual(_extract_css_decl(self.html, ".ktm-goal-form", "display"), "flex")
        self.assertEqual(_extract_css_decl(self.html, ".ktm-goal-form", "align-items"), "center")
        self.assertEqual(_extract_css_decl(self.html, ".ktm-goal-form", "gap"), "6px")
        self.assertEqual(_extract_css_decl(self.html, ".ktm-goal-form", "min-width"), "0")
        self.assertEqual(_extract_css_decl(self.html, ".ktm-goal-form[hidden]", "display"), "none")

        self.assertEqual(_extract_css_decl(self.html, ".ktm-goal-form .ktm-goal-act", "min-height"), "28px")
        self.assertEqual(_extract_css_decl(self.html, ".ktm-goal-form .ktm-goal-act", "padding"), "4px 12px")

        self.assertEqual(_extract_css_decl(self.html, ".ktm-goal-input", "flex"), "1 1 0%")
        self.assertEqual(_extract_css_decl(self.html, ".ktm-goal-input", "width"), "auto")
        self.assertEqual(_extract_css_decl(self.html, ".ktm-goal-input", "min-width"), "0")
        self.assertEqual(_extract_css_decl(self.html, ".ktm-goal-input", "min-height"), "28px")


class DashboardUxR5PureHelperBehaviorTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        html = DASHBOARD_PATH.read_text(encoding="utf-8")
        r2_norm = html[html.index("function normalizeBoardViewMode(") : html.index("function adjacentBoardStatus(")]
        cls.helpers_js = r2_norm + "\n" + _extract_r5_pure_helpers(html)

    def test_issue45_timeline_bucketing_age_and_status_cycle(self) -> None:
        res = _run_node_json(
            self.helpers_js
            + r"""
const now = Date.parse('2026-06-15T15:00:00Z');
const tasks = [
 { id: 1, title: 'Today newest', status: 'queued', updated_at: '2026-06-15T14:30:00Z' },
 { id: 2, title: 'Today earlier', status: 'in_progress', updated_at: '2026-06-15T01:00:00Z' },
 { id: 3, title: 'Yesterday item', status: 'review', updated_at: '2026-06-14T18:00:00Z' },
 { id: 4, title: 'Week item', status: 'done', updated_at: '2026-06-10T10:00:00Z' },
 { id: 5, title: 'Older item', status: 'queued', updated_at: '2026-05-01T10:00:00Z' },
 { id: 6, title: 'Missing ts', status: 'queued' },
];
const buckets = groupTasksByTimeline(tasks, now);
console.log(JSON.stringify({
 normTimeline: normalizeBoardViewMode('timeline'),
 normList: normalizeBoardViewMode('list'),
 normFallback: normalizeBoardViewMode('other'),
 cycle: ['queued','in_progress','review','done'].map(nextCycleTaskStatus),
 ages: [
  formatRelativeAgeBadge('2026-06-15T14:59:30Z', now),
  formatRelativeAgeBadge('2026-06-15T14:30:00Z', now),
  formatRelativeAgeBadge('2026-06-15T12:00:00Z', now),
  formatRelativeAgeBadge('2026-06-13T15:00:00Z', now),
  formatRelativeAgeBadge('', now),
 ],
 bucketKeys: buckets.map(b => b.key),
 bucketIds: buckets.map(b => b.tasks.map(t => t.id)),
}));
"""
        )
        self.assertEqual(res["normTimeline"], "timeline")
        self.assertEqual(res["normList"], "list")
        self.assertEqual(res["normFallback"], "board")
        self.assertEqual(res["cycle"], ["in_progress", "review", "done", "queued"])
        self.assertEqual(res["ages"], ["now", "30m", "3h", "2d", "—"])
        self.assertEqual(res["bucketKeys"], ["today", "yesterday", "this_week", "older"])
        self.assertEqual(res["bucketIds"], [[1, 2], [3], [4], [5, 6]])

    def test_issue46_workspace_activity_feed_aggregation_and_filtering(self) -> None:
        res = _run_node_json(
            self.helpers_js
            + r"""
const feed = buildWorkspaceActivityFeed({
 messages: [{ id: 10, from_id: 'bot1', text: 'Build green', sent_at: '2026-06-15T10:00:00Z', room_id: 'direct:bot1' }],
 approvals: [{ id: 20, title: 'Deploy prod', status: 'pending', requester_id: 'bot1', created_at: '2026-06-15T12:00:00Z' }],
 tasks: [{ id: 30, title: 'Fix crash', status: 'review', priority: 'high', updated_at: '2026-06-15T11:00:00Z' }],
 peers: [{ id: 'bot1', alias: 'Alpha', online: true, last_seen: '2026-06-15T09:00:00Z' }, { id: 'me', role: 'human', online: true }],
});
console.log(JSON.stringify({
 ids: feed.map(x => x.id),
 urgentIds: feed.filter(x => x.urgent).map(x => x.id),
 msgCount: filterWorkspaceActivityFeed(feed, 'messages').length,
 taskCount: filterWorkspaceActivityFeed(feed, 'tasks').length,
 apCount: filterWorkspaceActivityFeed(feed, 'approvals').length,
 allCount: filterWorkspaceActivityFeed(feed, 'all').length,
}));
"""
        )
        self.assertEqual(res["ids"], ["ap:20", "task:30", "msg:10", "peer:bot1"])
        self.assertEqual(res["urgentIds"], ["ap:20", "task:30"])
        self.assertEqual(res["msgCount"], 1)
        self.assertEqual(res["taskCount"], 1)
        self.assertEqual(res["apCount"], 1)
        self.assertEqual(res["allCount"], 4)

    def test_issue47_task_templates_store_and_prefill(self) -> None:
        res = _run_node_json(
            self.helpers_js
            + r"""
const mem = new Map();
const storage = { getItem: k => mem.has(k) ? mem.get(k) : null, setItem: (k, v) => mem.set(k, String(v)) };
const store = createTaskTemplatesStore(storage);
const builtins = store.list();
const saved = store.save({ name: 'Release Check', titlePrefix: '[Release] ', priority: 'high', description: '- [ ] Tag\n- [ ] Deploy' });
const applied1 = applyTaskTemplateToFields(saved, 'v2.4');
const applied2 = applyTaskTemplateToFields(saved, '[Release] v2.4');
const blockedDel = store.remove('builtin:bug_report');
const customDel = store.remove(saved.id);
console.log(JSON.stringify({
 builtinCount: builtins.length,
 savedPersisted: Boolean(mem.get('peers_bridge.taskTemplates')),
 applied1,
 applied2,
 blockedDel,
 customDel,
 afterDelCount: store.list().length,
}));
"""
        )
        self.assertEqual(res["builtinCount"], 3)
        self.assertTrue(res["savedPersisted"])
        self.assertEqual(res["applied1"]["title"], "[Release] v2.4")
        self.assertEqual(res["applied1"]["priority"], "high")
        self.assertEqual(res["applied2"]["title"], "[Release] v2.4")
        self.assertFalse(res["blockedDel"])
        self.assertTrue(res["customDel"])
        self.assertEqual(res["afterDelCount"], 3)

    def test_issue48_room_goals_store(self) -> None:
        res = _run_node_json(
            self.helpers_js
            + r"""
const mem = new Map();
const storage = { getItem: k => mem.has(k) ? mem.get(k) : null, setItem: (k, v) => mem.set(k, String(v)) };
const store = createRoomGoalsStore(storage);
store.set('direct:bot1', 'Ship Round 5 by Friday');
store.setCollapsed('direct:bot1', true);
const g1 = store.get('direct:bot1');
const hist = store.set('history', 'ignored');
store.clear('direct:bot1');
const g2 = store.get('direct:bot1');
console.log(JSON.stringify({ g1, hist, g2, keyPresent: mem.has('peers_bridge.roomGoals') }));
"""
        )
        self.assertEqual(res["g1"]["text"], "Ship Round 5 by Friday")
        self.assertTrue(res["g1"]["collapsed"])
        self.assertIsNone(res["hist"])
        self.assertIsNone(res["g2"])
        self.assertTrue(res["keyPresent"])

    def test_issue49_pick_next_needs_you_room_cycling(self) -> None:
        res = _run_node_json(
            self.helpers_js
            + r"""
const rooms = [
 { id: 'history', name: 'History', unreadCnt: 99 },
 { id: 'all', name: 'All', unreadCnt: 0, pendingApprovals: 0 },
 { id: 'direct:b1', name: 'Bot1', unreadCnt: 3, pendingApprovals: 0, lastTs: 100 },
 { id: 'direct:b2', name: 'Bot2', unreadCnt: 1, pendingApprovals: 2, lastTs: 50 },
 { id: 'group:g1', name: 'Ops', unreadCnt: 5, pendingApprovals: 0, lastTs: 200 },
];
console.log(JSON.stringify({
 fromAll: pickNextNeedsYouRoom(rooms, 'all'),
 fromB2: pickNextNeedsYouRoom(rooms, 'direct:b2'),
 fromG1: pickNextNeedsYouRoom(rooms, 'group:g1'),
 fromB1Wrap: pickNextNeedsYouRoom(rooms, 'direct:b1'),
 onlySelf: pickNextNeedsYouRoom([{ id: 'direct:b1', unreadCnt: 2 }], 'direct:b1'),
 none: pickNextNeedsYouRoom([{ id: 'all', unreadCnt: 0 }], 'all'),
}));
"""
        )
        # Priority order: direct:b2 (pendingApprovals=2) -> group:g1 (unread=5) -> direct:b1 (unread=3)
        self.assertEqual(res["fromAll"]["roomId"], "direct:b2")
        self.assertEqual(res["fromAll"]["remaining"], 3)
        self.assertEqual(res["fromB2"]["roomId"], "group:g1")
        self.assertEqual(res["fromG1"]["roomId"], "direct:b1")
        self.assertEqual(res["fromB1Wrap"]["roomId"], "direct:b2")
        self.assertIsNone(res["onlySelf"]["roomId"])
        self.assertEqual(res["onlySelf"]["remaining"], 0)
        self.assertIsNone(res["none"]["roomId"])


if __name__ == "__main__":
    unittest.main()
