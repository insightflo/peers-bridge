#!/usr/bin/env python3
"""Offline unit tests for scripts/instabox_wake_watchdog.py.

Zero live network and zero live SSH: the hub is a local ``http.server`` and the
SSH runner is injected.  Everything is deterministic via an injectable clock.
"""

import contextlib
import fcntl
import io
import json
import os
import pathlib
import stat
import sys
import tempfile
import threading
import unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from unittest import mock

ROOT = pathlib.Path(__file__).resolve().parents[1]
SCRIPTS_DIR = ROOT / "scripts"
if str(SCRIPTS_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPTS_DIR))

import instabox_wake_watchdog as wd  # noqa: E402

PEER_ID = "fjylcxmj"
PEER_ALIAS = "OpenBot-Instabox"
WAKE_OK_RESTARTED = {
    "returncode": 0,
    "stdout": "WAKE_OK service=active restarted=1\n",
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


def epoch(*args, **kwargs):
    import datetime

    return datetime.datetime(*args, tzinfo=datetime.timezone.utc, **kwargs).timestamp()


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
        self.default = default or dict(WAKE_OK_RESTARTED)

    def __call__(self, host, remote_command, timeout):
        self.calls.append({"host": host, "command": remote_command, "timeout": timeout})
        if self.responses:
            return self.responses.pop(0)
        return dict(self.default)


class MockHub:
    """Tiny local HTTP hub; records every request for header assertions."""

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
        self._server.daemon_threads = True
        self._thread = threading.Thread(target=self._server.serve_forever, daemon=True)

    @property
    def url(self):
        host, port = self._server.server_address[:2]
        return "http://%s:%d" % (host, port)

    def __enter__(self):
        self._thread.start()
        return self

    def __exit__(self, *exc_info):
        self._server.shutdown()
        self._server.server_close()
        self._thread.join(timeout=5)
        return False

    def paths(self):
        return [request["path"] for request in self.requests]


LEAKY_ENV_PREFIXES = ("CLAUDE_PEERS_", "PEERS_INSTABOX_")


class WatchdogTestCase(unittest.TestCase):
    def setUp(self):
        self._tmpdir = tempfile.TemporaryDirectory()
        self.tmp = pathlib.Path(self._tmpdir.name)
        self.state_path = self.tmp / "state" / "watchdog.json"
        self.addCleanup(self._tmpdir.cleanup)

        # Isolate os.environ: a leaked CLAUDE_PEERS_* / PEERS_INSTABOX_* var from an
        # earlier test (e.g. tests/test_herdr_bridge.py) or from the developer's
        # shell would otherwise outrank --env-file (CLI > env > --env-file).
        cleaned_env = {
            key: value
            for key, value in os.environ.items()
            if not key.startswith(LEAKY_ENV_PREFIXES)
        }
        patcher = mock.patch.dict(os.environ, cleaned_env, clear=True)
        patcher.start()
        self.addCleanup(patcher.stop)

    def make_config(self, **overrides):
        defaults = dict(
            hub_url="",
            token="",
            peer_id=PEER_ID,
            peer_alias=PEER_ALIAS,
            ssh_host="instabox-openbot01",
            ssh_timeout=12,
            service_user="openbot",
            service_uid="990",
            service_name="peers-openbot-bridge.service",
            state_file=str(self.state_path),
            wake_buffer=20,
            post_wake_grace=45,
            skip_hub_check=True,
            dry_run=False,
            json_output=False,
            strict_exit=False,
        )
        defaults.update(overrides)
        return wd.Config(**defaults)

    def seed_state(self, **fields):
        self.state_path.parent.mkdir(parents=True, exist_ok=True)
        self.state_path.write_text(json.dumps(fields), encoding="utf-8")
        return self.state_path

    def read_state(self):
        return json.loads(self.state_path.read_text(encoding="utf-8"))

    def offline_peers(self):
        return [{"id": PEER_ID, "status": "offline"}]

    def make_watchdog(self, cfg=None, clock=None, ssh=None, peers=None):
        cfg = cfg or self.make_config()
        clock = clock or FakeClock(epoch(2026, 12, 11, 10, 50, 0))
        ssh = ssh or FakeSSH()
        if peers is None:
            peers = self.offline_peers()
        return wd.Watchdog(cfg, clock=clock, ssh_runner=ssh, hub_fetcher=lambda: peers)


# --------------------------------------------------------------------------- #
# 1. parse_cooldown_until
# --------------------------------------------------------------------------- #
class ParseCooldownTests(unittest.TestCase):
    def test_exact_instabox_message(self):
        parsed = wd.parse_cooldown_until(
            "Error: sandbox is asleep. can wake again at 2026-12-11T10:59:22Z"
        )
        self.assertIsNotNone(parsed)
        self.assertEqual(parsed, wd.parse_iso8601("2026-12-11T10:59:22Z"))
        self.assertEqual(parsed.tzinfo, wd.datetime.timezone.utc)

    def test_fractional_seconds(self):
        parsed = wd.parse_cooldown_until("can wake again at 2026-12-11T10:59:22.512Z")
        self.assertIsNotNone(parsed)
        self.assertEqual(parsed.microsecond, 512000)
        self.assertEqual(parsed.second, 22)

    def test_positive_offset(self):
        parsed = wd.parse_cooldown_until("can wake again at 2026-12-11T19:59:22+09:00")
        self.assertEqual(parsed, wd.parse_iso8601("2026-12-11T10:59:22Z"))

    def test_compact_offset(self):
        parsed = wd.parse_cooldown_until("can wake again at 2026-12-11T19:59:22+0900")
        self.assertEqual(parsed, wd.parse_iso8601("2026-12-11T10:59:22Z"))

    def test_case_insensitive(self):
        parsed = wd.parse_cooldown_until("Sandbox asleep. CAN Wake Again At 2026-12-11T10:59:22Z")
        self.assertIsNotNone(parsed)

    def test_non_cooldown_error_returns_none(self):
        for text in (
            "Permission denied (publickey).",
            "ssh: connect to host instabox-openbot01 port 22: Connection refused",
            "",
            None,
        ):
            self.assertIsNone(wd.parse_cooldown_until(text))

    def test_authorization_normalization(self):
        self.assertEqual(wd.normalize_authorization("abc123"), "Bearer abc123")
        self.assertEqual(wd.normalize_authorization("Bearer abc123"), "Bearer abc123")
        self.assertEqual(wd.normalize_authorization("basic dXNlcjpwYXNz"), "basic dXNlcjpwYXNz")
        self.assertEqual(wd.normalize_authorization(""), "")


# --------------------------------------------------------------------------- #
# 2. hub-first online check
# --------------------------------------------------------------------------- #
class HubOnlineTests(WatchdogTestCase):
    def test_online_peer_skips_ssh_and_clears_stale_state(self):
        now = epoch(2026, 12, 11, 10, 50, 0)
        self.seed_state(
            state="error",
            cooldown_until=iso(now + 600),
            next_retry_at=iso(now + 300),
            consecutive_errors=4,
            last_error="stale",
        )
        peers = [{"id": PEER_ID, "status": "online", "backend_status": "healthy"}]
        ssh = FakeSSH()
        dog = self.make_watchdog(
            cfg=self.make_config(skip_hub_check=False),
            clock=FakeClock(now),
            ssh=ssh,
            peers=peers,
        )
        result = dog.tick()

        self.assertEqual(result.action, "already_online")
        self.assertEqual(ssh.calls, [])
        saved = self.read_state()
        self.assertEqual(saved["state"], "online")
        self.assertEqual(saved["consecutive_errors"], 0)
        self.assertNotIn("cooldown_until", saved)
        self.assertNotIn("next_retry_at", saved)
        self.assertIsNotNone(wd.parse_timestamp(saved["last_online_at"]))
        self.assertEqual(os.stat(self.state_path).st_mode & 0o777, 0o600)

    def test_backend_degraded_does_not_count_as_online(self):
        now = epoch(2026, 12, 11, 10, 50, 0)
        peers = [{"id": PEER_ID, "status": "online", "backend_status": "degraded"}]
        ssh = FakeSSH([dict(WAKE_OK_ALREADY)])
        dog = self.make_watchdog(
            cfg=self.make_config(skip_hub_check=False),
            clock=FakeClock(now),
            ssh=ssh,
            peers=peers,
        )
        result = dog.tick()
        self.assertEqual(result.action, "woken")
        self.assertEqual(len(ssh.calls), 1)
        self.assertFalse(result.extra["restarted"])

    def test_alias_match_with_wrapped_payload(self):
        now = epoch(2026, 12, 11, 10, 50, 0)
        peers = {"peers": [{"id": "someone-else", "display_name": PEER_ALIAS, "status": "online"}]}
        ssh = FakeSSH()
        dog = self.make_watchdog(
            cfg=self.make_config(skip_hub_check=False),
            clock=FakeClock(now),
            ssh=ssh,
            peers=peers["peers"],
        )
        self.assertEqual(dog.tick().action, "already_online")
        self.assertEqual(ssh.calls, [])

    def test_real_hub_online_via_list_peers(self):
        with MockHub({"/list-peers": (200, [{"id": PEER_ID, "status": "online"}], "application/json")}) as hub:
            ssh = FakeSSH()
            cfg = self.make_config(hub_url=hub.url, token="secret-token", skip_hub_check=False)
            dog = wd.Watchdog(
                cfg,
                clock=FakeClock(epoch(2026, 12, 11, 10, 50, 0)),
                ssh_runner=ssh,
            )
            result = dog.tick()

            self.assertEqual(result.action, "already_online")
            self.assertEqual(ssh.calls, [])
            self.assertEqual(hub.paths(), ["/list-peers"])
            request = hub.requests[0]
            self.assertEqual(request["method"], "POST")
            self.assertEqual(request["headers"]["authorization"], "Bearer secret-token")
            self.assertEqual(request["headers"]["user-agent"], wd.USER_AGENT)
            self.assertEqual(request["headers"]["content-type"], "application/json")
            self.assertEqual(request["headers"]["accept"], "application/json")
            self.assertEqual(json.loads(request["body"] or b"{}"), {})

    def test_preserves_existing_auth_scheme(self):
        with MockHub({"/list-peers": (200, [], "application/json")}) as hub:
            cfg = self.make_config(
                hub_url=hub.url, token="Basic dXNlcjpwYXNz", skip_hub_check=False, dry_run=True
            )
            wd.Watchdog(cfg, clock=FakeClock(epoch(2026, 12, 11, 10, 50, 0)), ssh_runner=FakeSSH()).tick()
            self.assertEqual(hub.requests[0]["headers"]["authorization"], "Basic dXNlcjpwYXNz")

    def test_fallback_to_snapshot_only_on_404_or_405(self):
        routes = {
            "/list-peers": (404, {"error": "no route"}, "application/json"),
            "/api/snapshot": (200, {"peers": [{"id": PEER_ID, "status": "online"}]}, "application/json"),
        }
        with MockHub(routes) as hub:
            ssh = FakeSSH()
            cfg = self.make_config(hub_url=hub.url, token="tok", skip_hub_check=False)
            result = wd.Watchdog(
                cfg, clock=FakeClock(epoch(2026, 12, 11, 10, 50, 0)), ssh_runner=ssh
            ).tick()

            self.assertEqual(result.action, "already_online")
            self.assertEqual(ssh.calls, [])
            self.assertEqual(hub.paths(), ["/list-peers", "/api/snapshot"])
            fallback = hub.requests[1]
            self.assertEqual(fallback["method"], "GET")
            self.assertEqual(fallback["headers"]["authorization"], "Bearer tok")
            self.assertEqual(fallback["headers"]["user-agent"], wd.USER_AGENT)

    def test_no_snapshot_fallback_on_500(self):
        with MockHub({"/list-peers": (500, {"error": "boom"}, "application/json")}) as hub:
            self.seed_state(state="cooldown", cooldown_until=iso(epoch(2026, 12, 11, 11, 0, 0)))
            ssh = FakeSSH()
            cfg = self.make_config(hub_url=hub.url, skip_hub_check=False)
            result = wd.Watchdog(
                cfg, clock=FakeClock(epoch(2026, 12, 11, 10, 50, 0)), ssh_runner=ssh
            ).tick()

            self.assertEqual(result.action, "cooldown_wait")
            self.assertEqual(ssh.calls, [])
            self.assertEqual(hub.paths(), ["/list-peers"])
            self.assertIn("500", result.extra["hub_error"])

    def test_html_response_is_transient_hub_error(self):
        with MockHub({"/list-peers": (200, b"<html>cloudflare</html>", "text/html")}) as hub:
            now = epoch(2026, 12, 11, 10, 50, 0)
            self.seed_state(state="cooldown", cooldown_until=iso(now + 120))
            ssh = FakeSSH()
            cfg = self.make_config(hub_url=hub.url, skip_hub_check=False)
            result = wd.Watchdog(cfg, clock=FakeClock(now), ssh_runner=ssh).tick()

            self.assertEqual(result.action, "cooldown_wait")
            self.assertEqual(ssh.calls, [])
            self.assertTrue(result.extra["hub_error"])
            self.assertIn("non-JSON", result.extra["hub_error"])

    def test_hub_name_lookup_uses_http_404_fallback(self):
        routes = {
            "/list-peers": (405, {"error": "method not allowed"}, "application/json"),
            "/api/snapshot": (200, [{"id": PEER_ID, "status": "online"}], "application/json"),
        }
        with MockHub(routes) as hub:
            cfg = self.make_config(hub_url=hub.url, skip_hub_check=False)
            result = wd.Watchdog(
                cfg, clock=FakeClock(epoch(2026, 12, 11, 10, 50, 0)), ssh_runner=FakeSSH()
            ).tick()
            self.assertEqual(result.action, "already_online")


# --------------------------------------------------------------------------- #
# 3. cooldown enforcement
# --------------------------------------------------------------------------- #
class CooldownEnforcementTests(WatchdogTestCase):
    COOLDOWN_TEXT = (
        "Instabox sandbox is asleep. can wake again at 2026-12-11T10:59:22Z\n"
    )

    def test_cooldown_detected_then_wait_then_woken(self):
        now = epoch(2026, 12, 11, 10, 50, 0)
        clock = FakeClock(now)
        ssh = FakeSSH(
            [
                {"returncode": 1, "stdout": "", "stderr": self.COOLDOWN_TEXT, "error": None},
                dict(WAKE_OK_RESTARTED),
            ]
        )
        dog = self.make_watchdog(clock=clock, ssh=ssh)

        first = dog.tick()
        self.assertEqual(first.action, "cooldown_detected")
        self.assertEqual(len(ssh.calls), 1)
        wake_at = wd.parse_iso8601("2026-12-11T10:59:22Z").timestamp()
        saved = self.read_state()
        self.assertEqual(saved["state"], "cooldown")
        self.assertEqual(wd.parse_timestamp(saved["cooldown_until"]), wake_at + 20)
        self.assertIn("can wake again at", saved["last_error"])
        self.assertEqual(saved["consecutive_errors"], 0)

        # A tick before the buffered cooldown expiry must not touch SSH.
        clock.advance(300)
        second = dog.tick()
        self.assertEqual(second.action, "cooldown_wait")
        self.assertEqual(len(ssh.calls), 1)
        self.assertGreater(second.extra["remaining_seconds"], 0)

        # Still cooling down right at the reported wake time (buffer not elapsed).
        clock.now = wake_at + 5
        self.assertEqual(dog.tick().action, "cooldown_wait")
        self.assertEqual(len(ssh.calls), 1)

        # After cooldown + buffer, the wake is attempted and succeeds.
        clock.now = wake_at + 21
        third = dog.tick()
        self.assertEqual(third.action, "woken")
        self.assertTrue(third.extra["restarted"])
        self.assertEqual(len(ssh.calls), 2)
        saved = self.read_state()
        self.assertEqual(saved["state"], "woken")
        self.assertNotIn("cooldown_until", saved)

    def test_cooldown_blocks_ssh_even_without_hub(self):
        now = epoch(2026, 12, 11, 10, 50, 0)
        self.seed_state(state="cooldown", cooldown_until=iso(now + 60))
        ssh = FakeSSH()
        dog = self.make_watchdog(clock=FakeClock(now), ssh=ssh)
        result = dog.tick()
        self.assertEqual(result.action, "cooldown_wait")
        self.assertEqual(result.extra["remaining_seconds"], 60)
        self.assertEqual(ssh.calls, [])

    def test_expired_cooldown_permits_ssh(self):
        now = epoch(2026, 12, 11, 10, 50, 0)
        self.seed_state(state="cooldown", cooldown_until=iso(now - 1))
        ssh = FakeSSH([dict(WAKE_OK_ALREADY)])
        result = self.make_watchdog(clock=FakeClock(now), ssh=ssh).tick()
        self.assertEqual(result.action, "woken")
        self.assertEqual(len(ssh.calls), 1)


# --------------------------------------------------------------------------- #
# 4. wake + service recovery + post-wake grace
# --------------------------------------------------------------------------- #
class WakeRecoveryTests(WatchdogTestCase):
    def test_wake_restarts_service_then_grace_blocks_double_restart(self):
        now = epoch(2026, 12, 11, 10, 50, 0)
        clock = FakeClock(now)
        ssh = FakeSSH([dict(WAKE_OK_RESTARTED), dict(WAKE_OK_RESTARTED)])
        dog = self.make_watchdog(clock=clock, ssh=ssh)

        first = dog.tick()
        self.assertEqual(first.action, "woken")
        self.assertTrue(first.extra["restarted"])
        self.assertEqual(len(ssh.calls), 1)
        call = ssh.calls[0]
        self.assertEqual(call["host"], "instabox-openbot01")
        self.assertEqual(call["timeout"], 12)
        self.assertIn("systemctl --user", call["command"])
        self.assertIn("peers-openbot-bridge.service", call["command"])
        self.assertIn("TARGET_UID=990", call["command"])
        self.assertIn('XDG_RUNTIME_DIR="/run/user/$TARGET_UID"', call["command"])
        self.assertIn('sudo -n -u "$TARGET_USER"', call["command"])

        saved = self.read_state()
        self.assertEqual(wd.parse_timestamp(saved["next_retry_at"]), now + 45)
        self.assertEqual(wd.parse_timestamp(saved["last_wake_at"]), now)

        # Immediately after a successful wake: grace window, zero SSH.
        clock.advance(10)
        second = dog.tick()
        self.assertEqual(second.action, "backoff_wait")
        self.assertEqual(second.extra["remaining_seconds"], 35)
        self.assertEqual(len(ssh.calls), 1)

        # After the grace window, probing resumes.
        clock.advance(40)
        third = dog.tick()
        self.assertEqual(third.action, "woken")
        self.assertEqual(len(ssh.calls), 2)

    def test_already_active_service_reports_not_restarted(self):
        ssh = FakeSSH([dict(WAKE_OK_ALREADY)])
        result = self.make_watchdog(ssh=ssh).tick()
        self.assertEqual(result.action, "woken")
        self.assertFalse(result.extra["restarted"])
        self.assertEqual(len(ssh.calls), 1)


# --------------------------------------------------------------------------- #
# 5. exponential backoff
# --------------------------------------------------------------------------- #
class BackoffTests(WatchdogTestCase):
    def test_transient_errors_back_off_60_120_240_capped_600(self):
        now = epoch(2026, 12, 11, 10, 50, 0)
        clock = FakeClock(now)
        ssh = FakeSSH(
            default={"returncode": 255, "stdout": "", "stderr": "ssh: connect refused", "error": None}
        )
        dog = self.make_watchdog(clock=clock, ssh=ssh)

        expected = [60, 120, 240, 480, 600, 600]
        for index, backoff in enumerate(expected, start=1):
            result = dog.tick()
            self.assertEqual(result.action, "ssh_error")
            self.assertEqual(result.extra["consecutive_errors"], index)
            self.assertEqual(result.extra["backoff_seconds"], backoff)
            self.assertEqual(result.exit_code, 0)  # launchd must not throttle
            saved = self.read_state()
            self.assertEqual(saved["state"], "error")
            self.assertEqual(wd.parse_timestamp(saved["next_retry_at"]), clock.now + backoff)
            self.assertEqual(len(ssh.calls), index)
            clock.advance(backoff + 1)

    def test_backoff_window_blocks_ssh(self):
        now = epoch(2026, 12, 11, 10, 50, 0)
        self.seed_state(state="error", consecutive_errors=2, next_retry_at=iso(now + 120))
        ssh = FakeSSH()
        result = self.make_watchdog(clock=FakeClock(now), ssh=ssh).tick()
        self.assertEqual(result.action, "backoff_wait")
        self.assertEqual(result.extra["remaining_seconds"], 120)
        self.assertEqual(ssh.calls, [])

    def test_strict_exit_returns_one_on_ssh_error(self):
        ssh = FakeSSH([{"returncode": 255, "stdout": "", "stderr": "nope", "error": None}])
        dog = self.make_watchdog(cfg=self.make_config(strict_exit=True), ssh=ssh)
        self.assertEqual(dog.tick().exit_code, 1)

    def test_timeout_error_is_clean_ssh_error(self):
        ssh = FakeSSH([{"returncode": None, "stdout": "", "stderr": "", "error": "ssh timed out"}])
        result = self.make_watchdog(ssh=ssh).tick()
        self.assertEqual(result.action, "ssh_error")
        self.assertIn("timed out", result.detail)

    def test_ssh_runner_receives_host_as_argv_element(self):
        calls = {}

        class FakeCompleted:
            returncode = 0
            stdout = "WAKE_OK service=active restarted=1\n"
            stderr = ""

        def fake_run(argv, **kwargs):
            calls["argv"] = argv
            calls["kwargs"] = kwargs
            return FakeCompleted()

        original = wd.subprocess.run
        wd.subprocess.run = fake_run
        try:
            outcome = wd.default_ssh_runner("host-with;bad chars", "echo hi", 12)
        finally:
            wd.subprocess.run = original

        self.assertEqual(outcome["returncode"], 0)
        argv = calls["argv"]
        self.assertEqual(argv[0], "ssh")
        self.assertEqual(argv[-2], "host-with;bad chars")
        self.assertEqual(argv[-1], "echo hi")
        self.assertIn("BatchMode=yes", argv)
        self.assertIn("ConnectTimeout=12", argv)
        self.assertIn("ServerAliveInterval=10", argv)
        self.assertEqual(calls["kwargs"]["timeout"], 32)
        self.assertTrue(calls["kwargs"]["capture_output"])


# --------------------------------------------------------------------------- #
# 6. CLI, env-file, state file, validation
# --------------------------------------------------------------------------- #
class CliStateTests(WatchdogTestCase):
    def run_main(self, argv):
        out, err = io.StringIO(), io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(err):
            code = wd.main(argv)
        return code, out.getvalue(), err.getvalue()

    def test_dry_run_makes_no_ssh_calls_and_no_state_writes(self):
        ssh = FakeSSH()
        dog = self.make_watchdog(cfg=self.make_config(dry_run=True), ssh=ssh)
        result = dog.tick()
        self.assertEqual(result.action, "dry_run")
        self.assertEqual(ssh.calls, [])
        self.assertFalse(self.state_path.exists())
        self.assertIn("remote_command", result.extra)

    def test_dry_run_cli_leaves_existing_state_untouched(self):
        self.seed_state(state="cooldown", cooldown_until=iso(0), consecutive_errors=1)
        before = self.state_path.read_bytes()
        code, out, _ = self.run_main(
            ["--state-file", str(self.state_path), "--skip-hub-check", "--dry-run", "--json"]
        )
        self.assertEqual(code, 0)
        self.assertEqual(json.loads(out.strip())["action"], "dry_run")
        self.assertEqual(self.state_path.read_bytes(), before)

    def test_env_file_loads_hub_and_token_without_leaking(self):
        token = "super-secret-token-value"
        with MockHub({"/list-peers": (200, [{"id": PEER_ID, "status": "offline"}], "application/json")}) as hub:
            env_file = self.tmp / "peers.env"
            env_file.write_text(
                "# peers-bridge environment\n"
                "export CLAUDE_PEERS_BROKER_URL=%s\n" % hub.url
                + 'CLAUDE_PEERS_BROKER_AUTH="Bearer %s"\n' % token
                + "PEERS_INSTABOX_PEER_ID=%s\n" % PEER_ID,
                encoding="utf-8",
            )
            code, out, err = self.run_main(
                [
                    "--env-file",
                    str(env_file),
                    "--state-file",
                    str(self.state_path),
                    "--dry-run",
                    "--json",
                ]
            )

            self.assertEqual(code, 0)
            combined = out + err
            self.assertNotIn(token, combined)
            self.assertNotIn("Bearer", combined)
            self.assertEqual(json.loads(out.strip())["action"], "dry_run")
            self.assertEqual(hub.requests[0]["headers"]["authorization"], "Bearer " + token)
            self.assertEqual(hub.requests[0]["headers"]["user-agent"], wd.USER_AGENT)
            # Dry-run must not create state, and no token may ever land on disk.
            self.assertFalse(self.state_path.exists())

    def test_env_file_immune_to_leaked_env_but_env_still_wins_when_set(self):
        """Regression: leaked process env must never shadow --env-file.

        (a) under the clean isolated setUp, --env-file alone reaches hub.url;
        (b) when a test deliberately sets os.environ, env still outranks --env-file.
        """
        for key in os.environ:
            self.assertFalse(key.startswith(LEAKY_ENV_PREFIXES), "leaked env var: %s" % key)

        token = "env-file-token"
        with MockHub(
            {"/list-peers": (200, [{"id": PEER_ID, "status": "offline"}], "application/json")}
        ) as hub:
            env_file = self.tmp / "clean.env"
            env_file.write_text(
                "CLAUDE_PEERS_BROKER_URL=%s\n" % hub.url
                + "CLAUDE_PEERS_BROKER_AUTH=%s\n" % token,
                encoding="utf-8",
            )
            code, out, err = self.run_main(
                [
                    "--env-file",
                    str(env_file),
                    "--state-file",
                    str(self.state_path),
                    "--dry-run",
                    "--json",
                ]
            )
            self.assertEqual(code, 0, err)
            self.assertEqual(json.loads(out.strip())["action"], "dry_run")
            self.assertTrue(hub.requests, "--env-file did not reach hub.url")
            self.assertEqual(hub.requests[0]["headers"]["authorization"], "Bearer " + token)

        # (b) os.environ takes precedence over --env-file when explicitly patched.
        env_token = "from-process-env"
        with MockHub(
            {"/list-peers": (200, [{"id": PEER_ID, "status": "offline"}], "application/json")}
        ) as env_hub, MockHub(
            {"/list-peers": (200, [{"id": PEER_ID, "status": "offline"}], "application/json")}
        ) as file_hub:
            env_file = self.tmp / "shadowed.env"
            env_file.write_text("CLAUDE_PEERS_BROKER_URL=%s\n" % file_hub.url, encoding="utf-8")
            with mock.patch.dict(
                os.environ,
                {
                    "CLAUDE_PEERS_BROKER_URL": env_hub.url,
                    "CLAUDE_PEERS_BROKER_AUTH": env_token,
                },
            ):
                code, out, err = self.run_main(
                    [
                        "--env-file",
                        str(env_file),
                        "--state-file",
                        str(self.state_path),
                        "--dry-run",
                        "--json",
                    ]
                )
            self.assertEqual(code, 0, err)
            self.assertEqual(json.loads(out.strip())["action"], "dry_run")
            self.assertTrue(env_hub.requests, "os.environ did not take precedence")
            self.assertEqual(
                env_hub.requests[0]["headers"]["authorization"], "Bearer " + env_token
            )
            self.assertEqual(file_hub.requests, [])

    def test_env_file_raw_token_is_normalized(self):
        env_file = self.tmp / "raw.env"
        env_file.write_text("CLAUDE_PEERS_TOKEN=raw-token\n", encoding="utf-8")
        cfg = wd.build_config(
            wd.build_parser().parse_args(["--env-file", str(env_file), "--hub-url", "http://x"])
        )
        self.assertEqual(cfg.authorization, "Bearer raw-token")

    def test_cli_overrides_env_file(self):
        env_file = self.tmp / "override.env"
        env_file.write_text(
            "PEERS_INSTABOX_SERVICE_NAME=from-file.service\nPEERS_INSTABOX_WAKE_BUFFER_SECONDS=99\n",
            encoding="utf-8",
        )
        cfg = wd.build_config(
            wd.build_parser().parse_args(
                ["--env-file", str(env_file), "--service-name", "from-cli.service"]
            )
        )
        self.assertEqual(cfg.service_name, "from-cli.service")
        self.assertEqual(cfg.wake_buffer, 99)

    def test_state_file_is_created_with_0600(self):
        ssh = FakeSSH([dict(WAKE_OK_RESTARTED)])
        self.make_watchdog(ssh=ssh).tick()
        self.assertTrue(self.state_path.exists())
        mode = stat.S_IMODE(os.stat(self.state_path).st_mode)
        self.assertEqual(mode, 0o600)

    def test_state_never_contains_token(self):
        token = "do-not-persist-me"
        ssh = FakeSSH([dict(WAKE_OK_RESTARTED)])
        dog = self.make_watchdog(cfg=self.make_config(token=token), ssh=ssh)
        result = dog.tick()
        self.assertNotIn(token, json.dumps(result.to_dict()))
        self.assertNotIn(token, self.state_path.read_text(encoding="utf-8"))

    def test_invalid_service_characters_rejected_before_ssh(self):
        for field, value in (
            ("service_name", "peers.service; rm -rf /"),
            ("service_user", "openbot && curl evil"),
            ("service_uid", "990;id"),
            ("service_name", "bad service"),
        ):
            with self.subTest(field=field, value=value):
                ssh = FakeSSH()
                cfg = self.make_config(**{field: value})
                result = wd.Watchdog(
                    cfg,
                    clock=FakeClock(epoch(2026, 12, 11, 10, 50, 0)),
                    ssh_runner=ssh,
                    hub_fetcher=self.offline_peers,
                ).tick()
                self.assertEqual(result.action, "invalid_config")
                self.assertEqual(ssh.calls, [])
                self.assertEqual(result.exit_code, 2)
                self.assertFalse(self.state_path.exists() and result.action == "woken")

    def test_ssh_host_with_leading_dash_is_refused(self):
        outcome = wd.default_ssh_runner("-oProxyCommand=evil", "echo hi", 5)
        self.assertIsNone(outcome["returncode"])
        self.assertIn("invalid ssh host", outcome["error"])

    def test_status_mode_prints_state(self):
        self.seed_state(state="woken", consecutive_errors=0)
        code, out, _ = self.run_main(["--state-file", str(self.state_path), "--status", "--json"])
        self.assertEqual(code, 0)
        payload = json.loads(out.strip())
        self.assertEqual(payload["state"]["state"], "woken")
        self.assertNotIn("token", json.dumps(payload))
        self.assertEqual(payload["peer_id"], PEER_ID)

    def test_help_exits_zero(self):
        with contextlib.redirect_stdout(io.StringIO()) as out:
            with self.assertRaises(SystemExit) as ctx:
                wd.build_parser().parse_args(["--help"])
        self.assertEqual(ctx.exception.code, 0)
        self.assertIn("--skip-hub-check", out.getvalue())


# --------------------------------------------------------------------------- #
# 7. lock contention
# --------------------------------------------------------------------------- #
class LockTests(WatchdogTestCase):
    def test_lock_contention_returns_locked_skip(self):
        self.state_path.parent.mkdir(parents=True, exist_ok=True)
        lock_path = self.state_path.with_name(self.state_path.name + ".lock")
        holder = os.open(str(lock_path), os.O_CREAT | os.O_RDWR, 0o600)
        fcntl.flock(holder, fcntl.LOCK_EX | fcntl.LOCK_NB)
        try:
            cfg = self.make_config(dry_run=False)
            result = wd.run_once(cfg)
        finally:
            fcntl.flock(holder, fcntl.LOCK_UN)
            os.close(holder)

        self.assertEqual(result.action, "locked_skip")
        self.assertEqual(result.exit_code, 0)
        self.assertFalse(self.state_path.exists())

    def test_lock_released_after_tick(self):
        ssh = FakeSSH([dict(WAKE_OK_RESTARTED)])
        dog = self.make_watchdog(ssh=ssh)
        fd = wd.acquire_state_lock(dog.state_path)
        self.assertIsNotNone(fd)
        wd.release_state_lock(fd)
        # Lock is reusable right away.
        again = wd.acquire_state_lock(dog.state_path)
        self.assertIsNotNone(again)
        wd.release_state_lock(again)
        self.assertEqual(dog.tick().action, "woken")

    def test_cli_locked_skip_emits_json(self):
        self.state_path.parent.mkdir(parents=True, exist_ok=True)
        lock_path = self.state_path.with_name(self.state_path.name + ".lock")
        holder = os.open(str(lock_path), os.O_CREAT | os.O_RDWR, 0o600)
        fcntl.flock(holder, fcntl.LOCK_EX | fcntl.LOCK_NB)
        try:
            out = io.StringIO()
            with contextlib.redirect_stdout(out):
                code = wd.main(
                    [
                        "--state-file",
                        str(self.state_path),
                        "--skip-hub-check",
                        "--json",
                    ]
                )
        finally:
            fcntl.flock(holder, fcntl.LOCK_UN)
            os.close(holder)
        self.assertEqual(code, 0)
        self.assertEqual(json.loads(out.getvalue().strip())["action"], "locked_skip")


if __name__ == "__main__":
    unittest.main(verbosity=2)
