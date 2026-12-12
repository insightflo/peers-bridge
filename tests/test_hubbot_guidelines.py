"""Portable public default HubBot operating guidelines (backend).

Covers the distribution-safe default guideline catalog, GET /api/hubbot/config
visibility, the one-time idempotent startup auto-seed (fresh hub + upgrade),
the never-resurrect-a-deleted-rule invariant, the on-demand seed endpoint and
the legacy cold-hub snapshot invariants.
"""

from __future__ import annotations

import json
import subprocess
import unittest
from typing import Any

import tests.test_hubbot_ops as hub_broker_ops
from tests.test_hubbot_ops import HubBotOpsTestCase, SEEDED_DEFAULT_GUIDELINE_COUNT, _wait_for

PRIVATE_TERMS = (
    "a1",
    "instabox",
    "kwak",
    "오대표",
    "윈대표",
    "insightflo.si",
    "openbot-mac",
    "hermes-a1",
    "proxmox",
    "헌터",
    "섭스",
)
GUIDELINE_IDS = {
    "status-first",
    "balanced-delegation",
    "long-task-isolation",
    "approval-gate",
    "stall-recovery",
    "concise-ops-memory",
    "host_vs_agent_separation",
    "display_name_only",
    "room_evidence_first",
    "scheduled_routine_ownership",
    "proactive_fleet_and_decision_loop",
}
# v3 catalog: the 3 new COO guidelines ride the same `default:<id>` tag scheme.
COO_GUIDELINE_IDS = {
    "room_evidence_first",
    "scheduled_routine_ownership",
    "proactive_fleet_and_decision_loop",
}
SEED_MARKER_KEY = "hubbot_default_guidelines_seeded_v3"
LEGACY_SEED_MARKER_KEY = "hubbot_default_guidelines_seeded_v2"

SYSTEM_PROMPT_ENGINE_SCRIPT = """
import {
  HUBBOT_TOOLS,
  buildDefaultOperatingGuidelinesPrompt,
  buildHubBotSystemPrompt,
} from __ENGINE_PATH__;

console.log(JSON.stringify({
  prompt: buildHubBotSystemPrompt({ fleetSummary: "에이전트 봇 0대 · 서버·호스트 0대" }),
  defaults: buildDefaultOperatingGuidelinesPrompt(),
  tools: HUBBOT_TOOLS.map((tool: any) => tool.name),
  broadcastTool: HUBBOT_TOOLS.find((tool: any) => tool.name === "broadcast_message") ?? null,
}));
"""


class DefaultGuidelinesTestCase(HubBotOpsTestCase):
    def config(self) -> dict[str, Any]:
        status, payload = self.request("GET", "/api/hubbot/config")
        self.assertEqual(status, 200, payload)
        return payload

    def assert_public(self, value: Any) -> None:
        text = str(value).lower()
        for term in PRIVATE_TERMS:
            self.assertNotIn(term.lower(), text, f"private term leaked: {term}")

    def restart_broker(self) -> None:
        """Restart the broker against the same DB (upgrade/restart scenarios)."""
        self._stop_broker()
        self.broker = subprocess.Popen(
            ["bun", str(hub_broker_ops.BROKER_PATH)],
            cwd=hub_broker_ops.REPO_ROOT,
            env=self.env,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        _wait_for(self._health_ok, timeout=10.0, description="broker restart health")

    def seed_marker(self) -> str | None:
        row = self.sqlite_one("SELECT value FROM hub_settings WHERE key = ?", (SEED_MARKER_KEY,))
        return None if row is None else str(row[0])

    def test_config_exposes_public_defaults(self) -> None:
        payload = self.config()
        guidelines = payload.get("default_guidelines")
        prompt = payload.get("default_system_prompt")
        self.assertIsInstance(guidelines, list)
        self.assertEqual(len(guidelines), SEEDED_DEFAULT_GUIDELINE_COUNT)
        self.assertEqual({g["id"] for g in guidelines}, GUIDELINE_IDS)
        for guideline in guidelines:
            self.assertEqual(set(guideline.keys()), {"id", "category", "title", "rule", "tags"})
            self.assertTrue(guideline["title"].strip())
            self.assertTrue(guideline["rule"].strip())
            self.assertIsInstance(guideline["tags"], list)
            self.assertTrue(guideline["tags"])
            # Every guideline carries its own idempotence marker tag.
            self.assertIn(f"default:{guideline['id']}", guideline["tags"])
        self.assertIsInstance(prompt, str)
        self.assertTrue(prompt.strip())
        # The compact block stays bounded (11 guidelines incl. the 3 COO rules).
        self.assertLessEqual(len(prompt), 1400)
        # Both envelope readers see the defaults.
        config = payload.get("config") or {}
        self.assertEqual(config.get("default_guidelines"), guidelines)
        self.assertEqual(config.get("default_system_prompt"), prompt)
        # Distribution safety: zero private hosts, names or environments.
        self.assert_public(guidelines)
        self.assert_public(prompt)
        # The two public ops principles required for host/bot separation.
        by_id = {g["id"]: g for g in guidelines}
        self.assertIn("호스트", by_id["host_vs_agent_separation"]["title"])
        self.assertIn("표시 이름", by_id["display_name_only"]["title"])

    def test_fresh_hub_auto_seeds_all_public_guidelines(self) -> None:
        # No manual seed call: a brand-new hub must already ship the guidelines.
        self.assertEqual(self.seed_marker(), "1")
        memories = self.memories()
        self.assertEqual(len(memories), SEEDED_DEFAULT_GUIDELINE_COUNT)
        tags = {tag for memory in memories for tag in memory["tags"]}
        self.assertIn("default:host_vs_agent_separation", tags)
        self.assertIn("default:display_name_only", tags)
        for memory in memories:
            self.assertEqual(memory["kind"], "canon")
            self.assertTrue(memory["verified"])
            self.assertTrue(memory["active"])
            self.assertEqual(memory["source_bot"], "hubbot-default")
        self.assertEqual(self.snapshot()["hubbot"]["active_memories_count"], SEEDED_DEFAULT_GUIDELINE_COUNT)
        self.assert_public(memories)
        # Zero duplicates even though startup seeding ran exactly once.
        titles = [memory["title"] for memory in memories]
        self.assertEqual(len(titles), len(set(titles)))

    def test_restart_does_not_resurrect_a_deleted_guideline(self) -> None:
        victim = next(m for m in self.memories() if "default:host_vs_agent_separation" in m["tags"])
        status, payload = self.request("DELETE", f"/api/hubbot/memories/{victim['id']}")
        self.assertEqual(status, 200, payload)
        self.assertEqual(len(self.memories()), SEEDED_DEFAULT_GUIDELINE_COUNT - 1)

        self.restart_broker()

        # The marker is respected: an operator deletion is never undone by a restart.
        self.assertEqual(self.seed_marker(), "1")
        after = self.memories()
        self.assertEqual(len(after), SEEDED_DEFAULT_GUIDELINE_COUNT - 1)
        self.assertNotIn(victim["title"], {memory["title"] for memory in after})

        # The explicit "기본 지침 불러오기" action still restores it, once only.
        status, restored = self.request("POST", "/api/hubbot/memories/seed-defaults", {})
        self.assertEqual(status, 200, restored)
        self.assertEqual(restored["created_count"], 1)
        self.assertEqual(restored["skipped"], SEEDED_DEFAULT_GUIDELINE_COUNT - 1)
        self.assertEqual(len(self.memories()), SEEDED_DEFAULT_GUIDELINE_COUNT)

        status, again = self.request("POST", "/api/hubbot/memories/seed-defaults", {})
        self.assertEqual(status, 200, again)
        self.assertEqual(again["created_count"], 0)
        self.assertEqual(again["skipped"], SEEDED_DEFAULT_GUIDELINE_COUNT)
        self.assertEqual(len(self.memories()), SEEDED_DEFAULT_GUIDELINE_COUNT)

    def test_upgrade_preserves_existing_user_memories(self) -> None:
        # Simulate an upgraded hub: operator memory exists, marker is gone.
        memory = self.create_memory("배포 규칙", "금요일 18시 이후에는 배포하지 않는다")
        self.sqlite_exec("DELETE FROM hub_settings WHERE key = ?", (SEED_MARKER_KEY,))
        for row in self.memories():
            if row["source_bot"] == "hubbot-default":
                self.sqlite_exec("DELETE FROM hubbot_memories WHERE id = ?", (row["id"],))
        self.assertEqual(self.user_memories(), [memory])

        self.restart_broker()

        self.assertEqual(self.seed_marker(), "1")
        kept = self.user_memories()
        self.assertEqual(len(kept), 1)
        self.assertEqual(kept[0]["id"], memory["id"])
        self.assertEqual(kept[0]["title"], "배포 규칙")
        self.assertEqual(kept[0]["rule"], "금요일 18시 이후에는 배포하지 않는다")
        self.assertEqual(len(self.memories()), SEEDED_DEFAULT_GUIDELINE_COUNT + 1)

    def test_upgrade_with_pre_seeded_titles_never_duplicates(self) -> None:
        """A hub seeded by an older release has the titles but no marker/tags."""
        payload = self.config()["default_guidelines"]
        self.sqlite_exec("DELETE FROM hub_settings WHERE key = ?", (SEED_MARKER_KEY,))
        for row in self.memories():
            self.sqlite_exec("DELETE FROM hubbot_memories WHERE id = ?", (row["id"],))
        for guideline in payload:
            self.create_memory(guideline["title"], guideline["rule"], source_bot="hubbot-default")
        self.assertEqual(len(self.memories()), SEEDED_DEFAULT_GUIDELINE_COUNT)

        self.restart_broker()

        # Title-fallback matching: no duplicate rows, no second seeding round.
        self.assertEqual(self.seed_marker(), "1")
        self.assertEqual(len(self.memories()), SEEDED_DEFAULT_GUIDELINE_COUNT)
        status, seeded = self.request("POST", "/api/hubbot/memories/seed-defaults", {})
        self.assertEqual(status, 200, seeded)
        self.assertEqual(seeded["created_count"], 0)
        self.assertEqual(len(self.memories()), SEEDED_DEFAULT_GUIDELINE_COUNT)

    def test_cold_start_snapshot_contract_unchanged(self) -> None:
        snap = self.snapshot()
        self.assertEqual(snap["peers"], [])
        self.assertEqual(snap["stats"]["messages_total"], 0)
        # 27-field snapshot contract stays byte-shaped: no new hubbot keys.
        self.assertEqual(len(snap["hubbot"].keys()), 27)
        self.assertEqual(snap["hubbot"]["active_memories_count"], SEEDED_DEFAULT_GUIDELINE_COUNT)

    def test_system_prompt_teaches_broadcast_and_structured_cards(self) -> None:
        script = SYSTEM_PROMPT_ENGINE_SCRIPT.replace(
            "__ENGINE_PATH__",
            json.dumps(str(hub_broker_ops.REPO_ROOT / "hubbot_engine.ts")),
        )
        out = hub_broker_ops._run_bun_script(script)
        prompt = out["prompt"]

        # Multi-bot sends must go through ONE broadcast_message call.
        self.assertIn("broadcast_message", prompt)
        self.assertIn("send_message_to_bot을 반복하지 말고", prompt)
        # Structured operational summaries use the shared `hubbot-card` block.
        self.assertIn("hubbot-card", prompt)
        self.assertIn("```hubbot-card", prompt)
        self.assertIn("title·subtitle·items·callout·actions", prompt)

        # Tool registry exposes the new bulk-send tool with its target modes.
        self.assertIn("broadcast_message", out["tools"])
        tool = out["broadcastTool"]
        self.assertIsNotNone(tool)
        self.assertEqual(
            tool["parameters"]["properties"]["target"]["enum"],
            ["online_bots", "all_bots", "room_all"],
        )
        self.assertIn("호스트", tool["description"])

        # The compact default-guidelines block keeps its bounded public contract.
        defaults = out["defaults"]
        self.assertTrue(defaults.strip())
        self.assertLessEqual(len(defaults), 1400)
        self.assert_public(prompt)
        self.assert_public(defaults)

    def test_seed_defaults_is_idempotent(self) -> None:
        # Startup already seeded everything: a manual call is a pure no-op.
        status, first = self.request("POST", "/api/hubbot/memories/seed-defaults", {})
        self.assertEqual(status, 200, first)
        self.assertTrue(first["ok"])
        self.assertEqual(first["created_count"], 0)
        self.assertEqual(first["skipped"], SEEDED_DEFAULT_GUIDELINE_COUNT)
        self.assertEqual(first["created"], [])
        self.assertEqual(len(first["memories"]), SEEDED_DEFAULT_GUIDELINE_COUNT)
        self.assertEqual(self.snapshot()["hubbot"]["active_memories_count"], SEEDED_DEFAULT_GUIDELINE_COUNT)

        status, second = self.request("POST", "/api/hubbot/memories/seed-defaults", {})
        self.assertEqual(status, 200, second)
        self.assertEqual(second["created_count"], 0)
        self.assertEqual(second["skipped"], SEEDED_DEFAULT_GUIDELINE_COUNT)
        self.assertEqual(len(self.memories()), SEEDED_DEFAULT_GUIDELINE_COUNT)

    def test_non_api_seed_alias_auth_and_empty_body(self) -> None:
        status, payload = self.request("POST", "/hubbot/memories/seed-defaults", None, token=None)
        self.assertEqual(status, 401, payload)
        status, payload = self.request("POST", "/api/hubbot/memories/seed-defaults", None, token=None)
        self.assertEqual(status, 401, payload)
        # Empty body (no Content-Type) must succeed on both aliases with auth.
        status, payload = self.request("POST", "/hubbot/memories/seed-defaults", None)
        self.assertEqual(status, 200, payload)
        self.assertEqual(payload["created_count"], 0)
        self.assertEqual(payload["skipped"], SEEDED_DEFAULT_GUIDELINE_COUNT)
        # Deleting one rule makes the endpoint create exactly that one.
        victim = self.memories()[0]
        status, payload = self.request("DELETE", f"/api/hubbot/memories/{victim['id']}")
        self.assertEqual(status, 200, payload)
        status, payload = self.request("POST", "/api/hubbot/memories/seed-defaults", None)
        self.assertEqual(status, 200, payload)
        self.assertEqual(payload["created_count"], 1)
        self.assertEqual(payload["skipped"], SEEDED_DEFAULT_GUIDELINE_COUNT - 1)


if __name__ == "__main__":
    unittest.main()
