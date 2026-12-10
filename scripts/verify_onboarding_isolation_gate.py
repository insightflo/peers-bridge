#!/usr/bin/env python3
"""Hard-blocking Zero-DB / Zero-Core-Runtime Isolation Gate for onboarding work.

Inspects git diffs (commit range, staged index, or working tree + untracked files)
and exits 2 if any change violates:
  1. Forbidden path deny-list (evaluated first against full repo-relative paths)
  2. Fail-closed onboarding surface allowlist
  3. Scoped added-line content guards (SQL/DDL, query-string tokens, main.go
     runtime boundaries, and HTML innerHTML sinks)

Pure Python standard library only.
"""

from __future__ import annotations

import argparse
import fnmatch
import json
import os
import re
import subprocess
import sys
from dataclasses import asdict, dataclass
from pathlib import Path
from typing import Iterable, Sequence

EXIT_OK = 0
EXIT_ERROR = 1
EXIT_BLOCKED = 2

# 1. Forbidden Path Deny-List (strictly repo-relative paths / prefixes)
DENY_EXACT_PATHS: frozenset[str] = frozenset(
    {
        # Exact root broker & server files
        "broker.ts",
        "broker.remote-hub.ts",
        "Dockerfile",
        "docker-compose.yml",
        "docker-compose.yaml",
        # Exact root Python bridge daemons (never matches tests/test_*_bridge.py)
        "bridge.py",
        "openbot_bridge.py",
        "grokbot_bridge.py",
        "herdr_bridge.py",
        "cli_bridge.py",
        "service_bridge.py",
        "peers_client.py",
        # Dependency manifests & release metadata
        "package.json",
        "package-lock.json",
        "bun.lock",
        "bun.lockb",
        "go.mod",
        "go.sum",
        "apps/mobile/pubspec.yaml",
        "apps/mobile/pubspec.lock",
        "VERSION",
        "plugin.yaml",
        # Mobile API transport layer
        "apps/mobile/lib/services/hub_api_client.dart",
    }
)

DENY_PREFIXES: tuple[str, ...] = (
    "internal/connect/",
    "internal/hub/",
    "internal/version/",
    "voice-agent/",
    "apps/mobile/android/",
    "apps/mobile/ios/",
    ".github/workflows/",
    "apps/mobile/lib/models/",
)

DENY_ROOT_GLOBS: tuple[str, ...] = (
    "server*.ts",
    "mcp-server*.ts",
)

DB_FILE_RE = re.compile(r"\.(?:sql|db|sqlite[^/]*)$", re.IGNORECASE)

# 2. Strict Onboarding Surface Allowlist (fail-closed)
ALLOW_EXACT_PATHS: frozenset[str] = frozenset(
    {
        "README.md",
        "README.ko.md",
        "CONTRIBUTING.md",
        "llms.txt",
        "skills/peers/SKILL.md",
        "scripts/install.sh",
        "scripts/install.ps1",
        "scripts/install-openbot-host-linux.sh",
        "scripts/verify_onboarding_isolation_gate.py",
        "cmd/peers/main.go",
        "internal/setup/doctor.go",
        "internal/setup/mcp.go",
        "dashboard.html",
        "apps/mobile/lib/screens/onboarding_screen.dart",
        "apps/mobile/lib/screens/hubs_tab.dart",
        "apps/mobile/lib/screens/peers_tab.dart",
        "apps/mobile/lib/widgets/post_auth_connect_dialog.dart",
        "apps/mobile/lib/widgets/pure_qr_painter.dart",
        "apps/mobile/lib/state/hub_controller.dart",
    }
)

ALLOW_PREFIXES: tuple[str, ...] = (
    "docs/",
    "tests/",
    "apps/mobile/test/",
)

# 3. Added-Line Content Guard scope (NEVER run on gate script, markdown docs, or tests)
CONTENT_GUARD_EXACT_PATHS: frozenset[str] = frozenset(
    {
        "dashboard.html",
        "docs/index.html",
        "cmd/peers/main.go",
        "internal/setup/doctor.go",
        "internal/setup/mcp.go",
        "scripts/install.sh",
        "scripts/install.ps1",
        "scripts/install-openbot-host-linux.sh",
    }
)

INNER_HTML_GUARD_PATHS: frozenset[str] = frozenset(
    {
        "dashboard.html",
        "docs/index.html",
    }
)

SQL_MUTATION_RE = re.compile(
    r"\b(?:(?:CREATE\s+TABLE|ALTER\s+TABLE|DROP\s+TABLE|CREATE\s+INDEX|"
    r"INSERT\s+INTO|DELETE\s+FROM)\b|PRAGMA\s+)",
    re.IGNORECASE,
)

QUERY_TOKEN_RE = re.compile(r"[?&]token=", re.IGNORECASE)

MAIN_GO_GUARD_RE = re.compile(
    r"(?:database/sql|modernc\.org/sqlite|CREATE\s+TABLE|ALTER\s+TABLE|"
    r"DROP\s+TABLE|/send-message|/ack-messages|/register|/heartbeat|/poll-messages)",
    re.IGNORECASE,
)

INNER_HTML_RE = re.compile(r"\.innerHTML\s*[+]?=")

HUNK_HEADER_RE = re.compile(r"^@@ -\d+(?:,\d+)? \+(\d+)(?:,\d+)? @@")


@dataclass(frozen=True)
class Violation:
    rule: str
    path: str
    detail: str
    line: int | None = None
    snippet: str = ""


def normalize_rel_path(path: str) -> str:
    rel = path.replace("\\", "/").strip()
    while rel.startswith("./"):
        rel = rel[2:]
    return rel


def match_deny_list(path: str) -> str | None:
    """Return a human-readable deny reason if path is forbidden, else None."""
    rel = normalize_rel_path(path)

    if DB_FILE_RE.search(rel):
        return "Forbidden DB/SQL file (*.sql, *.db, *.sqlite*)"

    if "migration" in rel.lower() and not (
        rel.startswith("docs/") or rel.startswith("tests/")
    ):
        return "Forbidden *migration* path outside docs/** and tests/**"

    if rel in DENY_EXACT_PATHS:
        return f"Forbidden exact path: {rel}"

    if "/" not in rel:
        for pattern in DENY_ROOT_GLOBS:
            if fnmatch.fnmatchcase(rel, pattern):
                return f"Forbidden root server file matching {pattern}"

    for prefix in DENY_PREFIXES:
        if rel.startswith(prefix):
            return f"Forbidden path prefix: {prefix}**"

    return None


def is_allowlisted(path: str) -> bool:
    """Return True iff path matches the strict onboarding surface allowlist."""
    rel = normalize_rel_path(path)
    if rel in ALLOW_EXACT_PATHS:
        return True
    if any(rel.startswith(prefix) for prefix in ALLOW_PREFIXES):
        return True
    for dir_prefix in ("cmd/peers/", "internal/setup/"):
        if rel.startswith(dir_prefix):
            remainder = rel[len(dir_prefix) :]
            if "/" not in remainder and remainder.endswith("_test.go"):
                return True
    return False


def is_content_guarded(path: str) -> bool:
    rel = normalize_rel_path(path)
    if rel in CONTENT_GUARD_EXACT_PATHS:
        return True
    return rel.startswith("apps/mobile/lib/") and rel.endswith(".dart")


def inspect_added_lines(path: str, added_lines: Iterable[tuple[int, str]]) -> list[Violation]:
    """Run content guards on added lines for scoped runtime/UI/script files."""
    rel = normalize_rel_path(path)
    if not is_content_guarded(rel):
        return []

    violations: list[Violation] = []
    for line_no, text in added_lines:
        snippet = text.strip()
        if len(snippet) > 160:
            snippet = snippet[:157] + "..."

        if SQL_MUTATION_RE.search(text):
            violations.append(
                Violation(
                    rule="content_sql",
                    path=rel,
                    line=line_no,
                    detail="Added line matches forbidden SQL/DDL mutation pattern",
                    snippet=snippet,
                )
            )

        if QUERY_TOKEN_RE.search(text):
            violations.append(
                Violation(
                    rule="content_query_token",
                    path=rel,
                    line=line_no,
                    detail="Added line leaks query-string token (?token= / &token=); use #fragment",
                    snippet=snippet,
                )
            )

        if rel == "cmd/peers/main.go" and MAIN_GO_GUARD_RE.search(text):
            violations.append(
                Violation(
                    rule="content_main_go",
                    path=rel,
                    line=line_no,
                    detail="Added line in cmd/peers/main.go touches forbidden DB or runtime endpoint",
                    snippet=snippet,
                )
            )

        if rel in INNER_HTML_GUARD_PATHS and INNER_HTML_RE.search(text):
            violations.append(
                Violation(
                    rule="content_inner_html",
                    path=rel,
                    line=line_no,
                    detail="Added line uses forbidden .innerHTML assignment",
                    snippet=snippet,
                )
            )

    return violations


def run_git(repo: Path, args: Sequence[str]) -> str:
    cmd = ["git", "-c", "core.quotepath=false", "-C", str(repo), *args]
    proc = subprocess.run(
        cmd,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        encoding="utf-8",
        errors="replace",
        check=False,
    )
    if proc.returncode != 0:
        raise RuntimeError(
            f"git command failed ({proc.returncode}): {' '.join(cmd)}\n{proc.stderr.strip()}"
        )
    return proc.stdout


def parse_name_status(output: str) -> list[str]:
    paths: list[str] = []
    seen: set[str] = set()
    for raw in output.splitlines():
        if not raw.strip():
            continue
        parts = raw.split("\t")
        if len(parts) < 2:
            continue
        # For rename/copy lines (R100\told\tnew), inspect both paths.
        for candidate in parts[1:]:
            rel = normalize_rel_path(candidate)
            if rel and rel not in seen:
                seen.add(rel)
                paths.append(rel)
    return paths


def parse_unified_added_lines(diff_text: str) -> dict[str, list[tuple[int, str]]]:
    """Parse `git diff -U0` output into {repo_rel_path: [(line_no, text), ...]}."""
    added_by_file: dict[str, list[tuple[int, str]]] = {}
    current_path: str | None = None
    new_line_no = 0

    for line in diff_text.splitlines():
        if line.startswith("diff --git "):
            current_path = None
            new_line_no = 0
            continue
        if line.startswith("+++ "):
            target = line[4:].rstrip("\t")
            if target == "/dev/null":
                current_path = None
            else:
                if target.startswith("b/"):
                    target = target[2:]
                current_path = normalize_rel_path(target)
            continue
        if line.startswith("--- "):
            continue
        m_hunk = HUNK_HEADER_RE.match(line)
        if m_hunk:
            new_line_no = int(m_hunk.group(1))
            continue
        if current_path is None:
            continue
        if line.startswith("+"):
            added_by_file.setdefault(current_path, []).append((new_line_no, line[1:]))
            new_line_no += 1
        elif line.startswith(" "):
            new_line_no += 1
        # Deleted lines ('-') and '\ No newline at end of file' do not advance new_line_no.

    return added_by_file


def read_untracked_added_lines(repo: Path, rel_path: str) -> list[tuple[int, str]]:
    full_path = repo / rel_path
    if not full_path.is_file():
        return []
    try:
        content = full_path.read_text(encoding="utf-8", errors="replace")
    except OSError:
        return []
    return [(idx, text) for idx, text in enumerate(content.splitlines(), start=1)]


def evaluate_gate(
    repo: Path,
    base: str,
    head: str | None,
    *,
    staged: bool = False,
    working_tree: bool = False,
) -> dict[str, object]:
    use_worktree = working_tree or (head is not None and head.upper() == "WORKTREE")
    if staged and use_worktree:
        raise ValueError("--staged cannot be combined with --working-tree / --head WORKTREE")

    if staged:
        mode = "staged"
        effective_head = "STAGED"
        name_status_out = run_git(repo, ["diff", "--cached", "--no-renames", "--name-status", base])
        diff_out = run_git(repo, ["diff", "--cached", "--no-renames", "-U0", base])
        changed_files = parse_name_status(name_status_out)
        added_by_file = parse_unified_added_lines(diff_out)
    elif use_worktree:
        mode = "worktree"
        effective_head = "WORKTREE"
        name_status_out = run_git(repo, ["diff", "--no-renames", "--name-status", base])
        diff_out = run_git(repo, ["diff", "--no-renames", "-U0", base])
        changed_files = parse_name_status(name_status_out)
        added_by_file = parse_unified_added_lines(diff_out)

        untracked_out = run_git(repo, ["ls-files", "--others", "--exclude-standard"])
        seen = set(changed_files)
        for raw in untracked_out.splitlines():
            rel = normalize_rel_path(raw)
            if not rel:
                continue
            if rel not in seen:
                seen.add(rel)
                changed_files.append(rel)
            if is_content_guarded(rel):
                added_by_file[rel] = read_untracked_added_lines(repo, rel)
    else:
        mode = "range"
        effective_head = head or "HEAD"
        rev_range = f"{base}..{effective_head}"
        name_status_out = run_git(repo, ["diff", "--no-renames", "--name-status", rev_range])
        diff_out = run_git(repo, ["diff", "--no-renames", "-U0", rev_range])
        changed_files = parse_name_status(name_status_out)
        added_by_file = parse_unified_added_lines(diff_out)

    violations: list[Violation] = []
    for rel in changed_files:
        # Precedence: Deny-List FIRST, then fail-closed Allowlist.
        deny_reason = match_deny_list(rel)
        if deny_reason is not None:
            violations.append(
                Violation(
                    rule="deny_list",
                    path=rel,
                    detail=deny_reason,
                )
            )
            continue

        if not is_allowlisted(rel):
            violations.append(
                Violation(
                    rule="allowlist",
                    path=rel,
                    detail="Path is not in the onboarding surface allowlist (fail-closed)",
                )
            )
            continue

        if rel in added_by_file:
            violations.extend(inspect_added_lines(rel, added_by_file[rel]))

    return {
        "ok": len(violations) == 0,
        "repo": str(repo.resolve()),
        "mode": mode,
        "base": base,
        "head": effective_head,
        "files_checked": changed_files,
        "violations": [asdict(v) for v in violations],
    }


def format_human_report(result: dict[str, object]) -> str:
    files_checked = result["files_checked"]
    violations = result["violations"]
    assert isinstance(files_checked, list)
    assert isinstance(violations, list)

    header_ctx = f"mode={result['mode']} base={result['base']} head={result['head']}"
    if result["ok"]:
        return (
            f"[PASS] Onboarding isolation gate passed "
            f"({len(files_checked)} file(s) checked, 0 violations; {header_ctx})"
        )

    lines = [
        f"[FAIL] Onboarding isolation gate BLOCKED "
        f"({len(violations)} violation(s) across {len(files_checked)} file(s); {header_ctx}):"
    ]
    for v in violations:
        loc = f"{v['path']}:{v['line']}" if v.get("line") is not None else str(v["path"])
        lines.append(f"  - [{v['rule']}] {loc} — {v['detail']}")
        if v.get("snippet"):
            lines.append(f"      > {v['snippet']}")
    return "\n".join(lines)


def build_arg_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        description=(
            "Hard-blocking Zero-DB / Zero-Core-Runtime Isolation Gate "
            "for peers-bridge onboarding changes."
        )
    )
    parser.add_argument(
        "--repo",
        default=".",
        help="Path to the git repository (default: current directory).",
    )
    parser.add_argument(
        "--base",
        required=True,
        help="Base git ref to diff against (e.g. e351d43 or HEAD~1).",
    )
    parser.add_argument(
        "--head",
        default=None,
        help="Head git ref (default: HEAD), or WORKTREE to inspect working tree + untracked files.",
    )
    parser.add_argument(
        "--staged",
        action="store_true",
        help="Inspect staged index changes against --base.",
    )
    parser.add_argument(
        "--working-tree",
        action="store_true",
        help="Inspect tracked working-tree changes against --base plus untracked files (same as --head WORKTREE).",
    )
    parser.add_argument(
        "--json",
        action="store_true",
        dest="as_json",
        help="Emit machine-readable JSON output.",
    )
    return parser


def main(argv: Sequence[str] | None = None) -> int:
    parser = build_arg_parser()
    args = parser.parse_args(argv)

    repo = Path(args.repo)
    if not repo.exists():
        print(f"[ERROR] Repository path does not exist: {repo}", file=sys.stderr)
        return EXIT_ERROR

    try:
        result = evaluate_gate(
            repo=repo,
            base=args.base,
            head=args.head,
            staged=args.staged,
            working_tree=args.working_tree,
        )
    except Exception as exc:
        if args.as_json:
            print(json.dumps({"ok": False, "error": str(exc)}, indent=2))
        else:
            print(f"[ERROR] {exc}", file=sys.stderr)
        return EXIT_ERROR

    if args.as_json:
        print(json.dumps(result, indent=2, ensure_ascii=False))
    else:
        print(format_human_report(result))

    return EXIT_OK if result["ok"] else EXIT_BLOCKED


if __name__ == "__main__":
    raise SystemExit(main())
