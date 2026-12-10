from __future__ import annotations

import contextlib
import io
import os
import unittest
from unittest import mock

import openbot_bridge


class OpenBotSendFlagParserTests(unittest.TestCase):
    def run_main(self, argv: list[str]):
        captured: list[dict] = []
        clean_env = {k: v for k, v in os.environ.items() if not k.startswith("CLAUDE_PEERS_")}
        clean_env["CLAUDE_PEERS_NAME"] = "OpenBot-Mac-Rep"

        def fake_cli_send(*args, **kwargs):
            captured.append({"args": args, "kwargs": kwargs})
            return 0

        with mock.patch("openbot_bridge._load_env_defaults"), \
                mock.patch.dict(os.environ, clean_env, clear=True), \
                mock.patch("openbot_bridge.cli_send", side_effect=fake_cli_send):
            rc = openbot_bridge.main(argv)
        return rc, captured

    def test_name_and_as_forms_set_sender_alias(self) -> None:
        cases = [
            (["peers-send", "CEO", "hello", "--name", "OpenBot-Mac-agent-1"], "OpenBot-Mac-agent-1"),
            (["peers-send", "CEO", "hello", "--name=OpenBot-Mac-agent-2"], "OpenBot-Mac-agent-2"),
            (["peers-send", "CEO", "hello", "--as", "OpenBot-Mac-agent-3"], "OpenBot-Mac-agent-3"),
            (["peers-send", "CEO", "hello", "--as=OpenBot-Mac-agent-4"], "OpenBot-Mac-agent-4"),
        ]
        for argv, expected in cases:
            with self.subTest(argv=argv):
                rc, captured = self.run_main(argv)
                self.assertEqual(0, rc)
                self.assertEqual(expected, captured[-1]["args"][6])

    def test_room_id_forms_are_aliases_for_room(self) -> None:
        cases = [
            (["peers-send", "CEO", "hello", "--room", "room-1"], "room-1"),
            (["peers-send", "CEO", "hello", "--room=room-2"], "room-2"),
            (["peers-send", "CEO", "hello", "--room-id", "room-3"], "room-3"),
            (["peers-send", "CEO", "hello", "--room-id=room-4"], "room-4"),
        ]
        for argv, expected in cases:
            with self.subTest(argv=argv):
                rc, captured = self.run_main(argv)
                self.assertEqual(0, rc)
                self.assertEqual(expected, captured[-1]["kwargs"]["room_id"])

    def test_reply_to_forms_parse_positive_integer(self) -> None:
        for argv in [
            ["peers-send", "CEO", "hello", "--reply-to", "42"],
            ["peers-send", "CEO", "hello", "--reply-to=43"],
        ]:
            with self.subTest(argv=argv):
                rc, captured = self.run_main(argv)
                self.assertEqual(0, rc)
                self.assertIn("reply_to_id", captured[-1]["kwargs"])
                self.assertGreater(captured[-1]["kwargs"]["reply_to_id"], 0)

    def test_dashdash_makes_following_flag_like_tokens_literal_message_text(self) -> None:
        rc, captured = self.run_main([
            "peers-send", "CEO", "hello", "--", "-f", "--proactive", "--name", "Literal",
        ])
        self.assertEqual(0, rc)
        self.assertEqual("hello -f --proactive --name Literal", captured[-1]["args"][4])
        self.assertIsNone(captured[-1]["args"][5])
        self.assertIsNone(captured[-1]["args"][6])
        self.assertNotIn("proactive", captured[-1]["kwargs"])

    def test_usage_errors_for_empty_aliases_and_invalid_reply_to(self) -> None:
        cases = [
            ["peers-send", "CEO", "hello", "--name="],
            ["peers-send", "CEO", "hello", "--as="],
            ["peers-send", "CEO", "hello", "--name", ""],
            ["peers-send", "CEO", "hello", "--as", ""],
            ["peers-send", "CEO", "hello", "--name", "--"],
            ["peers-send", "CEO", "hello", "--as", "--"],
            ["peers-send", "CEO", "hello", "--reply-to", "0"],
            ["peers-send", "CEO", "hello", "--reply-to", "-1"],
            ["peers-send", "CEO", "hello", "--reply-to", "abc"],
            ["peers-send", "CEO", "hello", "--reply-to="],
            ["peers-send", "CEO", "hello", "--reply-to", "--"],
            ["peers-send", "CEO", "hello", "--reply-to"],
        ]
        clean_env = {k: v for k, v in os.environ.items() if not k.startswith("CLAUDE_PEERS_")}
        clean_env["CLAUDE_PEERS_NAME"] = "OpenBot-Mac-Rep"
        for argv in cases:
            with self.subTest(argv=argv):
                stderr = io.StringIO()
                with mock.patch("openbot_bridge._load_env_defaults"), \
                        mock.patch.dict(os.environ, clean_env, clear=True), \
                        contextlib.redirect_stderr(stderr):
                    rc = openbot_bridge.main(argv)
                self.assertEqual(2, rc)
                self.assertIn("Usage:", stderr.getvalue())

    def test_room_value_errors(self) -> None:
        cases = [
            ["peers-send", "CEO", "hello", "--room", ""],
            ["peers-send", "CEO", "hello", "--room="],
            ["peers-send", "CEO", "hello", "--room", "--"],
            ["peers-send", "CEO", "hello", "--room-id", ""],
            ["peers-send", "CEO", "hello", "--room-id="],
            ["peers-send", "CEO", "hello", "--room-id", "--"],
        ]
        clean_env = {k: v for k, v in os.environ.items() if not k.startswith("CLAUDE_PEERS_")}
        clean_env["CLAUDE_PEERS_NAME"] = "OpenBot-Mac-Rep"
        for argv in cases:
            with self.subTest(argv=argv):
                stderr = io.StringIO()
                with mock.patch("openbot_bridge._load_env_defaults"), \
                        mock.patch.dict(os.environ, clean_env, clear=True), \
                        contextlib.redirect_stderr(stderr):
                    rc = openbot_bridge.main(argv)
                self.assertEqual(2, rc)
                self.assertIn("Usage:", stderr.getvalue())


class OpenBotSendPayloadTests(unittest.TestCase):
    def run_cli_send(self, *, as_alias: str | None = None, reply_to_id: int | None = None):
        calls: list[tuple[str, dict | None]] = []

        def fake_req(url, auth, method, path, body=None, timeout=8.0):
            calls.append((path, body))
            if path == "/list-peers":
                return [
                    {"id": "rep-id", "alias": "OpenBot-Mac-Rep"},
                    {"id": "agent-id", "alias": "OpenBot-Mac-agent-1"},
                ]
            if path == "/send-message":
                return {"ok": True, "to_id": "ceo-id", "to_alias": "CEO"}
            raise AssertionError(f"unexpected path {path}")

        kwargs = {}
        if reply_to_id is not None:
            kwargs["reply_to_id"] = reply_to_id
        stderr = io.StringIO()
        with mock.patch("openbot_bridge._api_request", side_effect=fake_req), contextlib.redirect_stderr(stderr):
            rc = openbot_bridge.cli_send(
                "https://peers.example.com",
                None,
                "OpenBot-Mac-Rep",
                "CEO",
                "hello",
                None,
                as_alias,
                **kwargs,
            )
        return rc, calls, stderr.getvalue()

    def test_reply_to_id_included_when_positive(self) -> None:
        rc, calls, _ = self.run_cli_send(as_alias="OpenBot-Mac-agent-1", reply_to_id=42)
        self.assertEqual(0, rc)
        send_body = calls[-1][1]
        self.assertEqual("agent-id", send_body["from_id"])
        self.assertEqual(42, send_body["reply_to_id"])

    def test_reply_to_id_omitted_when_absent(self) -> None:
        rc, calls, _ = self.run_cli_send(as_alias="OpenBot-Mac-agent-1")
        self.assertEqual(0, rc)
        self.assertNotIn("reply_to_id", calls[-1][1])

    def test_explicit_unknown_name_fails_instead_of_impersonating_default(self) -> None:
        rc, calls, stderr = self.run_cli_send(as_alias="OpenBot-Mac-agent-unknown")
        self.assertEqual(1, rc)
        self.assertIn("OpenBot-Mac-agent-unknown", stderr)
        self.assertNotIn("/send-message", [path for path, _ in calls])

    def test_explicit_alias_can_match_registered_peer_id(self) -> None:
        rc, calls, _ = self.run_cli_send(as_alias="agent-id")
        self.assertEqual(0, rc)
        self.assertEqual("agent-id", calls[-1][1]["from_id"])


class OpenBotPromptHintTests(unittest.TestCase):
    def test_prompt_hint_includes_reply_to_for_positive_message_id(self) -> None:
        prompt = openbot_bridge._format_task(
            {
                "id": 42,
                "from_id": "ceo-id",
                "from_alias": "CEO",
                "from_kind": "peer",
                "sent_at": "2026-12-10T00:00:00Z",
                "text": "status?",
            },
            self_alias="OpenBot-Mac-agent-1",
        )
        self.assertIn("--reply-to 42", prompt)

    def test_prompt_hint_omits_reply_to_for_nonpositive_message_id(self) -> None:
        prompt = openbot_bridge._format_task(
            {
                "id": 0,
                "from_id": "ceo-id",
                "from_alias": "CEO",
                "from_kind": "peer",
                "sent_at": "2026-12-10T00:00:00Z",
                "text": "status?",
            },
            self_alias="OpenBot-Mac-agent-1",
        )
        self.assertNotIn("--reply-to", prompt)


if __name__ == "__main__":
    unittest.main()
