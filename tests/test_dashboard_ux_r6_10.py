"""Rounds 6-10 Web Dashboard Capstone E2E, Pure-Helper & A11y Hardening Suite (#55-#99)."""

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


def _extract_r6_10_pure_helpers(html: str) -> str:
    start = html.index("// --- R6-10 UX Pure Helpers ---")
    end = html.index("// --- End R6-10 UX Pure Helpers ---", start)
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


class DashboardUxR6To10CapstoneStaticTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.html = DASHBOARD_PATH.read_text(encoding="utf-8")
        parser = _ButtonCollector()
        parser.feed(cls.html)
        cls.buttons_by_id = parser.buttons_by_id

    def test_security_scripts_markers_msg_sig_and_anchor_ordering(self) -> None:
        for forbidden in ("innerHTML", "outerHTML", "insertAdjacentHTML", "state.peers", "eval(", "new Function"):
            with self.subTest(forbidden=forbidden):
                self.assertNotIn(forbidden, self.html)

        for marker in (
            "// --- End R1 UX Pure Helpers ---",
            "// --- End R2 UX Pure Helpers ---",
            "// --- End R3 UX Pure Helpers ---",
            "// --- End R4 UX Pure Helpers ---",
            "// --- End R5 UX Pure Helpers ---",
            "// --- R6-10 UX Pure Helpers ---",
            "// --- End R6-10 UX Pure Helpers ---",
        ):
            self.assertIn(marker, self.html)

        sv = self.html.index('id="boardSavedViewsBar"')
        ba = self.html.index('id="boardAnalyticsStrip"')
        bf = self.html.index('id="boardFilters"')
        bg = self.html.index('id="boardGroupBy"')
        self.assertLess(sv, ba)
        self.assertLess(ba, bf)
        self.assertLess(bf, bg)

        sig_start = self.html.index("const msgSig = [")
        sig_end = self.html.index("].join('|');", sig_start)
        sig_block = self.html[sig_start:sig_end]
        for guarded in ("msgReactionsStore", "ktmReactionFilterOnly", "roomWindowLimits"):
            self.assertIn(f"typeof {guarded} !== 'undefined'", sig_block)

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

    def test_dom_structure_dialogs_metadata_breakpoints_and_deep_links(self) -> None:
        # #57, #58, #85 inside #messengerDialog; #95 #todayOverviewDialog sibling AFTER #messengerDialog
        m_start = self.html.index('<dialog id="messengerDialog"')
        m_end = self.html.index("</dialog>", m_start)
        m_block = self.html[m_start:m_end]
        for req_id in ("ktmTtsBar", "ktmTtsSpeedBtn", "ktmTtsStopBtn", "ktmReactionFilterBtn", "ktmOutboxBar", "ktmOutboxRetryBtn", "ktmOutboxDiscardBtn"):
            self.assertIn(f'id="{req_id}"', m_block)
        self.assertNotIn("<dialog", m_block[len('<dialog id="messengerDialog"'):])

        td_idx = self.html.index('<dialog id="todayOverviewDialog"')
        self.assertGreater(td_idx, m_end, "#todayOverviewDialog must be a top-level sibling AFTER #messengerDialog")
        self.assertNotRegex(self.html, r"todayOverviewDialog[^;]*\.show\(\)")
        fn_today = self.html[self.html.index("function openTodayOverviewDialog(") : self.html.index("function closeTodayOverviewDialog(")]
        self.assertIn("dlg.showModal()", fn_today)

        # #59 Print stylesheet + briefing export
        self.assertIn("@media print{", self.html)
        self.assertIn('id="exportBriefingBtn"', self.html)

        # #65-#69 Topology UX, Net Diagnostics, Onboarding, Prefs Backup
        for req_id in (
            "topoMinimap",
            "topoZoomPresets",
            "topoZoomFitBtn",
            "topoZoomOnlineBtn",
            "topoZoomResetBtn",
            "topoTooltip",
            "topoContextMenu",
            "topoCtxChatBtn",
            "topoCtxTasksBtn",
            "topoCtxInterruptBtn",
            "topoCtxMuteBtn",
            "netDiagStrip",
            "netDiagRtt",
            "netReconnectBtn",
            "onboardingChecklistCard",
            "onboardingDismissBtn",
            "prefsExportBtn",
            "prefsImportBtn",
        ):
            self.assertIn(f'id="{req_id}"', self.html)
        self.assertIn("peers_bridge.onboardingDismissed", self.html)

        # #75-#79 Zen, Multi-Filter, Sortable Table/CSV, Pretty-JSON, Quiet Hours
        self.assertIn(":root.zen-mode", self.html)
        self.assertIn("peers_bridge.zenMode", self.html)
        self.assertIn('id="zenModeBtn"', self.html)
        self.assertIn('id="zenExitBtn"', self.html)
        self.assertIn('id="boardMultiFilterBtn"', self.html)
        self.assertIn('id="boardMultiFilterPopover"', self.html)
        self.assertIn("kt-table-csv-btn", self.html)
        self.assertIn("kt-json-toggle", self.html)
        self.assertIn("document.createElement('details')", self.html)
        self.assertIn("peers_bridge.quietHours", self.html)
        self.assertIn('id="quietHoursBtn"', self.html)
        chime_fn = self.html[self.html.index("function playNotificationChime()") : self.html.index("function syncSoundBtnUi()")]
        self.assertIn("isWithinQuietHours(", chime_fn)

        # #85-#89 Outbox, Windowing, Tablet Breakpoint, Design Tokens, SR Live Region
        self.assertIn("peers_bridge.offlineOutbox", self.html)
        self.assertIn("window.addEventListener('online'", self.html)
        self.assertIn("ktmLoadOlderBtn", self.html)
        self.assertIn("@media (min-width: 768px) and (max-width: 1100px)", self.html)
        for token in ("--z-sticky:", "--z-drawer:", "--z-popover:", "--z-toast:", "font-variant-numeric:tabular-nums", "text-wrap:balance"):
            self.assertIn(token, self.html)
        self.assertIn('<div id="srLiveRegion" class="sr-only" aria-live="polite" aria-atomic="true"></div>', self.html)
        toast_fn = self.html[self.html.index("function showToast(") : self.html.index("// --- R1 UX Pure Helpers ---")]
        self.assertIn("announceSr(", toast_fn)

        # #96-#98 Cmd Palette v2, Deep-Link Polish, PWA Metadata
        self.assertIn("peers_bridge.cmdRecent", self.html)
        self.assertIn("document.createElement('mark')", self.html)
        nav_fn = self.html[self.html.index("function navigateToWorkspaceTarget(") : self.html.index("// #55 Linear")]
        for dlg_id in ("globalSearchDialog", "activityFeedDialog", "todayOverviewDialog", "cmdPaletteDialog"):
            self.assertIn(dlg_id, nav_fn)
        self.assertLess(nav_fn.index("todayOverviewDialog"), nav_fn.index("openMessengerRoom("))
        head_block = self.html[: self.html.index("</head>")]
        self.assertIn('<meta name="description"', head_block)
        self.assertIn('media="(prefers-color-scheme: dark)"', head_block)
        self.assertIn('media="(prefers-color-scheme: light)"', head_block)
        self.assertIn('property="og:title"', head_block)
        self.assertIn('property="og:description"', head_block)
        self.assertIn('href="data:image/svg+xml,', head_block)

    def test_aria_labels_compositor_transitions_and_wcag_aa_contrast(self) -> None:
        r6_10_button_ids = [
            "todayOverviewBtn",
            "exportBriefingBtn",
            "zenModeBtn",
            "zenExitBtn",
            "quietHoursBtn",
            "prefsExportBtn",
            "prefsImportBtn",
            "topoZoomFitBtn",
            "topoZoomOnlineBtn",
            "topoZoomResetBtn",
            "topoCtxChatBtn",
            "topoCtxTasksBtn",
            "topoCtxInterruptBtn",
            "topoCtxMuteBtn",
            "netReconnectBtn",
            "onboardingDismissBtn",
            "boardMultiFilterBtn",
            "boardMultiFilterClearBtn",
            "boardMultiFilterCloseBtn",
            "ktmReactionFilterBtn",
            "ktmTtsSpeedBtn",
            "ktmTtsStopBtn",
            "ktmOutboxRetryBtn",
            "ktmOutboxDiscardBtn",
            "todayOverviewExportBtn",
            "todayOverviewCloseBtn",
        ]
        for bid in r6_10_button_ids:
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
            (".kt-fold-toggle", "color", "background"),
            (':root[data-theme="light"] .kt-fold-toggle', "color", "background"),
            (".kt-read-chip", "color", "background"),
            (':root[data-theme="light"] .kt-read-chip', "color", "background"),
            (".ktm-tts-bar", "color", "background"),
            (':root[data-theme="light"] .ktm-tts-bar', "color", "background"),
            (".ktm-tts-btn", "color", "background"),
            (':root[data-theme="light"] .ktm-tts-btn', "color", "background"),
            (".ktm-tts-stop", "color", "background"),
            (':root[data-theme="light"] .ktm-tts-stop', "color", "background"),
            (".kt-react-chip", "color", "background"),
            (".kt-react-chip.is-active", "color", "background"),
            (':root[data-theme="light"] .kt-react-chip', "color", "background"),
            (':root[data-theme="light"] .kt-react-chip.is-active', "color", "background"),
            (".topo-zoom-btn", "color", "background"),
            (':root[data-theme="light"] .topo-zoom-btn', "color", "background"),
            (".topo-minimap", "color", "background"),
            (':root[data-theme="light"] .topo-minimap', "color", "background"),
            (".topo-tooltip", "color", "background"),
            (':root[data-theme="light"] .topo-tooltip', "color", "background"),
            (".topo-ctx-menu", "color", "background"),
            (':root[data-theme="light"] .topo-ctx-menu', "color", "background"),
            (".topo-ctx-item", "color", "background"),
            (':root[data-theme="light"] .topo-ctx-item', "color", "background"),
            (".net-diag-strip", "color", "background"),
            (':root[data-theme="light"] .net-diag-strip', "color", "background"),
            (".net-diag-rtt", "color", "background"),
            (':root[data-theme="light"] .net-diag-rtt', "color", "background"),
            (".net-diag-btn", "color", "background"),
            (':root[data-theme="light"] .net-diag-btn', "color", "background"),
            (".onboarding-card", "color", "background"),
            (':root[data-theme="light"] .onboarding-card', "color", "background"),
            (".ob-card-item", "color", "background"),
            (".ob-card-item.is-done", "color", "background"),
            (':root[data-theme="light"] .ob-card-item', "color", "background"),
            (':root[data-theme="light"] .ob-card-item.is-done', "color", "background"),
            (".zen-exit-pill", "color", "background"),
            (':root[data-theme="light"] .zen-exit-pill', "color", "background"),
            (".bmf-btn", "color", "background"),
            (':root[data-theme="light"] .bmf-btn', "color", "background"),
            (".bmf-popover", "color", "background"),
            (':root[data-theme="light"] .bmf-popover', "color", "background"),
            (".bmf-clear-btn", "color", "background"),
            (':root[data-theme="light"] .bmf-clear-btn', "color", "background"),
            (".kt-table-csv-btn", "color", "background"),
            (':root[data-theme="light"] .kt-table-csv-btn', "color", "background"),
            (".kt-json-toggle", "color", "background"),
            (':root[data-theme="light"] .kt-json-toggle', "color", "background"),
            (".kt-json-tree", "color", "background"),
            (':root[data-theme="light"] .kt-json-tree', "color", "background"),
            (".ktm-outbox-bar", "color", "background"),
            (':root[data-theme="light"] .ktm-outbox-bar', "color", "background"),
            (".ktm-load-older-btn", "color", "background"),
            (':root[data-theme="light"] .ktm-load-older-btn', "color", "background"),
            ("dialog.today-dialog", "color", "background"),
            (':root[data-theme="light"] dialog.today-dialog', "color", "background"),
            (".today-kpi-card", "color", "background"),
            (':root[data-theme="light"] .today-kpi-card', "color", "background"),
            (".today-jump-row", "color", "background"),
            (':root[data-theme="light"] .today-jump-row', "color", "background"),
            (".cmd-hl", "color", "background"),
            (':root[data-theme="light"] .cmd-hl', "color", "background"),
        ]
        for sel, fg_p, bg_p in contrast_pairs:
            with self.subTest(selector=sel):
                fg = _parse_hex(_extract_css_decl(self.html, sel, fg_p))
                bg = _parse_hex(_extract_css_decl(self.html, sel, bg_p))
                ratio = _contrast(fg, bg)
                self.assertGreaterEqual(ratio, 4.5, f"{sel} contrast {ratio:.2f}:1 < 4.5:1")


class DashboardUxR6To10PureHelperTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        html = DASHBOARD_PATH.read_text(encoding="utf-8")
        cls.helpers_js = _extract_r6_10_pure_helpers(html)

    def test_round6_shortcuts_folding_tts_reactions_and_briefing(self) -> None:
        res = _run_node_json(
            self.helpers_js
            + r"""
const mem = new Map();
const storage = { getItem: k => mem.has(k) ? mem.get(k) : null, setItem: (k, v) => mem.set(k, String(v)) };
const s1 = handleLinearShortcut('j', null, false);
const s2 = handleLinearShortcut('k', null, false);
const s3 = handleLinearShortcut('c', null, false);
const gStart = handleLinearShortcut('g', null, false);
const gBoard = handleLinearShortcut('b', gStart.nextChord, false);
const gMsg = handleLinearShortcut('m', gStart.nextChord, false);
const gTopo = handleLinearShortcut('t', gStart.nextChord, false);
const gHome = handleLinearShortcut('h', gStart.nextChord, false);
const suppressed = handleLinearShortcut('c', null, true);

const shortFold = formatMessageFoldMeta('Hello world');
const longFold = formatMessageFoldMeta('word '.repeat(350));

const rates = [1, 1.25, 1.5, 2].map(nextTtsRate);

const rx = createMsgReactionsStore(storage);
rx.toggle(101, '✅');
rx.toggle(101, '🔥');
const rAfterAdd = rx.get(101);
rx.toggle(101, '✅');
const rAfterToggle = rx.get(101);
const rxSig = rx.sig([101, 202]);

const md = buildExecutiveBriefingMarkdown({
 generatedAt: '2026-12-09T10:00:00Z',
 rooms: [{ id: 'direct:b1', name: 'Alpha', unreadCnt: 2 }],
 approvals: [{ id: 1, title: 'Ship prod', status: 'pending', requester_id: 'b1' }],
 tasks: [{ id: 7, title: 'Fix bug', status: 'review', priority: 'high' }],
 bots: [{ id: 'b1', online: true, role: 'bot' }],
});

console.log(JSON.stringify({
 actions: [s1.action, s2.action, s3.action, gBoard.action, gMsg.action, gTopo.action, gHome.action, suppressed.action],
 shortFold: shortFold.shouldFold,
 longFold: { shouldFold: longFold.shouldFold, mins: longFold.readingMinutes, lbl: longFold.readingLabel },
 rates,
 rAfterAdd,
 rAfterToggle,
 rxSig,
 mdHasHeader: md.includes('# peers-bridge Executive Briefing'),
 mdHasPriority: md.includes('Ship prod') && md.includes('Fix bug'),
}));
"""
        )
        self.assertEqual(
            res["actions"],
            ["nav_next", "nav_prev", "create_task", "nav_board", "nav_messenger", "nav_topology", "nav_today", None],
        )
        self.assertFalse(res["shortFold"])
        self.assertTrue(res["longFold"]["shouldFold"])
        self.assertGreaterEqual(res["longFold"]["mins"], 1)
        self.assertIn("min read", res["longFold"]["lbl"])
        self.assertEqual(res["rates"], [1.25, 1.5, 2, 1])
        self.assertEqual(res["rAfterAdd"], ["✅", "🔥"])
        self.assertEqual(res["rAfterToggle"], ["🔥"])
        self.assertEqual(res["rxSig"], "101:🔥")
        self.assertTrue(res["mdHasHeader"])
        self.assertTrue(res["mdHasPriority"])

    def test_round7_minimap_diagnostics_onboarding_and_prefs_backup(self) -> None:
        res = _run_node_json(
            self.helpers_js
            + r"""
const map = new Map([
 ['peers_bridge.theme', 'light'],
 ['peers_bridge.zenMode', '1'],
 ['peers_bridge.token', 'secret-should-not-export'],
 ['other_app.key', 'ignored'],
]);
const storage = {
 get length() { return map.size; },
 key: i => [...map.keys()][i] || null,
 getItem: k => map.has(k) ? map.get(k) : null,
 setItem: (k, v) => map.set(k, String(v)),
};
const pts = computeMinimapPoints([{ id: 'b1', x: 100, y: 100, online: true, selected: true }], { minX: 0, maxX: 200, minY: 0, maxY: 200 }, 140, 96);
const ob = computeOnlineBounds([{ id: 'b1', x: 300, y: 400 }, { id: 'b2', x: 900, y: 900 }], new Set(['b1']), null);
const diag = formatNetDiagSummary({ connected: true, label: 'LIVE STREAM', rttMs: 42.4, lastSyncAt: Date.parse('2026-12-09T10:15:30Z') });

const obStore = createOnboardingStore(storage);
obStore.complete('room');
obStore.complete('cmdk');
const obMid = obStore.getState();
obStore.dismiss();
const obEnd = obStore.getState();

const exported = exportUiPreferencesJson(storage);
const validImp = validateUiPreferencesImport(exported);
const badProto = validateUiPreferencesImport('{"prefs":{"__proto__":"x","peers_bridge.theme":"dark"}}');
const badPrefix = validateUiPreferencesImport('{"prefs":{"evil.key":"1"}}');

console.log(JSON.stringify({
 pt: pts[0],
 ob,
 diag,
 obMid,
 obDismissed: obEnd.dismissed,
 exportedHasToken: exported.includes('secret-should-not-export'),
 validImp,
 badProtoOk: badProto.ok,
 badPrefixOk: badPrefix.ok,
}));
"""
        )
        self.assertEqual(res["pt"]["x"], 70)
        self.assertEqual(res["pt"]["y"], 48)
        self.assertTrue(res["pt"]["selected"])
        self.assertEqual(res["ob"]["minX"], 190)
        self.assertEqual(res["diag"]["rttLabel"], "RTT 42 ms")
        self.assertEqual(res["obMid"]["done"], ["room", "cmdk"])
        self.assertTrue(res["obDismissed"])
        self.assertFalse(res["exportedHasToken"])
        self.assertTrue(res["validImp"]["ok"])
        self.assertEqual(res["validImp"]["entries"]["peers_bridge.theme"], "light")
        self.assertFalse(res["badProtoOk"])
        self.assertFalse(res["badPrefixOk"])

    def test_round8_zen_multifilter_csv_sort_json_and_quiet_hours(self) -> None:
        res = _run_node_json(
            self.helpers_js
            + r"""
const now = Date.parse('2026-12-09T12:00:00Z');
const tasks = [
 { id: 1, status: 'in_progress', priority: 'high', assignees: ['bot1'], updated_at: '2026-12-09T06:00:00Z', description: '- [ ] step 1' },
 { id: 2, status: 'in_progress', priority: 'high', assignees: ['bot1'], updated_at: '2026-12-01T06:00:00Z', description: 'plain' },
 { id: 3, status: 'queued', priority: 'normal', assignees: [], updated_at: '2026-12-09T10:00:00Z', description: '' },
];
const mf = applyBoardMultiFilter(tasks, { status: 'in_progress', priority: 'high', assignee: 'bot1', age: '24h', hasChecklist: 'yes' }, now);
const mfUn = applyBoardMultiFilter(tasks, { assignee: '__unassigned__', hasChecklist: 'no' }, now);
const mfCnt = countActiveMultiFilters({ status: 'in_progress', priority: 'all', assignee: 'bot1', age: '7d', hasChecklist: 'all' });

const csv = markdownTableToCsv(['Name', 'Note'], [['Alice, Bob', 'Say "Hi"\nNow'], ['Carl', 'Plain']]);
const sortedNum = sortMarkdownTableRows([['b', '20'], ['a', '3'], ['c', '100']], 1, 'desc').map(r => r[1]);

const jOk = tryParsePrettyJson('{"a":[1,2]}');
const jBad = tryParsePrettyJson('{bad json');

const dndCfg = { enabled: true, start: '22:00', end: '07:00' };
const dnd = {
 lateNight: isWithinQuietHours(new Date(2026, 11, 9, 23, 30), dndCfg),
 earlyMorning: isWithinQuietHours(new Date(2026, 11, 9, 3, 15), dndCfg),
 atEnd: isWithinQuietHours(new Date(2026, 11, 9, 7, 0), dndCfg),
 midday: isWithinQuietHours(new Date(2026, 11, 9, 13, 0), dndCfg),
 disabled: isWithinQuietHours(new Date(2026, 11, 9, 23, 30), { enabled: false, start: '22:00', end: '07:00' }),
};

console.log(JSON.stringify({
 zen: [normalizeZenModePref('1'), normalizeZenModePref('0'), normalizeZenModePref(true)],
 mfIds: mf.map(t => t.id),
 mfUnIds: mfUn.map(t => t.id),
 mfCnt,
 csv,
 sortedNum,
 jOk: jOk.ok,
 jBad: jBad.ok,
 maxDepth: JSON_TREE_MAX_DEPTH,
 dnd,
}));
"""
        )
        self.assertEqual(res["zen"], [True, False, True])
        self.assertEqual(res["mfIds"], [1])
        self.assertEqual(res["mfUnIds"], [3])
        self.assertEqual(res["mfCnt"], 3)
        self.assertEqual(res["csv"], 'Name,Note\r\n"Alice, Bob","Say ""Hi""\nNow"\r\nCarl,Plain')
        self.assertEqual(res["sortedNum"], ["100", "20", "3"])
        self.assertTrue(res["jOk"])
        self.assertFalse(res["jBad"])
        self.assertEqual(res["maxDepth"], 8)
        self.assertTrue(res["dnd"]["lateNight"])
        self.assertTrue(res["dnd"]["earlyMorning"])
        self.assertFalse(res["dnd"]["atEnd"])
        self.assertFalse(res["dnd"]["midday"])
        self.assertFalse(res["dnd"]["disabled"])

    def test_round9_and_round10_outbox_windowing_today_and_cmd_palette_v2(self) -> None:
        res = _run_node_json(
            self.helpers_js
            + r"""
const mem = new Map();
const storage = { getItem: k => mem.has(k) ? mem.get(k) : null, setItem: (k, v) => mem.set(k, String(v)) };

// #85 Outbox
const ob = createOfflineOutboxStore(storage);
ob.enqueue({ id: 'm1', roomId: 'all', text: 'Queued offline 1', sendTargets: ['b1'] });
ob.enqueue({ id: 'm2', roomId: 'direct:b1', text: 'Queued offline 2', sendTargets: ['b1'] });
const obLen1 = ob.list().length;
ob.remove('m1');
const obIds2 = ob.list().map(x => x.id);

// #86 Room windowing
const items = Array.from({ length: 260 }, (_, i) => ({ id: i + 1 }));
const w1 = sliceRoomWindow(items, 120);
const w2 = sliceRoomWindow(items, 240);
const w3 = sliceRoomWindow(items.slice(0, 10), 120);

// #95 Today brief
const brief = buildTodayExecutiveBrief({
 rooms: [
  { id: 'history', unreadCnt: 99 },
  { id: 'direct:b1', name: 'Alpha', unreadCnt: 3, pendingApprovals: 1 },
  { id: 'direct:b2', name: 'Beta', unreadCnt: 0 },
 ],
 approvals: [{ id: 1, title: 'Approve deploy', status: 'pending', requester_id: 'b1' }, { id: 2, status: 'approved' }],
 tasks: [{ id: 10, title: 'Urgent fix', status: 'in_progress', priority: 'high' }, { id: 11, status: 'done', priority: 'high' }],
 bots: [{ id: 'b1', online: true, role: 'bot' }, { id: 'b2', online: false, role: 'bot' }, { id: 'me', online: true, role: 'human' }],
});

// #96 Command Palette v2
const rec = createRecentCommandsStore(storage);
for (let i = 1; i <= 7; i++) rec.record({ id: 'cmd:' + i, title: 'Cmd ' + i });
const recIds = rec.list().map(x => x.id);
const qTask = parseQuickCommandInput('> task: Ship v0.8 release');
const qDm = parseQuickCommandInput('> dm @alpha: please run tests');
const qNone = parseQuickCommandInput('normal search');
const hl = splitHighlightSegments('Open Task Board', 'task');

console.log(JSON.stringify({
 obLen1,
 obIds2,
 w1: { len: w1.visible.length, first: w1.visible[0].id, hidden: w1.hiddenCount, hasOlder: w1.hasOlder },
 w2: { len: w2.visible.length, hidden: w2.hiddenCount },
 w3: { len: w3.visible.length, hasOlder: w3.hasOlder },
 kpis: brief.kpis,
 jumpKinds: brief.jumpItems.map(j => j.kind),
 recIds,
 qTask,
 qDm,
 qNone,
 hl,
}));
"""
        )
        self.assertEqual(res["obLen1"], 2)
        self.assertEqual(res["obIds2"], ["m2"])
        self.assertEqual(res["w1"], {"len": 120, "first": 141, "hidden": 140, "hasOlder": True})
        self.assertEqual(res["w2"], {"len": 240, "hidden": 20})
        self.assertEqual(res["w3"], {"len": 10, "hasOlder": False})
        self.assertEqual(res["kpis"], {"needsYouRooms": 1, "pendingApprovals": 1, "highTasks": 1, "onlineBots": 1})
        self.assertEqual(res["jumpKinds"], ["approval", "task", "room"])
        self.assertEqual(res["recIds"], ["cmd:7", "cmd:6", "cmd:5", "cmd:4", "cmd:3"])
        self.assertEqual(res["qTask"], {"type": "task", "title": "Ship v0.8 release"})
        self.assertEqual(res["qDm"], {"type": "dm", "botQuery": "alpha", "message": "please run tests"})
        self.assertIsNone(res["qNone"])
        self.assertEqual(
            res["hl"],
            [{"text": "Open ", "match": False}, {"text": "Task", "match": True}, {"text": " Board", "match": False}],
        )


if __name__ == "__main__":
    unittest.main()
