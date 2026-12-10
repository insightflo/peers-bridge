"""Post-v0.8.0 Backend Track tests:
- Muse 4-element 30s polling watcher + 15s hook custom.peers-bridge surrogate bootstrap prompt & canonical doc
- Broker CLI persistent daemon host control API (host_capabilities, desired_cli_bots, SSE push, security validation)
- cli_bridge.py collect_host_capabilities & reconcile_desired_cli_bots + SSE/heartbeat wiring
- Go internal/connect/cli.go capabilities & reconciler build/test verification
"""

from __future__ import annotations

import io
import json
import os
import shutil
import socket
import subprocess
import tempfile
import threading
import time
import unittest
import urllib.error
import urllib.request
from pathlib import Path
from unittest import mock

import cli_bridge

REPO_ROOT = Path(__file__).resolve().parent.parent
BROKER_PATH = REPO_ROOT / "broker.remote-hub.ts"
CLI_GO_PATH = REPO_ROOT / "internal" / "connect" / "cli.go"
TOKEN = "post-v080-backend-test-token"


def _free_port() -> int:
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        return int(sock.getsockname()[1])


class PostV080BrokerTests(unittest.TestCase):
    """Live Bun broker integration tests for Muse prompt and CLI host control API."""

    def setUp(self) -> None:
        self.bun = shutil.which("bun")
        if not self.bun:
            self.skipTest("bun is required for live broker tests")
        self.tmp = tempfile.TemporaryDirectory(prefix="peers-post-v080-")
        self.root = Path(self.tmp.name)
        self.db_path = self.root / "broker.db"
        self.port = _free_port()
        self.base = f"http://127.0.0.1:{self.port}"
        self.proc: subprocess.Popen[str] | None = None
        self._start_broker()

    def tearDown(self) -> None:
        self._stop_broker()
        self.tmp.cleanup()

    def _start_broker(self) -> None:
        env = os.environ.copy()
        env.update(
            {
                "CLAUDE_PEERS_HOST": "127.0.0.1",
                "CLAUDE_PEERS_PORT": str(self.port),
                "CLAUDE_PEERS_DB": str(self.db_path),
                "CLAUDE_PEERS_HUB_TOKEN": TOKEN,
                "CLAUDE_PEERS_REMOTE_HUB": "1",
                "CLAUDE_PEERS_STALE_MS": "60000",
            }
        )
        self.proc = subprocess.Popen(
            [self.bun, str(BROKER_PATH)],
            cwd=str(REPO_ROOT),
            env=env,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        )
        deadline = time.time() + 10.0
        while time.time() < deadline:
            try:
                with urllib.request.urlopen(f"{self.base}/health", timeout=1.0) as resp:
                    if resp.status == 200:
                        return
            except Exception:
                time.sleep(0.1)
        out, err = self.proc.communicate(timeout=2) if self.proc else ("", "")
        raise RuntimeError(f"broker failed to start:\nSTDOUT:\n{out}\nSTDERR:\n{err}")

    def _stop_broker(self) -> None:
        if self.proc is not None:
            if self.proc.poll() is None:
                self.proc.terminate()
                try:
                    self.proc.wait(timeout=3)
                except subprocess.TimeoutExpired:
                    self.proc.kill()
                    self.proc.wait(timeout=3)
            if self.proc.stdout:
                self.proc.stdout.close()
            if self.proc.stderr:
                self.proc.stderr.close()
        self.proc = None

    def _req(
        self,
        method: str,
        path: str,
        body: dict | None = None,
        *,
        auth: str | None = f"Bearer {TOKEN}",
        expected: int | None = None,
    ) -> tuple[int, dict]:
        headers: dict[str, str] = {}
        if auth is not None:
            headers["Authorization"] = auth
        data = None
        if body is not None:
            data = json.dumps(body).encode("utf-8")
            headers["Content-Type"] = "application/json"
        req = urllib.request.Request(f"{self.base}{path}", data=data, headers=headers, method=method)
        try:
            with urllib.request.urlopen(req, timeout=5.0) as resp:
                status = resp.status
                raw = resp.read().decode("utf-8")
        except urllib.error.HTTPError as exc:
            status = exc.code
            raw = exc.read().decode("utf-8", errors="replace")
            exc.close()
        parsed = json.loads(raw) if raw.strip().startswith("{") else {"raw": raw}
        if expected is not None:
            self.assertEqual(status, expected, f"{method} {path} returned {status}: {parsed}")
        return status, parsed

    def test_muse_4_element_sse_bootstrap_prompt_contract(self) -> None:
        _, reg = self._req(
            "POST",
            "/register",
            {
                "pid": 1234,
                "cwd": "/tmp",
                "summary": "Muse cloud bot",
                "logical_name": "뮤즈1",
                "bridge_mode": "cloud",
            },
            expected=200,
        )

        # 1) Fallback to "human" when no live human peer is registered yet
        _, boot_fallback = self._req(
            "POST",
            f"/api/peers/{reg['id']}/cloud-bootstrap",
            {"send": False},
            expected=201,
        )
        self.assertIn("peer_id: human", boot_fallback["prompt"])
        self.assertIn("peers_api.py send human", boot_fallback["prompt"])

        # 2) Dynamic CEO peer_id resolution when a live human peer exists
        _, ceo = self._req(
            "POST",
            "/api/peers",
            {"alias": "CEO", "role": "human", "summary": "Hub operator"},
            expected=201,
        )
        ceo_id = ceo["id"]
        _, boot = self._req(
            "POST",
            f"/api/peers/{reg['id']}/cloud-bootstrap",
            {"send": False},
            expected=201,
        )
        prompt = boot["prompt"]

        # Required 4-element 30s polling watcher + 15s hook custom.peers-bridge surrogate architecture + 5-step verify + dynamic CEO report
        for needle in (
            "## 0. 토큰 (가장 먼저)",
            "보안 저장소",
            "토큰 저장이 확인된 뒤에",
            "custom.peers-bridge",
            "~/workspace/custom-connectors/custom.peers-bridge/bin/peers_api.py",
            "CONNECTOR.md",
            "1초, 2초, 4초",
            "404/410",
            "peers_inbox_watch.py",
            "30초마다 `peers_api.py inbox --peek`",
            "~/hooks/state/peers-bridge/queue.jsonl",
            "~/hooks/state/peers-bridge/seen.json",
            "~/hooks/state/peers-bridge/watch.log",
            "~/hooks/state/peers-bridge/watcher.pid",
            "~/hooks/state/peers-bridge/watcher.heartbeat",
            "30초 heartbeat",
            "peers_api.py heartbeat",
            "peers_api.py ack",
            "start_new_session=True",
            "nohup",
            "sleep 2 && kill -0",
            "15초",
            "권장 5~10분, 최대 30분",
            "peers-bridge-inbox",
            "peers-bridge-watcher",
            "30분 폴백",
            f"peers_api.py ensure --peer-id={reg['id']} --name=뮤즈1",
            "peers_api.py peers",
            "peers_api.py inbox --peek",
            "4요소(30초 폴링 워처)",
            "[1/5]",
            "[2/5]",
            "[3/5]",
            "[4/5]",
            "[5/5]",
            f"대표님(CEO, peer_id: {ceo_id})",
            f"peers_api.py send {ceo_id}",
            "peers_api.py notify",
            "[선택지]",
            "- [필수] 승인/확인 요청 및 완료 보고는 반드시 peers-bridge 대화방으로 보낼 것. 자체 채팅창이나 로컬 UI에만 남기지 말 것.",
            reg["id"],
            "뮤즈1",
        ):
            self.assertIn(needle, prompt, f"Missing expected Muse prompt element: {needle}")

        # [1/5]..[5/5] verify Step 0 vault + ensure, 30s watcher + seen/watch.log/30s heartbeat, 15s hook self-heal, single watchdog & no 30m fallback cron, dynamic CEO report
        step1_line = next((line for line in prompt.splitlines() if "[1/5]" in line), "")
        self.assertIn("custom.peers-bridge", step1_line)
        self.assertIn(f"ensure --peer-id={reg['id']}", step1_line)
        step2_line = next((line for line in prompt.splitlines() if "[2/5]" in line), "")
        self.assertIn("peers_inbox_watch.py", step2_line)
        self.assertIn("30초마다", step2_line)
        self.assertIn("peers_api.py inbox --peek", step2_line)
        self.assertIn("watcher.pid", step2_line)
        self.assertIn("watcher.heartbeat", step2_line)
        self.assertIn("watch.log", step2_line)
        self.assertIn("seen.json", step2_line)
        self.assertIn("30초 heartbeat", step2_line)
        self.assertIn("detached", step2_line)
        step3_line = next((line for line in prompt.splitlines() if "[3/5]" in line), "")
        self.assertIn("15초", step3_line)
        self.assertIn("watcher.heartbeat", step3_line)
        self.assertIn("peers_inbox_watch.py", step3_line)
        step4_line = next((line for line in prompt.splitlines() if "[4/5]" in line), "")
        self.assertIn("권장 5~10분, 최대 30분", step4_line)
        self.assertIn("peers_inbox_watch.py", step4_line)
        self.assertIn("미생성", step4_line)
        self.assertIn("detached", step4_line)
        step5_line = next((line for line in prompt.splitlines() if "[5/5]" in line), "")
        self.assertIn(f"peer_id: {ceo_id}", step5_line)

        # Must NEVER recommend old peers_watch.py, SSE listener/events, 60s hook, 5-element wording, listen --exec, local peers binary install, literal token env files, or hardcoded personal CEO ID
        for forbidden in (
            "peers_watch.py",
            "60초",
            "5요소",
            "/events?id=",
            "text/event-stream",
            "peers_api.py listen",
            "20초 safety poll",
            "listen --exec",
            "scripts/install.sh",
            "client.env",
            "hub.env",
            "| sh",
            "c3ibh36n",
            TOKEN,
        ):
            self.assertNotIn(forbidden, prompt, f"Forbidden legacy text still present in prompt: {forbidden}")

        # Canonical template doc docs/muse-setup-prompt.md matches the 4-element 30s polling watcher + 15s hook spec
        canonical_doc = (REPO_ROOT / "docs" / "muse-setup-prompt.md").read_text(encoding="utf-8")
        for doc_needle in (
            "<CEO_PEER_ID>",
            "peers_inbox_watch.py",
            "seen.json",
            "watch.log",
            "30초마다",
            "30초 heartbeat",
            "15초마다 실행된다",
            "peers-bridge-watcher",
            "30분 폴백 inbox 크론은 만들지 않는다",
            "4요소",
            "- [필수] 승인/확인 요청 및 완료 보고는 반드시 peers-bridge 대화방으로 보낼 것. 자체 채팅창이나 로컬 UI에만 남기지 말 것.",
        ):
            self.assertIn(doc_needle, canonical_doc)
        self.assertNotIn("c3ibh36n", canonical_doc)
        self.assertNotIn("peers_watch.py", canonical_doc)
        self.assertNotIn("20초 safety poll", canonical_doc)

    def test_host_capabilities_desired_bots_api_security_sse_and_migration_idempotency(self) -> None:
        # 1. Register host with host_capabilities
        caps_v1 = {
            "installed_clis": [
                {"cli": "claude", "installed": True, "version": "1.2.3", "default_cwd": "/tmp/work"},
                {"cli": "codex", "installed": False, "version": "", "default_cwd": "/tmp/work"},
            ],
            "managed_bots": [
                {
                    "agent_id": "alpha",
                    "alias": "Alpha",
                    "cli": "claude",
                    "cwd": "/tmp/work",
                    "auto_approve": False,
                    "enabled": True,
                    "status": "online",
                }
            ],
        }
        _, host_reg = self._req(
            "POST",
            "/register",
            {
                "pid": 0,
                "cwd": "/tmp/work",
                "logical_name": "Mac-CLI-Host",
                "kind": "openbot-host",
                "role": "cli",
                "bridge_mode": "cloud",
                "agents": [{"id": "alpha", "name": "Alpha"}],
                "host_capabilities": caps_v1,
            },
            expected=200,
        )
        host_id = host_reg["id"]

        # Register normal peer (not a host) to verify rejection
        _, plain_peer = self._req(
            "POST",
            "/register",
            {
                "pid": 2222,
                "cwd": "/tmp",
                "logical_name": "PlainPeer",
                "kind": "peer",
                "bridge_mode": "cloud",
            },
            expected=200,
        )

        # Reject host_capabilities on non-host peer
        self._req(
            "POST",
            "/heartbeat",
            {"id": plain_peer["id"], "bridge_mode": "cloud", "host_capabilities": caps_v1},
            expected=400,
        )

        # Verify /api/snapshot includes parsed host_capabilities & omits desired_cli_bots when unconfigured
        _, snap = self._req("GET", "/api/snapshot", expected=200)
        host_entry = next(p for p in snap["peers"] if p["id"] == host_id)
        self.assertEqual(host_entry["host_capabilities"]["installed_clis"][0]["cli"], "claude")
        self.assertEqual(host_entry["host_capabilities"]["installed_clis"][0]["version"], "1.2.3")
        self.assertEqual(host_entry["host_capabilities"]["managed_bots"][0]["agent_id"], "alpha")
        self.assertNotIn("desired_cli_bots", host_entry)
        self.assertNotIn("host_capabilities_json", host_entry)
        self.assertNotIn("desired_cli_bots_json", host_entry)

        # Heartbeat while desired_cli_bots is unconfigured omits desired_cli_bots
        _, hb_unconfigured = self._req(
            "POST",
            "/heartbeat",
            {"id": host_id, "bridge_mode": "cloud"},
            expected=200,
        )
        self.assertTrue(hb_unconfigured["ok"])
        self.assertNotIn("desired_cli_bots", hb_unconfigured)

        # 2. Security checks on POST /api/hosts/:id/cli-bots
        # Unauthenticated -> 401
        self._req("POST", f"/api/hosts/{host_id}/cli-bots", {"bots": []}, auth=None, expected=401)
        self._req("POST", f"/api/hosts/{host_id}/cli-bots", {"bots": []}, auth="Bearer wrong", expected=401)
        # Missing host -> 404
        self._req("POST", "/api/hosts/nonexistent-host/cli-bots", {"bots": []}, expected=404)
        # Non-host peer -> 400
        self._req("POST", f"/api/hosts/{plain_peer['id']}/cli-bots", {"bots": []}, expected=400)
        # Disallowed CLI names -> 400
        for bad_cli in ("bash", "sh", "python3", "claude;id", "", "rm"):
            self._req(
                "POST",
                f"/api/hosts/{host_id}/cli-bots",
                {"bots": [{"alias": "Bad", "cli": bad_cli, "cwd": "/tmp"}]},
                expected=400,
            )
        # Dangerous cwd values -> 400
        for bad_cwd in (
            "/tmp/a\x00b",
            "/tmp;rm -rf /",
            "/tmp/$(whoami)",
            "/tmp/`id`",
            "/tmp/a|b",
            "/tmp/a&b",
            "/tmp/../../etc",
            "/" + ("a" * 600),
        ):
            self._req(
                "POST",
                f"/api/hosts/{host_id}/cli-bots",
                {"bots": [{"alias": "BadCwd", "cli": "claude", "cwd": bad_cwd}]},
                expected=400,
            )

        # 3. Connect live SSE listener to /events?id=<host_id> and verify host_control push
        received_events: list[tuple[str, dict]] = []
        sse_connected = threading.Event()
        sse_stop = threading.Event()

        def listen_sse() -> None:
            req = urllib.request.Request(
                f"{self.base}/events?id={host_id}",
                headers={"Authorization": f"Bearer {TOKEN}", "Accept": "text/event-stream"},
            )
            with urllib.request.urlopen(req, timeout=10.0) as resp:
                sse_connected.set()
                ev_name = ""
                data_lines: list[str] = []
                while not sse_stop.is_set():
                    raw = resp.readline()
                    if not raw:
                        break
                    line = raw.decode("utf-8", errors="replace").rstrip("\r\n")
                    if not line:
                        if ev_name == "host_control" and data_lines:
                            received_events.append((ev_name, json.loads("\n".join(data_lines))))
                            return
                        ev_name = ""
                        data_lines = []
                        continue
                    if line.startswith("event:"):
                        ev_name = line[6:].strip()
                    elif line.startswith("data:"):
                        data_lines.append(line[5:].strip())

        sse_thread = threading.Thread(target=listen_sse, daemon=True)
        sse_thread.start()
        self.assertTrue(sse_connected.wait(timeout=4.0), "SSE listener did not connect in time")
        time.sleep(0.1)

        # 4. Set full bots list (verifies all 6 allowlisted CLIs + cwd normalization)
        _, ctrl = self._req(
            "POST",
            f"/api/hosts/{host_id}/cli-bots",
            {
                "bots": [
                    {"alias": "Alpha", "cli": "claude", "cwd": "/tmp//proj/./", "auto_approve": True, "enabled": True},
                    {"agent_id": "codex-1", "alias": "Codex", "cli": "codex", "cwd": "~/workspace/", "enabled": True},
                    {"alias": "Agy", "cli": "agy", "cwd": "/tmp/agy"},
                    {"alias": "Pi", "cli": "pi", "cwd": "/tmp/pi"},
                    {"alias": "Gem", "cli": "gemini", "cwd": "/tmp/gem"},
                    {"alias": "OC", "cli": "opencode", "cwd": "/tmp/oc"},
                ]
            },
            expected=200,
        )
        self.assertTrue(ctrl["ok"])
        self.assertEqual(ctrl["host_id"], host_id)
        self.assertEqual(len(ctrl["desired_cli_bots"]), 6)
        self.assertEqual(ctrl["desired_cli_bots"][0]["cwd"], "/tmp/proj")
        self.assertEqual(ctrl["desired_cli_bots"][1]["cwd"], "~/workspace")

        sse_thread.join(timeout=4.0)
        sse_stop.set()
        self.assertEqual(len(received_events), 1, "Expected host_control SSE event on host subscriber")
        ev_name, ev_payload = received_events[0]
        self.assertEqual(ev_name, "host_control")
        self.assertEqual(ev_payload["type"], "host_control")
        self.assertEqual(ev_payload["host_id"], host_id)
        self.assertEqual(len(ev_payload["desired_cli_bots"]), 6)

        # 5. Single-action upsert / toggle / remove
        _, upserted = self._req(
            "POST",
            f"/api/hosts/{host_id}/cli-bots",
            {
                "action": "upsert",
                "bot": {"agent_id": "codex-1", "alias": "Codex Pro", "cli": "codex", "cwd": "/tmp/codex-pro", "auto_approve": True},
            },
            expected=200,
        )
        codex_bot = next(b for b in upserted["desired_cli_bots"] if b["agent_id"] == "codex-1")
        self.assertEqual(codex_bot["alias"], "Codex Pro")
        self.assertEqual(codex_bot["cwd"], "/tmp/codex-pro")
        self.assertTrue(codex_bot["auto_approve"])

        _, toggled = self._req(
            "POST",
            f"/api/hosts/{host_id}/cli-bots",
            {"action": "toggle", "bot": {"agent_id": "codex-1"}},
            expected=200,
        )
        codex_bot = next(b for b in toggled["desired_cli_bots"] if b["agent_id"] == "codex-1")
        self.assertFalse(codex_bot["enabled"])

        _, removed = self._req(
            "POST",
            f"/api/hosts/{host_id}/cli-bots",
            {"action": "remove", "bot": {"agent_id": "codex-1"}},
            expected=200,
        )
        self.assertEqual(len(removed["desired_cli_bots"]), 5)
        self.assertFalse(any(b["agent_id"] == "codex-1" for b in removed["desired_cli_bots"]))

        # 6. Heartbeat updates host_capabilities and returns desired_cli_bots
        caps_v2 = {
            "installed_clis": [
                {"cli": "claude", "installed": True, "version": "2.0.0", "default_cwd": "/tmp/v2"},
            ],
            "managed_bots": [],
        }
        _, hb = self._req(
            "POST",
            "/heartbeat",
            {"id": host_id, "bridge_mode": "cloud", "host_capabilities": caps_v2},
            expected=200,
        )
        self.assertTrue(hb["ok"])
        self.assertEqual(len(hb["desired_cli_bots"]), 5)

        # 7. Restart broker against the same SQLite DB -> idempotent migration & persistence preserved
        self._stop_broker()
        self._start_broker()
        _, snap2 = self._req("GET", "/api/snapshot", expected=200)
        host_after = next(p for p in snap2["peers"] if p["id"] == host_id)
        self.assertEqual(host_after["host_capabilities"]["installed_clis"][0]["version"], "2.0.0")
        self.assertEqual(len(host_after["desired_cli_bots"]), 5)

        # 8. Explicit empty list { bots: [] } returns desired_cli_bots: [] on snapshot & heartbeat (distinct from unconfigured omission)
        _, cleared = self._req(
            "POST",
            f"/api/hosts/{host_id}/cli-bots",
            {"bots": []},
            expected=200,
        )
        self.assertEqual(cleared["desired_cli_bots"], [])
        _, snap_cleared = self._req("GET", "/api/snapshot", expected=200)
        host_cleared = next(p for p in snap_cleared["peers"] if p["id"] == host_id)
        self.assertIn("desired_cli_bots", host_cleared)
        self.assertEqual(host_cleared["desired_cli_bots"], [])
        _, hb_cleared = self._req(
            "POST",
            "/heartbeat",
            {"id": host_id, "bridge_mode": "cloud"},
            expected=200,
        )
        self.assertIn("desired_cli_bots", hb_cleared)
        self.assertEqual(hb_cleared["desired_cli_bots"], [])

    def test_web_build_host_cli_bots_payload_e2e_with_live_broker(self) -> None:
        node = shutil.which("node")
        if not node:
            self.skipTest("node is required for Web->Broker E2E payload test")
        html = (REPO_ROOT / "dashboard.html").read_text(encoding="utf-8")
        start = html.index("// --- Post-v0.8.0 UX Pure Helpers ---")
        end = html.index("// --- End Post-v0.8.0 UX Pure Helpers ---", start)
        helpers_js = html[start:end]

        _, host_reg = self._req(
            "POST",
            "/register",
            {
                "pid": 0,
                "cwd": "/tmp/work",
                "logical_name": "WebE2E-Host",
                "kind": "openbot-host",
                "role": "cli",
                "bridge_mode": "cloud",
                "agents": [{"id": "alpha", "name": "Alpha"}],
            },
            expected=200,
        )
        host_id = host_reg["id"]

        js = (
            helpers_js
            + r"""
const norm = normalizeHostCliState({
  id: 'h1',
  desired_cli_bots: [
    { agent_id: 'alpha-keep', alias: 'Alpha Old', cli: 'claude', cwd: '/tmp/alpha', enabled: true, auto_approve: false },
  ],
}, []);
// Rename alias while preserving agent_id, plus add a new bot without explicit agent_id
const draft = [
  Object.assign({}, norm.bots[0], { alias: 'Alpha Renamed', name: 'Alpha Renamed', auto_approve: true }),
  { agent_id: '', alias: 'Codex Worker', name: 'Codex Worker', cli: 'codex', cwd: '~/proj', enabled: true, auto_approve: false },
];
console.log(JSON.stringify(buildHostCliBotsPayload(draft)));
"""
        )
        with tempfile.NamedTemporaryFile("w", suffix=".js", encoding="utf-8", delete=True) as fh:
            fh.write(js)
            fh.flush()
            proc = subprocess.run([node, fh.name], capture_output=True, text=True, check=False)
        self.assertEqual(proc.returncode, 0, f"node failed: {proc.stderr}")
        web_payload = json.loads(proc.stdout)
        self.assertIn("bots", web_payload)
        self.assertNotIn("cli_bots", web_payload)

        _, res = self._req("POST", f"/api/hosts/{host_id}/cli-bots", web_payload, expected=200)
        self.assertTrue(res["ok"])
        self.assertEqual(len(res["desired_cli_bots"]), 2)
        self.assertEqual(res["desired_cli_bots"][0]["agent_id"], "alpha-keep")
        self.assertEqual(res["desired_cli_bots"][0]["alias"], "Alpha Renamed")
        self.assertTrue(res["desired_cli_bots"][0]["auto_approve"])
        self.assertEqual(res["desired_cli_bots"][1]["agent_id"], "codex-worker")
        self.assertEqual(res["desired_cli_bots"][1]["cli"], "codex")


class PostV080CliBridgeTests(unittest.TestCase):
    """Unit tests for cli_bridge.py host capabilities probing and desired_cli_bots reconciliation."""

    def test_collect_host_capabilities_probes_all_clis_and_caches_versions(self) -> None:
        cli_bridge._CLI_VERSION_CACHE.clear()
        version_calls: list[str] = []

        def fake_which(name: str) -> str | None:
            return f"/usr/local/bin/{name}" if name in {"claude", "gemini"} else None

        def fake_version(name: str) -> str:
            version_calls.append(name)
            return f"{name} 9.9.9"

        managed = [
            {
                "agent_id": "dev-1",
                "alias": "DevBot",
                "cli": "claude",
                "cwd": "/tmp/dev",
                "auto_approve": True,
                "enabled": True,
                "status": "online",
            },
            # Unsupported CLI should be filtered out cleanly
            {"agent_id": "bad", "alias": "Bad", "cli": "bash", "cwd": "/tmp"},
        ]

        with (
            mock.patch.object(cli_bridge.shutil, "which", side_effect=fake_which),
            mock.patch.object(cli_bridge, "command_version", side_effect=fake_version),
        ):
            first = cli_bridge.collect_host_capabilities(managed, default_cwd="/tmp/default")
            second = cli_bridge.collect_host_capabilities(managed, default_cwd="/tmp/default")

        self.assertEqual([c["cli"] for c in first["installed_clis"]], list(cli_bridge.CLI_DETECT_ORDER))
        by_cli = {c["cli"]: c for c in first["installed_clis"]}
        self.assertTrue(by_cli["claude"]["installed"])
        self.assertEqual(by_cli["claude"]["version"], "claude 9.9.9")
        self.assertEqual(by_cli["claude"]["default_cwd"], "/tmp/default")
        self.assertFalse(by_cli["codex"]["installed"])
        self.assertEqual(by_cli["codex"]["version"], "")
        self.assertEqual(len(first["managed_bots"]), 1)
        self.assertEqual(first["managed_bots"][0]["agent_id"], "dev-1")
        # Version probe was cached across second call
        self.assertEqual(version_calls, ["claude", "gemini"])
        self.assertEqual(second["installed_clis"], first["installed_clis"])

    def test_reconcile_desired_cli_bots_start_stop_update_and_reject(self) -> None:
        started: list[dict] = []
        stopped: list[str] = []
        updated: list[tuple[dict, dict]] = []

        current = {
            "keep": {"agent_id": "keep", "alias": "Keep", "cli": "claude", "cwd": "/tmp/keep", "auto_approve": False, "enabled": True},
            "change": {"agent_id": "change", "alias": "Change", "cli": "claude", "cwd": "/tmp/old", "auto_approve": False, "enabled": True},
            "disable-me": {"agent_id": "disable-me", "alias": "Disable", "cli": "codex", "cwd": "/tmp/d", "auto_approve": False, "enabled": True},
            "remove-me": {"agent_id": "remove-me", "alias": "Remove", "cli": "gemini", "cwd": "/tmp/r", "auto_approve": False, "enabled": True},
        }
        desired = [
            {"agent_id": "keep", "alias": "Keep", "cli": "claude", "cwd": "/tmp/keep", "auto_approve": False, "enabled": True},
            {"agent_id": "change", "alias": "Change", "cli": "claude", "cwd": "/tmp/new", "auto_approve": True, "enabled": True},
            {"agent_id": "disable-me", "alias": "Disable", "cli": "codex", "cwd": "/tmp/d", "auto_approve": False, "enabled": False},
            {"alias": "Brand New", "cli": "opencode", "cwd": "/tmp/newbot", "enabled": True},
            # Invalid entries rejected defensively
            {"alias": "ShellBot", "cli": "bash", "cwd": "/tmp"},
            {"alias": "InjectCwd", "cli": "claude", "cwd": "/tmp;id"},
        ]

        diff = cli_bridge.reconcile_desired_cli_bots(
            desired,
            current,
            start_bot=lambda spec: started.append(spec),
            stop_bot=lambda aid, _cur: stopped.append(aid),
            update_bot=lambda old, new: updated.append((old, new)),
            default_cwd="/tmp/default",
        )

        self.assertEqual([b["agent_id"] for b in diff["started"]], ["brand-new"])
        self.assertEqual(sorted(diff["stopped"]), ["disable-me", "remove-me"])
        self.assertEqual([b["agent_id"] for b in diff["updated"]], ["change"])
        self.assertEqual(diff["unchanged"], ["keep"])
        self.assertEqual(len(diff["rejected"]), 2)
        self.assertEqual(len(started), 1)
        self.assertEqual(sorted(stopped), ["disable-me", "remove-me"])
        self.assertEqual(len(updated), 1)
        self.assertEqual(updated[0][1]["cwd"], "/tmp/new")

    def test_ensure_host_registered_heartbeat_and_sse_wire_capabilities_and_reconcile(self) -> None:
        posted: list[tuple[str, dict]] = []
        reconciled: list[list[dict]] = []

        class StubHub:
            def post_json(self, path: str, body: dict, *, timeout: float = 10.0) -> dict:
                del timeout
                posted.append((path, body))
                if path == "/register":
                    return {"id": "host-1"}
                if path == "/heartbeat":
                    return {
                        "ok": True,
                        "desired_cli_bots": [
                            {"agent_id": "alpha", "alias": "Alpha", "cli": "claude", "cwd": "/tmp", "enabled": True}
                        ],
                    }
                return {"ok": True}

            def open_sse(self, peer_id: str, *, timeout: float = 65.0):
                del peer_id, timeout
                payload = json.dumps(
                    {
                        "type": "host_control",
                        "host_id": "host-1",
                        "desired_cli_bots": [
                            {"agent_id": "beta", "alias": "Beta", "cli": "codex", "cwd": "/tmp/b", "enabled": True}
                        ],
                    }
                )
                stream = io.BytesIO(f"event: host_control\ndata: {payload}\n\n".encode("utf-8"))

                class _Resp:
                    def __enter__(self):
                        return stream

                    def __exit__(self, *_args):
                        return False

                return _Resp()

        with tempfile.TemporaryDirectory() as td:
            state = cli_bridge.StateStore(td)
            hub = StubHub()
            host_id = cli_bridge.ensure_host_registered(
                hub,  # type: ignore[arg-type]
                state,
                host_name="TestHost",
                host_summary="Test",
                agents=[{"id": "alpha", "name": "Alpha"}],
                state_dir=Path(td),
            )
            self.assertEqual(host_id, "host-1")
            reg_calls = [b for p, b in posted if p == "/register"]
            self.assertEqual(len(reg_calls), 1)
            self.assertIn("host_capabilities", reg_calls[0])
            self.assertEqual(len(reg_calls[0]["host_capabilities"]["installed_clis"]), 6)

            stop = threading.Event()

            def on_reconcile(bots: list[dict]) -> None:
                reconciled.append(bots)
                stop.set()

            cli_bridge.host_heartbeat_loop(
                hub,  # type: ignore[arg-type]
                host_id,
                [{"id": "alpha", "name": "Alpha"}],
                0.2,
                stop,
                lambda: None,
                reconcile_callback=on_reconcile,
            )
            hb_calls = [b for p, b in posted if p == "/heartbeat"]
            self.assertGreaterEqual(len(hb_calls), 1)
            self.assertIn("host_capabilities", hb_calls[0])
            self.assertEqual(reconciled[0][0]["agent_id"], "alpha")

            # Verify SSE host_control event triggers reconcile_callback
            sse_stop = threading.Event()
            sse_reconciled: list[list[dict]] = []

            def on_sse_reconcile(bots: list[dict]) -> None:
                sse_reconciled.append(bots)
                sse_stop.set()

            cli_bridge.host_sse_loop(
                hub,  # type: ignore[arg-type]
                host_id,
                sse_stop,
                lambda: None,
                reconcile_callback=on_sse_reconcile,
            )
            self.assertEqual(len(sse_reconciled), 1)
            self.assertEqual(sse_reconciled[0][0]["agent_id"], "beta")

    def test_empty_desired_list_reconciles_and_clears_while_omitted_does_nothing(self) -> None:
        # 1. Explicit [] stops all currently running bots
        stopped: list[str] = []
        current = {
            "alpha": {"agent_id": "alpha", "alias": "Alpha", "cli": "claude", "cwd": "/tmp/a", "auto_approve": False, "enabled": True},
            "beta": {"agent_id": "beta", "alias": "Beta", "cli": "codex", "cwd": "/tmp/b", "auto_approve": True, "enabled": True},
        }
        diff = cli_bridge.reconcile_desired_cli_bots(
            [],
            current,
            stop_bot=lambda aid, _cur: stopped.append(aid),
            default_cwd="/tmp",
        )
        self.assertEqual(sorted(diff["stopped"]), ["alpha", "beta"])
        self.assertEqual(sorted(stopped), ["alpha", "beta"])

        # 2. host_heartbeat_loop ignores omitted/None desired_cli_bots, and dispatches explicit []
        responses = iter([{"ok": True}, {"ok": True, "desired_cli_bots": None}, {"ok": True, "desired_cli_bots": []}])
        received: list[list[dict]] = []
        stop = threading.Event()
        calls = 0

        class StubHbHub:
            def post_json(self, path: str, body: dict, *, timeout: float = 10.0) -> dict:
                nonlocal calls
                del path, body, timeout
                calls += 1
                try:
                    return next(responses)
                except StopIteration:
                    stop.set()
                    return {"ok": True}

        def on_reconcile(desired: list[dict]) -> None:
            received.append(desired)
            stop.set()

        cli_bridge.host_heartbeat_loop(
            StubHbHub(),  # type: ignore[arg-type]
            "host-empty",
            [],
            0.01,
            stop,
            lambda: None,
            capabilities_provider=lambda: {"installed_clis": [], "managed_bots": []},
            reconcile_callback=on_reconcile,
        )
        self.assertEqual(calls, 3)
        self.assertEqual(received, [[]])

        # 3. Verify run_multi's _reconcile_from_hub checks `desired is None` (NOT `if not desired`)
        cli_src = (REPO_ROOT / "cli_bridge.py").read_text(encoding="utf-8")
        fn_start = cli_src.index("def _reconcile_from_hub(")
        fn_snippet = cli_src[fn_start : fn_start + 260]
        self.assertIn("if desired is None:", fn_snippet)
        self.assertNotIn("if not desired:", fn_snippet)


class PostV080GoConnectTests(unittest.TestCase):
    """Verify Go internal/connect package compiles and passes tests with new CLI capability/reconcile helpers."""

    def test_go_connect_exports_and_tests_pass(self) -> None:
        go_bin = shutil.which("go")
        if not go_bin:
            self.skipTest("go toolchain is required")
        src = CLI_GO_PATH.read_text(encoding="utf-8")
        for symbol in (
            "func CollectInstalledCLIs(",
            "type HostCapabilities struct",
            "type DesiredCLIBot struct",
            "func ReconcileDesiredBots(",
            "host_capabilities",
            "desired_cli_bots",
        ):
            self.assertIn(symbol, src)

        proc = subprocess.run(
            [go_bin, "test", "./internal/connect/..."],
            cwd=str(REPO_ROOT),
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
            timeout=120,
            check=False,
        )
        self.assertEqual(proc.returncode, 0, f"go test failed:\n{proc.stdout}")


if __name__ == "__main__":
    unittest.main()
