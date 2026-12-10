"""Unit tests for scripts/verify_onboarding_isolation_gate.py (pure Python stdlib)."""

from __future__ import annotations

import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[1]
GATE_SCRIPT = REPO_ROOT / "scripts" / "verify_onboarding_isolation_gate.py"


class TemporaryGitRepo:
    """Helper creating an isolated git repository for gate verification tests."""

    def __init__(self) -> None:
        self._tmp = tempfile.TemporaryDirectory(prefix="onb-gate-test-")
        self.root = Path(self._tmp.name)
        self._git("init")
        self._git("config", "user.email", "gate-test@example.com")
        self._git("config", "user.name", "Gate Tester")
        self.write_file("README.md", "# Initial\n")
        self.write_file("dashboard.html", "<html><body>hello</body></html>\n")
        self.write_file("cmd/peers/main.go", "package main\nfunc usage() {}\n")
        self.write_file("broker.remote-hub.ts", "// broker\n")
        self.write_file("internal/connect/herdr.go", "package connect\n")
        self.write_file("apps/mobile/pubspec.yaml", "name: peers_mobile\nversion: 0.8.4+1\n")
        self.write_file("tests/test_cli_bridge.py", "# existing test\n")
        self.base_sha = self.commit("initial base")

    def cleanup(self) -> None:
        self._tmp.cleanup()

    def _git(self, *args: str) -> str:
        proc = subprocess.run(
            ["git", "-C", str(self.root), *args],
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            check=False,
        )
        if proc.returncode != 0:
            raise AssertionError(f"git {' '.join(args)} failed: {proc.stderr}")
        return proc.stdout.strip()

    def write_file(self, rel_path: str, content: str) -> Path:
        target = self.root / rel_path
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(content, encoding="utf-8")
        return target

    def commit(self, message: str) -> str:
        self._git("add", "-A")
        self._git("commit", "-m", message)
        return self._git("rev-parse", "HEAD")

    def run_gate(
        self,
        *,
        base: str | None = None,
        head: str | None = "HEAD",
        staged: bool = False,
        working_tree: bool = False,
        as_json: bool = True,
    ) -> tuple[int, str, dict | None]:
        cmd = [
            sys.executable,
            str(GATE_SCRIPT),
            "--repo",
            str(self.root),
            "--base",
            base or self.base_sha,
        ]
        if head is not None and not staged and not working_tree:
            cmd.extend(["--head", head])
        if staged:
            cmd.append("--staged")
        if working_tree:
            cmd.append("--working-tree")
        if as_json:
            cmd.append("--json")
        proc = subprocess.run(
            cmd,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            check=False,
        )
        parsed = None
        if as_json and proc.stdout.strip():
            parsed = json.loads(proc.stdout)
        return proc.returncode, proc.stdout + proc.stderr, parsed


class OnboardingIsolationGateTests(unittest.TestCase):
    def setUp(self) -> None:
        self.repo = TemporaryGitRepo()

    def tearDown(self) -> None:
        self.repo.cleanup()

    def test_gate_script_is_executable(self) -> None:
        self.assertTrue(GATE_SCRIPT.is_file(), "gate script must exist")
        self.assertTrue(os.access(GATE_SCRIPT, os.X_OK), "gate script must be chmod +x")

    def test_clean_onboarding_docs_ui_cli_diff_passes(self) -> None:
        self.repo.write_file("README.md", "# Updated Docs\nCREATE TABLE in docs is allowed\n")
        self.repo.write_file("README.ko.md", "# 한국어 문서\n")
        self.repo.write_file("docs/README.md", "# Docs Hub\n")
        self.repo.write_file("llms.txt", "# peers-bridge\n")
        self.repo.write_file(
            "dashboard.html",
            "<html><body><div id='onboarding'>#token=safe-fragment</div></body></html>\n",
        )
        self.repo.write_file(
            "cmd/peers/main.go",
            'package main\nfunc usage() { println("help text") }\n',
        )
        self.repo.write_file("cmd/peers/help_test.go", "package main\n")
        self.repo.write_file("internal/setup/doctor.go", "package setup\n")
        self.repo.write_file("apps/mobile/lib/screens/onboarding_screen.dart", "// ui\n")
        self.repo.commit("clean onboarding changes")

        code, out, payload = self.repo.run_gate()
        self.assertEqual(code, 0, out)
        assert payload is not None
        self.assertTrue(payload["ok"])
        self.assertEqual(payload["violations"], [])

    def test_tests_bridge_filename_does_not_false_block(self) -> None:
        self.repo.write_file(
            "tests/test_cli_bridge.py",
            "# contains CREATE TABLE and ?token= and .innerHTML = inside tests\n",
        )
        self.repo.write_file("tests/test_openbot_bridge.py", "# also allowed\n")
        self.repo.commit("update bridge tests")

        code, out, payload = self.repo.run_gate()
        self.assertEqual(code, 0, out)
        assert payload is not None
        self.assertTrue(payload["ok"])

    def test_gate_script_itself_does_not_self_block(self) -> None:
        self.repo.write_file(
            "scripts/verify_onboarding_isolation_gate.py",
            GATE_SCRIPT.read_text(encoding="utf-8"),
        )
        self.repo.commit("add isolation gate script")

        code, out, payload = self.repo.run_gate()
        self.assertEqual(code, 0, out)
        assert payload is not None
        self.assertTrue(payload["ok"])

    def test_touched_broker_remote_hub_is_blocked(self) -> None:
        self.repo.write_file("broker.remote-hub.ts", "// mutated broker\n")
        self.repo.commit("touch broker")

        code, out, payload = self.repo.run_gate()
        self.assertEqual(code, 2, out)
        assert payload is not None
        self.assertFalse(payload["ok"])
        self.assertEqual(payload["violations"][0]["rule"], "deny_list")
        self.assertEqual(payload["violations"][0]["path"], "broker.remote-hub.ts")

    def test_touched_internal_connect_is_blocked(self) -> None:
        self.repo.write_file("internal/connect/herdr.go", "package connect\n// edited\n")
        self.repo.commit("touch internal/connect")

        code, out, payload = self.repo.run_gate()
        self.assertEqual(code, 2, out)
        assert payload is not None
        self.assertEqual(payload["violations"][0]["rule"], "deny_list")
        self.assertEqual(payload["violations"][0]["path"], "internal/connect/herdr.go")

    def test_touched_mobile_pubspec_is_blocked(self) -> None:
        self.repo.write_file("apps/mobile/pubspec.yaml", "name: peers_mobile\nversion: 0.9.0+1\n")
        self.repo.commit("touch pubspec")

        code, out, payload = self.repo.run_gate()
        self.assertEqual(code, 2, out)
        assert payload is not None
        self.assertEqual(payload["violations"][0]["rule"], "deny_list")
        self.assertEqual(payload["violations"][0]["path"], "apps/mobile/pubspec.yaml")

    def test_dashboard_sql_query_token_and_inner_html_are_blocked(self) -> None:
        for label, snippet, expected_rule in (
            ("sql-create", "const q = 'CREATE TABLE evil (id INT)';", "content_sql"),
            ("sql-pragma", "const p = 'PRAGMA journal_mode = WAL';", "content_sql"),
            ("query-token", "const u = 'https://hub.example/pair?token=' + t;", "content_query_token"),
            ("amp-token", "const u = 'https://hub.example/pair?a=1&token=' + t;", "content_query_token"),
            ("inner-html", "el.innerHTML = userText;", "content_inner_html"),
            ("inner-html-plus", "el.innerHTML += userText;", "content_inner_html"),
        ):
            with self.subTest(label=label):
                sub_repo = TemporaryGitRepo()
                try:
                    sub_repo.write_file(
                        "dashboard.html",
                        f"<html><body><script>{snippet}</script></body></html>\n",
                    )
                    sub_repo.commit(f"inject {label}")
                    code, out, payload = sub_repo.run_gate()
                    self.assertEqual(code, 2, out)
                    assert payload is not None
                    rules = [v["rule"] for v in payload["violations"]]
                    self.assertIn(expected_rule, rules)
                finally:
                    sub_repo.cleanup()

    def test_cmd_peers_main_go_guards_db_and_runtime_endpoints(self) -> None:
        self.repo.write_file(
            "cmd/peers/main.go",
            'package main\nimport _ "modernc.org/sqlite"\nconst ep = "/send-message"\n',
        )
        self.repo.commit("forbidden main.go edits")

        code, out, payload = self.repo.run_gate()
        self.assertEqual(code, 2, out)
        assert payload is not None
        rules = [v["rule"] for v in payload["violations"]]
        self.assertIn("content_main_go", rules)

    def test_unlisted_random_file_is_blocked_fail_closed(self) -> None:
        self.repo.write_file("random_scratch/foo.txt", "hello\n")
        self.repo.commit("add unlisted file")

        code, out, payload = self.repo.run_gate()
        self.assertEqual(code, 2, out)
        assert payload is not None
        self.assertEqual(payload["violations"][0]["rule"], "allowlist")
        self.assertEqual(payload["violations"][0]["path"], "random_scratch/foo.txt")

    def test_worktree_mode_catches_untracked_forbidden_and_unlisted_files(self) -> None:
        self.repo.write_file("leak.sqlite3", "binary")
        self.repo.write_file("unlisted_notes.txt", "notes")
        # Not committed, not staged!
        code, out, payload = self.repo.run_gate(head="WORKTREE")
        self.assertEqual(code, 2, out)
        assert payload is not None
        self.assertEqual(payload["mode"], "worktree")
        by_path = {v["path"]: v["rule"] for v in payload["violations"]}
        self.assertEqual(by_path.get("leak.sqlite3"), "deny_list")
        self.assertEqual(by_path.get("unlisted_notes.txt"), "allowlist")

    def test_migration_and_sql_precedence(self) -> None:
        # *migration* under docs/ is allowed, under root/src is denied
        self.repo.write_file("docs/migration-guide.md", "# Guide\n")
        self.repo.commit("docs migration guide")
        code, out, _ = self.repo.run_gate()
        self.assertEqual(code, 0, out)

        # *.sql even inside docs/ is denied because deny-list runs first
        self.repo.write_file("docs/schema.sql", "CREATE TABLE x(id INT);\n")
        self.repo.commit("forbidden sql inside docs")
        code, out, payload = self.repo.run_gate()
        self.assertEqual(code, 2, out)
        assert payload is not None
        self.assertEqual(payload["violations"][0]["rule"], "deny_list")
        self.assertEqual(payload["violations"][0]["path"], "docs/schema.sql")

    def test_staged_mode_checks_index(self) -> None:
        self.repo.write_file("cli_bridge.py", "# forbidden root daemon\n")
        self.repo._git("add", "cli_bridge.py")

        code, out, payload = self.repo.run_gate(staged=True)
        self.assertEqual(code, 2, out)
        assert payload is not None
        self.assertEqual(payload["mode"], "staged")
        self.assertEqual(payload["violations"][0]["rule"], "deny_list")
        self.assertEqual(payload["violations"][0]["path"], "cli_bridge.py")


if __name__ == "__main__":
    unittest.main()
