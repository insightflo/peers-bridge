"""Bot-accessible room APIs, MCP room tools, and `grp:*` auto-registration.

The `/api/rooms*` surface sits behind Cloudflare Access browser login on deployed
hubs, so external bots with a valid Bearer `HUB_TOKEN` need the non-`/api`
aliases (`/rooms`, `/rooms/:id`) plus the legacy RPC routes (`/list-rooms`,
`/create-room`, `/update-room`) and the MCP `list_rooms` / `create_room` tools.

These tests also lock in the `grp:*` auto-registration behaviour of
`POST /send-message`: a first message registers the room (so it is visible in
the app/dashboard immediately), a soft-deleted tombstone is never resurrected,
and an invalid room id is never registered.
"""

from __future__ import annotations

import json
import os
import socket
import subprocess
import tempfile
import time
import unittest
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path
from typing import Any

REPO_ROOT = Path(__file__).resolve().parents[1]
BROKER_PATH = REPO_ROOT / "broker.remote-hub.ts"
TOKEN = "test-bot-rooms-api-token"


def _free_port() -> int:
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        return int(sock.getsockname()[1])


class BotRoomsApiTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.db_path = Path(self.tmp.name) / "peers.db"
        self.port = _free_port()
        self.base = f"http://127.0.0.1:{self.port}"
        env = os.environ.copy()
        env.update(
            {
                "CLAUDE_PEERS_PORT": str(self.port),
                "CLAUDE_PEERS_HOST": "127.0.0.1",
                "CLAUDE_PEERS_DB": str(self.db_path),
                "CLAUDE_PEERS_HUB_TOKEN": TOKEN,
            }
        )
        self.proc = subprocess.Popen(
            ["bun", str(BROKER_PATH)],
            env=env,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        deadline = time.time() + 10.0
        while time.time() < deadline:
            try:
                with urllib.request.urlopen(f"{self.base}/health", timeout=0.5) as resp:
                    if resp.status == 200:
                        return
            except Exception:
                time.sleep(0.1)
        raise RuntimeError("Broker failed to start in time")

    def tearDown(self) -> None:
        if self.proc.poll() is None:
            self.proc.terminate()
            try:
                self.proc.wait(timeout=3.0)
            except subprocess.TimeoutExpired:
                self.proc.kill()
        self.tmp.cleanup()

    # --- helpers -----------------------------------------------------------
    def _req(
        self,
        method: str,
        path: str,
        body: dict | None = None,
        *,
        authenticated: bool = True,
    ) -> tuple[int, dict]:
        headers: dict[str, str] = {}
        if authenticated:
            headers["Authorization"] = f"Bearer {TOKEN}"
        data = None
        if body is not None:
            headers["Content-Type"] = "application/json"
            data = json.dumps(body).encode("utf-8")
        req = urllib.request.Request(f"{self.base}{path}", data=data, headers=headers, method=method)
        try:
            with urllib.request.urlopen(req, timeout=5.0) as resp:
                raw = resp.read().decode("utf-8")
                return resp.status, (json.loads(raw) if raw.strip() else {})
        except urllib.error.HTTPError as err:
            try:
                raw = err.read().decode("utf-8", errors="replace")
            finally:
                err.close()
            try:
                parsed = json.loads(raw)
            except Exception:
                parsed = {"raw": raw}
            return err.code, parsed

    def _register_bot(self, name: str, pid: int) -> str:
        status, reg = self._req(
            "POST",
            "/register",
            {
                "pid": pid,
                "cwd": "/tmp",
                "git_root": None,
                "tty": None,
                "summary": name,
                "logical_name": name,
            },
        )
        self.assertEqual(status, 200)
        return reg["id"]

    def _rooms_via(self, path: str) -> list[dict]:
        status, data = self._req("GET", path)
        self.assertEqual(status, 200)
        return data["rooms"]

    def _room_ids_via(self, path: str) -> set[str]:
        return {room["id"] for room in self._rooms_via(path)}

    def _snapshot_room_ids(self) -> set[str]:
        status, snapshot = self._req("GET", "/api/snapshot")
        self.assertEqual(status, 200)
        return {room["id"] for room in snapshot["rooms"]}

    def _mcp_call(self, peer_id: str, payload: dict[str, Any]) -> tuple[int, dict, dict]:
        req = urllib.request.Request(
            f"{self.base}/mcp?peer={urllib.parse.quote(peer_id)}",
            data=json.dumps(payload).encode("utf-8"),
            headers={"Authorization": f"Bearer {TOKEN}", "Content-Type": "application/json"},
            method="POST",
        )
        with urllib.request.urlopen(req, timeout=5.0) as resp:
            raw = resp.read().decode("utf-8")
            return resp.status, dict(resp.headers), (json.loads(raw) if raw.strip() else {})

    def _mcp_tool(self, peer_id: str, request_id: int, name: str, arguments: dict) -> dict:
        _, _, res = self._mcp_call(
            peer_id,
            {"jsonrpc": "2.0", "id": request_id, "method": "tools/call",
             "params": {"name": name, "arguments": arguments}},
        )
        result = res["result"]
        payload = json.loads(result["content"][0]["text"])
        self.assertFalse(result["isError"], payload)
        return payload

    # --- direct CF-Access-safe room aliases --------------------------------
    def test_direct_room_aliases_require_bearer_and_support_crud(self) -> None:
        bot_a = self._register_bot("RoomAliasA", pid=4101)
        bot_b = self._register_bot("RoomAliasB", pid=4102)

        # Bearer auth gate parity with /tasks and /rooms/hidden (CF Access bypassed).
        status, unauth = self._req("GET", "/rooms", authenticated=False)
        self.assertEqual(status, 401)
        self.assertEqual(unauth.get("error"), "unauthorized")
        status, _ = self._req("POST", "/rooms", {"name": "x", "members": [bot_a]}, authenticated=False)
        self.assertEqual(status, 401)

        # GET /rooms without params matches the /api/rooms projection exactly.
        self.assertEqual(self._rooms_via("/rooms"), self._rooms_via("/api/rooms"))

        status, created = self._req(
            "POST",
            "/rooms",
            {"id": "grp:alias-sprint", "name": "Alias Sprint", "members": [bot_a, bot_b]},
        )
        self.assertEqual(status, 201)
        self.assertEqual(created["id"], "grp:alias-sprint")
        self.assertEqual(created["name"], "Alias Sprint")
        self.assertEqual(created["members"], [bot_a, bot_b])
        self.assertIn("grp:alias-sprint", self._room_ids_via("/rooms"))
        self.assertIn("grp:alias-sprint", self._room_ids_via("/api/rooms"))

        # ?kind=grp&q=... filters on kind and case-insensitive id/name substring.
        filtered = self._rooms_via("/rooms?kind=grp&q=ALIAS-SPR")
        self.assertEqual([room["id"] for room in filtered], ["grp:alias-sprint"])
        self.assertEqual(self._rooms_via("/rooms?kind=task&q=alias-spr"), [])
        self.assertEqual(len(self._rooms_via("/rooms?kind=grp")), 1)
        self.assertEqual(len(self._rooms_via("/rooms?q=alias%20sprint")), 1)
        self.assertEqual(self._rooms_via("/rooms?q=nothing-matches-this"), [])

        # PATCH /rooms/:id (non-/api path) renames the room.
        status, patched = self._req("PATCH", "/rooms/grp:alias-sprint", {"name": "Alias Sprint v2"})
        self.assertEqual(status, 200)
        self.assertEqual(patched["name"], "Alias Sprint v2")
        self.assertEqual(self._rooms_via("/rooms")[0]["name"], "Alias Sprint v2")

        # A static sub-path must still win over the dynamic `/rooms/:id` matcher.
        status, hidden = self._req("GET", "/rooms/hidden")
        self.assertEqual(status, 200)
        self.assertTrue(hidden["ok"])

        # DELETE /rooms/:id (non-/api path) soft-deletes the room.
        status, deleted = self._req("DELETE", "/rooms/grp:alias-sprint")
        self.assertEqual(status, 200)
        self.assertTrue(deleted["ok"])
        self.assertNotIn("grp:alias-sprint", self._room_ids_via("/rooms"))
        self.assertNotIn("grp:alias-sprint", self._room_ids_via("/api/rooms"))

    # --- legacy non-/api bot RPC routes ------------------------------------
    def test_legacy_list_create_and_update_room_rpc(self) -> None:
        bot_a = self._register_bot("RpcRoomA", pid=4111)
        bot_b = self._register_bot("RpcRoomB", pid=4112)

        status, listed = self._req("POST", "/list-rooms", {})
        self.assertEqual(status, 200)
        self.assertEqual(listed["rooms"], [])

        status, created = self._req(
            "POST",
            "/create-room",
            {"id": "grp:rpc-sprint", "name": "RPC Sprint", "members": [bot_a], "bot_relay": True},
        )
        self.assertEqual(status, 201)
        self.assertEqual(created["id"], "grp:rpc-sprint")
        self.assertTrue(created["bot_relay"])
        # Response shape must match `POST /api/rooms` identically.
        status, via_api = self._req(
            "POST",
            "/api/rooms",
            {"id": "grp:rpc-sprint", "name": "RPC Sprint", "members": [bot_a], "bot_relay": True},
        )
        self.assertEqual(status, 201)
        self.assertEqual(set(created.keys()), set(via_api.keys()))
        # ...and the new room is immediately visible in the live snapshot.
        self.assertIn("grp:rpc-sprint", self._snapshot_room_ids())

        status, second = self._req(
            "POST",
            "/create-room",
            {"id": "grp:rpc-release", "name": "RPC Release Train", "members": [bot_a, bot_b]},
        )
        self.assertEqual(status, 201)

        status, all_rooms = self._req("POST", "/list-rooms", {})
        self.assertEqual(status, 200)
        self.assertEqual({room["id"] for room in all_rooms["rooms"]}, {"grp:rpc-sprint", "grp:rpc-release"})

        status, grp_rooms = self._req("POST", "/list-rooms", {"kind": "grp", "q": "release"})
        self.assertEqual(status, 200)
        self.assertEqual([room["id"] for room in grp_rooms["rooms"]], ["grp:rpc-release"])

        status, task_rooms = self._req("POST", "/list-rooms", {"kind": "task"})
        self.assertEqual(status, 200)
        self.assertEqual(task_rooms["rooms"], [])

        # /update-room requires a non-empty id and patches in place.
        status, err = self._req("POST", "/update-room", {"name": "no id"})
        self.assertEqual(status, 400)
        self.assertEqual(err.get("message"), "id is required")

        status, updated = self._req("PATCH", "/rooms/grp:rpc-release", {"members": [bot_a]})
        self.assertEqual(status, 200)
        self.assertEqual(updated["members"], [bot_a])

        status, updated = self._req("POST", "/update-room", {"id": "grp:rpc-release", "name": "RPC Release v2"})
        self.assertEqual(status, 200)
        self.assertEqual(updated["id"], "grp:rpc-release")
        self.assertEqual(updated["name"], "RPC Release v2")
        names = {room["id"]: room["name"] for room in self._rooms_via("/api/rooms")}
        self.assertEqual(names["grp:rpc-release"], "RPC Release v2")

    # --- MCP room tools ----------------------------------------------------
    def test_mcp_list_rooms_and_create_room(self) -> None:
        bot_a = self._register_bot("McpRoomA", pid=4121)
        self._register_bot("McpRoomB", pid=4122)

        status, _, res_init = self._mcp_call(
            bot_a, {"jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {"protocolVersion": "2025-03-26"}}
        )
        self.assertEqual(status, 200)
        self.assertEqual(res_init["result"]["serverInfo"]["name"], "peers-bridge")

        _, _, res_tools = self._mcp_call(bot_a, {"jsonrpc": "2.0", "id": 2, "method": "tools/list", "params": {}})
        tool_names = {tool["name"] for tool in res_tools["result"]["tools"]}
        self.assertIn("list_rooms", tool_names)
        self.assertIn("create_room", tool_names)

        listed = self._mcp_tool(bot_a, 3, "list_rooms", {})
        self.assertEqual(listed["rooms"], [])

        created = self._mcp_tool(
            bot_a,
            4,
            "create_room",
            {"name": "MCP Sprint", "id": "grp:mcp-sprint", "members": ["McpRoomA", "McpRoomB"], "bot_relay": True},
        )
        self.assertEqual(created["id"], "grp:mcp-sprint")
        self.assertEqual(created["name"], "MCP Sprint")
        self.assertEqual(created["members"], [bot_a, self._peer_id("McpRoomB")])
        self.assertTrue(created["bot_relay"])
        self.assertIn("grp:mcp-sprint", self._snapshot_room_ids())

        listed = self._mcp_tool(bot_a, 5, "list_rooms", {"kind": "grp", "q": "mcp spr"})
        self.assertEqual([room["id"] for room in listed["rooms"]], ["grp:mcp-sprint"])
        filtered = self._mcp_tool(bot_a, 6, "list_rooms", {"q": "nothing-matches-this"})
        self.assertEqual(filtered["rooms"], [])

    def _peer_id(self, alias: str) -> str:
        status, peers = self._req("GET", "/api/peers")
        self.assertEqual(status, 200)
        return next(p["id"] for p in peers["peers"] if p["alias"] == alias)

    # --- grp:* auto-registration on first message --------------------------
    def test_send_message_auto_registers_grp_room(self) -> None:
        bot_a = self._register_bot("AutoTopicA", pid=4131)
        bot_b = self._register_bot("AutoTopicB", pid=4132)

        self.assertNotIn("grp:auto-topic", self._room_ids_via("/api/rooms"))
        status, sent = self._req(
            "POST",
            "/send-message",
            {"from_id": bot_a, "to_id": bot_b, "text": "첫 그룹 메시지", "room_id": "grp:auto-topic"},
        )
        self.assertEqual(status, 200)
        self.assertTrue(sent["ok"], sent)

        rooms = {room["id"]: room for room in self._rooms_via("/rooms")}
        self.assertIn("grp:auto-topic", rooms)
        created = rooms["grp:auto-topic"]
        self.assertEqual(created["name"], "auto-topic")
        self.assertEqual(created["members"], [bot_a, bot_b])
        self.assertFalse(created["bot_relay"])
        # Visible through the Cloudflare-protected API and the live snapshot too.
        self.assertIn("grp:auto-topic", self._room_ids_via("/api/rooms"))
        self.assertIn("grp:auto-topic", self._snapshot_room_ids())

        # Second message in the same room must not duplicate or reset it.
        status, _ = self._req(
            "POST",
            "/send-message",
            {"from_id": bot_b, "to_id": bot_a, "text": "두번째 그룹 메시지", "room_id": "grp:auto-topic"},
        )
        self.assertEqual(status, 200)
        self.assertEqual(
            [room["id"] for room in self._rooms_via("/api/rooms")].count("grp:auto-topic"),
            1,
        )

    def test_send_message_creates_group_room_for_human_sender(self) -> None:
        bot_a = self._register_bot("AutoHumanA", pid=4133)
        status, human = self._req(
            "POST",
            "/api/peers",
            {"alias": "AutoOperator", "role": "human", "summary": "Human Operator"},
        )
        self.assertEqual(status, 201)

        status, sent = self._req(
            "POST",
            "/send-message",
            {"from_id": human["id"], "to_id": bot_a, "text": "사람이 보낸 그룹 메시지", "room_id": "grp:human-topic"},
        )
        self.assertEqual(status, 200)
        self.assertTrue(sent["ok"], sent)

        rooms = {room["id"]: room for room in self._rooms_via("/api/rooms")}
        self.assertIn("grp:human-topic", rooms)
        # Human participants are never recorded as room members.
        self.assertEqual(rooms["grp:human-topic"]["members"], [bot_a])

    def test_send_message_does_not_resurrect_deleted_room(self) -> None:
        bot_a = self._register_bot("DeletedTopicA", pid=4141)
        bot_b = self._register_bot("DeletedTopicB", pid=4142)

        status, created = self._req(
            "POST",
            "/rooms",
            {"id": "grp:deleted-topic", "name": "Deleted Topic", "members": [bot_a, bot_b]},
        )
        self.assertEqual(status, 201)
        status, _ = self._req("DELETE", "/rooms/grp:deleted-topic")
        self.assertEqual(status, 200)
        self.assertNotIn("grp:deleted-topic", self._room_ids_via("/rooms"))

        status, sent = self._req(
            "POST",
            "/send-message",
            {"from_id": bot_a, "to_id": bot_b, "text": "부활하면 안 되는 메시지", "room_id": "grp:deleted-topic"},
        )
        self.assertEqual(status, 200)
        self.assertTrue(sent["ok"], sent)

        self.assertNotIn("grp:deleted-topic", self._room_ids_via("/rooms"))
        self.assertNotIn("grp:deleted-topic", self._room_ids_via("/api/rooms"))
        self.assertNotIn("grp:deleted-topic", self._snapshot_room_ids())

    def test_send_message_invalid_room_id_is_not_registered(self) -> None:
        bot_a = self._register_bot("InvalidRoomA", pid=4151)
        bot_b = self._register_bot("InvalidRoomB", pid=4152)

        status, sent = self._req(
            "POST",
            "/send-message",
            {"from_id": bot_a, "to_id": bot_b, "text": "잘못된 방 id", "room_id": "grp-hackathon"},
        )
        self.assertEqual(status, 200)
        self.assertTrue(sent["ok"], sent)

        room_ids = self._room_ids_via("/api/rooms")
        self.assertNotIn("grp-hackathon", room_ids)
        self.assertEqual(room_ids, set())
        self.assertEqual(self._snapshot_room_ids(), set())


if __name__ == "__main__":
    unittest.main()
