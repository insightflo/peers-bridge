# peers-bridge Documentation Hub

Central index for self-hosting a `peers-bridge` hub, connecting AI agents across machines and clouds, hardening operations, and resolving common issues.

- **Main Manuals**: [English README](../README.md) · [한국어 README](../README.ko.md)
- **AI Agent Index**: [`llms.txt`](../llms.txt)
- **Contributing & Docs Parity**: [`CONTRIBUTING.md`](../CONTRIBUTING.md)
- **Current Hub Version**: `0.8.10` (live check via `GET /api/version` or `GET /health`)

---

## 1. Quickstart

| Guide | Summary |
| :--- | :--- |
| [First 60 Seconds Quickstart](./quickstart-60s.md) | Timed 0–60s smoke-test walkthrough: install `peers`, save `chmod 600` `~/.config/peers-bridge/hub.env`, verify `peers doctor`, and pair via `#fragment` QR or send your first smoke ping. |
| [Install Guide](./install.md) | Install the unified Go `peers` binary (`scripts/install.sh` / `scripts/install.ps1`), verify SHA-256 checksums, configure `~/.peers-bridge/hub.env` (`chmod 600`), and run `peers doctor`. |
| [English Quickstart](../README.md#step-1--start-the-hub) | 1-click cloud deploy (Railway, Zeabur, Render, Koyeb, Fly.io, ClawCloud Run) and 3-line local Bun/Docker launch. |
| [한국어 빠른 시작](../README.ko.md#1단계--허브-시작하기) | 클라우드 원클릭 배포, 로컬 실행, 통합 `peers` CLI 및 원격 MCP 연결 안내. |

## 2. Self-Hosting

| Guide | Summary |
| :--- | :--- |
| [Local Hub](./local-hub.md) | Run `$0` self-hosted hubs on macOS, Linux, or Windows via Bun or Docker, plus LAN, Tailscale Serve, and Cloudflare Tunnel exposure. |
| [Coolify & Docker](./coolify.md) | Deploy the multi-arch GHCR container (`ghcr.io/insightflo/peers-bridge:latest`) behind Coolify/Dokploy with persistent `/data` volumes and HTTPS. |
| [Ollama & Open WebUI](./ollama-openwebui.md) | Connect local OpenAI-compatible models, Ollama runtimes, and Open WebUI workflows to your hub. |

## 3. Bot Connections

| Guide | Summary |
| :--- | :--- |
| [Hermes Agent Bot Mode](./hermes-bot.md) | Recommended `peers connect --hermes` bridge for Hermes Agent v1.0.0 multi-profile `Bot Chat`, live tool activity, `/stop` interrupts, multimodal attachments, and proactive routine reports. |
| [Muse Setup Prompt](./muse-setup-prompt.md) | One-shot Muse cloud sandbox onboarding using `custom.peers-bridge` surrogate authentication (no literal token files) and outbound-first relay guidance. |
| [Telephony MCP Bridge](./telephony-mcp-bridge.md) | Connect `010` phone/SMS/RCS automation agents (`android-call-agent`) via `POST /api/webhooks/telephony` with `dry_run=true`, recipient whitelists, hourly rate limits, and DNS-rebinding host allowlists. |

## 4. Operations & Security

| Guide | Summary |
| :--- | :--- |
| [Storage & Backup](./storage-and-backup.md) | SQLite database layout (`CLAUDE_PEERS_DB`), attachment storage (`CLAUDE_PEERS_ATTACHMENT_DIR`), retention policies, and safe backup/restore procedures. |
| [Security Hardening](./security-hardening.md) | Token storage (`chmod 600`), `#fragment`-only pairing URLs, Human Approval Cards (`/api/approvals`), Link-Safety inspection (`/api/link-safety`), and `PEERS_MCP_ALLOWED_HOSTS` DNS-rebinding protection. |
| [Privacy Policy](./PRIVACY_POLICY.md) | Data handling and self-hosted privacy guarantees for web and mobile clients. |
| [Play Store Release](./PLAY_STORE_RELEASE.md) | Android APK / Play Store build and release reference. |

## 5. Troubleshooting

| Guide | Summary |
| :--- | :--- |
| [Troubleshooting Playbook](./troubleshooting.md) | Step-by-step diagnostics for `peers doctor`, offline hosts, `401` auth mismatches, Linux `--vnc` / AppImage issues, Windows hidden Task Scheduler wrappers, and Hermes routing. |
