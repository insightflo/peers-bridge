"""Regression tests for Web human approval cards, chat link safety dialog, and 010 companion guide."""

from __future__ import annotations

import json
import re
import subprocess
import tempfile
from pathlib import Path
import unittest

REPO_ROOT = Path(__file__).resolve().parent.parent
DASHBOARD_PATH = REPO_ROOT / "dashboard.html"


def _extract_scripts(html: str) -> list[str]:
    return [m.group(1) for m in re.finditer(r"<script\b[^>]*>([\s\S]*?)</script>", html, re.IGNORECASE)]


def _extract_js_block(html: str, start_marker: str, end_marker: str) -> str:
    start = html.index(start_marker)
    end = html.index(end_marker, start)
    return html[start:end]


class ApprovalAndLinkSafetyWebTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.html = DASHBOARD_PATH.read_text(encoding="utf-8")

    def test_inline_scripts_pass_node_check_and_zero_innerhtml(self) -> None:
        self.assertNotIn("innerHTML", self.html)
        scripts = _extract_scripts(self.html)
        self.assertGreater(len(scripts), 0)
        for idx, code in enumerate(scripts):
            if not code.strip():
                continue
            with tempfile.NamedTemporaryFile("w", suffix=".js", encoding="utf-8", delete=True) as fh:
                fh.write(code)
                fh.flush()
                proc = subprocess.run(["node", "--check", fh.name], capture_output=True, text=True)
                self.assertEqual(proc.returncode, 0, f"script[{idx}] failed node --check: {proc.stderr}")

    def test_approval_cards_sse_cache_and_api_wiring(self) -> None:
        self.assertIn('id="ktmApprovalBanner"', self.html)
        self.assertIn("function approvalForMessage(", self.html)
        self.assertIn("kt-approval-card", self.html)
        self.assertIn("/api/approvals/", self.html)
        self.assertIn("/decide", self.html)
        self.assertIn("(mePeer() && mePeer().id) || 'dashboard'", self.html)
        self.assertNotIn("myPeerId()", self.html)
        # msgSig must include approval state for live SSE cache invalidation
        sig_block = _extract_js_block(self.html, "const msgSig = [", "].join('|');")
        self.assertIn("displayed?.approvals", sig_block)
        self.assertIn("a.status", sig_block)
        self.assertIn("a.relay_message_id", sig_block)
        # Banner must sit above .ktm-log-wrap inside #messengerDialog
        banner_pos = self.html.index('id="ktmApprovalBanner"')
        log_wrap_pos = self.html.index('class="ktm-log-wrap"')
        self.assertLess(banner_pos, log_wrap_pos)

    def test_link_safety_dialog_and_node_runtime_classification(self) -> None:
        self.assertIn('id="linkSafetyDialog"', self.html)
        self.assertIn("/api/link-safety?url=", self.html)
        self.assertIn("openLinkWithSafetyCheck(", self.html)

        js_funcs = _extract_js_block(
            self.html,
            "function assessLinkSafetyLocal(",
            "let linkSafetyState =",
        )
        runner = (
            "const text = v => v == null ? '' : String(v);\n"
            + js_funcs
            + """
const cases = {
  safe: assessLinkSafetyLocal('https://example.com/docs'),
  http: assessLinkSafetyLocal('http://example.com/docs'),
  rawIp: assessLinkSafetyLocal('https://1.2.3.4/path'),
  shortener: assessLinkSafetyLocal('https://bit.ly/abc'),
  punycode: assessLinkSafetyLocal('https://xn--80ak6aa92e.com'),
  jsScheme: assessLinkSafetyLocal('javascript:alert(1)'),
  dataScheme: assessLinkSafetyLocal('data:text/html,hi'),
  creds: assessLinkSafetyLocal('https://google.com@evil.example/login'),
  loopback: assessLinkSafetyLocal('http://127.0.0.1:7899/admin'),
  metadataInternal: assessLinkSafetyLocal('https://metadata.google.internal/'),
  dotLocal: assessLinkSafetyLocal('https://printer.local/'),
  ipv6Priv: assessLinkSafetyLocal('https://[fc00::1]/'),
  publicFcDomain: assessLinkSafetyLocal('https://fcm.googleapis.com/fcm'),
  apk: assessLinkSafetyLocal('https://example.com/app.apk'),
  mismatch: assessLinkSafetyLocal('https://evil.example.net/login', 'https://example.com/login'),
  matchSubdomain: assessLinkSafetyLocal('https://accounts.example.com/login', 'example.com'),
  benignReadme: assessLinkSafetyLocal('https://github.com/insightflo/peers-bridge', 'README.md'),
  merged: mergeLinkSafetyAssessment(
    assessLinkSafetyLocal('http://bit.ly/demo'),
    {
      risk: 'danger',
      reasons: [
        { code: 'url_shortener', severity: 'caution', ko: '서버 단축', en: 'Server shortener' },
        { code: 'executable_download', severity: 'danger', ko: '실행파일', en: 'Executable' }
      ]
    }
  )
};
console.log(JSON.stringify(cases));
"""
        )
        proc = subprocess.run(["node", "-e", runner], capture_output=True, text=True, check=True)
        out = json.loads(proc.stdout)
        self.assertEqual(out["safe"]["verdict"], "safe")
        self.assertEqual(out["http"]["verdict"], "caution")
        self.assertIn("insecure_http", [r["code"] for r in out["http"]["reasons"]])
        self.assertEqual(out["rawIp"]["verdict"], "caution")
        self.assertIn("raw_ip_host", [r["code"] for r in out["rawIp"]["reasons"]])
        self.assertEqual(out["shortener"]["verdict"], "caution")
        self.assertEqual(out["punycode"]["verdict"], "caution")
        self.assertIn("punycode_domain", [r["code"] for r in out["punycode"]["reasons"]])
        self.assertEqual(out["jsScheme"]["verdict"], "danger")
        self.assertIn("unsafe_scheme", [r["code"] for r in out["jsScheme"]["reasons"]])
        self.assertEqual(out["dataScheme"]["verdict"], "danger")
        self.assertEqual(out["creds"]["verdict"], "danger")
        self.assertIn("embedded_credentials", [r["code"] for r in out["creds"]["reasons"]])
        self.assertEqual(out["loopback"]["verdict"], "danger")
        self.assertIn("private_host", [r["code"] for r in out["loopback"]["reasons"]])
        self.assertEqual(out["metadataInternal"]["verdict"], "danger")
        self.assertEqual(out["dotLocal"]["verdict"], "danger")
        self.assertEqual(out["ipv6Priv"]["verdict"], "danger")
        self.assertEqual(out["publicFcDomain"]["verdict"], "safe")
        self.assertEqual(out["apk"]["verdict"], "danger")
        self.assertIn("executable_download", [r["code"] for r in out["apk"]["reasons"]])
        self.assertEqual(out["mismatch"]["verdict"], "danger")
        self.assertIn("label_mismatch", [r["code"] for r in out["mismatch"]["reasons"]])
        self.assertEqual(out["matchSubdomain"]["verdict"], "safe")
        self.assertEqual(out["benignReadme"]["verdict"], "safe")
        # Live server `risk: "danger"` must upgrade merged verdict and dedupe by code
        self.assertEqual(out["merged"]["verdict"], "danger")
        shortener_reasons = [r for r in out["merged"]["reasons"] if r["code"] == "url_shortener"]
        self.assertEqual(len(shortener_reasons), 1)
        self.assertEqual(shortener_reasons[0]["ko"], "서버 단축")

    def test_telephony_companion_guide_ko_en_and_no_forbidden_terms(self) -> None:
        m = re.search(
            r'<dialog\s+id="telephonySettingsDialog"[\s\S]*?</dialog>',
            self.html,
        )
        self.assertIsNotNone(m)
        dialog_html = m.group(0)
        self.assertIn('id="telephonyCompanionGuide"', dialog_html)
        self.assertIn("android-call-agent", dialog_html)
        self.assertIn("Tasker", dialog_html)
        self.assertIn("MacroDroid", dialog_html)
        for bad in ("SSH", "ssh", ".env", "CLI", "터미널", "환경변수"):
            self.assertNotIn(bad, dialog_html)
        self.assertIn("setTxt('#telephonyCompanionGuide'", self.html)


if __name__ == "__main__":
    unittest.main()
