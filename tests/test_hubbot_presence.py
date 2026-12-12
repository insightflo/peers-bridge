"""Offline tests for HubBot live working/typing presence.

Covers the additive snapshot contract (activity, activity_detail,
activity_updated_at), ref-counted work depth, stale TTL expiry, and the
dream/watchdog wrappers. Everything runs against a real local broker and a
local slow mock LLM server; no external network access is used.
"""

from __future__ import annotations

import json
import threading
import time
import unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from typing import Any, Callable

from tests.test_hubbot_ops import HubBotOpsTestCase, _wait_for


class SlowLLMServer:
    """OpenAI-compatible mock whose per-request latency is scriptable."""

    def __init__(self, delays: list[float] | None = None, text: str = "확인했습니다. 처리 완료했습니다.") -> None:
        self.delays = list(delays or [0.4])
        self.text = text
        self.requests = 0
        self.lock = threading.Lock()
        outer = self

        class Handler(BaseHTTPRequestHandler):
            def log_message(self, _fmt: str, *args: Any) -> None:
                return

            def do_POST(self) -> None:
                length = int(self.headers.get("Content-Length") or "0")
                if length:
                    self.rfile.read(length)
                with outer.lock:
                    index = outer.requests
                    outer.requests += 1
                    delay = outer.delays[min(index, len(outer.delays) - 1)]
                time.sleep(delay)
                payload = {
                    "choices": [
                        {"message": {"role": "assistant", "content": outer.text}}
                    ]
                }
                encoded = json.dumps(payload).encode("utf-8")
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(encoded)))
                self.end_headers()
                self.wfile.write(encoded)

        self.httpd = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.thread = threading.Thread(target=self.httpd.serve_forever, daemon=True)
        self.thread.start()
        host, port = self.httpd.server_address[:2]
        self.base_url = f"http://127.0.0.1:{port}"

    def close(self) -> None:
        self.httpd.shutdown()
        self.httpd.server_close()
        self.thread.join(timeout=2)


class HubBotPresenceTestCase(HubBotOpsTestCase):
    env_overrides: dict[str, str] = {}

    def start_slow_llm(self, delays: list[float]) -> SlowLLMServer:
        server = SlowLLMServer(delays)
        self.mock_servers.append(server)  # tearDown closes every entry.
        return server

    def configure_autonomous(self, mock: SlowLLMServer) -> None:
        status, payload = self.put_config(
            {
                "provider": "openai-compat",
                "base_url": f"{mock.base_url}/v1",
                "model": "mock-model",
                "api_key": "sk-local-test-key-123456",
                "confirm_before_action": False,
            }
        )
        self.assertEqual(status, 200, payload)
        self.assertEqual(payload["config"]["mode"], "autonomous")

    def hubbot(self) -> dict[str, Any]:
        return self.snapshot()["hubbot"]

    def wait_activity(self, activity: str, timeout: float = 10.0) -> dict[str, Any]:
        def find() -> dict[str, Any] | None:
            hubbot = self.hubbot()
            return hubbot if hubbot.get("activity") == activity else None

        return _wait_for(find, timeout=timeout, description=f"hubbot activity {activity}")


class SnapshotPresenceContractTests(HubBotPresenceTestCase):
    def test_cold_snapshot_omits_activity_updated_at(self) -> None:
        hubbot = self.hubbot()
        # Preserve the legacy 27-key cold-hub contract byte-identically.
        self.assertNotIn("activity_updated_at", hubbot)
        self.assertEqual(len(hubbot.keys()), 27)
        self.assertEqual(hubbot["activity"], "idle")
        self.assertEqual(hubbot["activity_detail"], "기본 운영 모드 (API/구독 연결 가능)")

    def test_scan_sets_working_then_idle_with_timestamp(self) -> None:
        self.create_peer("Owner", "human")
        self.scan({"post_to_chat": False})
        hubbot = self.hubbot()
        self.assertEqual(hubbot["activity"], "idle")
        updated_at = hubbot.get("activity_updated_at")
        self.assertIsInstance(updated_at, int)
        self.assertGreater(updated_at, 0)

    def test_dream_resets_activity_to_idle_with_timestamp(self) -> None:
        status, payload = self.request("POST", "/api/hubbot/dream", {"dry_run": True})
        self.assertEqual(status, 200, payload)
        hubbot = self.hubbot()
        self.assertEqual(hubbot["activity"], "idle")
        updated_at = hubbot.get("activity_updated_at")
        self.assertIsInstance(updated_at, int)
        self.assertGreater(updated_at, 0)


class ChatTurnPresenceTests(HubBotPresenceTestCase):
    def test_send_message_transitions_working_then_idle(self) -> None:
        human = self.create_peer("Owner", "human")
        mock = self.start_slow_llm([0.6])
        self.configure_autonomous(mock)
        message_id = self.send_to_hubbot(human, "지금 상태 알려줘")

        working = self.wait_activity("working")
        self.assertTrue(working["activity_detail"])
        self.assertIsInstance(working.get("activity_updated_at"), int)
        working_updated_at = working["activity_updated_at"]

        self.wait_hub_reply(message_id, timeout=15.0)
        idle = self.wait_activity("idle")
        self.assertEqual(idle["activity_detail"], "AI 자율 운영 대기 중")
        self.assertIsInstance(idle.get("activity_updated_at"), int)
        self.assertGreaterEqual(idle["activity_updated_at"], working_updated_at)

    def test_nested_work_stays_working_until_last_finishes(self) -> None:
        human = self.create_peer("Owner", "human")
        # The first turn is still in flight when the second arrives, so single-flight
        # superseding (not a completed reply) is what ends it.
        mock = self.start_slow_llm([1.0, 0.5])
        self.configure_autonomous(mock)

        first = self.send_to_hubbot(human, "첫 번째 요청")
        self.wait_activity("working")
        _wait_for(lambda: mock.requests >= 1, timeout=10.0, description="first LLM request")

        # A newer turn in the same room supersedes (aborts) the first one.
        second = self.send_to_hubbot(human, "두 번째 요청")
        _wait_for(lambda: mock.requests >= 2, timeout=10.0, description="second LLM request")

        # Ref-counting: the superseded first turn must not clear the second turn.
        self.assertEqual(self.hubbot()["activity"], "working")

        # The second turn gets its reply, then presence settles back to idle.
        self.wait_hub_reply(second, timeout=15.0)
        idle = self.wait_activity("idle")
        self.assertEqual(idle["activity_detail"], "AI 자율 운영 대기 중")

        # The superseded turn exits silently: it must never post a stale reply.
        stale = [
            message
            for message in self.messages()
            if message.get("from_id") == "hubbot" and message.get("reply_to_id") == first
        ]
        self.assertEqual(stale, [])


class StalePresenceTests(HubBotPresenceTestCase):
    env_overrides = {"HUBBOT_ACTIVITY_STALE_MS": "250"}

    def test_stale_working_auto_resets_to_idle(self) -> None:
        human = self.create_peer("Owner", "human")
        mock = self.start_slow_llm([1.2])
        self.configure_autonomous(mock)
        message_id = self.send_to_hubbot(human, "느린 요청")

        working = self.wait_activity("working")
        self.assertIsNotNone(working.get("activity_updated_at"))
        time.sleep(0.5)

        # The stale TTL only clears on snapshot read; the timestamp stays set.
        hubbot = self.hubbot()
        self.assertEqual(hubbot["activity"], "idle")
        self.assertIsNotNone(hubbot.get("activity_updated_at"))

        # A late done() after the stale reset must not resurrect "working".
        self.wait_hub_reply(message_id, timeout=15.0)
        final = self.wait_activity("idle")
        self.assertEqual(final["activity"], "idle")


if __name__ == "__main__":
    unittest.main()
