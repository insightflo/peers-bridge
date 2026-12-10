"""Web Chat UX regression tests for unanswered auto-scroll/jump bar and composer dismiss/delete controls."""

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


def _extract_section(html: str, start_marker: str, end_marker: str) -> str:
    start = html.index(start_marker)
    end = html.index(end_marker, start)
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
    matches = list(re.finditer(rf"(?<![\w.-]){re.escape(selector)}\{{([^}}]+)\}}", html))
    if not matches:
        raise AssertionError(f"Missing CSS rule for selector: {selector!r}")
    for m in reversed(matches):
        pm = re.search(rf"(?:^|;)\s*{re.escape(prop)}\s*:\s*([^;}}]+)", m.group(1))
        if pm is not None:
            return pm.group(1).strip()
    raise AssertionError(f"Missing CSS property {prop!r} in {selector!r}")


class ChatUnansweredAndDismissStaticTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.html = DASHBOARD_PATH.read_text(encoding="utf-8")
        parser = _ButtonCollector()
        parser.feed(cls.html)
        cls.buttons_by_id = parser.buttons_by_id

    def test_security_scripts_and_pure_helper_markers(self) -> None:
        for forbidden in ("innerHTML", "outerHTML", "insertAdjacentHTML", "state.peers", "eval(", "new Function"):
            with self.subTest(forbidden=forbidden):
                self.assertNotIn(forbidden, self.html)

        self.assertIn("// --- Chat UX Unanswered & Composer Dismiss Pure Helpers ---", self.html)
        self.assertIn("// --- End Chat UX Unanswered & Composer Dismiss Pure Helpers ---", self.html)

        scripts = _extract_scripts(self.html)
        self.assertEqual(len(scripts), 2)
        node = shutil.which("node")
        if node is None:
            self.skipTest("node is required")
        for idx, script in enumerate(scripts):
            with self.subTest(script=idx):
                with tempfile.NamedTemporaryFile("w", suffix=".js", encoding="utf-8", delete=True) as fh:
                    fh.write(script)
                    fh.flush()
                    proc = subprocess.run([node, "--check", fh.name], capture_output=True, text=True)
                    self.assertEqual(proc.returncode, 0, f"script[{idx}] failed node --check: {proc.stderr}")

    def test_dom_markup_aria_and_ko_en_i18n(self) -> None:
        m_start = self.html.index('<dialog id="messengerDialog"')
        m_end = self.html.index("</dialog>", m_start)
        m_block = self.html[m_start:m_end]

        for req_id in (
            "ktmUnansweredJumpBar",
            "ktmUnansweredJumpBtn",
            "ktmUnansweredJumpDismissBtn",
            "ktmStatusRow",
            "ktmStatus",
            "ktmStatusDismissBtn",
            "ktmOutboxBar",
            "ktmOutboxRetryBtn",
            "ktmOutboxDiscardBtn",
            "ktmOutboxList",
            "ktmQueueBar",
        ):
            with self.subTest(element_id=req_id):
                self.assertIn(f'id="{req_id}"', m_block)

        # #ktmStatus must live inside #ktmStatusRow with aria-live="polite" and dismiss button
        status_row_start = m_block.index('id="ktmStatusRow"')
        status_row_end = m_block.index("</div>", m_block.index('id="ktmStatusDismissBtn"', status_row_start))
        status_row_block = m_block[status_row_start:status_row_end]
        self.assertIn('id="ktmStatus"', status_row_block)
        self.assertIn('aria-live="polite"', status_row_block)
        self.assertIn('id="ktmStatusDismissBtn"', status_row_block)

        # Dynamic controls rendered via safe DOM
        self.assertIn("ktm-outbox-item-del", self.html)
        self.assertIn("ktm-queue-clear-all", self.html)
        self.assertIn("cancelAllQueuedMessagesForRoom", self.html)
        self.assertIn("kt-opt-btn discard", self.html)
        self.assertIn("t('✕ 삭제', '✕ Discard')", self.html)
        self.assertIn("t('전송 실패 메시지 삭제', 'Discard failed message')", self.html)
        self.assertIn("kt-unans-clear-btn", self.html)
        self.assertIn("clearBtn.type = 'button'", self.html)
        self.assertIn("t('이 메시지의 봇 답장 대기 해제', 'Clear waiting-on-bot notice for this message')", self.html)
        self.assertIn("api('/api/messages/clear-unanswered'", self.html)
        self.assertIn("clearUnansweredMessages", self.html)
        self.assertIn("setTxt('#ktmUnansweredJumpDismissBtn .kub-lbl', '해제', 'Clear')", self.html)
        self.assertIn("내 승인 ", self.html)
        self.assertIn("Your approval ", self.html)
        self.assertIn("봇 답장 대기 ", self.html)
        self.assertIn("Awaiting bot ", self.html)

        # All new static buttons must have explicit aria-labels and type="button"
        for bid in (
            "ktmUnansweredJumpBtn",
            "ktmUnansweredJumpDismissBtn",
            "ktmStatusDismissBtn",
            "ktmOutboxRetryBtn",
            "ktmOutboxDiscardBtn",
        ):
            with self.subTest(button_id=bid):
                self.assertIn(bid, self.buttons_by_id)
                self.assertEqual(self.buttons_by_id[bid].get("type"), "button")
                self.assertTrue(self.buttons_by_id[bid].get("aria-label", "").strip(), f"Missing aria-label on #{bid}")

        # KO + EN localization wired in applyStaticLang()
        lang_start = self.html.index("function applyStaticLang()")
        lang_end = self.html.index("function applyTheme(", lang_start)
        lang_block = self.html[lang_start:lang_end]
        for key_id in (
            "ktmUnansweredJumpBar",
            "ktmUnansweredJumpBtn",
            "ktmUnansweredJumpDismissBtn",
            "ktmStatusDismissBtn",
            "ktmOutboxBar",
            "ktmOutboxRetryBtn",
            "ktmOutboxDiscardBtn",
        ):
            with self.subTest(i18n_id=key_id):
                self.assertIn(key_id, lang_block)
        self.assertIn("renderKtmOutboxBar", lang_block)
        self.assertIn("renderKtmUnansweredJumpBar", lang_block)

        # Room open auto-jump nonce + explicit jump guards
        self.assertIn("ktmRoomOpenNonce", self.html)
        self.assertIn("ktmUnansweredAutoJumpedNonce", self.html)
        self.assertIn("jumpToUnansweredMessage", self.html)
        self.assertIn("maybeAutoJumpToUnanswered", self.html)
        self.assertIn("focusUnanswered: true", self.html)

    def test_compositor_only_transitions_reduced_motion_and_wcag_aa_contrast(self) -> None:
        css_start = self.html.index("/* --- Chat UX: Unanswered Jump Bar & Composer Dismiss Controls --- */")
        css_end = self.html.index("</style>", css_start)
        css_block = self.html[css_start:css_end]

        self.assertIn("@media (max-width: 760px)", css_block)
        self.assertIn("@media (prefers-reduced-motion: reduce)", css_block)
        self.assertIn(":focus-visible", css_block)

        transitions = list(re.finditer(r"transition\s*:\s*([^;}]+)", css_block))
        self.assertGreaterEqual(len(transitions), 1)
        for m in transitions:
            val = m.group(1)
            self.assertNotRegex(
                val,
                r"\b(width|height|left|right|top|bottom|margin|padding|all|background|color|border)\b",
                f"Disallowed non-compositor transition: {val!r}",
            )
            for ms in re.finditer(r"(\d+)ms", val):
                self.assertLessEqual(int(ms.group(1)), 180, f"Transition exceeds 180ms: {val!r}")

        contrast_pairs = [
            (".ktm-unanswered-jump-bar", "color", "background"),
            (':root[data-theme="light"] .ktm-unanswered-jump-bar', "color", "background"),
            (".ktm-unanswered-jump-btn", "color", "background"),
            (':root[data-theme="light"] .ktm-unanswered-jump-btn', "color", "background"),
            (".ktm-unanswered-jump-dismiss", "color", "background"),
            (':root[data-theme="light"] .ktm-unanswered-jump-dismiss', "color", "background"),
            (".kt-unans-clear-btn", "color", "background"),
            (':root[data-theme="light"] .kt-unans-clear-btn', "color", "background"),
            (".ktm-status-dismiss", "color", "background"),
            (':root[data-theme="light"] .ktm-status-dismiss', "color", "background"),
            (".ktm-status-row.success .ktm-status-dismiss", "color", "background"),
            (':root[data-theme="light"] .ktm-status-row.success .ktm-status-dismiss', "color", "background"),
            (".ktm-outbox-item", "color", "background"),
            (':root[data-theme="light"] .ktm-outbox-item', "color", "background"),
            (".ktm-outbox-item-del", "color", "background"),
            (':root[data-theme="light"] .ktm-outbox-item-del', "color", "background"),
            (".ktm-queue-clear-all", "color", "background"),
            (':root[data-theme="light"] .ktm-queue-clear-all', "color", "background"),
            (".kt-opt-btn.discard", "color", "background"),
            (':root[data-theme="light"] .kt-opt-btn.discard', "color", "background"),
        ]
        for sel, fg_p, bg_p in contrast_pairs:
            with self.subTest(selector=sel):
                fg = _parse_hex(_extract_css_decl(css_block, sel, fg_p))
                bg = _parse_hex(_extract_css_decl(css_block, sel, bg_p))
                ratio = _contrast(fg, bg)
                self.assertGreaterEqual(ratio, 4.5, f"{sel} contrast {ratio:.2f}:1 < 4.5:1")

        # WCAG 2.5.8 target size >= 24x24px and <= 150ms GPU-only transitions on clear controls
        for sel in (".kt-unans-clear-btn", ".ktm-unanswered-jump-dismiss"):
            with self.subTest(target_size=sel):
                self.assertEqual(_extract_css_decl(css_block, sel, "min-width"), "24px")
                self.assertEqual(_extract_css_decl(css_block, sel, "min-height"), "24px")
                tr_val = _extract_css_decl(css_block, sel, "transition")
                for ms in re.finditer(r"(\d+)ms", tr_val):
                    self.assertLessEqual(int(ms.group(1)), 150, f"{sel} transition exceeds 150ms: {tr_val!r}")


class ChatUnansweredAndDismissLogicTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        html = DASHBOARD_PATH.read_text(encoding="utf-8")
        cls.html = html
        cls.r6_helpers = _extract_section(html, "// --- R6-10 UX Pure Helpers ---", "// --- End R6-10 UX Pure Helpers ---")
        cls.chat_helpers = _extract_section(
            html,
            "// --- Chat UX Unanswered & Composer Dismiss Pure Helpers ---",
            "// --- End Chat UX Unanswered & Composer Dismiss Pure Helpers ---",
        )

    def test_collect_room_unanswered_ids_cycling_and_window_expansion(self) -> None:
        res = _run_node_json(
            self.r6_helpers
            + "\n"
            + self.chat_helpers
            + r"""
const now = Date.parse('2026-12-09T12:10:00Z');
const peerList = [
 { id: 'bot-a', role: 'bot' },
 { id: 'bot-b', role: 'bot' },
 { id: 'human-me', role: 'human' },
];
const items = [
 // Unsorted chronological timestamps; id 20 is newer than id 10
 { id: 20, sent_at: '2026-12-09T12:05:00Z', recipients: [{ id: 'bot-a', delivered: true, replied_at: null, sent_at: '2026-12-09T12:05:00Z' }] },
 { id: 10, sent_at: '2026-12-09T12:02:00Z', recipients: [{ id: 'bot-b', delivered: true, replied_at: null, sent_at: '2026-12-09T12:02:00Z' }] },
 // Too recent (< 2 min threshold) -> excluded
 { id: 30, sent_at: '2026-12-09T12:09:00Z', recipients: [{ id: 'bot-a', delivered: true, replied_at: null, sent_at: '2026-12-09T12:09:00Z' }] },
 // Already replied -> excluded
 { id: 40, sent_at: '2026-12-09T12:01:00Z', recipients: [{ id: 'bot-a', delivered: true, replied_at: '2026-12-09T12:02:00Z', sent_at: '2026-12-09T12:01:00Z' }] },
 // Not delivered -> excluded
 { id: 50, sent_at: '2026-12-09T12:01:00Z', recipients: [{ id: 'bot-a', delivered: false, replied_at: null, sent_at: '2026-12-09T12:01:00Z' }] },
 // Human target -> excluded
 { id: 60, sent_at: '2026-12-09T12:01:00Z', recipients: [{ id: 'human-me', delivered: true, replied_at: null, sent_at: '2026-12-09T12:01:00Z' }] },
 // System message -> excluded
 { id: 70, kind: 'system', sent_at: '2026-12-09T12:00:00Z', recipients: [{ id: 'bot-a', delivered: true, replied_at: null, sent_at: '2026-12-09T12:00:00Z' }] },
 // Raw/flat message shape targeting non-human bot -> included (oldest at 12:00:30Z)
 { id: 5, delivered: 1, replied_at: null, to_id: 'bot-a', sent_at: '2026-12-09T12:00:30Z' },
 // Permanently cleared top-level message -> excluded
 { id: 80, delivered: 1, replied_at: null, unanswered_cleared_at: '2026-12-09T12:09:00Z', to_id: 'bot-a', sent_at: '2026-12-09T12:00:10Z' },
 // Permanently cleared recipient -> excluded
 { id: 81, sent_at: '2026-12-09T12:00:20Z', recipients: [{ id: 'bot-a', delivered: true, replied_at: null, unanswered_cleared_at: '2026-12-09T12:09:00Z', sent_at: '2026-12-09T12:00:20Z' }] },
 // Duplicate id -> deduplicated
 { id: 10, sent_at: '2026-12-09T12:02:00Z', recipients: [{ id: 'bot-b', delivered: true, replied_at: null, sent_at: '2026-12-09T12:02:00Z' }] },
];

const collected = collectRoomUnansweredMsgIds(items, now, { peers: peerList });
const collectedWithLocalClear = collectRoomUnansweredMsgIds(items, now, { peers: peerList, clearedIds: new Set(['10']) });

// Cycling index 0 -> 1 -> 2 -> 0
const cycleSeq = [];
let idx = -1;
for (let i = 0; i < 5; i++) {
 idx = nextUnansweredJumpIndex(idx, collected.length);
 cycleSeq.push(idx);
}
const emptyCycle = nextUnansweredJumpIndex(0, 0);
const singleCycle = [nextUnansweredJumpIndex(-1, 1), nextUnansweredJumpIndex(0, 1)];

// Window expansion when target is older than default 120-msg slice
const bigRoom = [];
for (let i = 1; i <= 260; i++) {
 bigRoom.push({ id: i, sent_at: new Date(now - (300 - i) * 60000).toISOString() });
}
const initialSlice = sliceRoomWindow(bigRoom, 120);
const targetOldId = 15; // index 14 -> outside last 120 (141..260)
const inInitial = initialSlice.visible.some(x => x.id === targetOldId);
const exp = computeExpandedWindowLimit(bigRoom, targetOldId, 120, 120);
const expandedSlice = sliceRoomWindow(bigRoom, exp.requiredLimit);
const inExpanded = expandedSlice.visible.some(x => x.id === targetOldId);

// Target already inside window -> no expansion needed
const expRecent = computeExpandedWindowLimit(bigRoom, 250, 120, 120);

const koLbl = formatUnansweredJumpLabel(3, 0, 'ko');
const enLbl = formatUnansweredJumpLabel(3, 1, 'en');

// Per-item offline outbox deletion removes ONLY the selected item
const mem = new Map();
const storage = { getItem: k => mem.has(k) ? mem.get(k) : null, setItem: (k, v) => mem.set(k, String(v)) };
const outbox = createOfflineOutboxStore(storage, 'test.outbox');
outbox.enqueue({ id: 'c1', roomId: 'direct:bot-a', text: 'first offline msg' });
outbox.enqueue({ id: 'c2', roomId: 'direct:bot-a', text: 'second offline msg' });
outbox.enqueue({ id: 'c3', roomId: 'direct:bot-b', text: 'third offline msg' });
outbox.remove('c2');
const remainingOutboxIds = outbox.list().map(x => x.id);

console.log(JSON.stringify({
 collected,
 collectedWithLocalClear,
 cycleSeq,
 emptyCycle,
 singleCycle,
 inInitial,
 exp,
 inExpanded,
 expRecent,
 koLbl,
 enLbl,
 remainingOutboxIds,
}));
"""
        )
        self.assertEqual(res["collected"], [5, 10, 20])
        self.assertEqual(res["collectedWithLocalClear"], [5, 20])
        self.assertEqual(res["cycleSeq"], [0, 1, 2, 0, 1])
        self.assertEqual(res["emptyCycle"], -1)
        self.assertEqual(res["singleCycle"], [0, 0])
        self.assertFalse(res["inInitial"])
        self.assertTrue(res["exp"]["found"])
        self.assertTrue(res["exp"]["expanded"])
        self.assertGreaterEqual(res["exp"]["requiredLimit"], 246)
        self.assertTrue(res["inExpanded"])
        self.assertTrue(res["expRecent"]["found"])
        self.assertFalse(res["expRecent"]["expanded"])
        self.assertEqual(res["expRecent"]["requiredLimit"], 120)
        self.assertEqual(res["koLbl"], "봇 답장 대기 3건 · 이동 (1/3)")
        self.assertEqual(res["enLbl"], "Awaiting bot (3) · Jump (2/3)")
        self.assertEqual(res["remainingOutboxIds"], ["c1", "c3"])

    def test_unanswered_cleared_at_exclusion_and_optimistic_clear_rollback(self) -> None:
        helper_start = self.html.index("const UNANSWERED_UI_THRESHOLD_MS")
        helper_end = self.html.index("// Peers without `kind`", helper_start)
        helper_block = self.html[helper_start:helper_end]

        sig_start = self.html.index("const msgSig = [")
        sig_end = self.html.index("].join('|');", sig_start) + len("].join('|');")
        sig_block = self.html[sig_start:sig_end]

        clear_start = self.html.index("async function clearUnansweredMessages(")
        clear_end = self.html.index("function jumpToUnansweredMessage(", clear_start)
        clear_block = self.html[clear_start:clear_end]

        res = _run_node_json(
            r"""
let lang = 'ko';
let nowMs = Date.parse('2026-12-09T12:10:00Z');
Date.now = () => nowMs;
const text = v => v == null ? '' : String(v);
const t = (ko, en) => lang === 'ko' ? ko : en;
const isHuman = p => p && text(p.role).toLowerCase() === 'human';
const delivered = m => m && (m.delivered === true || m.delivered === 1);
const linkEndpointId = id => text(id);
const displayName = id => id;
const localClearedUnansweredIds = new Set();
const document = { createElement: tag => ({ tag, textContent: '', title: '', attrs: {}, setAttribute(k, v) { this.attrs[k] = String(v); } }) };
const el = (tag, className, content) => { const n = document.createElement(tag); n.className = className || ''; if (content != null) n.textContent = text(content); return n; };
const peerList = [{ id: 'bot-a', role: 'bot', unanswered_count: 2, oldest_unanswered_at: '2026-12-09T12:00:00Z' }];
const peers = () => peerList;
const cfg = { id: 'direct:bot-a' };
const canUseTts = () => false;
const histTopState = 'none';
const typingPeers = [];
const displayed = {
 peers: peerList,
 approvals: [],
 recent_messages: [
  { id: 101, to_id: 'bot-a', delivered: 1, replied_at: null, unanswered_cleared_at: null, sent_at: '2026-12-09T12:00:00Z' },
  { id: 102, to_id: 'bot-a', delivered: 1, replied_at: null, unanswered_cleared_at: null, sent_at: '2026-12-09T12:03:00Z' },
 ],
};
const latest = displayed;
const roomHistoryCache = new Map([['direct:bot-a', displayed.recent_messages.slice()]]);
let ktmRoomOpenNonce = 3;
let ktmUnansweredJumpState = { roomId: 'direct:bot-a', ids: [101, 102], index: 0, hiddenNonce: -1, forceJumpOnHistoryLoad: false };
const jumpBar = { hidden: false };
const $ = id => id === 'ktmUnansweredJumpBar' ? jumpBar : null;
const toasts = [];
const showToast = (msg, kind, action) => toasts.push({ msg, kind, hasRetry: Boolean(action && action.onClick) });
let renderCount = 0;
const renderMessengerSidebar = () => { renderCount += 1; };
const renderMessengerMain = () => { renderCount += 1; };
const render = () => { renderCount += 1; };
let refreshCalls = 0;
const refresh = async () => { refreshCalls += 1; };
const apiCalls = [];
let failNextApi = false;
const api = async (path, opts) => {
 apiCalls.push({ path, method: opts && opts.method, body: opts && opts.body ? JSON.parse(opts.body) : null });
 if (failNextApi) { failNextApi = false; throw new Error('offline'); }
 return { ok: true, cleared: 1, cleared_at: '2026-12-09T12:10:01Z' };
};
"""
            + helper_block
            + "\n"
            + clear_block
            + "\nfunction computeMsgSig(timeline) {\n"
            + sig_block
            + "\nreturn msgSig;\n}\n"
            + r"""
(async () => {
 const item = {
  id: 101,
  ids: [101],
  sent_at: '2026-12-09T12:00:00Z',
  undelivered: 0,
  unanswered_cleared_at: null,
  recipients: [{ id: 'bot-a', msg_id: 101, delivered: true, replied_at: null, unanswered_cleared_at: null, sent_at: '2026-12-09T12:00:00Z' }],
 };
 const sigBefore = computeMsgSig([item]);
 const minBefore = unansweredMinutesForMsg(item, nowMs);
 const badgeBefore = messageUnansweredBadge(item);

 // 1) Network failure -> rollback restores message, peer count, local set, and jump bar
 failNextApi = true;
 const btn = { disabled: false };
 await clearUnansweredMessages({ ids: [101], scope: 'message', triggerBtn: btn });
 const afterFail = {
  disabled: btn.disabled,
  localSize: localClearedUnansweredIds.size,
  msgCleared: displayed.recent_messages[0].unanswered_cleared_at,
  peerCount: peerList[0].unanswered_count,
  toastKind: toasts[toasts.length - 1].kind,
  toastRetry: toasts[toasts.length - 1].hasRetry,
 };

 // 2) Success -> persists cleared_at, decrements peer count, shows success toast, refreshes
 await clearUnansweredMessages({ ids: [101], scope: 'message', triggerBtn: btn });
 item.unanswered_cleared_at = displayed.recent_messages[0].unanswered_cleared_at;
 item.recipients[0].unanswered_cleared_at = displayed.recent_messages[0].unanswered_cleared_at;
 const sigAfter = computeMsgSig([item]);
 const minAfter = unansweredMinutesForMsg(item, nowMs);
 const badgeAfter = messageUnansweredBadge(item);
 const afterSuccess = {
  disabled: btn.disabled,
  msgCleared: displayed.recent_messages[0].unanswered_cleared_at,
  peerCount: peerList[0].unanswered_count,
  toastKind: toasts[toasts.length - 1].kind,
  toastMsg: toasts[toasts.length - 1].msg,
  refreshCalls,
  lastCall: apiCalls[apiCalls.length - 1],
 };

 // 3) Room-level clear hides banner and zeros direct peer count
 await clearUnansweredMessages({ ids: [102], roomId: 'direct:bot-a', peerId: 'bot-a', scope: 'room', triggerBtn: btn });
 const afterRoomClear = {
  barHidden: jumpBar.hidden,
  peerCount: peerList[0].unanswered_count,
  lastCall: apiCalls[apiCalls.length - 1],
 };

 console.log(JSON.stringify({
  sigChanged: sigBefore !== sigAfter,
  minBefore,
  minAfter,
  badgeBeforeText: badgeBefore && badgeBefore.textContent,
  badgeAfterNull: badgeAfter === null,
  afterFail,
  afterSuccess,
  afterRoomClear,
 }));
})();
"""
        )
        self.assertTrue(res["sigChanged"])
        self.assertEqual(res["minBefore"], 10)
        self.assertEqual(res["minAfter"], 0)
        self.assertEqual(res["badgeBeforeText"], "수신됨 · 봇 답장 대기 10분")
        self.assertTrue(res["badgeAfterNull"])
        self.assertFalse(res["afterFail"]["disabled"])
        self.assertEqual(res["afterFail"]["localSize"], 0)
        self.assertIsNone(res["afterFail"]["msgCleared"])
        self.assertEqual(res["afterFail"]["peerCount"], 2)
        self.assertEqual(res["afterFail"]["toastKind"], "error")
        self.assertTrue(res["afterFail"]["toastRetry"])
        self.assertFalse(res["afterSuccess"]["disabled"])
        self.assertEqual(res["afterSuccess"]["msgCleared"], "2026-12-09T12:10:01Z")
        self.assertEqual(res["afterSuccess"]["peerCount"], 1)
        self.assertEqual(res["afterSuccess"]["toastKind"], "success")
        self.assertIn("봇 답장 대기 1건을 영구 해제했습니다", res["afterSuccess"]["toastMsg"])
        self.assertEqual(res["afterSuccess"]["refreshCalls"], 1)
        self.assertEqual(res["afterSuccess"]["lastCall"]["path"], "/api/messages/clear-unanswered")
        self.assertEqual(res["afterSuccess"]["lastCall"]["method"], "POST")
        self.assertEqual(res["afterSuccess"]["lastCall"]["body"], {"ids": [101]})
        self.assertTrue(res["afterRoomClear"]["barHidden"])
        self.assertEqual(res["afterRoomClear"]["peerCount"], 0)
        self.assertEqual(
            res["afterRoomClear"]["lastCall"]["body"],
            {"ids": [102], "room_id": "direct:bot-a", "peer_id": "bot-a"},
        )

    def test_status_row_toggle_and_dismiss_behavior(self) -> None:
        status_start = self.html.index("function status(id, message, kind = 'error')")
        status_end = self.html.index("function relative(", status_start)
        status_fn = self.html[status_start:status_end]
        res = _run_node_json(
            r"""
const text = v => v == null ? '' : String(v);
function makeEl() {
 const classes = new Set();
 return {
  textContent: '',
  hidden: true,
  focused: false,
  classList: {
   toggle(cls, force) { if (force) classes.add(cls); else classes.delete(cls); },
   has(cls) { return classes.has(cls); },
   list() { return [...classes]; },
  },
  focus() { this.focused = true; },
 };
}
const nodes = { ktmStatus: makeEl(), ktmStatusRow: makeEl(), ktmInput: makeEl() };
const $ = id => nodes[id] || null;
"""
            + status_fn
            + r"""
status('ktmStatus', 'Network error', 'error');
const afterErr = {
 rowHidden: nodes.ktmStatusRow.hidden,
 statusHidden: nodes.ktmStatus.hidden,
 text: nodes.ktmStatus.textContent,
 rowErr: nodes.ktmStatusRow.classList.has('error'),
 statusErr: nodes.ktmStatus.classList.has('error'),
};
// Simulate #ktmStatusDismissBtn click handler
status('ktmStatus', '');
nodes.ktmInput.focus();
const afterDismiss = {
 rowHidden: nodes.ktmStatusRow.hidden,
 statusHidden: nodes.ktmStatus.hidden,
 text: nodes.ktmStatus.textContent,
 rowErr: nodes.ktmStatusRow.classList.has('error'),
 inputFocused: nodes.ktmInput.focused,
};
status('ktmStatus', 'Sent ok', 'success');
const afterOk = {
 rowHidden: nodes.ktmStatusRow.hidden,
 rowOk: nodes.ktmStatusRow.classList.has('success'),
 statusOk: nodes.ktmStatus.classList.has('success'),
};
console.log(JSON.stringify({ afterErr, afterDismiss, afterOk }));
"""
        )
        self.assertFalse(res["afterErr"]["rowHidden"])
        self.assertFalse(res["afterErr"]["statusHidden"])
        self.assertEqual(res["afterErr"]["text"], "Network error")
        self.assertTrue(res["afterErr"]["rowErr"])
        self.assertTrue(res["afterErr"]["statusErr"])

        self.assertTrue(res["afterDismiss"]["rowHidden"])
        self.assertTrue(res["afterDismiss"]["statusHidden"])
        self.assertEqual(res["afterDismiss"]["text"], "")
        self.assertFalse(res["afterDismiss"]["rowErr"])
        self.assertTrue(res["afterDismiss"]["inputFocused"])

        self.assertFalse(res["afterOk"]["rowHidden"])
        self.assertTrue(res["afterOk"]["rowOk"])
        self.assertTrue(res["afterOk"]["statusOk"])


if __name__ == "__main__":
    unittest.main()
