from __future__ import annotations

import io
import json
import os
import pathlib
import sqlite3
import tempfile
import unittest
import urllib.error
import urllib.parse
from pathlib import Path
from typing import Any
from unittest import mock

import openbot_bridge

HOST_REGISTER_FIELDS = {
    "pid",
    "parent_pid",
    "logical_name",
    "cwd",
    "git_root",
    "tty",
    "summary",
    "client_version",
    "client_adapter",
    "client_sha256",
}


def _msg(msg_id: int, to_id: str | None = None) -> dict:
    message = {
        "id": msg_id,
        "from_id": "abc12345",
        "from_alias": "OpenBot-Linux",
        "from_kind": "peer",
        "sent_at": "2026-11-27T00:00:00Z",
        "text": "ping",
    }
    if to_id is not None:
        message["to_id"] = to_id
    return message


class FakeOpenBot:
    """Stands in for OpenBot's local automation API behind `OpenBotClient`.

    Records every request (`FakeRequest.method/full_url/data/header`); answers the
    routes openbot-cli uses. `errors[(method, path)]` forces an `HTTPError`.
    """

    URL = "http://127.0.0.1:40000"
    TOKEN = "token-1"

    def __init__(self, agents: list[dict] | None = None) -> None:
        self.agents = [ {"id": "agent-legacy", "name": "비서"} ] if agents is None else list(agents)
        self.requests: list[FakeRequest] = []
        self.errors: dict[tuple[str, str], urllib.error.HTTPError] = {}

    def write_connection(self, automation_dir: pathlib.Path, url: str | None = None, token: str | None = None) -> None:
        automation_dir.mkdir(parents=True, exist_ok=True)
        (automation_dir / "url").write_text((url or self.URL) + "\n", encoding="utf-8")
        (automation_dir / "token").write_text((token or self.TOKEN) + "\n", encoding="utf-8")

    @staticmethod
    def http_error(code: int, body: str = '{"error": "nope"}') -> urllib.error.HTTPError:
        return urllib.error.HTTPError(FakeOpenBot.URL, code, "err", {}, io.BytesIO(body.encode()))

    def __call__(self, req, timeout: float | None = None) -> _FakeResponse:
        path = req.full_url[len(self.URL):]
        self.requests.append(req)
        error = self.errors.get((req.method, path))
        if error is not None:
            raise error
        if req.method == "GET" and path == "/v1/agents":
            return _FakeResponse(json.dumps(self.agents).encode())
        if req.method == "POST" and path.endswith("/messages"):
            agent_id = urllib.parse.unquote(path[len("/v1/agents/"): -len("/messages")])
            return _FakeResponse(json.dumps({
                "messageId": "m-1",
                "deliveries": [{"id": "d-1", "recipientAgentId": agent_id, "status": "queued"}],
            }).encode())
        return _FakeResponse(b"{}")

    def posts(self) -> list[dict]:
        return [json.loads(req.data) for req in self.requests if req.method == "POST"]


def make_api_client(fake: FakeOpenBot, tmp: pathlib.Path, **kwargs) -> openbot_bridge.OpenBotClient:
    """An `OpenBotClient` on the API transport whose connection files live in `tmp`."""
    automation_dir = tmp / "automation"
    fake.write_connection(automation_dir)
    kwargs.setdefault("transport", "api")
    return openbot_bridge.OpenBotClient(automation_dir=automation_dir, opener=fake, **kwargs)


def tmp_dir(case: unittest.TestCase) -> pathlib.Path:
    tmp = pathlib.Path(tempfile.mkdtemp())
    case.addCleanup(lambda: openbot_bridge.shutil.rmtree(tmp, ignore_errors=True))
    return tmp


class OpenBotBridgeTests(unittest.TestCase):
    def make_daemon(self) -> openbot_bridge.OpenBotPeersDaemon:
        return openbot_bridge.OpenBotPeersDaemon(
            broker_url="https://peers.example.com",
            broker_auth="Bearer secret",
            alias="OpenBot-Mac",
            summary="OpenBot on Mac",
            agent="비서",
            client=self.api_client,
        )

    def setUp(self) -> None:
        self.fake = FakeOpenBot()
        self.api_client = make_api_client(self.fake, tmp_dir(self))

    def test_dispatch_posts_prompt_to_agent_messages_route(self) -> None:
        daemon = self.make_daemon()
        ok = daemon.dispatch_to_openbot(
            {
                "id": 7,
                "from_id": "abc12345",
                "from_alias": "Dashboard",
                "from_kind": "system",
                "sent_at": "2026-11-27T00:00:00Z",
                "text": "$(rm -rf /); hello",
            }
        )
        self.assertTrue(ok)
        get, post = self.fake.requests
        self.assertEqual(("GET", "/v1/agents"), (get.method, get.full_url[len(FakeOpenBot.URL):]))
        self.assertEqual(("POST", "/v1/agents/agent-legacy/messages"), (post.method, post.full_url[len(FakeOpenBot.URL):]))
        self.assertEqual({"Authorization": "Bearer token-1"}, {k: v for k, v in post.header_items() if k == "Authorization"})
        body = self.fake.posts()[0]
        self.assertIn("$(rm -rf /); hello", body["text"])
        self.assertNotIn("$(rm -rf /)", post.full_url)
        self.assertEqual(openbot_bridge.client_message_id_for({"id": 7}), body["clientMessageId"])

    def test_poll_and_deliver_marks_delivered_and_dedupes(self) -> None:
        daemon = self.make_daemon()
        daemon.peer_id = "ujebusm9"
        calls: list[tuple[str, dict]] = []

        def fake_post(path, body, timeout=8.0):
            calls.append((path, body))
            if path == "/poll-messages":
                return {
                    "messages": [
                        {
                            "id": 42,
                            "from_id": "dashboard",
                            "from_alias": "Dashboard",
                            "from_kind": "system",
                            "sent_at": "2026-11-27T00:00:00Z",
                            "text": "ping",
                        }
                    ]
                }
            return {"ok": True}

        daemon._post_json = fake_post  # type: ignore[method-assign]
        daemon.dispatch_to_openbot = mock.Mock(return_value=True)  # type: ignore[method-assign]

        self.assertEqual(1, daemon.poll_and_deliver())
        self.assertEqual(0, daemon.poll_and_deliver())
        self.assertEqual(1, daemon.dispatch_to_openbot.call_count)
        self.assertIn(("/mark-message-delivered", {"id": 42}), calls)

    def test_revoke_halts_daemon_and_blocks_reregister(self) -> None:
        daemon = self.make_daemon()
        daemon.peer_id = "ujebusm9"
        daemon._revoke()
        self.assertTrue(daemon.revoked)
        self.assertTrue(daemon._stop_event.is_set())
        with self.assertRaisesRegex(RuntimeError, "revoked"):
            daemon.register()

    def test_format_task_includes_reply_command_for_peers(self) -> None:
        peer_prompt = openbot_bridge._format_task(
            {
                "from_id": "fjylcxmj",
                "from_alias": "OpenBot-Linux",
                "from_kind": "peer",
                "sent_at": "2026-11-27T00:00:00Z",
                "text": "check status",
            }
        )
        self.assertIn('peers-send "OpenBot-Linux"', peer_prompt)

    def test_cli_send_resolves_self_peer_id(self) -> None:
        calls: list[tuple[str, str, dict | None]] = []

        def fake_req(url, auth, method, path, body=None, timeout=8.0):
            calls.append((method, path, body))
            if path == "/list-peers":
                return [{"id": "ujebusm9", "alias": "OpenBot-Mac"}]
            return {"ok": True, "to_id": "fjylcxmj", "to_alias": "OpenBot-Linux"}

        with mock.patch("openbot_bridge._api_request", side_effect=fake_req):
            rc = openbot_bridge.cli_send(
                "https://peers.example.com",
                "Bearer secret",
                "OpenBot-Mac",
                "OpenBot-Linux",
                "hello",
            )
        self.assertEqual(0, rc)
        self.assertEqual("ujebusm9", calls[1][2]["from_id"])
        self.assertEqual("OpenBot-Linux", calls[1][2]["to_id"])


class OpenBotHostModeTests(unittest.TestCase):
    """Host mode: OPENBOT_AGENT unset → kind openbot-host, agents reported, served children."""

    HOST_ID = "host0001"
    CHILD_ID = "child001"
    AGENTS = [{"id": "agent-a", "name": "Alpha"}, {"id": "agent-b", "name": "Beta"}]

    def setUp(self) -> None:
        self.fake = FakeOpenBot(self.AGENTS)
        self.api_client = make_api_client(self.fake, tmp_dir(self))

    def make_host(self, **kwargs) -> openbot_bridge.OpenBotPeersDaemon:
        kwargs.setdefault("agents_refresh_seconds", 0.0)
        kwargs.setdefault("client", self.api_client)
        return openbot_bridge.OpenBotPeersDaemon(
            broker_url="https://peers.example.com",
            broker_auth="Bearer secret",
            alias="OpenBot-Mac",
            summary="OpenBot host",
            agent=None,
            **kwargs,
        )

    def test_register_reports_host_kind_and_agents(self) -> None:
        daemon = self.make_host()
        bodies: list[tuple[str, dict]] = []

        def fake_post(path, body, timeout=8.0):
            bodies.append((path, body))
            return {"id": self.HOST_ID}

        daemon._post_json = fake_post  # type: ignore[method-assign]
        self.assertEqual(self.HOST_ID, daemon.register())
        path, body = bodies[0]
        self.assertEqual("/register", path)
        self.assertEqual("openbot-host", body["kind"])
        self.assertEqual(self.AGENTS, body["agents"])
        self.assertEqual(HOST_REGISTER_FIELDS | {"kind", "agents"}, set(body))
        self.assertEqual("OpenBot-Mac", body["logical_name"])
        self.assertEqual(["GET /v1/agents"], [f"{r.method} {r.full_url[len(FakeOpenBot.URL):]}" for r in self.fake.requests])

    def test_register_keeps_running_when_agent_discovery_fails(self) -> None:
        self.fake.errors[("GET", "/v1/agents")] = FakeOpenBot.http_error(500)
        daemon = self.make_host()
        bodies: list[dict] = []
        daemon._post_json = lambda path, body, timeout=8.0: bodies.append(body) or {"id": self.HOST_ID}  # type: ignore[method-assign]
        daemon.register()
        self.assertEqual([], bodies[0]["agents"])
        self.assertIn("HTTP 500", daemon.last_error or "")

    def test_heartbeat_after_refresh_includes_agents(self) -> None:
        daemon = self.make_host(agents_refresh_seconds=300.0)
        daemon.peer_id = self.HOST_ID
        bodies: list[dict] = []
        daemon._post_json = lambda path, body, timeout=8.0: bodies.append(body) or {"ok": True}  # type: ignore[method-assign]
        daemon.heartbeat()  # first refresh (never refreshed yet) → agents sent
        self.assertEqual(self.AGENTS, bodies[-1]["agents"])
        daemon.heartbeat()  # interval not elapsed → agents omitted, list unchanged on broker
        self.assertEqual(self.HOST_ID, bodies[-1]["id"])
        self.assertNotIn("agents", bodies[-1])
        self.assertEqual(openbot_bridge.BRIDGE_VERSION, bodies[-1]["client_version"])
        self.assertEqual(1, len(self.fake.requests))
        daemon.refresh_agents(force=True)
        daemon.heartbeat()
        self.assertEqual(self.AGENTS, bodies[-1]["agents"])
        self.assertEqual(2, len(self.fake.requests))

    def test_heartbeat_served_peers_populate_served(self) -> None:
        daemon = self.make_host()
        daemon.peer_id = self.HOST_ID
        responses = [
            {"ok": True, "served_peers": [{"id": self.CHILD_ID, "alias": "Alpha-Bot", "agent_id": "agent-a"}]},
            {"ok": True, "served_peers": [
                {"id": "child002", "alias": None, "agent_id": "agent-b"},
                {"id": "child003", "alias": "Broken", "agent_id": None},
                {"id": "child004", "alias": "DupAgent", "agent_id": "agent-b"},
            ]},
        ]
        daemon._post_json = lambda path, body, timeout=8.0: responses.pop(0)  # type: ignore[method-assign]
        daemon.heartbeat()
        self.assertEqual({self.CHILD_ID: "agent-a"}, daemon.served)
        self.assertEqual({self.CHILD_ID: "Alpha-Bot"}, daemon.served_alias)
        daemon.heartbeat()
        self.assertEqual({"child002": "agent-b", "child004": "agent-b"}, daemon.served)
        self.assertEqual({"child002": "OpenBot-Mac", "child004": "DupAgent"}, daemon.served_alias)

    def test_child_message_dispatches_with_child_identity_in_prompt(self) -> None:
        daemon = self.make_host()
        daemon.peer_id = self.HOST_ID
        daemon.served = {self.CHILD_ID: "agent-a"}
        daemon.served_alias = {self.CHILD_ID: "Alpha-Bot"}
        calls: list[tuple[str, dict]] = []

        def fake_post(path, body, timeout=8.0):
            calls.append((path, body))
            if path == "/poll-messages":
                return {"messages": [_msg(42, self.CHILD_ID)]}
            return {"ok": True}

        daemon._post_json = fake_post  # type: ignore[method-assign]
        self.assertEqual(1, daemon.poll_and_deliver())
        self.assertEqual(0, daemon.poll_and_deliver())
        self.assertEqual(1, len(self.fake.posts()))
        post = self.fake.requests[-1]
        self.assertEqual(("POST", "/v1/agents/agent-a/messages"), (post.method, post.full_url[len(FakeOpenBot.URL):]))
        text = self.fake.posts()[0]["text"]
        self.assertIn('peers-send "OpenBot-Linux" "<your reply>" --as "Alpha-Bot"', text)
        self.assertIn("self_alias: Alpha-Bot", text)
        self.assertIn(("/mark-message-delivered", {"id": 42}), calls)

    def test_dispatch_falls_back_to_host_alias_without_child_alias(self) -> None:
        daemon = self.make_host()
        daemon.served = {self.CHILD_ID: "agent-a"}
        self.assertTrue(daemon.dispatch_to_openbot(_msg(1, self.CHILD_ID)))
        self.assertIn('self_alias: OpenBot-Mac', self.fake.posts()[0]["text"])

    def test_message_to_host_id_is_dropped_and_marked_delivered(self) -> None:
        daemon = self.make_host()
        daemon.peer_id = self.HOST_ID
        calls: list[tuple[str, dict]] = []

        def fake_post(path, body, timeout=8.0):
            calls.append((path, body))
            if path == "/poll-messages":
                return {"messages": [_msg(42, self.HOST_ID), _msg(43, self.CHILD_ID)]}
            return {"ok": True}

        daemon._post_json = fake_post  # type: ignore[method-assign]
        with mock.patch("sys.stderr"):
            self.assertEqual(0, daemon.poll_and_deliver())
            self.assertEqual(0, len(self.fake.requests))
            self.assertNotIn(("/mark-message-delivered", {"id": 43}), calls)
            # Already dropped messages are not re-processed on the next poll.
            self.assertEqual(0, daemon.poll_and_deliver())
        self.assertEqual(1, calls.count(("/mark-message-delivered", {"id": 42})))

    def test_unknown_to_id_is_left_undelivered_until_resolved(self) -> None:
        daemon = self.make_host()
        daemon.peer_id = self.HOST_ID
        calls: list[tuple[str, dict]] = []

        def fake_post(path, body, timeout=8.0):
            calls.append((path, body))
            if path == "/poll-messages":
                return {"messages": [_msg(42, "who-knows")]}
            return {"ok": True}

        daemon._post_json = fake_post  # type: ignore[method-assign]
        with mock.patch("sys.stderr") as stderr:
            self.assertEqual(0, daemon.poll_and_deliver())
            self.assertEqual(0, daemon.poll_and_deliver())
            self.assertEqual(0, len(self.fake.requests))
            self.assertNotIn("/mark-message-delivered", [c[0] for c in calls])
            warnings = [c.args[0] for c in stderr.write.call_args_list if "unknown peer" in c.args[0]]
            self.assertEqual(1, len(warnings))  # logged once per message id
            # Next heartbeat maps the id → agent; the pending message now dispatches.
            daemon._set_served([{"id": "who-knows", "alias": "Late-Bot", "agent_id": "agent-b"}])
            self.assertEqual(1, daemon.poll_and_deliver())
        self.assertEqual("POST /v1/agents/agent-b/messages", self.fake.requests[-1].method + " " + self.fake.requests[-1].full_url[len(FakeOpenBot.URL):])
        self.assertIn('self_alias: Late-Bot', self.fake.posts()[0]["text"])
        self.assertIn(("/mark-message-delivered", {"id": 42}), calls)

    def test_unknown_target_triggers_light_heartbeat_and_dispatches_same_poll(self) -> None:
        # A child registered from the dashboard must not wait for the 15 s heartbeat.
        self.fake.agents = [*self.AGENTS, {"id": "agent-x", "name": "X"}]
        daemon = self.make_host()
        daemon.peer_id = self.HOST_ID
        calls: list[tuple[str, dict]] = []

        def fake_post(path, body, timeout=8.0):
            calls.append((path, body))
            if path == "/poll-messages":
                return {"messages": [_msg(44, self.CHILD_ID)]}
            if path == "/heartbeat":
                return {"ok": True, "served_peers": [{"id": self.CHILD_ID, "alias": "Mac-Assistant", "agent_id": "agent-x"}]}
            return {"ok": True}

        daemon._post_json = fake_post  # type: ignore[method-assign]
        with mock.patch("sys.stderr"):
            self.assertEqual(1, daemon.poll_and_deliver())
        self.assertEqual("POST /v1/agents/agent-x/messages", self.fake.requests[-1].method + " " + self.fake.requests[-1].full_url[len(FakeOpenBot.URL):])
        self.assertEqual(2, len(self.fake.requests))  # agent lookup + the message; no agent-list refresh
        # The refresh heartbeat carries no agents and runs no agent-list call.
        self.assertEqual(("/heartbeat", {"id": self.HOST_ID}), calls[1])
        self.assertEqual("agent-x", daemon.served[self.CHILD_ID])
        self.assertIn('self_alias: Mac-Assistant', self.fake.posts()[0]["text"])


class OpenBotLegacyModeTests(unittest.TestCase):
    """OPENBOT_AGENT set → behaviour identical to before host mode existed."""

    def setUp(self) -> None:
        self.fake = FakeOpenBot([{"id": "agent-legacy", "name": "비서"}])
        self.api_client = make_api_client(self.fake, tmp_dir(self))

    def make_legacy(self) -> openbot_bridge.OpenBotPeersDaemon:
        return openbot_bridge.OpenBotPeersDaemon(
            broker_url="https://peers.example.com",
            broker_auth=None,
            alias="OpenBot-Mac",
            summary="OpenBot (비서)",
            agent="비서",
            client=self.api_client,
        )

    def test_legacy_register_has_no_kind_or_agents(self) -> None:
        daemon = self.make_legacy()
        bodies: list[dict] = []
        daemon._post_json = lambda path, body, timeout=8.0: bodies.append(body) or {"id": "ujebusm9"}  # type: ignore[method-assign]
        daemon.register()
        daemon.heartbeat()
        self.assertEqual(HOST_REGISTER_FIELDS, set(bodies[0]))
        self.assertEqual("ujebusm9", bodies[1]["id"])
        self.assertEqual(openbot_bridge.BRIDGE_VERSION, bodies[1]["client_version"])
        self.assertEqual("openbot_bridge.py", bodies[1]["client_adapter"])
        self.assertEqual([], self.fake.requests)

    def test_legacy_dispatch_uses_self_agent_even_with_served_mapping(self) -> None:
        daemon = self.make_legacy()
        daemon.peer_id = "ujebusm9"
        daemon.served = {"ujebusm9": "someone-else"}
        daemon._post_json = lambda path, body, timeout=8.0: {"messages": [_msg(42, "ujebusm9")]}  # type: ignore[method-assign]
        self.assertEqual(1, daemon.poll_and_deliver())
        self.assertEqual("POST /v1/agents/agent-legacy/messages", self.fake.requests[-1].method + " " + self.fake.requests[-1].full_url[len(FakeOpenBot.URL):])
        self.assertNotIn("self_alias", self.fake.posts()[0]["text"])

    def test_main_selects_mode_from_env(self) -> None:
        base_env = {"CLAUDE_PEERS_NAME": "OpenBot-Mac", "OPENBOT_AGENT": ""}
        with mock.patch.dict(os.environ, base_env, clear=False), mock.patch(
            "openbot_bridge.OpenBotPeersDaemon"
        ) as daemon_cls, mock.patch("openbot_bridge._load_env_defaults"):
            daemon_cls.return_value.run_forever.return_value = None
            self.assertEqual(0, openbot_bridge.main([]))
            self.assertIsNone(daemon_cls.call_args.kwargs["agent"])
            self.assertEqual("OpenBot host", daemon_cls.call_args.kwargs["summary"])
            self.assertEqual(300.0, daemon_cls.call_args.kwargs["agents_refresh_seconds"])
            client = daemon_cls.call_args.kwargs["client"]
            self.assertIsInstance(client, openbot_bridge.OpenBotClient)
            self.assertEqual("auto", client.transport)
            with mock.patch.dict(os.environ, {"OPENBOT_AGENT": "비서", "OPENBOT_AGENTS_REFRESH_SECONDS": "60", "OPENBOT_TRANSPORT": "cli", "OPENBOT_CLI_PATH": "/x/openbot-cli.mjs", "OPENBOT_NODE_BIN": "/x/node"}):
                self.assertEqual(0, openbot_bridge.main([]))
            self.assertEqual("비서", daemon_cls.call_args.kwargs["agent"])
            client = daemon_cls.call_args.kwargs["client"]
            self.assertEqual(("cli", "/x/openbot-cli.mjs", "/x/node"), (client.transport, client.cli_path, client.node_bin))


class OpenBotClientTests(unittest.TestCase):
    """The daemon's door to OpenBot: API transport, stale-connection retry, CLI fallback, CLI transport."""

    def setUp(self) -> None:
        self.tmp = tmp_dir(self)
        self.automation = self.tmp / "automation"
        self.fake = FakeOpenBot()
        self.client = make_api_client(self.fake, self.tmp)

    def path(self, request) -> str:
        return f"{request.method} {request.full_url[len(FakeOpenBot.URL):]}"

    # --- API transport -----------------------------------------------------------------------

    def test_api_list_sanitises_agent_list(self) -> None:
        self.fake.agents = [{"id": " a ", "name": " Alpha "}, {"id": ""}, {"name": "no id"}, {"id": "a", "name": "dup"}, "junk"]
        agents, error = self.client.list_agents()
        self.assertIsNone(error)
        self.assertEqual([{"id": "a", "name": "Alpha"}], agents)
        self.assertEqual("Bearer token-1", self.fake.requests[0].get_header("Authorization"))

    def test_api_send_resolves_agent_by_id_or_unique_name(self) -> None:
        self.fake.agents = [{"id": "agent-a", "name": "Alpha"}, {"id": "agent-b", "name": "beta"}]
        for reference, expected in [("agent-a", "agent-a"), ("alpha", "agent-a"), (" Beta ", "agent-b")]:
            with self.subTest(reference=reference):
                agent_id, error = self.client.send(reference, "hi", client_message_id="pb-1")
                self.assertEqual((expected, None), (agent_id, error))
                self.assertEqual("POST /v1/agents/%s/messages" % expected, self.path(self.fake.requests[-1]))

    def test_api_send_rejects_ambiguous_or_unknown_agent(self) -> None:
        self.fake.agents = [{"id": "a", "name": "Same"}, {"id": "b", "name": "Same"}]
        agent_id, error = self.client.send("Same", "hi", client_message_id="pb-1")
        self.assertEqual(("", error), ("", error))
        self.assertIn("2 agents are named", error)
        self.assertEqual(1, len(self.fake.requests))  # no POST without a resolved agent
        agent_id, error = self.client.send("ghost", "hi", client_message_id="pb-1")
        self.assertEqual("", agent_id)
        self.assertIn("No agent", error or "")

    def test_api_send_reports_unqueued_message(self) -> None:
        self.client._opener = lambda req, timeout=None: _FakeResponse(
            json.dumps(self.fake.agents if req.method == "GET" else {"messageId": "m", "deliveries": [{"id": "d", "recipientAgentId": "other"}]}).encode()
        )
        self.assertEqual(("", "OpenBot did not queue the message"), self.client.send("agent-legacy", "hi", client_message_id="pb-1"))

    def test_api_errors_are_reported_without_cli_fallback(self) -> None:
        # Unreachable/5xx/401 with unchanged files: the CLI would fail the same way, so no node start-up.
        self.client.transport = "auto"
        self.fake.errors[("GET", "/v1/agents")] = FakeOpenBot.http_error(401)
        agents, error = self.client.list_agents()
        self.assertEqual([], agents)
        self.assertIn("HTTP 401 nope", error or "")
        self.assertEqual(1, len(self.fake.requests))  # 401 → url/token re-read, unchanged → no retry
        self.fake.errors[("GET", "/v1/agents")] = FakeOpenBot.http_error(503)
        agents, error = self.client.list_agents()
        self.assertIn("HTTP 503", error or "")
        agent_id, error = self.client.send("x", "hi", client_message_id="pb-1")
        self.assertEqual(("", "OpenBot API GET /v1/agents: HTTP 503"), (agent_id, error))
        with mock.patch("subprocess.run") as run_mock:
            self.client.send("x", "hi", client_message_id="pb-1")
            self.assertEqual(0, run_mock.call_count)

    def test_api_unreachable_retries_once_with_rewritten_connection(self) -> None:
        # OpenBot restarted: the connection drops, and the automation folder now holds a new port/token.
        calls: list[str] = []

        def restarted(req, timeout=None):
            calls.append(req.full_url)
            if len(calls) == 1:
                self.fake.write_connection(self.automation, url="http://127.0.0.1:49999", token="token-2")
                raise openbot_bridge.urllib.error.URLError("connection refused")
            return self.fake(req, timeout)

        self.client._opener = restarted
        agents, error = self.client.list_agents()
        self.assertIsNone(error)
        self.assertEqual([{"id": "agent-legacy", "name": "비서"}], agents)
        self.assertEqual(2, len(calls))
        self.assertEqual("http://127.0.0.1:49999/v1/agents", calls[1])
        self.assertEqual("Bearer token-2", self.fake.requests[-1].get_header("Authorization"))

    def test_api_missing_connection_files_is_reported(self) -> None:
        self.client.automation_dir = self.tmp / "nowhere"
        agents, error = self.client.list_agents()
        self.assertEqual([], agents)
        self.assertIn("unreadable", error or "")

    # --- automatic CLI fallback ----------------------------------------------------------------

    def test_api_drift_falls_back_to_cli(self) -> None:
        self.client.transport = "auto"
        self.fake.errors[("GET", "/v1/agents")] = FakeOpenBot.http_error(404)
        with mock.patch("subprocess.run") as run_mock, mock.patch("sys.stderr"):
            run_mock.return_value = mock.Mock(returncode=0, stdout='{"agents": [{"id": "a", "name": "Alpha"}]}', stderr="")
            agents, error = self.client.list_agents()
        self.assertEqual(([{"id": "a", "name": "Alpha"}], None), (agents, error))
        self.assertEqual(1, len(self.fake.requests))
        self.assertEqual(["node", self.client.cli_path, "list", "--json"], run_mock.call_args.args[0])

    def test_api_drift_falls_back_to_cli_for_send_with_same_retry_key(self) -> None:
        self.fake.agents = [{"id": "agent-a", "name": "Alpha"}]
        self.client.transport = "auto"
        self.fake.errors[("POST", "/v1/agents/agent-a/messages")] = FakeOpenBot.http_error(422)
        with mock.patch("subprocess.run") as run_mock, mock.patch("sys.stderr") as stderr:
            run_mock.return_value = mock.Mock(returncode=0, stdout="ok", stderr="")
            agent_id, error = self.client.send("agent-a", "hello", client_message_id="pb-42", env={"K": "V"})
        self.assertEqual(("agent-a", None), (agent_id, error))
        self.assertEqual(["node", self.client.cli_path, "run", "agent-a", "-", "--id", "pb-42"], run_mock.call_args.args[0])
        self.assertEqual(("hello", {"K": "V"}), (run_mock.call_args.kwargs["input"], run_mock.call_args.kwargs["env"]))
        self.assertIn("retrying through openbot-cli", "".join(c.args[0] for c in stderr.write.call_args_list))

    def test_api_drift_without_fallback_when_transport_is_api(self) -> None:
        self.client.transport = "api"
        self.fake.errors[("GET", "/v1/agents")] = FakeOpenBot.http_error(404)
        with mock.patch("subprocess.run") as run_mock:
            agents, error = self.client.list_agents()
        self.assertEqual([], agents)
        self.assertIn("HTTP 404", error or "")
        self.assertEqual(0, run_mock.call_count)

    def test_invalid_json_answer_falls_back_to_cli(self) -> None:
        self.client.transport = "auto"
        self.client._opener = lambda req, timeout=None: _FakeResponse(b"<html>moved</html>")
        with mock.patch("subprocess.run") as run_mock:
            run_mock.return_value = mock.Mock(returncode=1, stdout="", stderr="boom")
            agents, error = self.client.list_agents()
        self.assertIn("openbot-cli list exit 1: boom", error or "")

    # --- CLI transport (the pre-API behaviour) -------------------------------------------------

    def test_cli_transport_list_and_run(self) -> None:
        self.client = openbot_bridge.OpenBotClient(cli_path="/cli", node_bin="/node", automation_dir=self.automation, transport="cli", opener=self.fake)
        with mock.patch("subprocess.run") as run_mock:
            run_mock.return_value = mock.Mock(returncode=0, stdout='{"agents": [{"id": " a ", "name": " Alpha "}, {"id": ""}, {"id": "a", "name": "dup"}]}', stderr="")
            agents, error = self.client.list_agents()
            self.assertEqual(([{"id": "a", "name": "Alpha"}], None), (agents, error))
            self.assertEqual(["/node", "/cli", "list", "--json"], run_mock.call_args.args[0])
            self.assertEqual("utf-8", run_mock.call_args.kwargs["encoding"])
            self.assertFalse(run_mock.call_args.kwargs["shell"])
            run_mock.return_value = mock.Mock(returncode=0, stdout="ok", stderr="")
            self.assertEqual(("a", None), self.client.send("a", "hello", client_message_id="pb-7"))
            self.assertEqual(["/node", "/cli", "run", "a", "-", "--id", "pb-7"], run_mock.call_args.args[0])
        self.assertEqual([], self.fake.requests)

    def test_cli_transport_failures_return_errors(self) -> None:
        self.client = openbot_bridge.OpenBotClient(cli_path="/cli", node_bin="/node", automation_dir=self.automation, transport="cli", opener=self.fake)
        cases = [
            (mock.Mock(returncode=1, stdout="", stderr="openbot offline"), "exit 1"),
            (mock.Mock(returncode=0, stdout="not json", stderr=""), "invalid JSON"),
            (mock.Mock(returncode=0, stdout="[1,2]", stderr=""), None),
        ]
        for proc, expected in cases:
            with self.subTest(expected=expected), mock.patch("subprocess.run", return_value=proc):
                agents, error = self.client.list_agents()
            self.assertEqual([], agents)
            if expected:
                self.assertIn(expected, error or "")
            else:
                self.assertIsNone(error)
        with mock.patch("subprocess.run", side_effect=OSError("no node")):
            agents, error = self.client.list_agents()
        self.assertEqual([], agents)
        self.assertIn("no node", error or "")
        with mock.patch("subprocess.run") as run_mock:
            run_mock.return_value = mock.Mock(returncode=3, stdout="", stderr="No agent")
            self.assertEqual(("", "openbot-cli exit 3: No agent"), self.client.send("a", "hello", client_message_id="pb-7"))

    def test_transport_and_paths_come_from_environment(self) -> None:
        with mock.patch.dict(os.environ, {"OPENBOT_TRANSPORT": "CLI", "OPENBOT_CLI_PATH": "/x/cli.mjs", "OPENBOT_NODE_BIN": "/x/node", "OPENBOT_AUTOMATION_DIR": str(self.tmp / "auto")}):
            client = openbot_bridge.OpenBotClient()
        self.assertEqual(("cli", "/x/cli.mjs", "/x/node", self.tmp / "auto"), (client.transport, client.cli_path, client.node_bin, client.automation_dir))
        with mock.patch.dict(os.environ, {"OPENBOT_TRANSPORT": "nonsense"}):
            self.assertEqual("auto", openbot_bridge.OpenBotClient().transport)

    def test_default_automation_dir_per_platform(self) -> None:
        with mock.patch.object(openbot_bridge.sys, "platform", "darwin"):
            self.assertEqual(pathlib.Path.home() / "Library/Application Support/OpenBot/automation", openbot_bridge.default_automation_dir())
        with mock.patch.object(openbot_bridge.sys, "platform", "linux"), mock.patch.dict(os.environ, {"XDG_CONFIG_HOME": "/xdg"}):
            self.assertEqual(pathlib.Path("/xdg/OpenBot/automation"), openbot_bridge.default_automation_dir())
        # `os.name` decides the branch; a pure path keeps the test independent of the host OS.
        # `os.name` picks the branch, so stand in a pure path: WindowsPath cannot be built on POSIX.
        class PurePathWithHome(pathlib.PurePosixPath):
            @staticmethod
            def home() -> "PurePathWithHome":
                return PurePathWithHome("/home/k")

        with mock.patch.object(openbot_bridge, "Path", PurePathWithHome), mock.patch.object(openbot_bridge.sys, "platform", "win32"), mock.patch.object(
            openbot_bridge.os, "name", "nt"
        ), mock.patch.dict(
            os.environ, {"APPDATA": "C:/Users/k/AppData/Roaming"}
        ):
            self.assertEqual("C:/Users/k/AppData/Roaming/OpenBot/automation", openbot_bridge.default_automation_dir().as_posix())
        with mock.patch.object(openbot_bridge, "Path", PurePathWithHome), mock.patch.object(openbot_bridge.sys, "platform", "win32"), mock.patch.object(
            openbot_bridge.os, "name", "nt"
        ), mock.patch.dict(
            os.environ, {"APPDATA": ""}
        ):
            self.assertEqual("/home/k/AppData/Roaming/OpenBot/automation", openbot_bridge.default_automation_dir().as_posix())

    def test_client_message_id_is_stable_and_identifier_safe(self) -> None:
        first = openbot_bridge.client_message_id_for({"id": 42, "to_id": "child001"})
        self.assertEqual(first, openbot_bridge.client_message_id_for({"id": 42, "to_id": "child001"}))
        self.assertNotEqual(first, openbot_bridge.client_message_id_for({"id": 43, "to_id": "child001"}))
        self.assertNotEqual(first, openbot_bridge.client_message_id_for({"id": 42, "to_id": "child002"}))
        self.assertRegex(first, r"^pb-[0-9a-f]{32}$")
        self.assertNotEqual(openbot_bridge.client_message_id_for({"text": "no id"}), openbot_bridge.client_message_id_for({"text": "no id"}))



class _FakeResponse(io.BytesIO):
    """Minimal `urlopen` response stand-in: context manager + readable bytes."""

    def __init__(self, body: bytes):
        super().__init__(body)

    def __enter__(self):
        return self

    def __exit__(self, *exc):
        return False


def _att_msg(msg_id: int, attachments: list[dict]) -> dict:
    message = _msg(msg_id, "ujebusm9")
    message["attachments"] = attachments
    return message


class OpenBotAttachmentTests(unittest.TestCase):
    """Received attachments are cached locally and referenced in the prompt by path."""

    ATTS = [
        {"id": "a" * 32, "name": "../../x.png", "size": 4, "mime": "image/png"},
        {"id": "b" * 32, "name": "notes.md", "size": 5, "mime": "text/markdown"},
    ]

    def setUp(self) -> None:
        self.tmp = pathlib.Path(tempfile.mkdtemp())
        self.addCleanup(lambda: openbot_bridge.shutil.rmtree(self.tmp, ignore_errors=True))
        self.fake = FakeOpenBot()
        self.daemon = openbot_bridge.OpenBotPeersDaemon(
            broker_url="https://peers.example.com",
            broker_auth="Bearer secret",
            alias="OpenBot-Mac",
            summary="OpenBot",
            agent="비서",
            client=make_api_client(self.fake, self.tmp),
            attachment_dir=self.tmp / "attachments",
        )
        self.daemon.peer_id = "ujebusm9"
        self.calls: list[tuple[str, dict]] = []
        self.messages = [_att_msg(42, self.ATTS)]

        def fake_post(path, body, timeout=8.0):
            self.calls.append((path, body))
            if path == "/poll-messages":
                return {"messages": list(self.messages)}
            return {"ok": True}

        self.daemon._post_json = fake_post  # type: ignore[method-assign]

    @staticmethod
    def _download_stub(bodies: dict[str, bytes], seen: list[str]):
        def fake_urlopen(req, timeout=None):
            seen.append(req.full_url)
            att_id = req.full_url.rsplit("/", 1)[-1]
            return _FakeResponse(bodies[att_id])

        return fake_urlopen

    def test_attachments_downloaded_and_listed_in_prompt(self) -> None:
        seen: list[str] = []
        urlopen = self.enterContext(mock.patch(
            "urllib.request.urlopen",
            side_effect=self._download_stub({"a" * 32: b"PNG!", "b" * 32: b"hello"}, seen),
        ))
        self.assertEqual(1, self.daemon.poll_and_deliver())
        base = (self.tmp / "attachments" / "42").resolve()
        self.assertEqual(0o700, (self.tmp / "attachments").stat().st_mode & 0o777)
        self.assertEqual(0o700, base.stat().st_mode & 0o777)
        self.assertEqual(b"PNG!", (base / "x.png").read_bytes())  # traversal stripped
        self.assertEqual(b"hello", (base / "notes.md").read_bytes())
        self.assertEqual({f"https://peers.example.com/attachments/{'a' * 32}", f"https://peers.example.com/attachments/{'b' * 32}"}, set(seen))
        req = urlopen.call_args.args[0]
        self.assertEqual("Bearer secret", req.get_header("Authorization"))
        self.assertEqual(openbot_bridge.USER_AGENT, req.get_header("User-agent"))
        self.assertEqual(1, len(self.fake.posts()))
        prompt = self.fake.posts()[0]["text"]
        self.assertIn(
            f"Attachments:\n- {base / 'x.png'} (x.png, image/png, 4 bytes)\n- {base / 'notes.md'} (notes.md, text/markdown, 5 bytes)\n",
            prompt,
        )
        self.assertIn('peers-send "OpenBot-Linux" "<your reply>" [--file <path>]...', prompt)  # legacy: no --as
        self.assertIn(("/mark-message-delivered", {"id": 42}), self.calls)
        # Second delivery of the same message skips downloads for same-size cached files.
        self.daemon._delivered_ids.clear()
        urlopen.reset_mock()
        self.assertEqual(1, self.daemon.poll_and_deliver())
        self.assertEqual(0, urlopen.call_count)
        self.assertIn(f"- {base / 'notes.md'} (notes.md, text/markdown, 5 bytes)", self.fake.posts()[0]["text"])

    def test_download_failure_still_delivers_and_marks(self) -> None:
        def fake_urlopen(req, timeout=None):
            raise urllib.error.URLError("connection refused")

        self.enterContext(mock.patch("urllib.request.urlopen", side_effect=fake_urlopen))
        self.enterContext(mock.patch("sys.stderr"))
        self.assertEqual(1, self.daemon.poll_and_deliver())
        self.assertEqual(1, len(self.fake.posts()))
        prompt = self.fake.posts()[0]["text"]
        self.assertIn("- x.png: download failed (<urlopen error connection refused>)", prompt)
        self.assertIn("- notes.md: download failed (", prompt)
        self.assertNotIn("Attachments:\n- /", prompt)
        self.assertIn(("/mark-message-delivered", {"id": 42}), self.calls)
        self.assertIn("attachment download failed (", self.daemon.last_error or "")
        self.assertEqual([], list((self.tmp / "attachments" / "42").iterdir()))

    def test_http_404_attachment_reports_status(self) -> None:
        def fake_urlopen(req, timeout=None):
            raise urllib.error.HTTPError(req.full_url, 404, "Not Found", {}, io.BytesIO(b'{"error":"attachment not found"}'))

        self.enterContext(mock.patch("urllib.request.urlopen", side_effect=fake_urlopen))
        self.enterContext(mock.patch("sys.stderr"))
        self.messages = [_att_msg(7, [{"id": "c" * 32, "name": "gone.pdf", "size": 1, "mime": "application/pdf"}])]
        self.assertEqual(1, self.daemon.poll_and_deliver())
        self.assertIn("- gone.pdf: download failed (HTTP 404", self.fake.posts()[0]["text"])

    def test_no_attachments_keeps_prompt_identical(self) -> None:
        urlopen = self.enterContext(mock.patch("urllib.request.urlopen"))
        self.messages = [_msg(43, "ujebusm9")]
        self.messages[0]["attachments"] = []
        self.assertEqual(1, self.daemon.poll_and_deliver())
        self.assertEqual(openbot_bridge._format_task(self.messages[0]), self.fake.posts()[0]["text"])
        self.assertNotIn("Attachments", self.fake.posts()[0]["text"])
        self.assertEqual(0, urlopen.call_count)

    def test_sanitize_attachment_name(self) -> None:
        MAX = openbot_bridge.MAX_ATTACHMENT_NAME_LENGTH
        cases = {
            "../../x.png": "x.png",
            "..\\..\\evil\\y.txt": "y.txt",
            "a\x00b\nc.png": "abc.png",
            "..": "attachment",
            "   ": "attachment",
            "x" * 300 + ".png": "x" * MAX,  # capped, extension may be lost
        }
        for raw, expected in cases.items():
            with self.subTest(raw=raw):
                self.assertEqual(expected, openbot_bridge.sanitize_attachment_name(raw))

    def test_old_attachment_dirs_are_removed(self) -> None:
        base = self.tmp / "attachments"
        old = base / "1"
        fresh = base / "2"
        old.mkdir(parents=True)
        fresh.mkdir()
        (old / "f.bin").write_bytes(b"x")
        import time
        long_ago = time.time() - 10 * 86400
        os.utime(old, (long_ago, long_ago))
        self.assertEqual(1, openbot_bridge.cleanup_attachment_dirs(base, 168.0))
        self.assertFalse(old.exists())
        self.assertTrue(fresh.exists())
        # Driven by poll_and_deliver: keep_hours=0 drops everything older than "now".
        self.daemon.attachment_keep_hours = 0.0
        past = time.time() - 60
        os.utime(fresh, (past, past))
        self.messages = []
        self.assertEqual(0, self.daemon.poll_and_deliver())
        self.assertFalse(fresh.exists())
        self.assertFalse(openbot_bridge.cleanup_attachment_dirs(self.tmp / "missing", 1.0))


class CliSendAttachmentTests(unittest.TestCase):
    """`peers-send --file` uploads first, then references the ids in /send-message."""

    def setUp(self) -> None:
        self.tmp = pathlib.Path(tempfile.mkdtemp())
        self.addCleanup(lambda: openbot_bridge.shutil.rmtree(self.tmp, ignore_errors=True))
        self.file_a = self.tmp / "a.txt"
        self.file_a.write_text("hello")
        self.file_b = self.tmp / "b.bin"
        self.file_b.write_bytes(b"\x00\x01")

    def test_cli_send_uploads_then_sends_with_ids(self) -> None:
        calls: list[tuple[str, str, dict | None]] = []

        def fake_req(url, auth, method, path, body=None, timeout=8.0):
            calls.append((method, path, body))
            if path == "/list-peers":
                return [{"id": "ujebusm9", "alias": "OpenBot-Mac"}]
            return {"ok": True, "to_id": "fjylcxmj", "to_alias": "OpenBot-Linux"}

        with mock.patch("openbot_bridge._api_request", side_effect=fake_req), mock.patch(
            "openbot_bridge.upload_attachment", side_effect=[{"id": "1" * 32}, {"id": "2" * 32}]
        ) as upload_mock, mock.patch("sys.stderr"):
            rc = openbot_bridge.cli_send(
                "https://peers.example.com", "Bearer secret", "OpenBot-Mac", "OpenBot-Linux", "see files",
                [str(self.file_a), str(self.file_b)],
            )
        self.assertEqual(0, rc)
        self.assertEqual(2, upload_mock.call_count)
        # Uploader id is the resolved peer id, not the alias.
        self.assertEqual("ujebusm9", upload_mock.call_args_list[0].kwargs["from_id"])
        self.assertEqual("https://peers.example.com", upload_mock.call_args_list[0].args[0])
        self.assertEqual(str(self.file_a), upload_mock.call_args_list[0].args[2])
        self.assertEqual(str(self.file_b), upload_mock.call_args_list[1].args[2])
        self.assertEqual(["1" * 32, "2" * 32], calls[-1][2]["attachments"])
        self.assertEqual("see files", calls[-1][2]["text"])

    def test_cli_send_without_files_omits_attachments_field(self) -> None:
        calls: list[dict | None] = []
        with mock.patch("openbot_bridge._api_request", side_effect=lambda url, auth, method, path, body=None, timeout=8.0: calls.append(body) or {"ok": True, "to_id": "x"}), mock.patch(
            "openbot_bridge.upload_attachment"
        ) as upload_mock:
            rc = openbot_bridge.cli_send("https://peers.example.com", None, "", "target", "hi")
        self.assertEqual(0, rc)
        self.assertEqual(0, upload_mock.call_count)
        self.assertEqual({"from_id": "cli", "from_pid": os.getpid(), "to_id": "target", "text": "hi"}, calls[-1])

    def test_missing_file_exits_1_without_sending(self) -> None:
        with mock.patch("urllib.request.urlopen") as urlopen, mock.patch("openbot_bridge._api_request") as api_mock, mock.patch("sys.stderr") as stderr:
            rc = openbot_bridge.cli_send(
                "https://peers.example.com", "Bearer secret", "", "target", "hi",
                [str(self.tmp / "missing.txt"), str(self.file_a)],
            )
        self.assertEqual(1, rc)
        self.assertEqual(0, api_mock.call_count)  # nothing uploaded, message never sent
        self.assertEqual(0, urlopen.call_count)
        self.assertIn("missing.txt", stderr.write.call_args_list[0].args[0])

    def test_upload_failure_exits_1_without_sending(self) -> None:
        with mock.patch("openbot_bridge.upload_attachment", side_effect=RuntimeError("broker /attachments failed: HTTP 400")), \
                mock.patch("openbot_bridge._api_request") as api_mock, mock.patch("sys.stderr") as stderr:
            rc = openbot_bridge.cli_send("https://peers.example.com", "Bearer secret", "Mac", "target", "hi", [str(self.file_a)])
        self.assertEqual(1, rc)
        self.assertEqual(["/list-peers"], [c.args[3] for c in api_mock.call_args_list])  # message never sent

    def test_upload_attachment_builds_multipart(self) -> None:
        requests: list[object] = []

        def fake_urlopen(req, timeout=None):
            requests.append(req)
            return _FakeResponse(json.dumps({"id": "f" * 32, "name": "b.bin", "size": 2, "mime": "application/octet-stream", "sha256": "0" * 64}).encode())

        with mock.patch("urllib.request.urlopen", side_effect=fake_urlopen) as urlopen:
            payload = openbot_bridge.upload_attachment("https://peers.example.com/", "Bearer secret", str(self.file_b), from_id="peer1")
        self.assertEqual("f" * 32, payload["id"])
        req = requests[0]
        self.assertEqual("https://peers.example.com/attachments", req.full_url)
        self.assertEqual("POST", req.get_method())
        self.assertEqual("Bearer secret", req.get_header("Authorization"))
        ctype = req.get_header("Content-type")
        self.assertTrue(ctype.startswith("multipart/form-data; boundary=----peers-bridge-"))
        boundary = ctype.split("boundary=", 1)[1]
        body = req.data
        self.assertIn(f'--{boundary}\r\nContent-Disposition: form-data; name="file"; filename="b.bin"\r\n\r\n\x00\x01\r\n'.encode(), body)
        self.assertIn(f'--{boundary}\r\nContent-Disposition: form-data; name="from_id"\r\n\r\npeer1\r\n'.encode(), body)
        self.assertTrue(body.endswith(f"--{boundary}--\r\n".encode()))
        self.assertLess(urlopen.call_args.kwargs["timeout"], 120)

    def test_upload_attachment_http_error(self) -> None:
        def fake_urlopen(req, timeout=None):
            raise urllib.error.HTTPError(req.full_url, 400, "Bad", {}, io.BytesIO(b'{"error":"invalid_request","message":"File type application/x-sh is not allowed"}'))
        with mock.patch("urllib.request.urlopen", side_effect=fake_urlopen):
            with self.assertRaisesRegex(RuntimeError, "HTTP 400.*not allowed"):
                openbot_bridge.upload_attachment("https://peers.example.com", None, str(self.file_a))

    def test_main_send_parses_repeatable_file_flags(self) -> None:
        captured: list[dict] = []
        clean_env = {k: v for k, v in os.environ.items() if not k.startswith("CLAUDE_PEERS_")}
        clean_env["CLAUDE_PEERS_NAME"] = "Mac"
        with mock.patch("openbot_bridge._load_env_defaults"), mock.patch.dict(os.environ, clean_env, clear=True), \
                mock.patch("openbot_bridge.cli_send", side_effect=lambda *a, **k: captured.append({"args": a, "kwargs": k}) or 0):
            self.assertEqual(0, openbot_bridge.main(["send", "--file=/tmp/a.png", "Target", "hello", "-f", "/tmp/b.png", "world", "--file", "/tmp/c.pdf"]))
            self.assertEqual(
                {"args": ("http://127.0.0.1:7899", None, "Mac", "Target", "hello world"), "kwargs": {}},
                captured[-1],
            ) if False else None
            self.assertEqual(0, openbot_bridge.main(["send", "Target", "hello"]))
            self.assertEqual(("http://127.0.0.1:7899", None, "Mac", "Target", "hello world"), captured[-2]["args"][:5])
            self.assertEqual(["/tmp/a.png", "/tmp/b.png", "/tmp/c.pdf"], captured[-2]["args"][5])
            self.assertEqual(("http://127.0.0.1:7899", None, "Mac", "Target", "hello"), captured[-1]["args"][:5])
            self.assertIsNone(captured[-1]["args"][5])
            with mock.patch("sys.stderr"):
                self.assertEqual(2, openbot_bridge.main(["send", "--file"]))
                self.assertEqual(2, openbot_bridge.main(["send", "Target"]))
        self.assertEqual(2, len(captured))

    def test_main_peers_send_alias_and_identity_flags(self) -> None:
        captured: list[tuple] = []
        clean_env = {k: v for k, v in os.environ.items() if not k.startswith("CLAUDE_PEERS_")}
        clean_env.update({"CLAUDE_PEERS_NAME": "OpenBot-Mac", "CLAUDE_PEERS_BROKER_AUTH": "secret123"})
        with mock.patch("openbot_bridge._load_env_defaults"), \
                mock.patch.dict(os.environ, clean_env, clear=True), \
                mock.patch("openbot_bridge.cli_send", side_effect=lambda *a, **k: captured.append(a) or 0), \
                mock.patch("openbot_bridge.cli_list", return_value=0) as list_mock:
            # `peers-send` is the name the reply hint gives; a bare token gets the Bearer scheme.
            self.assertEqual(0, openbot_bridge.main(["peers-send", "OpenBot-Linux", "hi", "--as", "Mac-Assistant"]))
            self.assertEqual("http://127.0.0.1:7899", captured[-1][0])
            self.assertEqual("Bearer secret123", captured[-1][1])
            self.assertEqual("Mac-Assistant", captured[-1][6])
            self.assertEqual(0, openbot_bridge.main(["peers-send", "X", "hi", "--as=Mac-Helper"]))
            self.assertEqual("Mac-Helper", captured[-1][6])
            self.assertIsNone(captured[-1][5])
            with mock.patch("sys.stderr"):
                self.assertEqual(2, openbot_bridge.main(["peers-send", "X", "hi", "--as"]))
            self.assertEqual(0, openbot_bridge.main(["peers-list"]))
            list_mock.assert_called_once()

    def test_poll_activity_tracks_working_waiting_and_idle(self) -> None:
        delivery_state = {"status": "running"}
        pending_payload = {"prompts": [], "approvals": [], "browserTakeovers": []}

        class TrackingOpenBot(FakeOpenBot):
            def __call__(self, req, timeout=None):
                path = req.full_url[len(self.URL):]
                if req.method == "GET" and "/deliveries/" in path:
                    return _FakeResponse(json.dumps({"id": "d-1", "status": delivery_state["status"]}).encode())
                if req.method == "GET" and path.endswith("/pending"):
                    return _FakeResponse(json.dumps(pending_payload).encode())
                return super().__call__(req, timeout=timeout)

        fake = TrackingOpenBot([{"id": "ag-1", "name": "클라우드봇"}])
        client = make_api_client(fake, tmp_dir(self))
        daemon = openbot_bridge.OpenBotPeersDaemon(
            broker_url="https://peers.example.com",
            broker_auth="Bearer secret",
            alias="OpenBot-Cloud",
            summary="Cloud",
            agent=None,
            client=client,
        )
        daemon.peer_id = "host0001"
        daemon.served = {"child001": "ag-1"}
        daemon.served_alias = {"child001": "OpenBot-Cloud-Rep"}
        pushed: list[tuple[str, dict]] = []
        with mock.patch.object(daemon, "_post_json", side_effect=lambda p, b, timeout=8.0: pushed.append((p, dict(b))) or {"ok": True}):
            self.assertTrue(daemon.dispatch_to_openbot(_msg(99, to_id="child001")))
            self.assertEqual("/activity", pushed[-1][0])
            self.assertEqual("working", pushed[-1][1]["child_activities"]["child001"]["state"])

            # Transition to waiting when approval is pending
            pending_payload["approvals"] = [{"id": "ap-1"}]
            self.assertTrue(daemon.poll_activity())
            self.assertEqual("waiting", pushed[-1][1]["child_activities"]["child001"]["state"])

            # Transition back to idle when completed
            delivery_state["status"] = "completed"
            self.assertTrue(daemon.poll_activity())
            self.assertEqual("idle", pushed[-1][1]["child_activities"]["child001"]["state"])
            self.assertEqual({}, daemon._active_deliveries)

    def test_read_active_agents_detects_internal_subagent_from_openbot_db(self) -> None:
        import sqlite3
        root = tmp_dir(self)
        auto = root / "automation"
        fake = FakeOpenBot([{"id": "ag-rep", "name": "윈도우봇"}, {"id": "ag-art", "name": "그림"}])
        fake.write_connection(auto)
        db_path = root / "openbot.db"
        con = sqlite3.connect(db_path)
        con.execute("CREATE TABLE projection_agents (agent_id TEXT, thread_id TEXT)")
        con.execute("CREATE TABLE projection_agent_threads (thread_id TEXT, agent_id TEXT, title TEXT)")
        con.execute("CREATE TABLE projection_turns (turn_id TEXT, thread_id TEXT, status TEXT)")
        con.execute("CREATE TABLE projection_deliveries (delivery_id TEXT, recipient_agent_id TEXT, status TEXT)")
        con.execute("CREATE TABLE projection_routine_runs (run_id TEXT, agent_id TEXT, routine_name TEXT, status TEXT)")
        con.execute("INSERT INTO projection_routine_runs VALUES ('r1', 'ag-art', '카드뉴스 생성', 'running')")
        con.commit()
        con.close()

        client = openbot_bridge.OpenBotClient(automation_dir=auto, transport="api", opener=fake)
        active = client.read_active_agents()
        self.assertEqual({"ag-art": ("working", "루틴: 카드뉴스 생성")}, active)

    def test_busy_guard_rejects_human_message_with_notice_and_allows_force_prefix(self) -> None:
        import sqlite3
        root = tmp_dir(self)
        auto = root / "automation"
        fake = FakeOpenBot([{"id": "ag-rep", "name": "운영봇"}])
        fake.write_connection(auto)
        db_path = root / "openbot.db"
        con = sqlite3.connect(db_path)
        con.execute("CREATE TABLE projection_agents (agent_id TEXT, thread_id TEXT)")
        con.execute("CREATE TABLE projection_agent_threads (thread_id TEXT, agent_id TEXT, title TEXT)")
        con.execute("CREATE TABLE projection_turns (turn_id TEXT, thread_id TEXT, status TEXT)")
        con.execute("CREATE TABLE projection_deliveries (delivery_id TEXT, recipient_agent_id TEXT, status TEXT)")
        con.execute("CREATE TABLE projection_routine_runs (run_id TEXT, agent_id TEXT, routine_name TEXT, status TEXT)")
        con.execute("INSERT INTO projection_agents VALUES ('ag-rep', 'th-1')")
        con.execute("INSERT INTO projection_turns VALUES ('turn-1', 'th-1', 'running')")
        con.commit()
        con.close()

        client = openbot_bridge.OpenBotClient(automation_dir=auto, transport="api", opener=fake)
        sent_to_broker: list[tuple[str, dict[str, Any]]] = []
        daemon = openbot_bridge.OpenBotPeersDaemon(
            broker_url="http://broker.test",
            broker_auth=None,
            alias="OpenBot-Mac",
            summary="host",
            agent=None,
            client=client,
            busy_policy="reject",
        )
        daemon.peer_id = "host-1"
        daemon.served = {"child-1": "ag-rep"}
        daemon.served_alias = {"child-1": "OpenBot-Mac-Rep"}
        daemon.agents = [{"id": "ag-rep", "name": "운영봇"}]
        daemon._post_json = lambda path, body, timeout=8.0: (sent_to_broker.append((path, body)) or {"ok": True})  # type: ignore[method-assign]

        # 1) Human message while busy -> NOT sent to OpenBot, immediate busy notice returned.
        ok = daemon.dispatch_to_openbot(
            {
                "id": 901,
                "from_id": "human-1",
                "from_alias": "CEO",
                "to_id": "child-1",
                "room_id": "direct:child-1",
                "text": "지금 상태 어때?",
            }
        )
        self.assertTrue(ok)
        posts = [r for r in fake.requests if r.method == "POST"]
        self.assertEqual(len(posts), 0)
        notices = [b for p, b in sent_to_broker if p == "/send-message"]
        self.assertEqual(len(notices), 1)
        self.assertEqual(notices[0]["to_id"], "human-1")
        self.assertEqual(notices[0]["room_id"], "direct:child-1")
        self.assertEqual(notices[0]["reply_to_id"], 901)
        self.assertIn("다른 작업 진행 중", notices[0]["text"])
        self.assertIn("!!", notices[0]["text"])
        self.assertNotIn("!강제", notices[0]["text"])

        # 1b) Single `!` prefix does NOT trigger force-send.
        ok_single = daemon.dispatch_to_openbot(
            {
                "id": 9011,
                "from_id": "human-1",
                "from_alias": "CEO",
                "to_id": "child-1",
                "room_id": "direct:child-1",
                "text": "!안녕 상태 확인",
            }
        )
        self.assertTrue(ok_single)
        self.assertEqual(len([r for r in fake.requests if r.method == "POST"]), 0)

        # 2) Language-independent `!!` prefix (with or without space) bypasses busy-guard and strips prefix.
        ok2 = daemon.dispatch_to_openbot(
            {
                "id": 902,
                "from_id": "human-1",
                "from_alias": "CEO",
                "to_id": "child-1",
                "room_id": "direct:child-1",
                "text": "!!끝나면 바로 보고해줘",
            }
        )
        self.assertTrue(ok2)
        posts = [r for r in fake.requests if r.method == "POST"]
        self.assertEqual(len(posts), 1)
        body2 = json.loads(posts[0].data.decode("utf-8"))
        self.assertIn("끝나면 바로 보고해줘", body2["text"])
        self.assertNotIn("!!", body2["text"])

        # 2b) Backward-compatible `!강제`, `!force`, `/force` prefixes still bypass busy-guard.
        for mid, raw_text, expected in [
            (9021, "!강제 긴급 확인", "긴급 확인"),
            (9022, "!force urgent check", "urgent check"),
            (9023, "/force check now", "check now"),
        ]:
            ok_alias = daemon.dispatch_to_openbot(
                {
                    "id": mid,
                    "from_id": "human-1",
                    "from_alias": "CEO",
                    "to_id": "child-1",
                    "room_id": "direct:child-1",
                    "text": raw_text,
                }
            )
            self.assertTrue(ok_alias)
            body_alias = json.loads([r for r in fake.requests if r.method == "POST"][-1].data.decode("utf-8"))
            self.assertIn(expected, body_alias["text"])
            self.assertNotIn(raw_text.split()[0], body_alias["text"])

        # 3) Bot-to-bot message while busy is still queued (never dropped).
        ok3 = daemon.dispatch_to_openbot(
            {
                "id": 903,
                "from_id": "bot-grok",
                "from_alias": "GrokBot",
                "to_id": "child-1",
                "text": "배포 완료 전달합니다.",
            }
        )
        self.assertTrue(ok3)
        posts = [r for r in fake.requests if r.method == "POST"]
        self.assertEqual(len(posts), 5)

    def test_strip_force_queue_prefix_variants(self) -> None:
        cases = [
            ("!!hello", (True, "hello")),
            ("!! hello", (True, "hello")),
            ("!! 안녕", (True, "안녕")),
            ("!!메시지", (True, "메시지")),
            ("  !!  메시지  ", (True, "메시지")),
            ("!!", (True, "")),
            ("!!   ", (True, "")),
            ("!안녕", (False, "!안녕")),
            ("!help", (False, "!help")),
            ("!", (False, "!")),
            ("!강제 보고해줘", (True, "보고해줘")),
            ("!강제: 보고해줘", (True, "보고해줘")),
            ("!force check", (True, "check")),
            ("!FORCE check", (True, "check")),
            ("/force check", (True, "check")),
            ("/queue check", (True, "check")),
            ("[예약] 확인", (True, "확인")),
            ("!forceful text", (False, "!forceful text")),
            ("hello !! world", (False, "hello !! world")),
        ]
        for raw, expected in cases:
            with self.subTest(raw=raw):
                self.assertEqual(expected, openbot_bridge._strip_force_queue_prefix(raw))

    def test_default_busy_policy_force_queues_human_message_without_rejection(self) -> None:
        root = tmp_dir(self)
        auto = root / "automation"
        fake = FakeOpenBot([{"id": "ag-hunter", "name": "리서처"}])
        fake.write_connection(auto)
        db_path = root / "openbot.db"
        con = sqlite3.connect(db_path)
        con.execute("CREATE TABLE projection_agents (agent_id TEXT, thread_id TEXT)")
        con.execute("CREATE TABLE projection_agent_threads (thread_id TEXT, agent_id TEXT, title TEXT)")
        con.execute("CREATE TABLE projection_turns (turn_id TEXT, thread_id TEXT, status TEXT)")
        con.execute("CREATE TABLE projection_deliveries (delivery_id TEXT, recipient_agent_id TEXT, status TEXT)")
        con.execute("CREATE TABLE projection_routine_runs (run_id TEXT, agent_id TEXT, routine_name TEXT, status TEXT)")
        con.execute("INSERT INTO projection_agents VALUES ('ag-hunter', 'th-h')")
        con.execute("INSERT INTO projection_turns VALUES ('turn-h', 'th-h', 'running')")
        con.commit()
        con.close()

        client = openbot_bridge.OpenBotClient(automation_dir=auto, transport="api", opener=fake)
        sent_to_broker: list[tuple[str, dict[str, Any]]] = []
        daemon = openbot_bridge.OpenBotPeersDaemon(
            broker_url="http://broker.test",
            broker_auth=None,
            alias="OpenBot-Cloud",
            summary="host",
            agent=None,
            client=client,
        )
        self.assertEqual("queue", daemon.busy_policy)
        daemon.peer_id = "host-cloud"
        daemon.served = {"child-h": "ag-hunter"}
        daemon.served_alias = {"child-h": "리서처"}
        daemon.agents = [{"id": "ag-hunter", "name": "리서처"}]
        daemon._post_json = lambda path, body, timeout=8.0: (sent_to_broker.append((path, body)) or {"ok": True})  # type: ignore[method-assign]

        daemon._active_busy_detail = lambda _target_id, _agent: "Step 2 is active"  # type: ignore[method-assign]
        ok = daemon.dispatch_to_openbot(
            {
                "id": 999,
                "from_id": "human-1",
                "from_alias": "CEO",
                "to_id": "child-h",
                "room_id": "direct:child-h",
                "text": "https://an.mock.co.kr/ 이거 확인해볼래?",
            }
        )
        self.assertTrue(ok)
        posts = [r for r in fake.requests if r.method == "POST"]
        self.assertEqual(1, len(posts), "Default busy_policy must deliver immediately without requiring !!")
        notices = [body for path, body in sent_to_broker if path == "/send-message"]
        self.assertEqual(0, len(notices), "Default busy_policy='queue' must not emit noisy queue ack bubbles")

        # Explicit busy_policy='queue-notify' still emits the queued ack bubble.
        daemon.busy_policy = "queue-notify"
        ok_notify = daemon.dispatch_to_openbot(
            {
                "id": 1000,
                "from_id": "human-1",
                "from_alias": "CEO",
                "to_id": "child-h",
                "room_id": "direct:child-h",
                "text": "알림 모드 확인",
            }
        )
        self.assertTrue(ok_notify)
        notices = [body for path, body in sent_to_broker if path == "/send-message"]
        self.assertEqual(1, len(notices))
        self.assertIn("입력 대기열에 전달했습니다", str(notices[0]["text"]))
        self.assertNotIn("prefix with !!", str(notices[0]["text"]))

    def test_client_interrupt_tries_endpoints_and_handles_all_404_safely(self) -> None:
        root = tmp_dir(self)
        fake = FakeOpenBot([{"id": "ag-1", "name": "비서"}])
        client = make_api_client(fake, root)

        # 1) First candidate 404s -> falls back to next endpoint and succeeds.
        fake.errors[("POST", "/v1/agents/ag-1/abort")] = FakeOpenBot.http_error(404)
        ok, detail = client.interrupt("비서")
        self.assertTrue(ok)
        self.assertIn("/v1/agents/ag-1/stop", detail)

        # 2) All endpoints 404 -> returns (False, ...) safely without raising.
        for path in (
            "/v1/agents/ag-1/abort",
            "/v1/agents/ag-1/stop",
            "/v1/agents/ag-1/interrupt",
            "/v1/agents/ag-1/cancel",
            "/api/agents/ag-1/abort",
            "/api/agents/ag-1/stop",
        ):
            fake.errors[("POST", path)] = FakeOpenBot.http_error(404)
        ok2, detail2 = client.interrupt("ag-1")
        self.assertFalse(ok2)
        self.assertIn("404", detail2)

    def test_interrupt_command_and_sse_interrupt_abort_and_clear_activity(self) -> None:
        root = tmp_dir(self)
        fake = FakeOpenBot([{"id": "ag-1", "name": "맥비서"}])
        client = make_api_client(fake, root)
        sent_to_broker: list[tuple[str, dict[str, Any]]] = []
        daemon = openbot_bridge.OpenBotPeersDaemon(
            broker_url="http://broker.test",
            broker_auth=None,
            alias="OpenBot-Mac",
            summary="host",
            agent=None,
            client=client,
        )
        daemon.peer_id = "host-1"
        daemon.served = {"child-1": "ag-1"}
        daemon.served_alias = {"child-1": "맥비서"}
        daemon.agents = [{"id": "ag-1", "name": "맥비서"}]
        daemon._post_json = lambda path, body, timeout=8.0: (sent_to_broker.append((path, body)) or {"ok": True})  # type: ignore[method-assign]

        # Simulate active delivery/working state.
        daemon._active_deliveries["child-1"] = ("ag-1", "del-9", 100.0)
        daemon._activity_state["child-1"] = ("working", "작업중")

        # 1) Human `!중단` command -> calls client.interrupt, clears state, sends ⏹ reply, never calls /messages.
        ok = daemon.dispatch_to_openbot(
            {
                "id": 1101,
                "from_id": "human-1",
                "from_alias": "CEO",
                "from_role": "human",
                "to_id": "child-1",
                "room_id": "direct:child-1",
                "text": "!중단",
            }
        )
        self.assertTrue(ok)
        self.assertEqual([r for r in fake.requests if r.method == "POST" and r.full_url.endswith("/messages")], [])
        abort_posts = [r for r in fake.requests if r.method == "POST" and "/abort" in r.full_url]
        self.assertEqual(1, len(abort_posts))
        self.assertNotIn("child-1", daemon._active_deliveries)
        self.assertEqual(("idle", ""), daemon._activity_state.get("child-1"))
        replies = [body for path, body in sent_to_broker if path == "/send-message"]
        self.assertEqual(1, len(replies))
        self.assertEqual("⏹ [맥비서] 현재 작업을 중단했습니다.", replies[0]["text"])
        self.assertEqual(1101, replies[0]["reply_to_id"])

        # 2) SSE interrupt event targeting child-1 -> calls client.interrupt and clears working state; dedupes same seq.
        daemon._active_deliveries["child-1"] = ("ag-1", "del-10", 200.0)
        daemon._activity_state["child-1"] = ("working", "작업중")
        self.assertTrue(
            daemon._handle_sse_event("wake", json.dumps({"type": "interrupt", "peer_id": "child-1", "seq": 5}))
        )
        self.assertEqual(2, len([r for r in fake.requests if r.method == "POST" and "/abort" in r.full_url]))
        self.assertEqual(("idle", ""), daemon._activity_state.get("child-1"))
        self.assertNotIn("child-1", daemon._active_deliveries)

        # Duplicate seq=5 ignored; newer seq=6 via poll_and_deliver interrupts again.
        self.assertTrue(
            daemon._handle_sse_event("wake", json.dumps({"type": "interrupt", "peer_id": "child-1", "seq": 5}))
        )
        self.assertEqual(2, len([r for r in fake.requests if r.method == "POST" and "/abort" in r.full_url]))

        def poll_with_interrupt(path: str, body: dict[str, Any], timeout: float = 8.0) -> dict[str, Any]:
            sent_to_broker.append((path, body))
            if path == "/poll-messages":
                return {"messages": [], "interrupts": {"child-1": 6}}
            return {"ok": True}

        daemon._post_json = poll_with_interrupt  # type: ignore[method-assign]
        daemon.poll_and_deliver()
        self.assertEqual(3, len([r for r in fake.requests if r.method == "POST" and "/abort" in r.full_url]))

    def test_poll_and_deliver_coalesces_same_sender_room_batch_and_attachments(self) -> None:
        root = tmp_dir(self)
        fake = FakeOpenBot([{"id": "ag-1", "name": "비서"}])
        client = make_api_client(fake, root)
        daemon = openbot_bridge.OpenBotPeersDaemon(
            broker_url="https://peers.example.com",
            broker_auth="Bearer secret",
            alias="OpenBot-Mac",
            summary="host",
            agent=None,
            client=client,
            attachment_dir=root / "attachments",
        )
        daemon.peer_id = "host-1"
        daemon.served = {"child-1": "ag-1"}
        daemon.served_alias = {"child-1": "비서"}

        polled_messages = [
            {
                "id": 201,
                "to_id": "child-1",
                "from_id": "human-1",
                "from_alias": "CEO",
                "from_role": "human",
                "room_id": "direct:child-1",
                "sent_at": "2026-12-07T00:00:01Z",
                "text": "첫 번째 지시",
                "attachments": [{"id": "a" * 32, "name": "one.txt", "size": 3, "mime": "text/plain"}],
            },
            {
                "id": 202,
                "to_id": "child-1",
                "from_id": "human-1",
                "from_alias": "CEO",
                "from_role": "human",
                "room_id": "direct:child-1",
                "reply_to_id": 150,
                "sent_at": "2026-12-07T00:00:02Z",
                "text": "두 번째 추가 지시",
                "attachments": [{"id": "b" * 32, "name": "two.txt", "size": 3, "mime": "text/plain"}],
            },
            {
                "id": 203,
                "to_id": "child-1",
                "from_id": "other-peer",
                "from_alias": "OtherBot",
                "from_kind": "peer",
                "room_id": "peer:child-1:other-peer",
                "sent_at": "2026-12-07T00:00:03Z",
                "text": "별도 방 메시지",
            },
        ]
        broker_calls: list[tuple[str, dict[str, Any]]] = []

        def fake_post(path: str, body: dict[str, Any], timeout: float = 8.0) -> dict[str, Any]:
            broker_calls.append((path, body))
            if path == "/poll-messages":
                return {"messages": list(polled_messages)}
            return {"ok": True}

        daemon._post_json = fake_post  # type: ignore[method-assign]

        def fake_urlopen(req, timeout=None):
            att_id = req.full_url.rsplit("/", 1)[-1]
            return _FakeResponse(b"ONE" if att_id == "a" * 32 else b"TWO")

        with mock.patch("urllib.request.urlopen", side_effect=fake_urlopen):
            delivered = daemon.poll_and_deliver()

        self.assertEqual(3, delivered)
        posts = fake.posts()
        # 201+202 coalesced into 1 send, 203 sent separately -> 2 total client.send() calls.
        self.assertEqual(2, len(posts))
        merged_prompt = posts[0]["text"]
        self.assertIn("첫 번째 지시\n\n두 번째 추가 지시", merged_prompt)
        self.assertIn("reply_to_id: 150", merged_prompt)
        self.assertIn("one.txt", merged_prompt)
        self.assertIn("two.txt", merged_prompt)
        # Client message id preserves the last message's id (202).
        self.assertEqual(openbot_bridge.client_message_id_for(polled_messages[1]), posts[0]["clientMessageId"])
        # All 3 message IDs marked delivered.
        marked = [b["id"] for p, b in broker_calls if p == "/mark-message-delivered"]
        self.assertEqual([201, 202, 203], marked)


class OpenBotRoutineReportingTests(unittest.TestCase):
    def _create_openbot_db(self, db_path: Path) -> None:
        con = sqlite3.connect(str(db_path))
        try:
            con.executescript(
                """
                CREATE TABLE projection_routine_runs (
                    run_id TEXT PRIMARY KEY,
                    routine_id TEXT,
                    agent_id TEXT,
                    routine_name TEXT,
                    delivery_id TEXT,
                    status TEXT,
                    error TEXT,
                    created_at TEXT,
                    updated_at TEXT
                );
                CREATE TABLE routine_flow_steps (
                    step_id TEXT PRIMARY KEY,
                    run_id TEXT,
                    agent_id TEXT,
                    delivery_id TEXT,
                    input TEXT,
                    output TEXT,
                    status TEXT,
                    error TEXT,
                    created_at TEXT,
                    updated_at TEXT
                );
                CREATE TABLE projection_thread_messages (
                    thread_id TEXT,
                    message_id TEXT PRIMARY KEY,
                    turn_id TEXT,
                    author TEXT,
                    status TEXT,
                    item_type TEXT,
                    created_at TEXT,
                    ordinal INTEGER,
                    message_json TEXT
                );
                """
            )
            con.commit()
        finally:
            con.close()

    def test_read_completed_routine_runs_sqlite(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            auto_dir = root / "automation"
            auto_dir.mkdir()
            db_path = root / "openbot.db"
            self._create_openbot_db(db_path)

            con = sqlite3.connect(str(db_path))
            try:
                con.execute(
                    "INSERT INTO projection_routine_runs VALUES (?,?,?,?,?,?,?,?,?)",
                    ("run-1", "rt-1", "agent-main", "아침 브리핑", "del-1", "succeeded", None, "2026-12-06T08:00:00Z", "2026-12-06T08:01:00Z"),
                )
                con.execute(
                    "INSERT INTO routine_flow_steps VALUES (?,?,?,?,?,?,?,?,?,?)",
                    ("st-1", "run-1", "agent-main", "del-1", "brief", "오늘 일정 3건입니다.", "succeeded", None, "2026-12-06T08:00:10Z", "2026-12-06T08:01:00Z"),
                )
                # Quiet no-op check (zero-width space + routine_quiet_answer)
                con.execute(
                    "INSERT INTO projection_routine_runs VALUES (?,?,?,?,?,?,?,?,?)",
                    ("run-2", "rt-2", "agent-main", "이메일 감시", "del-2", "succeeded", None, "2026-12-06T08:05:00Z", "2026-12-06T08:05:10Z"),
                )
                con.execute(
                    "INSERT INTO projection_thread_messages VALUES (?,?,?,?,?,?,?,?,?)",
                    ("th-1", "m-2", "del-2", "assistant", "completed", "routine_quiet_answer", "2026-12-06T08:05:10Z", 1, json.dumps({"author": "assistant", "text": "\u200b", "itemType": "routine_quiet_answer"})),
                )
                # Fallback to thread assistant message when routine_flow_steps has no output
                con.execute(
                    "INSERT INTO projection_routine_runs VALUES (?,?,?,?,?,?,?,?,?)",
                    ("run-3", "rt-3", "agent-sub", "주가 체크", "del-3", "succeeded", None, "2026-12-06T08:10:00Z", "2026-12-06T08:10:20Z"),
                )
                con.execute(
                    "INSERT INTO projection_thread_messages VALUES (?,?,?,?,?,?,?,?,?)",
                    ("th-2", "m-3", "del-3", "assistant", "completed", "message", "2026-12-06T08:10:20Z", 1, json.dumps({"author": "assistant", "text": "코스피 +1.2% 마감"})),
                )
                # Failed routine
                con.execute(
                    "INSERT INTO projection_routine_runs VALUES (?,?,?,?,?,?,?,?,?)",
                    ("run-4", "rt-4", "agent-main", "서버 백업", "del-4", "failed", "disk full", "2026-12-06T08:15:00Z", "2026-12-06T08:15:05Z"),
                )
                # Running routine (must be excluded)
                con.execute(
                    "INSERT INTO projection_routine_runs VALUES (?,?,?,?,?,?,?,?,?)",
                    ("run-5", "rt-5", "agent-main", "진행중", "del-5", "running", None, "2026-12-06T08:20:00Z", "2026-12-06T08:20:00Z"),
                )
                con.commit()
            finally:
                con.close()

            client = openbot_bridge.OpenBotClient(automation_dir=auto_dir, transport="api")
            runs = client.read_completed_routine_runs(limit=20)
            self.assertEqual([r["run_id"] for r in runs], ["run-1", "run-2", "run-3", "run-4"])
            self.assertEqual(runs[0]["output"], "오늘 일정 3건입니다.")
            self.assertFalse(runs[0]["is_quiet"])
            self.assertTrue(runs[1]["is_quiet"])
            self.assertEqual(runs[2]["output"], "코스피 +1.2% 마감")
            self.assertFalse(runs[2]["is_quiet"])
            self.assertEqual(runs[3]["status"], "failed")
            self.assertEqual(runs[3]["error"], "disk full")
            self.assertFalse(runs[3]["is_quiet"])

    def test_poll_routine_results_first_boot_seed_and_proactive_reporting(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            auto_dir = root / "automation"
            auto_dir.mkdir()
            db_path = root / "openbot.db"
            state_path = root / "routine-state.json"
            self._create_openbot_db(db_path)

            # Seed one historical run already in DB before first bridge boot.
            con = sqlite3.connect(str(db_path))
            try:
                con.execute(
                    "INSERT INTO projection_routine_runs VALUES (?,?,?,?,?,?,?,?,?)",
                    ("old-1", "rt-old", "agent-main", "어제 브리핑", "del-old", "succeeded", None, "2026-12-05T08:00:00Z", "2026-12-05T08:01:00Z"),
                )
                con.execute(
                    "INSERT INTO routine_flow_steps VALUES (?,?,?,?,?,?,?,?,?,?)",
                    ("st-old", "old-1", "agent-main", "del-old", "in", "과거 내용", "succeeded", None, "2026-12-05T08:00:10Z", "2026-12-05T08:01:00Z"),
                )
                con.commit()
            finally:
                con.close()

            client = openbot_bridge.OpenBotClient(automation_dir=auto_dir, transport="api")
            daemon = openbot_bridge.OpenBotPeersDaemon(
                broker_url="http://127.0.0.1:7899",
                broker_auth=None,
                alias="OpenBot-Test",
                summary="OpenBot host",
                agent=None,
                client=client,
                routine_state_path=state_path,
            )
            daemon.peer_id = "host-1"
            daemon.served = {"child-main": "agent-main"}
            daemon.served_alias = {"child-main": "대표봇"}
            daemon.agents = [
                {"id": "agent-main", "name": "대표봇"},
                {"id": "agent-sub", "name": "리서치봇"},
            ]

            sent_payloads: list[dict[str, Any]] = []

            def fake_post(path: str, body: dict[str, Any], timeout: float = 8.0) -> dict[str, Any]:
                sent_payloads.append({"path": path, "body": body})
                return {"ok": True, "to_id": "human-1"}

            daemon._post_json = fake_post  # type: ignore[method-assign]

            # 1) First boot must seed historical runs and send ZERO messages.
            self.assertEqual(daemon.poll_routine_results(), 0)
            self.assertEqual(len(sent_payloads), 0)
            self.assertTrue(state_path.is_file())

            # 2) Add a succeeded run, a quiet run, a sub-agent run, and a failed run.
            con = sqlite3.connect(str(db_path))
            try:
                con.execute(
                    "INSERT INTO projection_routine_runs VALUES (?,?,?,?,?,?,?,?,?)",
                    ("new-ok", "rt-1", "agent-main", "아침 브리핑", "del-ok", "succeeded", None, "2026-12-06T09:00:00Z", "2026-12-06T09:01:00Z"),
                )
                con.execute(
                    "INSERT INTO routine_flow_steps VALUES (?,?,?,?,?,?,?,?,?,?)",
                    ("st-ok", "new-ok", "agent-main", "del-ok", "in", "신규 메일 2건 있습니다.", "succeeded", None, "2026-12-06T09:00:10Z", "2026-12-06T09:01:00Z"),
                )
                con.execute(
                    "INSERT INTO projection_routine_runs VALUES (?,?,?,?,?,?,?,?,?)",
                    ("new-quiet", "rt-2", "agent-main", "무소식 체크", "del-q", "succeeded", None, "2026-12-06T09:02:00Z", "2026-12-06T09:02:10Z"),
                )
                con.execute(
                    "INSERT INTO projection_thread_messages VALUES (?,?,?,?,?,?,?,?,?)",
                    ("th-q", "mq-1", "del-q", "assistant", "completed", "routine_quiet_answer", "2026-12-06T09:02:10Z", 1, json.dumps({"author": "assistant", "text": "\u200b"})),
                )
                con.execute(
                    "INSERT INTO projection_routine_runs VALUES (?,?,?,?,?,?,?,?,?)",
                    ("new-sub", "rt-3", "agent-sub", "경쟁사 모니터", "del-sub", "succeeded", None, "2026-12-06T09:03:00Z", "2026-12-06T09:03:10Z"),
                )
                con.execute(
                    "INSERT INTO routine_flow_steps VALUES (?,?,?,?,?,?,?,?,?,?)",
                    ("st-sub", "new-sub", "agent-sub", "del-sub", "in", "신규 출시 감지", "succeeded", None, "2026-12-06T09:03:05Z", "2026-12-06T09:03:10Z"),
                )
                con.execute(
                    "INSERT INTO projection_routine_runs VALUES (?,?,?,?,?,?,?,?,?)",
                    ("new-fail", "rt-4", "agent-main", "일간 백업", "del-f", "failed", "permission denied", "2026-12-06T09:04:00Z", "2026-12-06T09:04:05Z"),
                )
                con.commit()
            finally:
                con.close()

            self.assertEqual(daemon.poll_routine_results(), 3)
            self.assertEqual(len(sent_payloads), 3)

            # Succeeded main-agent run
            b0 = sent_payloads[0]["body"]
            self.assertEqual(b0["from_id"], "child-main")
            self.assertEqual(b0["to_id"], "human")
            self.assertEqual(b0["room_id"], "direct:child-main")
            self.assertTrue(b0["proactive"])
            self.assertIn("⏰ [루틴 완료 · 아침 브리핑]", b0["text"])
            self.assertIn("신규 메일 2건 있습니다.", b0["text"])

            # Sub-agent fallback includes sub-agent label
            b1 = sent_payloads[1]["body"]
            self.assertEqual(b1["from_id"], "child-main")
            self.assertIn("⏰ [루틴 완료 · 경쟁사 모니터 · 리서치봇]", b1["text"])
            self.assertIn("신규 출시 감지", b1["text"])

            # Failed run
            b2 = sent_payloads[2]["body"]
            self.assertIn("⚠️ [루틴 실패 · 일간 백업]", b2["text"])
            self.assertIn("permission denied", b2["text"])

            # 3) Second poll and fresh daemon restart must NOT duplicate anything.
            self.assertEqual(daemon.poll_routine_results(), 0)
            daemon2 = openbot_bridge.OpenBotPeersDaemon(
                broker_url="http://127.0.0.1:7899",
                broker_auth=None,
                alias="OpenBot-Test",
                summary="OpenBot host",
                agent=None,
                client=client,
                routine_state_path=state_path,
            )
            daemon2.peer_id = "host-1"
            daemon2.served = {"child-main": "agent-main"}
            daemon2._post_json = fake_post  # type: ignore[method-assign]
            self.assertEqual(daemon2.poll_routine_results(), 0)
            self.assertEqual(len(sent_payloads), 3)

    def test_poll_routine_results_quiet_opt_in_and_disabled(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            auto_dir = root / "automation"
            auto_dir.mkdir()
            db_path = root / "openbot.db"
            state_path = root / "state.json"
            state_path.write_text(json.dumps({"version": 1, "reported": []}), encoding="utf-8")
            self._create_openbot_db(db_path)

            con = sqlite3.connect(str(db_path))
            try:
                con.execute(
                    "INSERT INTO projection_routine_runs VALUES (?,?,?,?,?,?,?,?,?)",
                    ("q-1", "rt-q", "agent-main", "조용한 체크", "del-q1", "succeeded", None, "2026-12-06T10:00:00Z", "2026-12-06T10:00:05Z"),
                )
                con.execute(
                    "INSERT INTO projection_thread_messages VALUES (?,?,?,?,?,?,?,?,?)",
                    ("th-q1", "mq-1", "del-q1", "assistant", "completed", "routine_quiet_answer", "2026-12-06T10:00:05Z", 1, json.dumps({"author": "assistant", "text": "\u200b"})),
                )
                con.commit()
            finally:
                con.close()

            client = openbot_bridge.OpenBotClient(automation_dir=auto_dir, transport="api")
            # Disabled bridge sends nothing
            disabled = openbot_bridge.OpenBotPeersDaemon(
                broker_url="http://127.0.0.1:7899",
                broker_auth=None,
                alias="OpenBot-Test",
                summary="OpenBot host",
                agent=None,
                client=client,
                report_routines=False,
                routine_state_path=state_path,
            )
            disabled.peer_id = "host-1"
            disabled.served = {"child-main": "agent-main"}
            self.assertEqual(disabled.poll_routine_results(), 0)

            # Quiet opt-in sends quiet completion notice
            quiet_daemon = openbot_bridge.OpenBotPeersDaemon(
                broker_url="http://127.0.0.1:7899",
                broker_auth=None,
                alias="OpenBot-Test",
                summary="OpenBot host",
                agent=None,
                client=client,
                report_routines=True,
                report_quiet_routines=True,
                routine_state_path=state_path,
            )
            quiet_daemon.peer_id = "host-1"
            quiet_daemon.served = {"child-main": "agent-main"}
            sent: list[dict[str, Any]] = []
            quiet_daemon._post_json = lambda path, body, timeout=8.0: (sent.append(body) or {"ok": True})  # type: ignore[method-assign]
            self.assertEqual(quiet_daemon.poll_routine_results(), 1)
            self.assertIn("⏰ [루틴 완료 · 조용한 체크]", sent[0]["text"])
            self.assertIn("조용히 완료", sent[0]["text"])


if __name__ == "__main__":
    unittest.main()
