"""Portable public default HubBot operating guidelines (backend).

Covers the distribution-safe default guideline catalog, GET /api/hubbot/config
visibility, the idempotent seed endpoint and legacy cold-hub invariants.
"""

from __future__ import annotations

import unittest
from typing import Any

from tests.test_hubbot_ops import HubBotOpsTestCase

PRIVATE_TERMS = ("a1", "instabox", "kwak", "오대표", "윈대표", "insightflo.si")
GUIDELINE_IDS = {
    "status-first",
    "balanced-delegation",
    "long-task-isolation",
    "approval-gate",
    "stall-recovery",
    "concise-ops-memory",
}


class DefaultGuidelinesTestCase(HubBotOpsTestCase):
    def config(self) -> dict[str, Any]:
        status, payload = self.request("GET", "/api/hubbot/config")
        self.assertEqual(status, 200, payload)
        return payload

    def assert_public(self, value: Any) -> None:
        text = str(value).lower()
        for term in PRIVATE_TERMS:
            self.assertNotIn(term.lower(), text, f"private term leaked: {term}")

    def test_config_exposes_public_defaults(self) -> None:
        payload = self.config()
        guidelines = payload.get("default_guidelines")
        prompt = payload.get("default_system_prompt")
        self.assertIsInstance(guidelines, list)
        self.assertEqual(len(guidelines), 6)
        self.assertEqual({g["id"] for g in guidelines}, GUIDELINE_IDS)
        for guideline in guidelines:
            self.assertEqual(set(guideline.keys()), {"id", "category", "title", "rule", "tags"})
            self.assertTrue(guideline["title"].strip())
            self.assertTrue(guideline["rule"].strip())
            self.assertIsInstance(guideline["tags"], list)
            self.assertTrue(guideline["tags"])
        self.assertIsInstance(prompt, str)
        self.assertTrue(prompt.strip())
        self.assertLessEqual(len(prompt), 900)
        # Both envelope readers see the defaults.
        config = payload.get("config") or {}
        self.assertEqual(config.get("default_guidelines"), guidelines)
        self.assertEqual(config.get("default_system_prompt"), prompt)
        # Distribution safety: zero private hosts, names or environments.
        self.assert_public(guidelines)
        self.assert_public(prompt)

    def test_cold_start_contract_unchanged(self) -> None:
        snap = self.snapshot()
        self.assertEqual(snap["hubbot"]["active_memories_count"], 0)
        status, payload = self.request("GET", "/api/hubbot/memories")
        self.assertEqual(status, 200, payload)
        self.assertEqual(payload["memories"], [])

    def test_seed_defaults_is_idempotent(self) -> None:
        status, first = self.request("POST", "/api/hubbot/memories/seed-defaults", {})
        self.assertEqual(status, 200, first)
        self.assertTrue(first["ok"])
        self.assertEqual(first["created_count"], 6)
        self.assertEqual(first["skipped"], 0)
        self.assertEqual(len(first["created"]), 6)
        self.assertEqual(len(first["memories"]), 6)
        for memory in first["created"]:
            self.assertEqual(memory["kind"], "canon")
            self.assertTrue(memory["verified"])
            self.assertEqual(memory["source_bot"], "hubbot-default")
            self.assertEqual(memory["scope"], "global")
            self.assertTrue(memory["active"])
        self.assertEqual(self.snapshot()["hubbot"]["active_memories_count"], 6)

        status, second = self.request("POST", "/api/hubbot/memories/seed-defaults", {})
        self.assertEqual(status, 200, second)
        self.assertEqual(second["created_count"], 0)
        self.assertEqual(second["skipped"], 6)
        self.assertEqual(len(second["memories"]), 6)
        status, listed = self.request("GET", "/api/hubbot/memories")
        self.assertEqual(status, 200, listed)
        self.assertEqual(len(listed["memories"]), 6)
        self.assertEqual(self.snapshot()["hubbot"]["active_memories_count"], 6)

    def test_non_api_seed_alias_auth_and_empty_body(self) -> None:
        status, payload = self.request("POST", "/hubbot/memories/seed-defaults", None, token=None)
        self.assertEqual(status, 401, payload)
        status, payload = self.request("POST", "/api/hubbot/memories/seed-defaults", None, token=None)
        self.assertEqual(status, 401, payload)
        # Empty body (no Content-Type) must succeed on both aliases with auth.
        status, payload = self.request("POST", "/hubbot/memories/seed-defaults", None)
        self.assertEqual(status, 200, payload)
        self.assertEqual(payload["created_count"], 6)
        status, payload = self.request("POST", "/api/hubbot/memories/seed-defaults", None)
        self.assertEqual(status, 200, payload)
        self.assertEqual(payload["created_count"], 0)
        self.assertEqual(payload["skipped"], 6)


if __name__ == "__main__":
    unittest.main()
