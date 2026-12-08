"""Round-1 Web Dashboard UI/UX & PMS regression tests (Issues #5-#9 / W1-W5)."""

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


def _extract_pure_helpers(html: str) -> str:
    start = html.index("// --- R1 UX Pure Helpers ---")
    end = html.index("// --- End R1 UX Pure Helpers ---", start)
    return html[start:end]


class _ButtonCollector(HTMLParser):
    def __init__(self) -> None:
        super().__init__()
        self.buttons_by_id: dict[str, dict[str, str]] = {}
        self.mob_primary_buttons: list[dict[str, str]] = []

    def handle_starttag(self, tag: str, attrs: list[tuple[str, str | None]]) -> None:
        if tag.lower() != "button":
            return
        attr_map = {k.lower(): (v or "") for k, v in attrs}
        btn_id = attr_map.get("id", "")
        if btn_id:
            self.buttons_by_id[btn_id] = attr_map
        classes = attr_map.get("class", "").split()
        if "mob-primary" in classes:
            self.mob_primary_buttons.append(attr_map)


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


class DashboardUxR1StaticAndA11yTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.html = DASHBOARD_PATH.read_text(encoding="utf-8")
        parser = _ButtonCollector()
        parser.feed(cls.html)
        cls.buttons_by_id = parser.buttons_by_id
        cls.mob_primary_buttons = parser.mob_primary_buttons

    def test_security_zero_innerhtml_and_valid_inline_scripts(self) -> None:
        self.assertNotIn("innerHTML", self.html)
        self.assertNotIn("state.peers", self.html)
        node = shutil.which("node")
        if node is None:
            self.skipTest("node is required for inline JS syntax checks")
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

    def test_w1_command_palette_and_shortcut_dialogs_use_top_layer_showmodal(self) -> None:
        self.assertIn('<dialog id="cmdPaletteDialog" class="cmd-palette-dialog" aria-label="Command Palette">', self.html)
        self.assertIn('<dialog id="shortcutCheatsheetDialog" class="shortcut-dialog"', self.html)
        self.assertIn('id="cmdPaletteBtn"', self.html)
        self.assertIn('id="cmdPaletteInput"', self.html)
        self.assertIn('id="cmdPaletteList"', self.html)
        self.assertIn("aria-activedescendant", self.html)
        self.assertIn("closeMessengerIfOpenForNav()", self.html)
        # Ensure showModal() is used and never .show() on these dialogs
        self.assertNotRegex(self.html, r"(cmdPaletteDialog|shortcutCheatsheetDialog)[^;]*\.show\(\)")
        cmd_fn_start = self.html.index("function openCommandPalette()")
        cmd_fn_end = self.html.index("function closeCommandPalette(", cmd_fn_start)
        self.assertIn("dlg.showModal()", self.html[cmd_fn_start:cmd_fn_end])
        sc_fn_start = self.html.index("function openShortcutCheatsheet()")
        sc_fn_end = self.html.index("function closeShortcutCheatsheet()", sc_fn_start)
        self.assertIn("dlg.showModal()", self.html[sc_fn_start:sc_fn_end])

    def test_w2_triage_sidebar_viewport_and_safe_area_polish(self) -> None:
        for req_id in ("ktmSidebarSearch", "ktmSidebarSearchClear", "ktmSidebarFilters"):
            self.assertIn(f'id="{req_id}"', self.html)
        for filt in ("all", "needs_you", "unread", "online"):
            self.assertIn(f'data-filter="{filt}"', self.html)
        self.assertIn("peerUnansweredBadge(bot)", self.html)
        self.assertIn("--ktm-vvh", self.html)
        self.assertIn("height:var(--ktm-vvh,100dvh)", self.html)
        self.assertIn("window.visualViewport", self.html)
        self.assertIn("env(safe-area-inset-bottom", self.html)
        self.assertIn("font-variant-numeric:tabular-nums", self.html)
        self.assertIn("prefers-reduced-motion", self.html)

    def test_w3_board_quick_filters_quick_add_and_upgraded_pin(self) -> None:
        for req_id in ("boardQuickAddForm", "boardQuickAddInput", "boardQuickAddPriority", "boardQuickAddSubmit"):
            self.assertIn(f'id="{req_id}"', self.html)
        self.assertIn("data-quick-filter", self.html.replace("dataset.quickFilter", "data-quick-filter"))
        self.assertIn("extractTaskTitleFromMessage(item.text, 80)", self.html)
        self.assertIn("source_message_id: item.id", self.html)
        self.assertIn("View on Board", self.html)
        self.assertIn("현황판 보기", self.html)
        # Verify quick-add uses valid broker status ('queued') and dispatch: false
        qa_start = self.html.index("$('boardQuickAddForm').addEventListener('submit'")
        qa_block = self.html[qa_start : qa_start + 1200]
        self.assertIn("status: 'queued'", qa_block)
        self.assertIn("dispatch: false", qa_block)

    def test_w4_drafts_in_room_search_unread_divider_code_copy_and_top_layer_toast(self) -> None:
        self.assertIn("peers_bridge.drafts", self.html)
        self.assertIn("ktmDraftRoomId", self.html)
        self.assertIn('id="ktmToast"', self.html)
        # Ensure #ktmToast lives inside #messengerDialog for top-layer visibility
        m_start = self.html.index('<dialog id="messengerDialog"')
        m_end = self.html.index("</dialog>", m_start)
        self.assertIn('id="ktmToast"', self.html[m_start:m_end])

        for req_id in (
            "ktmRoomSearchToggle",
            "ktmRoomSearchBar",
            "ktmRoomSearchInput",
            "ktmRoomSearchCount",
            "ktmRoomSearchPrev",
            "ktmRoomSearchNext",
            "ktmRoomSearchClose",
        ):
            self.assertIn(f'id="{req_id}"', self.html)
        self.assertIn("kt-search-hit", self.html)
        self.assertIn("kt-unread-divider", self.html)
        self.assertIn("kt-code-card", self.html)
        self.assertIn("kt-code-copy", self.html)

        # Unread divider snapshot MUST happen BEFORE markIncomingRead(raw)
        rm_start = self.html.index("function renderMessengerMain(")
        rm_block = self.html[rm_start : rm_start + 8000]
        snap_idx = rm_block.index("computeFirstUnreadMessageId(")
        mark_idx = rm_block.index("markIncomingRead(raw)")
        self.assertLess(snap_idx, mark_idx)

        # msgSig must include unread divider, search state, and optimistic sig, and NOT draft text
        sig_start = self.html.index("const msgSig = [")
        sig_end = self.html.index("].join('|');", sig_start)
        sig_block = self.html[sig_start:sig_end]
        self.assertIn("roomUnreadDividerId", sig_block)
        self.assertIn("ktmRoomSearchState", sig_block)
        self.assertIn("optimisticSigForRoom", sig_block)
        self.assertNotIn("draftStore", sig_block)

    def test_w5_aria_label_audit_for_icon_only_and_mobile_collapsed_buttons(self) -> None:
        self.assertGreaterEqual(len(self.mob_primary_buttons), 4)
        for btn in self.mob_primary_buttons:
            with self.subTest(mob_primary_id=btn.get("id", "<unnamed>")):
                self.assertTrue(btn.get("aria-label", "").strip(), f"Missing aria-label on .mob-primary button: {btn}")

        required_icon_button_ids = [
            "cmdPaletteBtn",
            "openMessenger",
            "toggleBoard",
            "newPeer",
            "pushToggle",
            "mobileMenuBtn",
            "ktmRoomSearchToggle",
            "ktmVoiceCfgBtn",
            "vcMuteBtn",
            "vcBargeBtn",
            "vcHangupBtn",
            "ktmSidebarSearchClear",
            "ktmRoomSearchPrev",
            "ktmRoomSearchNext",
            "ktmRoomSearchClose",
            "shortcutDialogClose",
        ]
        for btn_id in required_icon_button_ids:
            with self.subTest(button_id=btn_id):
                self.assertIn(btn_id, self.buttons_by_id, f"Expected button #{btn_id} not found")
                self.assertTrue(
                    self.buttons_by_id[btn_id].get("aria-label", "").strip(),
                    f"Button #{btn_id} is missing aria-label",
                )

        # Dynamic icon-only buttons created in JS
        self.assertIn("pinBtn.setAttribute('aria-label', pinLabel)", self.html)
        self.assertIn("editBtn.setAttribute('aria-label', editBtn.title)", self.html)
        self.assertIn("copyCodeBtn.setAttribute('aria-label', t('코드 복사', 'Copy code'))", self.html)

        # Actionable empty states
        self.assertIn("empty-state-cta", self.html)
        self.assertIn("resetSidebarFilters", self.html)
        self.assertIn("resetBoardFilters", self.html)

    def test_w4_light_theme_unread_divider_and_opt_err_wcag_aa_contrast(self) -> None:
        def _parse_rgb(color_str: str, under: tuple[int, int, int] | None = None) -> tuple[int, int, int]:
            c = color_str.strip().lower()
            m_hex = re.fullmatch(r"#([0-9a-f]{6})", c)
            if m_hex:
                h = m_hex.group(1)
                return (int(h[0:2], 16), int(h[2:4], 16), int(h[4:6], 16))
            m_rgba = re.fullmatch(r"rgba\(\s*(\d+)\s*,\s*(\d+)\s*,\s*(\d+)\s*,\s*([0-9.]+)\s*\)", c)
            if m_rgba:
                assert under is not None, "underlay RGB required to composite rgba()"
                r, g, b, a = int(m_rgba.group(1)), int(m_rgba.group(2)), int(m_rgba.group(3)), float(m_rgba.group(4))
                return (
                    round(r * a + under[0] * (1.0 - a)),
                    round(g * a + under[1] * (1.0 - a)),
                    round(b * a + under[2] * (1.0 - a)),
                )
            raise AssertionError(f"Unsupported color syntax: {color_str!r}")

        def _rel_lum(rgb: tuple[int, int, int]) -> float:
            def _chan(v: int) -> float:
                s = v / 255.0
                return s / 12.92 if s <= 0.03928 else ((s + 0.055) / 1.055) ** 2.4
            return 0.2126 * _chan(rgb[0]) + 0.7152 * _chan(rgb[1]) + 0.0722 * _chan(rgb[2])

        def _contrast(fg: tuple[int, int, int], bg: tuple[int, int, int]) -> float:
            l1, l2 = _rel_lum(fg), _rel_lum(bg)
            hi, lo = max(l1, l2), min(l1, l2)
            return (hi + 0.05) / (lo + 0.05)

        def _decl(rule_body: str, prop: str) -> str:
            m = re.search(rf"(?:^|;)\s*{re.escape(prop)}\s*:\s*([^;}}]+)", rule_body)
            self.assertIsNotNone(m, f"Missing CSS property {prop!r} in {rule_body!r}")
            assert m is not None
            return m.group(1).strip()

        m_dark_root = re.search(r":root\{([^}]+)\}", self.html)
        m_light_root = re.search(r':root\[data-theme="light"\]\{([^}]+)\}', self.html)
        self.assertIsNotNone(m_dark_root)
        self.assertIsNotNone(m_light_root)
        assert m_dark_root is not None and m_light_root is not None

        light_kt_bg = _parse_rgb(_decl(m_light_root.group(1), "--kt-bg"))
        dark_kt_bg = _parse_rgb(_decl(m_dark_root.group(1), "--kt-bg"))
        dark_rose = _parse_rgb(_decl(m_dark_root.group(1), "--rose"))
        self.assertEqual(light_kt_bg, (0xB2, 0xC7, 0xD9))
        self.assertGreaterEqual(_contrast(dark_rose, dark_kt_bg), 4.5)

        m_unread_span = re.search(r':root\[data-theme="light"\]\s+\.kt-unread-divider\s+span\{([^}]+)\}', self.html)
        self.assertIsNotNone(m_unread_span, "Missing light-theme pill rule for .kt-unread-divider span")
        assert m_unread_span is not None
        unread_fg = _parse_rgb(_decl(m_unread_span.group(1), "color"))
        unread_bg = _parse_rgb(_decl(m_unread_span.group(1), "background"), under=light_kt_bg)
        self.assertGreaterEqual(_contrast(unread_fg, unread_bg), 4.5)
        self.assertGreaterEqual(_contrast(unread_fg, light_kt_bg), 4.5)

        m_opt_err = re.search(r':root\[data-theme="light"\]\s+\.kt-opt-err\{([^}]+)\}', self.html)
        self.assertIsNotNone(m_opt_err, "Missing light-theme rule for .kt-opt-err")
        assert m_opt_err is not None
        opt_err_fg = _parse_rgb(_decl(m_opt_err.group(1), "color"))
        opt_err_bg = _parse_rgb(_decl(m_opt_err.group(1), "background"), under=light_kt_bg)
        self.assertGreaterEqual(_contrast(opt_err_fg, opt_err_bg), 4.5)
        self.assertGreaterEqual(_contrast(opt_err_fg, light_kt_bg), 4.5)


class DashboardUxR1NodeLogicTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.html = DASHBOARD_PATH.read_text(encoding="utf-8")
        cls.helpers = _extract_pure_helpers(cls.html)

    def test_w1_command_palette_filtering_and_ranking(self) -> None:
        res = _run_node_json(
            self.helpers
            + r"""
const items = [
 { id: 'r1', title: 'AlphaBot', subtitle: 'direct chat', keywords: 'bot dm' },
 { id: 'r2', title: 'BetaOps', subtitle: 'ops channel', keywords: 'deploy' },
 { id: 't1', title: '#12 Fix login redirect', subtitle: 'Review · AlphaBot', keywords: 'auth' },
 { id: 'a1', title: 'Switch to Task Board', subtitle: 'Kanban', keywords: 'board 업무 현황판' },
];
const all = filterCommandPaletteItems(items, '');
const byPrefix = filterCommandPaletteItems(items, 'alpha');
const byFuzzy = filterCommandPaletteItems(items, 'flr');
const byKorean = filterCommandPaletteItems(items, '현황판');
const none = filterCommandPaletteItems(items, 'zzzznotfound');
console.log(JSON.stringify({
 allIds: all.map(x => x.id),
 byPrefixIds: byPrefix.map(x => x.id),
 byFuzzyIds: byFuzzy.map(x => x.id),
 byKoreanIds: byKorean.map(x => x.id),
 noneCount: none.length,
}));
"""
        )
        self.assertEqual(res["allIds"], ["r1", "r2", "t1", "a1"])
        self.assertEqual(res["byPrefixIds"][0], "r1")
        self.assertIn("t1", res["byPrefixIds"])
        self.assertIn("t1", res["byFuzzyIds"])
        self.assertEqual(res["byKoreanIds"], ["a1"])
        self.assertEqual(res["noneCount"], 0)

    def test_w2_triage_priority_sorting(self) -> None:
        res = _run_node_json(
            self.helpers
            + r"""
const entries = [
 { id: 'offline', pendingApprovals: 0, unansweredCount: 0, unreadCount: 0, activity: 'idle', isOnline: false, lastTs: 900 },
 { id: 'idle_online', pendingApprovals: 0, unansweredCount: 0, unreadCount: 0, activity: 'idle', isOnline: true, lastTs: 800 },
 { id: 'working', pendingApprovals: 0, unansweredCount: 0, unreadCount: 0, activity: 'working', isOnline: true, lastTs: 700 },
 { id: 'unread', pendingApprovals: 0, unansweredCount: 0, unreadCount: 2, activity: 'idle', isOnline: true, lastTs: 600 },
 { id: 'unanswered', pendingApprovals: 0, unansweredCount: 1, unreadCount: 0, activity: 'idle', isOnline: true, lastTs: 500 },
 { id: 'waiting', pendingApprovals: 0, unansweredCount: 0, unreadCount: 0, activity: 'waiting', isOnline: true, lastTs: 400 },
 { id: 'approval', pendingApprovals: 1, unansweredCount: 0, unreadCount: 0, activity: 'idle', isOnline: true, lastTs: 300 },
];
const sorted = sortRoomsByTriage(entries);
const needsFlags = Object.fromEntries(entries.map(e => [e.id, computeRoomTriageScore(e).needsYou]));
console.log(JSON.stringify({ order: sorted.map(e => e.id), needsFlags }));
"""
        )
        self.assertEqual(
            res["order"],
            ["approval", "waiting", "unanswered", "unread", "working", "idle_online", "offline"],
        )
        self.assertTrue(res["needsFlags"]["approval"])
        self.assertTrue(res["needsFlags"]["waiting"])
        self.assertTrue(res["needsFlags"]["unanswered"])
        self.assertTrue(res["needsFlags"]["unread"])
        self.assertFalse(res["needsFlags"]["working"])
        self.assertFalse(res["needsFlags"]["idle_online"])
        self.assertFalse(res["needsFlags"]["offline"])

    def test_w3_task_title_extraction_and_board_filters(self) -> None:
        res = _run_node_json(
            self.helpers
            + r"""
const title1 = extractTaskTitleFromMessage('\n```bash\n# **Deploy** `api-v2` now\nSecond line details', 80);
const longLine = '📌 ' + 'A'.repeat(120);
const title2 = extractTaskTitleFromMessage(longLine, 80);
const tasks = [
 { id: 1, title: 'Fix crash', status: 'queued', priority: 'high', assignees: ['bot-a'], description: '', latest_update: '' },
 { id: 2, title: 'Write docs', status: 'in_progress', priority: 'normal', assignees: [], description: '', latest_update: '' },
 { id: 3, title: 'Ship v1', status: 'done', priority: 'high', assignees: ['bot-b'], description: '', latest_update: '' },
 { id: 4, title: 'Urgent triage', status: 'review', priority: 'high', assignees: [], description: 'memory leak', latest_update: '' },
];
console.log(JSON.stringify({
 title1,
 title2Len: title2.length,
 title2EndsEllipsis: title2.endsWith('…'),
 highOnly: filterBoardTasks(tasks, { highOnly: true }).map(x => x.id),
 unassignedOnly: filterBoardTasks(tasks, { unassignedOnly: true }).map(x => x.id),
 hideDone: filterBoardTasks(tasks, { hideDone: true }).map(x => x.id),
 highUnassignedHideDone: filterBoardTasks(tasks, { highOnly: true, unassignedOnly: true, hideDone: true }).map(x => x.id),
 searchQuery: filterBoardTasks(tasks, { query: 'leak' }).map(x => x.id),
}));
"""
        )
        self.assertEqual(res["title1"], "Deploy api-v2 now")
        self.assertLessEqual(res["title2Len"], 80)
        self.assertTrue(res["title2EndsEllipsis"])
        self.assertEqual(res["highOnly"], [1, 3, 4])
        self.assertEqual(res["unassignedOnly"], [2, 4])
        self.assertEqual(res["hideDone"], [1, 2, 4])
        self.assertEqual(res["highUnassignedHideDone"], [4])
        self.assertEqual(res["searchQuery"], [4])

    def test_w4_draft_persistence_and_unread_divider_boundary(self) -> None:
        res = _run_node_json(
            self.helpers
            + r"""
const mem = new Map();
const fakeStorage = {
 getItem: k => mem.has(k) ? mem.get(k) : null,
 setItem: (k, v) => mem.set(k, String(v)),
};
const store = createDraftStore(fakeStorage, 'peers_bridge.drafts');
const c1 = store.set('direct:bot1', '안녕하세요 초안');
const c2 = store.set('direct:bot1', '안녕하세요 초안 수정');
const c3 = store.set('grp:abc', 'Group draft');
const ignoredHistory = store.set('history', 'should not persist');
const beforeRemove = { d1: store.get('direct:bot1'), d2: store.get('grp:abc'), keys: store.keys(), hasBot1: store.has('direct:bot1') };
store.remove('direct:bot1');
store.set('grp:abc', '   ');
const afterClear = { d1: store.get('direct:bot1'), d2: store.get('grp:abc'), keys: store.keys() };
// Corrupt storage resilience
mem.set('peers_bridge.drafts', '{invalid-json');
const corruptGet = store.get('direct:bot1');

// Unread divider first-unread ID calculation
const rawMsgs = [
 { id: 10, from_id: 'bot1', to_id: 'me', delivered: 1 },
 { id: 11, from_id: 'me', to_id: 'bot1', delivered: 0 },
 { id: 12, from_id: 'bot1', to_id: 'me', delivered: 0 },
 { id: 13, from_id: 'bot1', to_id: 'me', delivered: 0 },
];
const firstUnread = computeFirstUnreadMessageId(rawMsgs, 'me');
const allRead = computeFirstUnreadMessageId(rawMsgs.map(m => ({ ...m, delivered: 1 })), 'me');
console.log(JSON.stringify({ c1, c2, c3, ignoredHistory, beforeRemove, afterClear, corruptGet, firstUnread, allRead }));
"""
        )
        self.assertTrue(res["c1"])
        self.assertFalse(res["c2"])
        self.assertTrue(res["c3"])
        self.assertFalse(res["ignoredHistory"])
        self.assertEqual(res["beforeRemove"]["d1"], "안녕하세요 초안 수정")
        self.assertEqual(res["beforeRemove"]["d2"], "Group draft")
        self.assertEqual(res["beforeRemove"]["keys"], ["direct:bot1", "grp:abc"])
        self.assertEqual(res["afterClear"]["keys"], [])
        self.assertEqual(res["corruptGet"], "")
        self.assertEqual(res["firstUnread"], 12)
        self.assertIsNone(res["allRead"])

    def test_w5_optimistic_message_lifecycle_and_sig_transitions(self) -> None:
        res = _run_node_json(
            self.helpers
            + r"""
const store = Object.create(null);
optimisticAdd(store, { clientId: 'c1', roomId: 'direct:bot1', text: 'Hello', status: 'sending' });
optimisticAdd(store, { clientId: 'c2', roomId: 'direct:bot2', text: 'Other room', status: 'sending' });
const sigSending = optimisticSigForRoom(store, 'direct:bot1');
optimisticMarkFailed(store, 'direct:bot1', 'c1', 'HTTP 503');
const sigFailed = optimisticSigForRoom(store, 'direct:bot1');
const failedItem = optimisticListForRoom(store, 'direct:bot1')[0];
optimisticMarkSending(store, 'direct:bot1', 'c1');
const sigRetry = optimisticSigForRoom(store, 'direct:bot1');
const removed = optimisticRemove(store, 'direct:bot1', 'c1');
const sigDone = optimisticSigForRoom(store, 'direct:bot1');
const otherRoomCount = optimisticListForRoom(store, 'direct:bot2').length;
console.log(JSON.stringify({ sigSending, sigFailed, failedStatus: failedItem.status, failedError: failedItem.error, sigRetry, removed, sigDone, otherRoomCount }));
"""
        )
        self.assertNotEqual(res["sigSending"], res["sigFailed"])
        self.assertEqual(res["failedStatus"], "failed")
        self.assertEqual(res["failedError"], "HTTP 503")
        self.assertEqual(res["sigRetry"], res["sigSending"])
        self.assertTrue(res["removed"])
        self.assertEqual(res["sigDone"], "")
        self.assertEqual(res["otherRoomCount"], 1)

    def test_w4_deleted_room_draft_not_resurrected_on_switch(self) -> None:
        sync_start = self.html.index("function syncRoomDraftOnSwitch(")
        sync_end = self.html.index("function selectMessengerRoom(", sync_start)
        sync_fn_src = self.html[sync_start:sync_end]

        del_start = self.html.index("$('ktmDeleteRoomBtn').addEventListener('click',")
        del_end = self.html.index("\n});", del_start) + 4
        del_handler_src = self.html[del_start:del_end]

        res = _run_node_json(
            self.helpers
            + "\n"
            + sync_fn_src
            + r"""
const mem = new Map();
const fakeStorage = {
 getItem: k => mem.has(k) ? mem.get(k) : null,
 setItem: (k, v) => mem.set(k, String(v)),
};
const draftStore = createDraftStore(fakeStorage, 'peers_bridge.drafts');
const ktmInput = { value: 'unsent draft for deleted room' };
let deleteClickHandler = null;
const elems = {
 ktmInput,
 ktmDeleteRoomBtn: { addEventListener: (ev, fn) => { if (ev === 'click') deleteClickHandler = fn; } },
};
function $(id) { return elems[id] || null; }
function updateKtmTargetSummary() {}
function saveCustomRooms() {}
let apiCalls = [];
async function api(path, opts) { apiCalls.push({ path, method: opts && opts.method }); return {}; }
function status() {}
let customRooms = [{ id: 'grp:temp', name: 'Temp Room' }, { id: 'grp:keep', name: 'Keep Room' }];
let activeRoomId = 'grp:temp';
let ktmDraftRoomId = 'grp:temp';
function selectMessengerRoom(nextRoomId) {
 activeRoomId = nextRoomId;
 syncRoomDraftOnSwitch(activeRoomId);
}
draftStore.set('grp:temp', ktmInput.value);
draftStore.set('all', 'existing all-room draft');
"""
            + "\n"
            + del_handler_src
            + r"""
(async () => {
 await deleteClickHandler();
 const persistedAfterWithAllDraft = JSON.parse(mem.get('peers_bridge.drafts') || '{}');
 const inputAfterWithAllDraft = ktmInput.value;
 const activeAfterFirst = activeRoomId;
 const draftRoomAfterFirst = ktmDraftRoomId;

 // Also test deleting a room when 'all' has no draft
 draftStore.remove('all');
 activeRoomId = 'grp:keep';
 ktmDraftRoomId = 'grp:keep';
 ktmInput.value = 'another unsent draft';
 draftStore.set('grp:keep', ktmInput.value);
 await deleteClickHandler();
 const persistedAfterEmptyAll = JSON.parse(mem.get('peers_bridge.drafts') || '{}');
 console.log(JSON.stringify({
  persistedAfterWithAllDraft,
  inputAfterWithAllDraft,
  activeAfterFirst,
  draftRoomAfterFirst,
  persistedAfterEmptyAll,
  inputAfterEmptyAll: ktmInput.value,
  remainingRooms: customRooms.map(r => r.id),
  apiCalls,
 }));
})();
"""
        )
        self.assertNotIn("grp:temp", res["persistedAfterWithAllDraft"])
        self.assertEqual(res["persistedAfterWithAllDraft"].get("all"), "existing all-room draft")
        self.assertEqual(res["inputAfterWithAllDraft"], "existing all-room draft")
        self.assertEqual(res["activeAfterFirst"], "all")
        self.assertEqual(res["draftRoomAfterFirst"], "all")
        self.assertNotIn("grp:keep", res["persistedAfterEmptyAll"])
        self.assertEqual(res["persistedAfterEmptyAll"], {})
        self.assertEqual(res["inputAfterEmptyAll"], "")
        self.assertEqual(res["remainingRooms"], [])
        self.assertEqual(len(res["apiCalls"]), 2)


if __name__ == "__main__":
    unittest.main()
