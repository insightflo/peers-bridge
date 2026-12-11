"""Static and behavior checks for hiding completed task rooms in the web dashboard."""

from __future__ import annotations

import re
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
DASHBOARD_PATH = ROOT / "dashboard.html"

FORBIDDEN_HTML_WRITERS = ("innerHTML", "outerHTML", "insertAdjacentHTML")


def _extract_scripts(html: str) -> list[str]:
    return [m.group(1) for m in re.finditer(r"<script\b[^>]*>([\s\S]*?)</script>", html, re.IGNORECASE)]


def _extract_between(text: str, start_marker: str, end_marker: str) -> str:
    start = text.index(start_marker)
    end = text.index(end_marker, start) + len(end_marker)
    return text[start:end]


class HideCompletedTaskRoomsWebTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.html = DASHBOARD_PATH.read_text(encoding="utf-8")

    def test_zero_forbidden_html_writers(self) -> None:
        for forbidden in FORBIDDEN_HTML_WRITERS:
            with self.subTest(forbidden=forbidden):
                self.assertNotIn(forbidden, self.html)

    def test_all_script_blocks_pass_node_check(self) -> None:
        node = shutil.which("node")
        if node is None:
            self.skipTest("node is required for inline script checks")
        scripts = _extract_scripts(self.html)
        self.assertGreaterEqual(len(scripts), 1)
        for idx, script in enumerate(scripts):
            if not script.strip():
                continue
            with self.subTest(script_index=idx):
                with tempfile.NamedTemporaryFile("w", suffix=".js", encoding="utf-8", delete=True) as fh:
                    fh.write(script)
                    fh.flush()
                    proc = subprocess.run([node, "--check", fh.name], capture_output=True, text=True)
                    self.assertEqual(proc.returncode, 0, f"script[{idx}] failed node --check: {proc.stderr}")

    def test_storage_key_and_api_contract_present(self) -> None:
        for token in (
            "peers_bridge.hiddenTaskRooms",
            "/api/rooms/hidden",
            "/api/rooms/hide-completed",
            "hidden_room_ids",
            "auto_hide_completed",
            "POST",
            "PUT",
        ):
            with self.subTest(token=token):
                self.assertIn(token, self.html)

    def test_fail_open_statuses_for_legacy_hubs(self) -> None:
        for status in ("404", "405", "501"):
            with self.subTest(status=status):
                self.assertIn(status, self.html)
        self.assertIn("isHiddenTaskRoomsApiUnsupported", self.html)

    def test_bulk_and_individual_controls_present(self) -> None:
        for control_id in (
            "ktmBulkHideCompletedBtn",
            "ktmAutoHideCompletedBtn",
            "ktmToggleHiddenCompletedBtn",
            "ktmRestoreAllCompletedBtn",
            "ktmHideTaskRoomBtn",
        ):
            with self.subTest(control_id=control_id):
                self.assertIn(control_id, self.html)
        self.assertIn("hide-task-room", self.html)
        self.assertIn("restore-task-room", self.html)

    def test_task_section_header_survives_all_hidden(self) -> None:
        self.assertIn("if (taskItems.length || hiddenCompletedTaskRooms.length) {", self.html)
        self.assertIn("const hiddenCompletedTaskRooms = taskItemsAll.filter", self.html)

    def test_sidebar_memo_signature_includes_hidden_state(self) -> None:
        signature = _extract_between(self.html, "const sidebarSig = [", "].join('|');")
        for token in (
            "hiddenTaskRoomPrefs.hidden_room_ids.length",
            "hiddenTaskRoomPrefs.hidden_room_ids.join(',')",
            "hiddenTaskRoomPrefs.auto_hide_completed",
            "showHiddenCompletedTaskRooms",
        ):
            with self.subTest(token=token):
                self.assertIn(token, signature)

    def test_individual_restore_keeps_other_completed_rooms_hidden(self) -> None:
        restore = _extract_between(self.html, "function restoreCompletedTaskRoom(roomId) {", "\n}")
        self.assertIn("auto_hide_completed: false", restore)
        self.assertIn("hidden_room_ids", restore)
        self.assertIn("id !== roomId", restore)
        self.assertIn("isCompletedTaskRoom(id)", restore)


if __name__ == "__main__":
    unittest.main()
