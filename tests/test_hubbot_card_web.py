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
CSS_MARKER = "/* --- Chat document cards:"
KUB_MARKER = "/* --- Global Kubai Duotone Icons & Unified Menus/Tabs --- */"
R6_10_MARKER = "/* --- R6-10 UX Polish:"
R6_MARKER = "/* --- Onboarding R6 (#155-#164):"
BETTER_UI_MARKER = "/* better-ui concentric radius & smooth surfaces */"

FORBIDDEN_DOM_WRITERS = ("innerHTML", "outerHTML", "insertAdjacentHTML", "document.write", "eval(", "new Function")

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
        self.assertEqual(pill["text"], "진행 중")
        self.assertIn("is-review", classes(find(rows[1], "hrc-status-pill")))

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


if __name__ == "__main__":
    unittest.main()
