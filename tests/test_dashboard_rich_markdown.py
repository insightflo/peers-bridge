"""Rich markdown rendering tests for the web dashboard chat bubbles.

Covers `response-dashboard-rich-render`:
- static security/syntax invariants on ``dashboard.html``
- real Node execution of ``appendInlineRich`` / ``renderMentionParagraph``
  with a lightweight mock DOM.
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
DASHBOARD = DASHBOARD_PATH.read_text(encoding="utf-8")


def _normalize_scripts(html: str) -> list[tuple[str, str]]:
    """Return (attrs, body) for every inline <script> block."""
    blocks = []
    for m in re.finditer(r"<script\b([^>]*)>([\s\S]*?)</script>", html, re.IGNORECASE):
        attrs, body = m.group(1), m.group(2)
        if re.search(r"\bsrc\s*=", attrs, re.IGNORECASE):
            continue
        blocks.append((attrs, body))
    return blocks


def _extract_top_level_function(html: str, name: str) -> str:
    """Extract a top-level `function <name>(...) { ... }` block (column-0 closing brace)."""
    lines = html.split("\n")
    starts = [i for i, line in enumerate(lines) if line.startswith(f"function {name}(")]
    if len(starts) != 1:
        raise AssertionError(f"expected exactly one top-level definition of {name}, found {len(starts)}")
    start = starts[0]
    end = start + 1
    while end < len(lines) and lines[end] != "}":
        end += 1
    if end >= len(lines):
        raise AssertionError(f"unterminated function {name}")
    return "\n".join(lines[start : end + 1])


def _extract_const_line(html: str, name: str) -> str:
    prefix = f"const {name} = "
    lines = [line for line in html.split("\n") if line.startswith(prefix)]
    if len(lines) != 1:
        raise AssertionError(f"expected exactly one top-level const {name}, found {len(lines)}")
    return lines[0]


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


MOCK_DOM_JS = r"""
const __allNodes = [];
function escapeHtml(value) {
  return String(value)
    .replace(/&/g, '&amp;')
    .replace(/</g, '&lt;')
    .replace(/>/g, '&gt;')
    .replace(/"/g, '&quot;');
}
function serialize(node) {
  if (node.nodeType === 3) return escapeHtml(node._text);
  if (node.nodeType === 11) return node.children.map(serialize).join('');
  const cls = node.className ? ' class="' + escapeHtml(node.className) + '"' : '';
  const attrs = Object.entries(node.attrs || {})
    .map(([k, v]) => ' ' + k + '="' + escapeHtml(v) + '"')
    .join('');
  const inner = node.children.length
    ? node.children.map(serialize).join('')
    : escapeHtml(node._text);
  return '<' + node._tag + cls + attrs + '>' + inner + '</' + node._tag + '>';
}
class MockNode {
  constructor(tag) {
    this._tag = tag;
    this.nodeType = 1;
    this.className = '';
    this.children = [];
    this._text = '';
    this.attrs = {};
    this.style = {};
    this.dataset = {};
    this.hidden = false;
    this.isConnected = true;
    const self = this;
    this.classList = {
      add(cls) {
        const parts = self.className ? self.className.split(/\s+/) : [];
        if (!parts.includes(cls)) parts.push(cls);
        self.className = parts.filter(Boolean).join(' ');
      },
      remove(cls) {
        self.className = (self.className ? self.className.split(/\s+/) : [])
          .filter(x => x && x !== cls)
          .join(' ');
      },
      contains(cls) {
        return (self.className ? self.className.split(/\s+/) : []).includes(cls);
      },
    };
    __allNodes.push(this);
  }
  set textContent(value) {
    this._text = value == null ? '' : String(value);
    this.children = [];
  }
  get textContent() {
    if (this.children.length) {
      return this.children.map(c => (c.nodeType === 3 ? c._text : c.textContent)).join('');
    }
    return this._text;
  }
  set href(value) { this.attrs.href = String(value); }
  get href() { return this.attrs.href || ''; }
  append(...nodes) {
    for (const n of nodes) {
      if (!n) continue;
      if (n.nodeType === 11) this.children.push(...n.children);
      else this.children.push(n);
    }
  }
  appendChild(node) { this.append(node); return node; }
  prepend(...nodes) { this.children = [...nodes, ...this.children]; }
  replaceChildren(...nodes) { this.children = []; this._text = ''; this.append(...nodes); }
  setAttribute(key, value) { this.attrs[key] = String(value); }
  getAttribute(key) { return this.attrs[key] == null ? null : this.attrs[key]; }
  removeAttribute(key) { delete this.attrs[key]; }
  addEventListener() {}
  removeEventListener() {}
  remove() {}
  querySelector() { return null; }
  querySelectorAll() { return []; }
  get tagName() { return String(this._tag).toUpperCase(); }
  get outerHTML() { return serialize(this); }
  get innerText() { return this.textContent; }
}
function makeTextNode(value) {
  const node = { nodeType: 3, _text: value == null ? '' : String(value) };
  Object.defineProperty(node, 'textContent', { get() { return node._text; } });
  return node;
}
global.document = {
  createElement: tag => new MockNode(tag),
  createTextNode: value => makeTextNode(value),
  createDocumentFragment: () => {
    const frag = new MockNode('#fragment');
    frag.nodeType = 11;
    return frag;
  },
  querySelector: () => null,
  getElementById: () => null,
};
global.t = (ko, en) => (ko || en || '');
global.openLinkWithSafetyCheck = () => {};
global.copyPlainText = () => {};
global.renderDiagramCard = (kind) => new MockNode('div');
global.sanitizeSvgToDataUrl = () => '';
global.ensureMermaidLib = () => Promise.resolve({ initialize() {}, render() { return Promise.resolve({ svg: '' }); } });
const text = value => (value == null ? '' : String(value));
const __mdHeadingRe = /^(#{1,4})\s+(.+)$/;
function allNodes(root) {
  const out = [];
  const walk = node => {
    out.push(node);
    if (node.children) node.children.forEach(walk);
  };
  walk(root);
  return out;
}
function findById(nodes, pred) { return nodes.find(pred) || null; }
function describe(node) {
  return node ? { tag: node._tag, className: node.className, text: node.textContent, href: node.attrs ? (node.attrs.href || '') : '', html: serialize(node) } : null;
}
"""


def _build_harness(extra_js: str) -> str:
    parts = [MOCK_DOM_JS]
    parts.append(_extract_top_level_function(DASHBOARD, "el"))
    parts.append(_extract_const_line(DASHBOARD, "MD_HEADING_RE"))
    for name in (
        "appendInlineRich",
        "renderRichTextNodes",
        "splitMdTableRow",
        "parseMdTableAlign",
        "renderMentionParagraph",
    ):
        parts.append(_extract_top_level_function(DASHBOARD, name))
    parts.append(
        """
function render(message) {
  const root = renderMentionParagraph(message);
  const nodes = allNodes(root);
  return {
    root: describe(root),
    nodes: nodes.map(describe),
    html: serialize(root),
    headings: nodes
      .filter(n => (n.className || '').split(/\\s+/).includes('kt-md-heading'))
      .map(describe),
    fileRefs: nodes
      .filter(n => (n.className || '').split(/\\s+/).includes('kt-file-ref'))
      .map(describe),
    links: nodes
      .filter(n => n._tag === 'a')
      .map(describe),
    codes: nodes
      .filter(n => (n.className || '').split(/\\s+/).includes('kt-inline-code'))
      .map(describe),
    mentions: nodes
      .filter(n => (n.className || '').split(/\\s+/).includes('kt-mention'))
      .map(describe),
    strongs: nodes.filter(n => n._tag === 'strong').map(describe),
  };
}
function inline(message) {
  const holder = new MockNode('div');
  appendInlineRich(holder, message);
  const nodes = allNodes(holder);
  return {
    html: serialize(holder),
    text: holder.textContent,
    anchors: nodes.filter(n => n._tag === 'a').map(describe),
    fileRefs: nodes
      .filter(n => (n.className || '').split(/\\s+/).includes('kt-file-ref'))
      .map(describe),
    codes: nodes
      .filter(n => (n.className || '').split(/\\s+/).includes('kt-inline-code'))
      .map(describe),
    mentions: nodes
      .filter(n => (n.className || '').split(/\\s+/).includes('kt-mention'))
      .map(describe),
    strongs: nodes.filter(n => n._tag === 'strong').map(describe),
  };
}
const CASES = {
  singleHeading: render('### 완료 요약'),
  mixedHeading: render('요약을 시작합니다.\\n\\n### 완료 요약\\n- 마지막 줄'),
  fileRef: render('[roadmap.md](file:///Users/kwak/docs/roadmap.md) 문서를 참고하세요.'),
  httpsLink: render('[GitHub](https://github.com/insightflo/peers-bridge) 저장소'),
  fenced: render('```md\\n### not a heading\\n[x](file:///tmp/x)\\n```'),
  xss: render('[<img src=x onerror=alert(1)>](file:///etc/passwd)'),
  preserve: render('`npm test` 그리고 **중요** 그리고 @alice 확인'),
  inlineFile: inline('[roadmap.md](file:///Users/kwak/docs/roadmap.md)'),
  inlineHttps: inline('[GitHub](https://github.com/insightflo/peers-bridge)'),
  inlineXss: inline('[<img src=x onerror=alert(1)>](file:///etc/passwd)'),
  h1h4: render('# H1 제목\\n#### H4 제목'),
};
console.log(JSON.stringify(CASES));
"""
    )
    parts.append(extra_js)
    return "\n".join(parts)


class StaticSecurityAndSyntaxTests(unittest.TestCase):
    def test_no_html_injection_apis(self) -> None:
        hits = re.findall(r"innerHTML|outerHTML|insertAdjacentHTML", DASHBOARD)
        self.assertEqual(hits, [], f"dashboard.html must not use raw HTML injection APIs, found {len(hits)}")

    def test_no_file_scheme_link_emission(self) -> None:
        for pattern in (
            r"""href\s*=\s*["']?\s*file:""",
            r"""\.href\s*=\s*['"]file:""",
            r"""href\s*=\s*['"]file:""",
            r"""<a\b[^>]*file://""",
        ):
            with self.subTest(pattern=pattern):
                self.assertIsNone(re.search(pattern, DASHBOARD, re.IGNORECASE))

    def test_file_ref_matches_before_http_links(self) -> None:
        fn = _extract_top_level_function(DASHBOARD, "appendInlineRich")
        self.assertIn(r"file:\/\/", fn)
        file_idx = fn.index(r"file:\/\/")
        http_idx = fn.index(r"https?:\/\/[^\s<>")
        self.assertLess(file_idx, http_idx, "file:// branch must be tokenized alongside/before https links")
        # The file chip must be a non-clickable span built via el(...) (textContent).
        self.assertIn("'kt-file-ref'", fn)
        self.assertRegex(fn, r"el\('span','kt-file-ref'")
        # The file branch must not construct an anchor.
        file_branch = fn[fn.index(r"file:\/\/") :]
        self.assertNotIn("createElement('a')", file_branch.split("https?")[0])

    def test_heading_css_present(self) -> None:
        for selector in (
            r"\.kt-md-heading\s*\{",
            r"\.kt-md-h1\s*\{",
            r"\.kt-md-h2\s*\{",
            r"\.kt-md-h3\s*\{",
            r"\.kt-md-h4\s*\{",
            r"\.kt-file-ref\s*\{",
        ):
            with self.subTest(selector=selector):
                self.assertRegex(DASHBOARD, selector)

    def test_heading_detection_in_single_text_fast_path(self) -> None:
        fn = _extract_top_level_function(DASHBOARD, "renderMentionParagraph")
        fast_path = fn[fn.index("blocks.length === 1 && blocks[0].type === 'text'") :]
        fast_path = fast_path[: fast_path.index("const root = el('div','kt-rich-body');")]
        self.assertIn("renderRichTextNodes(blocks[0].content)", fast_path)
        self.assertNotRegex(fast_path, r"appendInlineRich\(p,\s*str\)")

    def test_inline_scripts_pass_node_check(self) -> None:
        node = shutil.which("node")
        if node is None:
            self.skipTest("node is required for syntax checks")
        blocks = _normalize_scripts(DASHBOARD)
        self.assertTrue(blocks, "expected at least one inline script block")
        for idx, (_, body) in enumerate(blocks):
            with self.subTest(block=idx):
                with tempfile.NamedTemporaryFile("w", suffix=".js", encoding="utf-8", delete=True) as fh:
                    fh.write(body)
                    fh.flush()
                    proc = subprocess.run([node, "--check", fh.name], capture_output=True, text=True, check=False)
                self.assertEqual(proc.returncode, 0, f"node --check failed for script block {idx}:\n{proc.stderr}")


class RichMarkdownRenderingTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.data = _run_node_json(_build_harness(""))

    def test_single_line_heading_renders_clean(self) -> None:
        case = self.data["singleHeading"]
        self.assertEqual(len(case["headings"]), 1)
        heading = case["headings"][0]
        self.assertEqual(heading["className"], "kt-md-heading kt-md-h3")
        self.assertEqual(heading["text"].strip(), "완료 요약")
        self.assertNotIn("###", heading["text"])
        self.assertNotIn("###", case["html"])

    def test_mixed_text_and_heading(self) -> None:
        case = self.data["mixedHeading"]
        self.assertEqual(len(case["headings"]), 1)
        heading = case["headings"][0]
        self.assertEqual(heading["className"], "kt-md-heading kt-md-h3")
        self.assertEqual(heading["text"].strip(), "완료 요약")
        self.assertIn("요약을 시작합니다.", case["root"]["text"])
        self.assertIn("마지막 줄", case["root"]["text"])
        self.assertNotIn("###", case["html"])

    def test_h1_and_h4_levels(self) -> None:
        case = self.data["h1h4"]
        self.assertEqual(len(case["headings"]), 2)
        classes = [h["className"] for h in case["headings"]]
        self.assertEqual(classes, ["kt-md-heading kt-md-h1", "kt-md-heading kt-md-h4"])
        self.assertEqual(case["headings"][0]["text"].strip(), "H1 제목")
        self.assertEqual(case["headings"][1]["text"].strip(), "H4 제목")

    def test_local_file_link_renders_clean_chip(self) -> None:
        case = self.data["fileRef"]
        self.assertEqual(len(case["fileRefs"]), 1)
        chip = case["fileRefs"][0]
        self.assertEqual(chip["tag"], "span")
        self.assertEqual(chip["text"].strip(), "roadmap.md")
        self.assertEqual(case["links"], [])
        self.assertNotIn("file://", case["html"])
        self.assertNotIn("/Users/kwak", case["html"])
        self.assertNotIn("file:///Users/kwak/docs/roadmap.md", case["root"]["text"])
        self.assertIn("문서를 참고하세요.", case["root"]["text"])

    def test_https_link_still_renders_anchor(self) -> None:
        case = self.data["httpsLink"]
        self.assertEqual(len(case["links"]), 1)
        anchor = case["links"][0]
        self.assertEqual(anchor["tag"], "a")
        self.assertEqual(anchor["href"], "https://github.com/insightflo/peers-bridge")
        self.assertEqual(anchor["text"].strip(), "GitHub")

    def test_fenced_code_block_is_protected(self) -> None:
        case = self.data["fenced"]
        self.assertEqual(case["headings"], [], "fenced code must not produce headings")
        self.assertEqual(case["fileRefs"], [], "fenced code must not produce file chips")
        self.assertIn("### not a heading", case["root"]["text"])
        self.assertIn("[x](file:///tmp/x)", case["root"]["text"])

    def test_xss_payload_is_escaped(self) -> None:
        case = self.data["xss"]
        self.assertEqual(len(case["fileRefs"]), 1)
        chip = case["fileRefs"][0]
        self.assertEqual(chip["tag"], "span")
        self.assertEqual(chip["text"], "<img src=x onerror=alert(1)>")
        self.assertIn("&lt;img", case["html"])
        self.assertNotIn("<img", case["html"])
        self.assertNotIn("</img>", case["html"])
        self.assertNotIn("file://", case["html"])

    def test_bold_code_and_mentions_preserved(self) -> None:
        case = self.data["preserve"]
        self.assertEqual([c["text"] for c in case["codes"]], ["npm test"])
        self.assertEqual([s["text"] for s in case["strongs"]], ["중요"])
        self.assertEqual([m["text"] for m in case["mentions"]], ["@alice"])
        self.assertNotIn("**", case["html"])

    def test_append_inline_rich_file_and_https(self) -> None:
        file_case = self.data["inlineFile"]
        self.assertEqual(len(file_case["fileRefs"]), 1)
        self.assertEqual(file_case["fileRefs"][0]["text"], "roadmap.md")
        self.assertEqual(file_case["anchors"], [])
        self.assertNotIn("file://", file_case["html"])

        https_case = self.data["inlineHttps"]
        self.assertEqual(len(https_case["anchors"]), 1)
        self.assertEqual(https_case["anchors"][0]["href"], "https://github.com/insightflo/peers-bridge")
        self.assertEqual(https_case["fileRefs"], [])

    def test_append_inline_rich_xss_escaped(self) -> None:
        case = self.data["inlineXss"]
        self.assertEqual(len(case["fileRefs"]), 1)
        self.assertEqual(case["fileRefs"][0]["text"], "<img src=x onerror=alert(1)>")
        self.assertNotIn("<img", case["html"])
        self.assertNotIn("file://", case["html"])


if __name__ == "__main__":
    unittest.main()
