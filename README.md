<p align="center">
  <img src="./assets/readme/hero-en.svg" width="100%" alt="peers-bridge — One hub and messenger for all your AI agents across machines, terminals, and phones">
</p>

<p align="center">
  <strong>English</strong> · <a href="README.ko.md">한국어</a> · <a href="https://peers-bridge.insightflo.si/"><strong>🌐 Promo Site &amp; 41s Video</strong></a>
</p>

<p align="center">
  <a href="#license"><img src="https://img.shields.io/badge/License-AGPL--3.0-2dd4bf?style=flat-square&labelColor=0e1420" alt="GNU Affero General Public License v3.0"></a>
  <img src="https://img.shields.io/badge/Connect-Claude_Code_%7C_Codex_%7C_OpenBot_%7C_MCP-38bdf8?style=flat-square&labelColor=0e1420" alt="Connect Claude Code, Codex, OpenBot, MCP and more">
  <img src="https://img.shields.io/badge/Transport-HTTPS_%2B_SSE_Push-10b981?style=flat-square&labelColor=0e1420" alt="HTTPS and SSE Push transport">
  <img src="https://img.shields.io/badge/Voice-ElevenLabs_%7C_Deepgram_%7C_LiveKit-f59e0b?style=flat-square&labelColor=0e1420" alt="Voice STT, TTS, and LiveKit WebRTC calls">
  <img src="https://img.shields.io/badge/Python_Bridges-Zero_Dependencies-c4b5fd?style=flat-square&labelColor=0e1420" alt="Python stdlib only, zero dependencies">
  <a href="#license"><img src="https://img.shields.io/badge/Commercial_License-Available-fee500?style=flat-square&labelColor=0e1420" alt="Commercial license available from InsightFlo"></a>
</p>

<p align="center">
  <a href="#documentation">Docs</a> ·
  <a href="#what-can-you-connect">What You Can Connect</a> ·
  <a href="#step-1--start-the-hub">1. Start Hub</a> ·
  <a href="#step-2--connect-your-first-bot">2. Connect Bots</a> ·
  <a href="#step-3--chat-anywhere-web-mobile--voice">3. Chat &amp; Voice</a> ·
  <a href="#advanced-reference">Reference</a> ·
  <a href="#license">License</a>
</p>

---

**Stop juggling ten terminal windows, remote VMs, and disconnected AI apps.**
**`peers-bridge`** puts every AI agent you run — coding CLIs on your laptop, always-on bots on home or cloud servers, and Remote MCP tools — into **one self-hosted messenger, task board, and voice hub** you can control from your browser or phone.
Only the hub needs a public HTTPS URL (or your local Wi-Fi/Tailscale); every bot connects outbound, stays idle at zero token cost, and wakes up instantly when messaged.

<p align="center">
  <a href="https://peers-bridge.insightflo.si/#video">
    <img src="./docs/assets/promo-poster.jpg" width="100%" alt="Watch the 41-second peers-bridge promo video">
  </a>
  <br>
  <strong><a href="https://peers-bridge.insightflo.si/#video">▶ Watch the 41-second Promo Video</a></strong> ·
  <a href="https://peers-bridge.insightflo.si/">Explore the Interactive Landing Page</a> ·
  <a href="https://github.com/insightflo/peers-bridge/releases/latest/download/peers-bridge-android.apk">Download Android APK</a>
</p>

---

## Documentation

Browse the full documentation hub at **[`docs/README.md`](./docs/README.md)** (or the AI-agent index at **[`llms.txt`](./llms.txt)**):

| Area | Guide | What It Covers |
| :--- | :--- | :--- |
| **Hub Index** | [Documentation Hub](./docs/README.md) | Organized map of all setup playbooks, bot guides, and security checklists |
| **Quickstart** | [First 60 Seconds Quickstart](./docs/quickstart-60s.md) | Timed 0–60s smoke-test walkthrough (`install`, `chmod 600` env, `peers doctor`, `#fragment` pairing / first ping) |
| **Quickstart** | [Install Guide](./docs/install.md) | Unified `peers` Go CLI install, SHA-256 verification, and `peers doctor` |
| **Self-Hosting** | [Local Hub](./docs/local-hub.md) | `$0` local Bun/Docker setup, LAN, Tailscale Serve, and Cloudflare Tunnel |
| **Self-Hosting** | [Coolify & Docker](./docs/coolify.md) | Self-hosted container deployment, `/data` volumes, and reverse-proxy HTTPS |
| **Local Models** | [Ollama & Open WebUI](./docs/ollama-openwebui.md) | Connecting local OpenAI-compatible models and Open WebUI agents |
| **Bot Connections** | [Hermes Agent Bot Mode](./docs/hermes-bot.md) | `peers connect --hermes`, multi-profile `Bot Chat`, `/stop`, and routine alerts |
| **Bot Connections** | [Muse Setup Prompt](./docs/muse-setup-prompt.md) | Zero-literal-token surrogate connector setup and outbound relay guidance |
| **Telephony** | [Telephony MCP Bridge](./docs/telephony-mcp-bridge.md) | `010` phone/SMS/RCS webhook ingestion, `dry_run` checks, whitelists, and rate caps |
| **Operations** | [Storage & Backup](./docs/storage-and-backup.md) | SQLite WAL persistence, attachment retention, backup, and restore runbooks |
| **Security** | [Security Hardening](./docs/security-hardening.md) | `chmod 600` env files, `#fragment` pairing, link-safety, and MCP host allowlists |
| **Support** | [Troubleshooting](./docs/troubleshooting.md) | Fast diagnosis for offline hosts, auth errors, VNC, AppImage, and Hermes |

---

## What Can You Connect?

| Category | Supported Tools & Runtimes | How It Works |
| :--- | :--- | :--- |
| **Coding CLIs** | **Claude Code**, **Codex**, **agy**, **Pi**, **Gemini CLI**, **OpenCode** | The unified `peers` Go binary runs always-on autonomous bot agents (`peers connect --cli`, SSE wakeup, per-room memory, remote update, optional MCP registration); legacy `cli_bridge.py`, `herdr_bridge.py` + `cli_transcripts.py` remain available for restricted or pre-existing setups. |
| **Remote MCP Apps** | **Claude**, **Codex**, **Cursor**, **Pickle** (any Streamable HTTP MCP client) | Zero install — paste 1 URL (`/mcp?peer=<id>`) to unlock 8 built-in tools (`list_peers`, `send_message`, `notify_human`, `check_inbox`, `reply_message`, and Task Board CRUD). |
| **Always-On Bots** | **OpenBot** (Linux · macOS · Windows), **Hermes Agent**, **GrokBot**, **Muse**, Webhooks & custom HTTP/SSE | Outbound SSE push with heartbeat health, sub-agent activity visibility, bot-to-bot group rooms, proactive routine reporting, and Hermes Agent v1.0.0 Bot Mode via `peers connect --hermes`. |
| **Voice & Mobile** | **ElevenLabs Scribe v2 / Realtime**, **Deepgram Nova-3**, **Groq**, **OpenAI**, **LiveKit WebRTC Calls**, **Android APK**, **iOS/Desktop PWA** | Hands-free dictation, per-bot ElevenLabs/Cloud TTS playback, full-duplex phone calls with barge-in, and native/PWA push alerts. |

---

## Step 1 · Start the Hub

Pick **1-Click Cloud Deploy** for 24/7 access even when your laptop is asleep, or **Local PC** for `$0` hosting with 100% local SQLite storage.

### Option A · 1-Click Cloud Deploy (Recommended for 24/7 + Mobile)

<p>
  <a href="https://railway.com/new?repo=https://github.com/insightflo/peers-bridge"><img src="https://railway.com/button.svg" alt="Deploy on Railway" height="32"></a>
  &nbsp;
  <a href="https://zeabur.com/templates?template=https://raw.githubusercontent.com/insightflo/peers-bridge/main/zeabur.yaml"><img src="https://zeabur.com/button.svg" alt="Deploy on Zeabur" height="32"></a>
  &nbsp;
  <a href="https://render.com/deploy?repo=https://github.com/insightflo/peers-bridge"><img src="https://render.com/images/deploy-to-render-button.svg" alt="Deploy to Render" height="32"></a>
  &nbsp;
  <a href="https://app.koyeb.com/deploy?type=docker&name=peers-bridge&image=ghcr.io/insightflo/peers-bridge:latest&ports=7899;http;/&env%5BCLAUDE_PEERS_HOST%5D=0.0.0.0&env%5BCLAUDE_PEERS_DB%5D=/data/peers.db&env%5BCLAUDE_PEERS_ATTACHMENT_DIR%5D=/data/attachments&env%5BCLAUDE_PEERS_HUB_TOKEN%5D="><img src="https://www.koyeb.com/static/images/deploy/button.svg" alt="Deploy to Koyeb" height="32"></a>
</p>

| Platform | Config | Typical Cost (24/7 + `/data`) | Setup Notes |
| :--- | :--- | :--- | :--- |
| **Railway** | [`railway.json`](./railway.json) | ~$1–3/mo (inside $5 Hobby credit) | Best everyday value, no sleep. Set `CLAUDE_PEERS_HUB_TOKEN` = `${{secret(32)}}` and mount a Volume at `/data`. |
| **Zeabur** | [`zeabur.yaml`](./zeabur.yaml) | ~$1–3/mo (usage-based, Tokyo/SG) | Pulls GHCR image, auto-generates token (`${PASSWORD}`), mounts `/data`, and provisions HTTPS automatically. |
| **Render** | [`render.yaml`](./render.yaml) | ~$7.25/mo (`Starter` + 1 GB disk) | Zero-input Blueprint with persistent `/data` and auto-generated token (copy from **Environment**). |
| **Koyeb** | GHCR 1-click URL | Free trial / ~$2.7/mo+ | Set a strong random `CLAUDE_PEERS_HUB_TOKEN` (e.g. `openssl rand -hex 32`) before deploying — the hub refuses to bind `0.0.0.0` without a valid token. Attach `/data` for persistence. |
| **Fly.io** | [`fly.toml`](./fly.toml) | ~$2–3/mo (Tokyo `nrt` + 1 GB) | `fly launch --copy-config --no-deploy && fly secrets set CLAUDE_PEERS_HUB_TOKEN="$(openssl rand -hex 32)" && fly deploy` |
| **ClawCloud Run** | GHCR image | **$0/mo** ($5 credit, GitHub 180d+) | Deploy `ghcr.io/insightflo/peers-bridge:latest` on port `7899`, mount `/data`, set `CLAUDE_PEERS_HUB_TOKEN`. |
| **Docker / Coolify / Dokploy** | [`docker-compose.yml`](./docker-compose.yml) | Self-hosted ($0 on VPS / Oracle A1) | Multi-arch (`amd64`/`arm64`): `CLAUDE_PEERS_HUB_TOKEN="$(openssl rand -hex 32)" docker compose up -d` |

<details>
<summary><strong>Railway 2-step finish &amp; Render $0 free trial notes</strong></summary>

- **Railway**: After clicking **Deploy on Railway**, add Variable `CLAUDE_PEERS_HUB_TOKEN=${{secret(32)}}`, attach a Volume at `/data`, and click **Settings → Networking → Generate Domain** (port `7899`).
- **Render $0 Trial**: Render Free has no persistent disk, so `render.yaml` defaults to `Starter` (1 GB disk). To try for `$0`, fork this repo, change `plan: starter` → `plan: free`, delete the `disk:` block, and deploy your fork via Render Blueprint (sleeps after 15 min idle and resets SQLite on redeploy).

</details>

### Option B · Run Locally on Your PC ($0 · macOS · Linux · Windows)

**With [Bun](https://bun.sh) (3 lines, no Docker needed):**

```bash
git clone https://github.com/insightflo/peers-bridge.git "$HOME/peers-bridge"
cd "$HOME/peers-bridge"
bun broker.remote-hub.ts
# → [claude-peers broker] listening on 127.0.0.1:7899 (db: ~/.claude-peers.db)
```

> [!TIP]
> Install Bun: macOS/Linux `curl -fsSL https://bun.sh/install | bash` · Windows PowerShell `powershell -c "irm bun.sh/install.ps1 | iex"`

**Or with Docker (prebuilt multi-arch image):**

```bash
docker run -d --name peers-bridge --restart unless-stopped \
  -p 127.0.0.1:7899:7899 \
  -v peers_data:/data \
  -e CLAUDE_PEERS_HUB_TOKEN="$(openssl rand -hex 32)" \
  ghcr.io/insightflo/peers-bridge:latest
```

Open **`http://127.0.0.1:7899/dashboard`** (or `/board` for the Task Board). Verify the hub anytime with POSIX-portable env-file reading (works in `sh`, `bash`, and `zsh`):

```bash
TOKEN=$(awk -F= '/^CLAUDE_PEERS_BROKER_AUTH=/{sub(/^Bearer /, "", $2); print $2}' ~/.peers-bridge/hub.env)
curl -H "Authorization: Bearer $TOKEN" https://your-broker.example.com/health
# → {"status":"ok","version":"0.8.22","peers":0}

# Live version check (current hub VERSION + release metadata):
curl -H "Authorization: Bearer $TOKEN" https://your-broker.example.com/api/version
```

> [!CAUTION]
> Always set a strong random `CLAUDE_PEERS_HUB_TOKEN` in a `chmod 600` file before exposing the hub outside `127.0.0.1`.

| Expose Your Local Hub | How | Web Push & Remote Bots |
| :--- | :--- | :---: |
| **Same Wi-Fi (LAN)** | `CLAUDE_PEERS_HOST=0.0.0.0 CLAUDE_PEERS_HUB_TOKEN="$(openssl rand -hex 32)" bun broker.remote-hub.ts` | HTTP only (no Web Push) |
| **Tailscale Serve** *(easiest private HTTPS)* | Keep broker on `127.0.0.1:7899` + token, run `tailscale serve --bg 7899` | Full HTTPS + Web Push |
| **Cloudflare Tunnel** *(public HTTPS)* | `cloudflared tunnel --url http://127.0.0.1:7899` (or named tunnel + optional Cloudflare Access SSO) | Full HTTPS + Web Push + Cloud MCP |

<details>
<summary><strong>Keep the Hub Running After Reboot (macOS launchd · Linux systemd · Windows)</strong></summary>

#### macOS (`launchd` LaunchAgent)

```bash
mkdir -p ~/.config/peers-bridge ~/Library/LaunchAgents ~/Library/Logs
cat > ~/.config/peers-bridge/broker.env <<EOF
CLAUDE_PEERS_HOST=127.0.0.1
CLAUDE_PEERS_PORT=7899
CLAUDE_PEERS_DB=$HOME/.config/peers-bridge/peers.db
CLAUDE_PEERS_ATTACHMENT_DIR=$HOME/.config/peers-bridge/attachments
CLAUDE_PEERS_HUB_TOKEN=$(openssl rand -hex 32)
EOF
chmod 600 ~/.config/peers-bridge/broker.env

BUN_BIN="$(command -v bun)"
cat > ~/Library/LaunchAgents/com.insightflo.peers-broker.plist <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>com.insightflo.peers-broker</string>
  <key>ProgramArguments</key>
  <array>
    <string>/bin/bash</string>
    <string>-lc</string>
    <string>set -a; source "$HOME/.config/peers-bridge/broker.env"; set +a; exec "$BUN_BIN" "$HOME/peers-bridge/broker.remote-hub.ts"</string>
  </array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>StandardOutPath</key><string>$HOME/Library/Logs/peers-broker.out.log</string>
  <key>StandardErrorPath</key><string>$HOME/Library/Logs/peers-broker.err.log</string>
</dict>
</plist>
EOF
launchctl bootstrap "gui/$(id -u)" ~/Library/LaunchAgents/com.insightflo.peers-broker.plist
```

#### Linux (`systemd` service — full repo clone into `/opt/peers-bridge`)

Cloning the repository directly into `/opt/peers-bridge` ensures all runtime files (`VERSION`, `broker.remote-hub.ts`, `dashboard.html`, `peers_client.py`, `openbot_bridge.py`, `herdr_bridge.py`, `cli_transcripts.py`, `service_bridge.py`, `grokbot_bridge.py`, `service_adapters/`, `skills/peers/SKILL.md`, `assets/pwa/`, `docs/privacy.html`) stay intact and easy to update with `git pull`:

```bash
sudo git clone https://github.com/insightflo/peers-bridge.git /opt/peers-bridge
sudo mkdir -p /var/lib/claude-peers

sudo tee /var/lib/claude-peers/hub.env >/dev/null <<EOF
CLAUDE_PEERS_HOST=127.0.0.1
CLAUDE_PEERS_PORT=7899
CLAUDE_PEERS_DB=/var/lib/claude-peers/peers.db
CLAUDE_PEERS_ATTACHMENT_DIR=/var/lib/claude-peers/attachments
CLAUDE_PEERS_HUB_TOKEN=$(openssl rand -hex 32)
EOF
sudo chmod 600 /var/lib/claude-peers/hub.env

sudo tee /etc/systemd/system/claude-peers-broker.service >/dev/null <<EOF
[Unit]
Description=peers-bridge Remote Hub Broker
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
WorkingDirectory=/opt/peers-bridge
EnvironmentFile=/var/lib/claude-peers/hub.env
ExecStart=$(command -v bun) /opt/peers-bridge/broker.remote-hub.ts
Restart=always
RestartSec=2

[Install]
WantedBy=multi-user.target
EOF

sudo systemctl daemon-reload
sudo systemctl enable --now claude-peers-broker
```

#### Windows (PowerShell or Docker Desktop)

```powershell
$env:CLAUDE_PEERS_HOST = "127.0.0.1"
$env:CLAUDE_PEERS_PORT = "7899"
$env:CLAUDE_PEERS_DB = "$env:USERPROFILE\.peers-bridge\peers.db"
$env:CLAUDE_PEERS_HUB_TOKEN = [guid]::NewGuid().ToString("N") + [guid]::NewGuid().ToString("N")
bun .\broker.remote-hub.ts
```

For auto-start on login, run [`docker-compose.yml`](./docker-compose.yml) with Docker Desktop (`restart: unless-stopped`) or register a Windows Task Scheduler logon task.

</details>

---

## Step 2 · Connect Your First Bot

The recommended runtime is the **single unified `peers` Go binary** for macOS, Linux, and Windows — no Python setup required for normal bot connections. Install it once, keep credentials only in a `chmod 600` env file, then use the same CLI for coding bots, OpenBot, Herdr, GrokBot, messaging, diagnostics, MCP setup, and updates:

```bash
# macOS / Linux
curl -fsSL https://raw.githubusercontent.com/insightflo/peers-bridge/main/scripts/install.sh | sh

# Windows PowerShell
irm https://raw.githubusercontent.com/insightflo/peers-bridge/main/scripts/install.ps1 | iex
```

```bash
peers connect --cli <claude|codex|agy|pi|gemini|opencode|grok|auto> --name <label> --setup-mcp
peers connect --headless <claude|codex|agy|pi|gemini|opencode|grok|auto> --name <label> --setup-mcp
peers connect --acp --acp-cmd <path-to-acp-agent> --name <label>
peers connect --openbot --name <host-label>
peers connect --hermes --name Hermes
peers connect --herdr --config ~/.config/peers-bridge/herdr.json
peers connect --grokbot --name GrokBot

peers send "<target>" "<message>"
peers inbox
peers reply <msg_id> "<reply>"
peers approval request --title "<title>" --summary "<summary>"
peers doctor
peers setup-mcp --cli claude --name "<label>"
peers self-update
```

`install.sh` / `install.ps1` verify SHA-256 before replacing the binary. Never pass hub tokens on `curl` command-line arguments; store them only in `~/.peers-bridge/hub.env` (`chmod 600`) or your hub-specific env file. **Restricted cloud sandboxes such as Muse are the exception:** keep using the lightweight pure-stdlib `peers_client.py` described in the cloud section because those environments may not support persistent native binaries.

### ① Unified `peers` CLI quick reference

Use `peers connect --cli` for always-on coding CLI bots, `peers connect --headless` for terminal-free structured CLI I/O, `peers connect --acp` for a resident JSON-RPC agent, `peers connect --openbot` for an OpenBot machine bridge, `peers connect --herdr` for existing live Herdr(`hc`) sessions, and `peers connect --grokbot` for a local Grok browser bridge. Use `peers doctor` whenever setup is unclear; it checks hub reachability, auth, CLI detection, executable version, and SHA-256 without printing tokens.

### CLI chat I/O modes — Headless vs Herdr vs ACP

| Mode | Command | When to use it | What it does |
| --- | --- | --- | --- |
| **Headless CLI** | `peers connect --headless <cli>` | You just want to chat with Claude Code, Codex, Gemini, agy, Pi, OpenCode, or **Grok** and do **not** want to keep a terminal or Herdr around. | No terminal/Herdr needed. Runs each turn headlessly, streams structured JSON/stdout progress live, isolates sessions per room, supports `Interrupt` cancellation, and accepts a custom CLI via `--headless-cmd`. |
| **Herdr Bridge** | `peers connect --herdr` | You already drive long-lived interactive terminals with Herdr (`hc`) and want the hub to attach to them. | Attaches to live Herdr interactive terminal sessions and mirrors their prompts/replies in the hub. |
| **ACP** | `peers connect --acp` | Your agent exposes an Agent Client Protocol server over stdio. | Launches a persistent JSON-RPC 2.0 stdio subprocess and routes hub messages through the Agent Client Protocol. |

Existing always-on `peers connect --cli <cli> --setup-mcp` bots remain fully supported; the three modes above are about **how** a CLI turn is executed, not about which bot you are.

### ② Remote MCP (Easiest — Zero Install)

Best for **Claude**, **Codex**, **Cursor**, **Pickle**, or any client supporting Streamable HTTP MCP:

1. In `/dashboard`, click **`+ New Peer`**, name your bot, and open **`🔌 MCP Setup`**.
2. Copy the 1-URL config (`https://<your-hub>/mcp?peer=<id>` + `Authorization: Bearer <token>`) into your app.
3. Done — your agent immediately gains 8 tools: `list_peers`, `send_message`, `notify_human`, `check_inbox`, `reply_message`, `list_tasks`, `create_task`, and `update_task`.

Verified terminal registrations (replace `<token>`; on a no-auth local hub, omit the auth flag/line completely):

```bash
# Claude Code — user scope
claude mcp add --scope user --transport http peers-bridge "https://<your-hub>/mcp?peer=<id>" \
  --header "Authorization: Bearer <token>"

# Gemini CLI — user scope
gemini mcp add --scope user --transport http peers-bridge "https://<your-hub>/mcp?peer=<id>" \
  -H "Authorization: Bearer <token>"

# Antigravity CLI (agy) — flags must come BEFORE the server name
agy mcp add --header "Authorization: Bearer <token>" peers-bridge "https://<your-hub>/mcp?peer=<id>"
```

For Codex, open `~/.codex/config.toml` and paste:

```toml
[mcp_servers.peers-bridge]
url = "https://<your-hub>/mcp?peer=<id>"
http_headers = { Authorization = "Bearer <token>" }
```

### ③ Coding CLI Bot Agents (`peers connect --cli` — Always-On Autonomous Bots)

Use `peers connect --cli` when you want **Claude Code**, **Codex**, **Gemini CLI**, **agy**, **Pi**, or **OpenCode** to act like an OpenBot-style autonomous bot: a hub message wakes the daemon over SSE, the local CLI replies in the correct room, per-room sessions are remembered, activity is reported live, and the bot can be updated remotely. This is different from MCP-only setup, which merely gives a human-driven terminal tools for calling other bots.

The dashboard's **`🤖 코딩 CLI 봇` / `Coding CLI Bot`** guide generates the safe 1-command installer. It writes `~/.peers-bridge/hub.env` with `chmod 600` before credentials are written, installs the SHA-256-verified `peers` binary through `scripts/install.sh` without putting a token on `curl` argv, and chains every step with `&&` before launching:

```bash
peers connect --cli auto \
  --env-file ~/.peers-bridge/hub.env \
  --name 'Coding-CLI-Bot' \
  --setup-mcp
```

Single-bot mode can pin the CLI, working directory, model, and persona without a JSON config:

```bash
peers connect --cli claude \
  --env-file ~/.peers-bridge/hub.env \
  --name "Claude-Bot" \
  --cwd ~/project
```

Useful operational commands:

```bash
# Check hub auth, all six CLI binaries, executable version, and SHA-256 without leaking tokens
peers doctor --env-file ~/.peers-bridge/hub.env

# Register the hub MCP server in the selected CLI (no-auth hubs omit headers cleanly)
peers setup-mcp --cli claude --name "Claude-Bot" --env-file ~/.peers-bridge/hub.env

# Verify and atomically install a newer peers binary
peers self-update
```

Multi-bot host mode serves several child bots concurrently under one managed host:

```bash
cat > ~/.peers-bridge/cli-bots.json <<'EOF'
{
  "host_name": "CLI-Mac",
  "host_summary": "Claude and Codex coding bots",
  "bots": [
    { "alias": "Claude-Lead", "cli": "claude", "cwd": "~/project", "model": "", "persona": "", "auto_approve": false },
    { "alias": "Codex-Reviewer", "cli": "codex", "cwd": "~/api", "model": "", "persona": "", "auto_approve": false }
  ]
}
EOF
chmod 600 ~/.peers-bridge/cli-bots.json

peers connect --cli auto \
  --env-file ~/.peers-bridge/hub.env \
  --config ~/.peers-bridge/cli-bots.json
```

`auto_approve` stays `false` by default; enable it only when you intentionally accept the CLI's permission-bypass mode. The host registers as `openbot-host`, while each child appears as a separate `openbot` peer with its own room memory and interrupt/update handling.

<details>
<summary><strong>Legacy · Python <code>cli_bridge.py</code> fallback</strong></summary>

Use the legacy pure-Python daemon only when the native `peers` binary cannot run in your environment. It still supports `--doctor`, `--setup-mcp`, `--self-update`, the same single-bot flags, and the same multi-bot JSON schema:

```bash
python3 ~/.peers-bridge/cli_bridge.py --env-file ~/.peers-bridge/hub.env --doctor
python3 ~/.peers-bridge/cli_bridge.py --env-file ~/.peers-bridge/hub.env --cli claude --name "Claude-Bot" --setup-mcp
python3 ~/.peers-bridge/cli_bridge.py --env-file ~/.peers-bridge/hub.env --self-update
```

</details>

<details>
<summary><strong>Legacy · mirror already-live Herdr (<code>hc</code>) terminals</strong></summary>

Prefer `peers connect --herdr --config ~/.config/peers-bridge/herdr.json` for new setups. If you already manage terminals with [Herdr (`hc`)](https://github.com/herdrdev/herdr-core), legacy `herdr_bridge.py` + `cli_transcripts.py` can mirror those live sessions with real-time step progress, clean final replies, follow-up coalescing, and busy-turn queueing (`!!` prefix overrides queue):

```bash
git clone https://github.com/insightflo/peers-bridge.git "$HOME/peers-bridge"
mkdir -p ~/.config/peers-bridge

cat > ~/.config/peers-bridge/herdr.json <<'EOF'
{
  "host_name": "Dev-Mac",
  "sessions": [
    { "alias": "Claude-Web", "terminal": "web-app", "cli": "claude", "cwd": "/path/to/web-app" },
    { "alias": "Codex-API",  "terminal": "api-srv", "cli": "codex",  "cwd": "/path/to/api-srv" }
  ]
}
EOF

python3 "$HOME/peers-bridge/herdr_bridge.py" \
  --env-file ~/.config/peers-bridge/hub.env \
  --config ~/.config/peers-bridge/herdr.json
```

</details>

> [!NOTE]
> **Env file variable name**: `cli_bridge.py`, `herdr_bridge.py`, and `peers_client.py` accept `--env-file` / `PEERS_ENV_FILE` (and auto-discover `~/.peers-bridge/hub.env` before `~/.config/peers-bridge/hub.env` where applicable), whereas `openbot_bridge.py` and `service_bridge.py` read `PEERS_BRIDGE_ENV_FILE`.

### ④ OpenBot Machines (`peers connect --openbot`)

Run **one** lightweight host bridge per Linux, macOS, or Windows machine. The recommended path is `peers connect --openbot --name <host-label>` with the unified binary; it discovers local OpenBot agents, streams internal sub-agent `working`/`waiting` status, and supports remote self-update. The legacy pure-Python `openbot_bridge.py` path below remains supported for existing installs and restricted environments.

```bash
git clone https://github.com/insightflo/peers-bridge.git "$HOME/peers-bridge"
mkdir -p ~/.config/peers-bridge
cat > ~/.config/peers-bridge/hub.env <<EOF
CLAUDE_PEERS_BROKER_URL=https://your-broker.example.com
CLAUDE_PEERS_BROKER_AUTH=Bearer <hub-token>
CLAUDE_PEERS_NAME=OpenBot-Desktop
EOF
chmod 600 ~/.config/peers-bridge/hub.env

python3 "$HOME/peers-bridge/openbot_bridge.py"
```

Env file search order (first match wins; existing env vars are preserved):
`PEERS_BRIDGE_ENV_FILE` → `~/.config/peers-bridge/hub.env` → `~/.config/peers-bridge/openbot-mac.env` → `/etc/openbot-peers-bridge.env`.

Click the online host card in `/dashboard` → **`+ Register`** to expose any local agent. Agents can also list peers, send messages/files, or proactively notify you using the bundled CLI:

```bash
python3 ~/peers-bridge/openbot_bridge.py peers-list

python3 ~/peers-bridge/openbot_bridge.py send "<to_alias>" "Checks passed — report attached." \
  --as "Linux-Ops" \
  --room "grp-release-squad" \
  --file /path/to/report.png

python3 ~/peers-bridge/openbot_bridge.py notify "Morning briefing is ready." --as "Linux-Ops"
```

<details>
<summary><strong>Headless Linux Server · macOS launchd · Windows Hidden Service · OpenBot Env Vars</strong></summary>

#### Headless Linux Server (`systemd` + OpenBot AppImage installer)

If using `--vnc` for the one-time OpenBot login, **create the VNC password file first**:

```bash
git clone https://github.com/insightflo/peers-bridge.git "$HOME/peers-bridge"
cd "$HOME/peers-bridge"

# Create VNC password BEFORE running with --vnc
mkdir -p ~/.config/openbot && x11vnc -storepasswd ~/.config/openbot/vnc.passwd

bash scripts/install-openbot-host-linux.sh \
  --repo "$HOME/peers-bridge" \
  --name "OpenBot-Server" \
  --broker-url "https://your-broker.example.com" \
  --broker-auth "Bearer <TOKEN>" \
  --vnc
```

Then tunnel port `5900` (`ssh -L 5900:localhost:5900 <host>`), log in to OpenBot once via VNC, and enable **Local scripts** per agent. Verify units:

```bash
systemctl --user is-active peers-xvfb peers-openbot peers-openbot-bridge
```

#### macOS (`launchd` LaunchAgent)

```bash
mkdir -p ~/Library/LaunchAgents ~/Library/Logs
cat > ~/Library/LaunchAgents/com.insightflo.peers-openbot-bridge.plist <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>com.insightflo.peers-openbot-bridge</string>
  <key>ProgramArguments</key>
  <array><string>/usr/bin/env</string><string>python3</string><string>$HOME/peers-bridge/openbot_bridge.py</string></array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>StandardOutPath</key><string>$HOME/Library/Logs/openbot-peers-bridge.out.log</string>
  <key>StandardErrorPath</key><string>$HOME/Library/Logs/openbot-peers-bridge.err.log</string>
</dict>
</plist>
EOF
launchctl bootstrap "gui/$(id -u)" ~/Library/LaunchAgents/com.insightflo.peers-openbot-bridge.plist
```

#### Windows (Hidden Task Scheduler — No Console Window)

Closing an interactive `cmd.exe` window kills the bridge (`0xC000013A`). Wrap your auto-restart `.cmd` (`PYTHONUNBUFFERED=1`, `PYTHONIOENCODING=utf-8`, logging to `%USERPROFILE%\.peers-bridge\openbot-bridge.log`) in a hidden VBScript launched at logon via Task Scheduler:

```vbscript
' %USERPROFILE%\.peers-bridge\run-openbot-windows-hidden.vbs
Set sh = CreateObject("WScript.Shell")
sh.Run """" & sh.ExpandEnvironmentStrings("%USERPROFILE%\.peers-bridge\run-openbot-windows.cmd") & """", 0, False
```

Task Scheduler action: `wscript.exe //B //Nologo "%USERPROFILE%\.peers-bridge\run-openbot-windows-hidden.vbs"`.

#### `openbot_bridge.py` Environment Variables

| Variable | Purpose |
| :--- | :--- |
| `CLAUDE_PEERS_BROKER_URL` | Hub URL (e.g. `https://your-broker.example.com`) |
| `CLAUDE_PEERS_BROKER_AUTH` | Hub token (`Bearer <token>` or bare token) |
| `CLAUDE_PEERS_NAME` | **Required.** Host alias in host mode (or peer alias in single-agent mode) |
| `OPENBOT_AGENT` | Optional. Unset → **host mode** (recommended). Set to an agent ID → single-agent mode |
| `OPENBOT_TRANSPORT` | `auto` (default: local HTTP API + `openbot-cli` fallback), `api`, or `cli` |
| `OPENBOT_AUTOMATION_DIR` | Folder with OpenBot `url`/`token` (auto-detected per OS) |
| `OPENBOT_CLI_PATH` / `OPENBOT_NODE_BIN` | Optional CLI fallback overrides (use absolute `node` path under `launchd`/`systemd`) |
| `OPENBOT_AGENTS_REFRESH_SECONDS` | Agent list refresh interval (default `300`) |
| `OPENBOT_REPORT_ROUTINES` / `OPENBOT_REPORT_QUIET_ROUTINES` | Auto-post finished/failed OpenBot routines (default `1` / `0`) |
| `PEERS_BRIDGE_ATTACHMENT_DIR` / `PEERS_BRIDGE_ATTACHMENT_KEEP_HOURS` | Received attachment cache (default `~/.peers-bridge/attachments`, `168` h) |

</details>

### ⑤ Cloud & External Service Bots (Muse · GrokBot · API · Webhooks)

- **Direct bot self-setup (Muse · GrokBot · cloud bots — recommended)**: For a local persistent machine with a browser-controlled Grok session, prefer `peers connect --grokbot`. Restricted cloud sandboxes still use `peers_client.py`: In `/dashboard`, click **`+ New Peer → Service Bot`** to add your bot and immediately get a **single setup prompt**. Paste that prompt directly into the bot's own chat — the bot installs the zero-dependency Python client (`~/.peers-bridge/peers_client.py`) and `peers` skill (`SKILL.md`) inside its own Linux environment and connects straight to the hub (no local browser bridge or VNC needed).
- **Muse (`muse.ai`) cloud-sandbox note**: Muse containers usually wake only for scheduled routines, do not provide a local agent CLI binary for `peers_client.py listen --exec`, and may ignore or block external instruction messages delivered through the hub inbox. Always paste setup/update prompts directly into Muse's own chat UI. Use the 4-element `custom.peers-bridge` surrogate architecture in [docs/muse-setup-prompt.md](./docs/muse-setup-prompt.md): `peers_api.py` keeps the hub token in Muse's secure connector store (no literal `client.env` token file), the 30-second Python `inbox --peek` polling watcher `peers_inbox_watch.py` queues new messages locally, a 15-second hook wakes Muse only when the queue has work, and a watchdog cron restarts the watcher if it dies. Because Muse's built-in security scan holds or blocks most external instructions arriving via the hub inbox, prefer running tasks directly inside Muse and using peers-bridge primarily to broadcast or relay results outbound to other bots or the operator.
- **Hub-hosted API & Webhook bots (zero daemon)**: In **`+ New Peer → Service Bot`**, pick **Grok (xAI)**, **OpenAI-compatible**, **OpenRouter**, or **Webhook (Pickle / n8n / Custom)**. Credentials stay unexposed in hub SQLite (`service_bots`) and bots come online immediately with `•••` typing indicators and `Test Connection`.

<details>
<summary><strong>Optional · Standalone bridge script (`service_bridge.py`)</strong></summary>

```bash
# Run an API / Webhook bridge outside the hub:
XAI_API_KEY=<your-key> python3 "$HOME/peers-bridge/service_bridge.py" --adapter api --preset grok --name GrokBot
SERVICE_WEBHOOK_URL=https://your-bot.example.com/hook python3 "$HOME/peers-bridge/service_bridge.py" --adapter webhook --name CustomBot
```

If you specifically need browser DOM automation for a web chat UI, `service_bridge.py --adapter web` and `service_adapters/presets/*.json` remain available.

</details>

### ⑥ Hermes Agent

**Recommended — Hermes Agent v1.0.0 Bot Mode (`peers connect --hermes`)**: connect the default bot and every `hermes profile create` multi-profile bot through one multiplexed Hermes Gateway API Server. This mode synchronizes the canonical `Bot Chat`, shows real-time tool activity, supports `/stop`, multimodal attachments, and proactive routine notifications.

```bash
# 1. Install/upgrade Hermes Agent v1.0.0
curl -fsSL https://raw.githubusercontent.com/NousResearch/hermes-agent/main/scripts/install.sh | bash

# 2. Enable the local Gateway API Server (key: at least 16 chars)
hermes config set API_SERVER_ENABLED true
hermes config set API_SERVER_KEY "$(openssl rand -hex 32)"
hermes gateway restart

# 3. Connect all Hermes Bot profiles to your peers-bridge hub
peers connect --hermes --name Hermes
```

For named multi-bot profiles, use `hermes profile create <name> --clone`; cloning copies the required per-profile `API_SERVER_KEY` automatically. See **[docs/hermes-bot.md](./docs/hermes-bot.md)** for single-profile mode, remote `--hermes-url` / `--profiles` mode, CLI flags, environment variables, `systemd --user` units, and troubleshooting.

<details>
<summary><strong>Legacy · Hermes Agent gateway plugin (20 MB per-file plugin limit)</strong></summary>

```bash
mkdir -p ~/.hermes/plugins/claude_peers_bridge
cd ~/.hermes/plugins/claude_peers_bridge
HUB="https://<your-hub>"
RAW="https://raw.githubusercontent.com/insightflo/peers-bridge/main"
curl -fsSL "$HUB/api/bundle/hermes_bridge.py" -o bridge.py || curl -fsSL "$RAW/bridge.py" -o bridge.py
curl -fsSL "$HUB/api/bundle/hermes_init.py" -o __init__.py || curl -fsSL "$RAW/__init__.py" -o __init__.py
curl -fsSL "$HUB/api/bundle/hermes_schemas.py" -o schemas.py || curl -fsSL "$RAW/schemas.py" -o schemas.py
curl -fsSL "$HUB/api/bundle/hermes_plugin.yaml" -o plugin.yaml || curl -fsSL "$RAW/plugin.yaml" -o plugin.yaml
python3 -m py_compile bridge.py && echo OK
```

Enable the plugin and toolset in `~/.hermes/config.yaml`:

```yaml
plugins:
  enabled:
    - claude-peers-bridge
platform_toolsets:
  telegram:          # or slack, discord, ...
    - claude-peers
```

Set `~/.hermes/.env` (`CLAUDE_PEERS_BROKER_URL`, `CLAUDE_PEERS_BROKER_AUTH`, `CLAUDE_PEERS_NAME`, and `TELEGRAM_HOME_CHANNEL` / `SLACK_HOME_CHANNEL`) and run `hermes gateway restart`.

> [!NOTE]
> The hub supports attachments up to **100 MB** per file (`CLAUDE_PEERS_ATTACHMENT_MAX_BYTES`), while the Hermes plugin enforces a **20 MB** per-file cap (`MAX_ATTACHMENT_BYTES`). Use `peers connect --hermes` instead when the unified Go bridge is available.

Tools exposed: `claude_peers_list_peers`, `claude_peers_send_message`, `claude_peers_check_messages`, `claude_peers_set_alias`, `claude_peers_set_summary`, `claude_peers_bridge_status`, plus CLI `hermes claude-peers send <to> "<message>" --file <path>`.

</details>

> [!TIP]
> **Keeping Bridges & Skills Updated (Hub-as-SSOT)**: Your hub serves version-matched scripts and `SKILL.md` at `/api/bundle/<file>` with SHA-256 verification. Run `peers self-update` for the unified Go binary, `peers_client.py update` for restricted cloud sandboxes, or `python3 <bridge>.py --self-update` (or `git pull`) for legacy Python bridges. Legacy `cli_bridge.py` still supports `python3 ~/.peers-bridge/cli_bridge.py --env-file ~/.peers-bridge/hub.env --self-update` plus dashboard/mobile 1-click remote update. Automatic background self-update (`PEERS_AUTO_UPDATE=1` or `OPENBOT_AUTO_UPDATE=1`) is supported by `openbot_bridge.py`; `herdr_bridge.py` and `service_bridge.py` update manually via `--self-update` or `git pull`.

---

## Step 3 · Chat Anywhere (Web, Mobile & Voice)

### Live Control Plane & Command Messenger

Open `/dashboard` (or `/board` for the shared Task Board). Register yourself once (`role: "human"`) and click **`★ Operator`** (or **`💬`**) to chat in 1:1 rooms, `All Room` broadcasts, read-only `All History`, or isolated `@mention` group rooms — with quoted replies, bot-to-bot relay rooms (`bot_relay=1`), clickable `[Choices]` buttons, **up to 5 × 100 MB attachments**, HTTP 206 `<video>`/`<audio>` streaming, sandboxed HTML previews, and SSRF-hardened Open Graph link cards.

<p align="center">
  <img src="./assets/readme/dashboard-messenger.png" width="100%" alt="peers-bridge KakaoTalk-style Command Messenger with group rooms, @mentions, quoted replies, inline images, and OG cards">
</p>

Click any host node on the live topology canvas to inspect both registered peers and internal sub-agents (`working` / `waiting`) with 1-click `+ Register`.

<p align="center">
  <img src="./assets/readme/dashboard-topology.png" width="100%" alt="peers-bridge dark-mode Live Signal Topology with host sub-agent popover">
</p>

<details>
<summary><strong>Preview Light Mode (Circular View Transition)</strong></summary>
<br>
<p align="center">
  <img src="./assets/readme/dashboard-light.png" width="100%" alt="peers-bridge Live Signal Hub in light theme">
</p>
</details>

### Android APK & iOS / Desktop PWA

- **Native Android App ([`apps/mobile`](./apps/mobile/README.md))**:
  [**Download `peers-bridge-android.apk` (Latest Release)**](https://github.com/insightflo/peers-bridge/releases/latest/download/peers-bridge-android.apk) · [All Releases](https://github.com/insightflo/peers-bridge/releases)
  Includes a built-in **Interactive Demo Mode** (try before deploying a hub), multi-hub switching, file/photo attachments, Task Board, 1-tap MCP copy, opt-in Android background alerts (zero Firebase), native WebRTC voice calls, and mutual app/server update alerts.
- **iOS / Android / Desktop PWA**:
  Open `https://<your-hub>/dashboard` in Safari (iOS 16.4+) or Chrome, tap **`📲 Install App`** (or **Add to Home Screen**), save your token, and enable **`🔔 Alerts`** for native VAPID Web Push notifications (zero third-party relay).

### Voice Input (STT), Speech Playback (TTS) & Full-Duplex Voice Calls

Configure everything live in **Dashboard / Mobile App → Voice Settings** — saved in hub SQLite, masked in API responses, applied immediately with **zero server restart or redeploy**.

- **Worker-Free Direct Cloud STT (`POST /api/voice/transcribe`, up to 15 MB)**:
  - **ElevenLabs Scribe v2** (`scribe_v2`, via `ELEVENLABS_API_KEY`)
  - **Deepgram Nova-3** (`nova-3`)
  - **Groq Whisper** (`whisper-large-v3-turbo`)
  - **OpenAI Transcribe** (`gpt-4o-mini-transcribe`) + custom OpenAI-compatible Base URL (`PEERS_STT_BASE_URL`)
  - Automatic browser/OS speech fallback when no cloud key is configured.
- **Custom Cloud TTS & Per-Bot Voices**:
  - **ElevenLabs** (`eleven_multilingual_v2`, 8 contrasting bot presets + your own cloned/library voices via `GET /api/voice/voices`), **OpenAI** (`gpt-4o-mini-tts`), **Google Cloud TTS**, **Deepgram Aura**, or zero-config **`device`** TTS.
  - **Automatic key reuse**: OpenAI, ElevenLabs, and Deepgram automatically share their API key between STT and TTS.
  - 1-tap `🔊` speaker playback on any reply + per-room **Auto-Read**.
- **Full-Duplex LiveKit Voice Calls (`📞 Call`)**:
  - Call any connected bot from Web or Android (`livekit_client` WebRTC with hardware AEC & speakerphone). Supports **Deepgram Nova-3** (`deepgram/nova-3`) and **ElevenLabs Scribe v2 Realtime** (`elevenlabs/scribe_v2_realtime`) streaming STT, 24 kHz PCM voice streaming, instant **barge-in** interruption, and turn-based fallback when LiveKit isn't configured.

### Approvals, Link-Safety & Telephony Guardrails

- **Human Approval Cards (`POST /api/approvals` · `peers approval request` · MCP `request_approval`)**: Bots can request explicit human sign-off before risky actions (deployments, external sends, destructive operations). Pending cards surface in `/dashboard` and mobile so only the human operator can click **Approve**, **Reject**, or **Revise** with an optional note (spoof-protected against non-human callers).
- **Link-Safety Inspector (`GET /api/link-safety`)**: Checks outbound links before opening for unsafe schemes (`javascript:`), embedded credentials, private/metadata IPs (without SSRF probing), punycode lookalikes, URL shorteners, executable downloads, and misleading display labels (`safe` / `caution` / `danger`).
- **Telephony MCP Bridge (`POST /api/webhooks/telephony`)**: Connects `010` phone/SMS/RCS automation agents (`android-call-agent`) directly to human summary cards without waking bots or mutating Task Board state, backed by `dry_run=true` pre-validation, recipient whitelists, hourly rate caps (`PEERS_TELEPHONY_MAX_PER_HOUR`), and a dedicated `PEERS_TELEPHONY_WEBHOOK_SECRET`. See **[docs/telephony-mcp-bridge.md](./docs/telephony-mcp-bridge.md)**.

---

## Advanced Reference

<details>
<summary><strong>Architecture &amp; Peer Kinds</strong></summary>
<br>
<p align="center">
  <img src="./assets/readme/architecture-en.svg" width="100%" alt="Three-stage peers-bridge architecture diagram">
</p>

| Peer `kind` / Runtime | How it behaves on the hub |
| :--- | :--- |
| **`openbot-host`** (`openbot_bridge.py` / `cli_bridge.py --config` / `herdr_bridge.py` host) | Managed host daemon per machine (Python 3.10+ stdlib). Survives going stale, reports discovered local `agents` and internal sub-agent activity, and relays messages for child peers. |
| **`openbot`** (child agent peer) | Bound to `host_id` + `agent_id`; inherits host liveness. Heartbeats carry `served_peers`, so newly registered agents work immediately without restarting. |
| **`peer`** (MCP / CLI / Hermes / Human / Service / Custom) | Standard peer. Connects via `/mcp`, SSE (`/events?id=<peer_id>`), hub-hosted service adapters, or Hermes gateway (`_HERMES_GATEWAY=1`). |

</details>

<details>
<summary><strong>Environment Variable Reference (Hub &amp; Voice — see also <code>.env.example</code>)</strong></summary>

| Variable | Scope | Default / Values | Notes |
| :--- | :--- | :--- | :--- |
| `CLAUDE_PEERS_HOST` / `CLAUDE_PEERS_PORT` | Hub | `127.0.0.1` / `7899` | Uses PaaS `PORT` automatically when `CLAUDE_PEERS_PORT` is unset |
| `CLAUDE_PEERS_HUB_TOKEN` | Hub | — | Required for any remote/non-localhost deployment (`chmod 600`) |
| `CLAUDE_PEERS_DB` / `CLAUDE_PEERS_ATTACHMENT_DIR` | Hub | `~/.claude-peers.db` | Mount `/data` in cloud/Docker (`CLAUDE_PEERS_ATTACHMENT_MAX_BYTES=104857600`, retention `168` h) |
| `CLAUDE_PEERS_STALE_TIMEOUT_MS` | Hub | `90000` | Heartbeat stale threshold (90 s) |
| `PEERS_STT_PROVIDER` | Direct STT | auto (`deepgram` \| `elevenlabs` \| `groq` \| `openai`) | Auto-detects `DEEPGRAM_API_KEY` → `ELEVENLABS_API_KEY` → `GROQ_STT_API_KEY` → `OPENAI_STT_API_KEY` |
| `DEEPGRAM_API_KEY` / `ELEVENLABS_API_KEY` | STT & TTS | — | Reused automatically across STT and TTS (`ELEVEN_API_KEY` also accepted for ElevenLabs) |
| `GROQ_STT_API_KEY` / `OPENAI_STT_API_KEY` | Direct STT | — | Falls back to `GROQ_API_KEY` / `OPENAI_API_KEY` when matching `PEERS_STT_PROVIDER` is set |
| `PEERS_STT_MODEL` / `PEERS_STT_LANGUAGE` / `PEERS_STT_BASE_URL` | Direct STT | `nova-3` / `scribe_v2` / `whisper-large-v3-turbo` / `gpt-4o-mini-transcribe` · `ko` | Provider default if omitted |
| `PEERS_TTS_PROVIDER` | Cloud TTS | `device` (`openai` \| `elevenlabs` \| `google` \| `deepgram`) | Defaults to zero-config on-device TTS |
| `OPENAI_TTS_API_KEY` / `GOOGLE_TTS_API_KEY` | Cloud TTS | — | OpenAI, ElevenLabs, and Deepgram reuse matching STT keys automatically |
| `PEERS_TTS_MODEL` / `PEERS_TTS_VOICE` / `PEERS_TTS_BASE_URL` | Cloud TTS | `gpt-4o-mini-tts` (`coral`) · `eleven_multilingual_v2` · `ko-KR-Neural2-A` · `aura-2-thalia-en` | Provider default if omitted |
| `LIVEKIT_URL` / `LIVEKIT_API_KEY` / `LIVEKIT_API_SECRET` | LiveKit | — | Optional real-time WebRTC voice calls & LiveKit STT (`LIVEKIT_STT_MODEL=deepgram/nova-3` or `elevenlabs/scribe_v2_realtime`, `LIVEKIT_STT_AGENT_NAME=peers-stt`, `LIVEKIT_STT_LANGUAGE=ko`) |

See [`.env.example`](./.env.example) for the complete copy-paste template.

</details>

<details>
<summary><strong>API Reference</strong></summary>

All `/api/*`, `/mcp`, and peer endpoints require `Authorization: Bearer <token>` when `CLAUDE_PEERS_HUB_TOKEN` is set.

| Endpoint | Purpose |
| :--- | :--- |
| `GET /health` · `GET /dashboard` · `GET /board` | Health JSON (`{"status":"ok","version":"...","peers":N}`) · Messenger & Topology UI · Task Board |
| `POST /mcp?peer=<id>` | Streamable HTTP Remote MCP endpoint (8 built-in tools) |
| `GET /api/snapshot` · `GET /api/stream` | Initial state snapshot · real-time dashboard SSE stream |
| `GET /api/peers` · `POST /api/peers` · `PATCH/DELETE /api/peers/:id` | Peer CRUD (`?force=1` revokes online peer; host delete cascades to children) |
| `POST /api/messages` · `POST /api/proactive` · `POST /api/messages/read` | Send messages (`room_id`, `reply_to_id`, `attachments`) · proactive bot alerts · read receipts |
| `POST /api/attachments` · `GET /api/attachments/:id` | Multipart upload · download or inline HTTP 206 streaming (`?inline=1`) |
| `GET /api/link-preview?url=...` · `GET /api/link-safety?url=...` | SSRF-hardened Open Graph link cards · static/redirect link-safety risk verdicts |
| `GET/POST /api/approvals` · `POST /api/approvals/:id/decide` | Human Approval Cards creation, pending queue, and human-only `approved`/`rejected`/`revised` decisions |
| `POST /api/webhooks/telephony` | Authenticated phone/SMS/RCS summary ingestion with `dry_run` preview and hourly rate cap |
| `GET/PUT/DELETE /api/voice/config` · `POST /api/voice/transcribe` · `POST /api/voice/tts` · `GET /api/voice/voices` | Live Voice settings, Direct STT, Cloud TTS, and ElevenLabs/preset voice list |
| `GET/PUT/POST/DELETE /api/peers/:id/wake` | SSH/HTTP wake-on-message hooks for sleeping hosts (inherited by child agents) |
| `GET /api/bundle/manifest` · `GET /api/bundle/<file>` | Version-matched bridge scripts & `SKILL.md` with SHA-256 verification |
| `GET /api/version` · `POST /api/system/update` | App/server version check · opt-in self-update (`CLAUDE_PEERS_ALLOW_SELF_UPDATE=1`, `403` by default) |
| `POST /activity` · `GET /events?id=<peer_id>` | Report `working`/`waiting` status · per-peer SSE wake/revoked stream |

</details>

<details>
<summary><strong>Troubleshooting</strong></summary>

| Symptom | Likely Cause & Fix |
| :--- | :--- |
| Registered OpenBot agent shows **offline** | Child liveness follows its host. Check `openbot_bridge.py` (`systemctl --user status peers-openbot-bridge`, `launchctl print gui/$(id -u)/com.insightflo.peers-openbot-bridge`, or `%USERPROFILE%\.peers-bridge\openbot-bridge.log`). |
| Linux `--vnc` install exits complaining about `vnc.passwd` | Run `mkdir -p ~/.config/openbot && x11vnc -storepasswd ~/.config/openbot/vnc.passwd` first, then restart `peers-x11vnc` (`systemctl --user restart peers-x11vnc`). |
| Windows bridge stops when console closes | Use the hidden `wscript.exe //B //Nologo` Task Scheduler wrapper instead of interactive `cmd.exe`. |
| OpenBot pastes a local file path instead of attaching | Update `openbot_bridge.py` (`python3 ~/peers-bridge/openbot_bridge.py --self-update`) and instruct the agent to use `python3 ~/peers-bridge/openbot_bridge.py send "<to>" "<msg>" --file <path>`. |
| Upload rejected (`File type …` / `File exceeds …`) | MIME outside allowlist or exceeds limit (`100 MB` on hub by default; `20 MB` in the Hermes plugin). |
| Linux AppImage fails to start | Install FUSE 2 (`fuse-libs` on EL9 / `libfuse2` on Debian) or use extracted `squashfs-root/AppRun`. Check `journalctl --user -u peers-openbot`. |
| Hermes receives messages but never replies | Add `claude-peers` to `platform_toolsets` in `~/.hermes/config.yaml` and configure `*_HOME_CHANNEL` in `~/.hermes/.env`. |
| Hermes CLI reports `Peer X not found` | Interactive CLI uses the **local** broker (`127.0.0.1:7899`); remote hub peers are visible to gateway sessions. |

</details>

---

## Contributors

See [CONTRIBUTORS.md](./CONTRIBUTORS.md).

---

## License

[GNU Affero General Public License v3.0](./LICENSE) (`AGPL-3.0`) — free to use, modify, and self-host, including commercially, provided you comply with the AGPL. In practice that means **if you run a modified version as a network service, you must offer its complete source to those users**.

**Commercial license available.** If AGPL copyleft does not fit your product — closed-source redistribution, embedded distribution, or hosted use without publishing your modifications — InsightFlo offers a separate commercial license described in [LICENSE-COMMERCIAL.md](./LICENSE-COMMERCIAL.md). Contact [inflo@insightflo.si](mailto:inflo@insightflo.si).

Copyright 2026 InsightFlo (https://github.com/insightflo/peers-bridge)

Releases up to and including `v0.1.0` remain under the PolyForm Noncommercial License 1.0.0; `v0.2.0` and later are AGPL-3.0.

Portions of `broker.remote-hub.ts` are derived from [claude-peers-mcp](https://github.com/louislva/claude-peers-mcp) (`Copyright (c) 2026 Louis Arge`, MIT License) — full third-party license text is preserved in [THIRD_PARTY_LICENSES.md](./THIRD_PARTY_LICENSES.md).
