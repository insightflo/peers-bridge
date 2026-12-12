"""Offline end-to-end tests for the HubBot 2-tier Decision Model backend.

Covers the additive config catalog, the 3-stage mode (`off` / `shadow` / `on`),
Tier-0 deterministic local skip, the decision API adapters (Jev Decision API,
Gemini Decision 1, OpenAI-compatible classifiers), the code-side 3-value
verdict, privacy-safe SQLite telemetry (`hubbot_decision_events`), and the
fail-closed approval gate for local Ollama installs.

Everything runs against a real local broker subprocess plus local mock HTTP
servers. No external network access is used.
"""

from __future__ import annotations

import json
import socket
import sqlite3
import subprocess
import sys
import tempfile
import threading
import time
import unittest
import urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Any

REPO_ROOT = Path(__file__).resolve().parents[1]
if str(REPO_ROOT) not in sys.path:
    sys.path.insert(0, str(REPO_ROOT))

from tests import test_hubbot_broker as hub_broker  # noqa: E402
from tests.test_hubbot_broker import (  # noqa: E402
    TOKEN,
    HubBotBrokerTestCase,
    MockLLMServer,
    _free_port,
    _wait_for,
)

EXPECTED_DECISION_PROVIDER_IDS = {
    "jev-typesafe",
    "jev-openrouter",
    "google-decision",
    "google-flash-lite",
    "openai-nano",
    "anthropic-haiku",
    "zai-flash",
    "ocx-proxy",
    "local-ollaya",
    "local-ollama",
    "custom-openai",
}

# Frozen System-1 allowlists (never generative LLM tags).
OLLAYA_ALLOWLIST = ["laya:multilingual", "decima:agent", "largha", "decima:small", "winnow:e4b", "clef"]
OLLAMA_ALLOWLIST = ["tev1:0.8b", "tev1:4b", "pplx-decider:flash", "d1-omni", "nimble", "clef-flash"]

INTENT_LABELS = {
    "find_status",
    "bot_status",
    "dispatch_task",
    "recover_bots",
    "triage_clean",
    "free_chat",
    "unsure",
}

PROBE_TEXT = "해커톤 진행 상황 어때?"
DECISION_SECRET = "sk-decision-router-secret-12345678"

OLLAMA_PROBE_MOCK = json.dumps(
    {
        # Legacy `ollama_*` keys stay supported for backward compatibility.
        "ollama_installed": True,
        "ollama_running": True,
        "installed_models": ["tev1:0.8b", "d1-omni", "laya:multilingual"],
    }
)

OLLAYA_PROBE_MOCK = json.dumps(
    {
        "runtime_installed": True,
        "runtime_running": True,
        "installed_models": ["laya:multilingual", "largha:latest"],
    }
)

# Container deployment (e.g. A1): the daemon answers over HTTP so it counts as
# installed even though the host PATH has no binary.
OLLAYA_CONTAINER_PROBE_MOCK = json.dumps(
    {
        "runtime_running": True,
        "installed_models": ["largha:latest"],
    }
)

NOT_INSTALLED_PROBE_MOCK = json.dumps(
    {"runtime_installed": False, "runtime_running": False, "installed_models": []}
)

# Force the decision env deterministically even if the developer shell exports mocks.
BASE_DECISION_ENV = {
    "HUBBOT_OLLAYA_PROBE_MOCK": "",
    "HUBBOT_OLLAMA_PROBE_MOCK": "",
    "HUBBOT_OLLAMA_INSTALL_MOCK": "",
    "HUBBOT_LOCAL_INSTALL_MOCK": "",
}


def _openai_decision(**fields: Any) -> dict[str, Any]:
    payload: dict[str, Any] = {
        "intent": "find_status",
        "local_prob": 0.92,
        "confidence": 0.88,
        "query": "status",
        "target_peer_id": "",
        "target_task_id": None,
    }
    payload.update(fields)
    return {"choices": [{"message": {"role": "assistant", "content": json.dumps(payload)}}]}


def _jev_answers(noul: float = 0.93, choice: str = "find_status") -> dict[str, Any]:
    return {
        "answers": {
            "intent": {"choice": choice, "confidence": 0.91},
            "can_answer_locally": {"noul": noul},
        }
    }


def _google_results(noul: float = 0.9, choice: str = "find_status") -> dict[str, Any]:
    return {
        "results": [
            {
                "choice": choice,
                "confidence": 0.9,
                "probability": noul,
            }
        ]
    }


class DelayedDecisionMockServer:
    """System-1/OpenAI-compatible mock that answers only after `delay` seconds.

    Simulates a cold ONNX model load on CPU: the response is valid, but it
    arrives slower than the live-chat routing timeout.
    """

    def __init__(self, response: dict[str, Any], delay: float = 3.9) -> None:
        self.response = response
        self.delay = delay
        self.requests: list[dict[str, Any]] = []
        self.lock = threading.Lock()
        outer = self

        class Handler(BaseHTTPRequestHandler):
            def log_message(self, _fmt: str, *args: Any) -> None:
                return

            def do_POST(self) -> None:
                length = int(self.headers.get("Content-Length") or "0")
                raw = self.rfile.read(length) if length else b"{}"
                try:
                    body = json.loads(raw.decode("utf-8"))
                except json.JSONDecodeError:
                    body = {"raw": raw.decode("utf-8", errors="replace")}
                with outer.lock:
                    outer.requests.append(
                        {
                            "path": urllib.parse.urlsplit(self.path).path,
                            "headers": {k.lower(): v for k, v in self.headers.items()},
                            "body": body,
                        }
                    )
                time.sleep(outer.delay)
                encoded = json.dumps(outer.response).encode("utf-8")
                try:
                    self.send_response(200)
                    self.send_header("Content-Type", "application/json")
                    self.send_header("Content-Length", str(len(encoded)))
                    self.end_headers()
                    self.wfile.write(encoded)
                except (BrokenPipeError, ConnectionResetError):
                    # The caller already aborted (timeout); nothing to flush.
                    return

        self.httpd = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.thread = threading.Thread(target=self.httpd.serve_forever, daemon=True)
        self.thread.start()
        host, port = self.httpd.server_address[:2]
        self.base_url = f"http://127.0.0.1:{port}"

    def close(self) -> None:
        self.httpd.shutdown()
        self.httpd.server_close()
        self.thread.join(timeout=2)


def _sqlite_rows(db_path: Path) -> list[dict[str, Any]]:
    conn = sqlite3.connect(db_path, timeout=5)
    conn.row_factory = sqlite3.Row
    try:
        conn.execute("PRAGMA busy_timeout=3000")
        rows = conn.execute("SELECT * FROM hubbot_decision_events ORDER BY id").fetchall()
        return [dict(row) for row in rows]
    finally:
        conn.close()


class HubBotDecisionTestCase(HubBotBrokerTestCase):
    env_overrides: dict[str, str] = {}

    def setUp(self) -> None:
        # Isolate decision-specific env; subclasses layer their own mocks on top.
        self.env_overrides = {**BASE_DECISION_ENV, **type(self).env_overrides}
        super().setUp()

    # -- helpers ---------------------------------------------------------
    def put_decision(self, **fields: Any) -> dict[str, Any]:
        status, payload = self.request("PUT", "/api/hubbot/config", fields)
        self.assertEqual(status, 200, payload)
        return payload["config"]

    def config(self) -> dict[str, Any]:
        status, payload = self.request("GET", "/api/hubbot/config")
        self.assertEqual(status, 200, payload)
        return payload

    def decision_stats(self) -> dict[str, Any]:
        status, payload = self.request("GET", "/api/hubbot/decision/stats")
        self.assertEqual(status, 200, payload)
        return payload

    def raw_post(self, path: str, *, body: bytes | None = None, chunked: bool = True) -> tuple[int, bytes]:
        head = [
            f"POST {path} HTTP/1.1",
            f"Host: 127.0.0.1:{self.port}",
            f"Authorization: Bearer {TOKEN}",
            "Content-Type: application/json",
            "Connection: close",
        ]
        if chunked:
            head.append("Transfer-Encoding: chunked")
            payload = b"0\r\n\r\n"
        else:
            data = body or b""
            head.append(f"Content-Length: {len(data)}")
            payload = data
        request = ("\r\n".join(head) + "\r\n\r\n").encode("ascii") + payload
        with socket.create_connection(("127.0.0.1", self.port), timeout=10) as conn:
            conn.sendall(request)
            buf = b""
            while b"\r\n\r\n" not in buf:
                chunk = conn.recv(65536)
                if not chunk:
                    break
                buf += chunk
            header_blob, _, rest = buf.partition(b"\r\n\r\n")
            parts = header_blob.split(b" ", 2)
            status = int(parts[1]) if len(parts) > 1 else 0
            length = 0
            for line in header_blob.split(b"\r\n")[1:]:
                if line.lower().startswith(b"content-length:"):
                    try:
                        length = int(line.split(b":", 1)[1].strip())
                    except ValueError:
                        length = 0
            body_bytes = rest
            while len(body_bytes) < length:
                chunk = conn.recv(65536)
                if not chunk:
                    break
                body_bytes += chunk
            return status, body_bytes


# ---------------------------------------------------------------------------
# 1. Catalog + defaults
# ---------------------------------------------------------------------------


class DecisionCatalogTests(HubBotDecisionTestCase):
    def test_config_exposes_decision_catalog_and_safe_defaults(self) -> None:
        for path in ("/api/hubbot/config", "/hubbot/config"):
            with self.subTest(path=path):
                status, payload = self.request("GET", path)
                self.assertEqual(status, 200, payload)
                providers = payload["decision_providers"]
                self.assertEqual({item["id"] for item in providers}, EXPECTED_DECISION_PROVIDER_IDS)
                for item in providers:
                    for key in (
                        "id",
                        "label",
                        "category",
                        "api_style",
                        "default_base_url",
                        "default_model",
                        "requires_api_key",
                        "allow_private_http",
                        "zero_output_tokens",
                        "description",
                    ):
                        self.assertIn(key, item, f"{item['id']} missing {key}")
                by_id = {item["id"]: item for item in providers}
                self.assertTrue(by_id["jev-typesafe"]["zero_output_tokens"])
                self.assertEqual(by_id["jev-typesafe"]["api_style"], "decisions_openrouter")
                self.assertEqual(by_id["jev-typesafe"]["default_base_url"], "https://api.typesafe.ai/v1/systemone")
                self.assertEqual(by_id["jev-typesafe"]["default_model"], "jev-1.13.0")
                self.assertTrue(by_id["jev-typesafe"]["requires_api_key"])
                self.assertTrue(by_id["jev-openrouter"]["zero_output_tokens"])
                self.assertTrue(by_id["google-decision"]["zero_output_tokens"])
                self.assertFalse(by_id["openai-nano"]["zero_output_tokens"])
                self.assertEqual(len(providers), 11)
                # Both local providers are TRUE System-1 (/v1/systemone) runtimes.
                for provider_id in ("local-ollaya", "local-ollama"):
                    with self.subTest(provider=provider_id):
                        entry = by_id[provider_id]
                        self.assertEqual(entry["category"], "local_decision")
                        self.assertEqual(entry["api_style"], "decisions_openrouter")
                        self.assertTrue(entry["zero_output_tokens"])
                        self.assertTrue(entry["allow_private_http"])
                        self.assertFalse(entry["requires_api_key"])
                self.assertEqual(by_id["local-ollaya"]["default_base_url"], "http://127.0.0.1:11435/v1/systemone")
                self.assertEqual(by_id["local-ollaya"]["default_model"], "laya:multilingual")
                self.assertEqual(by_id["local-ollaya"]["installable_models"], OLLAYA_ALLOWLIST)
                self.assertEqual(by_id["local-ollama"]["default_base_url"], "http://127.0.0.1:11434/v1/systemone")
                self.assertEqual(by_id["local-ollama"]["default_model"], "tev1:0.8b")
                self.assertEqual(by_id["local-ollama"]["installable_models"], OLLAMA_ALLOWLIST)
                local_models = json.dumps([OLLAYA_ALLOWLIST, OLLAMA_ALLOWLIST]).lower()
                for forbidden in ("qwen3", "gemma3", "llama3.2"):
                    self.assertNotIn(forbidden, local_models)
                self.assertTrue(by_id["ocx-proxy"]["allow_private_http"])

                stats = payload["decision_stats"]
                for key in (
                    "total_calls",
                    "on_calls",
                    "fast_path_hits",
                    "compressed_llm_hits",
                    "shadow_calls",
                    "local_skips",
                    "abstains",
                    "fallbacks",
                    "avg_latency_ms",
                    "estimated_tokens_saved",
                ):
                    self.assertIn(key, stats)
                    self.assertEqual(stats[key], 0, key)

                config = payload["config"]
                self.assertEqual(config["decision_mode"], "off")
                self.assertFalse(config["decision_enabled"])
                self.assertEqual(config["decision_provider"], "none")
                self.assertEqual(config["decision_model"], "")
                self.assertEqual(config["decision_base_url"], "")
                self.assertFalse(config["has_decision_api_key"])
                self.assertEqual(config["decision_api_key_hint"], "")
                self.assertEqual(config["decision_confidence_threshold"], 0.7)

    def test_decision_stats_and_providers_match_between_alias_and_api(self) -> None:
        alias = self.request("GET", "/hubbot/config")[1]
        api = self.request("GET", "/api/hubbot/config")[1]
        self.assertEqual(alias["decision_providers"], api["decision_providers"])
        self.assertEqual(alias["decision_stats"], api["decision_stats"])


# ---------------------------------------------------------------------------
# 2. PUT / DELETE decision config
# ---------------------------------------------------------------------------


class DecisionConfigTests(HubBotDecisionTestCase):
    def test_put_persists_three_stage_mode_and_syncs_decision_enabled(self) -> None:
        config = self.put_decision(decision_enabled=True)
        self.assertEqual(config["decision_mode"], "on")
        self.assertTrue(config["decision_enabled"])

        config = self.put_decision(decision_mode="shadow", decision_enabled=False)
        self.assertEqual(config["decision_mode"], "shadow")
        self.assertTrue(config["decision_enabled"])

        config = self.put_decision(decision_mode="off")
        self.assertEqual(config["decision_mode"], "off")
        self.assertFalse(config["decision_enabled"])

        for bad in ("maybe", "ON!", "1", "onn"):
            with self.subTest(mode=bad):
                status, payload = self.request("PUT", "/api/hubbot/config", {"decision_mode": bad})
                self.assertEqual(status, 400, payload)

        status, payload = self.request("PUT", "/api/hubbot/config", {"decision_mode": 42})
        self.assertEqual(status, 400, payload)

    def test_api_key_is_masked_never_echoed_and_preserved_when_omitted(self) -> None:
        config = self.put_decision(
            decision_mode="on",
            decision_provider="jev-openrouter",
            decision_api_key=DECISION_SECRET,
        )
        self.assertTrue(config["has_decision_api_key"])
        self.assertTrue(config["decision_api_key_hint"].startswith("sk-d"))
        self.assertNotIn(DECISION_SECRET, json.dumps(config))

        fetched = self.config()
        self.assertNotIn(DECISION_SECRET, json.dumps(fetched))
        self.assertNotIn(DECISION_SECRET, json.dumps(self.snapshot()))
        self.assertTrue(fetched["config"]["has_decision_api_key"])

        # Any unrelated save must preserve the stored key.
        config = self.put_decision(decision_model="typesafe/jev-1.14")
        self.assertTrue(config["has_decision_api_key"])
        self.assertEqual(config["decision_model"], "typesafe/jev-1.14")

        # Blank key input preserves it as well.
        config = self.put_decision(decision_api_key="   ")
        self.assertTrue(config["has_decision_api_key"])

        config = self.put_decision(clear_decision_api_key=True)
        self.assertFalse(config["has_decision_api_key"])
        self.assertEqual(config["decision_api_key_hint"], "")

    def test_threshold_is_clamped_into_canonical_band(self) -> None:
        self.assertEqual(self.put_decision(decision_confidence_threshold=0.1)["decision_confidence_threshold"], 0.4)
        self.assertEqual(self.put_decision(decision_confidence_threshold=0.99)["decision_confidence_threshold"], 0.95)
        self.assertEqual(self.put_decision(decision_confidence_threshold=0.62)["decision_confidence_threshold"], 0.62)
        status, payload = self.request("PUT", "/api/hubbot/config", {"decision_confidence_threshold": "nope"})
        self.assertEqual(status, 400, payload)

    def test_provider_normalization_and_unknown_provider_rejected(self) -> None:
        self.assertEqual(self.put_decision(decision_provider="jev")["decision_provider"], "jev-openrouter")
        for alias in ("typesafe", "typesafe-jev", "systemone", "jev-direct"):
            with self.subTest(alias=alias):
                self.assertEqual(self.put_decision(decision_provider=alias)["decision_provider"], "jev-typesafe")
        self.assertEqual(self.put_decision(decision_provider="local")["decision_provider"], "local-ollama")
        self.assertEqual(self.put_decision(decision_provider="ollama")["decision_provider"], "local-ollama")
        for alias in ("ollaya", "laya", "local-laya", "decima", "largha", "local-decision"):
            with self.subTest(alias=alias):
                self.assertEqual(self.put_decision(decision_provider=alias)["decision_provider"], "local-ollaya")
        self.assertEqual(self.put_decision(decision_provider="ocx")["decision_provider"], "ocx-proxy")
        for bad in ("totally-made-up", "gpt-5-router; rm -rf /"):
            with self.subTest(provider=bad):
                status, payload = self.request("PUT", "/api/hubbot/config", {"decision_provider": bad})
                self.assertEqual(status, 400, payload)

    def test_decision_base_url_ssrf_rules(self) -> None:
        # Always rejected: cloud metadata / link-local / non-http(s).
        for bad in (
            "http://169.254.169.254/latest/meta-data",
            "http://169.254.170.2/v2/credentials",
            "http://[fe80::1]/v1",
            "http://0.0.0.0/v1",
            "http://metadata.google.internal/computeMetadata/v1",
            "file:///etc/passwd",
            "ftp://example.com/v1",
            "javascript:alert(1)",
        ):
            with self.subTest(url=bad):
                status, payload = self.request(
                    "PUT",
                    "/api/hubbot/config",
                    {"decision_provider": "local-ollama", "decision_base_url": bad},
                )
                self.assertEqual(status, 400, payload)

        # Loopback + private LAN are allowed for local providers.
        for provider, url in (
            ("local-ollama", "http://127.0.0.1:11434/v1/systemone"),
            ("local-ollama", "http://127.0.0.1:11434/v1"),
            ("local-ollama", "http://localhost:11434/v1"),
            ("local-ollama", "http://192.168.0.10:11434/v1"),
            ("local-ollaya", "http://127.0.0.1:11435/v1/systemone"),
            ("local-ollaya", "http://192.168.0.10:11435/v1/systemone"),
            ("ocx-proxy", "http://127.0.0.1:8080/v1"),
        ):
            with self.subTest(provider=provider, url=url):
                config = self.put_decision(decision_provider=provider, decision_base_url=url)
                self.assertEqual(config["decision_base_url"], url)

        # Loopback is always acceptable, even for a cloud provider...
        config = self.put_decision(
            decision_provider="jev-openrouter",
            decision_base_url="http://127.0.0.1:6443/v1/",
        )
        self.assertEqual(config["decision_base_url"], "http://127.0.0.1:6443/v1")
        # ...but a private LAN address without `allow_private_http` is not.
        status, payload = self.request(
            "PUT",
            "/api/hubbot/config",
            {"decision_provider": "jev-openrouter", "decision_base_url": "http://192.168.0.10/v1"},
        )
        self.assertEqual(status, 400, payload)

    def test_delete_config_resets_decision_fields(self) -> None:
        self.put_decision(
            decision_mode="on",
            decision_provider="openai-nano",
            decision_model="gpt-5-nano",
            decision_api_key=DECISION_SECRET,
            decision_confidence_threshold=0.9,
        )
        status, payload = self.request("DELETE", "/api/hubbot/config")
        self.assertEqual(status, 200, payload)
        config = payload["config"]
        self.assertEqual(config["decision_mode"], "off")
        self.assertFalse(config["decision_enabled"])
        self.assertEqual(config["decision_provider"], "none")
        self.assertEqual(config["decision_model"], "")
        self.assertEqual(config["decision_api_key_hint"], "")
        self.assertEqual(config["decision_confidence_threshold"], 0.7)


# ---------------------------------------------------------------------------
# 3. Tier-0 local skip
# ---------------------------------------------------------------------------


class Tier0LocalSkipTests(HubBotDecisionTestCase):
    def test_slash_command_logs_local_skip_with_zero_decision_calls(self) -> None:
        decider = self.start_mock(responses=[_openai_decision()] * 4)
        self.put_decision(
            decision_mode="on",
            decision_provider="custom-openai",
            decision_base_url=decider.base_url,
            decision_model="router-mini",
        )
        self.create_peer("pickle")
        human = self.create_peer("ceo", role="human")
        reply = self.ask_hubbot(human, "/status")
        self.assertIn("봇 현황", reply["text"])
        self.assertEqual(decider.requests, [])
        stats = _wait_for(
            lambda: (self.decision_stats()["stats"]["local_skips"] >= 1) and self.decision_stats()["stats"],
            description="local_skip telemetry",
        )
        self.assertEqual(stats["total_calls"], 0)
        self.assertEqual(stats["shadow_calls"], 0)
        rows = _sqlite_rows(self.db_path)
        self.assertTrue(rows)
        self.assertEqual(rows[-1]["verdict"], "local_skip")
        self.assertEqual(rows[-1]["latency_ms"], 0)

    def test_non_anchored_slash_text_is_not_a_local_skip(self) -> None:
        decider = self.start_mock(responses=[_openai_decision(intent="free_chat", local_prob=0.6)] * 4)
        self.put_decision(
            decision_mode="shadow",
            decision_provider="custom-openai",
            decision_base_url=decider.base_url,
        )
        human = self.create_peer("ceo", role="human")
        self.ask_hubbot(human, "그거 /status 뒤에 붙여줘")
        _wait_for(lambda: decider.requests, description="decision call for non-anchored slash text")
        stats = _wait_for(
            lambda: self.decision_stats()["stats"]["local_skips"] >= 0 and self.decision_stats()["stats"],
            description="decision stats",
        )
        self.assertEqual(stats["local_skips"], 0)


# ---------------------------------------------------------------------------
# 4. Shadow mode
# ---------------------------------------------------------------------------


class ShadowModeTests(HubBotDecisionTestCase):
    def test_shadow_records_telemetry_and_never_alters_the_reply(self) -> None:
        decider = self.start_mock(responses=[_openai_decision(local_prob=0.95)] * 6)
        self.put_decision(
            decision_mode="shadow",
            decision_provider="custom-openai",
            decision_base_url=decider.base_url,
            decision_model="router-mini",
            decision_api_key=DECISION_SECRET,
        )
        self.create_peer("pickle")
        human = self.create_peer("ceo", role="human")
        user_text = "봇 현황 보여줘"
        reply = self.ask_hubbot(human, user_text)

        # Shadow mode: the reply is the exact normal Stage-1 reply.
        self.assertIn("📊 **봇 현황**", reply["text"])
        self.assertNotIn("디시전", reply["text"])
        self.assertNotIn("⚠️", reply["text"])

        self.assertTrue(decider.requests)
        self.assertTrue(decider.requests[0]["path"].endswith("/chat/completions"))

        stats = _wait_for(
            lambda: (self.decision_stats()["stats"]["shadow_calls"] >= 1) and self.decision_stats()["stats"],
            description="shadow telemetry",
        )
        self.assertGreaterEqual(stats["shadow_calls"], 1)
        self.assertEqual(stats["fast_path_hits"], 0)
        self.assertEqual(stats["compressed_llm_hits"], 0)

        recent = self.decision_stats()["recent"]
        self.assertTrue(recent)
        self.assertNotIn("input_hash", recent[0])
        self.assertEqual(recent[0]["mode"], "shadow")
        self.assertEqual(recent[0]["intent"], "find_status")

        # Privacy: only a SHA-256 hash of the input is stored, never the text/key.
        rows = _sqlite_rows(self.db_path)
        self.assertTrue(rows)
        for row in rows:
            self.assertEqual(len(row["input_hash"]), 64)
            int(row["input_hash"], 16)
        dumped = json.dumps(rows, ensure_ascii=False)
        self.assertNotIn(user_text, dumped)
        self.assertNotIn(DECISION_SECRET, dumped)


# ---------------------------------------------------------------------------
# 5. Active mode: probe, adapters, fast path, silent fallback
# ---------------------------------------------------------------------------


class ActiveModeDecisionTests(HubBotDecisionTestCase):
    def _configure_custom(self, decider: MockLLMServer, **extra: Any) -> None:
        self.put_decision(
            decision_mode="on",
            decision_provider="custom-openai",
            decision_base_url=decider.base_url,
            decision_model="router-mini",
            **extra,
        )

    def test_decision_test_probe_returns_code_side_verdict(self) -> None:
        decider = self.start_mock(responses=[_openai_decision(local_prob=0.92)] * 4)
        self._configure_custom(decider)
        for path in ("/api/hubbot/decision/test", "/hubbot/decision/test"):
            with self.subTest(path=path):
                status, payload = self.request("POST", path, {})
                self.assertEqual(status, 200, payload)
                self.assertTrue(payload["ok"], payload)
                self.assertEqual(payload["provider"], "custom-openai")
                self.assertEqual(payload["api_style"], "openai_json")
                self.assertEqual(payload["intent"], "find_status")
                self.assertAlmostEqual(payload["local_prob"], 0.92, places=3)
                self.assertEqual(payload["verdict"], "fast_path")
                self.assertIsInstance(payload["latency_ms"], int)
                self.assertIn("message", payload)
        self.assertEqual(len(decider.requests), 2)
        self.assertTrue(decider.requests[0]["path"].endswith("/chat/completions"))

    def test_decision_test_empty_chunked_post_never_500(self) -> None:
        decider = self.start_mock(responses=[_openai_decision()] * 4)
        self._configure_custom(decider)
        for path in ("/hubbot/decision/test", "/api/hubbot/decision/test"):
            with self.subTest(path=path):
                status, raw = self.raw_post(path)
                self.assertNotIn(status, (400, 500), f"{path} -> {status} {raw[:200]!r}")
                self.assertEqual(status, 200, f"{path} -> {status} {raw[:200]!r}")
                body = json.loads(raw.decode("utf-8"))
                self.assertIn("verdict", body)
                self.assertIsInstance(body["ok"], bool)
        status, raw = self.raw_post("/api/hubbot/decision/test", body=b"null", chunked=False)
        self.assertEqual(status, 200, raw[:200])
        status, raw = self.raw_post("/api/hubbot/decision/test", body=b"{not-json", chunked=False)
        self.assertEqual(status, 200, raw[:200])

    def test_decision_routes_require_auth_on_client_direct_alias(self) -> None:
        for method, path, body in (
            ("GET", "/hubbot/decision/stats", None),
            ("GET", "/hubbot/decision/local-status", None),
            ("POST", "/hubbot/decision/test", {}),
            ("POST", "/hubbot/decision/local-install", {}),
        ):
            with self.subTest(method=method, path=path):
                status, payload = self.request(method, path, body, token=None)
                self.assertEqual(status, 401, payload)
                self.assertEqual(payload.get("error"), "unauthorized")

    def test_active_fast_path_find_status_uses_zero_main_llm_calls(self) -> None:
        main = self.start_mock()  # would answer "확인했습니다. 처리 완료했습니다."
        decider = self.start_mock(responses=[_openai_decision(local_prob=0.95)] * 6)
        status, payload = self.request(
            "PUT",
            "/api/hubbot/config",
            {
                "provider": "openai",
                "api_key": "sk-main-brain-key-123456",
                "base_url": main.base_url,
                "model": "gpt-4.1-mini",
            },
        )
        self.assertEqual(status, 200, payload)
        self.assertEqual(payload["config"]["mode"], "autonomous")
        self._configure_custom(decider)
        self.create_peer("pickle")
        human = self.create_peer("ceo", role="human")

        reply = self.ask_hubbot(human, PROBE_TEXT)
        self.assertIn("봇 현황", reply["text"])
        self.assertIn("pickle", reply["text"])
        self.assertEqual(main.requests, [])

        stats = _wait_for(
            lambda: (self.decision_stats()["stats"]["fast_path_hits"] >= 1) and self.decision_stats()["stats"],
            description="fast_path telemetry",
        )
        self.assertGreaterEqual(stats["fast_path_hits"], 1)
        self.assertGreater(stats["estimated_tokens_saved"], 0)
        self.assertGreaterEqual(stats["total_calls"], 1)
        # `on`-mode turns are always accounted for explicitly.
        self.assertGreaterEqual(stats["on_calls"], 1)
        recent = self.decision_stats()["recent"]
        self.assertTrue(any(row.get("mode") == "on" for row in recent), recent)

    def test_jev_decisions_openrouter_adapter_is_header_only(self) -> None:
        decider = self.start_mock(responses=[_jev_answers()] * 4)
        self.put_decision(
            decision_mode="on",
            decision_provider="jev-openrouter",
            decision_base_url=decider.base_url,
            decision_api_key=DECISION_SECRET,
        )
        status, payload = self.request("POST", "/hubbot/decision/test", {})
        self.assertEqual(status, 200, payload)
        self.assertTrue(payload["ok"], payload)
        self.assertEqual(payload["api_style"], "decisions_openrouter")
        self.assertEqual(payload["intent"], "find_status")
        self.assertAlmostEqual(payload["local_prob"], 0.93, places=3)
        self.assertEqual(payload["verdict"], "fast_path")

        request = decider.requests[0]
        self.assertNotIn("?", request["path"])
        self.assertNotIn(DECISION_SECRET, request["path"])
        self.assertEqual(request["headers"].get("authorization"), f"Bearer {DECISION_SECRET}")
        body = request["body"]
        self.assertEqual(body["model"], "typesafe/jev-1.14")
        self.assertIn(PROBE_TEXT, body["state"])
        self.assertEqual(body["questions"]["intent"]["type"], "choice")
        self.assertEqual(body["questions"]["can_answer_locally"]["type"], "noul")
        self.assertTrue(body["questions"]["intent"]["instructions"])
        intent_criteria = body["questions"]["intent"]["criteria"]
        self.assertIsInstance(intent_criteria, dict)
        self.assertEqual(set(intent_criteria), INTENT_LABELS)
        self.assertTrue(all(isinstance(value, str) and value for value in intent_criteria.values()))
        noul_criteria = body["questions"]["can_answer_locally"]["criteria"]
        self.assertIsInstance(noul_criteria, dict)
        self.assertEqual(set(noul_criteria), {"true", "false"})

    def test_typesafe_direct_jev_adapter_is_header_only(self) -> None:
        decider = self.start_mock(responses=[_jev_answers(noul=0.91)] * 4)
        self.put_decision(
            decision_mode="on",
            decision_provider="jev-typesafe",
            decision_base_url=decider.base_url,
            decision_api_key=DECISION_SECRET,
        )
        status, payload = self.request("POST", "/hubbot/decision/test", {})
        self.assertEqual(status, 200, payload)
        self.assertTrue(payload["ok"], payload)
        self.assertEqual(payload["api_style"], "decisions_openrouter")
        self.assertEqual(payload["intent"], "find_status")
        self.assertAlmostEqual(payload["local_prob"], 0.91, places=3)
        self.assertEqual(payload["verdict"], "fast_path")

        request = decider.requests[0]
        self.assertNotIn("?", request["path"])
        self.assertEqual(request["headers"].get("authorization"), f"Bearer {DECISION_SECRET}")
        body = request["body"]
        # Provider default model when the request does not override it.
        self.assertEqual(body["model"], "jev-1.13.0")
        self.assertIn(PROBE_TEXT, body["state"])
        intent_criteria = body["questions"]["intent"]["criteria"]
        self.assertIsInstance(intent_criteria, dict)
        self.assertEqual(set(intent_criteria), INTENT_LABELS)
        noul_criteria = body["questions"]["can_answer_locally"]["criteria"]
        self.assertIsInstance(noul_criteria, dict)
        self.assertEqual(set(noul_criteria), {"true", "false"})

    def test_google_decision_adapter_uses_answers_and_results(self) -> None:
        decider = self.start_mock(responses=[_jev_answers(noul=0.88), _google_results(noul=0.86)])
        self.put_decision(
            decision_mode="on",
            decision_provider="google-decision",
            decision_base_url=decider.base_url,
            decision_api_key="goog-decision-key-123456",
        )
        status, payload = self.request("POST", "/api/hubbot/decision/test", {})
        self.assertEqual(status, 200, payload)
        self.assertTrue(payload["ok"], payload)
        self.assertEqual(payload["api_style"], "decisions_google")
        self.assertAlmostEqual(payload["local_prob"], 0.88, places=3)

        status, payload = self.request("POST", "/api/hubbot/decision/test", {})
        self.assertEqual(status, 200, payload)
        self.assertTrue(payload["ok"], payload)
        self.assertAlmostEqual(payload["local_prob"], 0.86, places=3)

        first = decider.requests[0]
        self.assertNotIn("?", first["path"])
        self.assertEqual(first["headers"].get("x-goog-api-key"), "goog-decision-key-123456")
        self.assertNotIn("authorization", first["headers"])
        body = first["body"]
        self.assertEqual(body["model"], "gemini-decision-1")
        self.assertIn(PROBE_TEXT, body["input"])
        self.assertEqual(body["questions"]["intent"]["type"], "choice")
        intent_criteria = body["questions"]["intent"]["criteria"]
        self.assertIsInstance(intent_criteria, dict)
        self.assertEqual(set(intent_criteria), INTENT_LABELS)
        self.assertTrue(all(isinstance(value, str) and value for value in intent_criteria.values()))
        noul_criteria = body["questions"]["can_answer_locally"]["criteria"]
        self.assertIsInstance(noul_criteria, dict)
        self.assertEqual(set(noul_criteria), {"true_description", "false_description"})
        self.assertNotIn("true", noul_criteria)
        self.assertNotIn("false", noul_criteria)

    def test_anthropic_adapter_uses_messages_api(self) -> None:
        anthropic = self.start_mock(
            responses=[{"content": [{"type": "text", "text": json.dumps({"intent": "bot_status", "local_prob": 0.8})}]}]
        )
        self.put_decision(
            decision_mode="on",
            decision_provider="anthropic-haiku",
            decision_base_url=anthropic.base_url,
            decision_api_key="sk-ant-haiku-key-123456",
        )
        status, payload = self.request("POST", "/api/hubbot/decision/test", {})
        self.assertEqual(status, 200, payload)
        self.assertTrue(payload["ok"], payload)
        self.assertEqual(payload["api_style"], "anthropic_json")
        self.assertEqual(payload["intent"], "bot_status")
        first = anthropic.requests[0]
        self.assertTrue(first["path"].endswith("/messages"))
        self.assertEqual(first["headers"].get("x-api-key"), "sk-ant-haiku-key-123456")
        self.assertEqual(first["headers"].get("anthropic-version"), "2023-06-01")

    def test_local_systemone_adapters_are_keyless_with_zero_output_tokens(self) -> None:
        # Ollaya's exact live `/v1/systemone` response shape.
        ollaya_response = {
            "model": "laya:multilingual",
            "answers": {
                "intent": {"type": "choice", "choice": "bot_status", "confidence": 0.9976},
                "can_answer_locally": {"type": "noul", "noul": 0.8774},
            },
            "usage": {"input_tokens": 120, "output_tokens": 0},
        }
        runtimes = (
            ("local-ollaya", ollaya_response, "laya:multilingual", "bot_status", 0.8774),
            ("local-ollama", _jev_answers(noul=0.93), "tev1:0.8b", "find_status", 0.93),
        )
        for provider, response, model, intent, local_prob in runtimes:
            with self.subTest(provider=provider):
                runtime = self.start_mock(responses=[response] * 4)
                self.put_decision(
                    decision_mode="on",
                    decision_provider=provider,
                    decision_base_url=f"{runtime.base_url}/v1/systemone",
                )
                status, payload = self.request("POST", "/api/hubbot/decision/test", {})
                self.assertEqual(status, 200, payload)
                self.assertTrue(payload["ok"], payload)
                self.assertEqual(payload["api_style"], "decisions_openrouter")
                self.assertEqual(payload["provider"], provider)
                self.assertEqual(payload["model"], model)
                self.assertEqual(payload["intent"], intent)
                self.assertAlmostEqual(payload["local_prob"], local_prob, places=3)
                self.assertEqual(payload["verdict"], "fast_path")

                request = runtime.requests[0]
                self.assertEqual(request["path"], "/v1/systemone")
                # Keyless local runtimes never receive `Authorization: Bearer `.
                self.assertNotIn("authorization", request["headers"])
                body = request["body"]
                self.assertEqual(body["model"], model)
                self.assertIn(PROBE_TEXT, body["state"])
                self.assertEqual(body["questions"]["intent"]["type"], "choice")
                self.assertEqual(body["questions"]["can_answer_locally"]["type"], "noul")
                criteria = body["questions"]["intent"]["criteria"]
                self.assertEqual(set(criteria), INTENT_LABELS)

    def test_low_prob_and_unsure_abstain_silently(self) -> None:
        decider = self.start_mock(
            responses=[
                _openai_decision(intent="find_status", local_prob=0.2),
                _openai_decision(intent="unsure", local_prob=0.9),
            ]
            * 3
        )
        self._configure_custom(decider)
        human = self.create_peer("ceo", role="human")
        for text in (PROBE_TEXT, "오늘 좀 어때?"):
            with self.subTest(text=text):
                reply = self.ask_hubbot(human, text)
                self.assertNotIn("⚠️", reply["text"])
                self.assertTrue(reply["text"].strip())
        stats = _wait_for(
            lambda: (self.decision_stats()["stats"]["abstains"] >= 1) and self.decision_stats()["stats"],
            description="abstain telemetry",
        )
        self.assertGreaterEqual(stats["abstains"], 1)
        self.assertEqual(stats["fast_path_hits"], 0)

    def test_unreachable_decision_endpoint_falls_back_with_zero_errors(self) -> None:
        dead_port = _free_port()
        self.put_decision(
            decision_mode="on",
            decision_provider="custom-openai",
            decision_base_url=f"http://127.0.0.1:{dead_port}",
            decision_model="router-mini",
        )
        human = self.create_peer("ceo", role="human")
        reply = self.ask_hubbot(human, PROBE_TEXT)
        self.assertNotIn("⚠️", reply["text"])
        self.assertTrue(reply["text"].strip())
        stats = _wait_for(
            lambda: (self.decision_stats()["stats"]["fallbacks"] >= 1) and self.decision_stats()["stats"],
            description="fallback telemetry",
        )
        self.assertGreaterEqual(stats["fallbacks"], 1)
        recent = self.decision_stats()["recent"]
        self.assertTrue(recent[0]["error_code"])

    def test_compressed_llm_path_feeds_filtered_context_to_main_llm(self) -> None:
        main = self.start_mock(responses=[hub_broker._openai_text("압축된 컨텍스트로 답변합니다.")] * 2)
        decider = self.start_mock(responses=[_openai_decision(intent="free_chat", local_prob=0.55)] * 4)
        status, payload = self.request(
            "PUT",
            "/api/hubbot/config",
            {
                "provider": "openai",
                "api_key": "sk-main-brain-key-123456",
                "base_url": main.base_url,
                "model": "gpt-4.1-mini",
            },
        )
        self.assertEqual(status, 200, payload)
        self._configure_custom(decider)
        human = self.create_peer("ceo", role="human")
        reply = self.ask_hubbot(human, "이번 주 분위기 어때?")
        self.assertIn("압축된 컨텍스트로 답변합니다.", reply["text"])
        self.assertTrue(main.requests)
        system_prompt = main.requests[0]["body"]["messages"][0]["content"]
        self.assertIn("디시전 모델 컨텍스트", system_prompt)
        self.assertIn("[fleet]", system_prompt)
        # free_chat keeps only the compact fleet block (compression actually happens).
        self.assertNotIn("[approvals]", system_prompt)
        stats = _wait_for(
            lambda: (self.decision_stats()["stats"]["compressed_llm_hits"] >= 1) and self.decision_stats()["stats"],
            description="compressed_llm telemetry",
        )
        self.assertGreaterEqual(stats["compressed_llm_hits"], 1)
        self.assertGreater(stats["estimated_tokens_saved"], 0)

    def test_compressed_context_keeps_peer_block_for_bot_questions(self) -> None:
        main = self.start_mock(responses=[hub_broker._openai_text("담당 봇은 헌터입니다.")] * 2)
        decider = self.start_mock(responses=[_openai_decision(intent="free_chat", local_prob=0.55)] * 4)
        status, payload = self.request(
            "PUT",
            "/api/hubbot/config",
            {
                "provider": "openai",
                "api_key": "sk-main-brain-key-123456",
                "base_url": main.base_url,
                "model": "gpt-4.1-mini",
            },
        )
        self.assertEqual(status, 200, payload)
        self._configure_custom(decider)
        human = self.create_peer("ceo", role="human")
        fleet = self.host_fleet()
        reply = self.ask_hubbot(human, "담당 봇 목록 보여줘")
        self.assertIn("헌터", reply["text"])
        system_prompt = main.requests[0]["body"]["messages"][0]["content"]
        # A bot question keeps the (compressed) peer section, with the fleet split
        # into agent bots vs host environments and display names only.
        self.assertIn("[peers]", system_prompt)
        self.assertIn("[실제 에이전트 봇 목록 (업무 배정·대화 가능)]", system_prompt)
        self.assertIn("[서버·호스트 환경 목록 (모니터링·복구 전용 — 업무 배정 절대 금지)]", system_prompt)
        self.assertIn("헌터", system_prompt)
        self.assertNotIn("OpenBot-Mac-agent-e7d1e4c4", system_prompt)
        self.assertIn(fleet["hunter"], system_prompt)


# ---------------------------------------------------------------------------
# 6. Approval-gated local Ollama install (fail-closed)
# ---------------------------------------------------------------------------


class LocalInstallGateTests(HubBotDecisionTestCase):
    env_overrides = {
        "HUBBOT_OLLAYA_PROBE_MOCK": OLLAYA_PROBE_MOCK,
        "HUBBOT_OLLAMA_PROBE_MOCK": OLLAMA_PROBE_MOCK,
        "HUBBOT_OLLAMA_INSTALL_MOCK": "ok",
    }

    def test_local_status_reports_mock_ollama_and_recommended_models(self) -> None:
        for path in ("/api/hubbot/decision/local-status", "/hubbot/decision/local-status"):
            with self.subTest(path=path):
                status, payload = self.request("GET", path)
                self.assertEqual(status, 200, payload)
                self.assertTrue(payload["ok"])
                # Default provider stays `local-ollama` for backward compatibility.
                self.assertEqual(payload["provider"], "local-ollama")
                self.assertEqual(payload["runtime"], "ollama")
                self.assertTrue(payload["runtime_installed"])
                self.assertTrue(payload["runtime_running"])
                self.assertTrue(payload["ollama_installed"])
                self.assertTrue(payload["ollama_running"])
                self.assertIn("tev1:0.8b", payload["installed_models"])
                self.assertEqual([item["id"] for item in payload["recommended_models"]], OLLAMA_ALLOWLIST)
                installed = {item["id"]: item["installed"] for item in payload["recommended_models"]}
                self.assertTrue(installed["tev1:0.8b"])
                self.assertTrue(installed["d1-omni"])
                self.assertFalse(installed["nimble"])
                for item in payload["recommended_models"]:
                    self.assertIn("label", item)
                    self.assertIn("size_hint", item)

    def test_local_status_provider_query_selects_the_ollaya_runtime(self) -> None:
        cases = (
            ("/api/hubbot/decision/local-status?provider=local-ollaya", "local-ollaya"),
            ("/hubbot/decision/local-status?provider=ollaya", "local-ollaya"),
            ("/api/hubbot/decision/local-status?provider=Local-Ollaya", "local-ollaya"),
        )
        for path, expected in cases:
            with self.subTest(path=path):
                status, payload = self.request("GET", path)
                self.assertEqual(status, 200, payload)
                self.assertEqual(payload["provider"], expected)
                self.assertEqual(payload["runtime"], "ollaya")
                self.assertTrue(payload["runtime_installed"])
                self.assertTrue(payload["runtime_running"])
                # Legacy keys mirror the runtime-aware keys for every provider.
                self.assertEqual(payload["ollama_installed"], payload["runtime_installed"])
                self.assertEqual(payload["ollama_running"], payload["runtime_running"])
                self.assertEqual([item["id"] for item in payload["recommended_models"]], OLLAYA_ALLOWLIST)
                installed = {item["id"]: item["installed"] for item in payload["recommended_models"]}
                # `largha:latest` in the runtime matches the allowlisted `largha`.
                self.assertTrue(installed["largha"])
                self.assertTrue(installed["laya:multilingual"])
                self.assertFalse(installed["clef"])

    def test_local_status_rejects_unknown_non_local_providers(self) -> None:
        for provider in ("jev-openrouter", "openai-nano", "totally-made-up", "custom-openai"):
            with self.subTest(provider=provider):
                status, payload = self.request(
                    "GET", f"/api/hubbot/decision/local-status?provider={provider}"
                )
                self.assertEqual(status, 400, payload)

    def test_install_requires_explicit_boolean_confirmation(self) -> None:
        for provider, model in (("local-ollaya", "laya:multilingual"), ("local-ollama", "tev1:0.8b")):
            for body in (
                {},
                {"model": model},
                {"provider": provider, "model": model, "confirmed": False},
                {"provider": provider, "model": model, "confirmed": "true"},
                {"provider": provider, "model": model, "confirmed": 1},
                {"provider": provider, "model": model, "confirmed": None},
            ):
                with self.subTest(provider=provider, body=body):
                    for path in ("/api/hubbot/decision/local-install", "/hubbot/decision/local-install"):
                        status, payload = self.request("POST", path, body)
                        self.assertEqual(status, 400, payload)
                        self.assertFalse(payload["ok"])
                        self.assertEqual(payload["error"], "confirmation_required")
                        self.assertIn("confirmed: true", payload["message"])

    def test_install_rejects_non_allowlisted_models_before_spawning(self) -> None:
        cases = (
            (None, "qwen3:1.7b"),
            (None, "qwen3:4b"),
            (None, "gemma3:4b"),
            (None, "llama3.2:3b"),
            ("local-ollama", "qwen3:1.7b"),
            ("local-ollaya", "gemma3:4b"),
            # Provider/model cross-routing is rejected: a model only installs into
            # the runtime whose frozen allowlist owns it.
            ("local-ollaya", "tev1:0.8b"),
            ("local-ollama", "laya:multilingual"),
            # Non-local providers can never be an install target.
            ("jev-openrouter", "tev1:0.8b"),
            (None, "evil;rm -rf /"),
            (None, ""),
            (None, "ollama pull tev1:0.8b"),
            ("local-ollama", "tev1:0.8b --force"),
        )
        for provider, model in cases:
            body: dict[str, Any] = {"model": model, "confirmed": True}
            if provider is not None:
                body["provider"] = provider
            with self.subTest(provider=provider, model=model):
                status, payload = self.request("POST", "/api/hubbot/decision/local-install", body)
                self.assertEqual(status, 400, payload)
                self.assertFalse(payload["ok"])
                self.assertEqual(payload["error"], "unsupported_local_model")

    def test_install_allowlisted_models_succeeds_under_mock(self) -> None:
        for provider, model, status_path in (
            ("local-ollaya", "largha", "/api/hubbot/decision/local-status?provider=local-ollaya"),
            # Provider omitted: inferred from the owning frozen allowlist.
            (None, "laya:multilingual", "/api/hubbot/decision/local-status?provider=local-ollaya"),
            ("local-ollama", "pplx-decider:flash", "/api/hubbot/decision/local-status?provider=local-ollama"),
        ):
            body: dict[str, Any] = {"model": model, "confirmed": True}
            if provider is not None:
                body["provider"] = provider
            with self.subTest(provider=provider, model=model):
                status, payload = self.request("POST", "/api/hubbot/decision/local-install", body)
                self.assertEqual(status, 202, payload)
                self.assertTrue(payload["ok"])
                self.assertEqual(payload["model"], model)
                self.assertIn(payload["status"], ("running", "succeeded"))
                active = payload["active_install"]
                self.assertIsNotNone(active)
                self.assertEqual(active["provider"], provider or "local-ollaya")
                self.assertEqual(active["model"], model)
                for key in ("provider", "model", "status", "message", "started_at", "updated_at"):
                    self.assertIn(key, active)

                status, status_payload = self.request("GET", status_path)
                self.assertEqual(status, 200, status_payload)
                self.assertEqual(status_payload["active_install"]["provider"], provider or "local-ollaya")
                self.assertEqual(status_payload["active_install"]["model"], model)
                self.assertEqual(status_payload["active_install"]["status"], "succeeded")


class LocalStatusContainerModeTests(HubBotDecisionTestCase):
    """Container deployments (e.g. A1) have a reachable daemon but no host binary."""

    env_overrides = {
        "HUBBOT_OLLAYA_PROBE_MOCK": OLLAYA_CONTAINER_PROBE_MOCK,
        "HUBBOT_OLLAMA_PROBE_MOCK": NOT_INSTALLED_PROBE_MOCK,
        "HUBBOT_LOCAL_INSTALL_MOCK": "ok",
    }

    def test_running_container_runtime_implies_installed(self) -> None:
        status, payload = self.request("GET", "/api/hubbot/decision/local-status?provider=local-ollaya")
        self.assertEqual(status, 200, payload)
        self.assertTrue(payload["runtime_running"])
        # runtime_running => runtime_installed even without a host PATH binary.
        self.assertTrue(payload["runtime_installed"])
        self.assertTrue(payload["ollama_installed"])
        self.assertTrue(payload["ollama_running"])
        installed = {item["id"]: item["installed"] for item in payload["recommended_models"]}
        self.assertTrue(installed["largha"])
        self.assertFalse(installed["laya:multilingual"])

    def test_container_runtime_still_honours_the_install_gates(self) -> None:
        status, payload = self.request(
            "POST",
            "/api/hubbot/decision/local-install",
            {"provider": "local-ollaya", "model": "largha", "confirmed": True},
        )
        self.assertEqual(status, 202, payload)
        self.assertEqual(payload["active_install"]["provider"], "local-ollaya")
        self.assertEqual(payload["active_install"]["status"], "succeeded")

        status, payload = self.request(
            "POST",
            "/api/hubbot/decision/local-install",
            {"provider": "local-ollaya", "model": "largha", "confirmed": "yes"},
        )
        self.assertEqual(status, 400, payload)
        self.assertEqual(payload["error"], "confirmation_required")


class LocalInstallWithoutOllamaTests(HubBotDecisionTestCase):
    env_overrides = {
        "HUBBOT_OLLAYA_PROBE_MOCK": NOT_INSTALLED_PROBE_MOCK,
        "HUBBOT_OLLAMA_PROBE_MOCK": NOT_INSTALLED_PROBE_MOCK,
        "HUBBOT_OLLAMA_INSTALL_MOCK": "",
        "HUBBOT_LOCAL_INSTALL_MOCK": "",
    }

    def test_install_fails_closed_when_the_runtime_is_missing(self) -> None:
        for provider, model, error in (
            ("local-ollama", "tev1:0.8b", "ollama_not_installed"),
            ("local-ollaya", "laya:multilingual", "ollaya_not_installed"),
        ):
            with self.subTest(provider=provider):
                status, payload = self.request(
                    "GET", f"/api/hubbot/decision/local-status?provider={provider}"
                )
                self.assertEqual(status, 200, payload)
                self.assertFalse(payload["runtime_installed"])
                self.assertFalse(payload["runtime_running"])
                self.assertFalse(payload["ollama_installed"])
                self.assertEqual(payload["installed_models"], [])

                status, payload = self.request(
                    "POST",
                    "/api/hubbot/decision/local-install",
                    {"provider": provider, "model": model, "confirmed": True},
                )
                self.assertEqual(status, 400, payload)
                self.assertFalse(payload["ok"])
                self.assertEqual(payload["error"], error)


# ---------------------------------------------------------------------------
# Module-level contracts (run directly through bun)
# ---------------------------------------------------------------------------

BUN_CONTRACT_SCRIPT = r"""
import {
  HUBBOT_DECISION_PROVIDERS,
  buildDecisionEvent,
  buildHubBotDecisionContext,
  clampDecisionTimeout,
  clipDecisionError,
  computeHubBotDecisionVerdict,
  estimateDecisionTokensSaved,
  evaluateTier0LocalSkip,
  filterHubBotContextByDecision,
  hashDecisionInput,
  normalizeDecisionProviderId,
  parseDecisionSlashCommand,
  publicHubBotDecisionProviders,
  resolveEffectiveDecisionMode,
} from "./hubbot_decision.ts";

const out = {};
out.providerIds = HUBBOT_DECISION_PROVIDERS.map((p) => p.id);
out.slash = parseDecisionSlashCommand("/status 지금");
out.slashNested = parseDecisionSlashCommand("please /status");
out.skip = evaluateTier0LocalSkip("/triage", { peers: [] });
out.mutating = evaluateTier0LocalSkip("설정을 삭제해줘", { peers: [{ id: "pickle", alias: "피클" }] });
out.atPeer = evaluateTier0LocalSkip("@pickle 상태 알려줘", { peers: [{ id: "pickle", alias: "피클" }] });
out.namedPeer = evaluateTier0LocalSkip("피클 상태 알려줘", { peers: [{ id: "pickle", alias: "피클" }] });
out.verdictFast = computeHubBotDecisionVerdict({ ok: true, intent: "find_status", local_prob: 0.9 }, 0.7, null);
out.verdictFastGuarded = computeHubBotDecisionVerdict(
  { ok: true, intent: "find_status", local_prob: 0.9 }, 0.7,
  { explicitPeerTarget: "pickle", explicitMutatingAction: true, reasons: ["explicit_mutating_action"] },
);
out.verdictCompressed = computeHubBotDecisionVerdict({ ok: true, intent: "dispatch_task", local_prob: 0.9 }, 0.7, null);
out.verdictCompressedLow = computeHubBotDecisionVerdict({ ok: true, intent: "triage_clean", local_prob: 0.5 }, 0.7, null);
out.verdictAbstain = computeHubBotDecisionVerdict({ ok: true, intent: "find_status", local_prob: 0.2 }, 0.7, null);
out.verdictError = computeHubBotDecisionVerdict({ ok: false, intent: "find_status", local_prob: 0.9 }, 0.7, null);
out.verdictUnsure = computeHubBotDecisionVerdict({ ok: true, intent: "unsure", local_prob: 0.99 }, 0.7, null);
out.verdictClampedLow = computeHubBotDecisionVerdict({ ok: true, intent: "find_status", local_prob: -5 }, 0.7, null);
const fullContext = buildHubBotDecisionContext({ fleet: "FLEET", peers: "PEERS", tasks: "TASKS", approvals: "APPROVALS" });
out.filteredFind = filterHubBotContextByDecision(fullContext, "find_status", null);
out.filteredFree = filterHubBotContextByDecision(fullContext, "free_chat", null);
out.filteredGuard = filterHubBotContextByDecision(fullContext, "free_chat", { explicitPeerTarget: "pickle", explicitMutatingAction: false, reasons: [] });
out.tokensSaved = estimateDecisionTokensSaved(1000, 200);
out.tokensNeverNegative = estimateDecisionTokensSaved(10, 400);
out.redacted = clipDecisionError("Bearer sk-abcdefgh12345678 " + "x".repeat(400), []);
out.redactedExtra = clipDecisionError("secret-key-material-abcdef " + "y".repeat(400), ["secret-key-material-abcdef"]);
const event = buildDecisionEvent({
  request_id: "dec_test", mode: "shadow", provider: "jev-openrouter", model: "typesafe/jev-1.14",
  api_style: "decisions_openrouter", intent: "find_status", verdict: "fast_path", local_prob: 0.9,
  confidence: 0.8, latency_ms: 12, estimated_tokens_saved: 30, user_text: "비밀 사용자 메시지",
});
out.eventKeys = Object.keys(event).sort();
out.eventHasText = JSON.stringify(event).includes("비밀 사용자 메시지");
out.eventHashLength = event.input_hash.length;
out.hashStable = hashDecisionInput("abc") === hashDecisionInput("abc");
out.hashDiffers = hashDecisionInput("abc") !== hashDecisionInput("abd");
out.modeOn = resolveEffectiveDecisionMode({ decision_mode: "on", decision_provider: "custom-openai" });
out.modeOff = resolveEffectiveDecisionMode({ decision_mode: "off", decision_provider: "custom-openai" });
out.modeNoProvider = resolveEffectiveDecisionMode({ decision_mode: "on", decision_provider: "none" });
out.modeNeedsKey = resolveEffectiveDecisionMode({ decision_mode: "on", decision_provider: "openai-nano", decision_api_key: "" });
out.modeThrows = resolveEffectiveDecisionMode(null);
const fleetPeers = [
  { id: "host-mac", alias: "OpenBot-Mac", display_name: "OpenBot-Mac", kind: "openbot-host" },
  { id: "peer-hunter", alias: "OpenBot-Mac-agent-e7d1e4c4", display_name: "헌터", agent_name: "헌터", host_name: "OpenBot-Mac" },
  { id: "peer-assistant", alias: "OpenBot-Mac-agent-b2c3d4e5", display_name: "비서", agent_name: "비서", host_name: "OpenBot-Mac" },
];
out.atDisplayName = evaluateTier0LocalSkip("@헌터 상태 알려줘", { peers: fleetPeers });
out.namedDisplayName = evaluateTier0LocalSkip("비서 지금 뭐 해?", { peers: fleetPeers });
out.namedAgentName = evaluateTier0LocalSkip("헌터 상태", { peers: [{ id: "peer-hunter", alias: "OpenBot-Mac-agent-e7d1e4c4", agent_name: "헌터" }] });
out.namedHostName = evaluateTier0LocalSkip("OpenBot-Mac 상태", { peers: fleetPeers });
out.peerHint = evaluateTier0LocalSkip("봇 목록 보여줘", { peers: fleetPeers });
out.peerHintDefault = evaluateTier0LocalSkip("이번 주 분위기 어때?", { peers: fleetPeers });
out.filteredBotQuestion = filterHubBotContextByDecision(
  fullContext, "free_chat",
  { explicitPeerTarget: null, explicitMutatingAction: false, peerContextHint: true, reasons: ["peer_context_hint"] },
  "담당 봇이 누구야?",
);
out.filteredChatNoPeers = filterHubBotContextByDecision(
  fullContext, "free_chat",
  { explicitPeerTarget: null, explicitMutatingAction: false, peerContextHint: false, reasons: [] },
  "오늘 기분 어때?",
);
out.alias = normalizeDecisionProviderId("JEV");
out.aliasTypesafe = normalizeDecisionProviderId("typesafe");
out.aliasTypesafeJev = normalizeDecisionProviderId("typesafe-jev");
out.aliasSystemone = normalizeDecisionProviderId("systemone");
out.aliasJevDirect = normalizeDecisionProviderId("jev-direct");
out.aliasOllaya = normalizeDecisionProviderId("ollaya");
out.aliasLaya = normalizeDecisionProviderId("laya");
out.aliasLocalDecision = normalizeDecisionProviderId("local-decision");
out.aliasLocalOllama = normalizeDecisionProviderId("ollama");
out.localDecisionProviders = HUBBOT_DECISION_PROVIDERS
  .filter((p) => p.category === "local_decision")
  .map((p) => ({
    id: p.id,
    api_style: p.api_style,
    zero_output_tokens: p.zero_output_tokens,
    requires_api_key: p.requires_api_key,
    allow_private_http: p.allow_private_http,
    default_model: p.default_model,
    installable_models: p.installable_models,
  }));
out.publicProviders = publicHubBotDecisionProviders()
  .filter((p) => p.category === "local_decision")
  .map((p) => ({ id: p.id, installable_models: p.installable_models }));
out.timeoutClamp = [clampDecisionTimeout(1), clampDecisionTimeout(999999), clampDecisionTimeout(1200)];
console.log(JSON.stringify(out));
"""


class DecisionModuleContractTests(unittest.TestCase):
    """Runs the pure decision helpers through bun (no broker subprocess)."""

    @classmethod
    def setUpClass(cls) -> None:
        cls.tmp = tempfile.TemporaryDirectory()
        script = Path(cls.tmp.name) / "decision_contract.ts"
        module_path = json.dumps(str(REPO_ROOT / "hubbot_decision.ts"))
        script.write_text(
            BUN_CONTRACT_SCRIPT.replace('from "./hubbot_decision.ts"', f"from {module_path}"),
            encoding="utf-8",
        )
        result = subprocess.run(
            ["bun", str(script)],
            cwd=REPO_ROOT,
            capture_output=True,
            text=True,
            timeout=120,
        )
        if result.returncode != 0:
            raise AssertionError(f"bun contract script failed: {result.stderr[:2000]}")
        cls.out = json.loads(result.stdout.strip().splitlines()[-1])

    @classmethod
    def tearDownClass(cls) -> None:
        cls.tmp.cleanup()

    def test_catalog_ids(self) -> None:
        self.assertEqual(set(self.out["providerIds"]), EXPECTED_DECISION_PROVIDER_IDS)
        self.assertEqual(len(self.out["providerIds"]), 11)

    def test_local_decision_providers_are_systemone_and_allowlisted(self) -> None:
        by_id = {entry["id"]: entry for entry in self.out["localDecisionProviders"]}
        self.assertEqual(set(by_id), {"local-ollaya", "local-ollama"})
        expected = {
            "local-ollaya": ("laya:multilingual", OLLAYA_ALLOWLIST),
            "local-ollama": ("tev1:0.8b", OLLAMA_ALLOWLIST),
        }
        for provider, (default_model, allowlist) in expected.items():
            with self.subTest(provider=provider):
                entry = by_id[provider]
                self.assertEqual(entry["api_style"], "decisions_openrouter")
                self.assertTrue(entry["zero_output_tokens"])
                self.assertFalse(entry["requires_api_key"])
                self.assertTrue(entry["allow_private_http"])
                self.assertEqual(entry["default_model"], default_model)
                self.assertEqual(list(entry["installable_models"]), allowlist)
        # `installable_models` is exposed in the public catalog for both.
        public = {entry["id"]: entry["installable_models"] for entry in self.out["publicProviders"]}
        self.assertEqual(list(public["local-ollaya"]), OLLAYA_ALLOWLIST)
        self.assertEqual(list(public["local-ollama"]), OLLAMA_ALLOWLIST)

    def test_tier0_slash_and_guards(self) -> None:
        self.assertEqual(self.out["slash"], "status")
        self.assertEqual(self.out["slashNested"], "")
        self.assertTrue(self.out["skip"]["skip"])
        self.assertEqual(self.out["skip"]["reason"], "slash_command")
        self.assertTrue(self.out["mutating"]["hardGuards"]["explicitMutatingAction"])
        self.assertEqual(self.out["atPeer"]["hardGuards"]["explicitPeerTarget"], "pickle")
        self.assertEqual(self.out["namedPeer"]["hardGuards"]["explicitPeerTarget"], "pickle")
        self.assertFalse(self.out["namedPeer"]["skip"])

    def test_three_value_verdict(self) -> None:
        self.assertEqual(self.out["verdictFast"], "fast_path")
        self.assertEqual(self.out["verdictFastGuarded"], "insufficient_evidence")
        self.assertEqual(self.out["verdictCompressed"], "compressed_llm")
        self.assertEqual(self.out["verdictCompressedLow"], "compressed_llm")
        self.assertEqual(self.out["verdictAbstain"], "insufficient_evidence")
        self.assertEqual(self.out["verdictError"], "insufficient_evidence")
        self.assertEqual(self.out["verdictUnsure"], "insufficient_evidence")
        self.assertEqual(self.out["verdictClampedLow"], "insufficient_evidence")

    def test_context_filter_keeps_hard_guard_peer_section(self) -> None:
        self.assertIn("[fleet]", self.out["filteredFind"])
        self.assertNotIn("[approvals]", self.out["filteredFind"])
        self.assertEqual(self.out["filteredFree"].count("["), 2)
        self.assertIn("[peers]", self.out["filteredGuard"])
        self.assertGreater(self.out["tokensSaved"], 0)
        self.assertEqual(self.out["tokensNeverNegative"], 0)

    def test_redaction_happens_before_truncation(self) -> None:
        redacted = self.out["redacted"]
        self.assertEqual(len(redacted), 240)
        self.assertNotIn("sk-abcdefgh12345678", redacted)
        extra = self.out["redactedExtra"]
        self.assertEqual(len(extra), 240)
        self.assertNotIn("secret-key-material-abcdef", extra)

    def test_telemetry_event_never_contains_raw_text(self) -> None:
        self.assertEqual(
            self.out["eventKeys"],
            [
                "api_style",
                "confidence",
                "error_code",
                "estimated_tokens_saved",
                "input_hash",
                "intent",
                "latency_ms",
                "local_prob",
                "mode",
                "model",
                "provider",
                "request_id",
                "verdict",
            ],
        )
        self.assertFalse(self.out["eventHasText"])
        self.assertEqual(self.out["eventHashLength"], 64)
        self.assertTrue(self.out["hashStable"])
        self.assertTrue(self.out["hashDiffers"])

    def test_peer_candidates_match_display_names_and_hosts(self) -> None:
        self.assertEqual(self.out["atDisplayName"]["hardGuards"]["explicitPeerTarget"], "헌터")
        self.assertEqual(self.out["namedDisplayName"]["hardGuards"]["explicitPeerTarget"], "peer-assistant")
        self.assertEqual(self.out["namedAgentName"]["hardGuards"]["explicitPeerTarget"], "peer-hunter")
        self.assertEqual(self.out["namedHostName"]["hardGuards"]["explicitPeerTarget"], "host-mac")

    def test_bot_questions_always_keep_the_peer_context(self) -> None:
        self.assertTrue(self.out["peerHint"]["hardGuards"]["peerContextHint"])
        self.assertFalse(self.out["peerHintDefault"]["hardGuards"]["peerContextHint"])
        self.assertIn("[peers]", self.out["filteredBotQuestion"])
        self.assertNotIn("[peers]", self.out["filteredChatNoPeers"])

    def test_mode_resolution_is_fail_closed(self) -> None:
        self.assertEqual(self.out["modeOn"], "on")
        self.assertEqual(self.out["modeOff"], "off")
        self.assertEqual(self.out["modeNoProvider"], "off")
        self.assertEqual(self.out["modeNeedsKey"], "off")
        self.assertEqual(self.out["modeThrows"], "off")
        self.assertEqual(self.out["alias"], "jev-openrouter")
        self.assertEqual(self.out["aliasTypesafe"], "jev-typesafe")
        self.assertEqual(self.out["aliasTypesafeJev"], "jev-typesafe")
        self.assertEqual(self.out["aliasSystemone"], "jev-typesafe")
        self.assertEqual(self.out["aliasJevDirect"], "jev-typesafe")
        self.assertEqual(self.out["aliasOllaya"], "local-ollaya")
        self.assertEqual(self.out["aliasLaya"], "local-ollaya")
        self.assertEqual(self.out["aliasLocalDecision"], "local-ollaya")
        self.assertEqual(self.out["aliasLocalOllama"], "local-ollama")
        self.assertEqual(self.out["timeoutClamp"], [500, 15000, 1200])


class LocalProbeColdLoadTimeoutTests(HubBotDecisionTestCase):
    """`/decision/test` tolerates a cold local model load; chat routing stays snappy."""

    # Slower than the 3_500ms live-chat default, far under the 15_000ms probe cap.
    COLD_LOAD_DELAY = 3.9

    def _delayed(self, response: dict[str, Any]) -> DelayedDecisionMockServer:
        server = DelayedDecisionMockServer(response=response, delay=self.COLD_LOAD_DELAY)
        self.mock_servers.append(server)
        return server

    def test_local_probe_waits_for_cold_load_beyond_runtime_default(self) -> None:
        runtime = self._delayed(_jev_answers(noul=0.93))
        self.put_decision(
            decision_mode="on",
            decision_provider="local-ollaya",
            decision_base_url=f"{runtime.base_url}/v1/systemone",
        )
        started = time.monotonic()
        status, payload = self.request("POST", "/api/hubbot/decision/test", {})
        elapsed_ms = (time.monotonic() - started) * 1000
        self.assertEqual(status, 200, payload)
        self.assertTrue(payload["ok"], payload)
        self.assertEqual(payload["provider"], "local-ollaya")
        self.assertEqual(payload["api_style"], "decisions_openrouter")
        self.assertEqual(payload["intent"], "find_status")
        # Completing past the 3_500ms default proves the probe used the 15_000ms cap.
        self.assertGreaterEqual(elapsed_ms, 3_700, payload)
        self.assertGreaterEqual(payload["latency_ms"], 3_500, payload)
        self.assertEqual(len(runtime.requests), 1)
        self.assertEqual(runtime.requests[0]["path"], "/v1/systemone")

    def test_runtime_default_timeout_still_applies_to_non_local_providers(self) -> None:
        decider = self._delayed(_openai_decision(local_prob=0.9))
        self.put_decision(
            decision_mode="on",
            decision_provider="openai-nano",
            decision_base_url=decider.base_url,
            decision_model="gpt-5-nano",
            decision_api_key=DECISION_SECRET,
        )
        started = time.monotonic()
        status, payload = self.request("POST", "/api/hubbot/decision/test", {})
        elapsed_ms = (time.monotonic() - started) * 1000
        self.assertEqual(status, 200, payload)
        self.assertFalse(payload["ok"], payload)
        self.assertEqual(payload["error_code"], "timeout")
        self.assertEqual(payload["provider"], "openai-nano")
        # Aborted at the unchanged 3_500ms default, before the slow mock answered.
        self.assertLess(elapsed_ms, self.COLD_LOAD_DELAY * 1000, payload)
        self.assertGreaterEqual(payload["latency_ms"], 3_200, payload)
        self.assertLess(payload["latency_ms"], self.COLD_LOAD_DELAY * 1000, payload)


if __name__ == "__main__":
    unittest.main()
