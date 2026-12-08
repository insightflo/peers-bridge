"""Round-3 Web Dashboard Global Search, Board Analytics/Export, Reply Thread Drawer & A11y tests (Issues #25-#29 / W1-W5)."""

from __future__ import annotations

import csv
import io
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


def _extract_r3_pure_helpers(html: str) -> str:
    start = html.index("// --- R3 UX Pure Helpers ---")
    end = html.index("// --- End R3 UX Pure Helpers ---", start)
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


def _extract_css_decl(html: str, selector: str, prop: str) -> str:
    m = re.search(rf"{re.escape(selector)}\{{([^}}]+)\}}", html)
    if m is None:
        raise AssertionError(f"Missing CSS rule for selector: {selector!r}")
    rule_body = m.group(1)
    pm = re.search(rf"(?:^|;)\s*{re.escape(prop)}\s*:\s*([^;}}]+)", rule_body)
    if pm is None:
        raise AssertionError(f"Missing CSS property {prop!r} in {selector!r} ({rule_body!r})")
    return pm.group(1).strip()


def _resolve_var(val: str, vars_map: dict[str, str]) -> str:
    m = re.fullmatch(r"var\((--[a-z0-9-]+)\)", val.strip(), re.IGNORECASE)
    if m:
        return vars_map[m.group(1)]
    return val.strip()


def _parse_root_vars(rule_body: str) -> dict[str, str]:
    out: dict[str, str] = {}
    for m in re.finditer(r"(--[a-z0-9-]+)\s*:\s*([^;]+)", rule_body, re.IGNORECASE):
        out[m.group(1)] = m.group(2).strip()
    return out


class DashboardUxR3StaticA11yContrastTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.html = DASHBOARD_PATH.read_text(encoding="utf-8")
        parser = _ButtonCollector()
        parser.feed(cls.html)
        cls.buttons_by_id = parser.buttons_by_id

    def test_security_zero_forbidden_apis_and_valid_scripts(self) -> None:
        for forbidden in ("innerHTML", "outerHTML", "insertAdjacentHTML", "state.peers", "eval(", "new Function"):
            with self.subTest(forbidden=forbidden):
                self.assertNotIn(forbidden, self.html)
        node = shutil.which("node")
        if node is None:
            self.skipTest("node is required for inline JS syntax checks")
        scripts = _extract_scripts(self.html)
        self.assertEqual(len(scripts), 2, "Expected exactly 2 inline scripts in dashboard.html")
        for idx, script in enumerate(scripts):
            with self.subTest(script=idx):
                with tempfile.NamedTemporaryFile("w", suffix=".js", encoding="utf-8", delete=True) as fh:
                    fh.write(script)
                    fh.flush()
                    proc = subprocess.run([node, "--check", fh.name], capture_output=True, text=True)
                    self.assertEqual(proc.returncode, 0, f"script[{idx}] failed node --check: {proc.stderr}")

    def test_w1_global_search_dialog_showmodal_shortcut_and_safe_mark(self) -> None:
        self.assertIn('<dialog id="globalSearchDialog" class="global-search-dialog"', self.html)
        for req_id in (
            "globalSearchBtn",
            "globalSearchInput",
            "globalSearchClose",
            "globalSearchFilters",
            "globalSearchList",
            "globalSearchHint",
            "globalSearchTotal",
        ):
            self.assertIn(f'id="{req_id}"', self.html)
        for filt in ("all", "rooms", "messages", "tasks", "bots"):
            self.assertIn(f'data-gs-filter="{filt}"', self.html)
            self.assertIn(f'data-gs-count="{filt}"', self.html)
        self.assertIn("대화방·메시지·업무·봇 검색…", self.html)
        self.assertIn("Search rooms, messages, tasks, and bots…", self.html)

        # Must open via showModal(), never .show()
        self.assertNotRegex(self.html, r"globalSearchDialog[^;]*\.show\(\)")
        fn_start = self.html.index("function openGlobalSearch()")
        fn_end = self.html.index("function closeGlobalSearch(", fn_start)
        self.assertIn("dlg.showModal()", self.html[fn_start:fn_end])

        # Safe DOM <mark> node highlighting (createElement('mark') + createTextNode)
        hl_start = self.html.index("function appendHighlightedText(")
        hl_end = self.html.index("function resolveSearchMessageRoomId(", hl_start)
        hl_block = self.html[hl_start:hl_end]
        self.assertIn("document.createElement('mark')", hl_block)
        self.assertIn("document.createTextNode(seg.text)", hl_block)

        # Cmd+Shift+F / Ctrl+Shift+F binding BEFORE in-room Cmd+F
        kd_start = self.html.index("document.addEventListener('keydown',event => {")
        kd_block = self.html[kd_start : kd_start + 1500]
        gs_idx = kd_block.index("event.shiftKey && !event.altKey && keyLower === 'f'")
        inroom_idx = kd_block.index("!event.shiftKey && !event.altKey && keyLower === 'f'")
        self.assertLess(gs_idx, inroom_idx)

        # Closes globalSearchDialog FIRST via closeGlobalSearch() before jumping to target
        jmp_start = self.html.index("function jumpToGlobalSearchHit(")
        jmp_end = self.html.index("function renderGlobalSearch()", jmp_start)
        jmp_block = self.html[jmp_start:jmp_end]
        close_idx = jmp_block.index("closeGlobalSearch(")
        room_branch_idx = jmp_block.index("hit.type === 'room'")
        open_room_idx = jmp_block.index("openMessengerRoom(hit.roomId)")
        open_insp_idx = jmp_block.index("openTaskInspector(")
        self.assertLess(close_idx, room_branch_idx)
        self.assertLess(room_branch_idx, open_room_idx)
        self.assertLess(close_idx, open_insp_idx)
        close_fn_start = self.html.index("function closeGlobalSearch(")
        close_fn_end = self.html.index("if ($('globalSearchBtn'))", close_fn_start)
        self.assertIn("dlg.close()", self.html[close_fn_start:close_fn_end])

    def test_w2_board_analytics_strip_placement_persistence_and_workload(self) -> None:
        for req_id in (
            "boardAnalyticsStrip",
            "boardAnalyticsToggle",
            "boardAnalyticsHeaderMeta",
            "boardAnalyticsBody",
            "boardAnalyticsKpis",
            "boardAnalyticsBar",
            "boardAnalyticsWorkload",
        ):
            self.assertIn(f'id="{req_id}"', self.html)
        self.assertIn("peers_bridge.boardAnalyticsOpen", self.html)

        # Placement: #boardSavedViewsBar -> #boardAnalyticsStrip -> #boardFilters
        sv_idx = self.html.index('id="boardSavedViewsBar"')
        ba_idx = self.html.index('id="boardAnalyticsStrip"')
        bf_idx = self.html.index('id="boardFilters"')
        self.assertLess(sv_idx, ba_idx)
        self.assertLess(ba_idx, bf_idx)

        # Stacked status bar accessible summary & workload click toggles assignee filter
        self.assertIn('id="boardAnalyticsBar" class="ba-stacked-bar" role="img"', self.html)
        self.assertIn("boardAssigneeFilter = isSelected ? '' : w.peerId;", self.html)

    def test_w3_board_export_menu_and_exporters(self) -> None:
        for req_id in (
            "boardExportWrap",
            "boardExportBtn",
            "boardExportMenu",
            "boardExportCopyMd",
            "boardExportDlMd",
            "boardExportDlCsv",
            "boardExportDlJson",
        ):
            self.assertIn(f'id="{req_id}"', self.html)
        self.assertIn("formatTasksAsMarkdown(", self.html)
        self.assertIn("formatTasksAsCsv(", self.html)
        self.assertIn("formatTasksAsJson(", self.html)
        self.assertIn("text/csv;charset=utf-8", self.html)

    def test_w4_reply_thread_drawer_top_layer_escape_and_msgsig_guards(self) -> None:
        # Top-layer safety: #ktmThreadDrawer MUST live inside <dialog id="messengerDialog">
        m_start = self.html.index('<dialog id="messengerDialog"')
        m_end = self.html.index("</dialog>", m_start)
        m_block = self.html[m_start:m_end]
        self.assertIn('<aside id="ktmThreadDrawer" class="ktm-thread-drawer"', m_block)
        for req_id in (
            "ktmThreadDrawer",
            "ktmThreadTitle",
            "ktmThreadCount",
            "ktmThreadClose",
            "ktmThreadRoot",
            "ktmThreadList",
            "ktmThreadForm",
            "ktmThreadInput",
            "ktmThreadSend",
        ):
            self.assertIn(f'id="{req_id}"', m_block)

        # Bubble pill + inline reply POST with reply_to_id
        self.assertIn("kt-thread-pill", self.html)
        self.assertIn("reply_to_id: activeThreadRootId", self.html)

        # Escape closes drawer without closing #messengerDialog (both keydown & dialog cancel)
        self.assertIn("$('messengerDialog').addEventListener('cancel'", self.html)
        self.assertIn("if ($('ktmThreadDrawer') && !$('ktmThreadDrawer').hidden && $('messengerDialog') && $('messengerDialog').open)", self.html)

        # Closes on room switch and dialog close
        sel_start = self.html.index("function selectMessengerRoom(")
        sel_end = self.html.index("function resetSidebarFilters()", sel_start)
        self.assertIn("closeThreadDrawer(false)", self.html[sel_start:sel_end])

        # msgSig guards for standalone Node harness safety
        sig_start = self.html.index("const msgSig = [")
        sig_end = self.html.index("].join('|');", sig_start)
        sig_block = self.html[sig_start:sig_end]
        self.assertIn("typeof threadIndex !== 'undefined'", sig_block)
        self.assertIn("typeof chatFontScale !== 'undefined'", sig_block)

    def test_w5_reduced_motion_toggle_css_and_focus_visible_hardening(self) -> None:
        self.assertIn('id="reducedMotionBtn"', self.html)
        self.assertIn("peers_bridge.reducedMotion", self.html)
        # Early head bootstrap applies reduced-motion before paint
        scripts = _extract_scripts(self.html)
        self.assertIn("peers_bridge.reducedMotion", scripts[0])
        self.assertIn("classList.add('reduced-motion')", scripts[0])
        self.assertIn("document.documentElement.classList.toggle('reduced-motion', reducedMotionEnabled)", self.html)
        self.assertIn(
            ":root.reduced-motion *,:root.reduced-motion *::before,:root.reduced-motion *::after{animation-duration:0.01ms!important;transition-duration:0.01ms!important;scroll-behavior:auto!important}",
            self.html,
        )
        self.assertIn(
            ":focus-visible,dialog :focus-visible,aside :focus-visible{outline:2px solid var(--accent);outline-offset:2px}",
            self.html,
        )

    def test_aria_label_audit_on_all_r3_buttons_and_compositor_motion_180ms(self) -> None:
        required_button_ids = [
            "globalSearchBtn",
            "globalSearchClose",
            "boardExportBtn",
            "boardAnalyticsToggle",
            "ktmThreadClose",
            "reducedMotionBtn",
        ]
        for btn_id in required_button_ids:
            with self.subTest(button_id=btn_id):
                self.assertIn(btn_id, self.buttons_by_id, f"Missing button #{btn_id}")
                self.assertTrue(
                    self.buttons_by_id[btn_id].get("aria-label", "").strip(),
                    f"Button #{btn_id} is missing aria-label",
                )
        # Dynamic buttons set aria-label
        self.assertIn("threadPill.setAttribute('aria-label', threadLbl)", self.html)
        self.assertIn("btn.setAttribute('aria-label', t(", self.html)

        # R3 CSS compositor-only motion & <= 180ms
        r3_css_start = self.html.index("/* --- R3 UX Polish:")
        r3_css_end = self.html.index("</style>", r3_css_start)
        r3_css = self.html[r3_css_start:r3_css_end]
        for tr_match in re.finditer(r"transition\s*:\s*([^;}]+)", r3_css):
            tr_val = tr_match.group(1)
            self.assertNotRegex(
                tr_val,
                r"\b(width|height|left|right|top|bottom|margin|padding)\b",
                f"Layout-property transition disallowed in R3 CSS: {tr_val!r}",
            )
            for ms_match in re.finditer(r"(\d+)ms", tr_val):
                self.assertLessEqual(int(ms_match.group(1)), 180, f"R3 transition exceeds 180ms: {tr_val!r}")

    def test_wcag_aa_contrast_mathematical_audit_all_r3_pairs_both_themes(self) -> None:
        m_dark = re.search(r":root\{([^}]+)\}", self.html)
        m_light = re.search(r':root\[data-theme="light"\]\{([^}]+)\}', self.html)
        self.assertIsNotNone(m_dark)
        self.assertIsNotNone(m_light)
        assert m_dark is not None and m_light is not None
        dark_vars = _parse_root_vars(m_dark.group(1))
        light_vars = _parse_root_vars(m_light.group(1))

        # Verify --accent focus outline contrast on dialog surfaces in both themes
        self.assertGreaterEqual(_contrast(_parse_rgb(dark_vars["--accent"]), _parse_rgb(dark_vars["--dialog-bg"])), 4.5)
        self.assertGreaterEqual(_contrast(_parse_rgb(light_vars["--accent"]), _parse_rgb(light_vars["--dialog-bg"])), 4.5)

        checks = [
            # Dark theme R3 surfaces
            ("dark gs-mark", ".gs-mark", "color", "background", dark_vars, None),
            ("dark gs-pill", ".gs-pill", "color", "background", dark_vars, None),
            ("dark gs-pill active", '.gs-pill[aria-pressed="true"]', "color", "background", dark_vars, None),
            ("dark gs-pill-cnt", ".gs-pill-cnt", "color", "background", dark_vars, None),
            ("dark gs-pill-cnt active", '.gs-pill[aria-pressed="true"] .gs-pill-cnt', "color", "background", dark_vars, None),
            ("dark gs-hit-type", ".gs-hit-type", "color", "background", dark_vars, None),
            ("dark ba-kpi", ".ba-kpi", "color", "background", dark_vars, None),
            ("dark ba-kpi-lbl", ".ba-kpi-lbl", "color", None, dark_vars, "#131c2b"),
            ("dark ba-kpi done", ".ba-kpi.is-done", "color", "background", dark_vars, None),
            ("dark ba-kpi active", ".ba-kpi.is-active", "color", "background", dark_vars, None),
            ("dark ba-kpi review", ".ba-kpi.is-review", "color", "background", dark_vars, None),
            ("dark ba-kpi high", ".ba-kpi.is-high", "color", "background", dark_vars, None),
            ("dark ba-wl-btn", ".ba-wl-btn", "color", "background", dark_vars, None),
            ("dark ba-wl-btn active", '.ba-wl-btn[aria-pressed="true"]', "color", "background", dark_vars, None),
            ("dark board-export-menu", ".board-export-menu", "color", "background", dark_vars, None),
            ("dark kt-thread-pill", ".kt-thread-pill", "color", "background", dark_vars, None),
            ("dark kt-thread-pill hover", ".kt-thread-pill:hover", "color", "background", dark_vars, None),
            ("dark ktm-thread-drawer", ".ktm-thread-drawer", "color", "background", dark_vars, None),
            ("dark ktm-thread-cnt", ".ktm-thread-cnt", "color", "background", dark_vars, None),
            ("dark ktm-thread-root", ".ktm-thread-root", "color", "background", dark_vars, None),
            ("dark ktm-thread-meta", ".ktm-thread-meta", "color", None, dark_vars, "#0e1725"),
            ("dark reduced-motion active", '.reduced-motion-btn[aria-pressed="true"]', "color", "background", dark_vars, None),
            # Light theme R3 surfaces
            ("light gs-mark", ':root[data-theme="light"] .gs-mark', "color", "background", light_vars, None),
            ("light gs-pill", ':root[data-theme="light"] .gs-pill', "color", "background", light_vars, None),
            ("light gs-pill active", ':root[data-theme="light"] .gs-pill[aria-pressed="true"]', "color", "background", light_vars, None),
            ("light gs-pill-cnt", ':root[data-theme="light"] .gs-pill-cnt', "color", "background", light_vars, None),
            ("light gs-pill-cnt active", ':root[data-theme="light"] .gs-pill[aria-pressed="true"] .gs-pill-cnt', "color", "background", light_vars, None),
            ("light gs-hit-type", ':root[data-theme="light"] .gs-hit-type', "color", "background", light_vars, None),
            ("light ba-kpi", ':root[data-theme="light"] .ba-kpi', "color", "background", light_vars, None),
            ("light ba-kpi-lbl", ':root[data-theme="light"] .ba-kpi-lbl', "color", None, light_vars, "#ffffff"),
            ("light ba-kpi done", ':root[data-theme="light"] .ba-kpi.is-done', "color", "background", light_vars, None),
            ("light ba-kpi active", ':root[data-theme="light"] .ba-kpi.is-active', "color", "background", light_vars, None),
            ("light ba-kpi review", ':root[data-theme="light"] .ba-kpi.is-review', "color", "background", light_vars, None),
            ("light ba-kpi high", ':root[data-theme="light"] .ba-kpi.is-high', "color", "background", light_vars, None),
            ("light ba-wl-btn", ':root[data-theme="light"] .ba-wl-btn', "color", "background", light_vars, None),
            ("light ba-wl-btn active", ':root[data-theme="light"] .ba-wl-btn[aria-pressed="true"]', "color", "background", light_vars, None),
            ("light board-export-menu", ':root[data-theme="light"] .board-export-menu', "color", "background", light_vars, None),
            ("light kt-thread-pill", ':root[data-theme="light"] .kt-thread-pill', "color", "background", light_vars, None),
            ("light kt-thread-pill hover", ':root[data-theme="light"] .kt-thread-pill:hover', "color", "background", light_vars, None),
            ("light ktm-thread-drawer", ':root[data-theme="light"] .ktm-thread-drawer', "color", "background", light_vars, None),
            ("light ktm-thread-cnt", ':root[data-theme="light"] .ktm-thread-cnt', "color", "background", light_vars, None),
            ("light ktm-thread-root", ':root[data-theme="light"] .ktm-thread-root', "color", "background", light_vars, None),
            ("light ktm-thread-meta", ':root[data-theme="light"] .ktm-thread-meta', "color", None, light_vars, "#ffffff"),
            ("light reduced-motion active", ':root[data-theme="light"] .reduced-motion-btn[aria-pressed="true"]', "color", "background", light_vars, None),
            ("light badge", ':root[data-theme="light"] .badge', "color", "background", light_vars, None),
        ]
        for label, sel, fg_prop, bg_prop, vmap, fallback_bg in checks:
            with self.subTest(contrast=label):
                fg_raw = _resolve_var(_extract_css_decl(self.html, sel, fg_prop), vmap)
                bg_raw = _resolve_var(_extract_css_decl(self.html, sel, bg_prop), vmap) if bg_prop else fallback_bg
                assert bg_raw is not None
                ratio = _contrast(_parse_rgb(fg_raw), _parse_rgb(bg_raw))
                self.assertGreaterEqual(ratio, 4.5, f"{label} contrast {ratio:.2f}:1 < 4.5:1 ({fg_raw} on {bg_raw})")


class DashboardUxR3NodeLogicTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.html = DASHBOARD_PATH.read_text(encoding="utf-8")
        cls.helpers = _extract_r3_pure_helpers(cls.html)

    def test_w1_global_search_dedup_filtering_ranking_and_highlight_segments(self) -> None:
        res = _run_node_json(
            self.helpers
            + r"""
const recent = [
 { id: 10, from_id: 'bot1', text: 'Deploy pipeline ready', room_id: 'grp:ops', sent_at: '2026-12-09T02:00:00Z' },
 { id: 11, from_id: 'bot2', text: 'Check auth token', room_id: 'direct:bot2', sent_at: '2026-12-09T03:00:00Z' },
];
const cacheMap = new Map([
 ['grp:ops', [
  { id: 10, from_id: 'bot1', text: 'Deploy pipeline ready', sent_at: '2026-12-09T02:00:00Z' },
  { id: 9, from_id: 'bot1', text: 'Earlier deploy note', sent_at: '2026-12-09T01:00:00Z' },
 ]],
 ['history', [
  { id: 11, from_id: 'bot2', text: 'Check auth token', sent_at: '2026-12-09T03:00:00Z' },
 ]],
]);
const merged = collectSearchableMessages(recent, cacheMap);
const tasks = [
 { id: 5, title: 'Deploy v0.8 release', status: 'in_progress', priority: 'high', assignees: ['bot1'], description: 'Run deploy script' },
 { id: 6, title: 'Write docs', status: 'queued', priority: 'normal', assignees: ['bot2'], description: '' },
];
const peersList = [
 { id: 'bot1', alias: 'DeployBot', role: 'bot', summary: 'Handles deployments', online: true },
 { id: 'bot2', alias: 'DocsBot', role: 'bot', summary: 'Documentation helper', online: false },
];
const allDeploy = buildGlobalSearchResults({
 query: 'deploy',
 filter: 'all',
 messages: merged,
 tasks,
 peers: peersList,
 resolveName: id => ({ bot1: 'DeployBot', bot2: 'DocsBot' }[id] || id),
 resolveRoomName: rid => rid,
});
const onlyTasks = buildGlobalSearchResults({
 query: 'deploy',
 filter: 'tasks',
 messages: merged,
 tasks,
 peers: peersList,
 resolveName: id => ({ bot1: 'DeployBot', bot2: 'DocsBot' }[id] || id),
 resolveRoomName: rid => rid,
});
const segs = splitHighlightSegments('Deploy (v2) deploy+now', 'deploy (v2)');
const snip = buildHighlightSnippet('A'.repeat(90) + ' needleWord ' + 'B'.repeat(90), 'needleWord', 60);
console.log(JSON.stringify({
 mergedIds: merged.map(m => m.id),
 mergedRooms: Object.fromEntries(merged.map(m => [m.id, m.room_id])),
 allCounts: allDeploy.counts,
 allTypes: allDeploy.items.map(x => x.type),
 onlyTaskCounts: onlyTasks.counts,
 onlyTaskIds: onlyTasks.items.map(x => x.taskId),
 segs,
 snipContainsNeedle: snip.includes('needleWord'),
 snipHasEllipsis: snip.startsWith('…') && snip.endsWith('…'),
}));
"""
        )
        # Deduped by id (11, 10, 9 in descending time order)
        self.assertEqual(res["mergedIds"], [11, 10, 9])
        self.assertEqual(res["mergedRooms"]["9"], "grp:ops")
        self.assertEqual(res["mergedRooms"]["10"], "grp:ops")
        self.assertEqual(res["allCounts"], {"all": 4, "rooms": 0, "messages": 2, "tasks": 1, "bots": 1})
        self.assertEqual(res["onlyTaskCounts"], {"all": 4, "rooms": 0, "messages": 2, "tasks": 1, "bots": 1})
        self.assertEqual(res["onlyTaskIds"], [5])
        matched_segs = [s["text"].lower() for s in res["segs"] if s["match"]]
        self.assertEqual(matched_segs, ["deploy", "(v2)", "deploy"])
        self.assertTrue(res["snipContainsNeedle"])
        self.assertTrue(res["snipHasEllipsis"])

    def test_w1_global_search_rooms_empty_messages_and_close_before_open(self) -> None:
        jmp_start = self.html.index("function jumpToGlobalSearchHit(")
        jmp_end = self.html.index("function renderGlobalSearch()", jmp_start)
        jmp_src = self.html[jmp_start:jmp_end]
        res = _run_node_json(
            self.helpers
            + "\n"
            + jmp_src
            + r"""
const rooms = [
 { id: 'grp:design-empty', name: 'Design War Room', members: ['bot1', 'bot2'], kind: 'group' },
 { id: 'direct:bot3', name: 'QuietBot', members: ['bot3'], kind: 'direct' },
 { id: 'task:42', name: '#42 Zero-Msg Launch', members: ['bot2'], kind: 'task' },
 { id: 'grp:design-empty', name: 'Duplicate Should Dedup', members: ['bot1'], kind: 'group' },
];
const names = id => ({ bot1: 'Nova', bot2: 'Atlas', bot3: 'QuietBot' }[id] || id);
const byNameRoomsOnly = buildGlobalSearchResults({
 query: 'design',
 filter: 'rooms',
 rooms,
 messages: [],
 tasks: [],
 peers: [],
 resolveName: names,
});
const byAliasAll = buildGlobalSearchResults({
 query: 'atlas',
 filter: 'all',
 rooms,
 messages: [],
 tasks: [],
 peers: [],
 resolveName: names,
});
const byRoomId = buildGlobalSearchResults({
 query: 'direct:bot3',
 filter: 'rooms',
 rooms,
 messages: [],
 tasks: [],
 peers: [],
 resolveName: names,
});
const callOrder = [];
function closeGlobalSearch(restoreFocus) { callOrder.push('closeGlobalSearch:' + String(restoreFocus)); }
function openMessengerRoom(rid) { callOrder.push('openMessengerRoom:' + String(rid)); }
function closeMessengerIfOpenForNav() {}
function focusBoardTask() {}
function openTaskInspector() {}
function jumpToMessageBubble() {}
function peers() { return []; }
function isHuman() { return false; }
function isHost() { return false; }
function hostChildren() { return []; }
jumpToGlobalSearchHit(byNameRoomsOnly.items[0]);
console.log(JSON.stringify({
 byNameRoomsOnly,
 byAliasAll,
 byRoomId,
 callOrder,
}));
"""
        )
        # Empty-message room search via name (rooms filter)
        self.assertEqual(res["byNameRoomsOnly"]["counts"], {"all": 1, "rooms": 1, "messages": 0, "tasks": 0, "bots": 0})
        hit = res["byNameRoomsOnly"]["items"][0]
        self.assertEqual(hit["type"], "room")
        self.assertEqual(hit["roomId"], "grp:design-empty")
        self.assertEqual(hit["title"], "Design War Room")
        self.assertIn("Nova", hit["subtitle"])
        self.assertIn("Atlas", hit["subtitle"])

        # Empty-message room search via member alias (all filter)
        self.assertEqual(res["byAliasAll"]["counts"]["rooms"], 2)
        self.assertEqual(res["byAliasAll"]["counts"]["all"], 2)
        self.assertEqual({x["roomId"] for x in res["byAliasAll"]["items"]}, {"grp:design-empty", "task:42"})
        self.assertTrue(all(x["type"] == "room" for x in res["byAliasAll"]["items"]))

        # Empty-message direct room search via room id
        self.assertEqual(res["byRoomId"]["counts"]["rooms"], 1)
        self.assertEqual(res["byRoomId"]["items"][0]["roomId"], "direct:bot3")
        self.assertEqual(res["byRoomId"]["items"][0]["type"], "room")

        # Clicking / pressing Enter calls closeGlobalSearch() strictly BEFORE openMessengerRoom(roomId)
        self.assertEqual(res["callOrder"], ["closeGlobalSearch:false", "openMessengerRoom:grp:design-empty"])

    def test_w2_board_analytics_math_workload_and_open_default(self) -> None:
        res = _run_node_json(
            self.helpers
            + r"""
const tasks = [
 { id: 1, title: 'T1', status: 'queued', priority: 'high', assignees: ['b1'] },
 { id: 2, title: 'T2', status: 'in_progress', priority: 'high', assignees: ['b1', 'b2'] },
 { id: 3, title: 'T3', status: 'review', priority: 'normal', assignees: ['b1'] },
 { id: 4, title: 'T4', status: 'done', priority: 'high', assignees: ['b2'] },
];
const stats = computeBoardAnalytics(tasks, id => ({ b1: 'Alpha', b2: 'Beta' }[id] || id));
const emptyStats = computeBoardAnalytics([], id => id);
console.log(JSON.stringify({
 stats,
 emptyRate: emptyStats.completionRate,
 openDefaultWithTasks: resolveBoardAnalyticsOpen(null, 4),
 openDefaultNoTasks: resolveBoardAnalyticsOpen(null, 0),
 openForcedOff: resolveBoardAnalyticsOpen('0', 4),
 openForcedOn: resolveBoardAnalyticsOpen('1', 0),
}));
"""
        )
        st = res["stats"]
        self.assertEqual(st["total"], 4)
        self.assertEqual(st["queued"], 1)
        self.assertEqual(st["in_progress"], 1)
        self.assertEqual(st["review"], 1)
        self.assertEqual(st["done"], 1)
        self.assertEqual(st["completionRate"], 25)
        # Task #4 is done, so only #1 and #2 count as active high-priority alerts
        self.assertEqual(st["highActiveCount"], 2)
        self.assertEqual([s["status"] for s in st["segments"]], ["queued", "in_progress", "review", "done"])
        self.assertEqual(st["workload"][0]["peerId"], "b1")
        self.assertEqual(st["workload"][0]["activeCount"], 3)
        self.assertEqual(st["workload"][0]["ratio"], 1)
        self.assertEqual(st["workload"][1]["peerId"], "b2")
        self.assertEqual(st["workload"][1]["activeCount"], 1)
        self.assertAlmostEqual(st["workload"][1]["ratio"], 1 / 3, places=3)
        self.assertEqual(res["emptyRate"], 0)
        self.assertTrue(res["openDefaultWithTasks"])
        self.assertFalse(res["openDefaultNoTasks"])
        self.assertFalse(res["openForcedOff"])
        self.assertTrue(res["openForcedOn"])

    def test_w3_exporters_markdown_csv_rfc4180_bom_and_json(self) -> None:
        res = _run_node_json(
            self.helpers
            + r"""
const tasks = [
 {
  id: 12,
  title: 'Fix "quoted", comma\ntitle',
  status: 'in_progress',
  priority: 'high',
  assignees: ['b1'],
  description: '한글 설명, "따옴표" 포함',
  latest_update: 'Line1\nLine2',
  created_at: '2026-12-09T01:00:00Z',
  updated_at: '2026-12-09T02:00:00Z',
 },
 {
  id: 13,
  title: 'Ship release',
  status: 'done',
  priority: 'normal',
  assignees: ['b1', 'b2'],
  description: 'All green',
  latest_update: '',
  created_at: '2026-12-09T00:00:00Z',
  updated_at: '2026-12-09T03:00:00Z',
 },
];
const names = id => ({ b1: 'Alpha', b2: 'Beta' }[id] || id);
console.log(JSON.stringify({
 mdEn: formatTasksAsMarkdown(tasks, { resolveName: names, lang: 'en' }),
 mdKo: formatTasksAsMarkdown(tasks, { resolveName: names, lang: 'ko' }),
 csv: formatTasksAsCsv(tasks, { resolveName: names }),
 jsonStr: formatTasksAsJson(tasks, { resolveName: names, exportedAt: '2026-12-09T04:00:00Z' }),
}));
"""
        )
        # Markdown assertions
        self.assertIn("## In Progress (1)", res["mdEn"])
        self.assertIn("- [ ] #12 Fix \"quoted\", comma title [HIGH] — @Alpha", res["mdEn"])
        self.assertIn("## Done (1)", res["mdEn"])
        self.assertIn("- [x] #13 Ship release — @Alpha, @Beta", res["mdEn"])
        self.assertIn("## 진행 중 (1)", res["mdKo"])

        # CSV assertions: UTF-8 BOM + strict RFC-4180 round-trip via Python csv.reader
        csv_raw: str = res["csv"]
        self.assertTrue(csv_raw.startswith("\ufeff"), "CSV must start with UTF-8 BOM for Excel Korean compatibility")
        self.assertIn("\r\n", csv_raw)
        rows = list(csv.reader(io.StringIO(csv_raw.lstrip("\ufeff"))))
        self.assertEqual(len(rows), 3)
        self.assertEqual(rows[0][0:5], ["ID", "Title", "Status", "Priority", "Assignees"])
        self.assertEqual(rows[1][0], "12")
        self.assertEqual(rows[1][1], 'Fix "quoted", comma\ntitle')
        self.assertEqual(rows[1][5], '한글 설명, "따옴표" 포함')
        self.assertEqual(rows[1][6], "Line1\nLine2")
        self.assertEqual(rows[2][4], "Alpha; Beta")

        # JSON assertions
        parsed = json.loads(res["jsonStr"])
        self.assertEqual(parsed["exported_at"], "2026-12-09T04:00:00Z")
        self.assertEqual(parsed["count"], 2)
        self.assertEqual(parsed["tasks"][0]["id"], 12)
        self.assertEqual(parsed["tasks"][1]["assignees"], [{"id": "b1", "name": "Alpha"}, {"id": "b2", "name": "Beta"}])

    def test_w4_reply_threads_index_fanout_dedup_chronological_and_sig(self) -> None:
        res = _run_node_json(
            self.helpers
            + r"""
const baseTimeline = [
 // Fan-out root message broadcast to 3 bots (ids: [100, 101, 102])
 { id: 100, ids: [100, 101, 102], fromId: 'me', text: 'Broadcast question', sent_at: '2026-12-09T01:00:00Z', stamp: 1000 },
 // Reply referencing fanned-out id 102, arriving later
 { id: 205, ids: [205], fromId: 'bot2', replyToId: 102, text: 'Second reply', sent_at: '2026-12-09T01:05:00Z', stamp: 5000 },
 // Broadcast reply collapsed into 1 timeline item (ids: [201, 202]), referencing id 101 -> MUST count as 1, not 2!
 { id: 201, ids: [201, 202], fromId: 'bot1', replyToId: 101, text: 'First reply', sent_at: '2026-12-09T01:02:00Z', stamp: 2000 },
 // Unrelated standalone message
 { id: 300, ids: [300], fromId: 'bot3', text: 'Unrelated', sent_at: '2026-12-09T01:06:00Z', stamp: 6000 },
];
const idx1 = buildReplyThreadsIndex(baseTimeline);
const idx2 = buildReplyThreadsIndex([
 ...baseTimeline,
 { id: 210, ids: [210], fromId: 'me', replyToId: 100, text: 'Follow-up in thread', sent_at: '2026-12-09T01:08:00Z', stamp: 8000 },
]);
console.log(JSON.stringify({
 countByRootId: idx1.getCount(100),
 countByFanoutId: idx1.getCount(102),
 countByItem: idx1.getCount(baseTimeline[0]),
 unrelatedCount: idx1.getCount(300),
 replyIdsChrono: idx1.getReplies(100).map(r => r.id),
 latest1: idx1.getLatestReplyId(100),
 sig1: idx1.sig,
 countAfterAdd: idx2.getCount(100),
 latest2: idx2.getLatestReplyId(100),
 sig2: idx2.sig,
}));
"""
        )
        self.assertEqual(res["countByRootId"], 2)
        self.assertEqual(res["countByFanoutId"], 2)
        self.assertEqual(res["countByItem"], 2)
        self.assertEqual(res["unrelatedCount"], 0)
        self.assertEqual(res["replyIdsChrono"], [201, 205])
        self.assertEqual(res["latest1"], "205")
        self.assertEqual(res["countAfterAdd"], 3)
        self.assertEqual(res["latest2"], "210")
        self.assertNotEqual(res["sig1"], res["sig2"])

    def test_w4_reply_threads_index_synthetic_overlapping_fanout_dedup(self) -> None:
        res = _run_node_json(
            self.helpers
            + r"""
const root = { id: 100, ids: [100, 101, 102], fromId: 'me', text: 'Root', sent_at: '2026-12-09T01:00:00Z', stamp: 1000 };
// Forward order: collapsed fan-out item [201, 202] + coexisting individual id 202 entry + self-reply fanout id 101
const idxForward = buildReplyThreadsIndex([
 root,
 { id: 201, ids: [201, 202], fromId: 'bot1', replyToId: 100, text: 'Collapsed reply', sent_at: '2026-12-09T01:02:00Z', stamp: 2000 },
 { id: 202, ids: [202], fromId: 'bot1', replyToId: 101, text: 'Duplicate individual 202', sent_at: '2026-12-09T01:02:01Z', stamp: 2001 },
 { id: 101, ids: [101], fromId: 'me', replyToId: 100, text: 'Self fanout duplicate', sent_at: '2026-12-09T01:00:01Z', stamp: 1001 },
 { id: 203, ids: [203], fromId: 'bot2', replyToId: 102, text: 'Distinct reply', sent_at: '2026-12-09T01:03:00Z', stamp: 3000 },
]);
// Reverse order: individual id 202 first, then collapsed [201, 202], then individual id 201
const idxReverse = buildReplyThreadsIndex([
 root,
 { id: 202, ids: [202], fromId: 'bot1', replyToId: 100, text: 'Individual 202 first', sent_at: '2026-12-09T01:02:00Z', stamp: 2000 },
 { id: 201, ids: [201, 202], fromId: 'bot1', replyToId: 101, text: 'Collapsed [201,202]', sent_at: '2026-12-09T01:02:01Z', stamp: 2001 },
 { id: 201, ids: [201], fromId: 'bot1', replyToId: 102, text: 'Individual 201 after', sent_at: '2026-12-09T01:02:02Z', stamp: 2002 },
 { id: 203, ids: [203], fromId: 'bot2', replyToId: 100, text: 'Distinct reply', sent_at: '2026-12-09T01:03:00Z', stamp: 3000 },
]);
console.log(JSON.stringify({
 forwardCount: idxForward.getCount(100),
 forwardIds: idxForward.getReplies(100).map(r => r.id),
 reverseCount: idxReverse.getCount(100),
 reverseIds: idxReverse.getReplies(100).map(r => r.id),
}));
"""
        )
        self.assertEqual(res["forwardCount"], 2)
        self.assertEqual(res["forwardIds"], [201, 203])
        self.assertEqual(res["reverseCount"], 2)
        self.assertEqual(res["reverseIds"], [202, 203])

    def test_w5_reduced_motion_store_persistence_and_defaults(self) -> None:
        res = _run_node_json(
            self.helpers
            + r"""
const mem = new Map();
const storage = { getItem: k => mem.has(k) ? mem.get(k) : null, setItem: (k, v) => mem.set(k, String(v)) };
const store = createReducedMotionStore(storage, 'peers_bridge.reducedMotion');
const initial = store.get();
const afterEnable = store.set(true);
const persistedOn = mem.get('peers_bridge.reducedMotion');
const afterToggle = store.toggle();
const persistedOff = mem.get('peers_bridge.reducedMotion');
console.log(JSON.stringify({ initial, afterEnable, persistedOn, afterToggle, persistedOff }));
"""
        )
        self.assertFalse(res["initial"])
        self.assertTrue(res["afterEnable"])
        self.assertEqual(res["persistedOn"], "1")
        self.assertFalse(res["afterToggle"])
        self.assertEqual(res["persistedOff"], "0")


if __name__ == "__main__":
    unittest.main()
