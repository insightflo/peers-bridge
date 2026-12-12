"""Tests for Chat-to-Task Topic Split UX in dashboard.html."""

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

HANGUL_RE = re.compile(r"[\uac00-\ud7a3\u1100-\u11ff\u3130-\u318f]")


def _extract_scripts(html: str) -> list[str]:
    return [m.group(1) for m in re.finditer(r"<script\b[^>]*>([\s\S]*?)</script>", html, re.IGNORECASE)]


def _extract_style_css(html: str) -> str:
    m = re.search(r"<style>([\s\S]*?)</style>", html, re.IGNORECASE)
    assert m is not None
    return m.group(1)


def _extract_element_block(html: str, open_prefix: str, tag_name: str) -> str:
    start = html.index(open_prefix)
    tag_re = re.compile(rf"<(/?){tag_name}\b", re.IGNORECASE)
    depth = 0
    for m in tag_re.finditer(html, start):
        if m.group(1) == "/":
            depth -= 1
            if depth == 0:
                close_end = html.index(">", m.end()) + 1
                return html[start:close_end]
        else:
            depth += 1
    raise AssertionError(f"Unclosed <{tag_name}> starting at {open_prefix!r}")


def _parse_root_vars(rule_body: str) -> dict[str, str]:
    return {
        m.group(1): m.group(2).strip()
        for m in re.finditer(r"(--[a-z0-9-]+)\s*:\s*([^;]+)", rule_body, re.IGNORECASE)
    }


def _parse_hex(color_str: str) -> tuple[int, int, int]:
    m = re.fullmatch(r"#([0-9a-f]{6})", color_str.strip().lower())
    if not m:
        raise AssertionError(f"Expected 6-digit #rrggbb color, got {color_str!r}")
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


def _run_node_json(js_body: str) -> dict:
    node = shutil.which("node")
    if node is None:
        raise AssertionError("node is required for JS tests")
    with tempfile.NamedTemporaryFile("w", suffix=".js", encoding="utf-8", delete=True) as fh:
        fh.write(js_body)
        fh.flush()
        proc = subprocess.run([node, fh.name], capture_output=True, text=True, check=False)
    if proc.returncode != 0:
        raise AssertionError(f"Node execution failed (rc={proc.returncode}):\n{proc.stderr}")
    return json.loads(proc.stdout)


class _SingleButtonParser(HTMLParser):
    def __init__(self) -> None:
        super().__init__()
        self.btn_attrs: dict[str, str] = {}
        self.svgs: list[dict[str, str]] = []
        self.duo_children: list[tuple[str, dict[str, str]]] = []
        self.spans: list[tuple[dict[str, str], list[str]]] = []
        self._in_svg = False
        self._cur_span: tuple[dict[str, str], list[str]] | None = None

    def handle_starttag(self, tag: str, attrs: list[tuple[str, str | None]]) -> None:
        t = tag.lower()
        amap = {k.lower(): ("" if v is None else v) for k, v in attrs}
        if t == "button":
            self.btn_attrs = amap
        elif t == "svg":
            self._in_svg = True
            self.svgs.append(amap)
        elif self._in_svg and "ktm-ico-duo" in amap.get("class", "").split():
            self.duo_children.append((t, amap))
        elif t == "span":
            self._cur_span = (amap, [])
            self.spans.append(self._cur_span)

    def handle_endtag(self, tag: str) -> None:
        t = tag.lower()
        if t == "svg":
            self._in_svg = False
        elif t == "span":
            self._cur_span = None

    def handle_data(self, data: str) -> None:
        if self._cur_span is not None and data.strip():
            self._cur_span[1].append(data.strip())


class DashboardTopicSplitStaticTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.html = DASHBOARD_PATH.read_text(encoding="utf-8")
        cls.css = _extract_style_css(cls.html)
        head_start = cls.html.index('<div class="ktm-head-acts">')
        head_end = cls.html.index("</header>", head_start)
        cls.head_acts_html = cls.html[head_start:head_end]
        cls.dialog_html = _extract_element_block(cls.html, '<dialog id="splitTopicDialog"', "dialog")

    def test_header_split_topic_button_exact_skeleton_and_placement(self) -> None:
        invite_idx = self.head_acts_html.index('id="ktmInviteBtn"')
        split_idx = self.head_acts_html.index('id="ktmSplitTopicBtn"')
        delete_idx = self.head_acts_html.index('id="ktmDeleteRoomBtn"')
        self.assertLess(invite_idx, split_idx)
        self.assertLess(split_idx, delete_idx)

        btn_html = _extract_element_block(self.head_acts_html, '<button type="button" id="ktmSplitTopicBtn"', "button")
        self.assertNotRegex(btn_html, r'\b(?:fill|stroke)\s*=\s*"#[0-9a-fA-F]+"')
        for forbidden_emoji in ("📌", "📋", "🔀", "✨", "💬", "🚀"):
            self.assertNotIn(forbidden_emoji, btn_html)

        parser = _SingleButtonParser()
        parser.feed(btn_html)
        self.assertEqual(parser.btn_attrs.get("type"), "button")
        self.assertEqual(parser.btn_attrs.get("id"), "ktmSplitTopicBtn")
        self.assertIn("hidden", parser.btn_attrs)
        self.assertEqual(parser.btn_attrs.get("aria-label"), "업무 주제로 분리")

        ico_svgs = [s for s in parser.svgs if {"ktm-ico", "ktm-ico-check"} <= set(s.get("class", "").split())]
        self.assertEqual(len(ico_svgs), 1)
        svg = ico_svgs[0]
        self.assertEqual(svg.get("viewbox"), "0 0 24 24")
        self.assertEqual(svg.get("aria-hidden"), "true")
        self.assertEqual(svg.get("fill"), "none")
        self.assertEqual(svg.get("stroke"), "currentColor")
        self.assertEqual(svg.get("stroke-width"), "1.75")
        self.assertEqual(svg.get("stroke-linecap"), "round")
        self.assertEqual(svg.get("stroke-linejoin"), "round")

        self.assertGreaterEqual(len(parser.duo_children), 1)
        for _tag, damap in parser.duo_children:
            self.assertEqual(damap.get("fill"), "currentColor")
            self.assertEqual(damap.get("fill-opacity"), "0.14")

        lbl_spans = [(a, txt) for a, txt in parser.spans if "ktm-btn-lbl" in a.get("class", "").split()]
        self.assertEqual(len(lbl_spans), 1)
        self.assertEqual(" ".join(lbl_spans[0][1]), "주제 분리")

        svg_classes = [set(s.get("class", "").split()) for s in parser.svgs]
        self.assertTrue(any({"ktm-tab-fillet", "ktm-tab-fillet-l"} <= c for c in svg_classes))
        self.assertTrue(any({"ktm-tab-fillet", "ktm-tab-fillet-r"} <= c for c in svg_classes))

    def test_split_topic_dialog_markup_accessibility_and_security(self) -> None:
        for forbidden in ("innerHTML", "outerHTML", "insertAdjacentHTML", "eval(", "new Function"):
            self.assertNotIn(forbidden, self.html)

        self.assertIn('aria-labelledby="splitTopicDialogTitle"', self.dialog_html)
        self.assertIn('data-kub-ico="board"', self.dialog_html)
        self.assertIn('id="splitTopicTitleInput"', self.dialog_html)
        self.assertIn('maxlength="120"', self.dialog_html)
        self.assertIn('id="splitTopicScopeBar"', self.dialog_html)
        self.assertIn('role="radiogroup"', self.dialog_html)
        for scope_val in ("from_message", "recent_5", "recent_10", "recent_20", "none"):
            self.assertIn(f'data-scope="{scope_val}"', self.dialog_html)
        self.assertRegex(self.dialog_html, r'id="splitTopicScopeFromMsg"[^>]*\bhidden\b')
        self.assertIn('id="splitTopicPreview"', self.dialog_html)
        self.assertIn('id="splitTopicAssignees"', self.dialog_html)
        self.assertIn('id="splitTopicAssigneeHint"', self.dialog_html)
        self.assertIn('id="splitTopicNotifyBots" checked', self.dialog_html)
        self.assertIn('id="splitTopicPostNotice" checked', self.dialog_html)
        self.assertIn('id="splitTopicError"', self.dialog_html)
        self.assertIn('id="splitTopicCancelBtn"', self.dialog_html)
        self.assertIn('id="splitTopicSubmitBtn"', self.dialog_html)

        for emoji in ("📌", "📋", "🔀", "💬", "🚀", "✨"):
            self.assertNotIn(emoji, self.dialog_html)

    def test_css_hover_guards_transitions_reduced_motion_and_wcag_aa_contrast(self) -> None:
        start = self.css.index("/* --- Chat-to-Task Topic Split Modal & Notice Jump Pill --- */")
        end = self.css.index("@media (prefers-reduced-motion: reduce){", start)
        split_css = self.css[start:end]

        # Zero hardcoded hex colors
        self.assertNotRegex(split_css, r"#[0-9a-fA-F]{3,8}\b")
        # All :hover rules strictly inside @media (hover: hover)
        css_no_hover = re.sub(r"@media\s*\(\s*hover\s*:\s*hover\s*\)\s*\{(?:[^{}]|\{[^{}]*\})*\}", "", split_css)
        self.assertNotIn(":hover", css_no_hover)
        # Active scale gated inside prefers-reduced-motion: no-preference
        css_no_motion = re.sub(
            r"@media\s*\(\s*prefers-reduced-motion\s*:\s*no-preference\s*\)\s*\{(?:[^{}]|\{[^{}]*\})*\}",
            "",
            split_css,
        )
        self.assertNotIn("scale(", css_no_motion)
        # Named GPU-only transitions <= 150ms
        for m in re.finditer(r"transition\s*:\s*([^;}]+)", split_css):
            tr = m.group(1)
            self.assertNotRegex(tr, r"\b(all|width|height|left|right|top|bottom|margin|padding|background|color|border)\b")
            for ms in re.finditer(r"(\d+)ms", tr):
                self.assertLessEqual(int(ms.group(1)), 150)

        # WCAG AA contrast >= 4.5:1 across dark & light themes for all foreground/background token pairs used
        m_dark = re.search(r":root\{([^}]+)\}", self.css)
        m_light = re.search(r':root\[data-theme="light"\]\{([^}]+)\}', self.css)
        assert m_dark is not None and m_light is not None
        dark_vars = _parse_root_vars(m_dark.group(1))
        light_vars = _parse_root_vars(m_light.group(1))

        pairs = (
            ("--text", "--panel"),
            ("--soft", "--panel"),
            ("--text", "--panel-card-head"),
            ("--soft", "--panel-card-head"),
            ("--text", "--btn-bg"),
            ("--soft", "--btn-bg"),
            ("--text", "--card-selected-bg"),
        )
        for theme_name, vmap in (("dark", dark_vars), ("light", light_vars)):
            for fg_tok, bg_tok in pairs:
                with self.subTest(theme=theme_name, fg=fg_tok, bg=bg_tok):
                    ratio = _contrast(_parse_hex(vmap[fg_tok]), _parse_hex(vmap[bg_tok]))
                    self.assertGreaterEqual(
                        ratio,
                        4.5,
                        f"{theme_name} {fg_tok}({vmap[fg_tok]}) on {bg_tok}({vmap[bg_tok]}) = {ratio:.2f}:1 < 4.5:1",
                    )

    def test_bubble_action_notice_jump_pill_and_preserved_pin_btn(self) -> None:
        rm_start = self.html.index("function renderMessengerMain(")
        rm_end = self.html.index("function openMessengerRoom(", rm_start)
        rm_src = self.html[rm_start:rm_end]

        # Existing pinBtn untouched and precedes .kt-split-topic-btn
        pin_idx = rm_src.index("acts.append(pinBtn);")
        split_idx = rm_src.index("kt-act-btn kt-split-topic-btn")
        self.assertLess(pin_idx, split_idx)
        self.assertIn("createKubaiIcon('board', { size: 'sm' })", rm_src[split_idx : split_idx + 600])
        self.assertIn("이 메시지부터 업무 주제로 분리", rm_src[split_idx : split_idx + 600])
        self.assertIn("Split to task topic from here", rm_src[split_idx : split_idx + 600])

        # Clickable split notice jump pill matches /(task:(\d+))/ and opens task room
        jump_idx = rm_src.index("kt-topic-jump-btn")
        jump_slice = rm_src[jump_idx - 220 : jump_idx + 750]
        self.assertIn("extractTopicRoomNoticeTaskId(item.text)", jump_slice)
        self.assertIn("createKubaiIcon('board', { size: 'sm' })", jump_slice)
        self.assertIn("openMessengerRoom('task:' + splitNoticeTaskId", jump_slice)
        self.assertIn("주제방 열기", jump_slice)
        self.assertIn("Topic Room", jump_slice)

        # node --check on both <script> blocks
        scripts = _extract_scripts(self.html)
        self.assertEqual(len(scripts), 2)
        node = shutil.which("node")
        self.assertIsNotNone(node)
        assert node is not None
        for idx, script in enumerate(scripts):
            with tempfile.NamedTemporaryFile("w", suffix=".js", encoding="utf-8", delete=True) as fh:
                fh.write(script)
                fh.flush()
                proc = subprocess.run([node, "--check", fh.name], capture_output=True, text=True)
                self.assertEqual(proc.returncode, 0, f"script[{idx}] syntax error: {proc.stderr}")


class DashboardTopicSplitNodeBehavioralTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.html = DASHBOARD_PATH.read_text(encoding="utf-8")

    def test_pure_helpers_visibility_context_assignees_payload_and_notice_id(self) -> None:
        start = self.html.index("// --- Topic Split Pure Helpers ---")
        end = self.html.index("// --- End Topic Split Pure Helpers ---", start)
        helpers_src = self.html[start:end]

        res = _run_node_json(
            helpers_src
            + r"""
const msgs = Array.from({ length: 25 }, (_, i) => ({
 id: 100 + i,
 text: i === 12 ? '   ' : ('msg-' + (100 + i)),
}));
const res = {
 visDirect: canSplitRoomToTopic({ id: 'direct:b1', type: 'direct' }),
 visGroup: canSplitRoomToTopic({ id: 'grp:1', type: 'group', isTaskRoom: false }),
 visAll: canSplitRoomToTopic({ id: 'all', type: 'all' }),
 visPeerPair: canSplitRoomToTopic({ id: 'peer:a:b', type: 'peer_pair' }),
 visTaskRoom: canSplitRoomToTopic({ id: 'task:9', type: 'group', isTaskRoom: true }),
 visHistory: canSplitRoomToTopic({ id: 'history', type: 'history' }),
 noticeMatch: extractTopicRoomNoticeTaskId('📌 업무 #42 "테스트" 전용 주제방(task:42)으로 대화를 분리했습니다.'),
 noticeMiss: extractTopicRoomNoticeTaskId('일반 메시지 task:42 괄호 없음'),
 scopeNone: selectSplitTopicContextMessages(msgs, 'none', 110).map(m => m.id),
 scopeRecent5: selectSplitTopicContextMessages(msgs, 'recent_5').map(m => m.id),
 scopeRecent10Len: selectSplitTopicContextMessages(msgs, 'recent_10').length,
 scopeRecent20Len: selectSplitTopicContextMessages(msgs, 'recent_20').length,
 scopeFromMsg: selectSplitTopicContextMessages(msgs, 'from_message', 120).map(m => m.id),
 defaultDirect: resolveDefaultSplitAssignees({ type: 'direct', members: ['b1'], sendTargets: ['b1'] }, ['b1', 'b2']),
 defaultAllOnline: resolveDefaultSplitAssignees({ type: 'all', members: ['b1', 'b2'], sendTargets: ['b2'] }, ['b1', 'b2']),
 defaultAllFallback: resolveDefaultSplitAssignees({ type: 'all', members: ['b1', 'b2'], sendTargets: [] }, ['b1', 'b2']),
 payloadFromMsg: buildSplitTopicPayload({
  sourceRoomId: 'grp:dev',
  title: '  API 이슈 분석  ',
  assignees: ['b1', 'b2', 'b1'],
  scope: 'from_message',
  anchorMessageId: 505,
  notifyBots: true,
  postSourceNotice: true,
  fromId: 'human',
 }),
 payloadRecent5: buildSplitTopicPayload({
  sourceRoomId: 'direct:b1',
  title: 'x'.repeat(150),
  assignees: ['b1'],
  scope: 'recent_5',
  notifyBots: false,
  postSourceNotice: false,
 }),
 payloadNone: buildSplitTopicPayload({
  sourceRoomId: 'all',
  title: '',
  assignees: ['b2'],
  scope: 'none',
  notifyBots: true,
  postSourceNotice: true,
 }),
};
console.log(JSON.stringify(res));
"""
        )

        self.assertTrue(res["visDirect"])
        self.assertTrue(res["visGroup"])
        self.assertTrue(res["visAll"])
        self.assertTrue(res["visPeerPair"])
        self.assertFalse(res["visTaskRoom"])
        self.assertFalse(res["visHistory"])
        self.assertEqual(res["noticeMatch"], "42")
        self.assertIsNone(res["noticeMiss"])
        self.assertEqual(res["scopeNone"], [])
        self.assertEqual(res["scopeRecent5"], [120, 121, 122, 123, 124])
        self.assertEqual(res["scopeRecent10Len"], 10)
        self.assertEqual(res["scopeRecent20Len"], 20)
        self.assertEqual(res["scopeFromMsg"], [120, 121, 122, 123, 124])
        self.assertEqual(res["defaultDirect"], ["b1"])
        self.assertEqual(res["defaultAllOnline"], ["b2"])
        self.assertEqual(res["defaultAllFallback"], ["b1", "b2"])

        p_from = res["payloadFromMsg"]
        self.assertEqual(p_from["source_room_id"], "grp:dev")
        self.assertEqual(p_from["title"], "API 이슈 분석")
        self.assertEqual(p_from["assignees"], ["b1", "b2"])
        self.assertEqual(p_from["context_mode"], "from_message")
        self.assertEqual(p_from["anchor_message_id"], 505)
        self.assertEqual(p_from["from_id"], "human")
        self.assertTrue(p_from["notify_bots"])
        self.assertTrue(p_from["post_source_notice"])

        p_r5 = res["payloadRecent5"]
        self.assertEqual(len(p_r5["title"]), 120)
        self.assertEqual(p_r5["context_mode"], "recent")
        self.assertEqual(p_r5["recent_count"], 5)
        self.assertFalse(p_r5["notify_bots"])
        self.assertFalse(p_r5["post_source_notice"])

        p_none = res["payloadNone"]
        self.assertNotIn("title", p_none)
        self.assertEqual(p_none["context_mode"], "none")
        self.assertEqual(p_none["recent_count"], 0)

    def test_header_visibility_across_rooms_and_ko_en_i18n_zero_hangul_in_en(self) -> None:
        hdr_start = self.html.index("function syncMessengerHeaderActions(")
        hdr_end = self.html.index("function renderMessengerMain(", hdr_start)
        hdr_src = self.html[hdr_start:hdr_end]

        lang_start = self.html.index("function applyStaticLang()")
        lang_end = self.html.index("function applyTheme(", lang_start)
        lang_src = self.html[lang_start:lang_end]

        res = _run_node_json(
            r"""
function makeEl(id, initialText = '') {
 const attrs = {};
 const children = {};
 let directWrites = 0;
 let _txt = initialText;
 const obj = {
  id,
  hidden: false,
  title: '',
  placeholder: '',
  attrs,
  get directWrites() { return directWrites; },
  get textContent() { return _txt; },
  set textContent(v) { directWrites += 1; _txt = String(v); },
  setAttribute(k, v) { attrs[k] = String(v); },
  getAttribute(k) { return attrs[k] || ''; },
  classList: { toggle() {} },
  querySelector(sel) { return children[sel] || null; },
  querySelectorAll() { return []; },
  _children: children,
 };
 return obj;
}
const byId = {};
const bySel = {};
const register = (id, initTxt = '', subSel = null) => {
 const el = makeEl(id, initTxt);
 byId[id] = el;
 bySel['#' + id] = el;
 if (subSel) {
  const sub = makeEl(id + subSel, initTxt);
  el._children[subSel] = sub;
  bySel['#' + id + ' ' + subSel] = sub;
 }
 return el;
};

register('ktmSplitTopicBtn', '주제 분리', '.ktm-btn-lbl');
register('ktmDeleteRoomBtn', '방 삭제', '.ktm-btn-lbl');
register('ktmInviteBtn', '멤버 편집', '.ktm-btn-lbl');
register('ktmTaskBoardBtn', '업무', '.ktm-btn-lbl');
register('ktmAutoReadBtn', '자동읽기', '.ktm-btn-lbl');
register('ktmSummarizeBtn', '의견 정리', '.ktm-btn-lbl');
register('ktmNotifyBtn', '알림', '.ktm-btn-lbl');
register('ktmCallBtn', '통화', '.ktm-btn-lbl');
register('ktmMuteBtn', '일시정지', '.ktm-btn-lbl');
register('splitTopicDialogTitle', '대화 → 업무 주제로 분리', '.kub-lbl');
for (const [id, init] of [
 ['splitTopicDialogDesc', '설명'],
 ['splitTopicCloseX', '×'],
 ['splitTopicTitleLbl', '제목'],
 ['splitTopicTitleInput', ''],
 ['splitTopicScopeLbl', '맥락'],
 ['splitTopicScopeFromMsg', '이 메시지부터'],
 ['splitTopicScopeRecent5', '최근 5건'],
 ['splitTopicScopeRecent10', '최근 10건'],
 ['splitTopicScopeRecent20', '최근 20건'],
 ['splitTopicScopeNone', '맥락 없이'],
 ['splitTopicPreviewHead', '가져갈 대화 0건'],
 ['splitTopicAssigneesLbl', '담당 봇 선택'],
 ['splitTopicAssigneeHint', '안내'],
 ['splitTopicNotifyBotsLbl', '전달'],
 ['splitTopicPostNoticeLbl', '안내 남기기'],
 ['splitTopicCancelBtn', '취소'],
 ['splitTopicSubmitBtn', '주제방으로 분리'],
]) register(id, init);
byId.viewFilters = makeEl('viewFilters');

const document = {
 documentElement: { lang: 'ko' },
 getElementById(id) { return byId[id] || null; },
 querySelector(sel) { return bySel[sel] || null; },
 querySelectorAll() { return []; },
};
const $ = id => byId[id] || null;
let lang = 'ko';
let paused = false, boardOpen = false, inspectorCollapsed = true, selected = '', registerKind = 'service', ktmReplyTo = null;
const I18N = {};
const t = (ko, en) => (lang === 'ko' ? ko : en);
const setKtmBtnLabel = (btn, val) => { const lbl = btn && btn.querySelector('.ktm-btn-lbl'); if (lbl) lbl.textContent = val; };
const setKtmBtnIconSwap = () => {};
const setKubSlotIcon = () => {};
const syncAutoReadBtnUi = () => {};
const isHuman = () => false;
const isNotifyMuted = () => false;
const isMuted = () => false;
const peerLabel = p => p.alias;
const taskStatusLabel = () => '진행 중';
const voiceCallState = { active: false, peerId: '' };
const resolveLangToggleMeta = l => ({ label: l === 'ko' ? 'EN' : '한', ariaLabel: 'Switch language' });
const setRegisterKind = () => {};
const syncGithubStarUi = () => {};
const renderMcpFormatTabLabels = () => {};
const syncMcpCopyButton = () => {};
const renderTokenDialogMeta = () => {};
const renderTelephonyPeerOptions = () => {};
const renderTelephonyIfOpen = () => {};
const renderLinkSafetyIfOpen = () => {};
const syncThemeButton = () => {};
const renderInstallWizard = () => {};
const renderServiceGuideIfOpen = () => {};
const renderOnboardingIfOpen = () => {};
const renderMcpDialogIfOpen = () => {};
const renderPeerUpdateIfOpen = () => {};
"""
            + "\n"
            + hdr_src
            + "\n"
            + lang_src
            + r"""
const vis = {};
const cases = [
 ['direct', { id: 'direct:b1', type: 'direct', isTaskRoom: false }, { id: 'b1', alias: 'B1' }, false, false],
 ['group', { id: 'grp:1', type: 'group', isTaskRoom: false }, null, false, false],
 ['all', { id: 'all', type: 'all', isTaskRoom: false }, null, false, false],
 ['peer_pair', { id: 'peer:a:b', type: 'peer_pair', isTaskRoom: false }, null, false, true],
 ['task_room', { id: 'task:7', type: 'group', isTaskRoom: true, taskId: 7, task: { status: 'in_progress' } }, null, false, false],
 ['history', { id: 'history', type: 'history', isTaskRoom: false }, null, true, false],
];
for (const [name, cfg, dp, isH, isPP] of cases) {
 syncMessengerHeaderActions(cfg, dp, isH, isPP);
 vis[name] = byId.ktmSplitTopicBtn.hidden;
}

lang = 'en';
applyStaticLang();
const enStrings = [
 bySel['#ktmSplitTopicBtn .ktm-btn-lbl'].textContent,
 byId.ktmSplitTopicBtn.getAttribute('aria-label'),
 byId.ktmSplitTopicBtn.title,
 bySel['#splitTopicDialogTitle .kub-lbl'].textContent,
 byId.splitTopicDialogDesc.textContent,
 byId.splitTopicCloseX.getAttribute('aria-label'),
 byId.splitTopicTitleLbl.textContent,
 byId.splitTopicTitleInput.placeholder,
 byId.splitTopicScopeLbl.textContent,
 byId.splitTopicScopeFromMsg.textContent,
 byId.splitTopicScopeRecent5.textContent,
 byId.splitTopicScopeRecent10.textContent,
 byId.splitTopicScopeRecent20.textContent,
 byId.splitTopicScopeNone.textContent,
 byId.splitTopicPreviewHead.textContent,
 byId.splitTopicAssigneesLbl.textContent,
 byId.splitTopicAssigneeHint.textContent,
 byId.splitTopicNotifyBotsLbl.textContent,
 byId.splitTopicPostNoticeLbl.textContent,
 byId.splitTopicCancelBtn.textContent,
 byId.splitTopicSubmitBtn.textContent,
];

lang = 'ko';
applyStaticLang();
const koSplitBtnLbl = bySel['#ktmSplitTopicBtn .ktm-btn-lbl'].textContent;
const koSubmitLbl = byId.splitTopicSubmitBtn.textContent;

console.log(JSON.stringify({
 vis,
 directBtnWrites: byId.ktmSplitTopicBtn.directWrites,
 enStrings,
 koSplitBtnLbl,
 koSubmitLbl,
}));
"""
        )

        self.assertFalse(res["vis"]["direct"])
        self.assertFalse(res["vis"]["group"])
        self.assertFalse(res["vis"]["all"])
        self.assertFalse(res["vis"]["peer_pair"])
        self.assertTrue(res["vis"]["task_room"])
        self.assertTrue(res["vis"]["history"])
        self.assertEqual(res["directBtnWrites"], 0, "#ktmSplitTopicBtn must never receive direct textContent overwrite")

        for s in res["enStrings"]:
            self.assertTrue(s.strip(), "EN localized string must not be empty")
            self.assertIsNone(HANGUL_RE.search(s), f"Hangul leaked in EN string: {s!r}")

        self.assertEqual(res["koSplitBtnLbl"], "주제 분리")
        self.assertEqual(res["koSubmitLbl"], "주제방으로 분리")

    def test_modal_open_preview_submit_error_and_success_flow_in_node(self) -> None:
        title_helper_start = self.html.index("function extractTaskTitleFromMessage(")
        title_helper_end = self.html.index("function filterBoardTasks(", title_helper_start)
        title_helper_src = self.html[title_helper_start:title_helper_end]

        split_start = self.html.index("// --- Topic Split Pure Helpers ---")
        split_end = self.html.index("$('taskForm').addEventListener('submit'", split_start)
        split_src = self.html[split_start:split_end]

        res = _run_node_json(
            r"""
function makeEl(tag, className = '', txt = '') {
 const attrs = {};
 const classes = new Set(className ? className.split(/\s+/).filter(Boolean) : []);
 const listeners = {};
 const children = [];
 let _txt = txt;
 const node = {
  tagName: tag.toUpperCase(),
  type: '',
  value: '',
  checked: false,
  disabled: false,
  hidden: false,
  open: false,
  isConnected: true,
  dataset: {},
  children,
  attrs,
  tabIndex: 0,
  focused: 0,
  selectedCount: 0,
  get textContent() { return _txt; },
  set textContent(v) { _txt = String(v); },
  setAttribute(k, v) { attrs[k] = String(v); if (k.startsWith('data-')) this.dataset[k.slice(5).replace(/-([a-z])/g, (_, c) => c.toUpperCase())] = String(v); },
  getAttribute(k) { return k in attrs ? attrs[k] : null; },
  removeAttribute(k) { delete attrs[k]; },
  classList: {
   toggle(c, f) { const on = f === undefined ? !classes.has(c) : Boolean(f); if (on) classes.add(c); else classes.delete(c); },
   contains(c) { return classes.has(c); },
  },
  append(...cs) { children.push(...cs); },
  replaceChildren(...cs) { children.length = 0; children.push(...cs); },
  addEventListener(ev, fn) { (listeners[ev] ||= []).push(fn); },
  async dispatch(ev, payload = {}) {
   for (const fn of (listeners[ev] || [])) await fn(payload);
  },
  querySelectorAll(sel) {
   const out = [];
   const walk = arr => {
    for (const c of arr) {
     if (sel.startsWith('.') && c.classList && c.classList.contains(sel.slice(1))) out.push(c);
     if (c.children) walk(c.children);
    }
   };
   walk(children);
   return out;
  },
  showModal() { this.open = true; },
  close() { this.open = false; for (const fn of (listeners.close || [])) fn({}); },
  focus() { this.focused += 1; },
  select() { this.selectedCount += 1; },
 };
 return node;
}

const byId = {};
const reg = (id, tag = 'div', cls = '') => { const n = makeEl(tag, cls); n.id = id; byId[id] = n; return n; };
reg('splitTopicDialog', 'dialog');
reg('splitTopicForm', 'form');
reg('splitTopicCloseX', 'button');
reg('splitTopicCancelBtn', 'button');
reg('splitTopicSubmitBtn', 'button');
reg('splitTopicTitleInput', 'input');
reg('splitTopicScopeBar', 'div');
for (const [id, scope] of [
 ['splitTopicScopeFromMsg', 'from_message'],
 ['splitTopicScopeRecent5', 'recent_5'],
 ['splitTopicScopeRecent10', 'recent_10'],
 ['splitTopicScopeRecent20', 'recent_20'],
 ['splitTopicScopeNone', 'none'],
]) {
 const b = reg(id, 'button', 'split-topic-scope-btn');
 b.dataset.scope = scope;
 byId.splitTopicScopeBar.append(b);
}
reg('splitTopicPreview', 'div');
reg('splitTopicPreviewHead', 'div');
reg('splitTopicPreviewList', 'ul');
reg('splitTopicAssignees', 'div');
reg('splitTopicAssigneeHint', 'p');
const cbNotify = reg('splitTopicNotifyBots', 'input'); cbNotify.checked = true;
const cbNotice = reg('splitTopicPostNotice', 'input'); cbNotice.checked = true;
reg('splitTopicError', 'div');
const headerTrigger = reg('ktmSplitTopicBtn', 'button');

const document = {
 activeElement: headerTrigger,
 createElement(tag) { return makeEl(tag); },
};
const $ = id => byId[id] || null;
const el = (tag, cls, txt) => makeEl(tag, cls, txt || '');
let lang = 'ko';
const t = (ko, en) => (lang === 'ko' ? ko : en);
const text = v => (v == null ? '' : String(v));
const clipText = (v, max) => { const s = text(v); return s.length > max ? s.slice(0, max - 1) + '…' : s; };
let lastStatus = {};
const status = (id, msg) => { lastStatus[id] = msg; if (byId[id]) { byId[id].textContent = msg; byId[id].hidden = !msg; } };
const activeRoomId = 'direct:botA';
const bots = [{ id: 'botA', alias: 'Alpha', online: true }, { id: 'botB', alias: 'Beta', online: false }];
const botPeers = () => bots;
const online = b => Boolean(b.online);
const peerLabel = b => b.alias;
const displayName = id => (bots.find(b => b.id === id)?.alias || id);
const mePeer = () => ({ id: 'human', alias: 'Me' });
const taskIdFromRoomId = rid => { const m = /^task:(\d+)$/.exec(String(rid || '')); return m ? Number(m[1]) : null; };
const roomConfig = rid => ({ id: rid, type: 'direct', isTaskRoom: false, members: ['botA'], sendTargets: ['botA'] });
const sampleMsgs = [
 { id: 10, fromId: 'human', fromMe: true, text: '첫 번째 논의' },
 { id: 11, fromId: 'botA', fromMe: false, text: '원인 파악 완료' },
 { id: 12, fromId: 'human', fromMe: true, text: '로그인 토큰 갱신 버그 수정해줘' },
 { id: 13, fromId: 'botA', fromMe: false, text: '네, 수정 시작할게요' },
];
const messengerMessagePool = () => sampleMsgs;
const buildRoomIndex = list => ({ sorted: list, map: new Map() });
const roomRawMessages = () => sampleMsgs;
const groupRoomTimeline = raw => raw;

let apiCalls = [];
let apiFailNext = false;
const api = async (url, opts) => {
 apiCalls.push({ url, body: JSON.parse(opts.body) });
 if (apiFailNext) throw new Error('Simulated hub error');
 return { ok: true, task: { id: 77, title: '로그인 토큰 갱신 버그 수정해줘' }, room: { id: 'task:77' } };
};
let refreshCount = 0;
const refresh = async () => { refreshCount += 1; };
let openedRooms = [];
const openMessengerRoom = (rid, opts) => { openedRooms.push({ rid, opts }); };
let toasts = [];
const showToast = (msg, kind) => { toasts.push({ msg, kind }); };
"""
            + "\n"
            + title_helper_src
            + "\n"
            + split_src
            + r"""
(async () => {
 // 1. Open from header
 openSplitTopicDialog({ roomId: 'direct:botA', triggerEl: headerTrigger });
 const headerOpen = {
  open: byId.splitTopicDialog.open,
  fromHidden: byId.splitTopicScopeFromMsg.hidden,
  scope: splitTopicState.scope,
  title: byId.splitTopicTitleInput.value,
  previewHead: byId.splitTopicPreviewHead.textContent,
  previewCount: byId.splitTopicPreviewList.children.length,
  submitDisabled: byId.splitTopicSubmitBtn.disabled,
  assignees: [...splitTopicState.selectedAssignees],
 };

 // Uncheck all bots -> submit disabled + hint visible
 const firstCb = byId.splitTopicAssignees.children[0].children[0];
 firstCb.checked = false;
 await firstCb.dispatch('change', {});
 const zeroBotState = {
  submitDisabled: byId.splitTopicSubmitBtn.disabled,
  hintHidden: byId.splitTopicAssigneeHint.hidden,
 };

 // Cancel restores focus to trigger
 byId.splitTopicDialog.close();
 const focusRestored = headerTrigger.focused;

 // 2. Open from bubble anchor
 openSplitTopicDialog({
  roomId: 'direct:botA',
  anchorMessageId: 12,
  anchorText: '📌 로그인 토큰 갱신 버그 수정해줘',
  triggerEl: headerTrigger,
 });
 const bubbleOpen = {
  fromHidden: byId.splitTopicScopeFromMsg.hidden,
  scope: splitTopicState.scope,
  title: byId.splitTopicTitleInput.value,
  previewHead: byId.splitTopicPreviewHead.textContent,
  previewCount: byId.splitTopicPreviewList.children.length,
 };

 // 3. Submit failure keeps modal open & shows inline error
 apiFailNext = true;
 await byId.splitTopicForm.dispatch('submit', { preventDefault() {} });
 const failState = {
  stillOpen: byId.splitTopicDialog.open,
  errorText: byId.splitTopicError.textContent,
  openedCount: openedRooms.length,
 };

 // 4. Submit success closes modal, refreshes, opens task:77, shows toast
 apiFailNext = false;
 await byId.splitTopicForm.dispatch('submit', { preventDefault() {} });
 const okState = {
  closed: !byId.splitTopicDialog.open,
  refreshCount,
  openedRooms,
  toasts,
  lastCall: apiCalls[apiCalls.length - 1],
 };

 console.log(JSON.stringify({ headerOpen, zeroBotState, focusRestored, bubbleOpen, failState, okState }));
})();
"""
        )

        self.assertTrue(res["headerOpen"]["open"])
        self.assertTrue(res["headerOpen"]["fromHidden"])
        self.assertEqual(res["headerOpen"]["scope"], "recent_10")
        self.assertEqual(res["headerOpen"]["title"], "네, 수정 시작할게요")
        self.assertEqual(res["headerOpen"]["previewHead"], "가져갈 대화 4건")
        self.assertEqual(res["headerOpen"]["previewCount"], 4)  # 3 sample rows + "+1 more"
        self.assertFalse(res["headerOpen"]["submitDisabled"])
        self.assertEqual(res["headerOpen"]["assignees"], ["botA"])

        self.assertTrue(res["zeroBotState"]["submitDisabled"])
        self.assertFalse(res["zeroBotState"]["hintHidden"])
        self.assertEqual(res["focusRestored"], 1)

        self.assertFalse(res["bubbleOpen"]["fromHidden"])
        self.assertEqual(res["bubbleOpen"]["scope"], "from_message")
        self.assertEqual(res["bubbleOpen"]["title"], "로그인 토큰 갱신 버그 수정해줘")
        self.assertEqual(res["bubbleOpen"]["previewHead"], "가져갈 대화 2건")
        self.assertEqual(res["bubbleOpen"]["previewCount"], 2)

        self.assertTrue(res["failState"]["stillOpen"])
        self.assertEqual(res["failState"]["errorText"], "Simulated hub error")
        self.assertEqual(res["failState"]["openedCount"], 0)

        self.assertTrue(res["okState"]["closed"])
        self.assertEqual(res["okState"]["refreshCount"], 1)
        self.assertEqual(res["okState"]["openedRooms"], [{"rid": "task:77", "opts": {"explicitJump": True}}])
        self.assertEqual(res["okState"]["lastCall"]["url"], "/api/tasks/split-from-room")
        self.assertEqual(res["okState"]["lastCall"]["body"]["context_mode"], "from_message")
        self.assertEqual(res["okState"]["lastCall"]["body"]["anchor_message_id"], 12)
        self.assertEqual(res["okState"]["lastCall"]["body"]["assignees"], ["botA"])
        self.assertIn("업무 #77", res["okState"]["toasts"][0]["msg"])


HEADER_EMOJI_RE = re.compile(
    "[\U0001F000-\U0001FAFF\u2190-\u21FF\u2300-\u23FF\u2600-\u27BF\u2B00-\u2BFF\uFE0F]"
)
FORBIDDEN_CONFIRM_EMOJIS = (
    "\u2705",
    "\U0001F4CB",
    "\U0001F440",
    "\u26A1",
    "\U0001F4CC",
    "\U0001F500",
    "\u2728",
    "\U0001F4AC",
    "\U0001F680",
    "\u23F3",
    "\u00d7",
)


def _slice(html: str, start_marker: str, end_marker: str) -> str:
    start = html.index(start_marker)
    end = html.index(end_marker, start) + len(end_marker)
    return html[start:end]


def _slice_until(html: str, start_marker: str, end_marker: str) -> str:
    start = html.index(start_marker)
    return html[start : html.index(end_marker, start)]


class DashboardTaskReviewControlsStaticTests(unittest.TestCase):
    """Static contract for the 1-tap 완료 확인 button + review status chip."""

    @classmethod
    def setUpClass(cls) -> None:
        cls.html = DASHBOARD_PATH.read_text(encoding="utf-8")
        cls.head_acts_html = cls.html[
            cls.html.index('<div class="ktm-head-acts">') : cls.html.index("</header>", cls.html.index('<div class="ktm-head-acts">'))
        ]
        cls.btn_html = _extract_element_block(
            cls.head_acts_html, '<button type="button" id="ktmConfirmTaskDoneBtn"', "button"
        )
        cls.helpers_src = _slice(
            cls.html,
            "// --- Task Room Review Controls",
            "// --- End Task Room Review Controls ---",
        )
        cls.confirm_fn_src = _slice(
            cls.html, "async function confirmTaskDoneFromHeader() {", "\n}\n// --- End Task Room Review Controls ---"
        )

    def test_confirm_button_contract_kubai_duotone_svg_aria_and_zero_emojis(self) -> None:
        self.assertIn('id="ktmConfirmTaskDoneBtn"', self.head_acts_html)
        self.assertIn("ktm-icon-btn", self.btn_html)
        self.assertIn("hidden", self.btn_html)
        self.assertIn('type="button"', self.btn_html)
        self.assertIn('aria-label="완료 확인"', self.btn_html)
        self.assertIn('title="완료 확인"', self.btn_html)
        # Label span keeps setKtmBtnLabel from overwriting the SVG children
        self.assertIn('<span class="ktm-btn-lbl">완료 확인</span>', self.btn_html)

        for emoji in FORBIDDEN_CONFIRM_EMOJIS:
            with self.subTest(emoji=emoji):
                self.assertNotIn(emoji, self.btn_html)
        self.assertIsNone(HEADER_EMOJI_RE.search(self.btn_html), "Emoji leaked into #ktmConfirmTaskDoneBtn")

        # Kubai duotone SVG contract
        self.assertIn('viewBox="0 0 24 24"', self.btn_html)
        self.assertIn('fill="none"', self.btn_html)
        self.assertIn('stroke="currentColor"', self.btn_html)
        self.assertIn('stroke-width="1.8"', self.btn_html)
        self.assertIn('stroke-linecap="round"', self.btn_html)
        self.assertIn('stroke-linejoin="round"', self.btn_html)
        self.assertIn('class="ktm-ico-duo"', self.btn_html)
        self.assertRegex(
            self.btn_html,
            r'class="ktm-ico-duo"[^>]*fill="currentColor"[^>]*fill-opacity="0\.14"[^>]*stroke="none"',
        )
        self.assertNotRegex(self.btn_html, r'\b(?:fill|stroke)\s*=\s*"#[0-9a-fA-F]+"')

        # Existing header button order (invite < split < delete) must stay intact and the new button
        # must live inside the same .ktm-head-acts container.
        invite_idx = self.head_acts_html.index('id="ktmInviteBtn"')
        split_idx = self.head_acts_html.index('id="ktmSplitTopicBtn"')
        delete_idx = self.head_acts_html.index('id="ktmDeleteRoomBtn"')
        confirm_idx = self.head_acts_html.index('id="ktmConfirmTaskDoneBtn"')
        self.assertLess(invite_idx, split_idx)
        self.assertLess(split_idx, delete_idx)
        self.assertLess(confirm_idx, delete_idx)

    def test_confirm_button_wires_patch_tasks_status_done_without_html_writers(self) -> None:
        self.assertIn("'/api/tasks/' + taskId", self.confirm_fn_src)
        self.assertIn("method: 'PATCH'", self.confirm_fn_src)
        self.assertIn("JSON.stringify({ status: 'done' })", self.confirm_fn_src)
        self.assertIn("await refresh()", self.confirm_fn_src)
        # Auto-hide only when the preference is ON, using the existing helper
        self.assertIn("hiddenTaskRoomPrefs.auto_hide_completed === true", self.confirm_fn_src)
        self.assertIn("hideCompletedTaskRoom(roomId)", self.confirm_fn_src)

        click_block = _slice_until(
            self.html, "if ($('ktmConfirmTaskDoneBtn')) {", "$('ktmDeleteRoomBtn').addEventListener"
        )
        self.assertIn("$('ktmConfirmTaskDoneBtn').addEventListener('click'", click_block)
        self.assertIn("confirmTaskDoneFromHeader()", click_block)

        for forbidden in ("innerHTML", "outerHTML", "insertAdjacentHTML"):
            with self.subTest(forbidden=forbidden):
                self.assertNotIn(forbidden, self.btn_html)
                self.assertNotIn(forbidden, self.helpers_src)

    def test_helper_is_standalone_and_called_with_one_short_line(self) -> None:
        helper_def = self.html.index("function syncTaskHeaderReviewControls(roomId) {")
        render_def = self.html.index("function renderMessengerMain(")
        hdr_def = self.html.index("function syncMessengerHeaderActions(")
        self.assertLess(helper_def, render_def)
        self.assertLess(hdr_def, render_def)

        # renderMessengerMain keeps its 8000-char compactness guard: no inline confirm/chip rendering
        rm_block = self.html[render_def : render_def + 8000]
        self.assertNotIn("ktmConfirmTaskDoneBtn", rm_block)
        self.assertNotIn("data-task-status-chip", rm_block)

        # Exactly one ≤120-char call site line inside syncMessengerHeaderActions
        hdr_src = self.html[hdr_def:render_def]
        call_lines = [ln for ln in hdr_src.splitlines() if "syncTaskHeaderReviewControls(" in ln]
        self.assertEqual(len(call_lines), 1)
        self.assertLessEqual(len(call_lines[0].strip()), 120)
        self.assertIn("if (typeof syncTaskHeaderReviewControls === 'function')", call_lines[0])

    def test_header_chip_and_sidebar_badge_use_safe_text_dom_writers(self) -> None:
        self.assertIn("document.createElement('span')", self.helpers_src)
        self.assertIn("chip.textContent = taskRoomStatusLabel(status);", self.helpers_src)
        self.assertIn("chips.querySelector('[data-task-status-chip=\"1\"]')", self.helpers_src)
        self.assertIn("chip.setAttribute('data-task-status-chip', '1');", self.helpers_src)
        # Chip labels (KO + EN) with zero forbidden emojis
        for label in (
            "t('확인 대기', 'Review')",
            "t('진행 중', 'In progress')",
            "t('완료', 'Done')",
            "t('대기', 'Queued')",
        ):
            with self.subTest(chip_label=label):
                self.assertIn(label, self.helpers_src)
        label_src = _slice_until(self.html, "function taskRoomStatusLabel(status) {", "function removeTaskStatusChip()")
        for emoji in FORBIDDEN_CONFIRM_EMOJIS:
            with self.subTest(chip_label_emoji=emoji):
                self.assertNotIn(emoji, label_src)

        # Sidebar task room row shows a concise text badge (amber st-review styling) via the same helper
        self.assertIn(
            "const sb = el('span','ktm-task-st-badge st-' + text(cfg.task.status || 'queued'), taskRoomStatusLabel(cfg.task.status));",
            self.html,
        )
        self.assertIn(".ktm-task-st-badge.st-review{background:var(--wait-bg)", self.html)

        # i18n wiring for the new header button
        self.assertIn("setTxt('#ktmConfirmTaskDoneBtn .ktm-btn-lbl', '완료 확인', 'Confirm done');", self.html)
        self.assertIn("setAria('ktmConfirmTaskDoneBtn', '완료 확인', 'Confirm done');", self.html)
        self.assertIn("setTitle('ktmConfirmTaskDoneBtn', '완료 확인', 'Confirm done');", self.html)


class DashboardTaskReviewControlsBehavioralTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.html = DASHBOARD_PATH.read_text(encoding="utf-8")

    def test_is_completed_task_room_never_treats_review_as_completed(self) -> None:
        room_id_src = _slice(self.html, "function isTaskRoomId(roomId) {", "\n}\n")
        completed_src = _slice_until(
            self.html, "function isCompletedTaskRoom(roomOrCfg) {", "function isTaskRoomHiddenInSidebar("
        )

        res = _run_node_json(
            r"""
const text = v => (v == null ? '' : String(v));
const TASKS = {
 'task:5': { id: 5, status: 'review' },
 'task:6': { id: 6, status: 'done' },
 'task:7': { id: 7, status: 'completed' },
 'task:8': { id: 8, status: 'in_progress' },
};
const taskForRoomId = rid => TASKS[rid] || null;
"""
            + "\n"
            + room_id_src
            + "\n"
            + completed_src
            + r"""
const res = {
 reviewObj: isCompletedTaskRoom({ id: 'task:1', task: { status: 'review' } }),
 doneObj: isCompletedTaskRoom({ id: 'task:1', task: { status: 'done' } }),
 completedObj: isCompletedTaskRoom({ id: 'task:1', task: { status: 'completed' } }),
 inProgressObj: isCompletedTaskRoom({ id: 'task:1', task: { status: 'in_progress' } }),
 reviewId: isCompletedTaskRoom('task:5'),
 doneId: isCompletedTaskRoom('task:6'),
 completedId: isCompletedTaskRoom('task:7'),
 inProgressId: isCompletedTaskRoom('task:8'),
 nonTaskRoom: isCompletedTaskRoom('grp:1'),
 nullRoom: isCompletedTaskRoom(null),
};
console.log(JSON.stringify(res));
"""
        )

        self.assertFalse(res["reviewObj"], "review must never be treated as completed/hidden")
        self.assertFalse(res["reviewId"], "review room id must never be auto-hidden")
        self.assertTrue(res["doneObj"])
        self.assertTrue(res["completedObj"])
        self.assertTrue(res["doneId"])
        self.assertTrue(res["completedId"])
        self.assertFalse(res["inProgressObj"])
        self.assertFalse(res["inProgressId"])
        self.assertFalse(res["nonTaskRoom"])
        self.assertFalse(res["nullRoom"])

    def test_header_confirm_visibility_chip_labels_and_confirm_flow_in_node(self) -> None:
        helpers_src = _slice(
            self.html,
            "// --- Task Room Review Controls",
            "// --- End Task Room Review Controls ---",
        )

        res = _run_node_json(
            r"""
function makeNode(tag) {
 const attrs = {};
 const classes = new Set();
 const children = [];
 let txt = '';
 const node = {
  tagName: tag.toUpperCase(),
  children,
  parentNode: null,
  hidden: false,
  disabled: false,
  title: '',
  dataset: {},
  setAttribute(k, v) {
   attrs[k] = String(v);
   if (k === 'class') {
    classes.clear();
    String(v).split(/\s+/).filter(Boolean).forEach(c => classes.add(c));
   }
  },
  getAttribute(k) { return k in attrs ? attrs[k] : null; },
  removeAttribute(k) { delete attrs[k]; },
  classList: {
   add(c) { classes.add(c); },
   remove(c) { classes.delete(c); },
   contains(c) { return classes.has(c); },
   toggle(c, f) { const on = f === undefined ? !classes.has(c) : Boolean(f); if (on) classes.add(c); else classes.delete(c); return on; },
  },
  get className() { return [...classes].join(' '); },
  set className(v) { attrs.class = String(v); classes.clear(); String(v).split(/\s+/).filter(Boolean).forEach(c => classes.add(c)); },
  get textContent() { return txt; },
  set textContent(v) { txt = String(v); },
  append(...ns) { for (const n of ns) { n.parentNode = node; children.push(n); } },
  remove() {
   if (node.parentNode) {
    const i = node.parentNode.children.indexOf(node);
    if (i >= 0) node.parentNode.children.splice(i, 1);
    node.parentNode = null;
   }
  },
  querySelector(sel) {
   const matches = n => {
    if (sel.startsWith('.')) return n.classList.contains(sel.slice(1));
    const m = /^\[([a-z-]+)="([^"]*)"\]$/.exec(sel);
    if (m) return n.getAttribute(m[1]) === m[2];
    return false;
   };
   const walk = arr => {
    for (const c of arr) {
     if (matches(c)) return c;
     const found = walk(c.children || []);
     if (found) return found;
    }
    return null;
   };
   return walk(children);
  },
 };
 return node;
}

const TASK_ID = 0;
const ROOMS = {
 'task:7': { id: 'task:7', type: 'group', isTaskRoom: true, taskId: 7, task: { id: 7, status: 'review' } },
 'task:8': { id: 'task:8', type: 'group', isTaskRoom: true, taskId: 8, task: { id: 8, status: 'in_progress' } },
 'task:9': { id: 'task:9', type: 'group', isTaskRoom: true, taskId: 9, task: { id: 9, status: 'done' } },
 'grp:1': { id: 'grp:1', type: 'group', isTaskRoom: false },
};
const roomConfig = rid => ROOMS[rid] || { id: rid, type: 'group', isTaskRoom: false };
const isTaskRoomId = rid => typeof rid === 'string' && rid.startsWith('task:');
const taskIdFromRoomId = rid => {
 if (!isTaskRoomId(rid)) return null;
 const id = Number(rid.slice(5));
 return Number.isInteger(id) && id > 0 ? id : null;
};
const taskForRoomId = rid => { const c = ROOMS[rid]; return (c && c.task) || null; };
const isCompletedTaskRoom = rid => { const c = ROOMS[rid]; return Boolean(c && c.task && (c.task.status === 'done' || c.task.status === 'completed')); };
const num = v => (Number.isFinite(Number(v)) ? Math.max(0, Number(v)) : 0);
const text = v => (v == null ? '' : String(v));
let lang = 'ko';
const t = (ko, en) => (lang === 'ko' ? ko : en);
let activeRoomId = 'task:7';
const setKtmBtnLabel = (btn, label) => { if (!btn) return; const lbl = btn.querySelector('.ktm-btn-lbl'); if (lbl) lbl.textContent = label; };

const chips = makeNode('div');
const confirmBtn = makeNode('button');
const confirmLbl = makeNode('span');
confirmLbl.className = 'ktm-btn-lbl';
confirmBtn.append(confirmLbl);
const byId = { ktmChips: chips, ktmConfirmTaskDoneBtn: confirmBtn };
const document = { createElement: tag => makeNode(tag) };
const $ = id => byId[id] || null;

let hiddenTaskRoomPrefs = { auto_hide_completed: false, hidden_room_ids: [] };
let apiCalls = [];
const api = async (url, opts) => {
 const tid = Number(url.split('/').pop());
 apiCalls.push({ url, method: opts && opts.method, body: JSON.parse(opts.body) });
 if (ROOMS['task:' + tid] && ROOMS['task:' + tid].task) ROOMS['task:' + tid].task.status = 'done';
 return { ok: true };
};
let refreshCount = 0;
const refresh = async () => { refreshCount += 1; };
let hiddenCalls = [];
const hideCompletedTaskRoom = rid => { hiddenCalls.push(rid); };
let toasts = [];
const showToast = (msg, kind) => { toasts.push({ msg, kind }); };
"""
            + "\n"
            + helpers_src
            + r"""
const out = {};
function snapshot() {
 const chip = chips.querySelector('[data-task-status-chip="1"]');
 return {
  confirmHidden: confirmBtn.hidden,
  confirmClass: confirmBtn.className,
  confirmTaskId: confirmBtn.dataset.taskId,
  confirmAria: confirmBtn.getAttribute('aria-label'),
  confirmTitle: confirmBtn.title,
  confirmLbl: confirmLbl.textContent,
  chipCount: chips.children.length,
  chipText: chip ? chip.textContent : null,
  chipClass: chip ? chip.className : null,
  chipAria: chip ? chip.getAttribute('aria-label') : null,
  chipFlag: chip ? chip.getAttribute('data-task-status-chip') : null,
 };
}
(async () => {
 syncTaskHeaderReviewControls('task:7');
 out.review = snapshot();
 syncTaskHeaderReviewControls('task:7');
 out.reviewAgain = snapshot();
 syncTaskHeaderReviewControls('task:8');
 out.inProgress = snapshot();
 syncTaskHeaderReviewControls('task:9');
 out.done = snapshot();
 syncTaskHeaderReviewControls('grp:1');
 out.nonTask = snapshot();

 syncTaskHeaderReviewControls('task:7');
 lang = 'en';
 syncTaskHeaderReviewControls('task:7');
 out.en = snapshot();
 lang = 'ko';
 syncTaskHeaderReviewControls('task:7');
 out.ko = snapshot();

 // 1-tap 완료 확인 (auto-hide OFF)
 apiCalls = []; refreshCount = 0; hiddenCalls = []; toasts = [];
 hiddenTaskRoomPrefs = { auto_hide_completed: false, hidden_room_ids: [] };
 await confirmTaskDoneFromHeader();
 out.confirmRun = {
  apiCalls: apiCalls.slice(),
  refreshCount,
  hiddenCalls: hiddenCalls.slice(),
  toasts: toasts.slice(),
  after: snapshot(),
 };

 // 1-tap 완료 확인 (auto-hide ON)
 ROOMS['task:8'].task.status = 'in_progress';
 apiCalls = []; refreshCount = 0; hiddenCalls = []; toasts = [];
 hiddenTaskRoomPrefs = { auto_hide_completed: true, hidden_room_ids: [] };
 syncTaskHeaderReviewControls('task:8');
 await confirmTaskDoneFromHeader();
 out.confirmAutoHideRun = {
  apiCalls: apiCalls.slice(),
  hiddenCalls: hiddenCalls.slice(),
  toasts: toasts.slice(),
  after: snapshot(),
 };

 console.log(JSON.stringify(out));
})();
"""
        )

        # review task room -> confirm visible with subtle highlight, amber review chip
        self.assertFalse(res["review"]["confirmHidden"])
        self.assertIn("is-review", res["review"]["confirmClass"].split())
        self.assertEqual(res["review"]["confirmTaskId"], "7")
        self.assertEqual(res["review"]["confirmAria"], "업무 #7 완료 확인")
        self.assertEqual(res["review"]["confirmLbl"], "완료 확인")
        self.assertEqual(res["review"]["chipCount"], 1)
        self.assertEqual(res["review"]["chipText"], "확인 대기")
        self.assertIn("ktm-chip-task-status", res["review"]["chipClass"].split())
        self.assertIn("st-review", res["review"]["chipClass"].split())
        self.assertEqual(res["review"]["chipFlag"], "1")
        self.assertEqual(res["review"]["chipAria"], "업무 #7 상태: 확인 대기")

        # repeated sync must update in place, never duplicate chips
        self.assertEqual(res["reviewAgain"]["chipCount"], 1)
        self.assertEqual(res["reviewAgain"]["chipText"], "확인 대기")

        # in_progress task room -> confirm visible, no review highlight
        self.assertFalse(res["inProgress"]["confirmHidden"])
        self.assertNotIn("is-review", res["inProgress"]["confirmClass"].split())
        self.assertEqual(res["inProgress"]["chipText"], "진행 중")
        self.assertIn("st-in_progress", res["inProgress"]["chipClass"].split())

        # done task room -> confirm hidden, chip shows 완료
        self.assertTrue(res["done"]["confirmHidden"])
        self.assertEqual(res["done"]["chipText"], "완료")
        self.assertIn("st-done", res["done"]["chipClass"].split())

        # non task room -> confirm hidden and no chip at all
        self.assertTrue(res["nonTask"]["confirmHidden"])
        self.assertEqual(res["nonTask"]["chipCount"], 0)

        # EN localization, zero Hangul leakage
        self.assertEqual(res["en"]["confirmLbl"], "Confirm done")
        self.assertEqual(res["en"]["confirmAria"], "Confirm Task #7 done")
        self.assertEqual(res["en"]["chipText"], "Review")
        self.assertEqual(res["ko"]["chipText"], "확인 대기")
        for value in (
            res["en"]["confirmTitle"],
            res["en"]["chipText"],
            res["en"]["chipAria"],
        ):
            with self.subTest(en_value=value):
                self.assertTrue(value.strip())
                self.assertIsNone(HANGUL_RE.search(value), f"Hangul leaked in EN value: {value!r}")

        # 1-tap confirm with auto-hide OFF: PATCH done + refresh + toast, room stays visible
        self.assertEqual(
            res["confirmRun"]["apiCalls"],
            [{"url": "/api/tasks/7", "method": "PATCH", "body": {"status": "done"}}],
        )
        self.assertEqual(res["confirmRun"]["refreshCount"], 1)
        self.assertEqual(res["confirmRun"]["hiddenCalls"], [])
        self.assertEqual(len(res["confirmRun"]["toasts"]), 1)
        self.assertEqual(res["confirmRun"]["toasts"][0]["kind"], "success")
        self.assertIn("#7", res["confirmRun"]["toasts"][0]["msg"])
        self.assertTrue(res["confirmRun"]["after"]["confirmHidden"])
        self.assertEqual(res["confirmRun"]["after"]["chipText"], "완료")
        self.assertNotIn("is-review", res["confirmRun"]["after"]["confirmClass"].split())

        # 1-tap confirm with auto-hide ON: hides the confirmed-done room cleanly
        self.assertEqual(
            res["confirmAutoHideRun"]["apiCalls"],
            [{"url": "/api/tasks/8", "method": "PATCH", "body": {"status": "done"}}],
        )
        self.assertEqual(res["confirmAutoHideRun"]["hiddenCalls"], ["task:8"])
        self.assertEqual(res["confirmAutoHideRun"]["toasts"], [])
        self.assertTrue(res["confirmAutoHideRun"]["after"]["confirmHidden"])


if __name__ == "__main__":
    unittest.main()
