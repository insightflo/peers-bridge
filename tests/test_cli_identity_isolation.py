from __future__ import annotations

import io
import json
import os
import sys
import tempfile
import unittest
import urllib.error
from pathlib import Path
from unittest import mock

REPO_ROOT = Path(__file__).resolve().parents[1]
if str(REPO_ROOT) not in sys.path:
    sys.path.insert(0, str(REPO_ROOT))

import peers_client


class CliIdentityIsolationTest(unittest.TestCase):
    def _clean_env(self, extra: dict[str, str] | None = None) -> dict[str, str]:
        env = {
            k: v
            for k, v in os.environ.items()
            if k
            not in {
                "PEERS_STATE_DIR",
                "CLAUDE_PEERS_STATE_DIR",
                "CLAUDE_PEERS_NAME",
                "PEERS_BRIDGE_NAME",
                "HC_TERMINAL_ID",
                "HERDR_TERMINAL_ID",
                "OPENBOT_AGENT_ID",
                "PEERS_BRIDGE_AGENT_ID",
                "PEERS_BRIDGE_PEER_ID",
                "PEERS_ENV_FILE",
                "PEERS_BRIDGE_ENV_FILE",
            }
        }
        if extra:
            env.update(extra)
        return env

    def test_send_and_reply_with_from_never_clobber_state_or_register(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            state_dir = Path(td) / "hunter-state"
            state_dir.mkdir(parents=True, exist_ok=True)
            state_file = state_dir / "state.json"
            original_state = json.dumps(
                {
                    "peer_id": "mgjqq5rv",
                    "alias": "헌터",
                    "inbox_index": {
                        "55": {"from_id": "human-1", "from_alias": "CEO", "room_id": "room-55"}
                    },
                },
                ensure_ascii=False,
                indent=2,
            )
            state_file.write_text(original_state, encoding="utf-8")

            calls: list[tuple[str, str, dict | None]] = []

            def fake_request(self_client, method: str, path: str, payload=None):
                calls.append((method, path, payload))
                if path == "/list-peers":
                    return [{"id": "o53btbz5", "alias": "시스", "kind": "openbot"}]
                if path == "/send-message":
                    return {"ok": True, "id": 901}
                raise AssertionError(f"unexpected request {method} {path}")

            with (
                mock.patch.dict(os.environ, self._clean_env(), clear=True),
                mock.patch.object(peers_client.PeersClient, "request_json", fake_request),
                mock.patch("sys.stdout", new_callable=io.StringIO),
            ):
                rc1 = peers_client.main([
                    "--broker-url", "https://hub.example",
                    "--state-dir", str(state_dir),
                    "send", "--from", "child-1", "70gey445", "direct hello",
                    "--room", "peer:70gey445:child-1", "--reply-to", "42",
                ])
                rc2 = peers_client.main([
                    "--broker-url", "https://hub.example",
                    "--state-dir", str(state_dir),
                    "send", "--from", "시스", "70gey445", "alias hello",
                ])
                rc3 = peers_client.main([
                    "--broker-url", "https://hub.example",
                    "--state-dir", str(state_dir),
                    "reply", "--from", "child-9", "55", "reply hello",
                ])

            self.assertEqual((rc1, rc2, rc3), (0, 0, 0))
            self.assertEqual(state_file.read_text(encoding="utf-8"), original_state)
            paths = [p for _, p, _ in calls]
            self.assertNotIn("/register", paths)
            self.assertNotIn("/heartbeat", paths)
            send_bodies = [body for _, p, body in calls if p == "/send-message"]
            self.assertEqual(len(send_bodies), 3)
            self.assertEqual(send_bodies[0]["from_id"], "child-1")
            self.assertEqual(send_bodies[0]["reply_to_id"], 42)
            self.assertEqual(send_bodies[1]["from_id"], "o53btbz5")
            self.assertEqual(send_bodies[2]["from_id"], "child-9")
            self.assertEqual(send_bodies[2]["to_id"], "human-1")
            self.assertEqual(send_bodies[2]["room_id"], "room-55")
            self.assertEqual(send_bodies[2]["reply_to_id"], 55)

    def test_herdr_terminal_auto_isolation_resolves_child_state_dir(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            home = Path(td)
            t155_dir = home / ".peers-bridge" / "herdr-state" / "children" / "t155"
            t155_dir.mkdir(parents=True, exist_ok=True)
            (t155_dir / "state.json").write_text(
                json.dumps({"peer_id": "brjgrcv7", "alias": "paperwork 리드"}, ensure_ascii=False),
                encoding="utf-8",
            )
            # Shared flat state.json belongs to a different bot (헌터).
            shared = home / ".peers-bridge" / "state.json"
            shared.write_text(
                json.dumps({"peer_id": "mgjqq5rv", "alias": "헌터"}, ensure_ascii=False),
                encoding="utf-8",
            )

            with (
                mock.patch.object(Path, "home", return_value=home),
                mock.patch.dict(os.environ, self._clean_env({"HC_TERMINAL_ID": "t155"}), clear=True),
            ):
                client = peers_client.PeersClient("https://hub.example", "tok", "")
                self.assertEqual(client.state_dir, t155_dir)
                self.assertEqual(client.peer_id, "brjgrcv7")
                self.assertEqual(client.name, "paperwork 리드")

            # HERDR_TERMINAL_ID works identically without --name in main().
            sent_payloads: list[dict] = []

            def fake_request(self_client, method: str, path: str, payload=None):
                if path == "/heartbeat":
                    return {"ok": True}
                if path == "/send-message":
                    sent_payloads.append(dict(payload))
                    return {"ok": True, "id": 100}
                raise AssertionError(f"unexpected {method} {path}")

            with (
                mock.patch.object(Path, "home", return_value=home),
                mock.patch.dict(os.environ, self._clean_env({"HERDR_TERMINAL_ID": "t155"}), clear=True),
                mock.patch.object(peers_client.PeersClient, "request_json", fake_request),
                mock.patch("sys.stdout", new_callable=io.StringIO),
            ):
                rc = peers_client.main(["--broker-url", "https://hub.example", "send", "human", "from t155"])
            self.assertEqual(rc, 0)
            self.assertEqual(len(sent_payloads), 1)
            self.assertEqual(sent_payloads[0]["from_id"], "brjgrcv7")

            # Unsafe terminal ID must be rejected.
            with (
                mock.patch.object(Path, "home", return_value=home),
                mock.patch.dict(os.environ, self._clean_env({"HC_TERMINAL_ID": "../escape"}), clear=True),
            ):
                client_bad = peers_client.PeersClient("https://hub.example", "tok", "TestBot")
                self.assertEqual(client_bad.state_dir, home / ".peers-bridge" / "client" / "testbot")

    def test_korean_names_and_openbot_agent_env_isolate_state_dirs(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            home = Path(td)
            shared = home / ".peers-bridge" / "state.json"
            shared.parent.mkdir(parents=True, exist_ok=True)
            shared.write_text(json.dumps({"peer_id": "shared-id"}), encoding="utf-8")

            with (
                mock.patch.object(Path, "home", return_value=home),
                mock.patch.dict(os.environ, self._clean_env(), clear=True),
            ):
                hunter = peers_client.PeersClient("https://hub.example", "tok", "헌터")
                sis = peers_client.PeersClient("https://hub.example", "tok", "시스")
                self.assertNotEqual(hunter.state_dir, sis.state_dir)
                self.assertEqual(hunter.peer_id, "")
                self.assertEqual(sis.peer_id, "")

            with (
                mock.patch.object(Path, "home", return_value=home),
                mock.patch.dict(os.environ, self._clean_env({"OPENBOT_AGENT_ID": "agent-sis"}), clear=True),
            ):
                ag = peers_client.PeersClient("https://hub.example", "tok", "")
                self.assertEqual(ag.state_dir, home / ".peers-bridge" / "agents" / "agent-sis")

            # --as and PEERS_BRIDGE_NAME are accepted by parser/main.
            args = peers_client.build_parser().parse_args(["--as", "섭스", "peers"])
            self.assertEqual(args.name, "섭스")

    def test_409_adoption_blocks_openbot_child_and_ambiguous_duplicates(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            home = Path(td)
            with (
                mock.patch.object(Path, "home", return_value=home),
                mock.patch.dict(os.environ, self._clean_env(), clear=True),
            ):
                # 1. Online openbot child peer MUST NOT be adopted by peer or openbot-host.
                for is_host in (False, True):
                    client = peers_client.PeersClient(
                        "https://hub.example",
                        "tok",
                        "시스",
                        state_dir=home / ("host" if is_host else "peer"),
                        is_host=is_host,
                    )
                    hb_calls = 0

                    def fake_req_openbot(method: str, path: str, payload=None):
                        nonlocal hb_calls
                        if path == "/register":
                            raise urllib.error.HTTPError("https://hub.example/register", 409, "Conflict", {}, None)
                        if path == "/list-peers":
                            return [{"id": "o53btbz5", "alias": "시스", "kind": "openbot", "status": "online"}]
                        if path == "/heartbeat":
                            hb_calls += 1
                            return {"ok": True}
                        raise AssertionError(path)

                    client.request_json = fake_req_openbot
                    with self.assertRaises(urllib.error.HTTPError) as ctx:
                        client.register()
                    self.assertEqual(ctx.exception.code, 409)
                    self.assertEqual(hb_calls, 0)

                # 2. Ambiguous duplicate peers MUST NOT be adopted.
                dup_client = peers_client.PeersClient(
                    "https://hub.example",
                    "tok",
                    "DupBot",
                    state_dir=home / "dup",
                )
                dup_hb_calls = 0

                def fake_req_dup(method: str, path: str, payload=None):
                    nonlocal dup_hb_calls
                    if path == "/register":
                        raise urllib.error.HTTPError("https://hub.example/register", 409, "Conflict", {}, None)
                    if path == "/list-peers":
                        return [
                            {"id": "p1", "alias": "DupBot", "kind": "peer"},
                            {"id": "p2", "alias": "DupBot", "kind": "peer"},
                        ]
                    if path == "/heartbeat":
                        dup_hb_calls += 1
                        return {"ok": True}
                    raise AssertionError(path)

                dup_client.request_json = fake_req_dup
                with self.assertRaises(urllib.error.HTTPError) as ctx:
                    dup_client.register()
                self.assertEqual(ctx.exception.code, 409)
                self.assertEqual(dup_hb_calls, 0)


if __name__ == "__main__":
    unittest.main()
