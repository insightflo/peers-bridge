from __future__ import annotations

import hashlib
import http.client
import json
import os
import queue
import secrets
import signal
import socket
import subprocess
import tempfile
import threading
import time
import unittest
import urllib.error
import urllib.parse
import urllib.request
from contextlib import contextmanager
from pathlib import Path
from typing import Any, Iterator

REPO_ROOT = Path(__file__).resolve().parents[1]
BROKER_PATH = REPO_ROOT / "broker.remote-hub.ts"
HUB_VERSION = (REPO_ROOT / "VERSION").read_text(encoding="utf-8").strip()


def _free_port() -> int:
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        return int(sock.getsockname()[1])


def _clean_env(
    port: int,
    db_path: Path,
    host: str,
    token: str | None,
    extra_env: dict[str, str] | None = None,
) -> dict[str, str]:
    env = os.environ.copy()
    for key in (
        "CLAUDE_PEERS_HUB_TOKEN",
        "CLAUDE_PEERS_HOST",
        "CLAUDE_PEERS_PORT",
        "CLAUDE_PEERS_DB",
        "CLAUDE_PEERS_ALLOW_INSECURE_PUBLIC",
        "PEERS_MCP_ALLOWED_HOSTS",
        "MCP_ALLOWED_HOSTS",
        "PEERS_TELEPHONY_WEBHOOK_SECRET",
        "PEERS_TELEPHONY_MAX_PER_HOUR",
        "PEERS_TELEPHONY_PEER_ID",
    ):
        env.pop(key, None)
    env["CLAUDE_PEERS_PORT"] = str(port)
    env["CLAUDE_PEERS_HOST"] = host
    env["CLAUDE_PEERS_DB"] = str(db_path)
    if token is not None:
        env["CLAUDE_PEERS_HUB_TOKEN"] = token
    if extra_env:
        env.update(extra_env)
    return env


def _http_json_full(
    url: str,
    *,
    method: str = "GET",
    payload: dict | None = None,
    token: str | None = None,
    headers: dict[str, str] | None = None,
    raw_body: bytes | str | None = None,
) -> tuple[int, dict, dict[str, str]]:
    req_headers: dict[str, str] = dict(headers or {})
    data: bytes | None = None
    if token and not any(key.lower() == "authorization" for key in req_headers):
        req_headers["Authorization"] = f"Bearer {token}"
    if raw_body is not None:
        data = raw_body.encode("utf-8") if isinstance(raw_body, str) else raw_body
        if not any(key.lower() == "content-type" for key in req_headers):
            req_headers["Content-Type"] = "application/json"
    elif payload is not None:
        data = json.dumps(payload).encode("utf-8")
        if not any(key.lower() == "content-type" for key in req_headers):
            req_headers["Content-Type"] = "application/json"
    req = urllib.request.Request(url, data=data, headers=req_headers, method=method)
    try:
        with urllib.request.urlopen(req, timeout=5.0) as resp:
            body = resp.read().decode("utf-8")
            parsed = json.loads(body) if body else {}
            return resp.status, parsed, {key.lower(): value for key, value in resp.headers.items()}
    except urllib.error.HTTPError as exc:
        body = exc.read().decode("utf-8", errors="replace")
        try:
            parsed = json.loads(body) if body else {}
        except json.JSONDecodeError:
            parsed = {"raw": body}
        return exc.code, parsed, {key.lower(): value for key, value in exc.headers.items()}


def _http_json(
    url: str,
    *,
    method: str = "GET",
    payload: dict | None = None,
    token: str | None = None,
    headers: dict[str, str] | None = None,
    raw_body: bytes | str | None = None,
) -> tuple[int, dict]:
    status, parsed, _headers = _http_json_full(
        url,
        method=method,
        payload=payload,
        token=token,
        headers=headers,
        raw_body=raw_body,
    )
    return status, parsed


def _start_broker(
    port: int,
    db_path: Path,
    host: str,
    token: str | None,
    extra_env: dict[str, str] | None = None,
) -> subprocess.Popen[str]:
    env = _clean_env(port, db_path, host, token, extra_env)
    proc = subprocess.Popen(
        ["bun", str(BROKER_PATH)],
        env=env,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
    )
    base = f"http://127.0.0.1:{port}"
    deadline = time.time() + 10.0
    while time.time() < deadline:
        if proc.poll() is not None:
            _, stderr = proc.communicate(timeout=2.0)
            raise RuntimeError(f"Broker exited early ({proc.returncode}): {stderr}")
        try:
            status, _ = _http_json(f"{base}/health", token=token)
            if status == 200:
                return proc
        except Exception:
            time.sleep(0.05)
    proc.terminate()
    raise RuntimeError("Broker failed to start in time")


def _stop_broker_fast(proc: subprocess.Popen[str]) -> float:
    start = time.monotonic()
    if proc.poll() is None:
        proc.send_signal(signal.SIGTERM)
        proc.wait(timeout=2.0)
    elapsed = time.monotonic() - start
    if proc.stdout:
        proc.stdout.close()
    if proc.stderr:
        proc.stderr.close()
    return elapsed


_TOKEN_SENTINEL = object()


@contextmanager
def _live_broker(
    *,
    token: object = _TOKEN_SENTINEL,
    extra_env: dict[str, str] | None = None,
) -> Iterator[tuple[str, int, str | None]]:
    tmp = tempfile.TemporaryDirectory()
    port = _free_port()
    actual_token = secrets.token_hex(24) if token is _TOKEN_SENTINEL else token
    proc: subprocess.Popen[str] | None = None
    try:
        proc = _start_broker(
            port,
            Path(tmp.name) / "peers.db",
            host="127.0.0.1",
            token=actual_token if isinstance(actual_token, str) or actual_token is None else None,
            extra_env=extra_env,
        )
        yield f"http://127.0.0.1:{port}", port, actual_token if isinstance(actual_token, str) or actual_token is None else None
    finally:
        if proc is not None:
            try:
                _stop_broker_fast(proc)
            except subprocess.TimeoutExpired:
                proc.kill()
                proc.wait(timeout=2.0)
        tmp.cleanup()


def _raw_http_json(
    port: int,
    method: str,
    path: str,
    *,
    payload: dict[str, Any] | None = None,
    headers: dict[str, str] | None = None,
) -> tuple[int, dict]:
    body = json.dumps(payload).encode("utf-8") if payload is not None else b""
    conn = http.client.HTTPConnection("127.0.0.1", port, timeout=5.0)
    try:
        conn.putrequest(method, path, skip_host=True)
        merged = {"Host": f"127.0.0.1:{port}", **(headers or {})}
        for key, value in merged.items():
            conn.putheader(key, value)
        if payload is not None and not any(key.lower() == "content-type" for key in merged):
            conn.putheader("Content-Type", "application/json")
        conn.putheader("Content-Length", str(len(body)))
        conn.endheaders(body)
        resp = conn.getresponse()
        raw = resp.read().decode("utf-8", errors="replace")
        try:
            parsed = json.loads(raw) if raw else {}
        except json.JSONDecodeError:
            parsed = {"raw": raw}
        return resp.status, parsed
    finally:
        conn.close()


def _mcp_initialize(
    port: int,
    token: str,
    *,
    host_header: str | None = None,
    origin: str | None = None,
) -> tuple[int, dict]:
    headers = {
        "Host": host_header or f"127.0.0.1:{port}",
        "Authorization": f"Bearer {token}",
    }
    if origin is not None:
        headers["Origin"] = origin
    return _raw_http_json(
        port,
        "POST",
        "/mcp",
        payload={"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2025-03-26"}},
        headers=headers,
    )


def _telephony_payload(*, dry_run: bool = False, event_type: str = "call_completed", **overrides: Any) -> dict[str, Any]:
    payload: dict[str, Any] = {
        "event_type": event_type,
        "direction": "inbound",
        "phone": "010-1234-5678",
        "duration_sec": 83,
        "summary": "Caller asked whether the maintenance window is confirmed.",
        "dry_run": dry_run,
    }
    payload.update(overrides)
    return payload


def _post_telephony(
    base: str,
    *,
    payload: dict[str, Any] | None = None,
    headers: dict[str, str] | None = None,
    raw_body: bytes | str | None = None,
) -> tuple[int, dict]:
    return _http_json(
        f"{base}/api/webhooks/telephony",
        method="POST",
        payload=payload,
        headers=headers,
        raw_body=raw_body,
    )


def _create_peer(base: str, token: str, body: dict[str, Any]) -> tuple[int, dict]:
    return _http_json(f"{base}/api/peers", method="POST", payload=body, token=token)


def _read_sse_events(
    url: str,
    headers: dict[str, str],
    out: queue.Queue[tuple[str, str]],
    stop: threading.Event,
) -> None:
    req = urllib.request.Request(url, headers=headers, method="GET")
    try:
        with urllib.request.urlopen(req, timeout=8.0) as resp:
            event_name = "message"
            data_lines: list[str] = []
            while not stop.is_set():
                raw = resp.readline()
                if not raw:
                    break
                line = raw.decode("utf-8", errors="replace").rstrip("\r\n")
                if line == "":
                    if data_lines:
                        out.put((event_name, "\n".join(data_lines)))
                    event_name = "message"
                    data_lines = []
                elif line.startswith("event:"):
                    event_name = line[6:].strip()
                elif line.startswith("data:"):
                    data_lines.append(line[5:].lstrip())
    except Exception as exc:
        if not stop.is_set():
            out.put(("error", str(exc)))


def _wait_sse_event(events: queue.Queue[tuple[str, str]], wanted: str, timeout: float = 5.0) -> dict:
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        try:
            name, raw_data = events.get(timeout=max(0.05, deadline - time.monotonic()))
        except queue.Empty:
            break
        if name == "error":
            raise AssertionError(f"SSE reader failed: {raw_data}")
        if name == wanted:
            return json.loads(raw_data)
    raise AssertionError(f"Timed out waiting for SSE event {wanted!r}")


class McpDnsRebindingLiveTests(unittest.TestCase):
    def test_initialize_succeeds_when_allowlist_is_unset(self) -> None:
        with _live_broker() as (_base, port, token):
            assert token is not None
            status, data = _mcp_initialize(port, token)
            self.assertEqual(status, 200)
            self.assertEqual(data["result"]["serverInfo"]["name"], "peers-bridge")
            self.assertEqual(data["result"]["serverInfo"]["version"], HUB_VERSION)

    def test_mcp_allowed_hosts_fallback_applies_when_peers_variable_is_empty(self) -> None:
        with _live_broker(
            extra_env={
                "PEERS_MCP_ALLOWED_HOSTS": "",
                "MCP_ALLOWED_HOSTS": "127.0.0.1:*",
            }
        ) as (_base, port, token):
            assert token is not None
            status, data = _mcp_initialize(port, token)
            self.assertEqual(status, 200)
            self.assertIn("result", data)

            blocked_status, blocked_data = _mcp_initialize(
                port,
                token,
                host_header="evil.attacker.com",
            )
            self.assertEqual(blocked_status, 403)
            self.assertEqual(blocked_data.get("error"), "dns_rebinding_blocked")

    def test_configured_allowlist_accepts_and_rejects_host_headers(self) -> None:
        allowlist = "127.0.0.1:*,peers.example.com:443,[::1]:*"
        with _live_broker(extra_env={"PEERS_MCP_ALLOWED_HOSTS": allowlist}) as (_base, port, token):
            assert token is not None

            status, data = _mcp_initialize(port, token)
            self.assertEqual(status, 200)
            self.assertIn("result", data)

            for host_header in (
                "evil.attacker.com",
                "127.0.0.1:*",
                "[::2]:7899",
                "peers.example.com:7899",
            ):
                with self.subTest(host_header=host_header):
                    status, data = _mcp_initialize(port, token, host_header=host_header)
                    self.assertEqual(status, 403)
                    self.assertEqual(data.get("error"), "dns_rebinding_blocked")

            status, data = _mcp_initialize(port, token, host_header="peers.example.com")
            self.assertEqual(status, 200)
            self.assertIn("result", data)

            status, data = _mcp_initialize(port, token, host_header="[::1]:7899")
            self.assertEqual(status, 200)
            self.assertIn("result", data)

    def test_configured_allowlist_validates_origin_scheme_host_and_default_port(self) -> None:
        allowlist = "127.0.0.1:*,peers.example.com:443,[::1]:*"
        with _live_broker(extra_env={"PEERS_MCP_ALLOWED_HOSTS": allowlist}) as (_base, port, token):
            assert token is not None
            for origin in (
                "http://evil.attacker.com",
                "null",
                "file:///etc/passwd",
            ):
                with self.subTest(origin=origin):
                    status, data = _mcp_initialize(port, token, origin=origin)
                    self.assertEqual(status, 403)
                    self.assertEqual(data.get("error"), "dns_rebinding_blocked")

            status, data = _mcp_initialize(port, token, origin="https://peers.example.com")
            self.assertEqual(status, 200)
            self.assertIn("result", data)


class TelephonyWebhookAuthLiveTests(unittest.TestCase):
    def test_hub_token_and_dedicated_secret_authentication_matrix(self) -> None:
        hub_token = secrets.token_hex(24)
        webhook_secret = secrets.token_hex(24)
        with _live_broker(
            token=hub_token,
            extra_env={"PEERS_TELEPHONY_WEBHOOK_SECRET": webhook_secret},
        ) as (base, _port, _token):
            payload = _telephony_payload(dry_run=True)

            status, data = _post_telephony(base, payload=payload)
            self.assertEqual(status, 401)
            self.assertEqual(data.get("error"), "unauthorized")

            status, data = _post_telephony(base, raw_body="{not valid json")
            self.assertEqual(status, 401)
            self.assertEqual(data.get("error"), "unauthorized")

            accepted_headers = [
                {"X-Telephony-Secret": webhook_secret},
                {"X-Webhook-Secret": webhook_secret},
                {"Authorization": f"Bearer {webhook_secret}"},
                {"Authorization": f"Bearer {hub_token}"},
            ]
            for headers in accepted_headers:
                with self.subTest(headers=headers):
                    status, data = _post_telephony(base, payload=payload, headers=headers)
                    self.assertEqual(status, 200)
                    self.assertTrue(data.get("ok"))
                    self.assertTrue(data.get("dry_run"))

            # The webhook secret is deliberately scoped to this one webhook route:
            # it must not become a general-purpose API credential in any transport header.
            for secret_headers in (
                {"X-Telephony-Secret": webhook_secret},
                {"Authorization": f"Bearer {webhook_secret}"},
            ):
                with self.subTest(api_secret_headers=secret_headers):
                    status, data = _http_json(f"{base}/api/peers", headers=secret_headers)
                    self.assertEqual(status, 401)
                    self.assertEqual(data.get("error"), "unauthorized")

            # Once authentication succeeds, malformed JSON is still a parser error;
            # only unauthenticated malformed input is suppressed behind 401.
            status, data = _post_telephony(
                base,
                raw_body="{authenticated but malformed",
                headers={"X-Telephony-Secret": webhook_secret},
            )
            self.assertEqual(status, 400)
            self.assertEqual(data.get("error"), "invalid_json")

            # JSON content-type enforcement stays in route() before webhook handling.
            status, data = _post_telephony(
                base,
                raw_body="{}",
                headers={"X-Telephony-Secret": webhook_secret, "Content-Type": "text/plain"},
            )
            self.assertEqual(status, 415)
            self.assertEqual(data.get("error"), "unsupported_media_type")

    def test_unset_or_empty_hub_token_without_webhook_secret_never_authenticates(self) -> None:
        for hub_token, secret_value in (
            (None, None),
            (None, ""),
            ("", None),
            ("", ""),
        ):
            extra_env = {} if secret_value is None else {"PEERS_TELEPHONY_WEBHOOK_SECRET": secret_value}
            with self.subTest(hub_token=hub_token, secret_value=secret_value), _live_broker(
                token=hub_token,
                extra_env=extra_env,
            ) as (base, _port, _token):
                status, data = _post_telephony(base, payload=_telephony_payload(dry_run=True))
                self.assertEqual(status, 401)
                self.assertEqual(data.get("error"), "unauthorized")

                # Authentication happens before untrusted JSON is parsed: malformed input
                # cannot leapfrog the 401 boundary into a 400 parser response.
                status, data = _post_telephony(base, raw_body="{definitely not json")
                self.assertEqual(status, 401)
                self.assertEqual(data.get("error"), "unauthorized")

    def test_empty_hub_token_with_only_webhook_secret_configured(self) -> None:
        webhook_secret = secrets.token_hex(24)
        with _live_broker(
            token="",
            extra_env={"PEERS_TELEPHONY_WEBHOOK_SECRET": webhook_secret},
        ) as (base, _port, _token):
            payload = _telephony_payload(dry_run=True)

            status, data = _post_telephony(base, payload=payload)
            self.assertEqual(status, 401)
            self.assertEqual(data.get("error"), "unauthorized")

            status, data = _post_telephony(
                base,
                payload=payload,
                headers={"X-Telephony-Secret": "wrong-secret"},
            )
            self.assertEqual(status, 401)
            self.assertEqual(data.get("error"), "unauthorized")

            status, data = _post_telephony(base, raw_body="{malformed")
            self.assertEqual(status, 401)
            self.assertEqual(data.get("error"), "unauthorized")

            status, data = _post_telephony(
                base,
                payload=payload,
                headers={"X-Telephony-Secret": webhook_secret},
            )
            self.assertEqual(status, 200)
            self.assertTrue(data.get("ok"))
            self.assertTrue(data.get("dry_run"))


class TelephonyWebhookDeliveryLiveTests(unittest.TestCase):
    def test_dry_run_preview_writes_zero_messages_and_does_not_consume_quota(self) -> None:
        webhook_secret = secrets.token_hex(24)
        with _live_broker(
            extra_env={
                "PEERS_TELEPHONY_WEBHOOK_SECRET": webhook_secret,
                "PEERS_TELEPHONY_MAX_PER_HOUR": "1",
            }
        ) as (base, _port, token):
            assert token is not None
            auth = {"X-Telephony-Secret": webhook_secret}
            status, human = _create_peer(
                base,
                token,
                {"alias": "Telephony Operator", "role": "human", "summary": "Human operator"},
            )
            self.assertEqual(status, 201)
            human_id = human["id"]

            status, before = _http_json(f"{base}/api/messages", token=token)
            self.assertEqual(status, 200)
            before_count = len(before["messages"])

            dry_payload = _telephony_payload(dry_run=True)
            for attempt in range(2):
                with self.subTest(dry_run_attempt=attempt + 1):
                    status, data = _post_telephony(base, payload=dry_payload, headers=auth)
                    self.assertEqual(status, 200)
                    self.assertTrue(data.get("ok"))
                    self.assertIs(data.get("dry_run"), True)
                    self.assertEqual(data.get("target_id"), human_id)
                    self.assertIn("room_id", data)
                    self.assertIn("통화 완료 / Call Completed", data.get("summary", ""))

            status, after = _http_json(f"{base}/api/messages", token=token)
            self.assertEqual(status, 200)
            self.assertEqual(len(after["messages"]), before_count)

            # With max_per_hour=1, this real delivery proves that neither dry-run
            # consumed quota. A second real delivery would be capped.
            real_payload = _telephony_payload(dry_run=False)
            status, data = _post_telephony(base, payload=real_payload, headers=auth)
            self.assertEqual(status, 200)
            self.assertTrue(data.get("ok"))
            self.assertIs(data.get("dry_run"), False)

    def test_real_call_and_sms_delivery_preserves_offline_bot_and_task_state_and_alerts_sse(self) -> None:
        webhook_secret = secrets.token_hex(24)
        with _live_broker(extra_env={"PEERS_TELEPHONY_WEBHOOK_SECRET": webhook_secret}) as (base, _port, token):
            assert token is not None
            status, human = _create_peer(
                base,
                token,
                {"alias": "Primary Operator", "role": "human", "summary": "Primary human operator"},
            )
            self.assertEqual(status, 201)
            human_id = human["id"]

            status, bot = _create_peer(
                base,
                token,
                {"alias": "PhoneBridgeBot", "summary": "Offline telephony attribution bot"},
            )
            self.assertEqual(status, 201)
            bot_id = bot["id"]
            self.assertEqual(bot["status"], "offline")
            original_last_seen = bot["last_seen"]

            status, task_response = _http_json(
                f"{base}/api/tasks",
                method="POST",
                payload={
                    "title": "Queued telephony follow-up",
                    "description": "Stay queued while webhook summaries arrive.",
                    "status": "queued",
                    "assignees": [bot_id],
                },
                token=token,
            )
            self.assertEqual(status, 201)
            task_id = task_response["task"]["id"]

            events: queue.Queue[tuple[str, str]] = queue.Queue()
            stop = threading.Event()
            sse_headers = {"Authorization": f"Bearer {token}", "Accept": "text/event-stream"}
            sse_thread = threading.Thread(
                target=_read_sse_events,
                args=(f"{base}/api/stream?mode=alerts", sse_headers, events, stop),
                daemon=True,
            )
            sse_thread.start()
            init_payload = _wait_sse_event(events, "alert_init")
            self.assertIn("peers", init_payload)

            auth = {"X-Telephony-Secret": webhook_secret}
            call_payload = _telephony_payload(dry_run=False, peer_id=bot_id)
            status, call_data = _post_telephony(base, payload=call_payload, headers=auth)
            self.assertEqual(status, 200)
            self.assertTrue(call_data.get("ok"))
            self.assertIsInstance(call_data.get("message_id"), int)
            self.assertEqual(call_data.get("room_id"), f"direct:{bot_id}")
            self.assertEqual(call_data.get("target_id"), human_id)
            call_summary = call_data.get("summary", "")
            self.assertIn("📞 전화/문자 알림 · 통화 완료 / Call Completed", call_summary)
            self.assertIn("수신 / Inbound", call_summary)
            self.assertIn("83", call_summary)
            self.assertIn("•", call_summary)
            self.assertNotIn("010-1234-5678", call_summary)

            call_sse = _wait_sse_event(events, "message")
            self.assertEqual(call_sse.get("id"), call_data["message_id"])
            self.assertEqual(call_sse.get("from_id"), bot_id)
            self.assertEqual(call_sse.get("to_id"), human_id)
            self.assertEqual(call_sse.get("room_id"), f"direct:{bot_id}")
            self.assertIn("통화 완료 / Call Completed", call_sse.get("text", ""))

            sms_payload = _telephony_payload(
                dry_run=False,
                event_type="sms_received",
                phone="010-9999-8888",
                summary="",
                body="문자로 회의 시간 변경을 요청했습니다.",
                peer_id=bot_id,
            )
            sms_payload.pop("duration_sec", None)
            status, sms_data = _post_telephony(base, payload=sms_payload, headers=auth)
            self.assertEqual(status, 200)
            self.assertTrue(sms_data.get("ok"))
            self.assertEqual(sms_data.get("room_id"), f"direct:{bot_id}")
            self.assertEqual(sms_data.get("target_id"), human_id)
            self.assertIn("💬 전화/문자 알림 · SMS 수신 / SMS Received", sms_data.get("summary", ""))

            sms_sse = _wait_sse_event(events, "message")
            self.assertEqual(sms_sse.get("id"), sms_data["message_id"])
            self.assertEqual(sms_sse.get("from_id"), bot_id)
            self.assertEqual(sms_sse.get("to_id"), human_id)

            room_query = urllib.parse.quote(f"direct:{bot_id}", safe="")
            status, room_messages = _http_json(f"{base}/api/messages?room_id={room_query}", token=token)
            self.assertEqual(status, 200)
            by_id = {message["id"]: message for message in room_messages["messages"]}
            self.assertIn(call_data["message_id"], by_id)
            self.assertIn(sms_data["message_id"], by_id)
            self.assertEqual(by_id[call_data["message_id"]]["to_id"], human_id)
            self.assertEqual(by_id[call_data["message_id"]]["from_id"], bot_id)
            self.assertEqual(by_id[sms_data["message_id"]]["to_id"], human_id)
            self.assertIn("SMS 수신 / SMS Received", by_id[sms_data["message_id"]]["text"])

            status, peers_response = _http_json(f"{base}/api/peers", token=token)
            self.assertEqual(status, 200)
            peers_by_id = {peer["id"]: peer for peer in peers_response["peers"]}
            self.assertEqual(peers_by_id[bot_id]["status"], "offline")
            self.assertEqual(peers_by_id[bot_id]["last_seen"], original_last_seen)

            status, tasks_response = _http_json(f"{base}/api/tasks", token=token)
            self.assertEqual(status, 200)
            tasks_by_id = {task["id"]: task for task in tasks_response["tasks"]}
            self.assertEqual(tasks_by_id[task_id]["status"], "queued")

            stop.set()

    def test_rate_limit_counts_only_real_deliveries(self) -> None:
        webhook_secret = secrets.token_hex(24)
        with _live_broker(
            extra_env={
                "PEERS_TELEPHONY_WEBHOOK_SECRET": webhook_secret,
                "PEERS_TELEPHONY_MAX_PER_HOUR": "2",
            }
        ) as (base, _port, _token):
            auth = {"X-Telephony-Secret": webhook_secret}
            for attempt in range(2):
                status, data = _post_telephony(base, payload=_telephony_payload(dry_run=True), headers=auth)
                self.assertEqual(status, 200, f"dry-run {attempt + 1} failed: {data}")
                self.assertTrue(data.get("dry_run"))

            for attempt in range(2):
                status, data = _post_telephony(base, payload=_telephony_payload(dry_run=False), headers=auth)
                self.assertEqual(status, 200, f"real delivery {attempt + 1} failed: {data}")
                self.assertTrue(data.get("ok"))
                self.assertIs(data.get("dry_run"), False)

            status, data = _post_telephony(base, payload=_telephony_payload(dry_run=False), headers=auth)
            self.assertEqual(status, 429)
            self.assertIs(data.get("ok"), False)
            self.assertEqual(data.get("error"), "rate_limit_exceeded")

    def test_invalid_room_id_returns_400_and_human_sender_falls_back_to_all(self) -> None:
        webhook_secret = secrets.token_hex(24)
        with _live_broker(extra_env={"PEERS_TELEPHONY_WEBHOOK_SECRET": webhook_secret}) as (base, _port, token):
            assert token is not None
            auth = {"X-Telephony-Secret": webhook_secret}

            for bad_room in (123, "x" * 80, "bad\nroom"):
                with self.subTest(bad_room=bad_room):
                    status, data = _post_telephony(
                        base,
                        payload=_telephony_payload(dry_run=True, room_id=bad_room),
                        headers=auth,
                    )
                    self.assertEqual(status, 400, f"Expected 400 for room_id={bad_room!r}, got {status}: {data}")
                    self.assertIs(data.get("ok"), False)
                    self.assertEqual(data.get("error"), "invalid_request")

            # Human peer/alias attribution must be ignored so reports fall back to system/all instead of self-DM.
            status, human = _create_peer(base, token, {"alias": "CEO", "role": "human", "summary": "Human operator"})
            self.assertEqual(status, 201)
            for human_ref in ("human", "dashboard", human["id"]):
                with self.subTest(human_ref=human_ref):
                    status, data = _post_telephony(
                        base,
                        payload=_telephony_payload(dry_run=True, peer_id=human_ref),
                        headers=auth,
                    )
                    self.assertEqual(status, 200)
                    self.assertEqual(data.get("room_id"), "all")
                    self.assertEqual(data.get("target_id"), human["id"])


class TelephonyConfigApiLiveTests(unittest.TestCase):
    def test_fresh_zero_ssh_hub_returns_disabled_public_config_with_no_store(self) -> None:
        with _live_broker(token="") as (base, _port, _token):
            status, data, headers = _http_json_full(f"{base}/api/telephony/config")
            self.assertEqual(status, 200)
            self.assertEqual(headers.get("cache-control"), "no-store")
            self.assertIs(data.get("enabled"), False)
            self.assertIs(data.get("configured"), False)
            self.assertIs(data.get("has_secret"), False)
            self.assertEqual(data.get("secret_masked"), "")
            self.assertEqual(data.get("secret_source"), "none")
            self.assertEqual(data.get("updated_at"), "")
            self.assertEqual(data.get("allowed_numbers"), [])
            self.assertEqual(data.get("deliveries_last_hour"), 0)
            self.assertEqual(data.get("webhook_url"), f"{base}/api/webhooks/telephony")
            self.assertEqual(data.get("mcp_url"), f"{base}/mcp")
            self.assertNotIn("webhook_secret", data)

            status, prefixed_data, prefixed_headers = _http_json_full(f"{base}/dashboard/api/telephony/config")
            self.assertEqual(status, 200)
            self.assertEqual(prefixed_headers.get("cache-control"), "no-store")
            self.assertEqual(prefixed_data.get("updated_at"), "")
            self.assertNotIn("webhook_secret", prefixed_data)

    def test_put_enable_generates_persists_secret_and_authorizes_webhook_and_reveal(self) -> None:
        with _live_broker() as (base, _port, token):
            assert token is not None
            status, data, headers = _http_json_full(
                f"{base}/api/telephony/config",
                method="PUT",
                payload={"enabled": True},
                token=token,
            )
            self.assertEqual(status, 200)
            self.assertEqual(headers.get("cache-control"), "no-store")
            self.assertTrue(data.get("ok"))
            self.assertIs(data.get("enabled"), True)
            self.assertIs(data.get("secret_revealed"), True)
            secret = data.get("webhook_secret", "")
            self.assertRegex(secret, r"^[0-9a-f]{48}$")
            self.assertEqual(data.get("secret_source"), "hub_settings")
            self.assertTrue(data.get("updated_at"))

            status, public_data, get_headers = _http_json_full(f"{base}/api/telephony/config", token=token)
            self.assertEqual(status, 200)
            self.assertEqual(get_headers.get("cache-control"), "no-store")
            self.assertIs(public_data.get("enabled"), True)
            self.assertIs(public_data.get("configured"), True)
            self.assertIs(public_data.get("has_secret"), True)
            self.assertNotIn("webhook_secret", public_data)
            masked = public_data.get("secret_masked", "")
            self.assertTrue(masked.startswith(secret[:4]))
            self.assertTrue(masked.endswith(secret[-4:]))
            self.assertNotEqual(masked, secret)

            status, webhook_data = _post_telephony(
                base,
                payload=_telephony_payload(dry_run=True),
                headers={"X-Telephony-Secret": secret},
            )
            self.assertEqual(status, 200)
            self.assertTrue(webhook_data.get("ok"))
            self.assertTrue(webhook_data.get("dry_run"))

            status, reveal_data, reveal_headers = _http_json_full(
                f"{base}/api/telephony/config/reveal",
                method="POST",
                token=token,
            )
            self.assertEqual(status, 200)
            self.assertEqual(reveal_headers.get("cache-control"), "no-store")
            self.assertTrue(reveal_data.get("ok"))
            self.assertEqual(reveal_data.get("webhook_secret"), secret)

            status, reveal_denied, reveal_denied_headers = _http_json_full(
                f"{base}/api/telephony/config/reveal",
                method="POST",
                headers={"Authorization": f"Bearer {secret}"},
            )
            self.assertEqual(status, 401)
            self.assertEqual(reveal_denied.get("error"), "unauthorized")
            self.assertEqual(reveal_denied_headers.get("cache-control"), "no-store")

    def test_open_hub_mode_fail_closed_even_when_webhook_secret_is_presented(self) -> None:
        webhook_secret = secrets.token_hex(24)
        with _live_broker(
            token="",
            extra_env={"PEERS_TELEPHONY_WEBHOOK_SECRET": webhook_secret},
        ) as (base, _port, _token):
            secret_headers = {"Authorization": f"Bearer {webhook_secret}"}
            checks = (
                ("PUT", "/api/telephony/config", {"enabled": True}),
                ("DELETE", "/api/telephony/config", None),
                ("POST", "/api/telephony/config/reveal", None),
                ("POST", "/api/telephony/test", {"dry_run": True}),
            )
            for method, path, payload in checks:
                with self.subTest(method=method, path=path):
                    status, data, headers = _http_json_full(
                        f"{base}{path}",
                        method=method,
                        payload=payload,
                        headers=secret_headers,
                    )
                    self.assertEqual(status, 401)
                    self.assertEqual(data.get("error"), "unauthorized")
                    self.assertEqual(headers.get("cache-control"), "no-store")

    def test_rotate_secret_invalidates_old_secret_and_disabled_config_blocks_webhook(self) -> None:
        with _live_broker() as (base, _port, token):
            assert token is not None
            status, enabled_data = _http_json(
                f"{base}/api/telephony/config",
                method="PUT",
                payload={"enabled": True},
                token=token,
            )
            self.assertEqual(status, 200)
            old_secret = enabled_data["webhook_secret"]

            status, rotated_data, rotated_headers = _http_json_full(
                f"{base}/api/telephony/config",
                method="PUT",
                payload={"rotate_secret": True},
                token=token,
            )
            self.assertEqual(status, 200)
            self.assertEqual(rotated_headers.get("cache-control"), "no-store")
            self.assertIs(rotated_data.get("secret_revealed"), True)
            new_secret = rotated_data.get("webhook_secret", "")
            self.assertRegex(new_secret, r"^[0-9a-f]{48}$")
            self.assertNotEqual(new_secret, old_secret)

            status, old_denied = _post_telephony(
                base,
                payload=_telephony_payload(dry_run=True),
                headers={"X-Telephony-Secret": old_secret},
            )
            self.assertEqual(status, 401)
            self.assertEqual(old_denied.get("error"), "unauthorized")

            status, new_accepted = _post_telephony(
                base,
                payload=_telephony_payload(dry_run=True),
                headers={"X-Telephony-Secret": new_secret},
            )
            self.assertEqual(status, 200)
            self.assertTrue(new_accepted.get("ok"))

            status, disabled_data = _http_json(
                f"{base}/api/telephony/config",
                method="PUT",
                payload={"enabled": False},
                token=token,
            )
            self.assertEqual(status, 200)
            self.assertIs(disabled_data.get("enabled"), False)

            status, disabled_valid_auth = _post_telephony(
                base,
                payload=_telephony_payload(dry_run=True),
                headers={"X-Telephony-Secret": new_secret},
            )
            self.assertEqual(status, 403)
            self.assertEqual(disabled_valid_auth.get("error"), "telephony_disabled")

            status, disabled_invalid_auth = _post_telephony(
                base,
                payload=_telephony_payload(dry_run=True),
                headers={"X-Telephony-Secret": "wrong-secret"},
            )
            self.assertEqual(status, 401)
            self.assertEqual(disabled_invalid_auth.get("error"), "unauthorized")

    def test_allowed_numbers_normalize_korean_numbers_and_reject_without_consuming_quota(self) -> None:
        with _live_broker() as (base, _port, token):
            assert token is not None
            status, config_data = _http_json(
                f"{base}/api/telephony/config",
                method="PUT",
                payload={
                    "enabled": True,
                    "max_per_hour": 1,
                    "allowed_numbers": ["010-1234-5678"],
                },
                token=token,
            )
            self.assertEqual(status, 200)
            secret = config_data["webhook_secret"]
            auth = {"X-Telephony-Secret": secret}

            status, denied = _post_telephony(
                base,
                payload=_telephony_payload(dry_run=False, phone="010-9999-8888"),
                headers=auth,
            )
            self.assertEqual(status, 403)
            self.assertIs(denied.get("ok"), False)
            self.assertEqual(denied.get("error"), "number_not_allowed")

            status, allowed = _post_telephony(
                base,
                payload=_telephony_payload(dry_run=False, phone="+82 10-1234-5678"),
                headers=auth,
            )
            self.assertEqual(status, 200)
            self.assertTrue(allowed.get("ok"))
            self.assertIs(allowed.get("dry_run"), False)

            status, public_data = _http_json(f"{base}/api/telephony/config", token=token)
            self.assertEqual(status, 200)
            self.assertEqual(public_data.get("deliveries_last_hour"), 1)
            self.assertEqual(public_data.get("allowed_numbers"), ["010-1234-5678"])

    def test_test_endpoint_delivers_human_only_summary_without_bot_wake_or_task_advance_and_rate_limits(self) -> None:
        with _live_broker() as (base, _port, token):
            assert token is not None
            status, human = _create_peer(
                base,
                token,
                {"alias": "Telephony Test Operator", "role": "human", "summary": "Human operator"},
            )
            self.assertEqual(status, 201)
            human_id = human["id"]
            status, bot = _create_peer(
                base,
                token,
                {"alias": "TelephonyTestBot", "summary": "Offline telephony test bot"},
            )
            self.assertEqual(status, 201)
            bot_id = bot["id"]
            original_last_seen = bot["last_seen"]
            self.assertEqual(bot["status"], "offline")

            status, task_response = _http_json(
                f"{base}/api/tasks",
                method="POST",
                payload={
                    "title": "Telephony test endpoint task state",
                    "description": "This task must stay queued.",
                    "status": "queued",
                    "assignees": [bot_id],
                },
                token=token,
            )
            self.assertEqual(status, 201)
            task_id = task_response["task"]["id"]

            status, config_data = _http_json(
                f"{base}/api/telephony/config",
                method="PUT",
                payload={"enabled": True, "default_peer_id": bot_id, "max_per_hour": 1},
                token=token,
            )
            self.assertEqual(status, 200)
            self.assertTrue(config_data.get("ok"))

            status, dry_data, dry_headers = _http_json_full(
                f"{base}/api/telephony/test",
                method="POST",
                payload={"dry_run": True},
                token=token,
            )
            self.assertEqual(status, 200)
            self.assertEqual(dry_headers.get("cache-control"), "no-store")
            self.assertTrue(dry_data.get("ok"))
            self.assertIs(dry_data.get("dry_run"), True)
            self.assertNotIn("message_id", dry_data)
            self.assertEqual(dry_data.get("room_id"), f"direct:{bot_id}")
            self.assertEqual(dry_data.get("target_id"), human_id)

            custom_summary = "테스트 endpoint 가 사람에게만 전달하는지 확인합니다."
            status, test_data, test_headers = _http_json_full(
                f"{base}/api/telephony/test",
                method="POST",
                payload={"summary": custom_summary},
                token=token,
            )
            self.assertEqual(status, 200)
            self.assertEqual(test_headers.get("cache-control"), "no-store")
            self.assertTrue(test_data.get("ok"))
            self.assertIs(test_data.get("dry_run"), False)
            self.assertIsInstance(test_data.get("message_id"), int)
            self.assertEqual(test_data.get("room_id"), f"direct:{bot_id}")
            self.assertEqual(test_data.get("target_id"), human_id)
            self.assertEqual(test_data.get("summary"), custom_summary)

            room_query = urllib.parse.quote(f"direct:{bot_id}", safe="")
            status, room_messages = _http_json(f"{base}/api/messages?room_id={room_query}", token=token)
            self.assertEqual(status, 200)
            by_id = {message["id"]: message for message in room_messages["messages"]}
            self.assertIn(test_data["message_id"], by_id)
            stored_message = by_id[test_data["message_id"]]
            self.assertEqual(stored_message["from_id"], bot_id)
            self.assertEqual(stored_message["to_id"], human_id)
            self.assertEqual(stored_message["text"], custom_summary)

            status, peers_response = _http_json(f"{base}/api/peers", token=token)
            self.assertEqual(status, 200)
            peers_by_id = {peer["id"]: peer for peer in peers_response["peers"]}
            self.assertEqual(peers_by_id[bot_id]["status"], "offline")
            self.assertEqual(peers_by_id[bot_id]["last_seen"], original_last_seen)

            status, tasks_response = _http_json(f"{base}/api/tasks", token=token)
            self.assertEqual(status, 200)
            tasks_by_id = {task["id"]: task for task in tasks_response["tasks"]}
            self.assertEqual(tasks_by_id[task_id]["status"], "queued")

            status, limited = _http_json(
                f"{base}/api/telephony/test",
                method="POST",
                payload={"summary": "second real delivery must be capped"},
                token=token,
            )
            self.assertEqual(status, 429)
            self.assertIs(limited.get("ok"), False)
            self.assertEqual(limited.get("error"), "rate_limit_exceeded")

    def test_delete_resets_db_settings_cleanly(self) -> None:
        with _live_broker() as (base, _port, token):
            assert token is not None
            status, config_data = _http_json(
                f"{base}/api/telephony/config",
                method="PUT",
                payload={"enabled": True, "allowed_numbers": ["010-1234-5678"]},
                token=token,
            )
            self.assertEqual(status, 200)
            secret = config_data["webhook_secret"]
            self.assertTrue(config_data.get("updated_at"))

            status, deleted, delete_headers = _http_json_full(
                f"{base}/api/telephony/config",
                method="DELETE",
                token=token,
            )
            self.assertEqual(status, 200)
            self.assertEqual(delete_headers.get("cache-control"), "no-store")
            self.assertTrue(deleted.get("ok"))
            self.assertIs(deleted.get("enabled"), False)
            self.assertIs(deleted.get("configured"), False)
            self.assertEqual(deleted.get("updated_at"), "")

            status, public_data = _http_json(f"{base}/api/telephony/config", token=token)
            self.assertEqual(status, 200)
            self.assertIs(public_data.get("enabled"), False)
            self.assertIs(public_data.get("configured"), False)
            self.assertEqual(public_data.get("allowed_numbers"), [])
            self.assertEqual(public_data.get("updated_at"), "")

            status, webhook_denied = _post_telephony(
                base,
                payload=_telephony_payload(dry_run=True),
                headers={"X-Telephony-Secret": secret},
            )
            self.assertEqual(status, 401)
            self.assertEqual(webhook_denied.get("error"), "unauthorized")


class HostedChildVersionInheritanceLiveTests(unittest.TestCase):
    def test_openbot_child_inherits_current_host_version_and_hides_stale_update_flag(self) -> None:
        with _live_broker() as (base, _port, token):
            assert token is not None
            adapter = "openbot_bridge.py"
            bundle_sha256 = hashlib.sha256((REPO_ROOT / adapter).read_bytes()).hexdigest()
            status, host = _http_json(
                f"{base}/register",
                method="POST",
                payload={
                    "pid": 1001,
                    "cwd": "/tmp/openbot-host",
                    "git_root": None,
                    "tty": None,
                    "summary": "Current OpenBot host",
                    "logical_name": "OpenBot-Host-Current",
                    "kind": "openbot-host",
                    "client_version": HUB_VERSION,
                    "client_adapter": adapter,
                    "client_sha256": bundle_sha256,
                    "agents": [{"id": "agent", "name": "OpenBot-Host-Current-Agent"}],
                },
                token=token,
            )
            self.assertEqual(status, 200)
            host_id = host["id"]

            status, child = _create_peer(
                base,
                token,
                {
                    "alias": "OpenBot-Host-Current-Agent",
                    "kind": "openbot",
                    "host_id": host_id,
                    "agent_id": "agent",
                },
            )
            self.assertEqual(status, 201)
            child_id = child["id"]

            # Simulate an older child database row. The parent host is newer, so the
            # dashboard projection must inherit the parent's current client metadata.
            status, heartbeat = _http_json(
                f"{base}/heartbeat",
                method="POST",
                payload={"id": child_id, "client_version": "0.4.1"},
                token=token,
            )
            self.assertEqual(status, 200)
            self.assertTrue(heartbeat.get("ok"))

            status, peers_response = _http_json(f"{base}/api/peers", token=token)
            self.assertEqual(status, 200)
            peers_by_id = {peer["id"]: peer for peer in peers_response["peers"]}
            child_peer = peers_by_id[child_id]
            self.assertEqual(child_peer["client_version"], HUB_VERSION)
            self.assertEqual(child_peer["client_adapter"], adapter)
            self.assertEqual(child_peer["client_sha256"], bundle_sha256)
            self.assertIs(child_peer["update_available"], False)


class TelephonyDocsAndSkillGuardrailTests(unittest.TestCase):
    def test_docs_and_skill_document_telephony_and_mcp_safety_guardrails(self) -> None:
        required = (
            "dry_run",
            "CALL_ALLOWED_NUMBERS",
            "SMS_ALLOWED_NUMBERS",
            "PEERS_TELEPHONY_MAX_PER_HOUR",
            "PEERS_MCP_ALLOWED_HOSTS",
            "MCP_ALLOWED_HOSTS",
            "/api/webhooks/telephony",
        )
        for relative in ("docs/telephony-mcp-bridge.md", "skills/peers/SKILL.md"):
            with self.subTest(file=relative):
                path = REPO_ROOT / relative
                self.assertTrue(path.exists(), f"{relative} is missing")
                text = path.read_text(encoding="utf-8")
                for needle in required:
                    self.assertIn(needle, text, f"{relative} does not document {needle}")


if __name__ == "__main__":
    unittest.main()
