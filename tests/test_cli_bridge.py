from __future__ import annotations

import hashlib
import json
import os
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import time
import unittest
import urllib.error
import urllib.request
from pathlib import Path
from unittest.mock import patch

REPO_ROOT = Path(__file__).resolve().parents[1]
if str(REPO_ROOT) not in sys.path:
    sys.path.insert(0, str(REPO_ROOT))

import cli_bridge

BROKER_PATH = REPO_ROOT / "broker.remote-hub.ts"
TOKEN = "test-cli-bridge-token"


def _free_port() -> int:
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        return int(sock.getsockname()[1])


def _wait_for(predicate, timeout: float = 8.0, interval: float = 0.05, description: str = "condition"):
    deadline = time.time() + timeout
    last = None
    while time.time() < deadline:
        try:
            last = predicate()
            if last:
                return last
        except Exception:
            pass
        time.sleep(interval)
    raise AssertionError(f"timed out waiting for {description}")


def _read_jsonl(path: Path) -> list[dict]:
    if not path.exists():
        return []
    rows = []
    for line in path.read_text(encoding="utf-8").splitlines():
        if line.strip():
            rows.append(json.loads(line))
    return rows


class CliBridgeUnitTests(unittest.TestCase):
    def test_constants_and_auto_detection_order(self) -> None:
        self.assertEqual(cli_bridge.BRIDGE_VERSION, (REPO_ROOT / "VERSION").read_text(encoding="utf-8").strip())
        self.assertEqual(cli_bridge.BRIDGE_ADAPTER, "cli_bridge.py")
        self.assertEqual(cli_bridge.USER_AGENT, "peers-cli-bridge/1.0")
        self.assertEqual(
            cli_bridge.CLI_DETECT_ORDER,
            ("claude", "codex", "agy", "pi", "gemini", "opencode"),
        )

        def fake_which(name: str):
            return f"/mock/bin/{name}" if name in {"gemini", "opencode"} else None

        with patch.object(cli_bridge.shutil, "which", side_effect=fake_which):
            self.assertEqual(cli_bridge.detect_cli("auto"), "gemini")
            self.assertEqual(cli_bridge.detect_cli("gemini"), "gemini")

    def test_auth_normalization_and_no_auth_header_omission(self) -> None:
        self.assertEqual(cli_bridge.normalize_broker_auth(""), "")
        self.assertEqual(cli_bridge.normalize_broker_auth("   "), "")
        self.assertEqual(cli_bridge.normalize_broker_auth("hub-token"), "Bearer hub-token")
        self.assertEqual(cli_bridge.normalize_broker_auth("Bearer hub-token"), "Bearer hub-token")
        self.assertEqual(cli_bridge.normalize_broker_auth("bearer hub-token"), "Bearer hub-token")
        self.assertNotEqual(cli_bridge.normalize_broker_auth("Bearer hub-token"), "Bearer Bearer hub-token")

        no_auth = cli_bridge.HubClient("http://127.0.0.1:1", "")
        self.assertNotIn("Authorization", no_auth.headers(json_body=True))
        with_auth = cli_bridge.HubClient("http://127.0.0.1:1", "hub-token")
        self.assertEqual(with_auth.headers(json_body=True)["Authorization"], "Bearer hub-token")

    def test_env_file_discovery_precedence(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            home = Path(td)
            primary = home / ".peers-bridge" / "hub.env"
            secondary = home / ".config" / "peers-bridge" / "hub.env"
            env_primary = home / "env-primary.env"
            env_fallback = home / "env-fallback.env"
            for path in (primary, secondary, env_primary, env_fallback):
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_text("CLAUDE_PEERS_BROKER_URL=http://example\n", encoding="utf-8")

            self.assertEqual(
                cli_bridge.discover_env_file(None, environ={}, home=home),
                primary,
            )
            primary.unlink()
            self.assertEqual(
                cli_bridge.discover_env_file(None, environ={}, home=home),
                secondary,
            )
            secondary.unlink()
            self.assertEqual(
                cli_bridge.discover_env_file(
                    None,
                    environ={"PEERS_ENV_FILE": str(env_primary), "PEERS_BRIDGE_ENV_FILE": str(env_fallback)},
                    home=home,
                ),
                env_primary,
            )
            self.assertEqual(
                cli_bridge.discover_env_file(None, environ={"PEERS_BRIDGE_ENV_FILE": str(env_fallback)}, home=home),
                env_fallback,
            )
            explicit = home / "explicit.env"
            explicit.write_text("", encoding="utf-8")
            self.assertEqual(
                cli_bridge.discover_env_file(str(explicit), environ={"PEERS_ENV_FILE": str(env_primary)}, home=home),
                explicit,
            )

    def test_claude_invocation_uses_separator_resume_and_safe_defaults(self) -> None:
        inv = cli_bridge.build_cli_invocation(
            "claude",
            "hello world",
            cwd="/work",
            persona="Be helpful",
            model="sonnet",
        )
        self.assertEqual(inv.argv[:4], ["claude", "-p", "--output-format", "json"])
        self.assertEqual(inv.argv[-2:], ["--", "hello world"])
        self.assertIn("--append-system-prompt", inv.argv)
        self.assertIn("Be helpful", inv.argv)
        self.assertIn("--model", inv.argv)
        self.assertNotIn("--permission-mode", inv.argv)
        self.assertTrue(inv.stdin_devnull)
        self.assertIsNone(inv.stdin_text)

        resumed = cli_bridge.build_cli_invocation(
            "claude",
            "second",
            cwd="/work",
            session_id="sess-1",
            auto_approve=True,
        )
        self.assertIn("--resume", resumed.argv)
        self.assertIn("sess-1", resumed.argv)
        self.assertIn("--permission-mode", resumed.argv)
        self.assertIn("bypassPermissions", resumed.argv)
        self.assertEqual(resumed.argv[-2:], ["--", "second"])

    def test_codex_invocation_first_and_resume(self) -> None:
        out = Path("/tmp/codex-last.txt")
        first = cli_bridge.build_cli_invocation(
            "codex",
            "hello",
            cwd="/work/repo",
            output_path=out,
        )
        self.assertEqual(
            first.argv[:7],
            ["codex", "exec", "--json", "--skip-git-repo-check", "-C", "/work/repo", "-o"],
        )
        self.assertEqual(first.argv[7], str(out))
        self.assertEqual(first.argv[-1], "-")
        self.assertEqual(first.stdin_text, "hello")
        self.assertFalse(first.stdin_devnull)
        self.assertNotIn("--dangerously-bypass-approvals-and-sandbox", first.argv)

        resumed = cli_bridge.build_cli_invocation(
            "codex",
            "next",
            cwd="/work/repo",
            session_id="thread-1",
            output_path=out,
            auto_approve=True,
        )
        self.assertEqual(resumed.argv[:4], ["codex", "exec", "resume", "thread-1"])
        self.assertIn("--json", resumed.argv)
        self.assertIn("--skip-git-repo-check", resumed.argv)
        self.assertIn("--dangerously-bypass-approvals-and-sandbox", resumed.argv)
        self.assertEqual(resumed.argv[-1], "-")
        self.assertEqual(resumed.stdin_text, "next")

    def test_agy_prompt_pair_after_output_format(self) -> None:
        inv = cli_bridge.build_cli_invocation(
            "agy",
            "hello agy",
            cwd="/work",
            model="gpt-test",
            session_id="conv-1",
            auto_approve=True,
        )
        self.assertEqual(inv.argv[:3], ["agy", "--output-format", "json"])
        self.assertIn("--disable-slash-commands", inv.argv)
        self.assertLess(inv.argv.index("--output-format"), inv.argv.index("-p"))
        self.assertEqual(inv.argv[-2:], ["-p", "hello agy"])
        self.assertIn("--resume", inv.argv)
        self.assertIn("conv-1", inv.argv)
        self.assertIn("--dangerously-skip-permissions", inv.argv)

    def test_pi_invocation_requires_real_session_file(self) -> None:
        session_file = Path("/tmp/pi-room.jsonl")
        inv = cli_bridge.build_cli_invocation(
            "pi",
            "hello pi",
            cwd="/work",
            persona="persona",
            session_file=session_file,
        )
        self.assertEqual(inv.argv[:3], ["pi", "--mode", "json"])
        self.assertIn("--session", inv.argv)
        self.assertIn(str(session_file), inv.argv)
        self.assertNotIn("--no-session", inv.argv)
        self.assertIn("--append-system-prompt", inv.argv)
        self.assertEqual(inv.argv[-2:], ["--", "hello pi"])

    def test_gemini_invocation_trusts_workspace_in_child_env(self) -> None:
        inv = cli_bridge.build_cli_invocation(
            "gemini",
            "hello gemini",
            cwd="/work",
            model="gemini-test",
            session_id="gem-1",
            auto_approve=True,
        )
        self.assertEqual(inv.argv[:3], ["gemini", "--output-format", "json"])
        self.assertEqual(inv.argv[-2:], ["-p", "hello gemini"])
        self.assertEqual(inv.env.get("GEMINI_CLI_TRUST_WORKSPACE"), "true")
        self.assertIn("--resume", inv.argv)
        self.assertIn("gem-1", inv.argv)
        self.assertIn("--yolo", inv.argv)

    def test_opencode_invocation_uses_separator_and_safe_defaults(self) -> None:
        inv = cli_bridge.build_cli_invocation(
            "opencode",
            "hello opencode",
            cwd="/work",
            session_id="op-1",
        )
        self.assertEqual(inv.argv[:4], ["opencode", "run", "--format", "json"])
        self.assertEqual(inv.argv[-2:], ["--", "hello opencode"])
        self.assertIn("--session", inv.argv)
        self.assertIn("op-1", inv.argv)
        self.assertFalse(any("permission" in arg.lower() or "yolo" in arg.lower() for arg in inv.argv))

    def test_claude_parser_and_auth_error_does_not_persist_session(self) -> None:
        ok = cli_bridge.parse_cli_output(
            "claude",
            json.dumps({"session_id": "s-1", "result": "done", "is_error": False}),
        )
        self.assertEqual(ok.text, "done")
        self.assertEqual(ok.session_id, "s-1")
        self.assertFalse(ok.is_error)

        err = cli_bridge.parse_cli_output(
            "claude",
            json.dumps({"session_id": "bad-session", "result": "401 unauthorized: please login", "is_error": True}),
        )
        self.assertTrue(err.is_error)
        self.assertIsNone(err.session_id)
        self.assertIn("login", err.text.lower())

    def test_codex_parser_thread_id_output_file_and_fallback(self) -> None:
        stdout = "\n".join([
            json.dumps({"type": "thread.started", "thread_id": "thread-1"}),
            json.dumps({"type": "agent_message", "message": "fallback text"}),
        ])
        res = cli_bridge.parse_cli_output("codex", stdout, output_file_text="final text\n")
        self.assertEqual(res.session_id, "thread-1")
        self.assertEqual(res.text, "final text")
        fallback = cli_bridge.parse_cli_output("codex", stdout, output_file_text="")
        self.assertEqual(fallback.text, "fallback text")

    def test_remaining_cli_parsers(self) -> None:
        agy = cli_bridge.parse_cli_output(
            "agy",
            json.dumps({"conversation_id": "conv-1", "response": "agy answer", "status": "ok"}),
        )
        self.assertEqual((agy.session_id, agy.text, agy.is_error), ("conv-1", "agy answer", False))

        pi_stdout = "\n".join([
            json.dumps({"type": "message_end", "message": {"role": "assistant", "content": [{"type": "text", "text": "pi "}]}}),
            json.dumps({"type": "turn_end", "message": {"role": "assistant", "content": [{"type": "text", "text": "answer"}]}}),
        ])
        pi = cli_bridge.parse_cli_output("pi", pi_stdout)
        self.assertEqual(pi.text, "answer")

        gemini = cli_bridge.parse_cli_output(
            "gemini",
            json.dumps({"session_id": "gem-1", "response": "gemini answer"}),
        )
        self.assertEqual((gemini.session_id, gemini.text), ("gem-1", "gemini answer"))

        opencode_stdout = "\n".join([
            json.dumps({"type": "message_start", "sessionID": "op-1"}),
            json.dumps({"type": "message_part", "sessionID": "op-1", "part": {"type": "text", "text": "opencode "}}),
            json.dumps({"type": "message_part", "sessionID": "op-1", "part": {"type": "text", "text": "answer"}}),
        ])
        opencode = cli_bridge.parse_cli_output("opencode", opencode_stdout)
        self.assertEqual(opencode.session_id, "op-1")
        self.assertEqual(opencode.text, "opencode answer")

    def test_per_room_session_persistence_and_reset_command(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            store = cli_bridge.StateStore(Path(td))
            store.set_session("claude-bot", "grp:room", {"session_id": "s-1"})
            store.set_peer_id("single", "peer-1")
            reloaded = cli_bridge.StateStore(Path(td))
            self.assertEqual(reloaded.get_session("claude-bot", "grp:room")["session_id"], "s-1")
            self.assertEqual(reloaded.get_peer_id("single"), "peer-1")
            reloaded.reset_session("claude-bot", "grp:room")
            self.assertEqual(reloaded.get_session("claude-bot", "grp:room"), {})
            self.assertTrue(cli_bridge.is_reset_command("!초기화"))
            self.assertTrue(cli_bridge.is_reset_command("!reset"))
            self.assertTrue(cli_bridge.is_reset_command("/new"))
            self.assertTrue(cli_bridge.is_interrupt_command("!중단"))
            self.assertTrue(cli_bridge.is_interrupt_command("/stop"))

    def test_idle_interrupt_does_not_latch_and_seq_deduplicates(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td).resolve()
            hub = cli_bridge.HubClient("http://127.0.0.1:1", "")
            state = cli_bridge.StateStore(root / "state")
            agent = cli_bridge.BotAgent(hub=hub, state=state, alias="TestBot", cli="claude", cwd=str(root))
            # Idle interrupt must never latch _interrupt_pending
            agent.interrupt(reason="idle")
            self.assertFalse(agent._interrupt_pending)
            # interrupt_seq deduplication
            calls: list[str] = []
            orig_interrupt = agent.interrupt
            def spy_interrupt(*, reason: str = "command") -> None:
                calls.append(reason)
                orig_interrupt(reason=reason)
            agent.interrupt = spy_interrupt  # type: ignore[method-assign]
            self.assertTrue(agent._maybe_handle_interrupt_seq(1, reason="poll"))
            self.assertFalse(agent._maybe_handle_interrupt_seq(1, reason="poll"))
            self.assertFalse(agent._maybe_handle_interrupt_seq(0, reason="poll"))
            self.assertTrue(agent._maybe_handle_interrupt_seq(2, reason="hub"))
            self.assertEqual(calls, ["poll", "hub"])
            # Pre-spawn latch clears inside _run_cli so subsequent turns recover
            agent._active_work = 1
            orig_interrupt(reason="mid-start")
            self.assertTrue(agent._interrupt_pending)
            inv = cli_bridge.CliInvocation(argv=[sys.executable, "-c", "print('ok')"], cwd=str(root))
            code, _, _, interrupted = agent._run_cli(inv, "grp:test")
            self.assertEqual(code, -15)
            self.assertTrue(interrupted)
            self.assertFalse(agent._interrupt_pending)
            code2, out2, _, interrupted2 = agent._run_cli(inv, "grp:test")
            self.assertEqual(code2, 0)
            self.assertFalse(interrupted2)
            self.assertIn("ok", out2)

    def test_pi_reset_deletes_session_jsonl_file(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td).resolve()
            hub = cli_bridge.HubClient("http://127.0.0.1:1", "")
            state = cli_bridge.StateStore(root / "state")
            agent = cli_bridge.BotAgent(hub=hub, state=state, alias="PiBot", cli="pi", cwd=str(root))
            session_file = agent._session_file_for_room("grp:pi-room")
            session_file.write_text('{"type":"turn"}\n', encoding="utf-8")
            self.assertTrue(session_file.exists())
            sent: list[str] = []
            agent._send_reply = lambda msg, text: sent.append(text)  # type: ignore[method-assign]
            agent._mark_done = lambda ids: None  # type: ignore[method-assign]
            agent._handle_reset({"room_id": "grp:pi-room", "from_id": "human", "ids": [1]})
            self.assertFalse(session_file.exists())
            self.assertTrue(sent and "초기화" in sent[0])

    def test_nonzero_cli_exit_does_not_persist_session_id(self) -> None:
        with tempfile.TemporaryDirectory() as td:
            root = Path(td).resolve()
            hub = cli_bridge.HubClient("http://127.0.0.1:1", "")
            state = cli_bridge.StateStore(root / "state")
            agent = cli_bridge.BotAgent(hub=hub, state=state, alias="CodexBot", cli="codex", cwd=str(root))
            agent._post_activity = lambda activity, detail="": None  # type: ignore[method-assign]
            agent._send_reply = lambda msg, text: None  # type: ignore[method-assign]
            codex_stdout = json.dumps({"type": "thread.started", "thread_id": "bad-thread-1"}) + "\n"
            agent._run_cli = lambda inv, room_id: (1, codex_stdout, "auth failed", False)  # type: ignore[method-assign]
            agent._process_message({"id": 9, "from_id": "human", "room_id": "grp:c", "text": "hi"})
            self.assertEqual(state.get_session(agent.agent_key, "grp:c"), {})

    def test_sanitize_attachment_name_and_codex_toml_atomic_upsert(self) -> None:
        for hostile in ("../../../etc/passwd", "..\\..\\secret.txt", "/abs/path/file.pdf", "a\x00b.txt", ""):
            clean = cli_bridge.sanitize_attachment_name(hostile)
            self.assertNotIn("..", clean)
            self.assertNotIn("/", clean)
            self.assertNotIn("\\", clean)
            self.assertNotIn("\x00", clean)
            self.assertTrue(len(clean) > 0)
        with tempfile.TemporaryDirectory() as td:
            cfg = Path(td) / "config.toml"
            cli_bridge._upsert_codex_mcp(cfg, "https://hub.example/mcp", "Bearer tok-123")
            mode = cfg.stat().st_mode & 0o777
            self.assertEqual(mode, 0o600)
            # Prepend unrelated section and re-upsert without auth
            cfg.write_text('[other]\nflag = true\n\n' + cfg.read_text(encoding="utf-8"), encoding="utf-8")
            cli_bridge._upsert_codex_mcp(cfg, "https://hub.example/mcp", "")
            updated = cfg.read_text(encoding="utf-8")
            self.assertIn("[other]\nflag = true", updated)
            self.assertIn("[mcp_servers.peers-bridge]", updated)
            self.assertNotIn("http_headers", updated)
            self.assertNotIn("tok-123", updated)

    def test_setup_mcp_best_effort_skips_pi_and_retries_claude_already_exists(self) -> None:
        self.assertEqual(
            cli_bridge.setup_mcp("pi", "https://hub.example", "tok", peer_id="p1", best_effort=True),
            0,
        )
        self.assertEqual(
            cli_bridge.setup_mcp("pi", "https://hub.example", "tok", peer_id="p1", best_effort=False),
            2,
        )
        calls: list[list[str]] = []

        def fake_run(cmd, **kwargs):
            calls.append(list(cmd))
            if len(calls) == 1:
                return subprocess.CompletedProcess(cmd, 1, "", "MCP server peers-bridge already exists in user config")
            return subprocess.CompletedProcess(cmd, 0, "ok", "")

        with patch.object(cli_bridge.shutil, "which", return_value="/usr/local/bin/claude"), patch.object(
            cli_bridge.subprocess, "run", side_effect=fake_run
        ):
            rc = cli_bridge.setup_mcp("claude", "https://hub.example", "Bearer secret-77", peer_id="peer42", best_effort=True)
        self.assertEqual(rc, 0)
        self.assertEqual(len(calls), 3)
        self.assertEqual(calls[0][:6], ["claude", "mcp", "add", "--scope", "user", "--transport"])
        self.assertIn("https://hub.example/mcp?peer=peer42", calls[0])
        self.assertEqual(calls[1], ["claude", "mcp", "remove", "--scope", "user", "peers-bridge"])
        self.assertEqual(calls[2], calls[0])

    def test_dockerfile_copies_cli_bridge_and_grokbot_bridge(self) -> None:
        dockerfile = (REPO_ROOT / "Dockerfile").read_text(encoding="utf-8")
        self.assertIn("cli_bridge.py", dockerfile)
        self.assertIn("grokbot_bridge.py", dockerfile)


class CliBridgeLiveBrokerTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name).resolve()
        self.db_path = self.root / "peers.db"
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
        self.broker = subprocess.Popen(
            ["bun", str(BROKER_PATH)],
            cwd=REPO_ROOT,
            env=env,
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        _wait_for(self._health_ok, timeout=8.0, description="broker health")

    def tearDown(self) -> None:
        if self.broker.poll() is None:
            self.broker.terminate()
            try:
                self.broker.wait(timeout=4)
            except subprocess.TimeoutExpired:
                self.broker.kill()
                self.broker.wait(timeout=2)
        self.tmp.cleanup()

    def _health_ok(self) -> bool:
        try:
            with urllib.request.urlopen(f"{self.base}/health", timeout=0.4) as resp:
                return resp.status == 200
        except Exception:
            return False

    def _req(self, method: str, path: str, body: dict | None = None, expected: int | None = None) -> tuple[int, dict]:
        headers = {"Authorization": f"Bearer {TOKEN}"}
        data = None
        if body is not None:
            headers["Content-Type"] = "application/json"
            data = json.dumps(body).encode("utf-8")
        req = urllib.request.Request(f"{self.base}{path}", data=data, headers=headers, method=method)
        try:
            with urllib.request.urlopen(req, timeout=6) as resp:
                payload = json.loads(resp.read().decode("utf-8") or "{}")
                status = resp.status
        except urllib.error.HTTPError as exc:
            payload = json.loads(exc.read().decode("utf-8") or "{}")
            status = exc.code
        if expected is not None:
            self.assertEqual(status, expected, payload)
        return status, payload

    def _peers(self) -> list[dict]:
        code, payload = self._req("GET", "/api/peers", expected=200)
        return payload["peers"]

    def _find_peer(self, alias: str) -> dict | None:
        for peer in self._peers():
            if peer.get("alias") == alias:
                return peer
        return None

    def _write_mock_claude(self, directory: Path, log_path: Path) -> Path:
        bin_dir = directory / "bin"
        bin_dir.mkdir(parents=True, exist_ok=True)
        script = bin_dir / "claude"
        script.write_text(
            """#!/usr/bin/env python3
import json
import os
import signal
import sys
import time

prompt = sys.argv[-1] if len(sys.argv) > 1 else ""
record = {
    "argv": sys.argv[1:],
    "pid": os.getpid(),
    "cwd": os.getcwd(),
    "trust_workspace": os.environ.get("GEMINI_CLI_TRUST_WORKSPACE"),
}
log = os.environ.get("MOCK_CLI_LOG")
if log:
    with open(log, "a", encoding="utf-8") as fh:
        fh.write(json.dumps(record, ensure_ascii=False) + "\\n")

if "slow" in prompt.lower():
    started = os.environ.get("MOCK_CLI_STARTED")
    terminated = os.environ.get("MOCK_CLI_TERMINATED")
    if started:
        with open(started, "w", encoding="utf-8") as fh:
            fh.write(str(os.getpid()))
    def _term(_sig, _frame):
        if terminated:
            with open(terminated, "w", encoding="utf-8") as fh:
                fh.write("terminated")
        sys.exit(0)
    signal.signal(signal.SIGTERM, _term)
    time.sleep(60)

print(json.dumps({
    "session_id": "claude-session-1",
    "result": "REPLY:" + prompt,
    "is_error": False,
}))
""",
            encoding="utf-8",
        )
        script.chmod(0o755)
        self.assertEqual(log_path.parent, directory)
        return bin_dir

    def _write_hub_env(self, path: Path) -> None:
        path.write_text(
            "\n".join(
                [
                    f"CLAUDE_PEERS_BROKER_URL={self.base}",
                    f"CLAUDE_PEERS_BROKER_AUTH={TOKEN}",
                    "",
                ]
            ),
            encoding="utf-8",
        )

    def _start_daemon(self, args: list[str], *, home: Path, bin_dir: Path, log_path: Path) -> subprocess.Popen:
        env = os.environ.copy()
        env.update(
            {
                "PATH": str(bin_dir) + os.pathsep + env.get("PATH", ""),
                "HOME": str(home),
                "MOCK_CLI_LOG": str(log_path),
                "MOCK_CLI_STARTED": str(self.root / "mock-started"),
                "MOCK_CLI_TERMINATED": str(self.root / "mock-terminated"),
            }
        )
        env.pop("CLAUDE_PEERS_BROKER_AUTH", None)
        env.pop("CLAUDE_PEERS_BROKER_URL", None)
        stdout_path = self.root / "daemon.log"
        stdout_file = open(stdout_path, "ab", buffering=0)
        self.addCleanup(stdout_file.close)
        proc = subprocess.Popen(
            [sys.executable, *args],
            cwd=self.root,
            env=env,
            stdout=stdout_file,
            stderr=subprocess.STDOUT,
            start_new_session=True,
        )
        self.addCleanup(self._stop_process, proc)
        return proc

    @staticmethod
    def _stop_process(proc: subprocess.Popen) -> None:
        if proc.poll() is not None:
            return
        try:
            os.killpg(os.getpgid(proc.pid), signal.SIGTERM)
        except Exception:
            proc.terminate()
        try:
            proc.wait(timeout=4)
        except subprocess.TimeoutExpired:
            try:
                os.killpg(os.getpgid(proc.pid), signal.SIGKILL)
            except Exception:
                proc.kill()
            proc.wait(timeout=2)

    def test_register_role_is_persisted_but_human_is_rejected(self) -> None:
        _, claude = self._req(
            "POST",
            "/register",
            {
                "pid": 4321,
                "cwd": "/tmp",
                "summary": "CLI bot",
                "logical_name": "RoleClaude",
                "role": "claude",
                "bridge_mode": "cloud",
            },
            expected=200,
        )
        _, human = self._req(
            "POST",
            "/register",
            {
                "pid": 4322,
                "cwd": "/tmp",
                "summary": "escalation attempt",
                "logical_name": "RoleHumanAttempt",
                "role": "human",
                "bridge_mode": "cloud",
            },
            expected=200,
        )
        _, long_role = self._req(
            "POST",
            "/register",
            {
                "pid": 4323,
                "cwd": "/tmp",
                "summary": "long role",
                "logical_name": "RoleLongAttempt",
                "role": "x" * 33,
                "bridge_mode": "cloud",
            },
            expected=200,
        )
        peers = {p["id"]: p for p in self._peers()}
        self.assertEqual(peers[claude["id"]]["role"], "claude")
        self.assertNotEqual(peers[human["id"]]["role"].lower(), "human")
        self.assertEqual(peers[long_role["id"]]["role"], "peer")

    def test_bundle_manifest_cli_bridge_and_cloud_bootstrap_30min_guidance(self) -> None:
        code, manifest = self._req("GET", "/api/bundle/manifest", expected=200)
        self.assertIn("cli_bridge.py", manifest["files"])
        want_sha = hashlib.sha256((REPO_ROOT / "cli_bridge.py").read_bytes()).hexdigest()
        self.assertEqual(manifest["files"]["cli_bridge.py"]["sha256"], want_sha)

        req = urllib.request.Request(
            f"{self.base}/api/bundle/cli_bridge.py",
            headers={"Authorization": f"Bearer {TOKEN}"},
        )
        with urllib.request.urlopen(req, timeout=5) as resp:
            raw = resp.read()
            self.assertEqual(resp.headers.get("X-Bundle-Sha256"), want_sha)
            self.assertEqual(hashlib.sha256(raw).hexdigest(), want_sha)

        _, reg = self._req(
            "POST",
            "/register",
            {"pid": 1111, "cwd": "/tmp", "summary": "bootstrap target", "logical_name": "BootstrapBot", "bridge_mode": "cloud"},
            expected=200,
        )
        _, boot = self._req("POST", f"/api/peers/{reg['id']}/cloud-bootstrap", {"send": False}, expected=201)
        self.assertEqual(boot["expires_in_sec"], 1800)
        self.assertIn("custom.peers-bridge", boot["prompt"])
        self.assertIn("peers_api.py", boot["prompt"])
        self.assertIn("peers_inbox_watch.py", boot["prompt"])
        self.assertIn("seen.json", boot["prompt"])
        self.assertIn("watch.log", boot["prompt"])
        self.assertIn("queue.jsonl", boot["prompt"])
        self.assertIn("15초", boot["prompt"])
        self.assertIn("4요소", boot["prompt"])
        self.assertIn("peers-bridge-inbox", boot["prompt"])
        self.assertIn("peers-bridge-watcher", boot["prompt"])
        self.assertIn("중복 크론", boot["prompt"])
        self.assertNotIn("peers_watch.py", boot["prompt"])
        self.assertNotIn("listen --exec", boot["prompt"])
        self.assertNotIn("실시간 대화는 브릿지가 담당", boot["prompt"])

    def test_single_bot_sse_reply_resume_reset_interrupt_and_remote_update(self) -> None:
        home = self.root / "home"
        state_dir = self.root / "state"
        workdir = self.root / "work"
        for path in (home, state_dir, workdir):
            path.mkdir(parents=True, exist_ok=True)
        log_path = self.root / "mock-cli.jsonl"
        bin_dir = self._write_mock_claude(self.root, log_path)
        env_file = self.root / "hub.env"
        self._write_hub_env(env_file)
        bridge_copy = self.root / "cli_bridge.py"
        shutil.copy2(REPO_ROOT / "cli_bridge.py", bridge_copy)

        proc = self._start_daemon(
            [
                str(bridge_copy),
                "--env-file",
                str(env_file),
                "--cli",
                "claude",
                "--name",
                "Claude-Bot",
                "--cwd",
                str(workdir),
                "--state-dir",
                str(state_dir),
                "--poll-interval",
                "30",
                "--heartbeat-interval",
                "0.4",
            ],
            home=home,
            bin_dir=bin_dir,
            log_path=log_path,
        )
        self.assertIsNone(proc.poll())

        peer = _wait_for(lambda: self._find_peer("Claude-Bot"), description="single bot registration")
        self.assertEqual(peer["kind"], "peer")
        self.assertEqual(peer["role"], "claude")
        self.assertEqual(peer["client_adapter"], "cli_bridge.py")
        self.assertEqual(peer["client_version"], cli_bridge.BRIDGE_VERSION)
        self.assertNotIn(TOKEN, (self.root / "daemon.log").read_text(encoding="utf-8", errors="replace"))

        _, human = self._req("POST", "/api/peers", {"alias": "CEO", "role": "human"}, expected=201)
        self._req(
            "POST",
            "/api/messages",
            {"from_id": human["id"], "to_id": peer["id"], "text": "hello room", "room_id": "grp:test", "auto_task": False},
            expected=201,
        )
        _wait_for(lambda: len(_read_jsonl(log_path)) >= 1, timeout=7.0, description="first mock CLI invocation")
        first = _read_jsonl(log_path)[0]
        self.assertEqual(first["argv"][-2:], ["--", first["argv"][-1]])
        self.assertIn("hello room", first["argv"][-1])
        self.assertNotIn("--resume", first["argv"])
        self.assertEqual(first["cwd"], str(workdir))

        def first_reply():
            code, msgs = self._req("GET", "/api/messages", expected=200)
            for msg in msgs.get("messages", []):
                if msg.get("from_id") == peer["id"] and "REPLY:" in msg.get("text", ""):
                    return msg
            return None

        reply = _wait_for(first_reply, timeout=7.0, description="bot reply")
        self.assertEqual(reply["room_id"], "grp:test")

        self._req(
            "POST",
            "/api/messages",
            {"from_id": human["id"], "to_id": peer["id"], "text": "second room", "room_id": "grp:test", "auto_task": False},
            expected=201,
        )
        _wait_for(lambda: len(_read_jsonl(log_path)) >= 2, timeout=7.0, description="second mock CLI invocation")
        second = _read_jsonl(log_path)[1]
        self.assertIn("--resume", second["argv"])
        self.assertIn("claude-session-1", second["argv"])

        state = json.loads((state_dir / "state.json").read_text(encoding="utf-8"))
        self.assertEqual(state["sessions"]["claude-bot"]["grp:test"]["session_id"], "claude-session-1")

        before_reset_count = len(_read_jsonl(log_path))
        self._req(
            "POST",
            "/api/messages",
            {"from_id": human["id"], "to_id": peer["id"], "text": "/new", "room_id": "grp:test", "auto_task": False},
            expected=201,
        )

        def reset_done():
            try:
                current = json.loads((state_dir / "state.json").read_text(encoding="utf-8"))
                return "grp:test" not in current.get("sessions", {}).get("claude-bot", {})
            except Exception:
                return False

        _wait_for(reset_done, timeout=7.0, description="session reset")
        time.sleep(0.3)
        self.assertEqual(len(_read_jsonl(log_path)), before_reset_count)

        self._req(
            "POST",
            "/api/messages",
            {"from_id": human["id"], "to_id": peer["id"], "text": "slow work", "room_id": "grp:test", "auto_task": False},
            expected=201,
        )
        _wait_for(lambda: (self.root / "mock-started").exists(), timeout=7.0, description="slow mock start")
        self._req(
            "POST",
            "/api/messages",
            {"from_id": human["id"], "to_id": peer["id"], "text": "!중단", "room_id": "grp:test", "auto_task": False},
            expected=201,
        )
        _wait_for(lambda: (self.root / "mock-terminated").exists(), timeout=7.0, description="mock process termination")

        code, update = self._req("POST", f"/api/peers/{peer['id']}/update", {}, expected=200)
        self.assertTrue(update["ok"])
        self.assertEqual(update["mode"], "remote_bridge")

        def update_finished():
            current = self._find_peer("Claude-Bot")
            if current and current.get("remote_update_status") in {"updated", "failed"}:
                return current
            return None

        updated = _wait_for(update_finished, timeout=8.0, description="remote update lifecycle")
        self.assertEqual(updated["remote_update_status"], "updated")

    def test_multi_bot_host_registers_parent_and_two_pid_zero_children(self) -> None:
        home = self.root / "home"
        state_dir = self.root / "state"
        workdir = self.root / "work"
        for path in (home, state_dir, workdir):
            path.mkdir(parents=True, exist_ok=True)
        log_path = self.root / "mock-cli.jsonl"
        bin_dir = self._write_mock_claude(self.root, log_path)
        env_file = self.root / "hub.env"
        self._write_hub_env(env_file)
        bridge_copy = self.root / "cli_bridge.py"
        shutil.copy2(REPO_ROOT / "cli_bridge.py", bridge_copy)
        config = self.root / "cli-bots.json"
        config.write_text(
            json.dumps(
                {
                    "host_name": "CLI-Mac",
                    "host_summary": "Mac CLI bot host",
                    "bots": [
                        {"alias": "Claude-Lead", "cli": "claude", "cwd": str(workdir), "model": "", "persona": "", "auto_approve": False},
                        {"alias": "Claude-Review", "cli": "claude", "cwd": str(workdir), "model": "", "persona": "", "auto_approve": False},
                    ],
                }
            ),
            encoding="utf-8",
        )

        proc = self._start_daemon(
            [
                str(bridge_copy),
                "--env-file",
                str(env_file),
                "--config",
                str(config),
                "--state-dir",
                str(state_dir),
                "--poll-interval",
                "30",
                "--heartbeat-interval",
                "0.4",
            ],
            home=home,
            bin_dir=bin_dir,
            log_path=log_path,
        )
        self.assertIsNone(proc.poll())

        host = _wait_for(lambda: self._find_peer("CLI-Mac"), description="host registration")
        children = _wait_for(
            lambda: [p for p in self._peers() if p.get("host_id") == host["id"]] if self._find_peer("CLI-Mac") else [],
            timeout=8.0,
            description="host children",
        )
        _wait_for(lambda: len([p for p in self._peers() if p.get("host_id") == host["id"]]) == 2, description="two children")
        children = [p for p in self._peers() if p.get("host_id") == host["id"]]
        self.assertEqual(host["kind"], "openbot-host")
        self.assertEqual(host["role"], "cli")
        self.assertEqual({c["alias"] for c in children}, {"Claude-Lead", "Claude-Review"})
        for child in children:
            self.assertEqual(child["kind"], "openbot")
            self.assertEqual(child["host_id"], host["id"])
            self.assertEqual(child["pid"], 0)
            self.assertIn(child["agent_id"], {"claude-lead", "claude-review"})
            self.assertEqual(child["client_adapter"], "cli_bridge.py")
        self.assertEqual(len(children), 2)

    def test_idle_interrupt_and_hub_interrupt_api_recover_cleanly(self) -> None:
        home = self.root / "home"
        state_dir = self.root / "state"
        workdir = self.root / "work"
        for path in (home, state_dir, workdir):
            path.mkdir(parents=True, exist_ok=True)
        log_path = self.root / "mock-cli.jsonl"
        bin_dir = self._write_mock_claude(self.root, log_path)
        env_file = self.root / "hub.env"
        self._write_hub_env(env_file)
        bridge_copy = self.root / "cli_bridge.py"
        shutil.copy2(REPO_ROOT / "cli_bridge.py", bridge_copy)

        proc = self._start_daemon(
            [
                str(bridge_copy),
                "--env-file",
                str(env_file),
                "--cli",
                "claude",
                "--name",
                "Recover-Bot",
                "--cwd",
                str(workdir),
                "--state-dir",
                str(state_dir),
                "--poll-interval",
                "0.3",
                "--heartbeat-interval",
                "0.4",
            ],
            home=home,
            bin_dir=bin_dir,
            log_path=log_path,
        )
        self.assertIsNone(proc.poll())
        peer = _wait_for(lambda: self._find_peer("Recover-Bot"), description="recover bot registration")
        _, human = self._req("POST", "/api/peers", {"alias": "CEO", "role": "human"}, expected=201)

        # 1. Idle !중단 must not brick subsequent turns
        self._req(
            "POST",
            "/api/messages",
            {"from_id": human["id"], "to_id": peer["id"], "text": "!중단", "room_id": "grp:rec", "auto_task": False},
            expected=201,
        )
        time.sleep(0.6)
        self._req(
            "POST",
            "/api/messages",
            {"from_id": human["id"], "to_id": peer["id"], "text": "after idle stop", "room_id": "grp:rec", "auto_task": False},
            expected=201,
        )
        _wait_for(lambda: len(_read_jsonl(log_path)) >= 1, timeout=7.0, description="reply after idle stop")
        def reply_with(substr: str):
            _, msgs = self._req("GET", "/api/messages", expected=200)
            for msg in msgs.get("messages", []):
                if msg.get("from_id") == peer["id"] and substr in msg.get("text", ""):
                    return msg
            return None
        _wait_for(lambda: reply_with("after idle stop"), timeout=7.0, description="bot reply 1 after idle stop")

        # 2. Dashboard POST /api/peers/:id/interrupt must deduplicate interrupt_seq and not brick next turn
        self._req("POST", f"/api/peers/{peer['id']}/interrupt", {"room_id": "grp:rec"}, expected=200)
        time.sleep(0.8)  # allow multiple polls with sticky interrupt_seq=1
        self._req(
            "POST",
            "/api/messages",
            {"from_id": human["id"], "to_id": peer["id"], "text": "after hub interrupt", "room_id": "grp:rec", "auto_task": False},
            expected=201,
        )
        _wait_for(lambda: reply_with("after hub interrupt"), timeout=7.0, description="bot reply 2 after hub interrupt")

    def test_single_bot_with_setup_mcp_registers_peer_id_and_stays_online(self) -> None:
        home = self.root / "home"
        state_dir = self.root / "state"
        workdir = self.root / "work"
        for path in (home, state_dir, workdir):
            path.mkdir(parents=True, exist_ok=True)
        log_path = self.root / "mock-cli.jsonl"
        bin_dir = self.root / "bin"
        bin_dir.mkdir(parents=True, exist_ok=True)
        mcp_log = self.root / "mcp-calls.jsonl"
        claude_script = bin_dir / "claude"
        claude_script.write_text(
            f"""#!/usr/bin/env python3
import json, os, sys
argv = sys.argv[1:]
if argv[:1] == ["mcp"]:
    logf = {str(mcp_log)!r}
    prev = open(logf).read().splitlines() if os.path.exists(logf) else []
    with open(logf, "a", encoding="utf-8") as fh:
        fh.write(json.dumps(argv) + "\\n")
    if argv[:2] == ["mcp", "add"] and not prev:
        print("MCP server peers-bridge already exists in user config", file=sys.stderr)
        sys.exit(1)
    print("ok")
    sys.exit(0)
prompt = argv[-1] if argv else ""
with open({str(log_path)!r}, "a", encoding="utf-8") as fh:
    fh.write(json.dumps({{"argv": argv}}) + "\\n")
print(json.dumps({{"session_id": "mcp-s1", "result": "MCP_LIVE_OK:" + prompt, "is_error": False}}))
""",
            encoding="utf-8",
        )
        claude_script.chmod(0o755)

        # Also test that --cli pi --setup-mcp stays online (does not exit 2)
        pi_script = bin_dir / "pi"
        pi_script.write_text(
            """#!/usr/bin/env python3
import json
print(json.dumps({"type": "turn_end", "message": {"role": "assistant", "content": [{"type": "text", "text": "PI_SETUP_OK"}]}}))
""",
            encoding="utf-8",
        )
        pi_script.chmod(0o755)

        env_file = self.root / "hub.env"
        self._write_hub_env(env_file)
        bridge_copy = self.root / "cli_bridge.py"
        shutil.copy2(REPO_ROOT / "cli_bridge.py", bridge_copy)

        proc = self._start_daemon(
            [
                str(bridge_copy),
                "--env-file",
                str(env_file),
                "--cli",
                "claude",
                "--name",
                "MCP-Live-Bot",
                "--cwd",
                str(workdir),
                "--state-dir",
                str(state_dir / "claude"),
                "--setup-mcp",
                "--poll-interval",
                "0.3",
                "--heartbeat-interval",
                "0.4",
            ],
            home=home,
            bin_dir=bin_dir,
            log_path=log_path,
        )
        peer = _wait_for(lambda: self._find_peer("MCP-Live-Bot"), description="claude --setup-mcp online")
        self.assertIsNone(proc.poll())
        mcp_calls = _wait_for(lambda: _read_jsonl(mcp_log) if len(_read_jsonl(mcp_log)) >= 3 else None, description="idempotent claude mcp add retry")
        self.assertIn(f"{self.base}/mcp?peer={peer['id']}", mcp_calls[0])
        self.assertEqual(mcp_calls[1], ["mcp", "remove", "--scope", "user", "peers-bridge"])
        self.assertIn(f"{self.base}/mcp?peer={peer['id']}", mcp_calls[2])

        _, human = self._req("POST", "/api/peers", {"alias": "CEO", "role": "human"}, expected=201)
        self._req(
            "POST",
            "/api/messages",
            {"from_id": human["id"], "to_id": peer["id"], "text": "ping after setup-mcp", "room_id": "grp:mcp", "auto_task": False},
            expected=201,
        )
        def got_reply():
            _, msgs = self._req("GET", "/api/messages", expected=200)
            return next((m for m in msgs.get("messages", []) if m.get("from_id") == peer["id"] and "MCP_LIVE_OK:" in m.get("text", "")), None)
        _wait_for(got_reply, timeout=7.0, description="reply from daemon launched with --setup-mcp")

        pi_proc = self._start_daemon(
            [
                str(bridge_copy),
                "--env-file",
                str(env_file),
                "--cli",
                "pi",
                "--name",
                "Pi-Setup-Bot",
                "--cwd",
                str(workdir),
                "--state-dir",
                str(state_dir / "pi"),
                "--setup-mcp",
                "--poll-interval",
                "0.3",
                "--heartbeat-interval",
                "0.4",
            ],
            home=home,
            bin_dir=bin_dir,
            log_path=log_path,
        )
        pi_peer = _wait_for(lambda: self._find_peer("Pi-Setup-Bot"), description="pi --setup-mcp stays online")
        self.assertIsNone(pi_proc.poll())
        self.assertEqual(pi_peer["role"], "pi")


if __name__ == "__main__":
    unittest.main()
