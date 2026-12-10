#!/usr/bin/env python3
"""Onboarding Round 10 Capstone Audit & Hygiene Suite (#195-#200).

Enforces:
  - Strict R1-R9 sentinel preconditions
  - #195: docs/quickstart-60s.md timed 0-60s walkthrough & index wiring
  - #196: Cross-manual internal link & asset path integrity + sitemap.xml validity
  - #197: Anchored version drift guard against root VERSION
  - #198: Bilingual KO/EN parity across READMEs, docs/index.html, and dashboard.html
  - #199: Secret-leak hygiene guard (explicit pattern + placeholder allowlist)
  - #200: Cumulative zero-DB / zero-runtime isolation gate verification
"""

from __future__ import annotations

import json
import re
import shutil
import subprocess
import sys
import unittest
import xml.etree.ElementTree as ET
from html.parser import HTMLParser
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[1]
VERSION_FILE = REPO_ROOT / "VERSION"
QUICKSTART_DOC = REPO_ROOT / "docs" / "quickstart-60s.md"
DOCS_INDEX_HTML = REPO_ROOT / "docs" / "index.html"
SITEMAP_XML = REPO_ROOT / "docs" / "sitemap.xml"
DASHBOARD_HTML = REPO_ROOT / "dashboard.html"
GATE_SCRIPT = REPO_ROOT / "scripts" / "verify_onboarding_isolation_gate.py"

R1_TO_R9_SENTINELS = (
    "scripts/verify_onboarding_isolation_gate.py",
    "docs/local-hub.md",
    "tests/test_install_scripts_ux.py",
    "tests/test_docs_landing_onboarding.py",
    "cmd/peers/help_onboarding_test.go",
    "tests/test_web_onboarding_r6.py",
    "tests/test_web_onboarding_r7.py",
    "apps/mobile/test/onboarding_r8_test.dart",
    "apps/mobile/test/onboarding_r9_test.dart",
)

SKIP_LINK_SCHEMES = (
    "http://",
    "https://",
    "mailto:",
    "tel:",
    "data:",
    "javascript:",
)

FENCED_CODE_RE = re.compile(r"```.*?```", re.DOTALL)
INLINE_CODE_RE = re.compile(r"`[^`\n]+`")
MD_LINK_RE = re.compile(r"!?\[[^\]]*\]\(([^)\s]+)(?:\s+\"[^\"]*\")?\)")

ANCHORED_VERSION_PATTERNS = (
    ("json_version", re.compile(r'"version"\s*:\s*"(\d+\.\d+\.\d+)"')),
    ("jsonld_softwareVersion", re.compile(r'"softwareVersion"\s*:\s*"(\d+\.\d+\.\d+)"')),
    ("cli_peers_version", re.compile(r"\bpeers\s+v?(\d+\.\d+\.\d+)\b")),
    ("peers_bridge_version", re.compile(r"\bpeers-bridge\s+v(\d+\.\d+\.\d+)\b")),
)
WILDCARD_SERIES_RE = re.compile(r"\bpeers\s+v?(\d+\.\d+)\.x\b")

# #199 Secret-leak patterns & explicit placeholder allowlist
LIVE_URL_QUERY_TOKEN_RE = re.compile(r"""https?://[^\s"'`<>]*[?&]token=""", re.IGNORECASE)
CURL_QUERY_TOKEN_RE = re.compile(r"""\bcurl\b[^\n]*[?&]token=""", re.IGNORECASE)
HARDCODED_SECRET_RE = re.compile(
    r"""(?:PEERS_BRIDGE_TOKEN=|Authorization:\s*Bearer\s+)([^\s"'`]+)"""
)
SHA256_LINE_RE = re.compile(r"(?i)\b(?:sha-?256|checksum|digest)\b")
SECRET_PLACEHOLDER_ALLOWLIST = (
    re.compile(r"^<[^>]+>$"),
    re.compile(r"^\$\(.*\)$"),
    re.compile(r"^\$\{\{.*\}\}$"),
    re.compile(r"^\$\{.*\}$"),
    re.compile(r"^\$[A-Z0-9_]+$"),
    re.compile(r"(?i)(your|example|placeholder|redacted|changeme|replace|dummy|test|token|secret)"),
)


class _HtmlLinkAndI18nCollector(HTMLParser):
    """Lightweight stdlib HTML parser for local href/src and data-i18n attributes."""

    def __init__(self) -> None:
        super().__init__(convert_charrefs=True)
        self.refs: list[tuple[str, str, str]] = []
        self.data_i18n_keys: set[str] = set()
        self.data_i18n_any_keys: set[str] = set()

    def handle_starttag(self, tag: str, attrs: list[tuple[str, str | None]]) -> None:
        tag_l = tag.lower()
        for key, value in attrs:
            if not value:
                continue
            key_l = key.lower()
            if key_l in ("href", "src"):
                self.refs.append((tag_l, key_l, value.strip()))
            elif key_l == "data-i18n":
                self.data_i18n_keys.add(value.strip())
                self.data_i18n_any_keys.add(value.strip())
            elif key_l.startswith("data-i18n-"):
                self.data_i18n_any_keys.add(value.strip())


def strip_markdown_code(text: str) -> str:
    """Remove fenced code blocks and inline code spans before link extraction."""
    without_fences = FENCED_CODE_RE.sub("", text)
    return INLINE_CODE_RE.sub("", without_fences)


def extract_markdown_relative_targets(text: str) -> list[str]:
    """Return all relative Markdown link/image targets outside code spans/blocks."""
    cleaned = strip_markdown_code(text)
    targets: list[str] = []
    for match in MD_LINK_RE.finditer(cleaned):
        raw_target = match.group(1).strip()
        if not raw_target or raw_target.startswith("#"):
            continue
        if raw_target.lower().startswith(SKIP_LINK_SCHEMES):
            continue
        targets.append(raw_target)
    return targets


def extract_readme_doc_table_links(md_path: Path, heading_pattern: str) -> set[str]:
    """Extract docs/*.md targets from the top-level Documentation index table."""
    text = md_path.read_text(encoding="utf-8")
    match = re.search(heading_pattern, text, re.MULTILINE)
    if not match:
        raise AssertionError(f"Could not find documentation heading {heading_pattern!r} in {md_path.name}")
    section = text[match.end() :]
    next_h2 = re.search(r"^##\s+", section, re.MULTILINE)
    if next_h2:
        section = section[: next_h2.start()]

    links: set[str] = set()
    for line in section.splitlines():
        if not line.strip().startswith("|"):
            continue
        for link_match in MD_LINK_RE.finditer(line):
            target = link_match.group(1).strip()
            target = target.split("#", 1)[0].split("?", 1)[0]
            if target.startswith("./"):
                target = target[2:]
            if target.startswith("docs/") and target.endswith(".md"):
                links.add(target)
    return links


def is_allowlisted_secret_value(value: str, line: str) -> bool:
    if SHA256_LINE_RE.search(line):
        return True
    return any(pattern.search(value) for pattern in SECRET_PLACEHOLDER_ALLOWLIST)


def scan_secret_hygiene_text(text: str) -> list[str]:
    """Return list of human-readable secret hygiene findings for a document."""
    findings: list[str] = []
    for lineno, line in enumerate(text.splitlines(), start=1):
        if LIVE_URL_QUERY_TOKEN_RE.search(line):
            findings.append(f"L{lineno}: live URL query-string token (?token= / &token=): {line.strip()[:120]}")
        elif CURL_QUERY_TOKEN_RE.search(line):
            findings.append(f"L{lineno}: curl command query-string token (?token= / &token=): {line.strip()[:120]}")

        for match in HARDCODED_SECRET_RE.finditer(line):
            value = match.group(1).rstrip(".,;)]}")
            if len(value) >= 24 and not is_allowlisted_secret_value(value, line):
                findings.append(
                    f"L{lineno}: potential hardcoded secret (len={len(value)}): {line.strip()[:120]}"
                )
    return findings


def _run_node_json(js_code: str) -> object:
    node_bin = shutil.which("node")
    if not node_bin:
        raise AssertionError("node is required to evaluate I18N dictionaries")
    proc = subprocess.run(
        [node_bin, "-e", js_code],
        capture_output=True,
        text=True,
        encoding="utf-8",
        check=False,
    )
    if proc.returncode != 0:
        raise AssertionError(f"node failed ({proc.returncode}): {proc.stderr.strip()}")
    return json.loads(proc.stdout)


def extract_docs_index_i18n(html_text: str) -> dict[str, dict[str, str]]:
    match = re.search(r"const\s+I18N\s*=\s*(\{.*?\n\s*\});", html_text, re.DOTALL)
    if not match:
        raise AssertionError("Could not locate `const I18N = { ... };` in docs/index.html")
    data = _run_node_json(f"const I18N = {match.group(1)}; process.stdout.write(JSON.stringify(I18N));")
    assert isinstance(data, dict)
    return data  # type: ignore[return-value]


def extract_dashboard_i18n(html_text: str) -> dict[str, object]:
    match = re.search(r"const\s+I18N\s*=\s*Object\.freeze\((\{.*?\n\})\);", html_text, re.DOTALL)
    if not match:
        match = re.search(r"const\s+I18N\s*=\s*(\{.*?\n\});", html_text, re.DOTALL)
    if not match:
        raise AssertionError("Could not locate `const I18N = ...` in dashboard.html")
    data = _run_node_json(f"const I18N = {match.group(1)}; process.stdout.write(JSON.stringify(I18N));")
    assert isinstance(data, dict)
    return data


def locate_base_sha_file(repo_root: Path) -> Path | None:
    """Locate .herdr/context/onboarding-10r-base-sha.txt in repo or git common-dir parent."""
    direct = repo_root / ".herdr" / "context" / "onboarding-10r-base-sha.txt"
    if direct.is_file():
        return direct

    proc = subprocess.run(
        ["git", "-C", str(repo_root), "rev-parse", "--git-common-dir"],
        capture_output=True,
        text=True,
        encoding="utf-8",
        check=False,
    )
    if proc.returncode == 0:
        common_dir_raw = proc.stdout.strip()
        if common_dir_raw:
            common_dir = Path(common_dir_raw)
            if not common_dir.is_absolute():
                common_dir = (repo_root / common_dir).resolve()
            main_repo_candidate = common_dir.parent / ".herdr" / "context" / "onboarding-10r-base-sha.txt"
            if main_repo_candidate.is_file():
                return main_repo_candidate
    return None


class OnboardingR10CapstoneAuditTests(unittest.TestCase):
    # ── Precondition: R1-R9 sentinel files must all be present ───────────────
    def test_precondition_r1_to_r9_sentinels_exist(self) -> None:
        missing = [rel for rel in R1_TO_R9_SENTINELS if not (REPO_ROOT / rel).is_file()]
        self.assertEqual(missing, [], f"Missing R1-R9 sentinel file(s): {missing}")

    # ── #195: Unified 60-Second Quickstart Walkthrough & index wiring ────────
    def test_195_quickstart_60s_structure_and_wiring(self) -> None:
        self.assertTrue(QUICKSTART_DOC.is_file(), "Missing docs/quickstart-60s.md")
        text = QUICKSTART_DOC.read_text(encoding="utf-8")
        version = VERSION_FILE.read_text(encoding="utf-8").strip()

        for marker in (
            "0:00–0:15",
            "0:15–0:30",
            "0:30–0:45",
            "0:45–0:60",
            "install.sh",
            "--dry-run",
            "~/.config/peers-bridge/hub.env",
            "chmod 600",
            "--env-file",
            "peers doctor",
            "#fragment",
            "If Something Fails",
            "./troubleshooting.md",
            "./security-hardening.md",
            "./local-hub.md",
            "./install.md",
            version,
        ):
            self.assertIn(marker, text, f"docs/quickstart-60s.md missing required element: {marker!r}")

        # Verify clean cross-links from all index surfaces
        self.assertIn("quickstart-60s.md", (REPO_ROOT / "docs" / "README.md").read_text(encoding="utf-8"))
        self.assertIn("docs/quickstart-60s.md", (REPO_ROOT / "README.md").read_text(encoding="utf-8"))
        self.assertIn("docs/quickstart-60s.md", (REPO_ROOT / "README.ko.md").read_text(encoding="utf-8"))
        self.assertIn("docs/quickstart-60s.md", (REPO_ROOT / "llms.txt").read_text(encoding="utf-8"))

    # ── #196: Cross-Manual Internal Link & Asset Path Integrity Check ────────
    def test_196_cross_manual_internal_links_and_sitemap(self) -> None:
        markdown_sources = [
            REPO_ROOT / "README.md",
            REPO_ROOT / "README.ko.md",
            REPO_ROOT / "CONTRIBUTING.md",
            REPO_ROOT / "llms.txt",
            REPO_ROOT / "skills" / "peers" / "SKILL.md",
            *sorted((REPO_ROOT / "docs").glob("*.md")),
        ]

        broken_md: list[str] = []
        for md_path in markdown_sources:
            self.assertTrue(md_path.is_file(), f"Expected source doc missing: {md_path}")
            content = md_path.read_text(encoding="utf-8")
            for target in extract_markdown_relative_targets(content):
                clean_rel = target.split("#", 1)[0].split("?", 1)[0]
                if not clean_rel:
                    continue
                resolved = (md_path.parent / clean_rel).resolve()
                if not resolved.exists():
                    broken_md.append(f"{md_path.relative_to(REPO_ROOT)} -> {target}")

        self.assertEqual(broken_md, [], f"Broken internal Markdown links: {broken_md}")

        # Scan local href/src attributes in docs/index.html
        collector = _HtmlLinkAndI18nCollector()
        collector.feed(DOCS_INDEX_HTML.read_text(encoding="utf-8"))
        broken_html: list[str] = []
        for tag, attr, val in collector.refs:
            if val.startswith("#") or val.lower().startswith(SKIP_LINK_SCHEMES):
                continue
            clean_rel = val.split("#", 1)[0].split("?", 1)[0]
            if not clean_rel:
                continue
            resolved = (DOCS_INDEX_HTML.parent / clean_rel).resolve()
            if not resolved.exists():
                broken_html.append(f"docs/index.html <{tag} {attr}={val!r}>")

        self.assertEqual(broken_html, [], f"Broken local HTML asset/href paths: {broken_html}")

        # Validate docs/sitemap.xml as well-formed XML containing canonical quickstart-60s URL
        tree = ET.parse(SITEMAP_XML)
        root = tree.getroot()
        ns = {"sm": "http://www.sitemaps.org/schemas/sitemap/0.9"}
        locs = [el.text.strip() for el in root.findall("sm:url/sm:loc", ns) if el.text]
        self.assertIn(
            "https://peers-bridge.insightflo.si/quickstart-60s.html",
            locs,
            "docs/sitemap.xml must include canonical quickstart-60s URL",
        )

    # ── #197: Anchored Version Drift Guard ───────────────────────────────────
    def test_197_anchored_version_drift_guard(self) -> None:
        version = VERSION_FILE.read_text(encoding="utf-8").strip()
        self.assertRegex(version, r"^\d+\.\d+\.\d+$", f"Unexpected VERSION format: {version!r}")
        major_minor = ".".join(version.split(".")[:2])

        exact_version_targets = (
            "README.md",
            "README.ko.md",
            "docs/index.html",
            "docs/quickstart-60s.md",
        )
        all_targets = (*exact_version_targets, "docs/install.md")

        drifted: list[str] = []
        for rel in all_targets:
            text = (REPO_ROOT / rel).read_text(encoding="utf-8")
            matched_current = False
            for label, pattern in ANCHORED_VERSION_PATTERNS:
                for match in pattern.finditer(text):
                    found = match.group(1)
                    if found == version:
                        matched_current = True
                    else:
                        drifted.append(f"{rel} [{label}]: found {found!r}, expected {version!r}")

            if rel == "docs/install.md":
                for w_match in WILDCARD_SERIES_RE.finditer(text):
                    series = w_match.group(1)
                    if series == major_minor:
                        matched_current = True
                    else:
                        drifted.append(
                            f"{rel} [wildcard_series]: found {series}.x, expected {major_minor}.x"
                        )

            self.assertTrue(
                matched_current,
                f"{rel} must contain at least one current anchored version reference ({version})",
            )

        self.assertEqual(drifted, [], f"Anchored version drift detected: {drifted}")

        # Self-test: ignore third-party/history prose while catching drifted release versions
        prose_sample = (
            "Hermes Agent v1.0.0 · v0.1.0 PolyForm · v0.2.0 AGPL · Python 3.10+ · Bun 1.x"
        )
        for _, pattern in ANCHORED_VERSION_PATTERNS:
            self.assertIsNone(pattern.search(prose_sample))
        drifted_sample = '{"version":"0.7.9"} "softwareVersion":"0.8.3" peers 0.8.1 peers-bridge v0.8.2'
        for _, pattern in ANCHORED_VERSION_PATTERNS:
            m = pattern.search(drifted_sample)
            self.assertIsNotNone(m)
            self.assertNotEqual(m.group(1), version)

    # ── #198: Bilingual KO/EN Parity Check ───────────────────────────────────
    def test_198_bilingual_ko_en_parity(self) -> None:
        # 1. README.md vs README.ko.md Documentation index table parity
        en_links = extract_readme_doc_table_links(REPO_ROOT / "README.md", r"^## Documentation\s*$")
        ko_links = extract_readme_doc_table_links(REPO_ROOT / "README.ko.md", r"^## 문서 가이드\s*$")
        self.assertIn("docs/quickstart-60s.md", en_links)
        self.assertEqual(
            en_links,
            ko_links,
            f"README.md vs README.ko.md Documentation table drift: en-ko={en_links - ko_links}, ko-en={ko_links - en_links}",
        )

        # 2. docs/index.html EN/KO I18N key parity + data-i18n coverage
        docs_html = DOCS_INDEX_HTML.read_text(encoding="utf-8")
        docs_i18n = extract_docs_index_i18n(docs_html)
        self.assertIn("en", docs_i18n)
        self.assertIn("ko", docs_i18n)
        en_keys = set(docs_i18n["en"].keys())
        ko_keys = set(docs_i18n["ko"].keys())
        self.assertGreater(len(en_keys), 0)
        self.assertEqual(en_keys, ko_keys, "docs/index.html I18N en/ko key sets must match")

        collector = _HtmlLinkAndI18nCollector()
        collector.feed(docs_html)
        missing_en = sorted(k for k in collector.data_i18n_keys if k not in en_keys)
        missing_ko = sorted(k for k in collector.data_i18n_keys if k not in ko_keys)
        self.assertEqual(missing_en, [], f"docs/index.html data-i18n keys missing in EN: {missing_en}")
        self.assertEqual(missing_ko, [], f"docs/index.html data-i18n keys missing in KO: {missing_ko}")

        # 3. dashboard.html onboarding.* I18N KO/EN parity
        dash_html = DASHBOARD_HTML.read_text(encoding="utf-8")
        dash_i18n = extract_dashboard_i18n(dash_html)
        if "ko" in dash_i18n and "en" in dash_i18n and isinstance(dash_i18n["ko"], dict) and isinstance(dash_i18n["en"], dict):
            dash_ko_onb = {k for k in dash_i18n["ko"] if k.startswith("onboarding.")}
            dash_en_onb = {k for k in dash_i18n["en"] if k.startswith("onboarding.")}
        else:
            dash_ko_onb = {
                k
                for k, v in dash_i18n.items()
                if k.startswith("onboarding.") and isinstance(v, dict) and bool(str(v.get("ko", "")).strip())
            }
            dash_en_onb = {
                k
                for k, v in dash_i18n.items()
                if k.startswith("onboarding.") and isinstance(v, dict) and bool(str(v.get("en", "")).strip())
            }

        self.assertGreater(len(dash_ko_onb), 0, "Expected onboarding.* I18N entries in dashboard.html")
        self.assertEqual(
            dash_ko_onb,
            dash_en_onb,
            f"dashboard.html onboarding.* KO/EN mismatch: ko-en={dash_ko_onb - dash_en_onb}, en-ko={dash_en_onb - dash_ko_onb}",
        )

    # ── #199: Secret-Leak Hygiene Guard ──────────────────────────────────────
    def test_199_secret_leak_hygiene_guard(self) -> None:
        scan_paths = [
            REPO_ROOT / "README.md",
            REPO_ROOT / "README.ko.md",
            *sorted((REPO_ROOT / "docs").glob("*.md")),
            REPO_ROOT / "skills" / "peers" / "SKILL.md",
            DOCS_INDEX_HTML,
            DASHBOARD_HTML,
        ]

        all_findings: list[str] = []
        for path in scan_paths:
            rel = path.relative_to(REPO_ROOT)
            for finding in scan_secret_hygiene_text(path.read_text(encoding="utf-8")):
                all_findings.append(f"{rel}:{finding}")
        self.assertEqual(all_findings, [], f"Secret-leak hygiene violations:\n" + "\n".join(all_findings))

        # Self-test: allow warning prose, flag live URL / curl query tokens and real 32-char secrets
        self.assertEqual(
            scan_secret_hygiene_text('Never pass ?token= or &token= in URLs; use Authorization: Bearer <YOUR_HUB_TOKEN>.'),
            [],
        )
        self.assertTrue(
            scan_secret_hygiene_text("https://hub.example.com/dashboard?token=abc123")
        )
        self.assertTrue(
            scan_secret_hygiene_text("curl -s https://hub.example.com/health?token=abc123")
        )
        self.assertTrue(
            scan_secret_hygiene_text("PEERS_BRIDGE_TOKEN=0123456789abcdef0123456789abcdef")
        )
        self.assertEqual(
            scan_secret_hygiene_text("PEERS_BRIDGE_TOKEN=${PEERS_TOKEN_FROM_VAULT_SECRET}"),
            [],
        )

        # dashboard.html placeholder contract
        dash_text = DASHBOARD_HTML.read_text(encoding="utf-8")
        self.assertIn("<YOUR_HUB_TOKEN>", dash_text)
        self.assertNotIn("<HUB_TOKEN>", dash_text)

        # Safe credential patterns in docs/index.html and docs/quickstart-60s.md
        for path in (DOCS_INDEX_HTML, QUICKSTART_DOC):
            content = path.read_text(encoding="utf-8")
            self.assertIn("--env-file", content, f"{path.relative_to(REPO_ROOT)} missing --env-file")
            self.assertIn("chmod 600", content, f"{path.relative_to(REPO_ROOT)} missing chmod 600")

    # ── #200: Cumulative Isolation Gate Verification ─────────────────────────
    def test_200_cumulative_isolation_gate(self) -> None:
        base_sha_file = locate_base_sha_file(REPO_ROOT)
        if base_sha_file is None:
            self.skipTest("onboarding-10r-base-sha.txt absent outside local 10-round harness")

        base_sha = base_sha_file.read_text(encoding="utf-8").strip()
        self.assertRegex(base_sha, r"^[0-9a-fA-F]{7,40}$", f"Invalid base SHA in {base_sha_file}: {base_sha!r}")

        proc = subprocess.run(
            [
                sys.executable,
                str(GATE_SCRIPT),
                "--repo",
                str(REPO_ROOT),
                "--base",
                base_sha,
                "--head",
                "HEAD",
                "--json",
            ],
            capture_output=True,
            text=True,
            encoding="utf-8",
            check=False,
        )
        self.assertEqual(
            proc.returncode,
            0,
            f"Cumulative isolation gate failed (rc={proc.returncode}):\n{proc.stdout}\n{proc.stderr}",
        )
        payload = json.loads(proc.stdout)
        self.assertTrue(payload.get("ok"), f"Isolation gate reported ok=False: {payload}")
        self.assertEqual(payload.get("violations"), [], f"Unexpected isolation violations: {payload.get('violations')}")


if __name__ == "__main__":
    unittest.main()
