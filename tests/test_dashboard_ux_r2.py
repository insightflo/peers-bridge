"""Round-2 Web Dashboard UI/UX & PMS Power Features tests (Issues #15-#19 / W1-W5)."""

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


def _extract_r1_and_r2_pure_helpers(html: str) -> str:
    start = html.index("// --- R1 UX Pure Helpers ---")
    end = html.index("// --- End R2 UX Pure Helpers ---", start)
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


class DashboardUxR2StaticA11yContrastTests(unittest.TestCase):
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

    def test_w1_board_view_switcher_dnd_keyboard_and_saved_views(self) -> None:
        for req_id in (
            "boardViewSwitcher",
            "boardViewKanbanBtn",
            "boardViewListBtn",
            "boardSavedViewsBar",
            "boardListWrap",
            "boardListTable",
        ):
            self.assertIn(f'id="{req_id}"', self.html)
        self.assertIn("peers_bridge.boardView", self.html)
        self.assertIn("peers_bridge.boardSavedViews", self.html)
        self.assertIn("card.draggable = true;", self.html)
        self.assertIn("drop-active", self.html)
        self.assertIn("adjacentBoardStatus(tk.status", self.html)
        # Saved views bar must appear right above #boardFilters
        sv_idx = self.html.index('id="boardSavedViewsBar"')
        bf_idx = self.html.index('id="boardFilters"')
        self.assertLess(sv_idx, bf_idx)

    def test_w2_task_inspector_drawer_bulk_bar_and_gate1_invariants(self) -> None:
        for req_id in (
            "taskInspectorDrawer",
            "taskInspectorHeading",
            "taskInspectorClose",
            "taskInspectorJumpSource",
            "taskInspectorForm",
            "taskInspectorFollowupForm",
            "taskInspectorFollowupHint",
            "taskInspectorUpdates",
            "boardBulkBar",
            "boardBulkCount",
            "bulkDeleteBtn",
            "bulkClearBtn",
        ):
            self.assertIn(f'id="{req_id}"', self.html)
        self.assertIn('<aside id="taskInspectorDrawer" class="task-inspector-drawer"', self.html)
        self.assertIn("Promise.allSettled(", self.html)
        # Gate 1 Carbon: Card click guard + dragend suppression + followup guard
        self.assertIn("Date.now() - lastDragEndAt < 150", self.html)
        self.assertIn("button, input, label, a, summary, details, .task-acts, .task-followup-form, .task-select-cb", self.html)
        self.assertIn("canSubmitTaskFollowup(", self.html)
        self.assertIn("jumpToMessageBubble(srcMsgId)", self.html)

    def test_w3_slash_templates_rich_toolbar_preview_and_top_layer_dialog(self) -> None:
        for req_id in (
            "ktmSlashMenu",
            "slashTemplateDialog",
            "slashTplForm",
            "ktmComposerToolbar",
            "ktmFmtBoldBtn",
            "ktmFmtCodeBtn",
            "ktmFmtCodeBlockBtn",
            "ktmFmtBulletBtn",
            "ktmFmtToggleBtn",
            "ktmSlashTriggerBtn",
            "ktmMdPreviewToggle",
            "ktmMarkdownPreview",
            "ktmCharCounter",
        ):
            self.assertIn(f'id="{req_id}"', self.html)
        self.assertIn("peers_bridge.slashTemplates", self.html)
        self.assertIn("matchSlashTrigger(", self.html)
        self.assertIn("isCaretInsideUnclosedCodeFence(", self.html)
        self.assertIn("compositionstart", self.html)
        self.assertIn("renderMentionParagraph(val)", self.html)
        # Ensure slashTemplateDialog uses showModal() and never .show()
        self.assertNotRegex(self.html, r"slashTemplateDialog[^;]*\.show\(\)")
        fn_start = self.html.index("function openSlashTemplateDialog()")
        fn_end = self.html.index("function renderSlashMenu()", fn_start)
        self.assertIn("dlg.showModal()", self.html[fn_start:fn_end])
        # Mutual exclusion between mention menu and slash menu
        rm_start = self.html.index("function renderMentionMenu()")
        rm_end = self.html.index("function syncMentionFromInput()", rm_start)
        self.assertIn("closeSlashMenu()", self.html[rm_start:rm_end])
        rs_start = self.html.index("function renderSlashMenu()")
        rs_end = self.html.index("function syncSlashFromInput(", rs_start)
        self.assertIn("closeMentionMenu()", self.html[rs_start:rs_end])

    def test_w4_pinned_rooms_bookmarks_top_layer_popovers_approvals_and_sound(self) -> None:
        self.assertIn("peers_bridge.pinnedRooms", self.html)
        self.assertIn("peers_bridge.bookmarks", self.html)
        self.assertIn("peers_bridge.soundAlert", self.html)
        self.assertIn("AudioContext", self.html)

        # Top-layer safety: #ktmBookmarksPopover and #ktmApprovalsPopover MUST live inside #messengerDialog
        m_start = self.html.index('<dialog id="messengerDialog"')
        m_end = self.html.index("</dialog>", m_start)
        m_block = self.html[m_start:m_end]
        self.assertIn('id="ktmBookmarksPopover"', m_block)
        self.assertIn('id="ktmApprovalsPopover"', m_block)
        self.assertIn('id="ktmSlashMenu"', m_block)

        # Render signature cache invalidation (Gate 1 Carbon)
        sb_start = self.html.index("const sidebarSig = [")
        sb_end = self.html.index("].join('|');", sb_start)
        self.assertIn("pinnedRoomIds.join(',')", self.html[sb_start:sb_end])

        sig_start = self.html.index("const msgSig = [")
        sig_end = self.html.index("].join('|');", sig_start)
        sig_block = self.html[sig_start:sig_end]
        self.assertIn("chatDensity", sig_block)
        self.assertIn("bookmarksStore.sig(cfg.id)", sig_block)

        # Broker contract: NEVER submit decision: 'approve' or 'reject'
        self.assertNotIn("decision: 'approve'", self.html)
        self.assertNotIn('decision: "approve"', self.html)
        self.assertNotIn("submitApprovalDecision(first, 'approve'", self.html)
        self.assertIn("submitApprovalDecision(first, 'approved'", self.html)
        self.assertIn("submitApprovalDecision(first, 'rejected'", self.html)
        self.assertIn("submitApprovalDecision(ap, 'revised', note", self.html)

    def test_w5_sticky_date_grouping_time_gap_and_density(self) -> None:
        self.assertIn(".kt-date-row:not(.kt-history-top){position:sticky;top:4px;z-index:4;pointer-events:none}", self.html)
        self.assertIn("shouldGroupMessages(", self.html)
        self.assertIn("shouldShowTimeGapPill(", self.html)
        self.assertIn("kt-time-gap", self.html)
        self.assertIn("peers_bridge.chatDensity", self.html)
        self.assertIn("density-compact", self.html)

    def test_compact_composer_defaults_dom_structure_and_css(self) -> None:
        # 1. #ktmComposerToolbar defaults to hidden with [hidden]{display:none!important}
        tb_start = self.html.index('<div id="ktmComposerToolbar"')
        tb_open_end = self.html.index(">", tb_start)
        tb_open_tag = self.html[tb_start : tb_open_end + 1]
        self.assertRegex(tb_open_tag, r"\bhidden\b")
        self.assertIn(".ktm-composer-toolbar[hidden]{display:none!important}", self.html)

        tb_close = self.html.index("</div>", tb_open_end)
        tb_inner = self.html[tb_open_end:tb_close]
        # #ktmTaskToggle moved inside toolbar; #ktmCharCounter moved OUTSIDE toolbar
        self.assertIn('id="ktmTaskToggle"', tb_inner)
        self.assertNotIn('id="ktmCharCounter"', tb_inner)
        form_start = self.html.index('<form id="ktmForm"')
        form_end = self.html.index("</form>", form_start)
        form_block = self.html[form_start:form_end]
        self.assertIn('id="ktmCharCounter"', form_block)
        self.assertGreater(self.html.index('id="ktmCharCounter"'), tb_close)

        # 2. #ktmFmtToggleBtn inside .ktm-input-row with accessible toggle attrs
        input_row_start = self.html.index('<div class="ktm-input-row">', tb_close)
        input_row_end = self.html.index("</div>", input_row_start)
        input_row_block = self.html[input_row_start:input_row_end]
        self.assertIn('id="ktmFmtToggleBtn"', input_row_block)
        self.assertNotIn('id="ktmTaskToggle"', input_row_block)
        fmt_btn = self.buttons_by_id["ktmFmtToggleBtn"]
        self.assertEqual(fmt_btn.get("aria-expanded"), "false")
        self.assertEqual(fmt_btn.get("aria-controls"), "ktmComposerToolbar")
        self.assertTrue(fmt_btn.get("aria-label", "").strip())

        # 3. Single-row #ktmInput with rows="1" and no fixed height:38px on mobile textarea
        self.assertRegex(input_row_block, r'<textarea\b[^>]*id="ktmInput"[^>]*rows="1"')
        self.assertIn(".ktm-input-row textarea{min-height:38px;max-height:84px;", self.html)
        self.assertNotIn(".ktm-input-row textarea{height:38px;", self.html)

        # 4. #ktmTaskToggle click handler, #ktmForm post-send reset, and applyStaticLang() call syncKtmTaskToggleIndicator()
        submit_start = self.html.index("$('ktmForm').addEventListener('submit',")
        submit_end = self.html.index("function refreshTopologyActivityInPlace()", submit_start)
        self.assertIn("syncKtmTaskToggleIndicator()", self.html[submit_start:submit_end])
        task_click_start = self.html.index("$('ktmTaskToggle').addEventListener('click',")
        task_click_end = self.html.index("$('boardBackBtn').addEventListener('click',", task_click_start)
        self.assertIn("syncKtmTaskToggleIndicator()", self.html[task_click_start:task_click_end])
        lang_start = self.html.index("function applyStaticLang()")
        lang_end = self.html.index("function applyTheme(", lang_start)
        self.assertIn("syncKtmTaskToggleIndicator()", self.html[lang_start:lang_end])

    def test_aria_label_audit_on_all_r2_icon_buttons_and_compositor_only_motion(self) -> None:
        required_icon_ids = [
            "bulkClearBtn",
            "taskInspectorClose",
            "ktmBookmarksBtn",
            "ktmBookmarksPopClose",
            "ktmApprovalsPopClose",
            "ktmDensityBtn",
            "ktmSoundBtn",
            "ktmFmtBoldBtn",
            "ktmFmtCodeBtn",
            "ktmFmtCodeBlockBtn",
            "ktmFmtBulletBtn",
            "ktmFmtToggleBtn",
            "ktmSlashTriggerBtn",
            "ktmMdPreviewToggle",
            "slashTplCloseX",
        ]
        for btn_id in required_icon_ids:
            with self.subTest(button_id=btn_id):
                self.assertIn(btn_id, self.buttons_by_id, f"Missing button #{btn_id}")
                self.assertTrue(
                    self.buttons_by_id[btn_id].get("aria-label", "").strip(),
                    f"Button #{btn_id} is missing aria-label",
                )
        # Dynamic icon-only buttons created in JS
        self.assertIn("del.setAttribute('aria-label', delLbl)", self.html)
        self.assertIn("qPin.setAttribute('aria-label', pinLbl)", self.html)
        self.assertIn("qMute.setAttribute('aria-label', muteLbl)", self.html)
        self.assertIn("bmBtn.setAttribute('aria-label', bmLbl)", self.html)
        self.assertIn("rmBtn.setAttribute('aria-label', t('북마크 삭제', 'Remove bookmark'))", self.html)

        # Compositor-only motion check in R2 CSS block (no width/height/left/top/margin/padding transitions)
        r2_css_start = self.html.index("/* --- R2 UX Polish:")
        r2_css_end = self.html.index("</style>", r2_css_start)
        r2_css = self.html[r2_css_start:r2_css_end]
        for tr_match in re.finditer(r"transition\s*:\s*([^;}]+)", r2_css):
            tr_val = tr_match.group(1)
            self.assertNotRegex(
                tr_val,
                r"\b(width|height|left|right|top|bottom|margin|padding)\b",
                f"Layout-property transition disallowed in R2 CSS: {tr_val!r}",
            )
            for ms_match in re.finditer(r"(\d+)ms", tr_val):
                self.assertLessEqual(int(ms_match.group(1)), 200, f"Transition exceeds 200ms: {tr_val!r}")

    def test_wcag_aa_contrast_mathematical_audit_both_themes(self) -> None:
        m_dark = re.search(r":root\{([^}]+)\}", self.html)
        m_light = re.search(r':root\[data-theme="light"\]\{([^}]+)\}', self.html)
        self.assertIsNotNone(m_dark)
        self.assertIsNotNone(m_light)
        assert m_dark is not None and m_light is not None
        dark_vars = _parse_root_vars(m_dark.group(1))
        light_vars = _parse_root_vars(m_light.group(1))

        # Verify actual CSS rules in both light and dark themes meet >= 4.5:1
        checks = [
            # (label, selector, fg_prop, bg_prop, vars_map, fallback_bg)
            ("light view switch active", ':root[data-theme="light"] .board-view-switch button[aria-pressed="true"]', "color", "background", light_vars, None),
            ("light saved view active", ':root[data-theme="light"] .board-view-chip-wrap.active', None, "background", light_vars, None),
            ("light list table header", ':root[data-theme="light"] .board-list-table thead th', "color", "background", light_vars, None),
            ("light prio normal pill", ':root[data-theme="light"] .board-prio-pill', "color", "background", light_vars, None),
            ("light prio high pill", ':root[data-theme="light"] .board-prio-pill.is-high', "color", "background", light_vars, None),
            ("light inspector hint", ':root[data-theme="light"] .task-inspector-hint', "color", "background", light_vars, None),
            ("light bulk count", ':root[data-theme="light"] .board-bulk-count', "color", "background", light_vars, None),
            ("light bulk danger", ':root[data-theme="light"] .board-bulk-bar button.danger', "color", "background", light_vars, None),
            ("light slash cmd", ':root[data-theme="light"] .ktm-slash-cmd', "color", "background", light_vars, None),
            ("light slash manage", ':root[data-theme="light"] .ktm-slash-manage-btn', "color", "background", light_vars, None),
            ("light fmt btn", ':root[data-theme="light"] .ktm-fmt-btn', "color", "background", light_vars, None),
            ("light fmt toggle", ':root[data-theme="light"] .ktm-fmt-toggle-btn', "color", "background", light_vars, None),
            ("light fmt toggle open", ':root[data-theme="light"] .ktm-fmt-toggle-btn[aria-expanded="true"]', "color", "background", light_vars, None),
            ("light bookmark badge", ':root[data-theme="light"] .kt-bookmark-badge', "color", "background", light_vars, None),
            ("light approval approve", ':root[data-theme="light"] .ktm-approval-quick-approve', "color", "background", light_vars, None),
            ("light approval reject", ':root[data-theme="light"] .ktm-approval-quick-reject', "color", "background", light_vars, None),
            ("light approval all", ':root[data-theme="light"] .ktm-approval-all-btn', "color", "background", light_vars, None),
            ("light sticky date pill", ':root[data-theme="light"] .kt-date-row .kt-date', "color", "background", light_vars, None),
            ("light time-gap pill", ':root[data-theme="light"] .kt-time-gap', "color", "background", light_vars, None),
            ("dark prio high pill", ".board-prio-pill.is-high", "color", "background", dark_vars, None),
            ("dark inspector hint", ".task-inspector-hint", "color", "background", dark_vars, None),
            ("dark bulk danger", ".board-bulk-bar button.danger", "color", "background", dark_vars, None),
            ("dark slash cmd", ".ktm-slash-cmd", "color", "background", dark_vars, None),
            ("dark fmt toggle", ".ktm-fmt-toggle-btn", "color", "background", dark_vars, None),
            ("dark fmt toggle open", '.ktm-fmt-toggle-btn[aria-expanded="true"]', "color", "background", dark_vars, None),
            ("dark bookmark badge", ".kt-bookmark-badge", "color", "background", dark_vars, None),
            ("dark approval approve", ".ktm-approval-quick-approve", "color", "background", dark_vars, None),
            ("dark approval reject", ".ktm-approval-quick-reject", "color", "background", dark_vars, None),
            ("dark approval all", ".ktm-approval-all-btn", "color", "background", dark_vars, None),
            ("dark sticky date pill", ".kt-date-row .kt-date", "color", "background", dark_vars, None),
            ("dark time-gap pill", ".kt-time-gap", "color", "background", dark_vars, None),
        ]
        for label, sel, fg_prop, bg_prop, vmap, fallback_bg in checks:
            if fg_prop is None:
                continue
            with self.subTest(contrast=label):
                fg_raw = _resolve_var(_extract_css_decl(self.html, sel, fg_prop), vmap)
                bg_raw = _resolve_var(_extract_css_decl(self.html, sel, bg_prop), vmap) if bg_prop else fallback_bg
                assert bg_raw is not None
                ratio = _contrast(_parse_rgb(fg_raw), _parse_rgb(bg_raw))
                self.assertGreaterEqual(ratio, 4.5, f"{label} contrast {ratio:.2f}:1 < 4.5:1 ({fg_raw} on {bg_raw})")


class DashboardUxR2NodeLogicTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.html = DASHBOARD_PATH.read_text(encoding="utf-8")
        cls.helpers = _extract_r1_and_r2_pure_helpers(cls.html)

    def test_w1_board_view_sort_keyboard_move_and_saved_views_store(self) -> None:
        res = _run_node_json(
            self.helpers
            + r"""
const tasks = [
 { id: 1, title: 'Beta task', status: 'queued', priority: 'normal', assignees: ['bot1'], updated_at: '2026-12-09T01:00:00Z' },
 { id: 2, title: 'Alpha task', status: 'review', priority: 'high', assignees: [], updated_at: '2026-12-09T03:00:00Z' },
 { id: 3, title: 'Gamma task', status: 'done', priority: 'low', assignees: ['bot2'], updated_at: '2026-12-09T02:00:00Z' },
];
const mem = new Map();
const storage = { getItem: k => mem.has(k) ? mem.get(k) : null, setItem: (k, v) => mem.set(k, String(v)) };
const sv = createSavedViewsStore(storage);
const saved = sv.save('My Urgent', { search: 'alpha', high: true, unassigned: true, hideDone: true, assignee: '', status: 'review' });
const emptySave = sv.save('   ', {});
const afterSave = sv.list();
const removed = sv.remove(saved.id);
const afterRemove = sv.list();
console.log(JSON.stringify({
 viewList: normalizeBoardViewMode('list'),
 viewDefault: normalizeBoardViewMode('weird'),
 adjRight: adjacentBoardStatus('queued', 1),
 adjLeftBound: adjacentBoardStatus('queued', -1),
 adjRightBound: adjacentBoardStatus('done', 1),
 adjLeft: adjacentBoardStatus('review', -1),
 sortTitleAsc: sortBoardTasks(tasks, 'title', 'asc').map(x => x.id),
 sortPrioDesc: sortBoardTasks(tasks, 'priority', 'desc').map(x => x.id),
 sortStatusAsc: sortBoardTasks(tasks, 'status', 'asc').map(x => x.id),
 sortUpdatedDesc: sortBoardTasks(tasks, 'updated', 'desc').map(x => x.id),
 filterReview: filterBoardTasksWithStatus(tasks, { statusFilter: 'review' }).map(x => x.id),
 savedName: saved && saved.name,
 emptySave,
 afterSaveLen: afterSave.length,
 removed,
 afterRemoveLen: afterRemove.length,
}));
"""
        )
        self.assertEqual(res["viewList"], "list")
        self.assertEqual(res["viewDefault"], "board")
        self.assertEqual(res["adjRight"], "in_progress")
        self.assertIsNone(res["adjLeftBound"])
        self.assertIsNone(res["adjRightBound"])
        self.assertEqual(res["adjLeft"], "in_progress")
        self.assertEqual(res["sortTitleAsc"], [2, 1, 3])
        self.assertEqual(res["sortPrioDesc"], [2, 1, 3])
        self.assertEqual(res["sortStatusAsc"], [1, 2, 3])
        self.assertEqual(res["sortUpdatedDesc"], [2, 3, 1])
        self.assertEqual(res["filterReview"], [2])
        self.assertEqual(res["savedName"], "My Urgent")
        self.assertIsNone(res["emptySave"])
        self.assertEqual(res["afterSaveLen"], 1)
        self.assertTrue(res["removed"])
        self.assertEqual(res["afterRemoveLen"], 0)

    def test_w2_bulk_selection_batch_summary_and_followup_guard(self) -> None:
        res = _run_node_json(
            self.helpers
            + r"""
const sel = createBulkSelectionState();
sel.toggle(10);
sel.toggle(20);
sel.selectAll([20, 30, 40]);
const beforePrune = { size: sel.size, ids: sel.ids().sort((a,b)=>a-b) };
sel.prune([10, 30]);
const afterPrune = { size: sel.size, ids: sel.ids().sort((a,b)=>a-b) };
sel.toggle(10);
const afterToggle = { size: sel.size, has10: sel.has(10), has30: sel.has(30) };
const summary = summarizeBatchResults([
 { status: 'fulfilled', value: {} },
 { status: 'rejected', reason: new Error('fail') },
 { status: 'fulfilled', value: {} },
]);
const peersMap = new Map([
 ['b1', { id: 'b1', muted: true }],
 ['b2', { id: 'b2', muted: false }],
]);
console.log(JSON.stringify({
 beforePrune,
 afterPrune,
 afterToggle,
 summary,
 fuEmpty: canSubmitTaskFollowup({ assignees: [] }, id => peersMap.get(id)),
 fuAllMuted: canSubmitTaskFollowup({ assignees: ['b1'] }, id => peersMap.get(id)),
 fuMixed: canSubmitTaskFollowup({ assignees: ['b1', 'b2'] }, id => peersMap.get(id)),
}));
"""
        )
        self.assertEqual(res["beforePrune"], {"size": 4, "ids": [10, 20, 30, 40]})
        self.assertEqual(res["afterPrune"], {"size": 2, "ids": [10, 30]})
        self.assertEqual(res["afterToggle"], {"size": 1, "has10": False, "has30": True})
        self.assertEqual(res["summary"], {"total": 3, "ok": 2, "failed": 1})
        self.assertFalse(res["fuEmpty"])
        self.assertFalse(res["fuAllMuted"])
        self.assertTrue(res["fuMixed"])

    def test_w3_slash_trigger_templates_crud_code_fence_and_formatter(self) -> None:
        res = _run_node_json(
            self.helpers
            + r"""
const mem = new Map();
const storage = { getItem: k => mem.has(k) ? mem.get(k) : null, setItem: (k, v) => mem.set(k, String(v)) };
const store = createSlashTemplatesStore(storage);
const added = store.add('deploy', 'Deploy checklist', 'Run tests and deploy.');
const dupBuiltin = store.add('/status', 'Dup', 'Nope');
const dupCustom = store.add('/deploy', 'Dup2', 'Nope');
const allBefore = store.listAll();
const filtered = filterSlashTemplates(allBefore, 'deploy', 'en');
const removed = store.remove(added.id);
console.log(JSON.stringify({
 trigStart: matchSlashTrigger('/st', 3),
 trigAfterMention: matchSlashTrigger('@AlphaBot /rev', 14),
 trigNewline: matchSlashTrigger('hello\n/bug', 10),
 trigUrlHttps: matchSlashTrigger('https://example.com/status', 26),
 trigUrlPath: matchSlashTrigger('/Users/foo', 10),
 trigMidSentence: matchSlashTrigger('check a/b', 9),
 addedCmd: added && added.command,
 dupBuiltin,
 dupCustom,
 filteredCmds: filtered.map(x => x.command),
 removed,
 customAfterRemove: store.listCustom().length,
 insideFence: isCaretInsideUnclosedCodeFence('```js\nconst x = 1;', 18),
 outsideClosedFence: isCaretInsideUnclosedCodeFence('```js\ncode\n```\nnext', 19),
 outsidePlain: isCaretInsideUnclosedCodeFence('hello world', 5),
 fmtBold: applyComposerFormat('hello world', 6, 11, 'bold').value,
 fmtCode: applyComposerFormat('run test', 4, 8, 'code').value,
 fmtBlock: applyComposerFormat('x = 1', 0, 5, 'codeblock').value,
 fmtBullet: applyComposerFormat('a\nb', 0, 3, 'bullet').value,
}));
"""
        )
        self.assertEqual(res["trigStart"]["query"], "st")
        self.assertEqual(res["trigAfterMention"]["query"], "rev")
        self.assertEqual(res["trigNewline"]["query"], "bug")
        self.assertIsNone(res["trigUrlHttps"])
        self.assertIsNone(res["trigUrlPath"])
        self.assertIsNone(res["trigMidSentence"])
        self.assertEqual(res["addedCmd"], "/deploy")
        self.assertIsNone(res["dupBuiltin"])
        self.assertIsNone(res["dupCustom"])
        self.assertEqual(res["filteredCmds"], ["/deploy"])
        self.assertTrue(res["removed"])
        self.assertEqual(res["customAfterRemove"], 0)
        self.assertTrue(res["insideFence"])
        self.assertFalse(res["outsideClosedFence"])
        self.assertFalse(res["outsidePlain"])
        self.assertEqual(res["fmtBold"], "hello **world**")
        self.assertEqual(res["fmtCode"], "run `test`")
        self.assertEqual(res["fmtBlock"], "```\nx = 1\n```")
        self.assertEqual(res["fmtBullet"], "- a\n- b")

    def test_w3_fenced_code_tab_suppressed_when_any_popup_open(self) -> None:
        # Static regression assertion: #ktmInput keydown Tab branch guards slash/mention/popover state
        kd_start = self.html.index("$('ktmInput').addEventListener('keydown', event => {")
        kd_end = self.html.index("function applyKtmToolbarFormat(", kd_start)
        kd_block = self.html[kd_start:kd_end]
        tab_idx = kd_block.index("if (event.key === 'Tab'")
        tab_block = kd_block[tab_idx:]
        self.assertIn("!slashState.open && !mentionState.open", tab_block)
        self.assertIn("!(ktmBookmarksPopover && !ktmBookmarksPopover.hidden)", tab_block)
        self.assertIn("!(ktmApprovalsPopover && !ktmApprovalsPopover.hidden)", tab_block)
        self.assertIn("isCaretInsideUnclosedCodeFence(input.value, pos)", tab_block)

        # Dynamic Node evaluation of the real #ktmInput keydown listener from dashboard.html
        res = _run_node_json(
            self.helpers
            + "\n"
            + r"""
const listeners = {};
const inputEl = {
 value: '',
 selectionStart: 0,
 selectionEnd: 0,
 setSelectionRange(s, e) { this.selectionStart = s; this.selectionEnd = e; },
 addEventListener(type, fn) { listeners[type] = fn; },
};
const bookmarksPop = { hidden: true };
const approvalsPop = { hidden: true };
const formEl = { submitted: 0, requestSubmit() { this.submitted += 1; } };
const $ = id => {
 if (id === 'ktmInput') return inputEl;
 if (id === 'ktmBookmarksPopover') return bookmarksPop;
 if (id === 'ktmApprovalsPopover') return approvalsPop;
 if (id === 'ktmForm') return formEl;
 return null;
};
let mentionState = { open: false, start: 0, end: 0, items: [], index: 0 };
let slashState = { open: false, start: 0, end: 0, items: [], index: 0 };
let ktmReplyTo = null;
let syncMetaCalls = 0;
let mentionInserted = 0;
function syncKtmComposerMeta() { syncMetaCalls += 1; }
function insertMentionItem() { mentionInserted += 1; }
function insertSlashTemplate() {}
function renderMentionMenu() {}
function renderSlashMenu() {}
function closeMentionMenu() { mentionState.open = false; }
function closeSlashMenu() { slashState.open = false; }
function clearKtmReply() { ktmReplyTo = null; }
"""
            + kd_block
            + r"""
function pressTab(initialVal) {
 inputEl.value = initialVal;
 inputEl.selectionStart = initialVal.length;
 inputEl.selectionEnd = initialVal.length;
 let prevented = false;
 listeners.keydown({
  key: 'Tab',
  shiftKey: false,
  ctrlKey: false,
  metaKey: false,
  altKey: false,
  isComposing: false,
  preventDefault() { prevented = true; },
  stopPropagation() {},
 });
 return { prevented, value: inputEl.value, caret: inputEl.selectionStart };
}

const fenceSrc = '```js\n/st';

// 1. slashState.open === true inside unclosed code fence -> must NOT insert spaces or trap focus
slashState = { open: true, start: 6, end: 9, items: [{ command: '/status' }], index: 0 };
mentionState = { open: false, start: 0, end: 0, items: [], index: 0 };
bookmarksPop.hidden = true;
approvalsPop.hidden = true;
const withSlashOpen = pressTab(fenceSrc);

// 2. mentionState.open === true (empty items edge case) -> must NOT insert spaces
slashState = { open: false, start: 0, end: 0, items: [], index: 0 };
mentionState = { open: true, start: 6, end: 9, items: [], index: 0 };
const withMentionEmptyOpen = pressTab(fenceSrc);

// 3. mentionState.open === true with items -> handled by mention menu, NOT code-fence indent
mentionState = { open: true, start: 6, end: 9, items: [{ label: 'AlphaBot' }], index: 0 };
const withMentionItemsOpen = pressTab('```js\n@Al');

// 4. Bookmarks popover open -> must NOT insert spaces
mentionState = { open: false, start: 0, end: 0, items: [], index: 0 };
bookmarksPop.hidden = false;
const withBookmarksOpen = pressTab('```js\nconst x = 1;');
bookmarksPop.hidden = true;

// 5. Approvals popover open -> must NOT insert spaces
approvalsPop.hidden = false;
const withApprovalsOpen = pressTab('```js\nconst x = 1;');
approvalsPop.hidden = true;

// 6. All popups closed inside unclosed code fence -> inserts 2 spaces as expected
const syncBefore = syncMetaCalls;
const withNoPopup = pressTab('```js\nconst x = 1;');
const syncDelta = syncMetaCalls - syncBefore;

console.log(JSON.stringify({
 withSlashOpen,
 withMentionEmptyOpen,
 withMentionItemsOpen,
 mentionInserted,
 withBookmarksOpen,
 withApprovalsOpen,
 withNoPopup,
 syncDelta,
}));
"""
        )
        self.assertFalse(res["withSlashOpen"]["prevented"])
        self.assertEqual(res["withSlashOpen"]["value"], "```js\n/st")
        self.assertFalse(res["withMentionEmptyOpen"]["prevented"])
        self.assertEqual(res["withMentionEmptyOpen"]["value"], "```js\n/st")
        self.assertTrue(res["withMentionItemsOpen"]["prevented"])
        self.assertEqual(res["withMentionItemsOpen"]["value"], "```js\n@Al")
        self.assertEqual(res["mentionInserted"], 1)
        self.assertFalse(res["withBookmarksOpen"]["prevented"])
        self.assertEqual(res["withBookmarksOpen"]["value"], "```js\nconst x = 1;")
        self.assertFalse(res["withApprovalsOpen"]["prevented"])
        self.assertEqual(res["withApprovalsOpen"]["value"], "```js\nconst x = 1;")
        self.assertTrue(res["withNoPopup"]["prevented"])
        self.assertEqual(res["withNoPopup"]["value"], "```js\nconst x = 1;  ")
        self.assertEqual(res["withNoPopup"]["caret"], len("```js\nconst x = 1;  "))
        self.assertEqual(res["syncDelta"], 1)

    def test_w4_pinned_rooms_bookmarks_and_sound_chime_predicate(self) -> None:
        res = _run_node_json(
            self.helpers
            + r"""
const mem = new Map();
const storage = { getItem: k => mem.has(k) ? mem.get(k) : null, setItem: (k, v) => mem.set(k, String(v)) };
const pins = createPinnedRoomsStore(storage);
const pinSystem = pins.toggle('all');
const pin1 = pins.toggle('direct:bot1');
const pin2 = pins.toggle('grp:ops');
const entries = [
 { id: 'all', section: 'pinned' },
 { id: 'history', section: 'pinned' },
 { id: 'direct:bot1', section: 'direct' },
 { id: 'direct:bot2', section: 'direct' },
 { id: 'grp:ops', section: 'group' },
];
const part = partitionSidebarRooms(entries, pins.list());
const bms = createBookmarksStore(storage);
const bmAdd1 = bms.toggle('direct:bot1', { id: 101, text: 'Important decision', senderName: 'Bot1', sentAt: '2026-12-09T01:00:00Z' });
const bmAdd2 = bms.toggle('direct:bot1', { id: 102, text: 'Follow up', senderName: 'Me', sentAt: '2026-12-09T01:05:00Z' });
const sig1 = bms.sig('direct:bot1');
const bmRm1 = bms.toggle('direct:bot1', { id: 101 });
const sig2 = bms.sig('direct:bot1');
console.log(JSON.stringify({
 pinSystemPinned: pinSystem.pinned,
 pinOrder: pins.list(),
 sysIds: part.systemPinned.map(x => x.id),
 userPinnedIds: part.userPinned.map(x => x.id),
 restIds: part.rest.map(x => x.id),
 bmAdd1,
 bmAdd2,
 bmRm1,
 sigChanged: sig1 !== sig2,
 remainingCount: bms.count('direct:bot1'),
 otherRoomCount: bms.count('grp:ops'),
 chimeAllowed: shouldPlaySoundChime(true, true, false, false),
 chimeOff: shouldPlaySoundChime(false, true, false, false),
 chimeSelf: shouldPlaySoundChime(true, true, true, false),
 chimeMuted: shouldPlaySoundChime(true, true, false, true),
}));
"""
        )
        self.assertFalse(res["pinSystemPinned"])
        self.assertEqual(res["pinOrder"], ["grp:ops", "direct:bot1"])
        self.assertEqual(res["sysIds"], ["all", "history"])
        self.assertEqual(res["userPinnedIds"], ["grp:ops", "direct:bot1"])
        self.assertEqual(res["restIds"], ["direct:bot2"])
        self.assertTrue(res["bmAdd1"])
        self.assertTrue(res["bmAdd2"])
        self.assertFalse(res["bmRm1"])
        self.assertTrue(res["sigChanged"])
        self.assertEqual(res["remainingCount"], 1)
        self.assertEqual(res["otherRoomCount"], 0)
        self.assertTrue(res["chimeAllowed"])
        self.assertFalse(res["chimeOff"])
        self.assertFalse(res["chimeSelf"])
        self.assertFalse(res["chimeMuted"])

    def test_w5_five_minute_grouping_time_gap_and_density(self) -> None:
        res = _run_node_json(
            self.helpers
            + r"""
const t0 = Date.parse('2026-12-09T10:00:00Z');
const m0 = { senderKey: 'bot1|', dayKey: '2026-12-09', sentAtMs: t0 };
const m3min = { senderKey: 'bot1|', dayKey: '2026-12-09', sentAtMs: t0 + 3 * 60 * 1000 };
const m6min = { senderKey: 'bot1|', dayKey: '2026-12-09', sentAtMs: t0 + 6 * 60 * 1000 };
const m35min = { senderKey: 'bot1|', dayKey: '2026-12-09', sentAtMs: t0 + 35 * 60 * 1000 };
const mUnreadBreak = { senderKey: 'bot1|', dayKey: '2026-12-09', sentAtMs: t0 + 60 * 1000, breaksGroup: true };
const mOtherSender = { senderKey: 'bot2|', dayKey: '2026-12-09', sentAtMs: t0 + 60 * 1000 };
const mNextDay = { senderKey: 'bot1|', dayKey: '2026-12-10', sentAtMs: t0 + 60 * 1000 };
console.log(JSON.stringify({
 within5Min: shouldGroupMessages(m0, m3min, 300000),
 over5Min: shouldGroupMessages(m0, m6min, 300000),
 over30Min: shouldGroupMessages(m0, m35min, 300000),
 unreadBreak: shouldGroupMessages(m0, mUnreadBreak, 300000),
 otherSender: shouldGroupMessages(m0, mOtherSender, 300000),
 nextDay: shouldGroupMessages(m0, mNextDay, 300000),
 gap6Min: shouldShowTimeGapPill(m0, m6min, 1800000),
 gap35Min: shouldShowTimeGapPill(m0, m35min, 1800000),
 gapDiffDay: shouldShowTimeGapPill(m0, mNextDay, 1800000),
 densityCompact: normalizeChatDensity('compact'),
 densityDefault: normalizeChatDensity('other'),
}));
"""
        )
        self.assertTrue(res["within5Min"])
        self.assertFalse(res["over5Min"])
        self.assertFalse(res["over30Min"])
        self.assertFalse(res["unreadBreak"])
        self.assertFalse(res["otherSender"])
        self.assertFalse(res["nextDay"])
        self.assertFalse(res["gap6Min"])
        self.assertTrue(res["gap35Min"])
        self.assertFalse(res["gapDiffDay"])
        self.assertEqual(res["densityCompact"], "compact")
        self.assertEqual(res["densityDefault"], "comfortable")

    def test_compact_composer_toolbar_toggle_escape_task_badge_and_autoresize(self) -> None:
        fn_start = self.html.index("function syncKtmInputHeight()")
        fn_end = self.html.index("function insertSlashTemplate(", fn_start)
        composer_fns_src = self.html[fn_start:fn_end]

        wire_start = self.html.index("if ($('ktmFmtToggleBtn')) {")
        wire_end = self.html.index("if ($('slashTplCloseX'))", wire_start)
        wire_src = self.html[wire_start:wire_end]

        res = _run_node_json(
            r"""
function makeClassList() {
 const set = new Set();
 return {
  toggle(cls, force) {
   const next = force === undefined ? !set.has(cls) : Boolean(force);
   if (next) set.add(cls); else set.delete(cls);
   return next;
  },
  contains(cls) { return set.has(cls); },
 };
}
function makeNode(extra = {}) {
 const attrs = {};
 const listeners = {};
 return Object.assign({
  hidden: false,
  value: '',
  textContent: '',
  style: {},
  scrollHeight: 38,
  focused: 0,
  children: [],
  classList: makeClassList(),
  setAttribute(k, v) { attrs[k] = String(v); },
  getAttribute(k) { return k in attrs ? attrs[k] : null; },
  addEventListener(type, fn) { listeners[type] = fn; },
  focus() { this.focused += 1; },
  replaceChildren(...nodes) { this.children = nodes; },
  append(...nodes) { this.children.push(...nodes); },
  _listeners: listeners,
 }, extra);
}
const nodes = {
 ktmInput: makeNode({ value: '', scrollHeight: 38 }),
 ktmComposerToolbar: makeNode({ hidden: true }),
 ktmFmtToggleBtn: makeNode(),
 ktmMdPreviewToggle: makeNode(),
 ktmMarkdownPreview: makeNode({ hidden: true }),
 ktmMarkdownPreviewBody: makeNode(),
 ktmCharCounter: makeNode({ hidden: true }),
 ktmTaskToggle: makeNode(),
};
nodes.ktmFmtToggleBtn.setAttribute('aria-expanded', 'false');
nodes.ktmMdPreviewToggle.setAttribute('aria-pressed', 'false');
nodes.ktmTaskToggle.setAttribute('aria-pressed', 'false');
const $ = id => nodes[id] || null;
let curLang = 'en';
const t = (ko, en) => (curLang === 'ko' ? ko : en);
const el = (tag, cls, txt) => ({ tag, cls, txt });
const renderMentionParagraph = val => ({ rendered: val });
let mobile = false;
function isMobileViewport() { return mobile; }
let ktmMdPreviewOpen = false;
"""
            + "\n"
            + composer_fns_src
            + "\n"
            + wire_src
            + r"""
// 1. Open toolbar, enable markdown preview, verify visible
setComposerToolbarOpen(true);
const openedState = {
 tbHidden: nodes.ktmComposerToolbar.hidden,
 btnExpanded: nodes.ktmFmtToggleBtn.getAttribute('aria-expanded'),
};
ktmMdPreviewOpen = true;
nodes.ktmMdPreviewToggle.setAttribute('aria-pressed', 'true');
nodes.ktmInput.value = '**bold preview**';
syncKtmComposerMeta();
const previewWhileOpen = !nodes.ktmMarkdownPreview.hidden;

// 2. Collapse toolbar -> resets ktmMdPreviewOpen=false, aria-pressed=false, hides preview, stays hidden on next sync
setComposerToolbarOpen(false);
const afterClose = {
 tbHidden: nodes.ktmComposerToolbar.hidden,
 btnExpanded: nodes.ktmFmtToggleBtn.getAttribute('aria-expanded'),
 previewOpenFlag: ktmMdPreviewOpen,
 previewBtnPressed: nodes.ktmMdPreviewToggle.getAttribute('aria-pressed'),
 previewHidden: nodes.ktmMarkdownPreview.hidden,
};
nodes.ktmInput.value = 'x'.repeat(210);
syncKtmComposerMeta();
const afterSubsequentInput = {
 previewStillHidden: nodes.ktmMarkdownPreview.hidden,
 counterVisibleWhileCollapsed: !nodes.ktmCharCounter.hidden,
 counterText: nodes.ktmCharCounter.textContent,
};

// 3. Escape key inside open toolbar collapses toolbar & restores focus to #ktmFmtToggleBtn
setComposerToolbarOpen(true);
let escPrevented = false, escStopped = false;
nodes.ktmComposerToolbar._listeners.keydown({
 key: 'Escape',
 preventDefault() { escPrevented = true; },
 stopPropagation() { escStopped = true; },
});
const afterEscape = {
 escPrevented,
 escStopped,
 tbHidden: nodes.ktmComposerToolbar.hidden,
 btnExpanded: nodes.ktmFmtToggleBtn.getAttribute('aria-expanded'),
 toggleFocused: nodes.ktmFmtToggleBtn.focused,
};

// 4. Task indicator helper syncs has-task-active + KO/EN aria-label & title on #ktmFmtToggleBtn while collapsed
nodes.ktmTaskToggle.setAttribute('aria-pressed', 'true');
curLang = 'en';
const taskOn = syncKtmTaskToggleIndicator();
const hasActiveOn = nodes.ktmFmtToggleBtn.classList.contains('has-task-active');
const taskOnCollapsed = nodes.ktmComposerToolbar.hidden;
const taskOnEn = {
 aria: nodes.ktmFmtToggleBtn.getAttribute('aria-label'),
 title: nodes.ktmFmtToggleBtn.title,
};
curLang = 'ko';
syncKtmTaskToggleIndicator();
const taskOnKo = {
 aria: nodes.ktmFmtToggleBtn.getAttribute('aria-label'),
 title: nodes.ktmFmtToggleBtn.title,
};
nodes.ktmTaskToggle.setAttribute('aria-pressed', 'false');
const taskOffKoFlag = syncKtmTaskToggleIndicator();
const taskOffKo = {
 aria: nodes.ktmFmtToggleBtn.getAttribute('aria-label'),
 title: nodes.ktmFmtToggleBtn.title,
};
curLang = 'en';
const taskOff = syncKtmTaskToggleIndicator();
const hasActiveOff = nodes.ktmFmtToggleBtn.classList.contains('has-task-active');
const taskOffEn = {
 aria: nodes.ktmFmtToggleBtn.getAttribute('aria-label'),
 title: nodes.ktmFmtToggleBtn.title,
};

// 5. Auto-resize syncKtmInputHeight() across desktop, mobile, and clear
mobile = false;
nodes.ktmInput.value = 'line1\nline2\nline3';
nodes.ktmInput.scrollHeight = 86;
const desktopMid = syncKtmInputHeight();
nodes.ktmInput.scrollHeight = 240;
const desktopClamped = syncKtmInputHeight();
mobile = true;
nodes.ktmInput.scrollHeight = 240;
const mobileClamped = syncKtmInputHeight();
nodes.ktmInput.value = 'hi';
nodes.ktmInput.scrollHeight = 24;
const minFloor = syncKtmInputHeight();
nodes.ktmInput.value = '';
nodes.ktmInput.scrollHeight = 90;
const afterClear = syncKtmInputHeight();

console.log(JSON.stringify({
 openedState,
 previewWhileOpen,
 afterClose,
 afterSubsequentInput,
 afterEscape,
 taskOn,
 hasActiveOn,
 taskOnCollapsed,
 taskOnEn,
 taskOnKo,
 taskOffKoFlag,
 taskOffKo,
 taskOff,
 hasActiveOff,
 taskOffEn,
 desktopMid,
 desktopClamped,
 mobileClamped,
 minFloor,
 afterClear,
 finalStyleHeight: nodes.ktmInput.style.height,
}));
"""
        )
        self.assertEqual(res["openedState"], {"tbHidden": False, "btnExpanded": "true"})
        self.assertTrue(res["previewWhileOpen"])
        self.assertEqual(
            res["afterClose"],
            {
                "tbHidden": True,
                "btnExpanded": "false",
                "previewOpenFlag": False,
                "previewBtnPressed": "false",
                "previewHidden": True,
            },
        )
        self.assertTrue(res["afterSubsequentInput"]["previewStillHidden"])
        self.assertTrue(res["afterSubsequentInput"]["counterVisibleWhileCollapsed"])
        self.assertIn("210 chars", res["afterSubsequentInput"]["counterText"])
        self.assertEqual(
            res["afterEscape"],
            {
                "escPrevented": True,
                "escStopped": True,
                "tbHidden": True,
                "btnExpanded": "false",
                "toggleFocused": 1,
            },
        )
        self.assertTrue(res["taskOn"])
        self.assertTrue(res["hasActiveOn"])
        self.assertTrue(res["taskOnCollapsed"])
        self.assertEqual(
            res["taskOnEn"],
            {
                "aria": "Formatting and template tools (task mode on)",
                "title": "Formatting and template tools (B · code · / · 📌 · preview) (task mode on)",
            },
        )
        self.assertEqual(
            res["taskOnKo"],
            {
                "aria": "서식·템플릿 도구 (업무 등록 켜짐)",
                "title": "서식·템플릿 도구 (B · 코드 · / · 📌 · 미리보기) (업무 등록 켜짐)",
            },
        )
        self.assertFalse(res["taskOffKoFlag"])
        self.assertEqual(
            res["taskOffKo"],
            {
                "aria": "서식·템플릿 도구",
                "title": "서식·템플릿 도구 (B · 코드 · / · 📌 · 미리보기)",
            },
        )
        self.assertFalse(res["taskOff"])
        self.assertFalse(res["hasActiveOff"])
        self.assertEqual(
            res["taskOffEn"],
            {
                "aria": "Formatting and template tools",
                "title": "Formatting and template tools (B · code · / · 📌 · preview)",
            },
        )
        self.assertEqual(res["desktopMid"], "86px")
        self.assertEqual(res["desktopClamped"], "120px")
        self.assertEqual(res["mobileClamped"], "84px")
        self.assertEqual(res["minFloor"], "38px")
        self.assertEqual(res["afterClear"], "")
        self.assertEqual(res["finalStyleHeight"], "")


if __name__ == "__main__":
    unittest.main()
