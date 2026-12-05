from __future__ import annotations

import re
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
DASHBOARD = (ROOT / "dashboard.html").read_text(encoding="utf-8")


class DashboardHistoryFooterI18nTest(unittest.TestCase):
    def test_footer_markup_uses_i18n_keys_without_hardcoded_copy(self) -> None:
        footer = re.search(r'<div id="ktmHistoryFoot".*?</div>', DASHBOARD, re.S)
        self.assertIsNotNone(footer)
        markup = footer.group(0)
        self.assertIn('data-i18n="chat.history.footer"', markup)
        self.assertIn('data-i18n="chat.history.open_all_room"', markup)
        self.assertNotIn('전체 대화기록 (읽기 전용)', markup)
        self.assertNotIn('📢 전체 대화방으로', markup)

    def test_footer_keys_have_korean_and_english_copy(self) -> None:
        expected = {
            "chat.history.footer": ("전체 대화기록", "All History (read-only)"),
            "chat.history.open_all_room": ("전체 대화방으로", "Open All Room"),
        }
        for key, (ko_fragment, en_fragment) in expected.items():
            with self.subTest(key=key):
                pattern = "'" + re.escape(key) + r"':\s*\{\s*ko:\s*'([^']+)',\s*en:\s*'([^']+)',\s*\}"
                match = re.search(pattern, DASHBOARD, re.S)
                self.assertIsNotNone(match)
                self.assertIn(ko_fragment, match.group(1))
                self.assertIn(en_fragment, match.group(2))

    def test_static_language_pass_applies_data_i18n_keys(self) -> None:
        self.assertIn("document.querySelectorAll('[data-i18n]')", DASHBOARD)
        self.assertIn("I18N[node.dataset.i18n]", DASHBOARD)

    def test_static_text_helper_supports_compound_selectors(self) -> None:
        self.assertIn("const setTxt = (sel, ko, en) => { const n = document.querySelector(sel);", DASHBOARD)
        self.assertNotIn("sel.slice(1)", DASHBOARD)

    def test_bot_manager_editor_back_navigation(self) -> None:
        matches = re.findall(r"setTxt\('#clearSelection',[^\n]+", DASHBOARD)
        self.assertEqual(len(matches), 1)
        self.assertIn("← 봇 목록", matches[0])
        self.assertIn("← Back to list", matches[0])
        self.assertIn("if (next === 'peers' && selected) selectPeer('',{switchTab:false});", DASHBOARD)
        self.assertIn(".editor-back-bar{position:sticky;", DASHBOARD)

    def test_github_star_prompt_with_already_starred_exclusion(self) -> None:
        self.assertIn('id="starBanner"', DASHBOARD)
        self.assertIn('id="installStarBox"', DASHBOARD)
        self.assertIn('id="updateStarBox"', DASHBOARD)
        self.assertIn("https://github.com/insightflo/peers-bridge", DASHBOARD)
        self.assertIn("function markGithubStarred()", DASHBOARD)
        self.assertIn("function snoozeGithubStarBanner()", DASHBOARD)
        self.assertIn("이미 했어요", DASHBOARD)
        self.assertIn("Already starred", DASHBOARD)


if __name__ == "__main__":
    unittest.main()
