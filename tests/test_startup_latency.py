"""Regression and performance tests for the post-v0.8.10 startup latency fix.

Locks in the broker/web changes that removed the ~500ms briefing/snapshot N+1
peer walks, the forced CLI probes on config reads, and the triple initial
dashboard snapshot:

1. ``HubBotOps.computeBriefing()`` reads the peer list at most once.
2. ``HubBotAuthController.getAuthStatus()`` reuses cached CLI probes unless
   ``forceProbe`` is explicitly requested.
3. Live broker: gzip + ETag/304 dashboard serving, gzip snapshots, fast
   briefing/snapshot/config reads.
4. Static dashboard guards (single initial snapshot, zero unsafe HTML writers).

Everything runs offline against local subprocesses; no external network.
"""

from __future__ import annotations

import gzip
import json
import os
import shutil
import socket
import sqlite3
import subprocess
import tempfile
import time
import unittest
import urllib.error
import urllib.request
from pathlib import Path
from typing import Any, Callable

REPO_ROOT = Path(__file__).resolve().parents[1]
BROKER_PATH = REPO_ROOT / "broker.remote-hub.ts"
OPS_PATH = REPO_ROOT / "hubbot_ops.ts"
AUTH_PATH = REPO_ROOT / "hubbot_auth.ts"
DASHBOARD_PATH = REPO_ROOT / "dashboard.html"
TOKEN = "test-startup-latency-token"

MOCK_CLI_STATUS_JSON = json.dumps(
    {
        "codex": {"installed": False, "logged_in": False, "detail": "CLI 미설치"},
        "claude": {"installed": False, "logged_in": False, "detail": "CLI 미설치"},
        "grok": {"installed": False, "logged_in": False, "detail": "CLI 미설치"},
    }
)


def _file_url(path: Path) -> str:
    return path.resolve().as_uri()


def _free_port() -> int:
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        return int(sock.getsockname()[1])


def _wait_for(predicate: Callable[[], Any], timeout: float = 10.0, interval: float = 0.05, description: str = "condition"):
    deadline = time.time() + timeout
    last_error: Exception | None = None
    while time.time() < deadline:
        try:
            result = predicate()
            if result:
                return result
        except Exception as exc:  # noqa: BLE001 - retry loop
            last_error = exc
        time.sleep(interval)
    raise AssertionError(f"timed out waiting for {description}: {last_error}")


def _run_bun_script(script: str, *, timeout: float = 30.0) -> dict[str, Any]:
    bun = shutil.which("bun")
    if bun is None:
        raise unittest.SkipTest("bun is required for HubBot ops/auth behavior tests")
    with tempfile.NamedTemporaryFile("w", suffix=".ts", encoding="utf-8", delete=True) as fh:
        fh.write(script)
        fh.flush()
        proc = subprocess.run(
            [bun, fh.name],
            capture_output=True,
            text=True,
            check=False,
            timeout=timeout,
            cwd=REPO_ROOT,
        )
    if proc.returncode != 0:
        raise AssertionError(f"bun execution failed (rc={proc.returncode}):\n{proc.stderr}\n{proc.stdout}")
    out = proc.stdout.strip().splitlines()
    if not out:
        raise AssertionError(f"bun script produced no output:\n{proc.stderr}")
    return json.loads(out[-1])


class HubBotOpsSinglePeerReadTests(unittest.TestCase):
    """Gate 1: computeBriefing must not re-walk peers per loop iteration."""

    def test_compute_briefing_reads_peers_at_most_once(self) -> None:
        script = f"""
import {{ Database }} from "bun:sqlite";
import {{ HubBotOps, ensureHubBotOpsSchema }} from "{_file_url(OPS_PATH)}";

let peerCalls = 0;
const now = Date.now();
const peers = Array.from({{ length: 50 }}, (_, i) => ({{
  id: `bot${{i}}`,
  alias: `Bot ${{i}}`,
  name: `Bot ${{i}}`,
  kind: "peer",
  role: "bot",
  status: "online",
  active_tasks: 1,
  is_host_container: false,
}}));
const approvals = Array.from({{ length: 10 }}, (_, i) => ({{
  id: i + 1,
  title: `Approval ${{i}}`,
  status: "pending",
  requester_alias: "",
  requester_id: `bot${{i}}`,
  room_id: `direct:bot${{i}}`,
  created_at: new Date(now - 10 * 60_000).toISOString(),
}}));
const tasks = Array.from({{ length: 10 }}, (_, i) => ({{
  id: i + 1,
  title: `Task ${{i}}`,
  status: "in_progress",
  assignees: [`bot${{i}}`],
  room_id: `task:${{i + 1}}`,
  latest_update: null,
  updated_at: new Date(now - 60 * 60_000).toISOString(),
}}));
const rooms = Array.from({{ length: 25 }}, (_, i) => ({{
  peer_id: `bot${{i}}`,
  room_id: `direct:bot${{i}}`,
  count: 2,
  oldest_at: new Date(now - 10 * 60_000).toISOString(),
}}));
const host = {{
  listPeers() {{ peerCalls += 1; return peers.map((p) => ({{ ...p }})); }},
  listTasks() {{ return tasks; }},
  listPendingApprovals() {{ return approvals; }},
  listUnansweredRooms() {{ return rooms; }},
  postToHubChat() {{ return {{ id: 1, from_id: "hubbot", text: "", created_at: "" }}; }},
  broadcastSnapshot() {{}},
  getWatchdogConfig() {{ return {{ proactive_watchdog: true, stall_threshold_minutes: 15, watchdog_cooldown_minutes: 30 }}; }},
  createMissionTask() {{ return {{ task_id: 1, room_id: "task:1" }}; }},
}};
const db = new Database(":memory:");
ensureHubBotOpsSchema(db);
const ops = new HubBotOps(db, host);
const briefing = ops.computeBriefing(now);
const callsAfterBriefing = peerCalls;
const count = ops.needsYouCount();
const callsAfterNeedsYou = peerCalls;
const mission = ops.createMission({{ goal: "single step goal" }});
const callsAfterMission = peerCalls;
console.log(JSON.stringify({{
  callsAfterBriefing,
  callsAfterNeedsYou,
  callsAfterMission,
  needs: briefing.needs_you_count,
  approvals: briefing.pending_approvals.length,
  stalled: briefing.stalled_tasks.length,
  rooms: briefing.unanswered_rooms.length,
  count,
  missionSteps: mission.steps.length,
  firstName: briefing.unanswered_rooms[0]?.peer_name ?? "",
}}));
"""
        result = _run_bun_script(script)
        self.assertEqual(result["callsAfterBriefing"], 1, result)
        self.assertEqual(result["approvals"], 10, result)
        self.assertEqual(result["stalled"], 10, result)
        self.assertEqual(result["rooms"], 25, result)
        # 10 approvals + 10 stalled + 25 rooms * 2 unanswered = 70
        self.assertEqual(result["needs"], 70, result)
        self.assertEqual(result["firstName"], "Bot 0", result)
        self.assertEqual(result["callsAfterNeedsYou"], 2, result)
        self.assertLessEqual(result["callsAfterMission"] - result["callsAfterNeedsYou"], 1, result)
        self.assertEqual(result["missionSteps"], 3, result)  # "single step goal" => 3 clauses

    def test_briefing_source_has_no_per_loop_peer_lookup(self) -> None:
        source = OPS_PATH.read_text(encoding="utf-8")
        start = source.index("computeBriefing(")
        end = source.index("needsYouCount(", start)
        body = source[start:end]
        self.assertIn("buildPeerLabelMap", body)
        self.assertNotIn("this.labelFor(", body)
        self.assertNotIn("this.allPeers()", body.replace("precomputedPeers ?? this.allPeers()", ""))


class HubBotAuthProbeCacheTests(unittest.TestCase):
    """Gate 2: status reads must reuse cached CLI probe results by default."""

    def test_get_auth_status_defaults_to_cached_probe(self) -> None:
        script = f"""
import {{ HubBotAuthController }} from "{_file_url(AUTH_PATH)}";

const calls: boolean[] = [];
const status = {{
  codex: {{ installed: false, logged_in: false, detail: "CLI 미설치" }},
  claude: {{ installed: false, logged_in: false, detail: "CLI 미설치" }},
  grok: {{ installed: false, logged_in: false, detail: "CLI 미설치" }},
}};
const store = {{
  getSetting() {{ return null; }},
  setSetting() {{}},
  deleteSetting() {{}},
  dbPath: "/tmp/hubbot-auth-probe-cache-test/peers.db",
}};
const controller = new HubBotAuthController(store as any);
controller.probeSubscriptionClis = (async (force = false) => {{
  calls.push(Boolean(force));
  return status;
}}) as any;
await controller.getAuthStatus();
await controller.getAuthStatus(undefined, true);
console.log(JSON.stringify({{ calls }}));
"""
        result = _run_bun_script(script)
        self.assertEqual(result["calls"], [False, True], result)

    def test_probe_cache_ttl_and_force_plumbing_in_source(self) -> None:
        source = AUTH_PATH.read_text(encoding="utf-8")
        self.assertIn("HUBBOT_CLI_PROBE_CACHE_TTL_MS = 60_000", source)
        self.assertIn("this.probeSubscriptionClis(forceProbe)", source)
        self.assertNotIn("await this.probeSubscriptionClis(true);\n    const all", source)
        # Per-CLI probes must run concurrently, not sequentially.
        self.assertIn("Promise.all([", source)

    def test_credential_store_uses_stat_cache(self) -> None:
        source = AUTH_PATH.read_text(encoding="utf-8")
        start = source.index("export class HubBotCredentialStore")
        end = source.index("export function hubBotCredentialStoreFor", start)
        body = source[start:end]
        self.assertIn("statSync(this.path)", body)
        self.assertIn("this.cache = null", body)
        self.assertLessEqual(body.count("readFileSync("), 1)


class StartupLatencyBrokerTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name).resolve()
        self.db_path = self.root / "peers.db"
        self.port = _free_port()
        self.base = f"http://127.0.0.1:{self.port}"
        self.env = os.environ.copy()
        self.env.update(
            {
                "CLAUDE_PEERS_PORT": str(self.port),
                "CLAUDE_PEERS_HOST": "127.0.0.1",
                "CLAUDE_PEERS_DB": str(self.db_path),
                "CLAUDE_PEERS_HUB_TOKEN": TOKEN,
                "PEERS_UNANSWERED_THRESHOLD_MS": "1",
                "HUBBOT_CLI_PROBE_MOCK": MOCK_CLI_STATUS_JSON,
                "HUBBOT_WATCHDOG_INTERVAL_MS": "0",
            }
        )
        for key in ("HUBBOT_PROVIDER", "HUBBOT_AUTH_TYPE", "HUBBOT_MODEL", "HUBBOT_BASE_URL", "HUBBOT_API_KEY"):
            self.env.pop(key, None)
        self.broker = subprocess.Popen(
            ["bun", str(BROKER_PATH)],
            cwd=REPO_ROOT,
            env=self.env,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        try:
            _wait_for(self._health_ok, timeout=15.0, description="broker health")
        except Exception:
            self._stop_broker()
            raise

    def tearDown(self) -> None:
        self._stop_broker()
        self.tmp.cleanup()

    def _stop_broker(self) -> None:
        if getattr(self, "broker", None) is not None and self.broker.poll() is None:
            self.broker.terminate()
            try:
                self.broker.wait(timeout=4)
            except subprocess.TimeoutExpired:
                self.broker.kill()
                self.broker.wait(timeout=2)

    def _health_ok(self) -> bool:
        try:
            with urllib.request.urlopen(f"{self.base}/health", timeout=0.5) as resp:
                return resp.status == 200
        except Exception:
            return False

    def request_raw(
        self,
        method: str,
        path: str,
        *,
        headers: dict[str, str] | None = None,
        body: dict[str, Any] | None = None,
        token: str | None = TOKEN,
    ) -> tuple[int, bytes, Any]:
        all_headers = dict(headers or {})
        if token is not None:
            all_headers["Authorization"] = f"Bearer {token}"
        data = None
        if body is not None:
            all_headers["Content-Type"] = "application/json"
            data = json.dumps(body).encode("utf-8")
        req = urllib.request.Request(f"{self.base}{path}", data=data, headers=all_headers, method=method)
        try:
            with urllib.request.urlopen(req, timeout=15) as resp:
                return resp.status, resp.read(), resp.headers
        except urllib.error.HTTPError as exc:
            try:
                return exc.code, exc.read(), exc.headers
            finally:
                exc.close()

    def request(self, method: str, path: str, body: dict[str, Any] | None = None) -> tuple[int, Any]:
        status, raw, _ = self.request_raw(method, path, body=body)
        try:
            return status, json.loads(raw.decode("utf-8") or "{}")
        except (json.JSONDecodeError, UnicodeDecodeError):
            return status, {"raw": raw.decode("utf-8", errors="replace")}

    def create_peer(self, alias: str, role: str = "bot") -> str:
        status, payload = self.request(
            "POST", "/api/peers", {"alias": alias, "kind": "peer", "role": role, "summary": f"{alias} peer"}
        )
        self.assertEqual(status, 201, payload)
        peer_id = str(payload["id"])
        if role != "human":
            self.sqlite_exec("UPDATE peers SET status = 'online' WHERE id = ?", (peer_id,))
        return peer_id

    def sqlite_exec(self, sql: str, params: tuple[Any, ...] = ()) -> None:
        conn = sqlite3.connect(self.db_path, timeout=5)
        try:
            conn.execute("PRAGMA busy_timeout=3000")
            conn.execute(sql, params)
            conn.commit()
        finally:
            conn.close()

    def sqlite_many(self, sql: str, rows: list[tuple[Any, ...]]) -> None:
        conn = sqlite3.connect(self.db_path, timeout=5)
        try:
            conn.execute("PRAGMA busy_timeout=3000")
            conn.executemany(sql, rows)
            conn.commit()
        finally:
            conn.close()

    def seed_load(self, peers: int = 50, unanswered: int = 50) -> list[str]:
        ids = [self.create_peer(f"LoadBot{i:02d}") for i in range(peers)]
        human_id = self.create_peer("LoadHuman", role="human")
        now = time.time()
        rows: list[tuple[Any, ...]] = []
        for i in range(unanswered):
            peer_id = ids[i % len(ids)]
            sent_at = time.strftime("%Y-%m-%dT%H:%M:%S", time.gmtime(now - 600))
            rows.append((human_id, peer_id, f"pending {i}", f"{sent_at}.000Z", 1, f"direct:{peer_id}", "peer"))
        self.sqlite_many(
            "INSERT INTO messages (from_id, to_id, text, sent_at, delivered, room_id, from_kind) VALUES (?, ?, ?, ?, ?, ?, ?)",
            rows,
        )
        return ids

    def _timed(self, method: str, path: str) -> float:
        start = time.perf_counter()
        status, payload = self.request(method, path)
        elapsed_ms = (time.perf_counter() - start) * 1000.0
        self.assertEqual(status, 200, payload)
        return elapsed_ms

    # -- dashboard static serving -------------------------------------------

    def test_dashboard_gzip_etag_and_304_without_changing_plain_body(self) -> None:
        dashboard_bytes = DASHBOARD_PATH.read_bytes()

        # Plain request: byte-identical body + preserved security headers.
        status, plain, plain_headers = self.request_raw("GET", "/dashboard", token=None)
        self.assertEqual(status, 200)
        self.assertEqual(plain, dashboard_bytes)
        self.assertEqual(plain_headers.get("Referrer-Policy"), "no-referrer")
        self.assertEqual(plain_headers.get("Content-Type"), "text/html; charset=utf-8")
        self.assertIsNone(plain_headers.get("Content-Encoding"))

        # Gzip request: same HTML after gunzip + ETag/Vary.
        status, compressed, headers = self.request_raw(
            "GET", "/dashboard", headers={"Accept-Encoding": "gzip"}, token=None
        )
        self.assertEqual(status, 200)
        self.assertEqual(headers.get("Content-Encoding"), "gzip")
        self.assertEqual(headers.get("Referrer-Policy"), "no-referrer")
        self.assertIn("Accept-Encoding", headers.get("Vary", ""))
        etag = headers.get("ETag")
        self.assertTrue(etag)
        self.assertEqual(gzip.decompress(compressed), dashboard_bytes)

        # Conditional request: 304 with empty body and the same ETag.
        status, conditional, cond_headers = self.request_raw(
            "GET",
            "/dashboard",
            headers={"Accept-Encoding": "gzip", "If-None-Match": etag},
            token=None,
        )
        self.assertEqual(status, 304)
        self.assertEqual(conditional, b"")
        self.assertEqual(cond_headers.get("ETag"), etag)
        self.assertEqual(cond_headers.get("Cache-Control"), "no-cache")

    # -- snapshot gzip -------------------------------------------------------

    def test_snapshot_gzip_is_valid_json(self) -> None:
        # Seed enough rows that the serialized payload crosses the 4KB gzip threshold.
        self.seed_load(peers=30, unanswered=10)
        status, compressed, headers = self.request_raw(
            "GET", "/api/snapshot", headers={"Accept-Encoding": "gzip"}
        )
        self.assertEqual(status, 200)
        self.assertEqual(headers.get("Content-Encoding"), "gzip")
        self.assertIn("Accept-Encoding", headers.get("Vary", ""))
        payload = json.loads(gzip.decompress(compressed).decode("utf-8"))
        for key in ("peers", "recent_messages", "tasks", "hubbot"):
            self.assertIn(key, payload)

    # -- latency -------------------------------------------------------------

    def test_briefing_snapshot_and_config_are_fast_under_load(self) -> None:
        self.seed_load(peers=50, unanswered=50)

        # Warm-up (first request may populate caches).
        self.request("GET", "/api/hubbot/briefing")
        self.request("GET", "/api/snapshot")
        self.request("GET", "/api/hubbot/config")

        briefing_ms = self._timed("GET", "/api/hubbot/briefing")
        snapshot_ms = self._timed("GET", "/api/snapshot")
        config_ms = self._timed("GET", "/api/hubbot/config")

        self.assertLess(briefing_ms, 200.0, f"briefing took {briefing_ms:.1f}ms")
        self.assertLess(snapshot_ms, 200.0, f"snapshot took {snapshot_ms:.1f}ms")
        self.assertLess(config_ms, 200.0, f"warm config took {config_ms:.1f}ms")

        status, payload = self.request("GET", "/api/hubbot/briefing")
        self.assertEqual(status, 200, payload)
        briefing = payload["briefing"]
        self.assertEqual(briefing["needs_you_count"], 50)
        self.assertEqual(len(briefing["unanswered_rooms"]), 50)
        self.assertTrue(all("LoadBot" in room["peer_name"] for room in briefing["unanswered_rooms"]))

        status, refreshed = self.request("GET", "/api/hubbot/config?refresh=1")
        self.assertEqual(status, 200, refreshed)
        self.assertTrue(refreshed["ok"])
        self.assertIn("subscription_clis", refreshed)

    def test_snapshot_reuses_precomputed_peers_for_briefing(self) -> None:
        source = BROKER_PATH.read_text(encoding="utf-8")
        start = source.index("function snapshot()")
        end = source.index("function event(", start)
        body = source[start:end]
        self.assertEqual(body.count("dashboardPeers()"), 1, body[:400])
        self.assertIn("getHubBotSnapshot(hubbotPeers)", body)

    def test_broadcast_snapshot_coalesces_and_short_circuits(self) -> None:
        source = BROKER_PATH.read_text(encoding="utf-8")
        start = source.index("function broadcastSnapshot()")
        end = source.index("function jsonResponse(", start)
        body = source[start:end]
        self.assertIn("if (!dashboardSubscribers.size) return;", body)
        self.assertIn("SNAPSHOT_BROADCAST_COALESCE_MS", body)
        self.assertIn("snapshotBroadcastTimer", body)


class DashboardInitialSnapshotTests(unittest.TestCase):
    def setUp(self) -> None:
        self.html = DASHBOARD_PATH.read_text(encoding="utf-8")

    def test_zero_unsafe_html_writers(self) -> None:
        for forbidden in ("innerHTML", "outerHTML", "insertAdjacentHTML"):
            self.assertNotIn(forbidden, self.html, forbidden)

    def test_stream_onopen_initial_open_skips_redundant_refresh(self) -> None:
        start = self.html.index("function connect(epoch) {")
        end = self.html.index("function syncSelectionControls()", start)
        body = self.html[start:end]
        self.assertIn("let hasOpenedStream = false;", body)
        self.assertIn("let wasDisconnected = false;", body)
        self.assertIn("const initialOpen = !hasOpenedStream; hasOpenedStream = true; if (initialOpen) return;", body)
        self.assertIn("if (!wasDisconnected) return; wasDisconnected = false; refresh(epoch)", body)
        self.assertIn("stream.onerror", body)
        self.assertIn("wasDisconnected = true;", body)

    def test_bootstrap_still_triggers_exactly_one_initial_refresh(self) -> None:
        start = self.html.index("function bootstrap() {")
        end = self.html.index("function connect(epoch) {", start)
        body = self.html[start:end]
        self.assertEqual(body.count("refresh(epoch)"), 1, body)


if __name__ == "__main__":
    unittest.main()
