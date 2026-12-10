from __future__ import annotations

import re
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
DASHBOARD = (ROOT / "dashboard.html").read_text(encoding="utf-8")


def telephony_dialog_markup() -> str:
    match = re.search(
        r'<dialog id="telephonySettingsDialog".*?</dialog>',
        DASHBOARD,
        re.S,
    )
    if match is None:
        raise AssertionError("telephony settings dialog is missing")
    return match.group(0)


class DashboardTelephonyUiTest(unittest.TestCase):
    def test_inline_scripts_pass_node_check(self) -> None:
        node = shutil.which("node")
        if node is None:
            self.skipTest("node is required for the dashboard inline-JS syntax check")
        scripts = re.findall(r"<script[^>]*>(.*?)</script>", DASHBOARD, re.S | re.I)
        self.assertGreaterEqual(len(scripts), 1)
        for index, script in enumerate(scripts):
            with self.subTest(script=index):
                with tempfile.NamedTemporaryFile("w", suffix=".js", encoding="utf-8", delete=False) as handle:
                    handle.write(script)
                    script_path = Path(handle.name)
                try:
                    result = subprocess.run(
                        [node, "--check", str(script_path)],
                        capture_output=True,
                        text=True,
                        check=False,
                    )
                    self.assertEqual(result.returncode, 0, result.stderr)
                finally:
                    script_path.unlink(missing_ok=True)

    def test_required_telephony_element_ids_exist(self) -> None:
        required_ids = [
            "telephonyAppBtn",
            "openTelephonySettingsFromToken",
            "telephonySettingsDialog",
            "telephonyEnabledToggle",
            "telephonyWebhookUrl",
            "telephonySecretDisplay",
            "telephonyRevealSecretBtn",
            "telephonyRotateSecretBtn",
            "telephonyTestBtn",
            "telephonyDefaultPeer",
            "telephonyMaxPerHour",
            "telephonyAllowedNumbers",
        ]
        for element_id in required_ids:
            with self.subTest(element_id=element_id):
                self.assertIn(f'id="{element_id}"', DASHBOARD)

    def test_desktop_and_token_entry_points_are_wired_in_order(self) -> None:
        telephony_topbar = DASHBOARD.index('id="telephonyAppBtn"')
        install_button = DASHBOARD.index('id="installAppBtn"')
        self.assertLess(telephony_topbar, install_button)
        self.assertIn('id="telephonyAppBtnLabel"', DASHBOARD)
        self.assertIn('id="telephonyActiveDot"', DASHBOARD)

        voice_token_button = DASHBOARD.index('id="openVoiceSettingsFromToken"')
        telephony_token_button = DASHBOARD.index('id="openTelephonySettingsFromToken"')
        self.assertLess(voice_token_button, telephony_token_button)

    def test_mobile_menu_has_telephony_entry_after_voice_settings(self) -> None:
        start = DASHBOARD.index("function renderMobileMenuSheet()")
        end = DASHBOARD.index("if ($('mobileMenuBtn')", start)
        block = DASHBOARD[start:end]
        voice_index = block.index("음성 · 목소리 · 통화 설정")
        telephony_index = block.index("전화·문자(010) 연동")
        self.assertLess(voice_index, telephony_index)
        self.assertIn("telephonyConfigCache?.enabled", block)
        self.assertIn("void openTelephonySettingsDialog()", block)

    def test_telephony_uses_live_peers_and_required_json_post_bodies(self) -> None:
        self.assertIn("peers().filter(peer => peer && !isHuman(peer))", DASHBOARD)
        self.assertNotIn("state.peers", DASHBOARD)
        reveal_call = re.compile(
            r"api\('/api/telephony/config/reveal',\s*\{\s*method:\s*'POST',\s*body:\s*'\{\}'\s*\}\)"
        )
        test_call = re.compile(
            r"api\('/api/telephony/test',\s*\{\s*method:\s*'POST',\s*body:\s*'\{\}'\s*\}\)"
        )
        self.assertRegex(DASHBOARD, reveal_call)
        self.assertRegex(DASHBOARD, test_call)
        self.assertIn("api('/api/telephony/config', { method: 'PUT', body: JSON.stringify(payload) })", DASHBOARD)
        self.assertIn("api('/api/telephony/config', { method: 'DELETE' })", DASHBOARD)

    def test_no_dynamic_innerhtml_or_operator_only_setup_instructions(self) -> None:
        self.assertNotIn("innerHTML", DASHBOARD)
        dialog = telephony_dialog_markup()
        for forbidden in ("SSH", "ssh", ".env", "CLI", "터미널", "환경변수"):
            with self.subTest(forbidden=forbidden):
                self.assertNotIn(forbidden, dialog)

    def test_telephony_dialog_uses_safe_dom_builders(self) -> None:
        self.assertIn("document.createElement('option')", DASHBOARD)
        self.assertIn("systemOpt.textContent", DASHBOARD)
        self.assertIn("opt.textContent", DASHBOARD)
        self.assertIn("sel.textContent = ''", DASHBOARD)

    def test_korean_english_static_language_wiring(self) -> None:
        expected_language_keys = [
            "telephonyAppBtnLabel",
            "openTelephonySettingsFromToken",
            "telephonySettingsTitle",
            "telephonySettingsDesc",
            "telephonyEnableTitle",
            "telephonyEnableDesc",
            "telephonyConnTitle",
            "telephonySetupGuide1",
            "telephonySetupGuide2",
            "telephonyWebhookLabel",
            "telephonyCopyUrlBtn",
            "telephonySecretLabel",
            "telephonyRevealSecretBtn",
            "telephonyCopySecretBtn",
            "telephonyRotateSecretBtn",
            "telephonySafetyTitle",
            "telephonyDefaultPeerLabel",
            "telephonyMaxPerHourLabel",
            "telephonyAllowedNumbersLabel",
            "telephonyAllowedNumbersHint",
            "telephonyTestBtn",
            "telephonyClearBtn",
            "telephonyCloseBtn",
            "telephonySaveBtn",
        ]
        lang_start = DASHBOARD.index("function applyStaticLang()")
        lang_end = DASHBOARD.index("function applyTheme(", lang_start)
        lang_block = DASHBOARD[lang_start:lang_end]
        for element_id in expected_language_keys:
            with self.subTest(element_id=element_id):
                direct = f"setTxt('#{element_id}'"
                kub_lbl = f"setTxt('#{element_id} .kub-lbl'"
                self.assertTrue(
                    direct in lang_block or kub_lbl in lang_block,
                    f"Missing static language wiring in applyStaticLang() for #{element_id} "
                    f"(expected {direct!r} or {kub_lbl!r})",
                )
        self.assertIn("setPh('telephonyAllowedNumbers'", lang_block)
        self.assertIn("renderTelephonyIfOpen()", lang_block)


if __name__ == "__main__":
    unittest.main()
