"""Structured HubBot report card + document-style chat layout (web dashboard).

Guards the shared `hubbot-card` contract in `dashboard.html`:

1. `parseHubBotReportCard(rawText)` — Path A explicit ```hubbot-card``` JSON fence and
   Path B deterministic markdown auto-parser (task rows, warning callout, [선택지] choices).
2. `renderHubBotReportCard(spec, handlers)` — zero-`innerHTML` DOM renderer built with
   `document.createElement` / `textContent` / `createElementNS` only.
3. `.hrc-*` / `.msg-doc-*` CSS strictly BEFORE the R6 and Global Kubai markers, plus the
   clean neutral document canvas, sky-blue user bubble, 1-line amber alert strip and the
   clean working bar.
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

CARD_START = "// --- HubBot report card parser & renderer (start) ---"
CARD_END = "// --- HubBot report card parser & renderer (end) ---"
CQT_START = "// --- Chat quick tools popover (bell) + header online badge (start) ---"
CQT_END = "// --- Chat quick tools popover (bell) + header online badge (end) ---"
CSS_MARKER = "/* --- Chat document cards:"
CQT_CSS_MARKER = "/* --- Chat quick tools: bell popover (needs-you + 4x2 grid)"
KUB_MARKER = "/* --- Global Kubai Duotone Icons & Unified Menus/Tabs --- */"
R6_10_MARKER = "/* --- R6-10 UX Polish:"
R6_MARKER = "/* --- Onboarding R6 (#155-#164):"
BETTER_UI_MARKER = "/* better-ui concentric radius & smooth surfaces */"

FORBIDDEN_DOM_WRITERS = ("innerHTML", "outerHTML", "insertAdjacentHTML", "document.write", "eval(", "new Function")

QUICK_TOOL_LABELS = (
    "앱·모듈",
    "설정·제어",
    "검색",
    "담당자",
    "음성 통화",
    "소리·스피커",
    "새로고침",
    "더보기",
)
EMOJI_RE = re.compile("[\U0001F300-\U0001FAFF\u2600-\u27BF\uFE0F]")

SCREENSHOT_SAMPLE = """📊 업무 배분 점검 결과

- #6 대시보드 카드 — 진행 중 · 지수
- #31 문서 정리 — 리뷰 중
- #33 배포 점검 — 대기 중

⚠️ 문제점: #33 업무의 담당자가 비어 있습니다.

[선택지]
- 담당자 배정하기
- 지금은 넘어가기"""

EXPLICIT_CARD = {
    "title": "업무 배분 점검 결과",
    "subtitle": "총 3건",
    "items": [
        {"id": 6, "title": "대시보드 카드", "meta": "지수", "badge": "진행 중", "tone": "info"},
        {"id": 31, "title": "문서 정리", "meta": "", "badge": "리뷰 중", "tone": "review"},
        {"id": 33, "title": "배포 점검", "meta": "", "badge": "대기 중", "tone": "neutral"},
    ],
    "callout": {"tone": "warn", "title": "문제점", "body": "#33 업무의 담당자가 비어 있습니다."},
    "actions": [
        {"label": "담당자 배정하기", "prompt": "#33 담당자 배정", "action": "send", "primary": True},
        {"label": "지금은 넘어가기", "prompt": "지금은 넘어가기", "action": "send", "primary": False},
    ],
}

NESTED_CARD_3386 = {
    "title": "해커톤 진행 여부 — 현재 상태",
    "subtitle": "업무 #6 · 담당: 헌터 (OpenBot-Mac) · 상태: in_progress",
    "items": [
        "✅ 헌터가 온라인 상태이고 작업중(working)으로 표시됨",
        "⏳ 그런데 방금 헌터에게 상태 보고를 요청했고 아직 답이 없음",
        "⚠️ 마지막 응답이 12분 전이라 실제 진행 여부는 아직 미확인",
        "📌 업무 #6 은 in_progress 상태로 남아 있음",
    ],
    "callout": "결론: '진행 중'으로 등록은 되어 있으나 실제 진행 여부는 확인되지 않았습니다.",
    "actions": [],
}

NESTED_PROSE_BEFORE = "지난번 요청 확인했습니다. 업무 #6 상태를 다시 봤습니다."
NESTED_PROSE_AFTER = "정리하면 위와 같습니다. 추가 확인이 필요하면 말씀해 주세요."
NESTED_CALLOUT_BODY = "'진행 중'으로 등록은 되어 있으나 실제 진행 여부는 확인되지 않았습니다."
NESTED_ITEM_TITLES = [
    "헌터가 온라인 상태이고 작업중(working)으로 표시됨",
    "그런데 방금 헌터에게 상태 보고를 요청했고 아직 답이 없음",
    "마지막 응답이 12분 전이라 실제 진행 여부는 아직 미확인",
    "업무 #6 은 in_progress 상태로 남아 있음",
]

# EXACT `#3386` live reply (`zai/glm-5.3`): a `hubbot-card` fence wrapped in an
# extra ``` fence, plain-string `items[]`, plain-string `callout`, chat prose
# before and after. It used to leak raw JSON code blocks into the chat room.
NESTED_MESSAGE_3386 = (
    NESTED_PROSE_BEFORE
    + "\n```\n```hubbot-card\n"
    + json.dumps(NESTED_CARD_3386, ensure_ascii=False, indent=2)
    + "\n```\n```\n"
    + NESTED_PROSE_AFTER
)

# Truncated payload: `JSON.parse` throws, so it must collapse — not dump JSON.
BROKEN_FENCE_MESSAGE = (
    "업무 #6 상태를 확인하는 중입니다.\n"
    "```hubbot-card\n"
    '{"title": "해커톤 진행 여부", "items": [\n'
    "```\n"
    "확인 후 다시 알려드리겠습니다."
)

NESTED_BROKEN_MESSAGE = (
    "확인 중입니다.\n```\n```hubbot-card\n{\"title\": \"해커톤\", \"items\": [\n```\n```\n잠시 후 알려드리겠습니다."
)

FALLBACK_SUMMARY = "구조화 카드 형식 오류 — 원문 보기"

MOCK_DOM_JS = r"""
class MockNode {
  constructor(tag, ns) {
    this.tagName = tag;
    this.namespaceURI = ns || null;
    this.children = [];
    this.attributes = Object.create(null);
    this.dataset = Object.create(null);
    this.listeners = Object.create(null);
    this.className = '';
    this.type = '';
    this._text = '';
  }
  set textContent(value) { this._text = String(value); }
  get textContent() { return this._text + this.children.map(child => child.textContent).join(''); }
  appendChild(node) { this.children.push(node); return node; }
  append(...nodes) { for (const node of nodes) this.appendChild(node); }
  setAttribute(key, value) { this.attributes[key] = String(value); }
  getAttribute(key) { return this.attributes[key] == null ? null : this.attributes[key]; }
  addEventListener(type, fn) { (this.listeners[type] = this.listeners[type] || []).push(fn); }
  get childElementCount() { return this.children.length; }
  click() { for (const fn of this.listeners.click || []) fn({ stopPropagation() {} }); }
}
const document = {
  createElement(tag) { return new MockNode(tag, null); },
  createElementNS(ns, tag) { return new MockNode(tag, ns); },
};
function el(tag, className, content) {
  const node = document.createElement(tag);
  if (className) node.className = className;
  if (content != null) node.textContent = content;
  return node;
}
function inspect(node) {
  return {
    tagName: node.tagName,
    namespaceURI: node.namespaceURI,
    className: node.className,
    text: node._text,
    attributes: { ...node.attributes },
    dataset: { ...node.dataset },
    children: node.children.map(inspect),
  };
}
function nodeClasses(node) {
  const raw = (node.className || '') + ' ' + ((node.attributes && node.attributes.class) || '');
  return raw.split(/\s+/).filter(Boolean);
}
function findByClass(node, className) {
  if (nodeClasses(node).includes(className)) return node;
  for (const child of node.children) {
    const hit = findByClass(child, className);
    if (hit) return hit;
  }
  return null;
}
function collectByClass(node, className, out) {
  if (nodeClasses(node).includes(className)) out.push(node);
  for (const child of node.children) collectByClass(child, className, out);
  return out;
}
"""


def _extract_scripts(html: str) -> list[str]:
    return [m.group(1) for m in re.finditer(r"<script\b[^>]*>([\s\S]*?)</script>", html, re.IGNORECASE)]


def _extract_style_css(html: str) -> str:
    m = re.search(r"<style>([\s\S]*?)</style>", html, re.IGNORECASE)
    assert m is not None, "dashboard.html lost its <style> block"
    return m.group(1)


def _extract_card_block(html: str) -> str:
    start = html.index(CARD_START)
    end = html.index(CARD_END, start) + len(CARD_END)
    return html[start:end]


def _extract_cqt_block(html: str) -> str:
    start = html.index(CQT_START)
    end = html.index(CQT_END, start) + len(CQT_END)
    return html[start:end]


def _extract_element_html(html: str, opening: str, closing: str) -> str:
    start = html.index(opening)
    end = html.index(closing, start) + len(closing)
    return html[start:end]


def _text_of(node: dict) -> str:
    return (node.get("text") or "") + "".join(_text_of(child) for child in node.get("children") or [])


def _node_classes(node: dict) -> list[str]:
    raw = (node.get("className") or "") + " " + ((node.get("attributes") or {}).get("class") or "")
    return [token for token in raw.split() if token]


def _find_class(node: dict, cls: str) -> dict | None:
    if cls in _node_classes(node):
        return node
    for child in node.get("children") or []:
        hit = _find_class(child, cls)
        if hit is not None:
            return hit
    return None


def _collect_class(node: dict, cls: str, out: list[dict]) -> list[dict]:
    if cls in _node_classes(node):
        out.append(node)
    for child in node.get("children") or []:
        _collect_class(child, cls, out)
    return out


def _extract_choices_helper(html: str) -> str:
    start = html.index("function extractMessageChoices(rawText) {")
    end = html.index("\n" + CARD_START, start)
    return html[start:end]


def _run_node_json(js_body: str) -> dict:
    node = shutil.which("node")
    if node is None:
        raise unittest.SkipTest("node is required for HubBot card behavior tests")
    with tempfile.NamedTemporaryFile("w", suffix=".js", encoding="utf-8", delete=True) as fh:
        fh.write(js_body)
        fh.flush()
        proc = subprocess.run([node, fh.name], capture_output=True, text=True, check=False)
    if proc.returncode != 0:
        raise AssertionError(f"Node execution failed (rc={proc.returncode}):\n{proc.stderr}")
    return json.loads(proc.stdout)


def _parser_program(html: str, body: str) -> str:
    return (
        "const text = value => value == null ? '' : String(value);\n"
        + _extract_choices_helper(html)
        + "\n"
        + _extract_card_block(html)
        + "\n"
        + body
    )


def _renderer_program(html: str, body: str) -> str:
    return (
        "const text = value => value == null ? '' : String(value);\n"
        + MOCK_DOM_JS
        + "\n"
        + _extract_choices_helper(html)
        + "\n"
        + _extract_card_block(html)
        + "\n"
        + body
    )


def _cqt_program(html: str, body: str) -> str:
    return (
        "const text = value => value == null ? '' : String(value);\n"
        "const t = (ko, en) => ko;\n"
        + MOCK_DOM_JS
        + "\n"
        + _extract_cqt_block(html)
        + "\n"
        + body
    )


class HubBotCardCssLayoutTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.html = DASHBOARD_PATH.read_text(encoding="utf-8")
        cls.css = _extract_style_css(cls.html)

    def test_document_css_sits_before_r6_and_kubai_markers(self) -> None:
        self.assertEqual(self.css.count(CSS_MARKER), 1, "the chat document card layer must be declared exactly once")
        start = self.css.index(CSS_MARKER)
        self.assertLess(start, self.css.index(BETTER_UI_MARKER), "document card CSS must precede the better-ui layer")
        self.assertLess(start, self.css.index(R6_10_MARKER), "document card CSS must precede the R6-10 marker")
        self.assertLess(start, self.css.index(R6_MARKER), "document card CSS must precede the Onboarding R6 marker")
        self.assertLess(start, self.css.index(KUB_MARKER), "document card CSS must precede the Global Kubai marker")

    def _block(self) -> str:
        start = self.css.index(CSS_MARKER)
        end = self.css.index(R6_10_MARKER, start)
        return self.css[start:end]

    def test_document_canvas_card_and_accent_surfaces(self) -> None:
        block = self._block()
        for fragment in (
            "--msg-doc-bg:#F7F9FC",
            "--msg-user-bg:#DCEBFF",
            "--kt-right-bg:#DCEBFF",
            "--kt-right-text:#0f172a",
            "--hrc-primary-bg:#1B73E8",
            ".kt-bubble.msg-doc-bot{",
            ".msg-doc-quote{",
            "border-left:2.5px solid var(--msg-doc-quote)",
            ".msg-doc-actions{",
            ".hrc-card{",
            ".hrc-task-list{",
            "border-radius:var(--r-card)",
            ".hrc-task-main{",
            ".hrc-status-pill{",
            ".hrc-status-pill.is-info{",
            ".hrc-status-pill.is-review{",
            ".hrc-status-pill.is-neutral{",
            ".hrc-status-pill.is-success{",
            ".hrc-status-pill.is-danger{",
            ".hrc-callout{",
            "border-left:3px solid var(--amber)",
            ".hrc-callout.is-danger{",
            ".hrc-cta-row{",
            "grid-template-columns:1fr 1fr",
            ".hrc-btn-primary{",
            ".hrc-btn-secondary{",
        ):
            with self.subTest(fragment=fragment):
                self.assertIn(fragment, block)

        # Light/dark symmetry + responsive collapse + tabular numbers.
        self.assertIn(':root[data-theme="light"]{--msg-doc-bg:#F7F9FC', block)
        self.assertIn("@media (max-width:340px){.hrc-cta-row{grid-template-columns:1fr}", block)
        self.assertIn("font-variant-numeric:tabular-nums", block)
        self.assertNotIn("transition: all", block)

    def test_one_line_alert_strip_and_clean_working_bar(self) -> None:
        block = self._block()
        for fragment in (
            ".hubbot-needs-bar{display:flex",
            "flex-wrap:nowrap",
            ".hubbot-needs-toggle{",
            ".hubbot-needs-chev{",
            ".hubbot-needs-acts{flex:0 0 auto",
            ".ktm-work-bar .ktm-work-dot{",
            "border-top-color:var(--teal)",
            "animation:hrcSpin .9s linear infinite",
            "@keyframes hrcSpin{",
        ):
            with self.subTest(fragment=fragment):
                self.assertIn(fragment, block)
        self.assertIn(".ktm-work-bar .ktm-work-count,.ktm-work-bar .ktm-work-item-time,.ktm-work-bar .ktm-work-text{font-variant-numeric:tabular-nums}", block)
        self.assertIn(".ktm-work-bar .ktm-stop-btn{", block)

        # The alert strip markup offers a single '확인하기' affordance and keeps its IDs.
        self.assertIn("확인하기", self.html)
        self.assertIn('id="hubbotNeedsYouToggle"', self.html)
        self.assertIn('class="hubbot-needs-chev"', self.html)
        self.assertIn("bar.dataset.hrcInit = '1'", self.html)

    def test_markup_uses_zero_html_writers(self) -> None:
        for forbidden in FORBIDDEN_DOM_WRITERS:
            with self.subTest(forbidden=forbidden):
                self.assertNotIn(forbidden, self.html)


class HubBotCardParserNodeTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.html = DASHBOARD_PATH.read_text(encoding="utf-8")

    def test_explicit_hubbot_card_fence_is_normalized(self) -> None:
        fence = "```hubbot-card\n" + json.dumps(EXPLICIT_CARD, ensure_ascii=False) + "\n```"
        body = r"""
const spec = parseHubBotReportCard(process.env.CARD_FENCE);
console.log(JSON.stringify({ spec }));
"""
        result = _run_node_json(
            _parser_program(self.html, body).replace(
                "process.env.CARD_FENCE", json.dumps(fence)
            )
        )
        spec = result["spec"]
        self.assertIsNotNone(spec)
        self.assertEqual(spec["title"], "업무 배분 점검 결과")
        self.assertEqual(spec["subtitle"], "총 3건")
        self.assertEqual([row["id"] for row in spec["items"]], ["6", "31", "33"])
        self.assertEqual([row["tone"] for row in spec["items"]], ["info", "review", "neutral"])
        self.assertEqual(spec["callout"], {"tone": "warn", "title": "문제점", "body": "#33 업무의 담당자가 비어 있습니다."})
        self.assertEqual([action["primary"] for action in spec["actions"]], [True, False])
        self.assertEqual(spec["actions"][0]["prompt"], "#33 담당자 배정")

    def test_malformed_fence_is_ignored_without_throwing(self) -> None:
        body = r"""
const outputs = [];
outputs.push(parseHubBotReportCard('```hubbot-card\n{ not valid json,,, }\n```'));
outputs.push(parseHubBotReportCard('```hubbot-card\n[1,2,3]\n```'));
console.log(JSON.stringify({ outputs }));
"""
        result = _run_node_json(_parser_program(self.html, body))
        self.assertEqual(result["outputs"], [None, None])

    def test_markdown_auto_parser_matches_the_screenshot_sample(self) -> None:
        body = (
            "const spec = parseHubBotReportCard(" + json.dumps(SCREENSHOT_SAMPLE, ensure_ascii=False) + ");\n"
            "console.log(JSON.stringify({ spec }));"
        )
        result = _run_node_json(_parser_program(self.html, body))
        spec = result["spec"]
        self.assertIsNotNone(spec)
        self.assertEqual(spec["title"], "업무 배분 점검 결과")
        self.assertEqual(spec["subtitle"], "총 3건 · 진행 중 1 · 리뷰 중 1 · 대기 중 1")
        self.assertEqual([row["id"] for row in spec["items"]], ["6", "31", "33"])
        self.assertEqual([row["badge"] for row in spec["items"]], ["진행 중", "리뷰 중", "대기 중"])
        self.assertEqual(spec["items"][0]["title"], "대시보드 카드")
        self.assertEqual(spec["items"][0]["meta"], "지수")
        self.assertEqual(spec["callout"]["title"], "문제점")
        self.assertIn("담당자가 비어 있습니다", spec["callout"]["body"])
        self.assertEqual([action["label"] for action in spec["actions"]], ["담당자 배정하기", "지금은 넘어가기"])
        self.assertTrue(spec["actions"][0]["primary"])
        self.assertFalse(spec["actions"][1]["primary"])

    def test_plain_chat_markdown_tables_and_code_fences_are_not_carded(self) -> None:
        body = r"""
const samples = {
  plain: '안녕하세요! 오늘은 날씨가 좋네요.',
  table: '| # | 상태 |\n| --- | --- |\n| 6 | 진행 중 |\n| 31 | 리뷰 중 |',
  code: '빌드 로그입니다.\n```\n#6 배포 진행 중\n#31 문서 리뷰 중\n```',
  heading: '## 주간 회고\n\n오늘은 배포만 했습니다.',
};
const out = {};
for (const [key, value] of Object.entries(samples)) out[key] = parseHubBotReportCard(value);
console.log(JSON.stringify({ out }));
"""
        result = _run_node_json(_parser_program(self.html, body))
        for key, value in result["out"].items():
            with self.subTest(sample=key):
                self.assertIsNone(value, f"{key} sample must stay a normal chat message")

    def test_english_status_tokens_and_blocked_tone(self) -> None:
        sample = "- #12 Fix login — done\n- #13 Ship build — blocked\n- #14 Write docs — in_progress"
        body = (
            "const spec = parseHubBotReportCard(" + json.dumps(sample, ensure_ascii=False) + ");\n"
            "console.log(JSON.stringify({ spec }));"
        )
        result = _run_node_json(_parser_program(self.html, body))
        spec = result["spec"]
        self.assertIsNotNone(spec)
        self.assertEqual([row["tone"] for row in spec["items"]], ["success", "danger", "info"])
        self.assertEqual([row["title"] for row in spec["items"]], ["Fix login", "Ship build", "Write docs"])

    def test_card_block_has_zero_html_writers(self) -> None:
        block = _extract_card_block(self.html)
        for forbidden in FORBIDDEN_DOM_WRITERS:
            with self.subTest(forbidden=forbidden):
                self.assertNotIn(forbidden, block)
        self.assertIn("document.createElementNS(", block, "the callout icon must be built with createElementNS")
        self.assertIn("document.createElement(", block)
        self.assertIn("textContent", block)


class HubBotCardRendererNodeTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.html = DASHBOARD_PATH.read_text(encoding="utf-8")

    def _spec(self) -> dict:
        return {
            "title": "업무 배분 점검 결과",
            "subtitle": "총 2건 · 진행 중 1 · 리뷰 중 1",
            "items": [
                {"id": "6", "title": "대시보드 카드", "meta": "지수", "badge": "진행 중", "tone": "info"},
                {"id": "31", "title": "문서 정리", "meta": "", "badge": "", "tone": "review"},
            ],
            "callout": {"tone": "warn", "title": "문제점", "body": "#31 담당자가 비어 있습니다."},
            "actions": [
                {"label": "담당자 배정하기", "prompt": "#31 담당자 배정", "action": "send", "primary": True},
                {"label": "지금은 넘어가기", "prompt": "지금은 넘어가기", "action": "send", "primary": False},
            ],
        }

    def test_renderer_builds_the_document_card_structure(self) -> None:
        body = (
            "const sent = [];\n"
            "const card = renderHubBotReportCard(" + json.dumps(self._spec(), ensure_ascii=False) + ", { onSend: prompt => sent.push(prompt) });\n"
            "const tree = inspect(card);\n"
            "const primary = findByClass(card, 'hrc-btn-primary');\n"
            "primary.click();\n"
            "console.log(JSON.stringify({ tree, sent }));"
        )
        result = _run_node_json(_renderer_program(self.html, body))
        tree = result["tree"]
        self.assertEqual(tree["className"], "hrc-card")
        self.assertEqual(tree["attributes"]["role"], "group")

        def classes(node):
            raw = (node["className"] or "") + " " + (node["attributes"].get("class") or "")
            return [token for token in raw.split() if token]

        def find(node, cls):
            if cls in classes(node):
                return node
            for child in node["children"]:
                hit = find(child, cls)
                if hit:
                    return hit
            return None

        self.assertEqual(find(tree, "hrc-title")["text"], "업무 배분 점검 결과")
        self.assertEqual(find(tree, "hrc-subtitle")["text"], "총 2건 · 진행 중 1 · 리뷰 중 1")
        task_list = find(tree, "hrc-task-list")
        self.assertIsNotNone(task_list)
        rows = [child for child in task_list["children"] if "hrc-task-row" in classes(child)]
        self.assertEqual(len(rows), 2)
        self.assertEqual(find(rows[0], "hrc-task-label")["text"], "#6 대시보드 카드")
        self.assertEqual(find(rows[0], "hrc-task-meta")["text"], "지수")
        pill = find(rows[0], "hrc-status-pill")
        self.assertIn("is-info", classes(pill))
        self.assertEqual(_text_of(pill), "진행 중")
        self.assertIn("is-review", classes(find(rows[1], "hrc-status-pill")))

        # Status pills lead with a text-free colored dot (dot first, label second).
        dot = find(pill, "hrc-status-dot")
        self.assertIsNotNone(dot)
        self.assertEqual(dot["tagName"], "span")
        self.assertEqual(dot["attributes"].get("aria-hidden"), "true")
        self.assertEqual(_text_of(dot), "")
        self.assertEqual(dot["children"], [])
        self.assertIs(pill["children"][0], dot)
        self.assertEqual(find(pill, "hrc-status-lbl")["text"], "진행 중")

        callout = find(tree, "hrc-callout")
        self.assertIn("is-warn", classes(callout))
        self.assertEqual(callout["attributes"]["role"], "note")
        svg_icon = find(callout, "hrc-callout-ico")
        self.assertIsNotNone(svg_icon)
        self.assertEqual(svg_icon["namespaceURI"], "http://www.w3.org/2000/svg")
        self.assertGreaterEqual(len(svg_icon["children"]), 2)
        self.assertEqual(find(callout, "hrc-callout-title")["text"], "문제점")
        self.assertEqual(find(callout, "hrc-callout-text")["text"], "#31 담당자가 비어 있습니다.")

        cta = find(tree, "hrc-cta-row")
        self.assertIsNotNone(cta)
        buttons = [child for child in cta["children"] if child["tagName"] == "button"]
        self.assertEqual(len(buttons), 2)
        self.assertIn("hrc-btn-primary", classes(buttons[0]))
        self.assertIn("hrc-btn-secondary", classes(buttons[1]))
        self.assertEqual(buttons[0]["text"], "담당자 배정하기")
        self.assertEqual(buttons[0]["dataset"]["hrcAction"], "send")
        self.assertEqual(result["sent"], ["#31 담당자 배정"])

    def test_single_cta_uses_the_single_column_grid(self) -> None:
        body = (
            "const card = renderHubBotReportCard({ title: 'T', actions: [{ label: '한 가지만', prompt: '한 가지만', primary: true }] }, {});\n"
            "console.log(JSON.stringify({ tree: inspect(card) }));"
        )
        result = _run_node_json(_renderer_program(self.html, body))
        tree = result["tree"]
        cta = [child for child in tree["children"] if child["className"].startswith("hrc-cta-row")][0]
        self.assertIn("is-single", cta["className"].split())

    def test_renderer_escapes_text_and_never_injects_markup(self) -> None:
        body = (
            "const card = renderHubBotReportCard({ title: '<img src=x onerror=alert(1)>', items: [{ id: 1, title: '<script>bad</script>', tone: 'info' }] }, {});\n"
            "console.log(JSON.stringify({ tree: inspect(card), html: card.textContent }));"
        )
        result = _run_node_json(_renderer_program(self.html, body))
        self.assertIn("<img src=x onerror=alert(1)>", result["tree"]["children"][0]["text"])
        self.assertIn("<script>bad</script>", result["html"])
        # A text node is the only carrier: nothing was parsed into child elements.
        self.assertEqual([child["tagName"] for child in result["tree"]["children"][0]["children"]], [])


class HubBotCardMetricChipTests(unittest.TestCase):
    """Optional `metrics?: string[]` on HubBotCardSpec -> compact `.hrc-metric-chip` pills."""

    @classmethod
    def setUpClass(cls) -> None:
        cls.html = DASHBOARD_PATH.read_text(encoding="utf-8")

    def test_parser_normalizes_and_caps_metric_strings(self) -> None:
        card = {
            "title": "업무 배분 점검 결과",
            "metrics": ["시스템 부하 78%", "", "  토큰 사용량 64%  ", 42, "a", "b", "c"],
            "items": [{"id": 6, "title": "대시보드 카드", "badge": "진행 중", "tone": "info"}],
        }
        fence = "```hubbot-card\n" + json.dumps(card, ensure_ascii=False) + "\n```"
        body = (
            "const spec = parseHubBotReportCard(" + json.dumps(fence, ensure_ascii=False) + ");\n"
            "console.log(JSON.stringify({ metrics: spec.metrics, empty: parseHubBotReportCard('{ x: 1 }') }));"
        )
        result = _run_node_json(_parser_program(self.html, body))
        self.assertEqual(result["metrics"], ["시스템 부하 78%", "토큰 사용량 64%", "42", "a"])
        self.assertIsNone(result["empty"])

    def test_metrics_render_as_subtle_chips_beside_the_subtitle(self) -> None:
        spec = {
            "title": "업무 배분 점검 결과",
            "subtitle": "총 2건",
            "metrics": ["시스템 부하 78%", "토큰 사용량 64%"],
            "items": [{"id": "6", "title": "대시보드 카드", "badge": "진행 중", "tone": "info"}],
        }
        body = (
            "const card = renderHubBotReportCard(" + json.dumps(spec, ensure_ascii=False) + ", {});\n"
            "console.log(JSON.stringify({ tree: inspect(card) }));"
        )
        tree = _run_node_json(_renderer_program(self.html, body))["tree"]

        def classes(node):
            raw = (node["className"] or "") + " " + (node["attributes"].get("class") or "")
            return [token for token in raw.split() if token]

        def find(node, cls):
            if cls in classes(node):
                return node
            for child in node["children"]:
                hit = find(child, cls)
                if hit:
                    return hit
            return None

        def collect(node, cls, out):
            if cls in classes(node):
                out.append(node)
            for child in node["children"]:
                collect(child, cls, out)
            return out

        meta_row = find(tree, "hrc-meta-row")
        self.assertIsNotNone(meta_row)
        self.assertEqual(_text_of(find(meta_row, "hrc-subtitle")), "총 2건")
        chips = collect(meta_row, "hrc-metric-chip", [])
        self.assertEqual([_text_of(chip) for chip in chips], ["시스템 부하 78%", "토큰 사용량 64%"])
        self.assertEqual([chip["tagName"] for chip in chips], ["span", "span"])
        # Chips only arrive when the spec carries metrics.
        plain = _run_node_json(
            _renderer_program(self.html, "const card = renderHubBotReportCard({ title: 'T', subtitle: 'S' }, {}); console.log(JSON.stringify({ tree: inspect(card) }));")
        )["tree"]
        self.assertIsNone(find(plain, "hrc-metric-chip"))


class ChatQuickToolsStaticTests(unittest.TestCase):
    """Bell toggle + `알림 및 빠른 도구` popover shell + online header dot."""

    @classmethod
    def setUpClass(cls) -> None:
        cls.html = DASHBOARD_PATH.read_text(encoding="utf-8")
        cls.css = _extract_style_css(cls.html)
        cls.cqt_block = _extract_cqt_block(cls.html)
        cls.bell_html = _extract_element_html(cls.html, '<button type="button" id="chatQuickToolsBellBtn"', "</button>")

    def test_bell_toggle_is_a_clean_ktm_ico_svg_button(self) -> None:
        self.assertIn('id="chatQuickToolsBellBtn"', self.bell_html)
        self.assertIn('class="cqt-bell-btn ktm-icon-tab"', self.bell_html)
        self.assertIn('aria-label="알림 및 빠른 도구"', self.bell_html)
        self.assertIn('aria-controls="chatQuickToolsPopover"', self.bell_html)
        self.assertIn('aria-expanded="false"', self.bell_html)
        self.assertIn('class="ktm-ico"', self.bell_html)
        self.assertIn('viewBox="0 0 24 24"', self.bell_html)
        self.assertIn('stroke="currentColor"', self.bell_html)
        self.assertIn('stroke-width="1.75"', self.bell_html)
        self.assertIn('stroke-linecap="round"', self.bell_html)
        self.assertIn('stroke-linejoin="round"', self.bell_html)
        self.assertNotRegex(self.bell_html, r'\b(?:fill|stroke)\s*=\s*"#[0-9a-fA-F]+"')
        self.assertIsNone(EMOJI_RE.search(self.bell_html), "the bell toggle must stay emoji-free")
        # Text-free unread badge dot.
        self.assertIn('<span class="cqt-bell-dot" aria-hidden="true"></span>', self.bell_html)

    def test_popover_shell_is_an_empty_dialog_after_the_header(self) -> None:
        self.assertIn('id="chatQuickToolsPopover"', self.html)
        shell = re.search(r'<div id="chatQuickToolsPopover"[^>]*></div>', self.html)
        self.assertIsNotNone(shell, "the popover shell must stay an empty DOM container (zero innerHTML)")
        tag = shell.group(0)
        self.assertIn('role="dialog"', tag)
        self.assertIn('aria-label="알림 및 빠른 도구"', tag)
        self.assertIn("hidden", tag)
        self.assertLess(self.html.index("</header>"), self.html.index('id="chatQuickToolsPopover"'))

    def test_online_header_dot_and_settings_affordances(self) -> None:
        self.assertIn('id="ktmHeadOnlineBadge"', self.html)
        self.assertIn('<span class="ktm-head-online-dot" aria-hidden="true"></span>', self.html)
        self.assertIn('<span class="ktm-head-online-lbl">Online</span>', self.html)
        for label in QUICK_TOOL_LABELS:
            with self.subTest(label=label):
                self.assertIn(label, self.cqt_block)
        self.assertIn("빠른 도구", self.cqt_block)
        self.assertIn("알림 및 빠른 도구", self.html)
        self.assertIn("알림 및 도구 설정", self.cqt_block)
        self.assertIn("승인·멈춤 작업이 기다리고 있습니다.", self.cqt_block)
        self.assertIn("규칙·미션", self.cqt_block)
        self.assertIn("지금 점검", self.cqt_block)

    def test_quick_tools_are_wired_to_existing_dashboard_actions(self) -> None:
        for token in (
            "openHubBotSettingsDialog($(CQT_BELL_ID), tabId)",
            "cqtOpenHubBotTab('hubbotTabOps')",
            "cqtOpenHubBotTab('hubbotTabSub')",
            "cqtOpenHubBotTab('hubbotTabMemories')",
            "openKtmRoomSearch",
            "setTab('peers')",
            "ktmCallBtn",
            "ktmAutoReadBtn",
            "void refresh()",
            "moreToolsBtn",
            "void scanHubBotWatchdog()",
            "wireChatQuickToolsBell();",
            "pop.replaceChildren(buildChatQuickToolsPopover(cqtNeedsCount()))",
            "bell.setAttribute('aria-expanded', 'true')",
            "bell.setAttribute('aria-expanded', 'false')",
            "event.key !== 'Escape'",
        ):
            with self.subTest(token=token):
                self.assertIn(token, self.cqt_block + self.html[self.html.index(CQT_END) :])

    def test_zero_html_writers_and_zero_inline_handlers(self) -> None:
        for forbidden in FORBIDDEN_DOM_WRITERS:
            with self.subTest(forbidden=forbidden):
                self.assertNotIn(forbidden, self.html)
                self.assertNotIn(forbidden, self.cqt_block)
        self.assertNotIn("insertAdjacentHTML", self.cqt_block)
        self.assertNotIn("onclick=", self.cqt_block)
        self.assertIn("document.createElementNS(", self.cqt_block)
        self.assertIn("createCqtIcon(def.icon, 'cqt-tool-ico')", self.cqt_block)
        self.assertIn("el('button', 'cqt-tool')", self.cqt_block)
        self.assertIn("textContent", _extract_card_block(self.html))

    def test_quick_tools_css_precedes_r6_and_kubai_markers(self) -> None:
        self.assertEqual(self.css.count(CQT_CSS_MARKER), 1, "the quick-tools layer must be declared exactly once")
        start = self.css.index(CQT_CSS_MARKER)
        self.assertLess(self.css.index(CSS_MARKER), start, "the quick-tools layer rides with the chat document cards")
        self.assertLess(start, self.css.index(BETTER_UI_MARKER), "quick-tools CSS must precede the better-ui layer")
        self.assertLess(start, self.css.index(R6_10_MARKER), "quick-tools CSS must precede the R6-10 marker")
        self.assertLess(start, self.css.index(R6_MARKER), "quick-tools CSS must precede the Onboarding R6 marker")
        self.assertLess(start, self.css.index(KUB_MARKER), "quick-tools CSS must precede the Global Kubai marker")

    def test_quick_tools_css_surface_grid_and_status_dot_tones(self) -> None:
        start = self.css.index(CQT_CSS_MARKER)
        block = self.css[start : self.css.index("/* --- R1 UX Polish:", start)]
        for fragment in (
            ".ktm-head .ktm-head-acts .cqt-bell-dot{",
            ".ktm-head .ktm-head-acts .cqt-bell-dot[hidden]{display:none!important}",
            ".cqt-popover{position:absolute",
            ".cqt-popover[hidden]{display:none!important}",
            ".cqt-needs{",
            "border-left:3px solid var(--amber)",
            "background:var(--hrc-amber-bg)",
            ".cqt-needs-link{",
            ".cqt-grid{display:grid;grid-template-columns:repeat(4,1fr)",
            ".cqt-tool{",
            ".cqt-tool-ico{",
            ".cqt-foot{",
            ".ktm-head-online-dot{",
            ".hrc-meta-row{",
            ".hrc-metric-chip{",
            ".hrc-status-dot{",
            ".hrc-status-pill.is-info .hrc-status-dot{background:#0284C7}",
            ".hrc-status-pill.is-review .hrc-status-dot{background:#D97706}",
            ".hrc-status-pill.is-neutral .hrc-status-dot{background:#64748B}",
            ".hrc-status-pill.is-success .hrc-status-dot{background:#059669}",
            ".hrc-status-pill.is-danger .hrc-status-dot{background:#DC2626}",
            "font-variant-numeric:tabular-nums",
            "overscroll-behavior:contain",
        ):
            with self.subTest(fragment=fragment):
                self.assertIn(fragment, block)
        self.assertNotIn("transition: all", block)
        self.assertNotIn("transition:all", block)
        # Header/popover hover affordances stay behind @media (hover: hover).
        self.assertRegex(block, r"@media \(hover: hover\)\{[^}]*\.cqt-tool:hover")


class ChatQuickToolsRendererNodeTests(unittest.TestCase):
    """`buildChatQuickToolsPopover()` is pure DOM: zero innerHTML, 4x2 grid, 8 wired tools."""

    @classmethod
    def setUpClass(cls) -> None:
        cls.html = DASHBOARD_PATH.read_text(encoding="utf-8")

    NODE_HELPERS = r"""
const textOf = node => (node._text || '') + node.children.map(textOf).join('');
const rect = node => ({
  name: node.attributes['aria-label'] || null,
  ns: node.namespaceURI,
  viewBox: node.attributes.viewBox || null,
  fill: node.attributes.fill || null,
  stroke: node.attributes.stroke || null,
  strokeWidth: node.attributes['stroke-width'] || null,
  linecap: node.attributes['stroke-linecap'] || null,
  linejoin: node.attributes['stroke-linejoin'] || null,
  ariaHidden: node.attributes['aria-hidden'] || null,
  paths: node.children.length,
});
"""

    def _build(self, needs: int) -> dict:
        body = (
            self.NODE_HELPERS
            + "const body = buildChatQuickToolsPopover(" + str(needs) + ");\n"
            + r"""
const tools = collectByClass(body, 'cqt-tool', []);
const grid = findByClass(body, 'cqt-grid');
const out = {
  tree: inspect(body),
  needsTitle: textOf(findByClass(body, 'cqt-needs-title-lbl')),
  needsSub: textOf(findByClass(body, 'cqt-needs-sub')),
  needsLinks: collectByClass(body, 'cqt-needs-link', []).map(textOf),
  sectionTitle: textOf(findByClass(body, 'cqt-sec-title')),
  toolCount: tools.length,
  gridColumns: grid ? grid.children.length : -1,
  toolIds: tools.map(tool => tool.dataset.cqtTool),
  toolLabels: tools.map(tool => textOf(findByClass(tool, 'cqt-tool-lbl'))),
  toolAria: tools.map(tool => tool.attributes['aria-label']),
  icons: tools.map(tool => rect(findByClass(tool, 'cqt-tool-ico'))),
  needsIcon: rect(findByClass(body, 'cqt-needs-ico')),
  footLabel: textOf(findByClass(body, 'cqt-foot-lbl')),
  footChevron: textOf(findByClass(body, 'cqt-foot-chev')),
  footAction: findByClass(body, 'cqt-foot').dataset.cqtAction,
};
console.log(JSON.stringify(out));
"""
        )
        return _run_node_json(_cqt_program(self.html, body))

    def test_four_by_two_grid_carries_all_eight_labelled_tools(self) -> None:
        result = self._build(3)
        self.assertEqual(result["sectionTitle"], "빠른 도구")
        self.assertEqual(result["toolCount"], 8)
        self.assertEqual(result["gridColumns"], 8)
        self.assertEqual(tuple(result["toolLabels"]), QUICK_TOOL_LABELS)
        self.assertEqual(
            result["toolIds"],
            ["apps", "control", "search", "people", "call", "speaker", "refresh", "more"],
        )
        self.assertEqual(tuple(result["toolAria"]), QUICK_TOOL_LABELS)
        for icon in result["icons"]:
            with self.subTest(icon=icon["name"]):
                self.assertEqual(icon["ns"], "http://www.w3.org/2000/svg")
                self.assertEqual(icon["viewBox"], "0 0 24 24")
                self.assertEqual(icon["fill"], "none")
                self.assertEqual(icon["stroke"], "currentColor")
                self.assertEqual(icon["strokeWidth"], "1.75")
                self.assertEqual(icon["linecap"], "round")
                self.assertEqual(icon["linejoin"], "round")
                self.assertEqual(icon["ariaHidden"], "true")
                self.assertGreaterEqual(icon["paths"], 1)

    def test_needs_you_box_and_settings_footer(self) -> None:
        result = self._build(3)
        self.assertEqual(result["needsTitle"], "확인 필요 3건")
        self.assertEqual(result["needsSub"], "승인·멈춤 작업이 기다리고 있습니다.")
        self.assertEqual(result["needsLinks"], ["지금 점검", "규칙·미션"])
        self.assertEqual(result["needsIcon"]["ns"], "http://www.w3.org/2000/svg")
        self.assertEqual(result["needsIcon"]["strokeWidth"], "1.75")
        self.assertEqual(result["footLabel"], "알림 및 도구 설정")
        self.assertEqual(result["footChevron"], ">")
        self.assertEqual(result["footAction"], "settings")
        self.assertEqual(self._build(0)["needsTitle"], "확인 필요 0건")

    def test_popover_build_has_zero_html_writers_and_no_emoji(self) -> None:
        tree = self._build(2)["tree"]

        def walk(node) -> list[str]:
            texts = [node.get("text") or ""]
            for child in node.get("children") or []:
                texts.extend(walk(child))
            return texts

        self.assertIsNone(EMOJI_RE.search("".join(walk(tree))), "quick-tools labels must stay emoji-free")
        for forbidden in FORBIDDEN_DOM_WRITERS:
            with self.subTest(forbidden=forbidden):
                self.assertNotIn(forbidden, _extract_cqt_block(self.html))


class HubBotCardNestedFenceTests(unittest.TestCase):
    """Live `#3370` / `#3386` replies: a `hubbot-card` fence wrapped in an extra
    ``` fence, plain-string `items[]` and a plain-string `callout`. Both used to
    leak raw JSON code blocks into the chat room."""

    @classmethod
    def setUpClass(cls) -> None:
        cls.html = DASHBOARD_PATH.read_text(encoding="utf-8")
        cls.css = _extract_style_css(cls.html)

    def test_nested_double_fence_promotes_string_items_and_callout(self) -> None:
        body = (
            "const message = " + json.dumps(NESTED_MESSAGE_3386, ensure_ascii=False) + ";\n"
            "const spec = parseHubBotReportCard(message);\n"
            "const fallback = parseHubBotCardFallback(message);\n"
            "console.log(JSON.stringify({ spec, fallback }));"
        )
        result = _run_node_json(_parser_program(self.html, body))
        self.assertIsNone(result["fallback"], "a decodable card must never fall back")
        spec = result["spec"]
        self.assertIsNotNone(spec)
        self.assertEqual(spec["title"], "해커톤 진행 여부 — 현재 상태")
        self.assertEqual(spec["subtitle"], "업무 #6 · 담당: 헌터 (OpenBot-Mac) · 상태: in_progress")
        self.assertEqual([row["title"] for row in spec["items"]], NESTED_ITEM_TITLES)
        self.assertEqual(
            [row["tone"] for row in spec["items"]],
            ["success", "review", "warning", "neutral"],
        )
        self.assertEqual(
            [row["badge"] for row in spec["items"]],
            ["완료", "리뷰 중", "주의", "메모"],
        )
        # Promoted string rows never become blank id-only rows.
        self.assertEqual([row["id"] for row in spec["items"]], ["", "", "", ""])
        self.assertEqual(
            spec["callout"],
            {"tone": "warning", "title": "요약", "body": NESTED_CALLOUT_BODY},
        )
        self.assertEqual(spec["actions"], [])
        serialized = json.dumps(spec, ensure_ascii=False)
        for leaked in ("```", "hubbot-card", "구조화 카드 형식 오류"):
            with self.subTest(leaked=leaked):
                self.assertNotIn(leaked, serialized)

    def test_standard_single_fence_keeps_working_with_string_payloads(self) -> None:
        fence = "```hubbot-card\n" + json.dumps(NESTED_CARD_3386, ensure_ascii=False) + "\n```"
        body = (
            "const spec = parseHubBotReportCard(" + json.dumps(fence, ensure_ascii=False) + ");\n"
            "console.log(JSON.stringify({ spec }));"
        )
        spec = _run_node_json(_parser_program(self.html, body))["spec"]
        self.assertIsNotNone(spec)
        self.assertEqual([row["title"] for row in spec["items"]], NESTED_ITEM_TITLES)
        self.assertEqual(spec["callout"]["title"], "요약")

    def test_nested_fence_renders_the_native_card_with_zero_raw_json(self) -> None:
        body = (
            "const spec = parseHubBotReportCard(" + json.dumps(NESTED_MESSAGE_3386, ensure_ascii=False) + ");\n"
            "const card = renderHubBotReportCard(spec, {});\n"
            "console.log(JSON.stringify({ tree: inspect(card) }));"
        )
        tree = _run_node_json(_renderer_program(self.html, body))["tree"]
        self.assertEqual(tree["className"], "hrc-card")
        self.assertEqual(_find_class(tree, "hrc-title")["text"], "해커톤 진행 여부 — 현재 상태")
        self.assertEqual(
            _find_class(tree, "hrc-subtitle")["text"],
            "업무 #6 · 담당: 헌터 (OpenBot-Mac) · 상태: in_progress",
        )
        rows = _collect_class(tree, "hrc-task-row", [])
        self.assertEqual(len(rows), 4)
        self.assertEqual([_find_class(row, "hrc-task-label")["text"] for row in rows], NESTED_ITEM_TITLES)
        pills = [_find_class(row, "hrc-status-pill") for row in rows]
        self.assertEqual(
            [[cls for cls in _node_classes(pill) if cls.startswith("is-")][0] for pill in pills],
            ["is-success", "is-review", "is-warn", "is-neutral"],
        )
        callout = _find_class(tree, "hrc-callout")
        self.assertIn("is-warn", _node_classes(callout))
        self.assertEqual(_find_class(callout, "hrc-callout-title")["text"], "요약")
        self.assertEqual(_find_class(callout, "hrc-callout-text")["text"], NESTED_CALLOUT_BODY)
        self.assertIsNone(_find_class(tree, "hrc-cta-row"))
        rendered = _text_of(tree)
        for leaked in ("```", "hubbot-card", '"items"', "{"):
            with self.subTest(leaked=leaked):
                self.assertNotIn(leaked, rendered)

    def test_malformed_fence_collapses_into_a_quiet_fallback_note(self) -> None:
        body = (
            "const message = " + json.dumps(BROKEN_FENCE_MESSAGE, ensure_ascii=False) + ";\n"
            "const fence = parseHubBotCardFallback(message);\n"
            "const note = renderHubBotCardFallbackNote(fence);\n"
            "console.log(JSON.stringify({ spec: parseHubBotReportCard(message), fence, tree: inspect(note) }));"
        )
        result = _run_node_json(_renderer_program(self.html, body))
        self.assertIsNone(result["spec"])
        fence = result["fence"]
        self.assertIsNotNone(fence, "a malformed hubbot-card fence must be collapsed")
        self.assertIn('"title"', fence["payload"])
        self.assertEqual(fence["before"].strip(), "업무 #6 상태를 확인하는 중입니다.")
        self.assertEqual(fence["after"].strip(), "확인 후 다시 알려드리겠습니다.")
        tree = result["tree"]
        self.assertEqual(tree["tagName"], "details")
        self.assertIn("hrc-raw-fallback", _node_classes(tree))
        summary, pre = tree["children"][0], tree["children"][1]
        self.assertEqual(summary["tagName"], "summary")
        self.assertEqual(summary["text"], FALLBACK_SUMMARY)
        self.assertEqual(pre["tagName"], "pre")
        self.assertIn('"title"', pre["text"])
        self.assertNotIn("```", pre["text"])
        self.assertEqual(summary["children"], [], "the note text is a plain text node")

    def test_nested_malformed_fence_drops_both_fences_from_the_prose(self) -> None:
        body = (
            "const fence = parseHubBotCardFallback(" + json.dumps(NESTED_BROKEN_MESSAGE, ensure_ascii=False) + ");\n"
            "console.log(JSON.stringify({ fence, spec: parseHubBotReportCard("
            + json.dumps(NESTED_BROKEN_MESSAGE, ensure_ascii=False)
            + ") }));"
        )
        result = _run_node_json(_parser_program(self.html, body))
        self.assertIsNone(result["spec"])
        fence = result["fence"]
        self.assertIsNotNone(fence)
        self.assertEqual(fence["before"].strip(), "확인 중입니다.")
        self.assertEqual(fence["after"].strip(), "잠시 후 알려드리겠습니다.")
        self.assertNotIn("```", fence["payload"])
        self.assertNotIn("hubbot-card", fence["payload"])

    def test_fallback_note_css_precedes_r6_and_kubai_markers(self) -> None:
        start = self.css.index(".hrc-raw-fallback{")
        for marker in (BETTER_UI_MARKER, R6_10_MARKER, R6_MARKER, KUB_MARKER):
            with self.subTest(marker=marker):
                self.assertLess(start, self.css.index(marker))
        block = self.css[start : self.css.index(R6_10_MARKER, start)]
        for fragment in (
            ".hrc-raw-fallback-summary{",
            ".hrc-raw-fallback-pre{",
            "max-height:180px",
            "white-space:pre-wrap",
            "overflow-wrap:anywhere",
        ):
            with self.subTest(fragment=fragment):
                self.assertIn(fragment, block)
        self.assertNotIn("transition:all", block)

    def test_chat_renderer_collapses_malformed_cards(self) -> None:
        start = self.html.index("function renderMessengerMain(")
        end = self.html.index("\nfunction ", start + 10)
        renderer = self.html[start:end]
        for token in (
            "parseHubBotCardFallback(item.text)",
            "renderHubBotCardFallbackNote(hrcFallback)",
            "renderHubBotReportCard(hrcSpec",
        ):
            with self.subTest(token=token):
                self.assertIn(token, renderer)
        self.assertNotIn("innerHTML", renderer)


if __name__ == "__main__":
    unittest.main()
