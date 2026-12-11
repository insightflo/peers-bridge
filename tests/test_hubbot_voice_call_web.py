"""Static and behavior tests for the HubBot AI-mode voice call + presence polish.

Gate 1 coverage:
  * zero ``innerHTML`` / ``outerHTML`` / ``insertAdjacentHTML`` writers in
    ``dashboard.html`` and every inline script passes ``node --check``
  * ``#ktmCallBtn`` is gated to ``hb.mode === 'autonomous'`` in both
    ``applyHubBotHeaderVisibility`` and ``syncMessengerHeaderActions``
  * the ``#ktmCallBtn`` click handler resolves ``direct:hubbot`` through
    ``peerOrHubBotById`` so the synthetic HubBot peer reaches ``startVoiceCall``
  * ``sendTurnCallMessage`` marks turn sends with ``voice_call: true``
  * ``roomTypingPeers`` never emits a duplicate ``'hubbot'`` entry
  * ``hubBotPeer`` carries ``activity_updated_at`` and local optimistic work
    state clears naturally with the optimistic message queue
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

FORBIDDEN_HTML_WRITERS = ("innerHTML", "outerHTML", "insertAdjacentHTML")


def _extract_scripts(html: str) -> list[str]:
    return [m.group(1) for m in re.finditer(r"<script\b[^>]*>([\s\S]*?)</script>", html, re.IGNORECASE)]


def _extract_function(html: str, name: str) -> str:
    """Return the full ``function name(...) { ... }`` source using brace matching."""
    match = re.search(r"(?:^|\n)((?:async\s+)?function\s+" + re.escape(name) + r"\s*\()", html)
    if not match:
        raise AssertionError(f"function {name} not found")
    start = match.start(1)
    brace = html.index("{", match.end(1) - 1)
    depth = 0
    for index in range(brace, len(html)):
        char = html[index]
        if char == "{":
            depth += 1
        elif char == "}":
            depth -= 1
            if depth == 0:
                return html[start : index + 1]
    raise AssertionError(f"unbalanced braces for {name}")


def _run_node_json(js_body: str) -> dict:
    node = shutil.which("node")
    if node is None:
        raise unittest.SkipTest("node is required for HubBot voice call behavior tests")
    with tempfile.NamedTemporaryFile("w", suffix=".js", encoding="utf-8", delete=True) as fh:
        fh.write(js_body)
        fh.flush()
        proc = subprocess.run([node, fh.name], capture_output=True, text=True, check=False)
    if proc.returncode != 0:
        raise AssertionError(f"Node execution failed (rc={proc.returncode}):\n{proc.stderr}")
    return json.loads(proc.stdout)


class HubBotVoiceCallWebStaticTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.html = DASHBOARD_PATH.read_text(encoding="utf-8")

    def test_zero_html_writer_primitives(self) -> None:
        for forbidden in FORBIDDEN_HTML_WRITERS:
            with self.subTest(forbidden=forbidden):
                self.assertNotIn(forbidden, self.html)

    def test_all_script_blocks_pass_node_check(self) -> None:
        node = shutil.which("node")
        if node is None:
            self.skipTest("node is required for inline script checks")
        scripts = _extract_scripts(self.html)
        self.assertGreaterEqual(len(scripts), 2)
        for idx, script in enumerate(scripts):
            if not script.strip():
                continue
            with self.subTest(script_index=idx):
                with tempfile.NamedTemporaryFile("w", suffix=".js", encoding="utf-8", delete=True) as fh:
                    fh.write(script)
                    fh.flush()
                    proc = subprocess.run([node, "--check", fh.name], capture_output=True, text=True)
                    self.assertEqual(proc.returncode, 0, f"script[{idx}] failed node --check: {proc.stderr}")

    def test_call_button_gated_to_autonomous_mode(self) -> None:
        apply_fn = _extract_function(self.html, "applyHubBotHeaderVisibility")
        self.assertIn("hb.mode !== 'autonomous'", apply_fn)
        self.assertIn("callBtn.hidden = hb.mode !== 'autonomous'", apply_fn)
        self.assertIn("$('ktmCallBtn')", apply_fn)
        # ktmCallBtn must no longer be unconditionally hidden in the bulk loop.
        self.assertNotIn("'ktmNotifyBtn','ktmCallBtn'", apply_fn)

        sync_fn = _extract_function(self.html, "syncMessengerHeaderActions")
        self.assertIn("isHubBotRoom(cfg.id)", sync_fn)
        self.assertIn("hbMode === 'autonomous'", sync_fn)
        self.assertIn("ktmCallBtn.hidden = !showCall", sync_fn)
        # The renderer resolves direct:hubbot through the synthetic peer resolver so
        # the call/header state is computed from HubBot, not a missing broker peer.
        self.assertIn(
            "peers().find(p => p.id === cfg.members[0]) || peerOrHubBotById(cfg.members[0])",
            self.html,
        )

    def test_call_click_resolves_hubbot_through_peer_resolver(self) -> None:
        start = self.html.index("if ($('ktmCallBtn')) {")
        block = self.html[start : start + 700]
        self.assertIn("const targetId = text(cfg.members[0]);", block)
        self.assertIn("peers().find(p => p.id === targetId)", block)
        self.assertIn("peerOrHubBotById(targetId)", block)
        self.assertIn("void startVoiceCall(peer)", block)

    def test_turn_call_sends_voice_call_flag(self) -> None:
        fn = _extract_function(self.html, "sendTurnCallMessage")
        self.assertIn("voice_call: true", fn)
        self.assertIn("api('/api/messages'", fn)

    def test_room_typing_peers_dedupes_hubbot(self) -> None:
        fn = _extract_function(self.html, "roomTypingPeers")
        self.assertIn("!out.some(x => x.id === 'hubbot')", fn)
        self.assertIn("id: 'hubbot'", fn)
        self.assertIn("hubBotOptimisticWorking()", fn)
        # Guard must live inside the HubBot push site so it produces at most one row.
        guard = fn.index("!out.some(x => x.id === 'hubbot')")
        push = fn.index("id: 'hubbot'")
        self.assertLess(guard, push)

    def test_hub_bot_peer_carries_activity_stamp_and_optimistic_state(self) -> None:
        fn = _extract_function(self.html, "hubBotPeer")
        self.assertIn("activity_updated_at:", fn)
        self.assertIn("hb.activity_updated_at || null", fn)
        self.assertIn("hubBotOptimisticWorking()", fn)

        optimistic = _extract_function(self.html, "hubBotOptimisticWorking")
        self.assertIn("optimisticListForRoom(optimisticMessages, HUBBOT_ROOM_ID)", optimistic)
        self.assertIn("activity: 'working'", optimistic)
        self.assertIn("activity_updated_at: Date.now()", optimistic)

        # Composer submit seeds the optimistic queue that drives that local state.
        start = self.html.index("$('ktmForm').addEventListener('submit'")
        block = self.html[start : start + 3000]
        self.assertIn("optimisticAdd(optimisticMessages", block)
        self.assertIn("renderMessenger(true)", block)


class HubBotVoiceCallWebBehaviorTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.html = DASHBOARD_PATH.read_text(encoding="utf-8")

    def test_apply_hub_bot_header_visibility_shows_call_only_when_autonomous(self) -> None:
        fn = _extract_function(self.html, "applyHubBotHeaderVisibility")
        js = (
            "const store = Object.create(null);\n"
            "const $ = id => (store[id] || (store[id] = {hidden: false, classList: {toggle: () => {}}, setAttribute: () => {}, title: ''}));\n"
            "const t = (ko, en) => ko;\n"
            "const setKubBtnLabel = () => {};\n"
            + fn
            + "\nconst call = $('ktmCallBtn');\n"
            "applyHubBotHeaderVisibility({mode: 'autonomous', display_name: 'HubBot'});\n"
            "const autonomousHidden = call.hidden;\n"
            "applyHubBotHeaderVisibility({mode: 'manual', display_name: 'HubBot'});\n"
            "const manualHidden = call.hidden;\n"
            "console.log(JSON.stringify({autonomousHidden, manualHidden}));\n"
        )
        result = _run_node_json(js)
        self.assertFalse(result["autonomousHidden"], "call button must show in autonomous mode")
        self.assertTrue(result["manualHidden"], "call button must hide outside autonomous mode")


if __name__ == "__main__":
    unittest.main()
