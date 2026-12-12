"""End-to-end tests for HubBot's COO tool suite.

These tests intentionally use a real ephemeral broker subprocess plus a
deterministic OpenAI-compatible mock LLM, matching ``test_hubbot_routines.py``.
They cover the complete operator-facing loop: room evidence, fleet control,
deadlines, task/mission lifecycle, decision cards, unattended routines, and the
v3 guideline upgrade contract. No external network access is used.
"""

from __future__ import annotations

import json
import subprocess
import time
import unittest
import urllib.parse
from datetime import datetime, timedelta, timezone
from typing import Any

import tests.test_hubbot_ops as hub_broker_ops
from tests.test_hubbot_guidelines import COO_GUIDELINE_IDS, LEGACY_SEED_MARKER_KEY, SEED_MARKER_KEY
from tests.test_hubbot_ops import (
    HubBotOpsTestCase,
    MockLLMServer,
    SEEDED_DEFAULT_GUIDELINE_COUNT,
    SNAPSHOT_HUBBOT_KEYS,
    _openai_text,
    _openai_tool_call,
    _openai_tool_calls,
    _wait_for,
)


def utc_iso(delta: timedelta) -> str:
    return (datetime.now(timezone.utc) + delta).isoformat(timespec="seconds").replace("+00:00", "Z")


class HubBotCooToolsTestCase(HubBotOpsTestCase):
    env_overrides = {"HUBBOT_ROUTINE_INTERVAL_MS": "0"}

    def use_mock_llm(self, mock: MockLLMServer, *, confirm_before_action: bool = False) -> None:
        self.mock_servers.append(mock)
        status, payload = self.put_config(
            {
                "provider": "openai",
                "api_key": "sk-test-hubbot-coo-tools",
                "base_url": mock.base_url,
                "model": "gpt-test-coo",
                "confirm_before_action": confirm_before_action,
            }
        )
        self.assertEqual(status, 200, payload)

    def tool_payloads(self, mock: MockLLMServer, tool_name: str) -> list[dict[str, Any]]:
        """Decoded JSON tool results sent back to the mock LLM for one tool.

        The OpenAI wire format intentionally drops the tool ``name`` field and
        correlates results by ``tool_call_id`` instead, so rebuild that mapping
        from the preceding assistant ``tool_calls`` in each captured request.
        """
        decoded: list[dict[str, Any]] = []
        for request in mock.requests:
            names_by_call_id: dict[str, str] = {}
            for message in request.get("messages") or []:
                if message.get("role") == "assistant":
                    for call in message.get("tool_calls") or []:
                        call_id = str(call.get("id") or "")
                        function = call.get("function") or {}
                        name = str(function.get("name") or "")
                        if call_id and name:
                            names_by_call_id[call_id] = name
                if message.get("role") != "tool":
                    continue
                if names_by_call_id.get(str(message.get("tool_call_id") or "")) != tool_name:
                    continue
                content = message.get("content")
                if isinstance(content, str):
                    try:
                        parsed = json.loads(content)
                    except json.JSONDecodeError:
                        continue
                    if isinstance(parsed, dict):
                        decoded.append(parsed)
        return decoded

    def tool_payload(self, mock: MockLLMServer, tool_name: str, occurrence: int = 0) -> dict[str, Any]:
        matches = self.tool_payloads(mock, tool_name)
        self.assertGreater(len(matches), occurrence, f"tool {tool_name} result #{occurrence} missing; requests={mock.requests}")
        return matches[occurrence]

    def create_room(self, room_id: str, name: str, members: list[str], **extra: Any) -> dict[str, Any]:
        status, payload = self.request(
            "POST",
            "/api/rooms",
            {"id": room_id, "name": name, "members": members, **extra},
        )
        self.assertEqual(status, 201, payload)
        return payload

    def rooms(self) -> list[dict[str, Any]]:
        status, payload = self.request("GET", "/api/rooms")
        self.assertEqual(status, 200, payload)
        return list(payload.get("rooms") or [])

    def send_room_message(self, from_id: str, to_id: str, room_id: str, text: str) -> dict[str, Any]:
        status, payload = self.request(
            "POST",
            "/api/messages",
            {"from_id": from_id, "to_id": to_id, "room_id": room_id, "text": text},
        )
        self.assertEqual(status, 201, payload)
        return payload

    def peers_by_id(self) -> dict[str, dict[str, Any]]:
        status, payload = self.request("GET", "/api/peers")
        self.assertEqual(status, 200, payload)
        return {str(peer["id"]): peer for peer in payload.get("peers") or []}

    def tasks_by_id(self) -> dict[int, dict[str, Any]]:
        status, payload = self.request("GET", "/api/tasks")
        self.assertEqual(status, 200, payload)
        return {int(task["id"]): task for task in payload.get("tasks") or []}

    def mcp_tool(self, peer_id: str, request_id: int, name: str, arguments: dict[str, Any]) -> dict[str, Any]:
        status, payload = self.request(
            "POST",
            f"/mcp?peer={urllib.parse.quote(peer_id)}",
            {
                "jsonrpc": "2.0",
                "id": request_id,
                "method": "tools/call",
                "params": {"name": name, "arguments": arguments},
            },
        )
        self.assertEqual(status, 200, payload)
        result = payload["result"]
        decoded = json.loads(result["content"][0]["text"])
        self.assertFalse(result.get("isError"), decoded)
        return decoded

    def create_routine(self, payload: dict[str, Any]) -> dict[str, Any]:
        status, body = self.request("POST", "/api/hubbot/routines", payload)
        self.assertEqual(status, 201, body)
        return body["routine"]

    def run_routine(self, routine_id: int) -> tuple[int, dict[str, Any]]:
        return self.request("POST", f"/api/hubbot/routines/{routine_id}/run")

    def restart_broker(self) -> None:
        self._stop_broker()
        self.broker = subprocess.Popen(
            ["bun", str(hub_broker_ops.BROKER_PATH)],
            cwd=hub_broker_ops.REPO_ROOT,
            env=self.env,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        _wait_for(self._health_ok, timeout=10.0, description="broker restart health")

    def assert_same_instant(self, actual: str, expected: str) -> None:
        def parse(value: str) -> datetime:
            return datetime.fromisoformat(value.replace("Z", "+00:00"))

        self.assertEqual(parse(actual), parse(expected), f"{actual} != {expected}")


class RoomIntelToolTests(HubBotCooToolsTestCase):
    def test_list_read_and_search_room_messages_across_group_and_direct_rooms(self) -> None:
        human = self.create_peer("Owner", "human")
        researcher = self.create_peer("ResearchBot")
        builder = self.create_peer("BuildBot")
        room = self.create_room("grp:coo-warroom", "COO Warroom", [human, researcher, builder])

        first = self.send_room_message(researcher, builder, room["id"], "체리픽 충돌 증거를 확보했습니다")
        second = self.send_room_message(builder, researcher, room["id"], "체리픽 재현 확인 완료")
        direct = self.send_room_message(human, researcher, f"direct:{researcher}", "체리픽 1:1 방 진행 메모")
        self.assertTrue(all(int(message["id"]) > 0 for message in (first, second, direct)))

        mock = MockLLMServer(
            responses=[
                _openai_tool_call("call_rooms", "list_rooms", {"kind": "grp", "q": "warroom"}),
                _openai_text("방 목록을 확인했습니다."),
                _openai_tool_call("call_read_grp", "read_room_messages", {"room_id": room["id"], "limit": 10}),
                _openai_text("그룹방 대화를 확인했습니다."),
                _openai_tool_call("call_read_peer", "read_room_messages", {"peer": "ResearchBot", "limit": 10}),
                _openai_text("1:1 방 대화를 확인했습니다."),
                _openai_tool_call("call_search", "search_messages", {"query": "체리픽", "limit": 10}),
                _openai_text("메시지를 검색했습니다."),
            ]
        )
        self.use_mock_llm(mock)

        for text in ("방 목록 보여줘", "그룹방 읽어줘", "리서처 1:1방 읽어줘", "체리픽 검색해줘"):
            self.ask_hubbot(human, text, timeout=15.0)

        listed = self.tool_payload(mock, "list_rooms")
        self.assertTrue(listed["ok"], listed)
        rooms = listed["data"]["rooms"]
        warroom = next((entry for entry in rooms if entry["id"] == room["id"]), None)
        self.assertIsNotNone(warroom, rooms)
        self.assertEqual(warroom["name"], "COO Warroom")
        self.assertEqual(set(warroom["members"]), {human, researcher, builder})

        group_read = self.tool_payload(mock, "read_room_messages", 0)
        self.assertTrue(group_read["ok"], group_read)
        self.assertEqual(group_read["data"]["room_id"], room["id"])
        group_texts = [message["text"] for message in group_read["data"]["messages"]]
        self.assertIn("체리픽 충돌 증거를 확보했습니다", group_texts)
        self.assertIn("체리픽 재현 확인 완료", group_texts)
        self.assertLess(
            group_texts.index("체리픽 충돌 증거를 확보했습니다"),
            group_texts.index("체리픽 재현 확인 완료"),
            group_texts,
        )
        self.assertTrue(all(len(message["text"]) <= 500 for message in group_read["data"]["messages"]))
        self.assertTrue(all(message["from_name"] for message in group_read["data"]["messages"]))

        peer_read = self.tool_payload(mock, "read_room_messages", 1)
        self.assertTrue(peer_read["ok"], peer_read)
        self.assertEqual(peer_read["data"]["room_id"], f"direct:{researcher}")
        self.assertIn("체리픽 1:1 방 진행 메모", [message["text"] for message in peer_read["data"]["messages"]])

        searched = self.tool_payload(mock, "search_messages")
        self.assertTrue(searched["ok"], searched)
        hits = searched["data"]["hits"]
        hit_rooms = {hit["room_id"] for hit in hits}
        self.assertIn(room["id"], hit_rooms)
        self.assertIn(f"direct:{researcher}", hit_rooms)
        self.assertTrue(any("1:1 방" in hit["text"] for hit in hits), hits)
        self.assertTrue(all(len(hit["text"]) <= 300 for hit in hits))

    def test_create_room_uses_confirmation_gate_and_resolves_member_aliases(self) -> None:
        human = self.create_peer("Owner", "human")
        designer = self.create_peer("DesignBot")
        reviewer = self.create_peer("ReviewBot")
        mock = MockLLMServer(
            responses=[
                _openai_tool_call(
                    "call_create_room",
                    "create_room",
                    {
                        "id": "grp:coo-created",
                        "name": "COO Created Room",
                        "members": ["DesignBot", "ReviewBot", "DesignBot"],
                        "bot_relay": True,
                    },
                )
            ]
        )
        self.use_mock_llm(mock, confirm_before_action=True)

        preview = self.ask_hubbot(human, "디자인·리뷰 방을 만들어줘", timeout=15.0)
        self.assertIn("실행 전 확인", preview["text"])
        self.assertNotIn("grp:coo-created", {room["id"] for room in self.rooms()})

        confirmed = self.ask_hubbot(human, "✅ 확인 · 실행", timeout=15.0)
        self.assertIn("grp:coo-created", confirmed["text"])
        rooms = {room["id"]: room for room in self.rooms()}
        self.assertIn("grp:coo-created", rooms)
        created = rooms["grp:coo-created"]
        self.assertEqual(created["name"], "COO Created Room")
        self.assertEqual(created["members"], [designer, reviewer])
        self.assertTrue(created["bot_relay"])


class FleetControlToolTests(HubBotCooToolsTestCase):
    def test_fleet_health_audit_reports_versions_offline_degraded_stale_and_host_agents(self) -> None:
        human = self.create_peer("Owner", "human")
        agents = self.HOST_AGENTS + [{"id": "ff0011", "name": "미등록"}]
        host = self.register_host("OpenBot-Mac", agents=agents)
        hunter = self.create_host_agent(host, "e7d1e4c4", "OpenBot-Mac")
        assistant = self.create_host_agent(host, "b2c3d4e5", "OpenBot-Mac")
        offline_bot = self.create_peer("OfflineBot")
        degraded_bot = self.create_peer("DegradedBot")
        stale_busy = self.create_peer("StaleBusyBot")
        for peer_id in (host, hunter, assistant):
            self.sqlite_exec("UPDATE peers SET status = 'online' WHERE id = ?", (peer_id,))
        self.sqlite_exec(
            "UPDATE peers SET client_version = '0.0.1', client_adapter = 'openbot_bridge.py' WHERE id = ?",
            (host,),
        )
        self.sqlite_exec("UPDATE peers SET status = 'offline' WHERE id = ?", (offline_bot,))
        self.sqlite_exec(
            "UPDATE peers SET backend_status = 'degraded', backend_error = 'API 500' WHERE id = ?",
            (degraded_bot,),
        )
        self.sqlite_exec(
            "UPDATE peers SET activity = 'working', activity_detail = '무한 루프 작업', "
            "activity_updated_at = '2020-01-01T00:00:00.000Z' WHERE id = ?",
            (stale_busy,),
        )

        mock = MockLLMServer(
            responses=[
                _openai_tool_call("call_fleet", "fleet_health_audit", {}),
                _openai_text("인프라 감사를 마쳤습니다."),
            ]
        )
        self.use_mock_llm(mock)
        self.ask_hubbot(human, "인프라 상태를 감사해줘", timeout=15.0)

        payload = self.tool_payload(mock, "fleet_health_audit")
        self.assertTrue(payload["ok"], payload)
        audit = payload["data"]["audit"]
        expected_hub_version = (hub_broker_ops.REPO_ROOT / "VERSION").read_text(encoding="utf-8").strip()
        self.assertEqual(audit["hub_version"], expected_hub_version)

        outdated = {entry["id"]: entry for entry in audit["outdated_peers"]}
        self.assertIn(host, outdated)
        self.assertEqual(outdated[host]["category"], "host")
        self.assertEqual(outdated[host]["client_version"], "0.0.1")
        # Child OpenBot agents inherit the host bridge version, but remain
        # strictly categorized as agent bots rather than host runtimes.
        self.assertIn(hunter, outdated)
        self.assertEqual(outdated[hunter]["category"], "agent_bot")
        self.assertIn(assistant, outdated)

        self.assertIn(offline_bot, {entry["id"] for entry in audit["offline_bots"]})
        degraded = {entry["id"]: entry for entry in audit["degraded_bots"]}
        self.assertIn(degraded_bot, degraded)
        self.assertIn("API 500", degraded[degraded_bot]["backend_error"])
        stale = {entry["id"]: entry for entry in audit["stale_working_peers"]}
        self.assertIn(stale_busy, stale)
        self.assertGreater(stale[stale_busy]["stale_minutes"], 15)
        unregistered = audit["unregistered_host_agents"]
        self.assertTrue(
            any(entry["host_id"] == host and entry["agent_id"] == "ff0011" and entry["agent_name"] == "미등록" for entry in unregistered),
            unregistered,
        )

    def test_update_peer_allows_host_alias_and_interrupt_peer_reaches_busy_peer_and_host(self) -> None:
        human = self.create_peer("Owner", "human")
        fleet = self.host_fleet("OpenBot-Mac")
        busy = self.create_peer("RunawayBot")
        now = datetime.now(timezone.utc).isoformat(timespec="seconds").replace("+00:00", "Z")
        self.sqlite_exec(
            "UPDATE peers SET client_version = '0.0.1', client_adapter = 'openbot_bridge.py', status = 'online' WHERE id = ?",
            (fleet["host"],),
        )
        self.sqlite_exec(
            "UPDATE peers SET activity = 'working', activity_detail = '폭주 작업', activity_updated_at = ?, status = 'online' WHERE id = ?",
            (now, busy),
        )
        self.sqlite_exec("UPDATE peers SET status = 'online' WHERE id IN (?, ?, ?)", (fleet["host"], fleet["hunter"], fleet["assistant"]))

        mock = MockLLMServer(
            responses=[
                _openai_tool_call("call_update", "update_peer", {"peer_id": "OpenBot-Mac"}),
                _openai_text("호스트 업데이트를 대기열에 넣었습니다."),
                _openai_tool_call("call_interrupt_bot", "interrupt_peer", {"peer_id": busy, "reason": "runaway_loop"}),
                _openai_text("폭주 봇을 중단했습니다."),
                _openai_tool_call("call_interrupt_host", "interrupt_peer", {"peer_id": fleet["host"], "reason": "host_runaway"}),
                _openai_text("호스트 중단 신호를 보냈습니다."),
            ]
        )
        self.use_mock_llm(mock)

        self.ask_hubbot(human, "OpenBot-Mac 호스트를 업데이트해줘", timeout=15.0)
        update = self.tool_payload(mock, "update_peer")
        self.assertTrue(update["ok"], update)
        self.assertEqual(update["data"]["mode"], "remote_bridge")
        self.assertEqual(update["data"]["status"], "queued")
        self.assertEqual(update["data"]["target_id"], fleet["host"])
        peers = self.peers_by_id()
        self.assertEqual(peers[fleet["host"]]["remote_update_status"], "queued")
        self.assertEqual(peers[fleet["hunter"]]["remote_update_status"], "queued")

        self.ask_hubbot(human, "폭주 봇을 중단해줘", timeout=15.0)
        interrupt = self.tool_payload(mock, "interrupt_peer", 0)
        self.assertTrue(interrupt["ok"], interrupt)
        self.assertEqual(interrupt["data"]["peer_id"], busy)
        status, polled = self.request("POST", "/poll-messages", {"id": busy, "mark_delivered": False})
        self.assertEqual(status, 200, polled)
        self.assertEqual(polled.get("interrupt_seq"), 1)
        row = self.sqlite_one("SELECT activity, activity_detail FROM peers WHERE id = ?", (busy,))
        self.assertEqual(row[0], "idle")

        # Host IDs must remain host targets. They must not be dereferenced to a
        # representative child agent merely because message recipients use that
        # host→child convenience mapping.
        self.ask_hubbot(human, "호스트 자체를 중단해줘", timeout=15.0)
        host_interrupt = self.tool_payload(mock, "interrupt_peer", 1)
        self.assertTrue(host_interrupt["ok"], host_interrupt)
        self.assertEqual(host_interrupt["data"]["peer_id"], fleet["host"])
        status, host_polled = self.request("POST", "/poll-messages", {"id": fleet["host"], "mark_delivered": False})
        self.assertEqual(status, 200, host_polled)
        interrupts = host_polled.get("interrupts") or {}
        self.assertIn(fleet["host"], interrupts)
        self.assertNotIn(fleet["hunter"], interrupts)


class DeadlineTaskMissionTests(HubBotCooToolsTestCase):
    def test_due_at_migration_rest_mcp_validation_and_briefing_due_soon_tasks(self) -> None:
        bot = self.create_peer("DeadlineBot")
        # Query all column names in a compact SQLite expression so the
        # migration itself is what is asserted.
        row = self.sqlite_one("SELECT group_concat(name, ',') FROM pragma_table_info('tasks')")
        self.assertIsNotNone(row)
        columns = set(str(row[0]).split(","))
        self.assertIn("due_at", columns)

        invalid_status, invalid_payload = self.request(
            "POST",
            "/api/tasks",
            {"title": "잘못된 마감", "assignees": [bot], "due_at": "tomorrow"},
        )
        self.assertEqual(invalid_status, 400, invalid_payload)

        soon_input = utc_iso(timedelta(hours=3))
        soon_task = self.create_task("3시간 뒤 마감", [bot], due_at=soon_input, status="in_progress")
        self.assertTrue(soon_task["due_at"].endswith("Z"), soon_task)
        self.assertEqual(self.sqlite_one("SELECT due_at FROM tasks WHERE id = ?", (soon_task["id"],))[0], soon_task["due_at"])

        patched_due = utc_iso(timedelta(hours=2))
        status, patched = self.request("PATCH", f"/api/tasks/{soon_task['id']}", {"due_at": patched_due})
        self.assertEqual(status, 200, patched)
        self.assert_same_instant(patched["due_at"], patched_due)

        far_input = utc_iso(timedelta(hours=10))
        created = self.mcp_tool(
            bot,
            1,
            "create_task",
            {"title": "MCP 마감 업무", "description": "MCP 생성", "assignees": [bot], "due_at": far_input},
        )
        mcp_task = created["task"]
        self.assert_same_instant(mcp_task["due_at"], far_input)
        overdue_input = utc_iso(timedelta(hours=-1))
        updated = self.mcp_tool(bot, 2, "update_task", {"task_id": mcp_task["id"], "due_at": overdue_input, "latest_update": "마감 조정"})
        self.assert_same_instant(updated["task"]["due_at"], overdue_input)
        # JSON null is a real clear operation through MCP, not an omitted key.
        cleared = self.mcp_tool(bot, 3, "update_task", {"task_id": mcp_task["id"], "due_at": None})
        self.assertIsNone(cleared["task"]["due_at"])
        restored = self.mcp_tool(bot, 4, "update_task", {"task_id": mcp_task["id"], "due_at": overdue_input})
        self.assert_same_instant(restored["task"]["due_at"], overdue_input)

        far_task = self.create_task("48시간 뒤 마감", [bot], due_at=utc_iso(timedelta(hours=48)), status="queued")
        done_task = self.create_task("완료된 초과 업무", [bot], due_at=overdue_input, status="done")
        self.assertNotEqual(far_task["id"], done_task["id"])

        status, briefing_payload = self.request("GET", "/api/hubbot/briefing")
        self.assertEqual(status, 200, briefing_payload)
        briefing = briefing_payload["briefing"]
        due_entries = {entry["id"]: entry for entry in briefing.get("due_soon_tasks") or []}
        self.assertIn(mcp_task["id"], due_entries)
        self.assertIn(soon_task["id"], due_entries)
        self.assertNotIn(far_task["id"], due_entries)
        self.assertNotIn(done_task["id"], due_entries)
        self.assertTrue(due_entries[mcp_task["id"]]["overdue"])
        self.assertFalse(due_entries[soon_task["id"]]["overdue"])
        ordered_ids = [entry["id"] for entry in briefing["due_soon_tasks"]]
        self.assertLess(ordered_ids.index(mcp_task["id"]), ordered_ids.index(soon_task["id"]), ordered_ids)
        self.assertLess(due_entries[soon_task["id"]]["hours_remaining"], 24)
        self.assertEqual(briefing["needs_you_count"], 0, briefing)
        self.assertIn("마감 임박 업무 1건", briefing["summary"])
        self.assertIn("마감 초과 1건", briefing["summary"])

    def test_hubbot_update_task_and_cancel_mission_tools_complete_lifecycle(self) -> None:
        human = self.create_peer("Owner", "human")
        first = self.create_peer("FirstWorker")
        second = self.create_peer("SecondWorker")
        task = self.create_task("원래 업무", [first], status="queued", priority="normal")
        status, mission_payload = self.request("POST", "/api/hubbot/missions", {"goal": "런칭 체크"})
        self.assertEqual(status, 201, mission_payload)
        mission = mission_payload["mission"]
        status, launch = self.request("POST", f"/api/hubbot/missions/{mission['id']}/launch", {})
        self.assertEqual(status, 200, launch)
        self.assertEqual(launch["mission"]["status"], "running")

        due_input = utc_iso(timedelta(hours=6))
        mock = MockLLMServer(
            responses=[
                _openai_tool_call(
                    "call_update_task",
                    "update_task",
                    {
                        "task_id": task["id"],
                        "title": "수정된 업무",
                        "status": "review",
                        "priority": "high",
                        "due_at": due_input,
                        "latest_update": "검토 단계로 이동",
                        "assignees": [second],
                    },
                ),
                _openai_text("업무를 수정했습니다."),
                _openai_tool_call("call_cancel", "cancel_mission", {"mission_id": mission["id"]}),
                _openai_text("미션을 취소했습니다."),
            ]
        )
        self.use_mock_llm(mock)

        self.ask_hubbot(human, "업무를 수정해줘", timeout=15.0)
        update = self.tool_payload(mock, "update_task")
        self.assertTrue(update["ok"], update)
        updated_task = update["data"]["task"]
        self.assertEqual(updated_task["title"], "수정된 업무")
        self.assertEqual(updated_task["status"], "review")
        self.assertEqual(updated_task["priority"], "high")
        self.assertEqual(updated_task["assignees"], [second])
        self.assert_same_instant(updated_task["due_at"], due_input)
        persisted = self.tasks_by_id()[task["id"]]
        self.assertEqual(persisted["title"], "수정된 업무")
        self.assertEqual(persisted["assignees"], [second])
        self.assert_same_instant(persisted["due_at"], due_input)

        self.ask_hubbot(human, "실행 중 미션을 취소해줘", timeout=15.0)
        cancel = self.tool_payload(mock, "cancel_mission")
        self.assertTrue(cancel["ok"], cancel)
        cancelled = cancel["data"]["mission"]
        self.assertEqual(cancelled["status"], "cancelled")
        self.assertTrue(all(step["status"] in {"done", "cancelled"} for step in cancelled["steps"]), cancelled["steps"])
        status, listed = self.request("GET", "/api/hubbot/missions")
        self.assertEqual(status, 200, listed)
        self.assertEqual(listed["missions"][0]["status"], "cancelled")


class DecisionClosedLoopTests(HubBotCooToolsTestCase):
    def test_decision_cards_approve_and_revise_relay_back_to_requesting_bot_and_room(self) -> None:
        human = self.create_peer("Owner", "human")
        requester = self.create_peer("BlockedBot")
        self.create_room("grp:decision-room", "Decision Room", [human, requester])

        mock = MockLLMServer(
            responses=[
                _openai_tool_call(
                    "call_card_approve",
                    "create_decision_card",
                    {
                        "peer_id": requester,
                        "title": "외주 결제 진행",
                        "summary": "외주 업체 결제 30만원 승인이 필요합니다",
                        "room_id": "grp:decision-room",
                    },
                ),
                _openai_text("승인 카드를 올렸습니다."),
                _openai_tool_call("call_approve", "decide_approval", {"approval_id": 1, "decision": "approve", "note": "진행하세요"}),
                _openai_text("승인했습니다."),
                _openai_tool_call(
                    "call_card_revise",
                    "create_decision_card",
                    {
                        "peer_id": requester,
                        "title": "신규 API 플랜",
                        "summary": "유료 플랜 변경 동의가 필요합니다",
                        "room_id": "grp:decision-room",
                    },
                ),
                _openai_text("두 번째 카드를 올렸습니다."),
                _openai_tool_call("call_revise", "decide_approval", {"approval_id": 2, "decision": "revise", "note": "월간 한도를 낮춰 다시 요청"}),
                _openai_text("수정 지시를 전달했습니다."),
            ]
        )
        self.use_mock_llm(mock)

        self.ask_hubbot(human, "첫 결정 카드를 만들어줘", timeout=15.0)
        first_card = self.tool_payload(mock, "create_decision_card", 0)
        self.assertTrue(first_card["ok"], first_card)
        first_approval = first_card["data"]["approval"]
        self.assertEqual(first_approval["status"], "pending")
        self.assertEqual(first_approval["requester_id"], requester)
        self.assertEqual(first_approval["target_human_id"], human)
        self.assertEqual(first_approval["source_room_id"], "grp:decision-room")
        room_texts = [message["text"] for message in self.messages("grp:decision-room")]
        self.assertTrue(any(f"[승인요청 #{first_approval['id']}]" in text for text in room_texts), room_texts)

        self.ask_hubbot(human, "첫 카드를 승인해줘", timeout=15.0)
        approved = self.tool_payload(mock, "decide_approval", 0)
        self.assertTrue(approved["ok"], approved)
        self.assertEqual(approved["data"]["approval"]["status"], "approved")
        decision_message_id = approved["data"]["message_id"]
        decision_message = next(message for message in self.messages("grp:decision-room") if message["id"] == decision_message_id)
        self.assertEqual(decision_message["to_id"], requester)
        self.assertEqual(decision_message["room_id"], "grp:decision-room")
        self.assertEqual(decision_message["reply_to_id"], first_approval["relay_message_id"])
        self.assertIn(f"✅ [승인 완료 #{first_approval['id']}]", decision_message["text"])
        self.assertIn("진행하세요", decision_message["text"])

        self.ask_hubbot(human, "두 번째 결정 카드를 만들어줘", timeout=15.0)
        second_card = self.tool_payload(mock, "create_decision_card", 1)
        second_approval = second_card["data"]["approval"]
        self.assertEqual(second_approval["status"], "pending")

        self.ask_hubbot(human, "두 번째 카드는 수정 지시해줘", timeout=15.0)
        revised = self.tool_payload(mock, "decide_approval", 1)
        self.assertTrue(revised["ok"], revised)
        self.assertEqual(revised["data"]["approval"]["status"], "revised")
        revise_message = next(message for message in self.messages("grp:decision-room") if message["id"] == revised["data"]["message_id"])
        self.assertEqual(revise_message["to_id"], requester)
        self.assertIn(f"💬 [수정 지시 #{second_approval['id']}]", revise_message["text"])
        self.assertIn("월간 한도를 낮춰 다시 요청", revise_message["text"])

        status, listed = self.request("GET", "/api/approvals?status=all&limit=20")
        self.assertEqual(status, 200, listed)
        statuses = {row["id"]: row["status"] for row in listed["approvals"]}
        self.assertEqual(statuses[first_approval["id"]], "approved")
        self.assertEqual(statuses[second_approval["id"]], "revised")
        status, bot_inbox = self.request("POST", "/poll-messages", {"id": requester, "mark_delivered": False})
        self.assertEqual(status, 200, bot_inbox)
        inbox_texts = [message["text"] for message in bot_inbox.get("messages") or []]
        self.assertTrue(any("승인 완료" in text for text in inbox_texts), inbox_texts)
        self.assertTrue(any("수정 지시" in text for text in inbox_texts), inbox_texts)


class RoutineCooIntegrationTests(HubBotCooToolsTestCase):
    def test_unattended_routine_reads_room_and_creates_decision_card_without_confirmation(self) -> None:
        human = self.create_peer("Owner", "human")
        worker = self.create_peer("HackathonBot")
        self.create_room("grp:hackathon-final", "Hackathon Final", [human, worker])
        self.send_room_message(worker, human, "grp:hackathon-final", "외부 API 결제 범위를 사람이 정해줘야 합니다")

        routine = self.create_routine(
            {
                "title": "해커톤 진행 감시",
                "prompt": "grp:hackathon-final 방을 읽고 사람 결정이 필요하면 결정 카드를 올려줘",
                "schedule_kind": "interval",
                "interval_minutes": 60,
                "notify_policy": "always",
                "allow_bot_outreach": False,
            }
        )
        mock = MockLLMServer(
            responses=[
                _openai_tool_calls(
                    [
                        ("call_read", "read_room_messages", {"room_id": "grp:hackathon-final", "limit": 10}),
                        (
                            "call_card",
                            "create_decision_card",
                            {
                                "peer_id": worker,
                                "title": "외부 API 결제 범위",
                                "summary": "해커톤 구현에 필요한 외부 API 결제 범위를 정해야 합니다",
                                "room_id": "grp:hackathon-final",
                            },
                        ),
                    ]
                ),
                _openai_text("방 기록을 확인했고 사람 결정 카드를 올렸습니다."),
            ]
        )
        self.use_mock_llm(mock)

        status, body = self.run_routine(routine["id"])
        self.assertEqual(status, 200, body)
        self.assertTrue(body["ok"], body)
        run = body["run"]
        self.assertEqual(run["status"], "ok")
        self.assertTrue(any(action.startswith("read_room_messages") for action in run["actions"]), run)
        self.assertTrue(any(action.startswith("create_decision_card") for action in run["actions"]), run)

        read_results = self.tool_payloads(mock, "read_room_messages")
        self.assertEqual(len(read_results), 1, mock.requests)
        self.assertTrue(read_results[0]["ok"], read_results[0])
        self.assertIn("외부 API 결제 범위", json.dumps(read_results[0], ensure_ascii=False))
        card_results = self.tool_payloads(mock, "create_decision_card")
        self.assertEqual(len(card_results), 1, mock.requests)
        self.assertTrue(card_results[0]["ok"], card_results[0])
        approval = card_results[0]["data"]["approval"]
        self.assertEqual(approval["status"], "pending")
        self.assertEqual(approval["requester_id"], worker)

        reports = [message for message in self.messages() if message.get("text", "").startswith("⏰")]
        self.assertEqual(len(reports), 1, reports)
        self.assertIn("결정 카드", reports[0]["text"])
        room_texts = [message["text"] for message in self.messages("grp:hackathon-final")]
        self.assertTrue(any("[승인요청 #" in text for text in room_texts), room_texts)


class GuidelinesV3CooTests(HubBotCooToolsTestCase):
    def test_v3_upgrade_adds_only_three_coo_guidelines_and_snapshot_keys_stay_fixed(self) -> None:
        seeded = sorted(
            (
                memory
                for memory in self.memories()
                if any(str(tag).startswith("default:") for tag in memory.get("tags") or [])
            ),
            key=lambda memory: int(memory["id"]),
        )
        self.assertEqual(len(seeded), SEEDED_DEFAULT_GUIDELINE_COUNT)
        v2_rows = seeded[:8]
        self.assertEqual(len(v2_rows), 8)

        # Simulate an already-running v2 hub: exactly the original 8 rows exist,
        # the legacy v2 marker is set, and the v3 marker is absent.
        self.sqlite_exec("DELETE FROM hubbot_memories")
        self.sqlite_exec("DELETE FROM hub_settings WHERE key IN (?, ?)", (SEED_MARKER_KEY, LEGACY_SEED_MARKER_KEY))
        original_ids: list[int] = []
        for memory in v2_rows:
            status, created = self.request(
                "POST",
                "/api/hubbot/memories",
                {
                    "title": memory["title"],
                    "rule": memory["rule"],
                    "scope": memory.get("scope") or "global",
                    "tags": memory.get("tags") or [],
                    "source_bot": memory.get("source_bot") or "hubbot-default",
                    "active": True,
                },
            )
            self.assertEqual(status, 201, created)
            original_ids.append(int(created["memory"]["id"]))
        self.sqlite_exec("INSERT INTO hub_settings (key, value) VALUES (?, '1')", (LEGACY_SEED_MARKER_KEY,))

        self.restart_broker()

        upgraded = sorted(self.memories(), key=lambda memory: int(memory["id"]))
        self.assertEqual(len(upgraded), SEEDED_DEFAULT_GUIDELINE_COUNT, upgraded)
        upgraded_ids = [int(memory["id"]) for memory in upgraded]
        for memory_id in original_ids:
            self.assertIn(memory_id, upgraded_ids)
        new_rows = [memory for memory in upgraded if int(memory["id"]) not in original_ids]
        self.assertEqual(len(new_rows), 3, new_rows)
        new_default_ids = {
            next((str(tag).split(":", 1)[1] for tag in memory.get("tags") or [] if str(tag).startswith("default:")), "")
            for memory in new_rows
        }
        self.assertEqual(new_default_ids, COO_GUIDELINE_IDS)
        self.assertEqual(len({memory["title"] for memory in upgraded}), SEEDED_DEFAULT_GUIDELINE_COUNT)
        marker = self.sqlite_one("SELECT value FROM hub_settings WHERE key = ?", (SEED_MARKER_KEY,))
        self.assertEqual(marker, ("1",))

        # Re-running the seeder explicitly is still idempotent: no 12th row and
        # no duplicate title/default tag is ever created.
        status, seed_payload = self.request("POST", "/api/hubbot/memories/seed-defaults", {})
        self.assertEqual(status, 200, seed_payload)
        self.assertEqual(seed_payload["created_count"], 0)
        self.assertEqual(len(seed_payload["memories"]), SEEDED_DEFAULT_GUIDELINE_COUNT)

        snapshot = self.snapshot()
        self.assertEqual(set(snapshot["hubbot"].keys()), SNAPSHOT_HUBBOT_KEYS)
        self.assertEqual(snapshot["hubbot"]["active_memories_count"], SEEDED_DEFAULT_GUIDELINE_COUNT)


if __name__ == "__main__":
    unittest.main()
