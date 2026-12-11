"""Static and behavior tests for HubBot working/typing presence + topology node.

Covers Gate 1 requirements:
  * zero innerHTML/outerHTML/insertAdjacentHTML writers in ``dashboard.html``
  * both inline scripts pass ``node --check``
  * the canonical typing entry shape emitted by ``roomTypingPeers`` for
    ``direct:hubbot`` (consumed by ``syncTypingHost``, ``makeTypingSidebarEl``,
    ``workingBotsForRoom`` / ``renderMessengerTypingBar`` / ``renderMessengerWorkBar``)
  * the dedicated ``topologyPeers()`` composer (never injected into peers())
  * HubBot path registration + ``direct:hubbot`` click-through in ``renderTopology``
  * HubBot working state in ``updateWorkingLight`` without polluting ``botPeers()``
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
FORBIDDEN_EVAL = ("eval(", "new Function")


def _extract_scripts(html: str) -> list[str]:
    return [m.group(1) for m in re.finditer(r"<script\b[^>]*>([\s\S]*?)</script>", html, re.IGNORECASE)]


def _extract_function(html: str, name: str) -> str:
    """Return the full ``function name(...) { ... }`` source using brace matching."""
    match = re.search(r"(?:^|\n)(function\s+" + re.escape(name) + r"\s*\()", html)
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
        raise unittest.SkipTest("node is required for HubBot presence behavior tests")
    with tempfile.NamedTemporaryFile("w", suffix=".js", encoding="utf-8", delete=True) as fh:
        fh.write(js_body)
        fh.flush()
        proc = subprocess.run([node, fh.name], capture_output=True, text=True, check=False)
    if proc.returncode != 0:
        raise AssertionError(f"Node execution failed (rc={proc.returncode}):\n{proc.stderr}")
    return json.loads(proc.stdout)


class HubBotPresenceWebStaticTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.html = DASHBOARD_PATH.read_text(encoding="utf-8")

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

    def test_zero_html_writer_primitives_and_no_eval(self) -> None:
        for forbidden in FORBIDDEN_HTML_WRITERS + FORBIDDEN_EVAL:
            with self.subTest(forbidden=forbidden):
                self.assertNotIn(forbidden, self.html)

    def test_hubbot_identity_helpers_exist(self) -> None:
        self.assertIn(
            'const isHubBot = peer => Boolean(peer && (peer.id === \'hubbot\' || peer.kind === \'hubbot\'));',
            self.html,
        )
        resolver = _extract_function(self.html, "peerOrHubBotById")
        self.assertIn("peers().find", resolver)
        self.assertIn("hubBotPeer(hb)", resolver)

    def test_room_typing_peers_emits_canonical_hubbot_entry(self) -> None:
        fn = _extract_function(self.html, "roomTypingPeers")
        for token in (
            "'direct:hubbot'",
            "hubBotSnapshot()",
            "hbTyping.activity === 'working'",
            "const hbPeer = hubBotPeer(hbTyping);",
            "{ bot: hbPeer, id: 'hubbot', name: hbPeer.display_name || '허브봇', phase: 'working'",
            "hbTyping.activity_updated_at",
            "Date.now()",
            "return out;",
        ):
            with self.subTest(token=token):
                self.assertIn(token, fn)
        # peerOrHubBotById must resolve the hubbot member on both room types.
        self.assertIn("peerOrHubBotById(memberId)", fn)

    def test_working_and_active_work_resolve_hubbot(self) -> None:
        working = _extract_function(self.html, "workingBotsForRoom")
        self.assertIn("peerOrHubBotById(memberId)", working)
        self.assertIn("roomTypingPeers(cfg, raw)", working)
        active = _extract_function(self.html, "activeWorkForRoom")
        self.assertIn("peerOrHubBotById(memberId)", active)

    def test_hubbot_sidebar_row_passes_typing_list(self) -> None:
        self.assertIn(
            "const hbCfg = {id:HUBBOT_ROOM_ID,type:'direct',name:hbSidebar.display_name,members:['hubbot'],sendTargets:['hubbot']};",
            self.html,
        )
        self.assertIn("const hbTypingList = roomTypingPeers(hbCfg, roomRawMessages(hbCfg, roomIdx));", self.html)
        self.assertIn("typingList: hbTypingList", self.html)
        # The pinned HubBot row must not hardcode an empty typing indicator again.
        hub_start = self.html.index("if (hbSidebar) {")
        hub_end = self.html.index("const memberActivity", hub_start)
        self.assertNotIn("typingList: null", self.html[hub_start:hub_end])

    def test_update_working_light_uses_hubbot_snapshot_without_botpeers_pollution(self) -> None:
        fn = _extract_function(self.html, "updateWorkingLight")
        self.assertIn("hbLight.activity === 'working'", fn)
        self.assertIn("botPeers()", fn)
        # botPeers()/peers()/filtered()/orderedPeers() must never synthesize HubBot.
        for name in ("peers", "orderedPeers", "botPeers"):
            with self.subTest(name=name):
                if name == "peers":
                    source = self.html[self.html.index("const peers = () =>") : self.html.index("\n", self.html.index("const peers = () =>"))]
                else:
                    source = _extract_function(self.html, name)
                self.assertNotIn("hubbot", source.lower())
        filtered_line = self.html[
            self.html.index("function filtered()") : self.html.index("\n", self.html.index("function filtered()"))
        ]
        self.assertNotIn("hubbot", filtered_line.lower())

    def test_topology_peers_is_dedicated_and_managed(self) -> None:
        fn = _extract_function(self.html, "topologyPeers")
        self.assertIn("const visible = filtered();", fn)
        self.assertIn("filter === 'offline'", fn)
        self.assertIn("const topologyHubBotPeer = { ...hubBotPeer(hb), managed: true };", fn)
        self.assertIn("return topologyHubBotPeer ? [...visible, topologyHubBotPeer] : visible;", fn)

    def test_render_topology_registers_hubbot_and_opens_direct_room(self) -> None:
        fn = _extract_function(self.html, "renderTopology")
        for token in (
            "const visible = topologyPeers(), count = visible.length;",
            "pruneLayout(new Set(topologyPeers().map((p) => p.id)))",
            "paths.set('hubbot',{x,y,d,center});",
            "if (isHubBot(peer)) openMessengerRoom('direct:hubbot');",
            "'data-act-state':act.state",
            "HubBot · ' + hubBotModeLabel(hubBotSnapshot())",
        ):
            with self.subTest(token=token):
                self.assertIn(token, fn)


class HubBotPresenceWebBehaviorTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.html = DASHBOARD_PATH.read_text(encoding="utf-8")

    def _harness(self, assertions: str, *, with_topology: bool = False) -> dict:
        functions = [
            _extract_function(self.html, "hubBotPeer"),
            _extract_function(self.html, "roomTypingPeers"),
        ]
        if with_topology:
            functions.insert(0, _extract_function(self.html, "topologyPeers"))
        script = (
            "const t = (ko, en) => ko;\n"
            "const text = value => value == null ? '' : String(value);\n"
            "const online = peer => Boolean(peer) && peer.status === 'online';\n"
            "const isHuman = peer => Boolean(peer) && peer.role === 'human';\n"
            "const isMuted = peer => Boolean(peer && peer.muted);\n"
            "const linkEndpointId = value => text(value);\n"
            "const isMeSender = () => false;\n"
            "const delivered = () => true;\n"
            "const peers = () => [];\n"
            "const peerActivity = peer => ({ state: (peer && peer.activity) === 'working' ? 'working' : 'idle', label: '', detail: '', since: 0 });\n"
            "const filtered = () => [{ id: 'bot-a', kind: 'openbot', role: 'openbot', status: 'online', managed: true }];\n"
            "const isHubBot = peer => Boolean(peer && (peer.id === 'hubbot' || peer.kind === 'hubbot'));\n"
            "let filter = 'all';\n"
            "let hbSnapshot = null;\n"
            "function hubBotSnapshot() { return hbSnapshot; }\n"
            + "\n\n".join(functions)
            + "\n\n"
            + assertions
        )
        return _run_node_json(script)

    def test_room_typing_peers_hubbot_entry_shape(self) -> None:
        result = self._harness(
            """
const hb = { id: 'hubbot', display_name: '허브봇', mode: 'autonomous', activity: 'working', activity_detail: '업무 배분 중', activity_updated_at: 1723456789000, online: true, avatar_id: 'spark', avatar_color: 'teal' };
hbSnapshot = hb;
const cfg = { id: 'direct:hubbot', type: 'direct', name: '허브봇', members: ['hubbot'], sendTargets: ['hubbot'] };
const direct = roomTypingPeers(cfg, []);
const groupCfg = { id: 'grp:x', type: 'group', name: 'x', members: ['bot-a', 'hubbot'], sendTargets: ['bot-a'] };
const group = roomTypingPeers(groupCfg, []);
const idle = (() => { hbSnapshot = { ...hb, activity: 'idle' }; return roomTypingPeers(cfg, []); })();
const noStamp = (() => { hbSnapshot = { ...hb, activity: 'working', activity_updated_at: undefined }; return roomTypingPeers(cfg, []); })();
const noDetail = (() => { hbSnapshot = { ...hb, activity: 'working', activity_detail: '' }; return roomTypingPeers(cfg, []); })();
console.log(JSON.stringify({ direct, group, idle, noStamp, noDetail }));
"""
        )
        direct = result["direct"]
        self.assertEqual(len(direct), 1)
        entry = direct[0]
        self.assertEqual(sorted(entry.keys()), ["bot", "id", "label", "name", "phase", "since"])
        self.assertEqual(entry["id"], "hubbot")
        self.assertEqual(entry["phase"], "working")
        self.assertEqual(entry["name"], "허브봇")
        self.assertEqual(entry["label"], "업무 배분 중")
        self.assertEqual(entry["since"], 1723456789000)
        self.assertEqual(entry["bot"]["id"], "hubbot")
        self.assertEqual(entry["bot"]["kind"], "hubbot")
        self.assertEqual(entry["bot"]["managed"] if "managed" in entry["bot"] else None, None)

        self.assertEqual(len(result["group"]), 1, "group rooms that include hubbot must also show typing")
        self.assertEqual(result["group"][0]["id"], "hubbot")
        self.assertEqual(result["idle"], [], "idle HubBot must not emit a typing entry")
        self.assertGreater(result["noStamp"][0]["since"], 0, "older hubs fall back to Date.now()")
        self.assertEqual(result["noDetail"][0]["label"], "입력 중…")

    def test_topology_peers_appends_managed_hubbot_by_filter(self) -> None:
        result = self._harness(
            """
const hb = { id: 'hubbot', display_name: '허브봇', mode: 'autonomous', activity: 'working', online: true, avatar_id: 'spark', avatar_color: 'teal' };
const base = filtered().map(p => p.id);
const out = {};
for (const f of ['all', 'online', 'managed', 'offline']) {
 filter = f;
 hbSnapshot = hb;
 out[f] = topologyPeers();
}
filter = 'all';
hbSnapshot = null;
out.none = topologyPeers();
filter = 'all';
hbSnapshot = hb;
const real = [{ id: 'hubbot', kind: 'hubbot', role: 'hubbot', status: 'online' }];
const dup = (() => { const saved = filtered; return topologyPeers(); })();
console.log(JSON.stringify({ base, out, peerCount: peers().length, filteredCount: filtered().length, dupIds: dup.map(p => p.id) }));
""",
            with_topology=True,
        )
        out = result["out"]
        for active_filter in ("all", "online", "managed"):
            with self.subTest(filter=active_filter):
                entries = out[active_filter]
                self.assertEqual([p["id"] for p in entries], ["bot-a", "hubbot"])
                hubbot = entries[-1]
                self.assertTrue(hubbot["managed"])
                self.assertEqual(hubbot["kind"], "hubbot")
        self.assertEqual([p["id"] for p in out["offline"]], ["bot-a"], "offline filter omits HubBot")
        self.assertEqual([p["id"] for p in out["none"]], ["bot-a"], "no snapshot means no topology HubBot")
        self.assertEqual(result["peerCount"], 0, "peers() must stay clean")
        self.assertEqual(result["filteredCount"], 1, "filtered() must stay clean")
        self.assertEqual(result["dupIds"], ["bot-a", "hubbot"])


if __name__ == "__main__":
    unittest.main()
