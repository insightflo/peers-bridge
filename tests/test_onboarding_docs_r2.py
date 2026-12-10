"""Static verification tests for Onboarding Round 2 (#115-#124) playbooks and SKILL.md."""

from __future__ import annotations

import re
import unittest
from pathlib import Path


REPO_ROOT = Path(__file__).resolve().parents[1]

NEW_PLAYBOOKS = (
    "docs/local-hub.md",
    "docs/coolify.md",
    "docs/ollama-openwebui.md",
    "docs/storage-and-backup.md",
    "docs/security-hardening.md",
    "docs/troubleshooting.md",
    "docs/install.md",
)

ALL_R2_DOCS = (
    *NEW_PLAYBOOKS,
    "skills/peers/SKILL.md",
    "docs/muse-setup-prompt.md",
)

# Detect accidental raw hex bearer secrets (e.g. 64-char hex) or real API keys
RAW_SECRET_PATTERNS = (
    re.compile(r"Bearer\s+[0-9a-fA-F]{32,}\b"),
    re.compile(r"CLAUDE_PEERS_HUB_TOKEN=[0-9a-fA-F]{32,}\b"),
    re.compile(r"CLAUDE_PEERS_BROKER_AUTH=(?:Bearer\s+)?[0-9a-fA-F]{32,}\b"),
    re.compile(r"\bsk-[A-Za-z0-9]{20,}\b"),
    re.compile(r"\bdg_[A-Za-z0-9]{20,}\b"),
    re.compile(r"\bgsk_[A-Za-z0-9]{20,}\b"),
)


def read_doc(rel_path: str) -> str:
    path = REPO_ROOT / rel_path
    assert path.is_file(), f"Missing expected doc: {rel_path}"
    return path.read_text(encoding="utf-8")


class OnboardingDocsR2Tests(unittest.TestCase):
    def test_all_seven_new_playbooks_exist_with_ergonomic_structure(self) -> None:
        for rel in NEW_PLAYBOOKS:
            with self.subTest(doc=rel):
                text = read_doc(rel)
                self.assertGreater(len(text.strip()), 800, f"{rel} looks unexpectedly short")
                self.assertRegex(text, r"(?m)^## .*Prerequisites", f"{rel} missing Prerequisites heading")
                self.assertRegex(
                    text,
                    r"(?m)^## .*(Copy-Ready|Quick|Commands|Fixes)",
                    f"{rel} missing copy-ready commands/fixes heading",
                )
                self.assertRegex(
                    text,
                    r"(?m)^## .*(Expected Output|Health Check)",
                    f"{rel} missing Expected Output / Health Check heading",
                )
                self.assertRegex(
                    text,
                    r"(?m)^## .*(Next Steps|Troubleshooting)",
                    f"{rel} missing Next Steps / Troubleshooting heading",
                )

    def test_zero_raw_secrets_and_zero_query_token_urls(self) -> None:
        for rel in ALL_R2_DOCS:
            with self.subTest(doc=rel):
                text = read_doc(rel)
                self.assertNotIn("?token=", text, f"{rel} must never contain '?token=' query URLs")
                self.assertNotIn("&token=", text, f"{rel} must never contain '&token=' query URLs")
                self.assertNotIn("c3ibh36n", text, f"{rel} must not contain private peer IDs")
                for pattern in RAW_SECRET_PATTERNS:
                    match = pattern.search(text)
                    self.assertIsNone(match, f"{rel} contains potential raw secret: {match}")

    def test_115_local_hub_playbook(self) -> None:
        text = read_doc("docs/local-hub.md")
        for needle in (
            "tailscale serve --bg 7899",
            "MagicDNS",
            "tailscale cert",
            "Web Push",
            "PWA",
            "100.64.0.0/10",
            "curl -fsS https://",
            "/health",
            "chmod 600",
            "--env-file",
            "<HUB_TOKEN>",
            "Firewall",
        ):
            self.assertIn(needle, text, f"docs/local-hub.md missing {needle!r}")

    def test_116_coolify_playbook(self) -> None:
        text = read_doc("docs/coolify.md")
        for needle in (
            "Coolify",
            "Dokploy",
            "docker-compose.yml",
            "CLAUDE_PEERS_DB",
            "/data/peers.db",
            "CLAUDE_PEERS_HUB_TOKEN",
            "openssl rand -hex 32",
            "X-Accel-Buffering",
            "proxy_buffering off",
            "/health",
            "Zero-Data-Loss",
            "chmod 600",
            "--env-file",
        ):
            self.assertIn(needle, text, f"docs/coolify.md missing {needle!r}")

    def test_117_ollama_openwebui_playbook(self) -> None:
        text = read_doc("docs/ollama-openwebui.md")
        for needle in (
            "Ollama",
            "11434/v1",
            "OpenAI-compatible",
            "dummy key",
            "OpenWebUI",
            "Webhook Bot",
            "MCP_ALLOWED_HOSTS",
            "PEERS_MCP_ALLOWED_HOSTS",
            "chmod 600",
            "--env-file",
            "<HUB_TOKEN>",
        ):
            self.assertIn(needle, text, f"docs/ollama-openwebui.md missing {needle!r}")

    def test_118_storage_and_backup_playbook(self) -> None:
        text = read_doc("docs/storage-and-backup.md")
        for needle in (
            "SQLite",
            "Postgres",
            "Supabase",
            "VACUUM INTO",
            ".backup",
            "/data/peers.db",
            "/data/attachments",
            "PRAGMA integrity_check;",
            "Restore",
            "chmod 600",
        ):
            self.assertIn(needle, text, f"docs/storage-and-backup.md missing {needle!r}")

    def test_119_security_hardening_playbook(self) -> None:
        text = read_doc("docs/security-hardening.md")
        for needle in (
            "Token Rotation Checklist",
            "chmod 600 ~/.peers-bridge/hub.env",
            "--env-file",
            "<HUB_TOKEN>",
            "MCP_ALLOWED_HOSTS",
            "dns_rebinding_blocked",
            "PEERS_TELEPHONY_WEBHOOK_SECRET",
            "CF-Access-Client-Id",
            "CF-Access-Client-Secret",
            "outbound-only",
            "zero open inbound ports",
        ):
            self.assertIn(needle, text, f"docs/security-hardening.md missing {needle!r}")

    def test_120_troubleshooting_playbook(self) -> None:
        text = read_doc("docs/troubleshooting.md")
        for needle in (
            "Symptom",
            "Root Cause",
            "Exact Fix Command",
            "7899",
            "401",
            "403",
            "Cloudflare Access",
            "heartbeat",
            "SSE",
            "X-Accel-Buffering",
            "Web Push",
            "HTTPS",
            "Gatekeeper",
            "PowerShell",
            "PATH",
            "peers doctor --json",
            "--env-file",
        ):
            self.assertIn(needle, text, f"docs/troubleshooting.md missing {needle!r}")

    def test_121_install_reference_playbook(self) -> None:
        text = read_doc("docs/install.md")
        for needle in (
            "scripts/install.sh",
            "scripts/install.ps1",
            "scripts/install-openbot-host-linux.sh",
            "PEERS_INSTALL_DIR",
            "PEERS_RELEASE_BASE_URL",
            "PEERS_ENV_FILE",
            "PEERS_BRIDGE_ENV_FILE",
            "--help",
            "--dry-run",
            "--install-dir",
            "--uninstall",
            "--strict",
            "SHA-256",
            "/api/bundle/manifest",
            "peers-checksums.txt",
            "chmod 600",
        ):
            self.assertIn(needle, text, f"docs/install.md missing {needle!r}")

    def test_122_123_124_skill_md_upgrades_and_muse_reconciliation(self) -> None:
        skill = read_doc("skills/peers/SKILL.md")
        muse = read_doc("docs/muse-setup-prompt.md")

        # #122: Hermes / Herdr / GrokBot + systemd --user & macOS launchd
        for needle in (
            "peers connect --hermes",
            "connect --hermes",
            "connect --herdr",
            "connect --grokbot",
            "systemd --user",
            "launchd",
            "loginctl enable-linger",
        ):
            self.assertIn(needle, skill, f"SKILL.md missing #122 token: {needle!r}")

        # #123: Operational CLI flag reference table
        for needle in (
            "peers doctor --json",
            "peers connect --cdp off",
            "peers activity",
            "peers interrupt",
            "peers listen",
            "peers task update",
            "peers setup-mcp",
        ):
            self.assertIn(needle, skill, f"SKILL.md missing #123 CLI flag reference: {needle!r}")

        # #124: Muse conflict resolution, cross-links, outbound-broadcast, OS PATH, self-update SHA-256
        for needle in (
            "docs/muse-setup-prompt.md",
            "custom.peers-bridge",
            "peers_api.py",
            "peers_sse_watch.py",
            "outbound-broadcast",
            "발신 중심",
            "Windows PowerShell",
            "restart PowerShell",
            "absolute binary path",
            "peers self-update",
            "/api/bundle/manifest",
            "SHA-256",
        ):
            self.assertIn(needle, skill, f"SKILL.md missing #124 guidance: {needle!r}")

        # Must NOT contain the old contradictory instruction telling Muse to install peers binary for auth
        self.assertNotIn(
            "Dedicated Linux instances — including **Muse's provided Linux instance** — should install the single `peers` binary",
            skill,
            "SKILL.md still contains legacy contradictory Muse binary instruction",
        )

        # Bidirectional cross-link and canonical Muse invariants preserved
        self.assertIn("skills/peers/SKILL.md", muse, "docs/muse-setup-prompt.md must cross-link SKILL.md")
        for needle in (
            "<CEO_PEER_ID>",
            "peers_sse_watch.py",
            "seen.json",
            "watch.log",
            "20초 safety poll",
            "30초 heartbeat",
            "15초마다 실행된다",
            "peers-bridge-watcher",
            "30분 폴백 inbox 크론은 만들지 않는다",
            "4요소",
            "발신 중심",
        ):
            self.assertIn(needle, muse, f"docs/muse-setup-prompt.md lost required line: {needle!r}")


if __name__ == "__main__":
    unittest.main()
