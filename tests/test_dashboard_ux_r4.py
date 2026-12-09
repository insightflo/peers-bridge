"""Round-4 Web Dashboard PMS Swimlanes, Checklist Subtasks, Split-Pane, Room Gallery & Code Artifact Inspector tests (Issues #35-#39)."""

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


def _extract_r4_pure_helpers(html: str) -> str:
    start = html.index("// --- R4 UX Pure Helpers ---")
    end = html.index("// --- End R4 UX Pure Helpers ---", start)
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


def _parse_rgb(color_str: str) -> tuple[int, int, int]:
    c = color_str.strip().lower()
    m_hex = re.fullmatch(r"#([0-9a-f]{6})", c)
    if m_hex:
        h = m_hex.group(1)
        return (int(h[0:2], 16), int(h[2:4], 16), int(h[4:6], 16))
    raise AssertionError(f"Expected 6-digit #rrggbb color, got: {color_str!r}")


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


class DashboardUxR4StaticA11yContrastTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.html = DASHBOARD_PATH.read_text(encoding="utf-8")
        parser = _ButtonCollector()
        parser.feed(cls.html)
        cls.buttons_by_id = parser.buttons_by_id

    def test_security_zero_forbidden_apis_exact_two_scripts_and_markers(self) -> None:
        for forbidden in ("innerHTML", "outerHTML", "insertAdjacentHTML", "state.peers", "eval(", "new Function"):
            with self.subTest(forbidden=forbidden):
                self.assertNotIn(forbidden, self.html)
        for marker in (
            "// --- End R2 UX Pure Helpers ---",
            "// --- R3 UX Pure Helpers ---",
            "// --- End R3 UX Pure Helpers ---",
            "// --- R4 UX Pure Helpers ---",
            "// --- End R4 UX Pure Helpers ---",
        ):
            with self.subTest(marker=marker):
                self.assertIn(marker, self.html)

        node = shutil.which("node")
        if node is None:
            self.skipTest("node is required for inline JS syntax checks")
        scripts = _extract_scripts(self.html)
        self.assertEqual(len(scripts), 2, "Expected exactly 2 inline <script> blocks in dashboard.html")
        for idx, script in enumerate(scripts):
            with self.subTest(script=idx):
                with tempfile.NamedTemporaryFile("w", suffix=".js", encoding="utf-8", delete=True) as fh:
                    fh.write(script)
                    fh.flush()
                    proc = subprocess.run([node, "--check", fh.name], capture_output=True, text=True)
                    self.assertEqual(proc.returncode, 0, f"script[{idx}] failed node --check: {proc.stderr}")

    def test_issue35_swimlane_grouping_dom_order_and_persistence(self) -> None:
        for req_id in (
            "boardGroupBar",
            "boardGroupBy",
            "boardGroupStatusBtn",
            "boardGroupPriorityBtn",
            "boardGroupAssigneeBtn",
            "boardSwimlanes",
        ):
            self.assertIn(f'id="{req_id}"', self.html)
        self.assertIn("peers_bridge.boardGroupBy", self.html)
        self.assertIn("groupBoardTasksBySwimlane(", self.html)
        self.assertIn("wireSwimlaneDropZone(", self.html)

        # Anchor ordering: boardSavedViewsBar < boardAnalyticsStrip < boardFilters < boardGroupBy
        sv_idx = self.html.index('id="boardSavedViewsBar"')
        ba_idx = self.html.index('id="boardAnalyticsStrip"')
        bf_idx = self.html.index('id="boardFilters"')
        bg_idx = self.html.index('id="boardGroupBy"')
        self.assertLess(sv_idx, ba_idx)
        self.assertLess(ba_idx, bf_idx)
        self.assertLess(bf_idx, bg_idx)

    def test_issue36_checklist_subtasks_inspector_card_badge_and_serialized_patch(self) -> None:
        for req_id in (
            "taskInspectorChecklistSection",
            "taskInspectorChecklistLbl",
            "taskInspectorChecklistBadge",
            "taskInspectorChecklistTrack",
            "taskInspectorChecklistFill",
            "taskInspectorChecklistList",
            "taskInspectorSubtaskForm",
            "taskInspectorSubtaskInput",
            "taskInspectorSubtaskAdd",
        ):
            self.assertIn(f'id="{req_id}"', self.html)
        self.assertIn("task-cl-badge", self.html)
        self.assertIn("parseMarkdownChecklist(", self.html)
        self.assertIn("toggleMarkdownChecklistItem(", self.html)
        self.assertIn("appendMarkdownChecklistItem(", self.html)
        # Serialized optimistic PATCH with rollback
        self.assertIn("checklistPatchChains", self.html)
        self.assertIn("body: JSON.stringify({ description: nextDesc })", self.html)
        self.assertIn("rollbackDesc", self.html)

    def test_issue37_desktop_split_pane_top_layer_breakpoint_and_modes(self) -> None:
        m_start = self.html.index('<dialog id="messengerDialog"')
        m_end = self.html.index("</dialog>", m_start)
        m_block = self.html[m_start:m_end]
        for req_id in (
            "ktmSplitBtn",
            "ktmSplitPane",
            "ktmSplitModeBoardBtn",
            "ktmSplitModeRoomBtn",
            "ktmSplitCloseBtn",
            "ktmSplitBoardView",
            "ktmSplitBoardFilter",
            "ktmSplitOpenBoardBtn",
            "ktmSplitQuickAddForm",
            "ktmSplitQuickAddInput",
            "ktmSplitQuickAddSubmit",
            "ktmSplitBoardList",
            "ktmSplitRoomView",
            "ktmSplitRoomSelect",
            "ktmSplitSwitchRoomBtn",
            "ktmSplitRoomMessages",
        ):
            self.assertIn(f'id="{req_id}"', m_block)
        self.assertIn("peers_bridge.messengerSplitMode", self.html)
        self.assertIn("@media(max-width:1199px){.ktm-split-btn,.ktm-split-pane{display:none!important}", self.html)
        self.assertIn("window.innerWidth >= 1200", self.html)

    def test_issue38_room_gallery_drawer_top_layer_escape_and_room_switch(self) -> None:
        m_start = self.html.index('<dialog id="messengerDialog"')
        m_end = self.html.index("</dialog>", m_start)
        m_block = self.html[m_start:m_end]
        self.assertIn('<aside id="ktmGalleryDrawer" class="ktm-gallery-drawer"', m_block)
        for req_id in (
            "ktmGalleryBtn",
            "ktmGalleryDrawer",
            "ktmGalleryTitle",
            "ktmGalleryCount",
            "ktmGalleryClose",
            "ktmGalleryTabs",
            "ktmGalleryTabAll",
            "ktmGalleryTabFiles",
            "ktmGalleryTabLinks",
            "ktmGalleryList",
        ):
            self.assertIn(f'id="{req_id}"', m_block)
        self.assertIn("extractRoomGalleryItems(", self.html)
        self.assertIn('a.rel = \'noopener noreferrer\'', self.html)
        self.assertIn("jumpBtn.dataset.galleryJump = it.msgId;", self.html)

        # Escape closes gallery drawer BEFORE #messengerDialog (both keydown & dialog cancel)
        self.assertIn("if ($('ktmGalleryDrawer') && !$('ktmGalleryDrawer').hidden && $('messengerDialog') && $('messengerDialog').open)", self.html)
        cancel_start = self.html.index("$('messengerDialog').addEventListener('cancel'")
        cancel_block = self.html[cancel_start : cancel_start + 500]
        self.assertIn("ktmGalleryDrawer", cancel_block)
        self.assertIn("closeGalleryDrawer(true)", cancel_block)

        # Closes on room switch and dialog close
        sel_start = self.html.index("function selectMessengerRoom(")
        sel_end = self.html.index("function resetSidebarFilters()", sel_start)
        self.assertIn("closeGalleryDrawer(false)", self.html[sel_start:sel_end])

    def test_issue39_code_artifact_sibling_dialog_showmodal_and_triggers(self) -> None:
        m_start = self.html.index('<dialog id="messengerDialog"')
        m_end = self.html.index("</dialog>", m_start)
        ca_idx = self.html.index('<dialog id="codeArtifactDialog"')
        # Must be a sibling AFTER #messengerDialog so first </dialog> slice is preserved
        self.assertGreater(ca_idx, m_end, "#codeArtifactDialog must be placed outside/after #messengerDialog")

        for req_id in (
            "codeArtifactDialog",
            "codeArtifactLangBadge",
            "codeArtifactLinesBadge",
            "codeArtifactMermaidTabs",
            "codeArtifactViewDiagramBtn",
            "codeArtifactViewSourceBtn",
            "codeArtifactCopyBtn",
            "codeArtifactDownloadBtn",
            "codeArtifactCloseBtn",
            "codeArtifactDiagramPane",
            "codeArtifactCodePane",
            "codeArtifactLineNums",
            "codeArtifactPre",
            "codeArtifactCode",
        ):
            self.assertIn(f'id="{req_id}"', self.html)

        # Must open via showModal(), never .show()
        self.assertNotRegex(self.html, r"codeArtifactDialog[^;]*\.show\(\)")
        fn_start = self.html.index("function openCodeArtifactDialog(")
        fn_end = self.html.index("function closeCodeArtifactDialog(", fn_start)
        self.assertIn("dlg.showModal()", self.html[fn_start:fn_end])

        # data-code-expand triggers on BOTH fenced code blocks and Mermaid/SVG diagram cards
        self.assertIn("inspectBtn.dataset.codeExpand = kind;", self.html)
        self.assertIn("expandCodeBtn.dataset.codeExpand = 'code';", self.html)

    def test_msgsig_standalone_harness_safety(self) -> None:
        sig_start = self.html.index("const msgSig = [")
        sig_end = self.html.index("].join('|');", sig_start)
        sig_block = self.html[sig_start : sig_end + len("].join('|');")]
        # Verify msgSig evaluates cleanly in Node with only minimal baseline mocks
        res = _run_node_json(
            r"""
const cfg = { id: 'all' };
const lang = 'ko';
const canUseTts = () => false;
const histTopState = 'none';
const timeline = [{ id: 1, ids: [1], undelivered: 0, recipients: [] }];
const typingPeers = [];
const text = v => v == null ? '' : String(v);
const displayed = { approvals: [] };
const unansweredMinutesForMsg = () => 0;
"""
            + sig_block
            + "\nconsole.log(JSON.stringify({ ok: typeof msgSig === 'string' && msgSig.startsWith('all|ko|') }));\n"
        )
        self.assertTrue(res["ok"])

    def test_aria_label_audit_and_compositor_transitions_after_r2(self) -> None:
        required_button_ids = [
            "boardGroupStatusBtn",
            "boardGroupPriorityBtn",
            "boardGroupAssigneeBtn",
            "taskInspectorSubtaskAdd",
            "ktmSplitBtn",
            "ktmSplitModeBoardBtn",
            "ktmSplitModeRoomBtn",
            "ktmSplitCloseBtn",
            "ktmSplitOpenBoardBtn",
            "ktmSplitQuickAddSubmit",
            "ktmSplitSwitchRoomBtn",
            "ktmGalleryBtn",
            "ktmGalleryClose",
            "ktmGalleryTabAll",
            "ktmGalleryTabFiles",
            "ktmGalleryTabLinks",
            "codeArtifactViewDiagramBtn",
            "codeArtifactViewSourceBtn",
            "codeArtifactCopyBtn",
            "codeArtifactDownloadBtn",
            "codeArtifactCloseBtn",
        ]
        for btn_id in required_button_ids:
            with self.subTest(button_id=btn_id):
                self.assertIn(btn_id, self.buttons_by_id, f"Missing button #{btn_id}")
                self.assertTrue(
                    self.buttons_by_id[btn_id].get("aria-label", "").strip(),
                    f"Button #{btn_id} is missing non-empty aria-label",
                )

        # Strictly zero layout transitions anywhere after /* --- R2 UX Polish:, and all R4 durations <= 180ms
        r2_start = self.html.index("/* --- R2 UX Polish:")
        style_end = self.html.index("</style>", r2_start)
        css_tail = self.html[r2_start:style_end]
        for tr_match in re.finditer(r"transition\s*:\s*([^;}]+)", css_tail):
            tr_val = tr_match.group(1)
            self.assertNotRegex(
                tr_val,
                r"\b(width|height|left|right|top|bottom|margin|padding|all)\b",
                f"Layout-property or 'all' transition disallowed after R2 marker: {tr_val!r}",
            )
        r4_start = self.html.index("/* --- R4 UX Polish:")
        r4_css = self.html[r4_start:style_end]
        for tr_match in re.finditer(r"transition\s*:\s*([^;}]+)", r4_css):
            tr_val = tr_match.group(1)
            for ms_match in re.finditer(r"(\d+)ms", tr_val):
                self.assertLessEqual(int(ms_match.group(1)), 180, f"R4 transition exceeds 180ms: {tr_val!r}")

    def test_wcag_aa_contrast_mathematical_audit_all_r4_pairs_both_themes(self) -> None:
        m_dark = re.search(r":root\{([^}]+)\}", self.html)
        m_light = re.search(r':root\[data-theme="light"\]\{([^}]+)\}', self.html)
        self.assertIsNotNone(m_dark)
        self.assertIsNotNone(m_light)
        assert m_dark is not None and m_light is not None
        dark_vars = _parse_root_vars(m_dark.group(1))
        light_vars = _parse_root_vars(m_light.group(1))

        checks = [
            # Dark theme R4 surfaces
            ("dark group lbl", ".board-group-lbl", "color", None, dark_vars, "#0e1420"),
            ("dark group btn", ".board-group-switch button", "color", "background", dark_vars, None),
            ("dark group btn active", '.board-group-switch button[aria-pressed="true"]', "color", "background", dark_vars, None),
            ("dark swimlane", ".board-swimlane", "color", "background", dark_vars, None),
            ("dark swimlane cnt", ".board-swimlane-cnt", "color", "background", dark_vars, None),
            ("dark swimlane high cnt", ".board-swimlane.lane-prio-high .board-swimlane-cnt", "color", "background", dark_vars, None),
            ("dark swimlane low cnt", ".board-swimlane.lane-prio-low .board-swimlane-cnt", "color", "background", dark_vars, None),
            ("dark checklist badge", ".task-cl-badge", "color", "background", dark_vars, None),
            ("dark checklist badge complete", ".task-cl-badge.is-complete", "color", "background", dark_vars, None),
            ("dark checklist cnt", ".task-checklist-cnt", "color", "background", dark_vars, None),
            ("dark checklist cnt complete", ".task-checklist-cnt.is-complete", "color", "background", dark_vars, None),
            ("dark checklist item", ".task-cl-item", "color", "background", dark_vars, None),
            ("dark split btn active", '.ktm-split-btn[aria-pressed="true"]', "color", "background", dark_vars, None),
            ("dark split pane", ".ktm-split-pane", "color", "background", dark_vars, None),
            ("dark split tab", ".ktm-split-tab", "color", "background", dark_vars, None),
            ("dark split tab active", '.ktm-split-tab[aria-pressed="true"]', "color", "background", dark_vars, None),
            ("dark split task", ".ktm-split-task", "color", "background", dark_vars, None),
            ("dark split msg", ".ktm-split-msg", "color", "background", dark_vars, None),
            ("dark gallery btn active", '.ktm-gallery-btn[aria-expanded="true"]', "color", "background", dark_vars, None),
            ("dark gallery drawer", ".ktm-gallery-drawer", "color", "background", dark_vars, None),
            ("dark gallery cnt", ".ktm-gallery-cnt", "color", "background", dark_vars, None),
            ("dark gallery tab", ".ktm-gallery-tab", "color", "background", dark_vars, None),
            ("dark gallery tab active", '.ktm-gallery-tab[aria-pressed="true"]', "color", "background", dark_vars, None),
            ("dark gallery card", ".ktm-gallery-card", "color", "background", dark_vars, None),
            ("dark gallery link", ".ktm-gallery-link", "color", None, dark_vars, "#131c2b"),
            ("dark gallery jump", ".ktm-gallery-jump", "color", "background", dark_vars, None),
            ("dark code expand", ".kt-code-expand", "color", "background", dark_vars, None),
            ("dark artifact dialog", "dialog.code-artifact-dialog", "color", "background", dark_vars, None),
            ("dark artifact lang badge", ".ca-lang-badge", "color", "background", dark_vars, None),
            ("dark artifact lines badge", ".ca-lines-badge", "color", "background", dark_vars, None),
            ("dark artifact mode btn", ".ca-mode-btn", "color", "background", dark_vars, None),
            ("dark artifact mode btn active", '.ca-mode-btn[aria-pressed="true"]', "color", "background", dark_vars, None),
            ("dark artifact line nums", ".ca-line-nums", "color", "background", dark_vars, None),
            ("dark artifact pre", ".ca-pre", "color", None, dark_vars, "#090f19"),
            # Light theme R4 surfaces
            ("light group lbl", ':root[data-theme="light"] .board-group-lbl', "color", None, light_vars, "#f7f9fc"),
            ("light group btn", ':root[data-theme="light"] .board-group-switch button', "color", "background", light_vars, None),
            ("light group btn active", ':root[data-theme="light"] .board-group-switch button[aria-pressed="true"]', "color", "background", light_vars, None),
            ("light swimlane", ':root[data-theme="light"] .board-swimlane', "color", "background", light_vars, None),
            ("light swimlane cnt", ':root[data-theme="light"] .board-swimlane-cnt', "color", "background", light_vars, None),
            ("light swimlane high cnt", ':root[data-theme="light"] .board-swimlane.lane-prio-high .board-swimlane-cnt', "color", "background", light_vars, None),
            ("light swimlane low cnt", ':root[data-theme="light"] .board-swimlane.lane-prio-low .board-swimlane-cnt', "color", "background", light_vars, None),
            ("light checklist badge", ':root[data-theme="light"] .task-cl-badge', "color", "background", light_vars, None),
            ("light checklist badge complete", ':root[data-theme="light"] .task-cl-badge.is-complete', "color", "background", light_vars, None),
            ("light checklist cnt", ':root[data-theme="light"] .task-checklist-cnt', "color", "background", light_vars, None),
            ("light checklist cnt complete", ':root[data-theme="light"] .task-checklist-cnt.is-complete', "color", "background", light_vars, None),
            ("light checklist item", ':root[data-theme="light"] .task-cl-item', "color", "background", light_vars, None),
            ("light split btn active", ':root[data-theme="light"] .ktm-split-btn[aria-pressed="true"]', "color", "background", light_vars, None),
            ("light split pane", ':root[data-theme="light"] .ktm-split-pane', "color", "background", light_vars, None),
            ("light split tab", ':root[data-theme="light"] .ktm-split-tab', "color", "background", light_vars, None),
            ("light split tab active", ':root[data-theme="light"] .ktm-split-tab[aria-pressed="true"]', "color", "background", light_vars, None),
            ("light split task", ':root[data-theme="light"] .ktm-split-task', "color", "background", light_vars, None),
            ("light split msg", ':root[data-theme="light"] .ktm-split-msg', "color", "background", light_vars, None),
            ("light gallery btn active", ':root[data-theme="light"] .ktm-gallery-btn[aria-expanded="true"]', "color", "background", light_vars, None),
            ("light gallery drawer", ':root[data-theme="light"] .ktm-gallery-drawer', "color", "background", light_vars, None),
            ("light gallery cnt", ':root[data-theme="light"] .ktm-gallery-cnt', "color", "background", light_vars, None),
            ("light gallery tab", ':root[data-theme="light"] .ktm-gallery-tab', "color", "background", light_vars, None),
            ("light gallery tab active", ':root[data-theme="light"] .ktm-gallery-tab[aria-pressed="true"]', "color", "background", light_vars, None),
            ("light gallery card", ':root[data-theme="light"] .ktm-gallery-card', "color", "background", light_vars, None),
            ("light gallery link", ':root[data-theme="light"] .ktm-gallery-link', "color", None, light_vars, "#f8fafc"),
            ("light gallery jump", ':root[data-theme="light"] .ktm-gallery-jump', "color", "background", light_vars, None),
            ("light code expand", ':root[data-theme="light"] .kt-code-expand', "color", "background", light_vars, None),
            ("light artifact dialog", ':root[data-theme="light"] dialog.code-artifact-dialog', "color", "background", light_vars, None),
            ("light artifact lang badge", ':root[data-theme="light"] .ca-lang-badge', "color", "background", light_vars, None),
            ("light artifact lines badge", ':root[data-theme="light"] .ca-lines-badge', "color", "background", light_vars, None),
            ("light artifact mode btn", ':root[data-theme="light"] .ca-mode-btn', "color", "background", light_vars, None),
            ("light artifact mode btn active", ':root[data-theme="light"] .ca-mode-btn[aria-pressed="true"]', "color", "background", light_vars, None),
            ("light artifact line nums", ':root[data-theme="light"] .ca-line-nums', "color", "background", light_vars, None),
            ("light artifact pre", ':root[data-theme="light"] .ca-pre', "color", None, light_vars, "#f8fafc"),
        ]
        for label, sel, fg_prop, bg_prop, vmap, fallback_bg in checks:
            with self.subTest(contrast=label):
                fg_raw = _resolve_var(_extract_css_decl(self.html, sel, fg_prop), vmap)
                bg_raw = _resolve_var(_extract_css_decl(self.html, sel, bg_prop), vmap) if bg_prop else fallback_bg
                assert bg_raw is not None
                ratio = _contrast(_parse_rgb(fg_raw), _parse_rgb(bg_raw))
                self.assertGreaterEqual(ratio, 4.5, f"{label} contrast {ratio:.2f}:1 < 4.5:1 ({fg_raw} on {bg_raw})")


class DashboardUxR4NodeLogicTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.html = DASHBOARD_PATH.read_text(encoding="utf-8")
        cls.helpers = _extract_r4_pure_helpers(cls.html)

    def test_issue35_group_board_tasks_by_swimlane_canonical_normalization(self) -> None:
        res = _run_node_json(
            self.helpers
            + r"""
const peers = [
 { id: 'b2', alias: 'Bravo' },
 { id: 'b1', alias: 'Alpha' },
];
const tasks = [
 { id: 1, title: 'Legacy todo + medium', status: 'todo', priority: 'medium', assignees: ['b1'] },
 { id: 2, title: 'Urgent bug', status: 'in_progress', priority: 'high', assignees: ['b2', 'b1'] },
 { id: 3, title: 'Low cleanup', status: 'done', priority: 'low', assignees: [] },
 { id: 4, title: 'Review doc', status: 'review', priority: 'normal', assignees: ['b2'] },
];
const byStatus = groupBoardTasksBySwimlane(tasks, 'status', peers);
const byPrio = groupBoardTasksBySwimlane(tasks, 'priority', peers);
const byAssignee = groupBoardTasksBySwimlane(tasks, 'assignee', peers);
console.log(JSON.stringify({
 statusKeys: byStatus.map(l => l.key),
 queuedIds: byStatus.find(l => l.key === 'queued').tasks.map(t => t.id),
 prioKeys: byPrio.map(l => l.key),
 normalIds: byPrio.find(l => l.key === 'normal').tasks.map(t => t.id),
 normalQueuedIds: byPrio.find(l => l.key === 'normal').byStatus.queued.map(t => t.id),
 assigneeKeys: byAssignee.map(l => l.key),
 assigneeTitles: byAssignee.map(l => l.titleEn),
 assigneeCounts: byAssignee.map(l => l.count),
}));
"""
        )
        # Canonical statuses: queued (with 'todo' normalized), in_progress, review, done
        self.assertEqual(res["statusKeys"], ["queued", "in_progress", "review", "done"])
        self.assertEqual(res["queuedIds"], [1])
        # Canonical priorities: high, normal (with 'medium' normalized), low
        self.assertEqual(res["prioKeys"], ["high", "normal", "low"])
        self.assertEqual(res["normalIds"], [1, 4])
        self.assertEqual(res["normalQueuedIds"], [1])
        # Assignee lanes follow peers order (b2 then b1) + unassigned last
        self.assertEqual(res["assigneeKeys"], ["assignee:b2", "assignee:b1", "assignee:__unassigned__"])
        self.assertEqual(res["assigneeTitles"], ["🤖 Bravo", "🤖 Alpha", "👤 Unassigned"])
        self.assertEqual(res["assigneeCounts"], [2, 2, 1])

    def test_issue36_markdown_checklist_parse_toggle_append_and_fence_ignore(self) -> None:
        res = _run_node_json(
            self.helpers
            + r"""
const md = [
 'Intro line',
 '- [ ] First step',
 '```markdown',
 '- [ ] Inside code fence should be ignored',
 '* [x] Also ignored inside fence',
 '```',
 '  * [X] Second step done',
 '- [x] Third step done',
].join('\n');
const parsed = parseMarkdownChecklist(md);
const toggled0 = toggleMarkdownChecklistItem(md, 0);
const toggled1 = toggleMarkdownChecklistItem(toggled0, 1);
const outOfBounds = toggleMarkdownChecklistItem(md, 99);
const appended = appendMarkdownChecklistItem(md, 'Fourth step');
const crlf = '- [ ] Win line\r\n- [x] Done line';
const crlfToggled = toggleMarkdownChecklistItem(crlf, 0);
console.log(JSON.stringify({
 parsed,
 toggled0,
 toggled1,
 outOfBoundsUnchanged: outOfBounds === md,
 appendedCount: parseMarkdownChecklist(appended).total,
 crlfHasCrlf: crlfToggled.includes('\r\n'),
 crlfToggled,
}));
"""
        )
        p = res["parsed"]
        self.assertEqual(p["total"], 3)
        self.assertEqual(p["done"], 2)
        self.assertEqual([i["text"] for i in p["items"]], ["First step", "Second step done", "Third step done"])
        self.assertEqual([i["checked"] for i in p["items"]], [False, True, True])
        # Code fence lines untouched
        self.assertIn("- [ ] Inside code fence should be ignored", res["toggled0"])
        self.assertIn("* [x] Also ignored inside fence", res["toggled0"])
        self.assertIn("- [x] First step", res["toggled0"])
        self.assertIn("  * [ ] Second step done", res["toggled1"])
        self.assertTrue(res["outOfBoundsUnchanged"])
        self.assertEqual(res["appendedCount"], 4)
        self.assertTrue(res["crlfHasCrlf"])
        self.assertEqual(res["crlfToggled"], "- [x] Win line\r\n- [x] Done line")

    def test_issue37_split_mode_normalization_and_cycle(self) -> None:
        res = _run_node_json(
            self.helpers
            + r"""
console.log(JSON.stringify({
 normUnknown: normalizeMessengerSplitMode('invalid'),
 normBoard: normalizeMessengerSplitMode('BOARD'),
 normRoom: normalizeMessengerSplitMode('room'),
 cycle1: nextMessengerSplitMode('off'),
 cycle2: nextMessengerSplitMode('board'),
 cycle3: nextMessengerSplitMode('room'),
}));
"""
        )
        self.assertEqual(res["normUnknown"], "off")
        self.assertEqual(res["normBoard"], "board")
        self.assertEqual(res["normRoom"], "room")
        self.assertEqual(res["cycle1"], "board")
        self.assertEqual(res["cycle2"], "room")
        self.assertEqual(res["cycle3"], "off")

    def test_issue38_gallery_extraction_url_safety_dedup_and_newest_first(self) -> None:
        res = _run_node_json(
            self.helpers
            + r"""
const msgs = [
 {
  id: 10,
  fromId: 'bot1',
  fromAlias: 'Alpha',
  sent_at: '2026-12-09T01:00:00Z',
  text: 'Check https://example.com/docs_(v1). and javascript:alert(1)',
  attachments: [
   { id: 'att1', name: 'chart.png', mime: 'image/png', size: 1200 },
   { id: 'bad1', name: 'xss.html', url: 'javascript:alert(1)' },
  ],
 },
 {
  id: 20,
  fromId: 'bot2',
  fromAlias: 'Beta',
  sent_at: '2026-12-09T02:00:00Z',
  text: 'Duplicate https://example.com/docs_(v1) and new https://peers.insightflo.si/guide!',
  attachments: [
   { id: 'att2', name: 'report.pdf', mime: 'application/pdf', size: 4500 },
  ],
 },
];
const extracted = extractRoomGalleryItems(msgs);
console.log(JSON.stringify({
 safeHttp: isSafeGalleryUrl('https://example.com/a'),
 safeRel: isSafeGalleryUrl('/api/attachments/1'),
 blockProtoRel: isSafeGalleryUrl('//evil.com/x'),
 blockJs: isSafeGalleryUrl('javascript:alert(1)'),
 blockData: isSafeGalleryUrl('data:text/html,<svg>'),
 counts: extracted.counts,
 items: extracted.items.map(i => ({ key: i.key, category: i.category, mediaKind: i.mediaKind, url: i.url, msgId: i.msgId })),
}));
"""
        )
        self.assertTrue(res["safeHttp"])
        self.assertTrue(res["safeRel"])
        self.assertFalse(res["blockProtoRel"])
        self.assertFalse(res["blockJs"])
        self.assertFalse(res["blockData"])
        self.assertEqual(res["counts"], {"all": 4, "files": 2, "links": 2})
        # Newest-first (msg 20 items before msg 10 items) and deduplicated URL kept newest msgId 20
        msg_ids = [it["msgId"] for it in res["items"]]
        self.assertEqual(msg_ids, ["20", "20", "20", "10"])
        urls = [it["url"] for it in res["items"]]
        self.assertIn("https://example.com/docs_(v1)", urls)
        self.assertIn("https://peers.insightflo.si/guide", urls)
        self.assertFalse(any("javascript:" in u for u in urls))

    def test_issue39_code_artifact_meta_extensions_and_line_counts(self) -> None:
        res = _run_node_json(
            self.helpers
            + r"""
console.log(JSON.stringify({
 py: buildCodeArtifactMeta('def f():\r\n return 1', 'python', 'code'),
 ts: buildCodeArtifactMeta('const x: number = 1;', 'ts', 'code'),
 dart: buildCodeArtifactMeta('void main() {}', 'dart', 'code'),
 mmd: buildCodeArtifactMeta('graph TD\nA-->B\nB-->C', 'mermaid', 'mermaid'),
 unknown: buildCodeArtifactMeta('', 'mysterylang', 'code'),
}));
"""
        )
        self.assertEqual(res["py"]["ext"], "py")
        self.assertEqual(res["py"]["lineCount"], 2)
        self.assertEqual(res["py"]["filename"], "artifact-python.py")
        self.assertEqual(res["ts"]["ext"], "ts")
        self.assertEqual(res["dart"]["ext"], "dart")
        self.assertEqual(res["mmd"]["ext"], "mmd")
        self.assertEqual(res["mmd"]["lineCount"], 3)
        self.assertEqual(res["mmd"]["kind"], "mermaid")
        self.assertEqual(res["unknown"]["ext"], "txt")
        self.assertEqual(res["unknown"]["lineCount"], 0)


if __name__ == "__main__":
    unittest.main()
