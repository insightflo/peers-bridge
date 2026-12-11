#!/usr/bin/env python3
"""Offline unit tests for scripts/vm_wake_watchdog.py.

Zero live network and zero live SSH/HTTP: the hub is a local ``http.server``
where needed, and every transport is injected.  Every test starts from a
*clean* environment so leaked ``CLAUDE_PEERS_*`` / ``PEERS_VM_WAKE_*`` values
from a developer shell can never influence the suite.
"""

import base64
import contextlib
import datetime
import fcntl
import io
import json
import os
import pathlib
import shutil
import stat
import sys
import tempfile
import unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from unittest import mock

ROOT = pathlib.Path(__file__).resolve().parents[1]
SCRIPTS_DIR = ROOT / "scripts"
if str(SCRIPTS_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPTS_DIR))

import vm_wake_watchdog as wd  # noqa: E402

WAKE_OK_RESTARTED = {
    "returncode": 0,
    "stdout": "WAKE_OK service=active restarted=1\n",
    "stderr": "",
    "error": None,
}
WAKE_OK_GENERIC = {
    "returncode": 0,
    "stdout": "WAKE_OK service=none restarted=0\n",
    "stderr": "",
    "error": None,
}
WAKE_OK_ALREADY = {
    "returncode": 0,
    "stdout": "WAKE_OK service=active restarted=0\n",
    "stderr": "",
    "error": None,
}


def iso(ts):
    return wd.format_timestamp(ts)


class FakeClock:
    def __init__(self, now):
        self.now = float(now)

    def __call__(self):
        return self.now

    def advance(self, seconds):
        self.now += float(seconds)
        return self.now


class FakeSSH:
    def __init__(self, responses=None, default=None):
        self.calls = []
        self.responses = list(responses or [])
        self.default = default or dict(WAKE_OK_ALREADY)

    def __call__(self, host, remote_command, timeout):
        self.calls.append({"host": host, "command": remote_command, "timeout": timeout})
        if self.responses:
            return self.responses.pop(0)
        return dict(self.default)


class FakeHTTP:
    def __init__(self, responses=None):
        self.calls = []
        self.responses = list(responses or [])

    def __call__(self, url, method, timeout):
        self.calls.append({"url": url, "method": method, "timeout": timeout})
        if self.responses:
            return self.responses.pop(0)
        return {"status": 200, "headers": {}, "body": "", "error": None}


class FakeHub:
    def __init__(self, peers=None, error=None):
        self.calls = 0
        self.peers = list(peers or [])
        self.error = error

    def __call__(self):
        self.calls += 1
        if self.error:
            raise wd.HubError(self.error)
        return list(self.peers)


class MockHub:
    """Tiny local HTTP hub; records request headers/paths for assertions."""

    def __init__(self, routes=None, default=(404, {"error": "not found"}, "application/json")):
        self.routes = dict(routes or {})
        self.default = default
        self.requests = []
        hub = self

        class Handler(BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def _handle(self, method):
                length = int(self.headers.get("Content-Length") or 0)
                body = self.rfile.read(length) if length else b""
                hub.requests.append(
                    {
                        "method": method,
                        "path": self.path,
                        "headers": {k.lower(): v for k, v in self.headers.items()},
                        "body": body,
                    }
                )
                status, payload, content_type = hub.routes.get(self.path, hub.default)
                raw = payload if isinstance(payload, bytes) else json.dumps(payload).encode()
                self.send_response(status)
                self.send_header("Content-Type", content_type)
                self.send_header("Content-Length", str(len(raw)))
                self.end_headers()
                self.wfile.write(raw)

            def do_POST(self):
                self._handle("POST")

            def do_GET(self):
                self._handle("GET")

            def log_message(self, *args):
                pass

        self._server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self._thread = None

    @property
    def url(self):
        host, port = self._server.server_address[:2]
        return "http://%s:%d" % (host, port)

    def __enter__(self):
        import threading

        self._thread = threading.Thread(target=self._server.serve_forever, daemon=True)
        self._thread.start()
        return self

    def __exit__(self, *exc):
        self._server.shutdown()
        self._server.server_close()
        if self._thread:
            self._thread.join(timeout=5)
        return False

    def paths(self):
        return [request["path"] for request in self.requests]


class EnvIsolatedTestCase(unittest.TestCase):
    """Every test runs with a scrubbed environment and a private tmpdir."""

    ENV_PREFIXES = ("CLAUDE_PEERS_", "PEERS_VM_WAKE_")

    def setUp(self):
        patcher = mock.patch.dict(os.environ, {}, clear=True)
        patcher.start()
        self.addCleanup(patcher.stop)
        # Belt and braces: strip anything that patched process state re-adds.
        for key in list(os.environ):
            if key.startswith(self.ENV_PREFIXES):
                del os.environ[key]
        self.tmpdir = tempfile.mkdtemp(prefix="vm-wake-test-")
        self.addCleanup(shutil.rmtree, self.tmpdir, True)
        self.state_file = os.path.join(self.tmpdir, "state.json")
        self.config_file = os.path.join(self.tmpdir, "targets.json")

    # -- builders ---------------------------------------------------------
    def make_target(self, name="t1", **kwargs):
        values = {
            "name": name,
            "peer_id": "peer-" + name,
            "peer_alias": "Alias-" + name,
            "wake_method": "ssh",
            "ssh_host": "host-" + name,
            "wake_buffer_seconds": 20,
            "post_wake_grace_seconds": 45,
            "ssh_timeout_seconds": 12,
            "http_timeout_seconds": 15,
        }
        values.update(kwargs)
        return wd.Target(**values)

    def make_cfg(self, targets=None, **kwargs):
        cfg = wd.Config(
            state_file=self.state_file,
            targets=list(targets or []),
            skip_hub_check=kwargs.pop("skip_hub_check", False),
            **kwargs
        )
        return cfg

    def write_state(self, payload):
        path = pathlib.Path(self.state_file)
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(json.dumps(payload), encoding="utf-8")
        return path

    def read_state(self):
        return json.loads(pathlib.Path(self.state_file).read_text(encoding="utf-8"))


# --------------------------------------------------------------------------- #
# 1. generalized cooldown parser
# --------------------------------------------------------------------------- #
class CooldownParserTests(EnvIsolatedTestCase):
    NOW = 1_800_000_000.0

    def assertIsco(self, text, expected_iso):
        parsed = wd.parse_cooldown_until(text, self.NOW)
        self.assertIsNotNone(parsed, "no cooldown parsed from %r" % text)
        self.assertEqual(iso(parsed), expected_iso)

    def test_absolute_iso_anchors(self):
        cases = [
            "can wake again at 2027-01-02T03:04:05Z",
            "You can wake again at 2027-01-02T03:04:05Z.",
            "available at 2027-01-02T03:04:05Z",
            "available again at 2027-01-02T03:04:05Z",
            "retry after 2027-01-02T03:04:05Z",
            "cooldown until 2027-01-02T03:04:05Z",
            "cooldown ends 2027-01-02T03:04:05Z",
            "resumes at 2027-01-02T03:04:05Z",
            "unlocks at 2027-01-02T03:04:05Z",
        ]
        for text in cases:
            self.assertIsco(text, "2027-01-02T03:04:05Z")

    def test_absolute_iso_variants_and_case(self):
        self.assertIsco("CAN WAKE AGAIN AT 2027-01-02T03:04:05.250Z", "2027-01-02T03:04:05Z")
        self.assertIsco("Available At 2027-01-02T12:04:05+09:00", "2027-01-02T03:04:05Z")
        self.assertIsco("retry after 2027-01-02T03:04:05+0000", "2027-01-02T03:04:05Z")
        self.assertIsco("retry after 2027-01-02 03:04:05", "2027-01-02T03:04:05Z")

    def test_relative_durations(self):
        self.assertIsco("retry in 15 minutes", iso(self.NOW + 900))
        self.assertEqual(
            wd.parse_cooldown_until("retry in 15 minutes", self.NOW), self.NOW + 900
        )
        self.assertEqual(
            wd.parse_cooldown_until("cooling down for 300s", self.NOW), self.NOW + 300
        )
        self.assertEqual(
            wd.parse_cooldown_until("try again in 2h", self.NOW), self.NOW + 7200
        )
        self.assertEqual(
            wd.parse_cooldown_until("please wait 45 seconds", self.NOW), self.NOW + 45
        )
        self.assertEqual(
            wd.parse_cooldown_until("Waking again in 3 mins", self.NOW), self.NOW + 180
        )
        self.assertEqual(
            wd.parse_cooldown_until("cooldown: 1 hour", self.NOW), self.NOW + 3600
        )

    def test_http_retry_after_delta_seconds(self):
        self.assertEqual(wd.parse_retry_after("120", self.NOW), self.NOW + 120)
        self.assertIsNone(wd.parse_retry_after("0", self.NOW))
        self.assertIsNone(wd.parse_retry_after("-5", self.NOW))
        self.assertIsNone(wd.parse_retry_after("", self.NOW))

    def test_http_retry_after_http_date(self):
        # RFC-7231 HTTP-date, one hour in the future relative to NOW.
        future = datetime.datetime.fromtimestamp(
            self.NOW + 3600, datetime.timezone.utc
        )
        header = future.strftime("%a, %d %b %Y %H:%M:%S GMT")
        parsed = wd.parse_retry_after(header, self.NOW)
        self.assertIsNotNone(parsed)
        self.assertAlmostEqual(parsed, self.NOW + 3600, delta=1)
        self.assertIsNone(wd.parse_retry_after("not-a-date", self.NOW))

    def test_non_cooldown_errors_return_none(self):
        for text in (
            "",
            None,
            "quota exceeded",
            "permission denied (publickey)",
            "ssh: connect to host port 22: Connection refused",
            "retry in 0s",
            "cooldown until soon",
            "http status 500",
        ):
            self.assertIsNone(wd.parse_cooldown_until(text, self.NOW), repr(text))

    def test_earliest_candidate_wins(self):
        text = "retry in 10 minutes or can wake again at %s" % iso(self.NOW + 120)
        self.assertEqual(wd.parse_cooldown_until(text, self.NOW), self.NOW + 120)


# --------------------------------------------------------------------------- #
# 2. multi-target tick with exactly one shared hub query
# --------------------------------------------------------------------------- #
class MultiTargetTickTests(EnvIsolatedTestCase):
    def setUp(self):
        super().setUp()
        self.clock = FakeClock(1_800_000_000.0)
        self.target_a = self.make_target("A", peer_id="peer-a")
        self.target_b = self.make_target("B", peer_id="peer-b")
        self.target_c = self.make_target("C", peer_id="peer-c")
        self.cfg = self.make_cfg(
            [self.target_a, self.target_b, self.target_c],
            hub_url="http://hub.invalid",
            token="test-token",
        )

    def test_single_hub_query_and_per_target_isolation(self):
        self.write_state(
            {"targets": {"B": {"cooldown_until": iso(self.clock.now + 3600)}}}
        )
        hub = FakeHub([
            {"id": "peer-a", "status": "online", "backend_status": "ok"},
            {"id": "peer-b", "status": "offline", "backend_status": "ok"},
            {"id": "peer-c", "status": "offline", "backend_status": "ok"},
        ])
        ssh = FakeSSH(default=dict(WAKE_OK_GENERIC))
        watchdog = wd.Watchdog(self.cfg, clock=self.clock, ssh_runner=ssh, hub_fetcher=hub)

        result = watchdog.tick()

        self.assertEqual(hub.calls, 1, "hub must be queried exactly once per tick")
        self.assertEqual(result.targets["A"].action, "already_online")
        self.assertEqual(result.targets["B"].action, "cooldown_wait")
        self.assertEqual(result.targets["C"].action, "woken")
        # Exactly ONE wake probe: only the offline, non-cooling target C.
        self.assertEqual(len(ssh.calls), 1)
        self.assertEqual(ssh.calls[0]["host"], "host-C")
        self.assertEqual(result.targets["A"].extra["probes"], 0)
        self.assertEqual(result.targets["B"].extra["probes"], 0)

        stored = self.read_state()
        self.assertEqual(
            set(stored["targets"]), {"A", "B", "C"},
            "each target keeps an isolated sub-state",
        )
        self.assertEqual(stored["targets"]["A"]["state"], "online")
        self.assertNotIn("cooldown_until", stored["targets"]["A"])
        self.assertEqual(stored["targets"]["B"]["state"], "cooldown")
        self.assertEqual(stored["targets"]["C"]["state"], "woken")

    def test_online_target_clears_previous_cooldown(self):
        self.cfg.targets = [self.target_a]
        self.write_state(
            {"targets": {"A": {
                "state": "cooldown",
                "cooldown_until": iso(self.clock.now + 9999),
                "next_retry_at": iso(self.clock.now + 9999),
                "consecutive_errors": 4,
            }}}
        )
        hub = FakeHub([{"id": "peer-a", "status": "online", "backend_status": "ok"}])
        ssh = FakeSSH()
        watchdog = wd.Watchdog(self.cfg, clock=self.clock, ssh_runner=ssh, hub_fetcher=hub)
        result = watchdog.tick()
        self.assertEqual(result.targets["A"].action, "already_online")
        self.assertEqual(ssh.calls, [])
        stored = self.read_state()["targets"]["A"]
        self.assertNotIn("cooldown_until", stored)
        self.assertNotIn("next_retry_at", stored)
        self.assertEqual(stored["consecutive_errors"], 0)

    def test_degraded_peer_is_not_treated_as_online(self):
        self.cfg.targets = [self.target_a]
        hub = FakeHub([{"id": "peer-a", "status": "online", "backend_status": "degraded"}])
        ssh = FakeSSH()
        watchdog = wd.Watchdog(self.cfg, clock=self.clock, ssh_runner=ssh, hub_fetcher=hub)
        result = watchdog.tick()
        self.assertEqual(result.targets["A"].action, "woken")
        self.assertEqual(len(ssh.calls), 1)

    def test_hub_error_does_not_crash_tick(self):
        self.cfg.targets = [self.target_a]
        hub = FakeHub(error="hub unreachable: boom")
        ssh = FakeSSH()
        watchdog = wd.Watchdog(self.cfg, clock=self.clock, ssh_runner=ssh, hub_fetcher=hub)
        result = watchdog.tick()
        self.assertIn("hub unreachable", result.hub_error or "")
        self.assertEqual(result.targets["A"].action, "woken")

    def test_disabled_target_skipped_without_probe(self):
        self.cfg.targets = [self.make_target("off", enabled=False)]
        hub = FakeHub([])
        ssh = FakeSSH()
        watchdog = wd.Watchdog(self.cfg, clock=self.clock, ssh_runner=ssh, hub_fetcher=hub)
        result = watchdog.tick()
        self.assertEqual(result.targets["off"].action, "disabled")
        self.assertEqual(ssh.calls, [])

    def test_skip_hub_check_makes_no_hub_call(self):
        self.cfg.skip_hub_check = True
        self.cfg.targets = [self.target_c]
        hub = FakeHub([])
        ssh = FakeSSH()
        watchdog = wd.Watchdog(self.cfg, clock=self.clock, ssh_runner=ssh, hub_fetcher=hub)
        result = watchdog.tick()
        self.assertEqual(hub.calls, 0)
        self.assertEqual(result.targets["C"].action, "woken")


# --------------------------------------------------------------------------- #
# 3. SSH wake: systemd recovery vs generic probe
# --------------------------------------------------------------------------- #
class SshWakeTests(EnvIsolatedTestCase):
    def setUp(self):
        super().setUp()
        self.clock = FakeClock(1_800_000_000.0)
        self.hub = FakeHub([{"id": "peer-x", "status": "offline"}])

    def _run(self, target, ssh):
        cfg = self.make_cfg([target], hub_url="http://hub.invalid")
        watchdog = wd.Watchdog(cfg, clock=self.clock, ssh_runner=ssh, hub_fetcher=self.hub)
        return watchdog.tick()

    def test_systemd_service_recovery_builds_validated_command(self):
        target = self.make_target(
            "sysd",
            service_user="openbot",
            service_uid="990",
            service_name="peers-openbot-bridge.service",
        )
        ssh = FakeSSH(default=dict(WAKE_OK_RESTARTED))
        result = self._run(target, ssh)
        self.assertEqual(result.targets["sysd"].action, "woken")
        self.assertEqual(len(ssh.calls), 1)
        command = ssh.calls[0]["command"]
        self.assertIn("systemctl --user", command)
        self.assertIn("peers-openbot-bridge.service", command)
        self.assertIn("XDG_RUNTIME_DIR", command)
        self.assertTrue(result.targets["sysd"].extra["restarted"])
        self.assertEqual(
            result.targets["sysd"].extra["service_name"], "peers-openbot-bridge.service"
        )

    def test_generic_ssh_wake_without_service_name(self):
        target = self.make_target("generic", service_name="")
        ssh = FakeSSH(default=dict(WAKE_OK_GENERIC))
        result = self._run(target, ssh)
        self.assertEqual(result.targets["generic"].action, "woken")
        self.assertEqual(len(ssh.calls), 1)
        self.assertEqual(ssh.calls[0]["command"], wd.build_probe_command())
        self.assertIn("printf", ssh.calls[0]["command"])
        self.assertNotIn("systemctl", ssh.calls[0]["command"])
        self.assertIsNone(result.targets["generic"].extra["service_name"])

    def test_ssh_cooldown_message_becomes_cooldown_state(self):
        target = self.make_target("cool")
        ssh = FakeSSH([
            {
                "returncode": 1,
                "stdout": "",
                "stderr": "sandbox sleeping; you can wake again at %s"
                % iso(self.clock.now + 600),
                "error": None,
            }
        ])
        result = self._run(target, ssh)
        self.assertEqual(result.targets["cool"].action, "cooldown_detected")
        stored = self.read_state()["targets"]["cool"]
        self.assertEqual(
            wd.parse_timestamp(stored["cooldown_until"]), self.clock.now + 600 + 20
        )
        # Second tick stays inside the cooldown: zero probes.
        ssh2 = FakeSSH()
        result2 = self._run(target, ssh2)
        self.assertEqual(result2.targets["cool"].action, "cooldown_wait")
        self.assertEqual(ssh2.calls, [])

    def test_ssh_error_uses_capped_exponential_backoff(self):
        target = self.make_target("boom")
        ssh = FakeSSH([
            {"returncode": 255, "stdout": "", "stderr": "ssh: connect refused", "error": None}
            for _ in range(5)
        ])
        expected = [60, 120, 240, 480, 600]
        for want in expected:
            result = self._run(target, ssh)
            self.assertEqual(result.targets["boom"].action, "ssh_error")
            self.assertEqual(result.targets["boom"].extra["backoff_seconds"], want)
            self.clock.advance(10000)
        self.assertEqual(len(ssh.calls), 5)


# --------------------------------------------------------------------------- #
# 4. HTTP wake method
# --------------------------------------------------------------------------- #
class HttpWakeTests(EnvIsolatedTestCase):
    def setUp(self):
        super().setUp()
        self.clock = FakeClock(1_800_000_000.0)
        self.hub = FakeHub([{"id": "peer-h", "status": "offline"}])

    def _target(self, url="https://wake.example.invalid/api/wake", **kwargs):
        kwargs.setdefault("wake_method", "http")
        kwargs.setdefault("peer_id", "peer-h")
        kwargs.setdefault("ssh_host", "")
        return self.make_target("http", wake_url=url, **kwargs)

    def _run(self, target, http, allow_insecure_http=False):
        cfg = self.make_cfg(
            [target], hub_url="http://hub.invalid",
            allow_insecure_http=allow_insecure_http,
        )
        watchdog = wd.Watchdog(
            cfg, clock=self.clock,
            http_runner=http, hub_fetcher=self.hub,
        )
        return watchdog.tick()

    def test_http_200_marks_woken(self):
        http = FakeHTTP([{"status": 200, "headers": {}, "body": "", "error": None}])
        target = self._target()
        result = self._run(target, http)
        self.assertEqual(result.targets["http"].action, "woken")
        self.assertEqual(len(http.calls), 1)
        self.assertEqual(http.calls[0]["url"], "https://wake.example.invalid/api/wake")
        self.assertEqual(http.calls[0]["method"], "GET")

    def test_http_429_retry_after_header_triggers_cooldown(self):
        http = FakeHTTP([{
            "status": 429,
            "headers": {"Retry-After": "120"},
            "body": "slow down",
            "error": None,
        }])
        result = self._run(self._target(), http)
        self.assertEqual(result.targets["http"].action, "cooldown_detected")
        stored = self.read_state()["targets"]["http"]
        self.assertEqual(
            wd.parse_timestamp(stored["cooldown_until"]), self.clock.now + 120 + 20
        )

    def test_http_503_body_cooldown_text_triggers_cooldown(self):
        http = FakeHTTP([{
            "status": 503,
            "headers": {},
            "body": "service sleeping, cooling down for 10 minutes",
            "error": None,
        }])
        result = self._run(self._target(), http)
        self.assertEqual(result.targets["http"].action, "cooldown_detected")
        stored = self.read_state()["targets"]["http"]
        self.assertEqual(
            wd.parse_timestamp(stored["cooldown_until"]), self.clock.now + 600 + 20
        )

    def test_http_500_uses_backoff(self):
        http = FakeHTTP([{"status": 500, "headers": {}, "body": "boom", "error": None}])
        result = self._run(self._target(), http)
        self.assertEqual(result.targets["http"].action, "http_error")
        self.assertEqual(result.targets["http"].extra["backoff_seconds"], 60)

    def test_file_url_rejected_before_any_request(self):
        http = FakeHTTP()
        target = self._target(url="file:///etc/passwd")
        result = self._run(target, http, allow_insecure_http=True)
        self.assertEqual(result.targets["http"].action, "invalid_config")
        self.assertEqual(http.calls, [])
        self.assertEqual(result.targets["http"].extra["probes"], 0)

    def test_http_url_rejected_unless_allowed(self):
        http = FakeHTTP()
        target = self._target(url="http://127.0.0.1:9/wake")
        result = self._run(target, http)
        self.assertEqual(result.targets["http"].action, "invalid_config")
        self.assertEqual(http.calls, [])

    def test_http_url_allowed_with_opt_in(self):
        http = FakeHTTP([{"status": 200, "headers": {}, "body": "", "error": None}])
        target = self._target(url="http://127.0.0.1:9/wake")
        result = self._run(target, http, allow_insecure_http=True)
        self.assertEqual(result.targets["http"].action, "woken")
        self.assertEqual(len(http.calls), 1)

    def test_http_post_method_forwarded(self):
        http = FakeHTTP([{"status": 200, "headers": {}, "body": "", "error": None}])
        target = self._target(wake_http_method="POST")
        self._run(target, http)
        self.assertEqual(http.calls[0]["method"], "POST")

    def test_http_network_error_backs_off(self):
        http = FakeHTTP([{"status": None, "headers": {}, "body": "", "error": "timed out"}])
        result = self._run(self._target(), http)
        self.assertEqual(result.targets["http"].action, "http_error")
        self.assertIn("timed out", result.targets["http"].detail)


# --------------------------------------------------------------------------- #
# 5. hub transport, injection safety, redaction, state handling, CLI
# --------------------------------------------------------------------------- #
class HubTransportTests(EnvIsolatedTestCase):
    def _cfg(self, url, token="tok"):
        return wd.Config(hub_url=url, token=token, hub_timeout=5)

    def test_list_peers_headers_and_body(self):
        hub = MockHub(routes={"/list-peers": (200, {"peers": [{"id": "p1"}]}, "application/json")})
        with hub:
            peers = wd.fetch_peers(self._cfg(hub.url, token="raw-token"))
        self.assertEqual(peers, [{"id": "p1"}])
        request = hub.requests[0]
        self.assertEqual(request["method"], "POST")
        self.assertEqual(request["path"], "/list-peers")
        self.assertEqual(request["headers"]["authorization"], "Bearer raw-token")
        self.assertEqual(request["headers"]["user-agent"], wd.USER_AGENT)
        self.assertEqual(request["body"], b"{}")

    def test_snapshot_fallback_on_404_keeps_auth_and_ua(self):
        hub = MockHub(
            routes={
                "/list-peers": (404, {"error": "no"}, "application/json"),
                "/api/snapshot": (200, {"peers": [{"id": "p2"}]}, "application/json"),
            }
        )
        with hub:
            peers = wd.fetch_peers(self._cfg(hub.url, token="Bearer scheme-token"))
        self.assertEqual(peers, [{"id": "p2"}])
        self.assertEqual(hub.paths(), ["/list-peers", "/api/snapshot"])
        fallback = hub.requests[1]
        self.assertEqual(fallback["method"], "GET")
        self.assertEqual(fallback["headers"]["authorization"], "Bearer scheme-token")
        self.assertEqual(fallback["headers"]["user-agent"], wd.USER_AGENT)

    def test_snapshot_fallback_on_405(self):
        hub = MockHub(
            routes={
                "/list-peers": (405, {"error": "method"}, "application/json"),
                "/api/snapshot": (200, {"peers": []}, "application/json"),
            }
        )
        with hub:
            self.assertEqual(wd.fetch_peers(self._cfg(hub.url)), [])

    def test_html_response_rejected_cleanly(self):
        hub = MockHub(routes={"/list-peers": (200, b"<html>login</html>", "text/html")})
        with hub, self.assertRaises(wd.HubError):
            wd.fetch_peers(self._cfg(hub.url))

    def test_500_not_retried_as_fallback(self):
        hub = MockHub(routes={"/list-peers": (500, {"error": "boom"}, "application/json")})
        with hub, self.assertRaises(wd.HubError):
            wd.fetch_peers(self._cfg(hub.url))
        self.assertEqual(hub.paths(), ["/list-peers"])

    def test_missing_hub_url_raises(self):
        with self.assertRaises(wd.HubError):
            wd.fetch_peers(wd.Config(hub_url=""))


class InjectionSafetyTests(EnvIsolatedTestCase):
    def setUp(self):
        super().setUp()
        self.clock = FakeClock(1_800_000_000.0)
        self.hub = FakeHub([{"id": "peer-x", "status": "offline"}])

    def _tick(self, target):
        ssh = FakeSSH()
        cfg = self.make_cfg([target], hub_url="http://hub.invalid")
        watchdog = wd.Watchdog(cfg, clock=self.clock, ssh_runner=ssh, hub_fetcher=self.hub)
        return watchdog.tick(), ssh

    def test_bad_service_user_rejected_before_subprocess(self):
        target = self.make_target(
            "bad", service_user="openbot; rm -rf /", service_uid="990",
            service_name="svc.service",
        )
        result, ssh = self._tick(target)
        self.assertEqual(result.targets["bad"].action, "invalid_config")
        self.assertEqual(ssh.calls, [])

    def test_bad_service_uid_rejected_before_subprocess(self):
        target = self.make_target(
            "bad", service_user="openbot", service_uid="990;id",
            service_name="svc.service",
        )
        result, ssh = self._tick(target)
        self.assertEqual(result.targets["bad"].action, "invalid_config")
        self.assertEqual(ssh.calls, [])
        self.assertEqual(result.exit_code, 2)

    def test_bad_service_name_rejected_before_subprocess(self):
        target = self.make_target(
            "bad", service_user="openbot", service_uid="990",
            service_name="svc.service; reboot",
        )
        result, ssh = self._tick(target)
        self.assertEqual(result.targets["bad"].action, "invalid_config")
        self.assertEqual(ssh.calls, [])

    def test_ssh_host_with_proxycommand_rejected_before_subprocess(self):
        target = self.make_target("bad", ssh_host="-oProxyCommand=touch /tmp/pwn")
        result, ssh = self._tick(target)
        self.assertEqual(result.targets["bad"].action, "invalid_config")
        self.assertEqual(ssh.calls, [])
        self.assertIn("ssh_host", result.targets["bad"].detail)

    def test_missing_ssh_host_rejected(self):
        target = self.make_target("bad", ssh_host="")
        result, ssh = self._tick(target)
        self.assertEqual(result.targets["bad"].action, "invalid_config")
        self.assertEqual(ssh.calls, [])

    def test_default_ssh_runner_never_calls_subprocess_for_bad_host(self):
        with mock.patch.object(wd.subprocess, "run") as run:
            outcome = wd.default_ssh_runner("-oProxyCommand=id", "echo", 5)
        self.assertEqual(outcome["returncode"], None)
        self.assertIn("ssh_host", outcome["error"])
        run.assert_not_called()

    def test_default_ssh_runner_uses_argv_only(self):
        completed = mock.Mock(returncode=0, stdout="WAKE_OK restarted=0\n", stderr="")
        with mock.patch.object(wd.subprocess, "run", return_value=completed) as run:
            wd.default_ssh_runner("my-vm", "printf hi", 5)
        argv = run.call_args[0][0]
        self.assertEqual(argv[0], "ssh")
        self.assertIn("my-vm", argv)
        self.assertIn("printf hi", argv)
        self.assertNotIsInstance(argv, str)
        self.assertNotIn("shell", run.call_args[1])

    def test_default_ssh_runner_decodes_non_utf8_cp949_stdout(self):
        """A real ssh subprocess emitting CP949 bytes must not raise."""
        bindir = os.path.join(self.tmpdir, "bin")
        os.makedirs(bindir, exist_ok=True)
        fake_ssh = os.path.join(bindir, "ssh")
        with open(fake_ssh, "w", encoding="utf-8") as handle:
            handle.write(
                "#!/bin/sh\n"
                "exec %s -c 'import sys; "
                "sys.stdout.buffer.write("
                "b\"\\xc0\\xfd WAKE_OK service=active restarted=0\\n\"); "
                "sys.stdout.buffer.flush()'\n" % sys.executable
            )
        os.chmod(fake_ssh, stat.S_IRWXU)
        os.environ["PATH"] = bindir + os.pathsep + "/usr/bin:/bin:/usr/local/bin"

        outcome = wd.default_ssh_runner("my-vm", "echo", 5)

        self.assertEqual(outcome["returncode"], 0)
        self.assertIsNone(outcome["error"])
        self.assertIn("WAKE_OK service=active restarted=0", outcome["stdout"])
        # Invalid CP949 lead/trail bytes are replaced, never fatal.
        self.assertIn("\ufffd", outcome["stdout"])


class RedactionAndStateTests(EnvIsolatedTestCase):
    def setUp(self):
        super().setUp()
        self.clock = FakeClock(1_800_000_000.0)
        self.token = "stale-leak-token-value"

    def test_token_never_leaks_to_output_json_or_state(self):
        target = self.make_target("leaky", peer_id="peer-leaky")
        hub = FakeHub(error="hub rejected Authorization: Bearer %s" % self.token)
        ssh = FakeSSH([{
            "returncode": 1,
            "stdout": "",
            "stderr": "remote says token=%s is invalid" % self.token,
            "error": None,
        }])
        cfg = self.make_cfg([target], hub_url="http://hub.invalid", token=self.token)
        watchdog = wd.Watchdog(cfg, clock=self.clock, ssh_runner=ssh, hub_fetcher=hub)
        result = watchdog.tick()

        rendered = json.dumps(result.to_dict(), ensure_ascii=False)
        self.assertNotIn(self.token, rendered)

        buffer = io.StringIO()
        with contextlib.redirect_stdout(buffer), contextlib.redirect_stderr(buffer):
            wd.emit(result, as_json=False)
            wd.emit(result, as_json=True)
            wd.run_status(cfg, as_json=True)
        self.assertNotIn(self.token, buffer.getvalue())

        self.assertNotIn(self.token, pathlib.Path(self.state_file).read_text(encoding="utf-8"))

    def test_state_file_is_atomic_0600_and_scrubs_credentials(self):
        path = pathlib.Path(self.state_file)
        wd.save_state(path, {"targets": {"a": {"state": "online"}}, "token": "nope"})
        mode = stat.S_IMODE(os.stat(str(path)).st_mode)
        self.assertEqual(mode, 0o600)
        stored = json.loads(path.read_text(encoding="utf-8"))
        self.assertNotIn("token", stored)
        self.assertEqual(stored["targets"]["a"]["state"], "online")
        leftovers = [p for p in path.parent.iterdir() if ".tmp." in p.name]
        self.assertEqual(leftovers, [])

    def test_corrupt_state_file_is_tolerated(self):
        pathlib.Path(self.state_file).write_text("{not json", encoding="utf-8")
        self.assertEqual(wd.load_state(pathlib.Path(self.state_file)), {})

    def test_flock_contention_returns_locked_skip(self):
        cfg = self.make_cfg([self.make_target("a")], skip_hub_check=True)
        lock_fd = wd.acquire_state_lock(cfg.state_path)
        self.assertIsNotNone(lock_fd)
        try:
            result = wd.run_once(cfg)
        finally:
            wd.release_state_lock(lock_fd)
        self.assertEqual(result.action, "locked_skip")
        self.assertEqual(result.targets["*"].action, "locked_skip")

    def test_lock_is_released_after_run(self):
        cfg = self.make_cfg([self.make_target("a")], skip_hub_check=True)
        cfg.targets[0].ssh_host = ""
        result = wd.run_once(cfg)
        self.assertEqual(result.action, "invalid_config")
        again = wd.acquire_state_lock(cfg.state_path)
        self.assertIsNotNone(again, "lock must be released")
        wd.release_state_lock(again)


class CliAndConfigTests(EnvIsolatedTestCase):
    def setUp(self):
        super().setUp()
        self.clock = FakeClock(1_800_000_000.0)

    def _parse(self, argv):
        return wd.build_parser().parse_args(argv)

    def test_init_config_writes_starter_and_is_loadable(self):
        target = os.path.join(self.tmpdir, "starter.json")
        with contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(wd.init_config(target), 0)
        raw = pathlib.Path(target).read_text(encoding="utf-8")
        payload = json.loads(raw)
        self.assertIn("defaults", payload)
        self.assertIn("targets", payload)
        # Four generic, disabled-by-default examples covering every OS pattern.
        self.assertEqual(len(payload["targets"]), 4)
        self.assertTrue(all(item["enabled"] is False for item in payload["targets"]))
        self.assertEqual(
            [item.get("service_manager") for item in payload["targets"]],
            ["systemd", "windows_task", "launchd", None],
        )
        self.assertEqual(
            [item["wake_method"] for item in payload["targets"]],
            ["ssh", "ssh", "ssh", "http"],
        )
        self.assertEqual(payload["targets"][1]["windows_task_name"], "OpenBotPeersBridge")
        self.assertEqual(
            payload["targets"][2]["service_name"], "com.example.openbot-peers-bridge"
        )
        self.assertTrue(payload["targets"][3]["wake_url"].startswith("https://"))
        # Public-safe placeholders only: zero private hostnames/peer IDs/users.
        for private in (
            "instabox", "fjylcxmj", "openbot01", "OpenBot-Instabox",
            "peers_bridge", ".internal", "990",
        ):
            self.assertNotIn(private, raw)
        for placeholder in (
            "my-linux-box", "my-windows-pc", "my-mac-mini", "hub.example.com",
        ):
            self.assertIn(placeholder, raw)
        _defaults, targets = wd.load_targets_from_file(pathlib.Path(target))
        self.assertEqual(
            [item.effective_service_manager() for item in targets],
            ["systemd", "windows_task", "launchd", "none"],
        )
        self.assertEqual(targets[0].service_name, "peers-bridge.service")
        self.assertEqual(targets[1].resolved_windows_task_name(), "OpenBotPeersBridge")
        self.assertEqual(targets[2].service_name, "com.example.openbot-peers-bridge")
        self.assertEqual(targets[3].wake_method, "http")
        for item in targets:
            self.assertEqual(item.validate(), [], item.name)
        self.assertEqual(stat.S_IMODE(os.stat(target).st_mode), 0o600)

    def test_init_config_refuses_overwrite_without_force(self):
        target = os.path.join(self.tmpdir, "starter.json")
        pathlib.Path(target).write_text("{}", encoding="utf-8")
        with contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
            self.assertEqual(wd.init_config(target), 2)
            self.assertEqual(wd.init_config(target, force=True), 0)

    def test_config_file_parsing_applies_defaults(self):
        config = {
            "defaults": {"wake_buffer_seconds": 33, "post_wake_grace_seconds": 7},
            "targets": [
                {"name": "a", "peer_alias": "Alias", "wake_method": "ssh", "ssh_host": "h"},
                {"name": "b", "wake_method": "http", "wake_url": "https://example.invalid/x"},
            ],
        }
        pathlib.Path(self.config_file).write_text(json.dumps(config), encoding="utf-8")
        cfg = wd.build_config(self._parse(
            ["--config", self.config_file, "--state-file", self.state_file, "--hub-url", "http://hub.invalid"]
        ))
        self.assertEqual([t.name for t in cfg.targets], ["a", "b"])
        self.assertEqual(cfg.targets[0].wake_buffer_seconds, 33)
        self.assertEqual(cfg.targets[1].post_wake_grace_seconds, 7)
        self.assertEqual(cfg.targets[1].wake_http_method, "GET")
        self.assertEqual(cfg.hub_url, "http://hub.invalid")

    def test_duplicate_target_names_rejected(self):
        config = {"targets": [{"name": "a"}, {"name": "a"}]}
        pathlib.Path(self.config_file).write_text(json.dumps(config), encoding="utf-8")
        with self.assertRaises(wd.ConfigError):
            wd.load_targets_from_file(pathlib.Path(self.config_file))

    def test_single_target_convenience_flags(self):
        cfg = wd.build_config(self._parse([
            "--name", "solo",
            "--ssh-host", "my-vm",
            "--peer-alias", "Solo",
            "--state-file", self.state_file,
            "--wake-buffer", "5",
        ]))
        self.assertEqual(len(cfg.targets), 1)
        target = cfg.targets[0]
        self.assertEqual(target.name, "solo")
        self.assertEqual(target.wake_method, "ssh")
        self.assertEqual(target.ssh_host, "my-vm")
        self.assertEqual(target.wake_buffer_seconds, 5)

    def test_dry_run_probes_nothing_and_writes_nothing(self):
        target = self.make_target("a", peer_id="peer-a")
        hub = FakeHub([{"id": "peer-a", "status": "offline"}])
        ssh = FakeSSH()
        cfg = self.make_cfg([target], hub_url="http://hub.invalid", dry_run=True)
        watchdog = wd.Watchdog(cfg, clock=self.clock, ssh_runner=ssh, hub_fetcher=hub)
        result = watchdog.tick()
        self.assertEqual(result.targets["a"].action, "dry_run")
        self.assertEqual(ssh.calls, [])
        self.assertFalse(pathlib.Path(self.state_file).exists())

    def test_advanced_cooldown_not_bypassed_by_dry_run(self):
        self.write_state({"targets": {"a": {"cooldown_until": iso(self.clock.now + 300)}}})
        target = self.make_target("a", peer_id="peer-a")
        hub = FakeHub([{"id": "peer-a", "status": "offline"}])
        cfg = self.make_cfg([target], hub_url="http://hub.invalid", dry_run=True)
        watchdog = wd.Watchdog(cfg, clock=self.clock, ssh_runner=FakeSSH(), hub_fetcher=hub)
        result = watchdog.tick()
        self.assertEqual(result.targets["a"].action, "cooldown_wait")

    def test_leaked_environment_is_immune_when_hub_not_used(self):
        os.environ["CLAUDE_PEERS_BROKER_URL"] = "http://127.0.0.1:1"
        os.environ["CLAUDE_PEERS_BROKER_AUTH"] = "stale-leak"
        os.environ["PEERS_VM_WAKE_TOKEN"] = "stale-leak"
        cfg = wd.build_config(self._parse([
            "--name", "safe", "--ssh-host", "my-vm",
            "--state-file", self.state_file,
            "--skip-hub-check", "--json",
        ]))
        cfg.targets[0].ssh_host = ""
        with mock.patch.object(wd.urllib.request, "urlopen") as urlopen:
            result = wd.run_once(cfg)
        urlopen.assert_not_called()
        self.assertEqual(result.action, "invalid_config")
        rendered = json.dumps(result.to_dict())
        self.assertNotIn("stale-leak", rendered)
        self.assertNotIn("stale-leak", pathlib.Path(self.state_file).read_text(encoding="utf-8"))

    def test_explicit_cli_values_beat_leaked_env(self):
        os.environ["CLAUDE_PEERS_BROKER_URL"] = "http://127.0.0.1:1"
        os.environ["CLAUDE_PEERS_BROKER_AUTH"] = "stale-leak"
        cfg = wd.build_config(self._parse([
            "--hub-url", "https://hub.example.invalid",
            "--token", "fresh-token",
            "--state-file", self.state_file,
            "--name", "a", "--ssh-host", "h",
        ]))
        self.assertEqual(cfg.hub_url, "https://hub.example.invalid")
        self.assertEqual(cfg.authorization, "Bearer fresh-token")

    def test_parser_help_works_and_exposes_all_modes(self):
        buffer = io.StringIO()
        with contextlib.redirect_stdout(buffer), self.assertRaises(SystemExit) as ctx:
            wd.build_parser().parse_args(["--help"])
        self.assertEqual(ctx.exception.code, 0)
        text = buffer.getvalue()
        for flag in (
            "--config", "--init-config", "--once", "--daemon", "--status",
            "--dry-run", "--json", "--skip-hub-check", "--allow-insecure-http",
            "--strict-exit",
        ):
            self.assertIn(flag, text)

    def test_normalize_authorization_preserves_scheme(self):
        self.assertEqual(wd.normalize_authorization("Bearer abc"), "Bearer abc")
        self.assertEqual(wd.normalize_authorization("Basic dXNlcg=="), "Basic dXNlcg==")
        self.assertEqual(wd.normalize_authorization("raw"), "Bearer raw")
        self.assertEqual(wd.normalize_authorization(""), "")

    def test_no_targets_reports_no_targets(self):
        cfg = self.make_cfg([])
        result = wd.run_once(cfg)
        self.assertEqual(result.action, "no_targets")


# --------------------------------------------------------------------------- #
# 6. cross-OS service_manager selection & validation
# --------------------------------------------------------------------------- #
class ServiceManagerValidationTests(EnvIsolatedTestCase):
    def test_auto_mode_uses_systemd_only_when_a_unit_is_set(self):
        plain = self.make_target("plain")
        self.assertEqual(plain.effective_service_manager(), "none")
        unit = self.make_target("unit", service_name="peers-bridge.service")
        self.assertEqual(unit.effective_service_manager(), "systemd")
        self.assertEqual(unit.validate(), [])

    def test_all_supported_managers_validate(self):
        cases = {
            "systemd": dict(service_manager="systemd", service_name="peers-bridge.service"),
            "windows_task": dict(
                service_manager="windows_task", windows_task_name="OpenBotPeersBridge"
            ),
            "launchd": dict(
                service_manager="launchd",
                service_name="com.example.openbot-peers-bridge",
            ),
            "none": dict(service_manager="none"),
        }
        for manager, extra in cases.items():
            target = self.make_target(manager, **extra)
            self.assertEqual(target.validate(), [], manager)
            self.assertEqual(target.effective_service_manager(), manager)

    def test_invalid_service_manager_rejected(self):
        target = self.make_target(
            "bad", service_manager="runit", service_name="peers-bridge.service"
        )
        self.assertIn("invalid service_manager", target.validate())

    def test_invalid_service_manager_never_probes(self):
        clock = FakeClock(1_800_000_000.0)
        target = self.make_target(
            "bad", service_manager="systemctl", service_name="peers-bridge.service"
        )
        ssh = FakeSSH()
        cfg = self.make_cfg([target], hub_url="http://hub.invalid")
        watchdog = wd.Watchdog(
            cfg, clock=clock, ssh_runner=ssh,
            hub_fetcher=FakeHub([{"id": "peer-bad", "status": "offline"}]),
        )
        result = watchdog.tick()
        self.assertEqual(result.targets["bad"].action, "invalid_config")
        self.assertEqual(ssh.calls, [])
        self.assertEqual(result.exit_code, 2)

    def test_windows_task_name_rejects_injection_attempts(self):
        for name in (
            "Foo; calc.exe",
            "$(whoami)",
            "Foo'bar",
            "`calc`",
            "Foo | calc",
            "Foo & calc",
            "Foo > owned",
            "Foo < input",
            "Foo\ncalc",
            "Foo\r\ncalc",
            "..",
            "Foo..bar",
            "",
            "   ",
            "a" * 129,
        ):
            self.assertTrue(
                wd.validate_windows_task_name(name), "should reject %r" % name
            )
            with self.assertRaises(wd.ConfigError, msg="builder must reject %r" % name):
                wd.build_windows_task_command(name)

    def test_windows_task_name_accepts_generic_names(self):
        for name in ("OpenBotPeersBridge", "peers-bridge", "My Task 01.v2", "peers_bridge"):
            self.assertEqual(wd.validate_windows_task_name(name), [], name)

    def test_windows_manager_uses_service_name_alias_and_rejects_bad_alias(self):
        alias = self.make_target(
            "win", service_manager="windows_task", service_name="OpenBotPeersBridge"
        )
        self.assertEqual(alias.resolved_windows_task_name(), "OpenBotPeersBridge")
        self.assertEqual(alias.validate(), [])

        preferred = self.make_target(
            "win2", service_manager="windows_task",
            service_name="ignored", windows_task_name="My Task 01",
        )
        self.assertEqual(preferred.resolved_windows_task_name(), "My Task 01")
        self.assertEqual(preferred.validate(), [])

        bad = self.make_target(
            "win3", service_manager="windows_task", service_name="Foo; calc.exe"
        )
        self.assertIn("invalid windows_task_name", bad.validate())

        missing = self.make_target("win4", service_manager="windows_task")
        self.assertIn("missing windows_task_name", missing.validate())

    def test_launchd_label_and_uid_validation(self):
        good = self.make_target(
            "mac", service_manager="launchd",
            service_name="com.example.openbot-peers-bridge",
        )
        self.assertEqual(good.validate(), [])

        for label in ("com.example; rm -rf /", "com.example`id`", "$(id -u)", "", "a b"):
            target = self.make_target(
                "mac", service_manager="launchd", service_name=label
            )
            self.assertTrue(target.validate(), "should reject label %r" % label)

        bad_uid = self.make_target(
            "mac", service_manager="launchd",
            service_name="com.example.bridge", service_uid="501;id",
        )
        self.assertIn("invalid service_uid", bad_uid.validate())

    def test_single_user_systemd_needs_no_service_user(self):
        target = self.make_target(
            "solo-linux", service_manager="systemd",
            service_name="peers-bridge.service",
        )
        self.assertEqual(target.validate(), [])
        command = wd.build_remote_command("", "", "peers-bridge.service")
        self.assertNotIn("sudo", command)
        self.assertIn("systemctl --user", command)
        self.assertIn("$(id -u)", command)
        self.assertIn("peers-bridge.service", command)

        with_uid = wd.build_remote_command("", "1000", "peers-bridge.service")
        self.assertNotIn("sudo", with_uid)
        self.assertIn("/run/user/1000", with_uid)

    def test_systemd_still_rejects_bad_user_and_uid(self):
        bad_user = self.make_target(
            "u", service_manager="systemd", service_name="svc.service",
            service_user="peers;id",
        )
        self.assertIn("invalid service_user", bad_user.validate())
        bad_uid = self.make_target(
            "i", service_manager="systemd", service_name="svc.service",
            service_uid="1000;id",
        )
        self.assertIn("invalid service_uid", bad_uid.validate())


# --------------------------------------------------------------------------- #
# 7. Windows Scheduled Task command (Base64 UTF-16LE PowerShell)
# --------------------------------------------------------------------------- #
class WindowsTaskCommandTests(EnvIsolatedTestCase):
    PREFIX = "powershell -NoProfile -NonInteractive -EncodedCommand "

    def _decode(self, command):
        self.assertTrue(command.startswith(self.PREFIX), command[:80])
        encoded = command[len(self.PREFIX):]
        # Nothing but Base64 may appear after the flags (no cmd.exe operators).
        self.assertRegex(encoded, r"^[A-Za-z0-9+/]+={0,2}$")
        return base64.b64decode(encoded).decode("utf-16-le")

    def test_command_decodes_to_expected_powershell(self):
        command = wd.build_windows_task_command("OpenBotPeersBridge")
        script = self._decode(command)
        self.assertIn("Get-ScheduledTask -TaskName 'OpenBotPeersBridge'", script)
        self.assertIn("Start-ScheduledTask -TaskName 'OpenBotPeersBridge'", script)
        self.assertIn("Get-Process -Name 'peers'", script)
        self.assertIn("WAKE_OK service=active restarted=0", script)
        self.assertIn("WAKE_OK service=active restarted=1", script)
        self.assertIn("WAKE_FAIL service=missing", script)
        self.assertIn("WAKE_FAIL service=inactive", script)
        self.assertIn("Start-Sleep -Seconds 2", script)

    def test_command_sets_utf8_console_encoding_guardedly(self):
        script = self._decode(wd.build_windows_task_command("OpenBotPeersBridge"))
        self.assertIn(
            "try { [Console]::OutputEncoding = "
            "[System.Text.Encoding]::UTF8 } catch { }",
            script,
        )
        self.assertIn(
            "try { $OutputEncoding = [System.Text.Encoding]::UTF8 } catch { }",
            script,
        )
        # The guard runs before any WAKE_* output and before task lookups.
        self.assertLess(
            script.index("[System.Text.Encoding]::UTF8"),
            script.index("Get-ScheduledTask"),
        )
        self.assertLess(
            script.index("$ErrorActionPreference = 'Stop'"),
            script.index("try { [Console]::OutputEncoding"),
        )

    def test_command_shell_surface_has_zero_metacharacters(self):
        command = wd.build_windows_task_command("My Task 01.v2")
        encoded = command[len(self.PREFIX):]
        self.assertNotRegex(encoded, r"[;&|<>$`'\"\s]")
        # The task name never appears outside the encoded payload.
        self.assertNotIn("My Task 01.v2", command)

    def test_encoded_payload_is_utf16le_not_utf8(self):
        command = wd.build_windows_task_command("Task-01")
        encoded = command[len(self.PREFIX):]
        self.assertIn(b"\x00", base64.b64decode(encoded)[:40])
        # A UTF-8 decode would contain NUL bytes; UTF-16LE decodes cleanly.
        self.assertEqual(
            base64.b64decode(encoded).decode("utf-16-le")[:1], "$"
        )


# --------------------------------------------------------------------------- #
# 8. macOS launchd command
# --------------------------------------------------------------------------- #
class LaunchdCommandTests(EnvIsolatedTestCase):
    LABEL = "com.example.openbot-peers-bridge"

    def test_explicit_uid_builds_gui_domain_target(self):
        command = wd.build_launchd_command(self.LABEL, "501")
        self.assertIn('TARGET="gui/501/$LABEL"', command)
        self.assertIn("launchctl print \"$TARGET\"", command)
        self.assertIn("launchctl kickstart -k \"$TARGET\"", command)
        self.assertIn("state = running", command)
        self.assertIn("WAKE_OK service=active restarted=0", command)
        self.assertIn("WAKE_OK service=active restarted=1", command)
        self.assertIn("WAKE_FAIL service=inactive", command)

    def test_default_uid_uses_id_u(self):
        command = wd.build_launchd_command(self.LABEL)
        self.assertIn('TARGET="gui/$(id -u)/$LABEL"', command)

    def test_builder_rejects_bad_label_and_uid(self):
        with self.assertRaises(wd.ConfigError):
            wd.build_launchd_command("com.example; reboot", "501")
        with self.assertRaises(wd.ConfigError):
            wd.build_launchd_command(self.LABEL, "501;id")


# --------------------------------------------------------------------------- #
# 9. end-to-end mocked SSH recovery for Windows and macOS targets
# --------------------------------------------------------------------------- #
class CrossOsRecoveryTests(EnvIsolatedTestCase):
    def setUp(self):
        super().setUp()
        self.clock = FakeClock(1_800_000_000.0)

    def _run(self, target, ssh, hub=None):
        cfg = self.make_cfg([target], hub_url="http://hub.invalid")
        watchdog = wd.Watchdog(
            cfg, clock=self.clock, ssh_runner=ssh,
            hub_fetcher=hub or FakeHub([{"id": target.peer_id, "status": "offline"}]),
        )
        return watchdog.tick()

    def _assert_recovers_and_backs_off(self, target, ssh):
        result = self._run(target, ssh)
        self.assertEqual(result.targets[target.name].action, "woken")
        self.assertEqual(len(ssh.calls), 1)
        self.assertEqual(ssh.calls[0]["host"], target.ssh_host)
        self.assertTrue(result.targets[target.name].extra["restarted"])

        stored = self.read_state()["targets"][target.name]
        self.assertEqual(stored["state"], "woken")
        self.assertEqual(
            wd.parse_timestamp(stored["next_retry_at"]),
            self.clock.now + target.post_wake_grace_seconds,
        )

        # Inside post-wake grace: zero probes.
        ssh2 = FakeSSH()
        again = self._run(target, ssh2)
        self.assertEqual(again.targets[target.name].action, "backoff_wait")
        self.assertEqual(ssh2.calls, [])
        return result

    def test_windows_task_recovery_cycle(self):
        target = self.make_target(
            "win", service_manager="windows_task",
            service_name="OpenBotPeersBridge",
        )
        ssh = FakeSSH(default=dict(WAKE_OK_RESTARTED))
        result = self._assert_recovers_and_backs_off(target, ssh)
        command = ssh.calls[0]["command"]
        self.assertTrue(command.startswith("powershell " ))
        self.assertIn(
            "service_manager", result.targets["win"].extra
        )
        self.assertEqual(result.targets["win"].extra["service_manager"], "windows_task")
        self.assertEqual(
            result.targets["win"].extra["windows_task_name"], "OpenBotPeersBridge"
        )

    def test_launchd_recovery_cycle(self):
        target = self.make_target(
            "mac", service_manager="launchd",
            service_name="com.example.openbot-peers-bridge", service_uid="501",
        )
        ssh = FakeSSH(default=dict(WAKE_OK_RESTARTED))
        result = self._assert_recovers_and_backs_off(target, ssh)
        self.assertIn("launchctl kickstart -k", ssh.calls[0]["command"])
        self.assertEqual(result.targets["mac"].extra["service_manager"], "launchd")

    def test_single_user_systemd_recovery_cycle_has_no_sudo(self):
        target = self.make_target(
            "linux", service_manager="systemd", service_name="peers-bridge.service"
        )
        ssh = FakeSSH(default=dict(WAKE_OK_RESTARTED))
        result = self._run(target, ssh)
        self.assertEqual(result.targets["linux"].action, "woken")
        command = ssh.calls[0]["command"]
        self.assertNotIn("sudo", command)
        self.assertIn("systemctl --user", command)
        self.assertEqual(result.targets["linux"].extra["service_manager"], "systemd")
        self.assertNotIn("windows_task_name", result.targets["linux"].extra)

    def test_windows_missing_task_reports_ssh_error_backoff(self):
        target = self.make_target(
            "win", service_manager="windows_task",
            service_name="OpenBotPeersBridge",
        )
        ssh = FakeSSH([{
            "returncode": 1,
            "stdout": "WAKE_FAIL service=missing\n",
            "stderr": "",
            "error": None,
        }])
        result = self._run(target, ssh)
        self.assertEqual(result.targets["win"].action, "ssh_error")
        self.assertEqual(result.targets["win"].extra["backoff_seconds"], 60)
        self.assertEqual(
            ssh.calls[0]["command"],
            wd.build_windows_task_command("OpenBotPeersBridge"),
        )

    def test_none_manager_uses_bare_probe(self):
        target = self.make_target("bare", service_manager="none")
        ssh = FakeSSH(default=dict(WAKE_OK_GENERIC))
        result = self._run(target, ssh)
        self.assertEqual(result.targets["bare"].action, "woken")
        self.assertEqual(ssh.calls[0]["command"], wd.build_probe_command())
        self.assertEqual(result.targets["bare"].extra["service_manager"], "none")


# --------------------------------------------------------------------------- #
# 10. CLI/config plumbing for --service-manager and windows_task_name alias
# --------------------------------------------------------------------------- #
class ServiceManagerCliTests(EnvIsolatedTestCase):
    def _parse(self, argv):
        return wd.build_parser().parse_args(argv)

    def _config(self, argv):
        return wd.build_config(self._parse(
            argv + ["--state-file", self.state_file]
        ))

    def test_service_manager_flag_windows_task(self):
        cfg = self._config([
            "--name", "win", "--ssh-host", "my-windows-pc",
            "--service-manager", "windows_task",
            "--service-name", "OpenBotPeersBridge",
        ])
        target = cfg.targets[0]
        self.assertEqual(target.service_manager, "windows_task")
        self.assertEqual(target.resolved_windows_task_name(), "OpenBotPeersBridge")
        self.assertEqual(target.validate(), [])

    def test_windows_task_name_alias_flag(self):
        cfg = self._config([
            "--name", "win", "--ssh-host", "my-windows-pc",
            "--service-manager", "windows_task",
            "--windows-task-name", "My Task 01",
        ])
        target = cfg.targets[0]
        self.assertEqual(target.windows_task_name, "My Task 01")
        self.assertEqual(target.resolved_windows_task_name(), "My Task 01")
        self.assertEqual(target.validate(), [])

    def test_service_manager_flag_launchd_and_none(self):
        mac = self._config([
            "--name", "mac", "--ssh-host", "my-mac-mini",
            "--service-manager", "launchd",
            "--service-name", "com.example.openbot-peers-bridge",
        ]).targets[0]
        self.assertEqual(mac.effective_service_manager(), "launchd")
        self.assertEqual(mac.validate(), [])

        none = self._config([
            "--name", "bare", "--ssh-host", "my-vm",
            "--service-manager", "none",
        ]).targets[0]
        self.assertEqual(none.effective_service_manager(), "none")
        self.assertEqual(none.validate(), [])

    def test_invalid_service_manager_flag_exits_cleanly(self):
        with contextlib.redirect_stderr(io.StringIO()):
            with self.assertRaises(SystemExit) as ctx:
                self._parse(["--ssh-host", "h", "--service-manager", "runit"])
        self.assertEqual(ctx.exception.code, 2)

    def test_help_lists_service_manager_and_windows_task_name(self):
        buffer = io.StringIO()
        with contextlib.redirect_stdout(buffer), self.assertRaises(SystemExit) as ctx:
            wd.build_parser().parse_args(["--help"])
        self.assertEqual(ctx.exception.code, 0)
        text = buffer.getvalue()
        self.assertIn("--service-manager", text)
        self.assertIn("--windows-task-name", text)
        for manager in wd.SERVICE_MANAGER_CHOICES:
            self.assertIn(manager, text)

    def test_config_file_parses_service_manager_and_alias(self):
        config = {
            "targets": [
                {
                    "name": "win", "ssh_host": "my-windows-pc",
                    "service_manager": "windows_task",
                    "windows_task_name": "OpenBotPeersBridge",
                },
                {
                    "name": "mac", "ssh_host": "my-mac-mini",
                    "service_manager": "launchd",
                    "service_name": "com.example.openbot-peers-bridge",
                },
            ],
        }
        pathlib.Path(self.config_file).write_text(json.dumps(config), encoding="utf-8")
        cfg = self._config(["--config", self.config_file])
        self.assertEqual(cfg.targets[0].service_manager, "windows_task")
        self.assertEqual(cfg.targets[0].windows_task_name, "OpenBotPeersBridge")
        self.assertEqual(cfg.targets[1].service_manager, "launchd")
        for target in cfg.targets:
            self.assertEqual(target.validate(), [], target.name)

    def test_status_summary_exposes_service_manager(self):
        target = self.make_target(
            "win", service_manager="windows_task",
            windows_task_name="OpenBotPeersBridge",
        )
        cfg = self.make_cfg([target])
        summary = target.summary()
        self.assertEqual(summary["service_manager"], "windows_task")
        self.assertEqual(summary["windows_task_name"], "OpenBotPeersBridge")
        buffer = io.StringIO()
        with contextlib.redirect_stdout(buffer):
            self.assertEqual(wd.run_status(cfg, as_json=True), 0)
        payload = json.loads(buffer.getvalue())
        self.assertEqual(payload["targets"][0]["service_manager"], "windows_task")

    def test_starter_config_constant_is_public_safe(self):
        rendered = json.dumps(wd.STARTER_CONFIG)
        self.assertEqual(len(wd.STARTER_CONFIG["targets"]), 4)
        self.assertTrue(all(t["enabled"] is False for t in wd.STARTER_CONFIG["targets"]))
        for private in ("instabox", "fjylcxmj", "openbot01", "peers_bridge", ".internal"):
            self.assertNotIn(private, rendered.lower())


if __name__ == "__main__":
    unittest.main()
