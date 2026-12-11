"""Static regression tests for Headless CLI surfacing in web UI and docs.

Headless CLI mode (``peers connect --headless <cli>``) must be presented
alongside the existing Herdr (``--herdr``) and ACP (``--acp``) modes without
weakening any existing ``--cli`` / ``--herdr`` string assertions.
"""

from __future__ import annotations

import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
DASHBOARD = (ROOT / "dashboard.html").read_text(encoding="utf-8")
README_EN = (ROOT / "README.md").read_text(encoding="utf-8")
README_KO = (ROOT / "README.ko.md").read_text(encoding="utf-8")
SKILL = (ROOT / "skills" / "peers" / "SKILL.md").read_text(encoding="utf-8")

FORBIDDEN_HTML_WRITERS = ("innerHTML", "outerHTML", "insertAdjacentHTML")


def _function_body(source: str, name: str) -> str:
    """Return the JS function body for ``function <name>(...)``."""
    match = re.search(
        r"function\s+" + re.escape(name) + r"\s*\((?:[^()]|\([^)]*\))*\)\s*\{",
        source,
    )
    if match is None:
        raise AssertionError(f"missing function {name} in dashboard.html")
    start = match.end() - 1
    depth = 0
    for idx in range(start, len(source)):
        char = source[idx]
        if char == "{":
            depth += 1
        elif char == "}":
            depth -= 1
            if depth == 0:
                return source[start : idx + 1]
    raise AssertionError(f"unterminated function {name}")


class DashboardHeadlessSurfaceTests(unittest.TestCase):
    def test_build_peers_headless_snippet_emits_headless_flag(self) -> None:
        body = _function_body(DASHBOARD, "buildPeersHeadlessSnippet")
        self.assertIn("--headless ", body)
        self.assertIn("--setup-mcp", body)
        self.assertIn("--name ", body)

    def test_grok_is_a_selectable_cli(self) -> None:
        body = _function_body(DASHBOARD, "buildCliBotAgentSnippet")
        self.assertIn("'grok'", body)
        legacy = _function_body(DASHBOARD, "buildLegacyCliBotAgentSnippet")
        self.assertIn("'grok'", legacy)
        # Dashboard PC bot picker exposes Grok.
        self.assertIn('data-pc-bot="grok"', DASHBOARD)

    def test_headless_herdr_and_acp_guidance_is_present(self) -> None:
        for needle in (
            "Headless CLI",
            "--headless",
            "허더",
            "--herdr",
            "ACP",
            "--acp",
        ):
            self.assertIn(needle, DASHBOARD, f"dashboard.html missing guidance: {needle}")
        self.assertIn("mcpPcIoModePills", DASHBOARD)
        self.assertIn("data-io-mode=\"headless\"", DASHBOARD)
        self.assertIn("data-io-mode=\"herdr\"", DASHBOARD)
        self.assertIn("data-io-mode=\"acp\"", DASHBOARD)

    def test_install_wizard_mentions_headless_mode(self) -> None:
        self.assertIn("buildPeersHeadlessSnippet({ cli: 'auto'", DASHBOARD)
        self.assertIn("Headless CLI 모드 연결", DASHBOARD)

    def test_existing_cli_and_herdr_snippets_are_preserved(self) -> None:
        # Gate 1: existing snippets must keep their verbatim form.
        self.assertIn(
            "connect --env-file ~/.peers-bridge/hub.env --cli ' + cli + ' --name '",
            DASHBOARD,
        )
        self.assertIn("connect --env-file ~/.peers-bridge/hub.env --herdr", DASHBOARD)

    def test_no_raw_html_injection_apis(self) -> None:
        hits = [name for name in FORBIDDEN_HTML_WRITERS if name in DASHBOARD]
        self.assertEqual(hits, [], f"dashboard.html must not use raw HTML writers: {hits}")


class DocsHeadlessModeTests(unittest.TestCase):
    def _assert_docs(self, text: str) -> None:
        self.assertIn("--headless", text)
        self.assertIn("--herdr", text)
        self.assertIn("--acp", text)
        self.assertIn("--cli", text)
        self.assertIn("grok", text.lower())

    def test_readme_documents_headless_alongside_herdr_and_acp(self) -> None:
        self._assert_docs(README_EN)
        self.assertIn("Headless CLI", README_EN)
        self.assertIn("Herdr Bridge", README_EN)
        self.assertIn("ACP", README_EN)

    def test_readme_ko_documents_headless_alongside_herdr_and_acp(self) -> None:
        self._assert_docs(README_KO)
        self.assertIn("Headless CLI", README_KO)
        self.assertIn("Herdr", README_KO)

    def test_skill_documents_headless_alongside_herdr_and_acp(self) -> None:
        self._assert_docs(SKILL)
        self.assertIn("Headless CLI", SKILL)
        self.assertIn("--headless-cmd", SKILL)


if __name__ == "__main__":
    unittest.main()
