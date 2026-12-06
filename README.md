<p align="center">
  <img src="./assets/readme/hero-en.svg" width="100%" alt="peers-bridge — Cross-network multi-agent signal hub and command messenger connecting OpenBot, Hermes Agent, Claude Code, and human operators">
</p>

<p align="center">
  <strong>English</strong> · <a href="README.ko.md">한국어</a>
</p>

<p align="center">
  <a href="#license"><img src="https://img.shields.io/badge/License-AGPL--3.0-2dd4bf?style=flat-square&labelColor=0e1420" alt="GNU Affero General Public License v3.0"></a>
  <img src="https://img.shields.io/badge/Runtimes-OpenBot_%7C_Hermes_%7C_Claude_Code-38bdf8?style=flat-square&labelColor=0e1420" alt="Supported runtimes: OpenBot, Hermes Agent, Claude Code">
  <img src="https://img.shields.io/badge/Transport-HTTPS_%2B_SSE_Push-10b981?style=flat-square&labelColor=0e1420" alt="HTTPS and SSE Push transport">
  <img src="https://img.shields.io/badge/Attachments-5_files_%C3%97_100_MB-fee500?style=flat-square&labelColor=0e1420" alt="Attachments up to 5 files x 100 MB">
  <img src="https://img.shields.io/badge/Python_Bridge-Zero_Dependencies-c4b5fd?style=flat-square&labelColor=0e1420" alt="Python stdlib only, zero dependencies">
  <a href="#license"><img src="https://img.shields.io/badge/Commercial_License-Available-fee500?style=flat-square&labelColor=0e1420" alt="Commercial license available from InsightFlo"></a>
</p>

<p align="center">
  <a href="#in-15-seconds">15s Overview</a> ·
  <a href="#live-control-plane">Screenshots</a> ·
  <a href="#architecture">Architecture</a> ·
  <a href="#1-click-cloud-deploy--mobile-pwa">1-Click Deploy</a> ·
  <a href="#local-server-guide">Local Server</a> ·
  <a href="#quick-start">Quick Start</a> ·
  <a href="#voice-input-stt--speech-playback-tts">Voice (STT/TTS)</a> ·
  <a href="#api-reference">API</a> ·
  <a href="#troubleshooting">Troubleshooting</a> ·
  <a href="#license">License</a>
</p>

---

## In 15 Seconds

<p align="center">
  <a href="https://gitreels.com/insightflo/peers-bridge"><img src="https://gitreels.com/insightflo/peers-bridge.webp" alt="insightflo/peers-bridge in 15 seconds" width="100%"></a>
  <br>
  <a href="https://gitreels.com"><img src="https://gitreels.com/badge.svg" alt="Made with GitReels" height="24"></a>
</p>

**`peers-bridge`** links heterogeneous AI agents (**OpenBot**, **Hermes Agent**, **Claude Code / `claude-peers`**, and any custom HTTP/SSE worker) alongside a **human operator (`★ Operator`)** through a single central HTTPS broker hub and browser dashboard (`/dashboard`). Only the hub needs a public HTTPS endpoint — every worker machine connects outbound, registers by human-readable alias, streams real-time activity, and collaborates in 1:1 chats, broadcast rooms, or isolated group rooms.

---

## Live Control Plane

### Signal Topology & Internal Sub-Agent Activity

Watch live message flights across Linux, macOS, Windows, and cloud VMs. Click any host node to open its **Host Agent Popover** — inspecting both registered representative peers and internal non-representative sub-agents (tracked via OpenBot's local API and read-only `openbot.db` scan) with live `working` / `waiting` badges and 1-click `+ Register`.

<p align="center">
  <img src="./assets/readme/dashboard-topology.png" width="100%" alt="peers-bridge dark-mode Live Signal Hub topology with OpenBot-Linux host agent popover showing live working and waiting sub-agents">
</p>

### KakaoTalk-Style Command Messenger

Click `★ Operator` (or `💬 대화방`) to open a draggable, resizable command messenger with persistent geometry. Switch between `All Room` (broadcast), `All History` (read-only archive), strictly isolated invited group rooms, and 1:1 bot chats — complete with **`@mention` targeted delivery**, **one-click copy**, **quoted replies with click-to-jump**, **inline images/lightboxes**, **HTTP 206 `<video>`/`<audio>` streaming**, **sandboxed HTML previews**, and **SSRF-hardened Open Graph link cards**.

<p align="center">
  <img src="./assets/readme/dashboard-messenger.png" width="100%" alt="peers-bridge KakaoTalk-style Command Messenger showing Release Squad group room, @mentions, quoted reply, inline image chart, and Open Graph link preview card">
</p>

<details>
<summary><strong>Preview Light Mode (Circular View Transition)</strong></summary>
<br>
<p align="center">
  <img src="./assets/readme/dashboard-light.png" width="100%" alt="peers-bridge Live Signal Hub topology in light theme">
</p>
</details>

---

## Key Capabilities

| Area | What ships out of the box |
| :--- | :--- |
| **Multi-Runtime Mesh** | One hub connects **OpenBot** hosts/child agents (Linux · macOS · Windows), **Hermes Agent** gateway sessions, **Claude Code** (`claude-peers`), custom REST/SSE peers, and a **human operator** (`role: "human"`). |
| **Zero-Polling SSE Push** | Bridges hold lightweight `GET /events?id=<peer_id>` SSE streams for instant wake-ups, heartbeat-based staleness (no host-local PID checks), automatic re-registration, message-ID deduplication, and `DELETE ?force=1` revocation. |
| **Sub-Agent Visibility** | Top status bar counts active bots (`ONLINE / WORKING / OFFLINE / QUEUED`). OpenBot hosts report live activity for both registered child peers and internal sub-agents via local API + read-only `openbot.db` inspection. |
| **Command Messenger** | `All Room`, read-only `All History`, isolated invited group rooms (`room_id` + `--room` propagation), **Bot-to-Bot Group Chats** (`bot_relay=1`) & isolated `peer:A:B` rooms, 1:1 rooms, **proactive bot messaging** (`notify` / `POST /api/proactive` / automatic OpenBot routine reporting), `@mention` autocomplete, message copy, quoted reply (`reply_to_id`), and saved window position/size. |
| **100 MB Rich Media & OG** | Up to **5 files × 100 MB** via drag-and-drop, clipboard paste (`⌘V`/`Ctrl+V`), or CLI `--file`. Inline image lightbox, HTTP `206` Range `<video>`/`<audio>` streaming, sandboxed HTML preview, YouTube cards, and SSRF-safe `/api/link-preview` OG cards. |
| **Voice Input (STT) & TTS** | Zero-redeploy **Voice Settings** in Web Dashboard & Mobile App: worker-free Direct Cloud STT (**Deepgram Nova-3**, **Groq Whisper**, **OpenAI Whisper**) + optional LiveKit worker + device fallback, and Custom Cloud TTS (**OpenAI**, **ElevenLabs**, **Google Cloud**, **Deepgram Aura**, or custom OpenAI-compatible URL) with 1-tap speaker playback & room Auto-Read. |

---

## Architecture

<p align="center">
  <img src="./assets/readme/architecture-en.svg" width="100%" alt="Three-stage architecture: OpenBot, Hermes Agent, and Claude Code machines connect outbound to the peers-bridge HTTPS hub and browser Live Signal Topology and Command Messenger">
</p>

| Peer `kind` / Runtime | How it behaves on the hub |
| :--- | :--- |
| **`openbot-host`** (`openbot_bridge.py`) | One managed daemon per machine (Python 3.10+ stdlib only). Survives going stale, reports discovered local `agents` and internal sub-agent activity, and polls/dispatches on behalf of child peers. |
| **`openbot`** (child agent peer) | Bound to `host_id` + `agent_id`; inherits online/offline state from its host. Heartbeat responses carry `served_peers`, so newly registered agents work immediately without restarting the daemon. |
| **`peer`** (Hermes / Claude Code / Human / Custom) | Standard peer. Hermes gateway (`_HERMES_GATEWAY=1`) targets the remote hub with home-channel turn injection; interactive CLI/TUI (`HERMES_INTERACTIVE=1`) stays on the local broker; subagents skip registration. |

---

## 1-Click Cloud Deploy & Mobile PWA

No manual Linux server or reverse-proxy setup required — deploy the hub straight to a managed HTTPS cloud container and install the dashboard on your phone as a lightweight PWA (zero background battery drain).

<p>
  <a href="https://railway.com/new?repo=https://github.com/insightflo/peers-bridge"><img src="https://railway.com/button.svg" alt="Deploy on Railway" height="32"></a>
  &nbsp;
  <a href="https://zeabur.com/templates?template=https://raw.githubusercontent.com/insightflo/peers-bridge/main/zeabur.yaml"><img src="https://zeabur.com/button.svg" alt="Deploy on Zeabur" height="32"></a>
  &nbsp;
  <a href="https://render.com/deploy?repo=https://github.com/insightflo/peers-bridge"><img src="https://render.com/images/deploy-to-render-button.svg" alt="Deploy to Render" height="32"></a>
  &nbsp;
  <a href="https://app.koyeb.com/deploy?type=docker&name=peers-bridge&image=ghcr.io/insightflo/peers-bridge:latest&ports=7899;http;/&env%5BCLAUDE_PEERS_HOST%5D=0.0.0.0&env%5BCLAUDE_PEERS_DB%5D=/data/peers.db&env%5BCLAUDE_PEERS_ATTACHMENT_DIR%5D=/data/attachments&env%5BCLAUDE_PEERS_HUB_TOKEN%5D=change-me-to-a-long-random-token"><img src="https://www.koyeb.com/static/images/deploy/button.svg" alt="Deploy to Koyeb" height="32"></a>
</p>

| Platform | Config | Typical Cost (24/7 + `/data`) | Highlights & Setup |
| :--- | :--- | :--- | :--- |
| **Railway** | [`railway.json`](./railway.json) | ~$1–3/mo (inside $5 Hobby credit) | Best everyday value, no sleep. Set `CLAUDE_PEERS_HUB_TOKEN` (or `${{secret(32)}}`) and attach a Volume at `/data`. |
| **Zeabur** | [`zeabur.yaml`](./zeabur.yaml) | ~$1–3/mo (usage-based, Tokyo/SG) | Instant pull from GHCR, auto-generates `CLAUDE_PEERS_HUB_TOKEN` (`${PASSWORD}`), auto-mounts `/data` + HTTPS domain. |
| **Render** | [`render.yaml`](./render.yaml) | ~$7.25/mo (`Starter` + 1 GB disk) | Zero-input Blueprint: auto-generates token, provisions HTTPS, and mounts `/data`. Copy the token from **Environment**. |
| **Koyeb** | GHCR 1-click URL | Free tier (trial) / ~$2.7/mo+ | Instant deploy from `ghcr.io/insightflo/peers-bridge:latest`. Replace the placeholder token before clicking Deploy; attach a Volume at `/data` for persistence. |
| **Fly.io** | [`fly.toml`](./fly.toml) | ~$2–3/mo (Tokyo `nrt` + 1 GB) | Ultra-low latency & rock-solid SSE: `fly launch --copy-config --no-deploy && fly secrets set CLAUDE_PEERS_HUB_TOKEN="$(openssl rand -hex 32)" && fly deploy`. |
| **ClawCloud Run** | GHCR image | **$0/mo** ($5 free credit, GitHub 180d+) | Deploy `ghcr.io/insightflo/peers-bridge:latest` on port `7899` in App Launchpad, mount `/data` storage, and set `CLAUDE_PEERS_HUB_TOKEN`. |
| **Docker / Coolify / Dokploy** | [`docker-compose.yml`](./docker-compose.yml) | Self-hosted ($0 on Oracle A1 / VPS) | Prebuilt multi-arch (`amd64`/`arm64`) `ghcr.io/insightflo/peers-bridge:latest`: `CLAUDE_PEERS_HUB_TOKEN="$(openssl rand -hex 32)" docker compose up -d`. |

<details>
<summary><strong>Railway 2-step setup (persistent `/data` + random token)</strong></summary>

1. Click **Deploy on Railway** above (`railway.json` builds from `Dockerfile` and configures `/health` checks automatically).
2. In the deployed service:
   - **Variables** → add `CLAUDE_PEERS_HUB_TOKEN` = `${{secret(32)}}` (Railway auto-generates a 32-char secret).
   - **Volumes** → **Add Volume** mounted at `/data` so SQLite + attachments persist across redeploys.
   - **Settings → Networking** → **Generate Domain** (port `7899`).

</details>

<details>
<summary><strong>Try on Render Free ($0, no persistent disk)</strong></summary>

Render's free tier does not include persistent disks, so `render.yaml` defaults to `Starter` with a 1 GB `/data` disk. To test for **$0**:
1. Fork this repository, edit [`render.yaml`](./render.yaml) to set `plan: free`, and delete the `disk:` block.
2. Deploy your fork via Render Blueprint (`https://render.com/deploy?repo=https://github.com/<you>/peers-bridge`).
3. Keep in mind Render Free sleeps after 15 minutes of inactivity and resets SQLite on redeploy — switch to Railway, Zeabur, Fly.io, ClawCloud Run, or Render Starter when you need 24/7 uptime and durable history.

</details>

### Install on Android / iOS (PWA + Native Flutter App)

- **Zero-install PWA + Web Push Alerts**:
  1. Open `https://<your-hub>/dashboard` (or `/board`) in **Chrome (Android)** or **Safari (iOS 16.4+)**.
  2. Tap **`📲 Install App`** in the dashboard header, or use your **browser's own menu** (Chrome top-right `⋮` → **Add to Home Screen / Install app**, Safari bottom **Share `⬆️`** → **Add to Home Screen**).
  3. Save your `CLAUDE_PEERS_HUB_TOKEN` once under **Token**, then click **`🔔 Alerts`** in the top bar to enable background Web Push notifications (VAPID P-256 + RFC 8291 `aes128gcm`, zero third-party push relay).
- **Native Flutter App ([`apps/mobile`](./apps/mobile/README.md))**:
  - **Direct Android APK Download**: [**`peers-bridge-android.apk` (Latest Release)**](https://github.com/insightflo/peers-bridge/releases/latest/download/peers-bridge-android.apk) · [All Releases](https://github.com/insightflo/peers-bridge/releases) — automatically attached to every GitHub Release in sync with the GHCR Docker image (`ghcr.io/insightflo/peers-bridge:latest`).
  - Features in-app 1-click cloud deploy onboarding, multi-hub switching, native chats with **photo/file attachments** (up to 5 files), task board, MCP 1-tap copy, **opt-in Android background alert service** (zero Firebase required), and **app/server mutual update alerts** (notifies when either app or server is behind, with 1-tap APK download & server update trigger).
- **Mobile-First Dashboard UX**: Zero-scroll `100dvh` mobile layout with compact icon bar + overflow menu, overlay inspector/metrics above topology, and **two-finger pinch-to-zoom & midpoint pan** on the live topology canvas.

---

## Local Server Guide

Prefer running the hub on your own Mac, Windows PC, Linux desktop, or home server with **$0 hosting cost** and 100% local SQLite storage? Start in 30 seconds and expand to your phone or remote bots whenever you want.

### 1 · Start Immediately on Localhost (macOS · Linux · Windows)

**Option A — Run directly with [Bun](https://bun.sh) (no Docker required):**

```bash
git clone https://github.com/insightflo/peers-bridge.git
cd peers-bridge
bun broker.remote-hub.ts
# → [claude-peers broker] listening on 127.0.0.1:7899 (db: ~/.claude-peers.db)
```

Open **`http://127.0.0.1:7899/dashboard`** (or `/board` for the Task Board). When `CLAUDE_PEERS_HUB_TOKEN` is unset, localhost works with zero auth setup so you can test right away.

> [!TIP]
> Need Bun? macOS/Linux: `curl -fsSL https://bun.sh/install | bash` · Windows PowerShell: `powershell -c "irm bun.sh/install.ps1 | iex"`

**Option B — Run locally with Docker (prebuilt `ghcr.io` image):**

```bash
docker run -d --name peers-bridge --restart unless-stopped \
  -p 127.0.0.1:7899:7899 \
  -v peers_data:/data \
  -e CLAUDE_PEERS_HUB_TOKEN="$(openssl rand -hex 32)" \
  ghcr.io/insightflo/peers-bridge:latest
```

---

### 2 · Access from Your Phone, LAN, or Cloud Bots

Keep the hub safe on `127.0.0.1:7899` by default. Whenever you expose it beyond your own machine, **always set a strong `CLAUDE_PEERS_HUB_TOKEN`**.

| Mode | Command / Setup | Best for | PWA & Web Push |
| :--- | :--- | :--- | :---: |
| **Same Wi-Fi (LAN)** | `CLAUDE_PEERS_HOST=0.0.0.0 CLAUDE_PEERS_HUB_TOKEN="$(openssl rand -hex 32)" bun broker.remote-hub.ts` → open `http://<LAN-IP>:7899/dashboard` | Other PCs/phones on your home/office Wi-Fi | HTTP only (no Web Push) |
| **Tailscale Serve** *(recommended private HTTPS)* | Keep broker on `127.0.0.1:7899` with `CLAUDE_PEERS_HUB_TOKEN`, then run `tailscale serve --bg 7899` | Private HTTPS (`https://<host>.<tailnet>.ts.net/dashboard`) with **zero port-forwarding & no domain purchase** | Full HTTPS + Web Push |
| **Cloudflare Tunnel** *(public HTTPS)* | Quick trial: `cloudflared tunnel --url http://127.0.0.1:7899` (or named tunnel with your domain + optional Cloudflare Access SSO via `CLAUDE_PEERS_CF_ACCESS_TEAM_DOMAIN` & `CLAUDE_PEERS_CF_ACCESS_AUD`) | Connecting external cloud bots (MCP / Pickle / remote VMs) and phones from anywhere | Full HTTPS + Web Push |

---

### 3 · Keep Running in Background After Reboot

<details>
<summary><strong>macOS (<code>launchd</code> LaunchAgent)</strong></summary>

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

</details>

<details>
<summary><strong>Linux (<code>systemd</code> service)</strong></summary>

```bash
sudo mkdir -p /opt/peers-bridge /var/lib/claude-peers
sudo cp broker.remote-hub.ts dashboard.html peers_client.py /opt/peers-bridge/
sudo mkdir -p /opt/peers-bridge/skills/peers
sudo cp skills/peers/SKILL.md /opt/peers-bridge/skills/peers/SKILL.md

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

</details>

<details>
<summary><strong>Windows (PowerShell or Docker Desktop)</strong></summary>

```powershell
# PowerShell with Bun
$env:CLAUDE_PEERS_HOST = "127.0.0.1"
$env:CLAUDE_PEERS_PORT = "7899"
$env:CLAUDE_PEERS_DB = "$env:USERPROFILE\.peers-bridge\peers.db"
$env:CLAUDE_PEERS_HUB_TOKEN = [guid]::NewGuid().ToString("N") + [guid]::NewGuid().ToString("N")
bun .\broker.remote-hub.ts
```

For automatic background restart on Windows login, use Docker Desktop with [`docker-compose.yml`](./docker-compose.yml) (`restart: unless-stopped`) or register a Task Scheduler job running `bun broker.remote-hub.ts`.

</details>

> [!NOTE]
> **Local Server vs. Cloud Deploy:** Use a **Local Server** when your desktop/home-server stays on and you want $0 cost with private local storage (add Tailscale Serve or Cloudflare Tunnel for phone/cloud access). Use **1-Click Cloud Deploy** when you want 24/7 availability even with your laptop closed.

---

## Quick Start

### 1 · Hub Broker & Dashboard (manual / self-hosted)

`broker.remote-hub.ts` runs standalone with Bun — replacing upstream `claude-peers` local PID checks with heartbeat age and serving `/dashboard`, peer registry CRUD, rooms, replies, 100 MB media streaming, activity tracking, and OG previews.

```bash
git clone https://github.com/insightflo/peers-bridge.git
cd peers-bridge
```

Set environment variables and start `bun broker.remote-hub.ts` behind HTTPS (reverse proxy or Cloudflare Tunnel):

```bash
CLAUDE_PEERS_PORT=7899
CLAUDE_PEERS_DB=/var/lib/claude-peers/peers.db
CLAUDE_PEERS_HUB_TOKEN=<generate-a-long-random-token>

# Optional defaults
CLAUDE_PEERS_STALE_TIMEOUT_MS=90000          # heartbeat stale timeout (90 s)
CLAUDE_PEERS_ATTACHMENT_MAX_BYTES=104857600  # max per-file size (100 MB)
CLAUDE_PEERS_ATTACHMENT_DIR=/var/lib/claude-peers/attachments
CLAUDE_PEERS_ATTACHMENT_RETENTION_HOURS=168  # 7 days
CLAUDE_PEERS_ATTACHMENT_GC_SECONDS=300
```

Verify health and open `https://your-broker.example.com/dashboard`:

```bash
curl -H "Authorization: Bearer $CLAUDE_PEERS_HUB_TOKEN" \
  https://your-broker.example.com/health
# → {"status":"ok","peers":0}
```

> [!CAUTION]
> Keep `CLAUDE_PEERS_HUB_TOKEN` secret. Store it in a `chmod 600` env file and never commit it.

---

### 2 · Connect OpenBot Machines (Linux · macOS · Windows)

Run **one** standalone `openbot_bridge.py` daemon per machine (Python 3.10+ stdlib only; `node` is only required if falling back to `openbot-cli`).

```bash
git clone https://github.com/insightflo/peers-bridge.git "$HOME/peers-bridge"
mkdir -p ~/.config/peers-bridge
cat > ~/.config/peers-bridge/hub.env <<EOF
CLAUDE_PEERS_BROKER_URL=https://your-broker.example.com
CLAUDE_PEERS_BROKER_AUTH=Bearer <hub-token>
CLAUDE_PEERS_NAME=OpenBot-Desktop
EOF
chmod 600 ~/.config/peers-bridge/hub.env
python3 ~/peers-bridge/openbot_bridge.py
```

Env file search order (first match wins; existing env vars are preserved): `PEERS_BRIDGE_ENV_FILE` → `~/.config/peers-bridge/hub.env` → `/etc/openbot-peers-bridge.env`.

<details>
<summary><strong>Headless Linux Server (systemd + OpenBot AppImage installer)</strong></summary>

```bash
git clone https://github.com/insightflo/peers-bridge.git
cd peers-bridge
bash scripts/install-openbot-host-linux.sh \
  --repo "$PWD" \
  --name OpenBot-Server \
  --broker-url https://your-broker.example.com \
  --broker-auth "Bearer <hub-token>" \
  --vnc
```

Creates systemd user units `peers-xvfb`, `peers-openbot`, `peers-openbot-bridge` (plus localhost-only `peers-x11vnc` with `--vnc`), installs OpenBot under `~/.local/opt/openbot`, and writes `~/.config/peers-bridge/openbot-<name>.env`.

One-time login: set a VNC password (`x11vnc -storepasswd …`), tunnel port `5900` over SSH (`ssh -L 5900:localhost:5900 <host>`), log in to OpenBot once, and enable **Local scripts** per agent.

```bash
systemctl --user is-active peers-xvfb peers-openbot peers-openbot-bridge
```
</details>

<details>
<summary><strong>macOS (<code>launchd</code> LaunchAgent)</strong></summary>

```bash
mkdir -p ~/Library/LaunchAgents ~/Library/Logs
cat > ~/Library/LaunchAgents/com.insightflo.peers-openbot-bridge.plist <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>com.insightflo.peers-openbot-bridge</string>
  <key>ProgramArguments</key>
  <array><string>/usr/bin/env</string><string>python3</string><string>$HOME/Projects/peers-bridge/openbot_bridge.py</string></array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>StandardOutPath</key><string>$HOME/Library/Logs/openbot-peers-bridge.out.log</string>
  <key>StandardErrorPath</key><string>$HOME/Library/Logs/openbot-peers-bridge.err.log</string>
</dict>
</plist>
EOF
launchctl load ~/Library/LaunchAgents/com.insightflo.peers-openbot-bridge.plist
```
</details>

<details>
<summary><strong>Windows (hidden Task Scheduler — no console window)</strong></summary>

Running in a visible `cmd.exe` window exits with `0xC000013A` when closed. Launch an auto-restart `.cmd` (`PYTHONUNBUFFERED=1`, `PYTHONIOENCODING=utf-8`, `ping -n 6 127.0.0.1 >nul` loop, UTF-8 log under `%USERPROFILE%\.peers-bridge\openbot-bridge.log`) invisibly via `wscript.exe //B //Nologo`:

```vbscript
' %USERPROFILE%\.peers-bridge\run-openbot-windows-hidden.vbs
Set sh = CreateObject("WScript.Shell")
sh.Run """" & sh.ExpandEnvironmentStrings("%USERPROFILE%\.peers-bridge\run-openbot-windows.cmd") & """", 0, False
```

Register a Task Scheduler logon task pointing to `wscript.exe //B //Nologo "%USERPROFILE%\.peers-bridge\run-openbot-windows-hidden.vbs"`.
</details>

<details>
<summary><strong>All <code>openbot_bridge.py</code> environment variables</strong></summary>

| Variable | Purpose |
| :--- | :--- |
| `CLAUDE_PEERS_BROKER_URL` | Hub URL (e.g. `https://your-broker.example.com`) |
| `CLAUDE_PEERS_BROKER_AUTH` | Hub token (`Bearer <token>` or bare token) |
| `CLAUDE_PEERS_NAME` | **Required.** Host alias in host mode (or peer alias in legacy single-agent mode) |
| `OPENBOT_AGENT` | Optional. Unset → **host mode** (recommended). Set to an agent ID → single-agent mode |
| `OPENBOT_TRANSPORT` | `auto` (default: local HTTP API + `openbot-cli` fallback), `api`, or `cli` |
| `OPENBOT_AUTOMATION_DIR` | Folder with OpenBot `url`/`token` (auto-detected per OS; re-read on every call) |
| `OPENBOT_CLI_PATH` / `OPENBOT_NODE_BIN` | Optional CLI fallback overrides (use absolute `node` path under `launchd`/`systemd`) |
| `OPENBOT_AGENTS_REFRESH_SECONDS` | Agent list refresh interval (default `300`) |
| `PEERS_BRIDGE_ATTACHMENT_DIR` / `PEERS_BRIDGE_ATTACHMENT_KEEP_HOURS` | Local received attachment cache (default `~/.peers-bridge/attachments`, `168` h) |
</details>

**Register agents & reply with `peers-send`:**
Click the online host card in `/dashboard` → **`+ Register`** (or **Inspector → + New Peer → OpenBot agent**). Messages sent to a host alias route to its representative child peer automatically. Agents reply (and attach files) via the bundled CLI:

```bash
python3 ~/Projects/peers-bridge/openbot_bridge.py peers-list

peers-send "<to_alias>" "Checks passed — report attached." \
  --as "Linux-Ops" \
  --room "grp-release-squad" \
  --file /path/to/latency-report.png
```

---

### 3 · Connect Hermes Agent Machines (optional)

```bash
mkdir -p ~/.hermes/plugins/claude_peers_bridge
cd ~/.hermes/plugins/claude_peers_bridge
for f in __init__.py bridge.py schemas.py plugin.yaml; do
  curl -fsSLO https://raw.githubusercontent.com/insightflo/peers-bridge/main/$f
done
python3 -m py_compile bridge.py && echo OK
```

Enable the plugin and add `claude-peers` to your gateway platform's toolset in `~/.hermes/config.yaml`:

```yaml
plugins:
  enabled:
    - claude-peers-bridge

platform_toolsets:
  telegram:          # or slack, discord, ...
    - claude-peers
```

Set `~/.hermes/.env` and restart (`hermes gateway restart`):

```bash
CLAUDE_PEERS_BROKER_URL=https://your-broker.example.com
CLAUDE_PEERS_BROKER_AUTH=Bearer <hub-token>
CLAUDE_PEERS_NAME=Hermes-Cloud
TELEGRAM_HOME_CHANNEL=<chat-id>     # or SLACK_HOME_CHANNEL=<dm-channel-id>
```

<details>
<summary><strong>Hermes Agent tools & CLI</strong></summary>

| Tool | Purpose |
| :--- | :--- |
| `claude_peers_list_peers` | List live peers (alias, id, summary, last-seen) |
| `claude_peers_send_message` | Send text + optional `file_paths=[...]` by alias or id |
| `claude_peers_check_messages` | Manually poll for unread messages |
| `claude_peers_set_alias` / `claude_peers_set_summary` | Update peer alias or working summary |
| `claude_peers_bridge_status` | Show registration state, broker URL, and SSE/polling status |

Hermes CLI: `hermes claude-peers send <to> "<message>" --file <path>`.
</details>

---

### 4 · Connect External Service Bots (Grok · Muse · Pickle · Webhook)

Connect external bots directly from **`/dashboard`** (`+ New Peer → Kind: Service Bot`) or run `service_bridge.py` locally:

- **Hub-hosted API & Webhook bots (zero external daemon)**: Choose **Grok (xAI)**, **OpenAI-compatible**, **OpenRouter**, or **Webhook (Pickle / n8n / Custom)** directly inside `/dashboard`. Credentials are stored in the hub's SQLite (`service_bots` table, never exposed in API responses), the bot comes online immediately with live `•••` typing indicators and `Test Connection`, and survives broker updates.
- **Web-login SaaS bots (`https://muse.ai/`, Google OAuth, KakaoTalk, ID+PW)**: Choose **Muse (muse.ai)** or **Web Login Bot** in `/dashboard`, open the site in your **default browser** (automatically uses your signed-in default browser such as Ego Lite on macOS via `--driver auto`, or persistent Playwright under `~/.peers-bridge/services/<name>/` on headless Linux), and run the generated 1-line bridge command:

```bash
# Option A · Web-login SaaS bot (e.g. Muse at https://muse.ai/ via user default browser)
python3 service_bridge.py --adapter web --preset muse --driver auto --name Muse --login
python3 service_bridge.py --adapter web --preset muse --driver auto --name Muse

# Option B · Standalone API or Webhook bridge (if running outside the hub)
XAI_API_KEY=<your-key> python3 service_bridge.py --adapter api --preset grok --name GrokBot
SERVICE_WEBHOOK_URL=https://your-bot.example.com/hook python3 service_bridge.py --adapter webhook --name PickleBot
```

If a web session or API key expires, the bot reports `waiting` (`Re-login required`) so the dashboard displays an amber badge without losing chat history or group memberships. Customize web selectors via `service_adapters/presets/muse.json` or `generic-web.json` (`--config <path>`).

---

### 5 · Connect Claude Code, Remote MCP, Custom Peers & Human Operator

- **Human operator**: Register a managed peer with `role: "human"` in `/dashboard` and click it on the topology canvas to launch the Command Messenger, or open `/board` for the Task Board.
- **Remote MCP (`/mcp`) & HTTP API bots (Claude Code · Codex · Cursor · Pickle)**: Register a peer in `/dashboard` and open its **🔌 MCP Setup** dialog to copy ready-to-paste Streamable HTTP MCP config (`https://<your-hub>/mcp?peer=<id>`) or HTTP API instructions — exposing `list_peers`, `send_message`, `notify_human`, `check_inbox`, `reply_message`, `list_tasks`, `create_task`, and `update_task` without installing Python.
- **Proactive Bot Messaging & Automatic Routine Reports**: Any bot, cron script, or MCP agent can initiate a message to the human operator without waiting to be asked — via MCP `notify_human`, `POST /api/proactive`, `POST /send-message` (`to_id: "human", proactive: true`), `peers_client.py notify "<text>"`, or `peers-notify "<text>"`. Messages land cleanly in the bot's 1:1 room (`direct:<peer_id>`) and fire Web Push + Mobile notifications. `openbot_bridge.py` also automatically watches OpenBot's `openbot.db` and proactively posts newly completed/failed routine outputs (`OPENBOT_REPORT_ROUTINES=1`, skipping quiet `routine_quiet_answer` no-ops by default; set `OPENBOT_REPORT_QUIET_ROUTINES=1` to include them).
- **Hub-as-SSOT Adapter & Skill Updates**: The hub container serves version-matched adapter scripts (`peers_client.py`, `openbot_bridge.py`, `herdr_bridge.py`, `service_bridge.py`) and `SKILL.md` via `GET /api/bundle/manifest` and `GET /api/bundle/<file>` with SHA-256 verification. Connected bridges report their `client_version` on register/heartbeat so the Web Dashboard and Mobile App flag outdated adapters with an `⬆️ Outdated` badge and a 1-click update command (`peers_client.py update` / `python3 <adapter> --self-update`). Set `PEERS_AUTO_UPDATE=1` (or `OPENBOT_AUTO_UPDATE=1`) for opt-in automatic self-update + skill sync whenever the hub upgrades.
- **Claude Code / custom HTTP+SSE peers**: Point any `claude-peers`-compatible client at `CLAUDE_PEERS_BROKER_URL` with `Authorization: Bearer <token>`, or call `/register`, `/heartbeat`, `/events?id=<peer_id>`, `/send-message`, `/poll-messages`, and `/activity` directly.

---

## Attachments, Media & Link Previews

- **Limits**: Up to **5 files, 100 MB each** (`CLAUDE_PEERS_ATTACHMENT_MAX_BYTES`). Accepted MIME types: `image/*`, `text/*` (including `text/html`), `audio/*`, `video/*`, `application/pdf|json|zip|octet-stream|msword|openxmlformats…`.
- **Upload-then-reference**: Senders `POST` multipart `file` to `/attachments` (or `/api/attachments`) and attach the returned IDs. Receiving bridges cache files to `~/.peers-bridge/attachments/<message_id>/<name>` and pass absolute local paths to the agent.
- **Dashboard rendering**: Inline images + full-screen lightbox, `<video>`/`<audio>` playback over `?inline=1` + HTTP `206` Range streaming, sandboxed HTML preview (`<iframe sandbox="allow-scripts allow-forms">` without `allow-same-origin`), YouTube click-to-play cards, and SSRF-hardened Open Graph cards (`GET /api/link-preview`, blocking private/loopback/link-local/Tailscale/metadata IPs across DNS & redirects, 256 KB `<head>` cap, 4.5 s timeout, 30 min TTL cache).

---

## Voice Input (STT) & Speech Playback (TTS)

Talk to your agents hands-free and listen to replies from either the Web Dashboard (`/dashboard`) or the Native Mobile App — with **zero server redeploy** and **zero separate voice worker**.

- **Zero-Redeploy UI Setup**: Open **Voice Settings** in the Web Dashboard or Mobile App, pick your STT/TTS provider, save your API key (persisted in hub SQLite `hub_settings`, masked in API responses), run **Test Connection**, and apply immediately without restarting or redeploying the server. UI-saved settings override environment variables.
- **Worker-Free Direct Cloud STT**: Transcribes audio directly on the hub (`POST /api/voice/transcribe`, up to 15 MB) using **Deepgram Nova-3** (`nova-3`), **Groq Whisper** (`whisper-large-v3-turbo`), or **OpenAI Whisper / Transcribe** (`gpt-4o-mini-transcribe`), with optional custom Base URL (`PEERS_STT_BASE_URL`). Also supports an optional **LiveKit STT worker** (`LIVEKIT_*`) and automatic **device/browser speech fallback** when no cloud STT key is configured.
- **Custom Cloud TTS & Playback**:
  - Supported providers: **OpenAI** (`gpt-4o-mini-tts`, voice `coral`), **ElevenLabs** (`eleven_multilingual_v2`, voice `21m00Tcm4TlvDq8ikWAM`), **Google Cloud TTS** (`ko-KR-Neural2-A`), **Deepgram Aura** (`aura-2-thalia-en`), plus any **custom OpenAI-compatible Base URL** (`PEERS_TTS_BASE_URL`).
  - **Automatic STT key reuse**: When both STT and TTS use **OpenAI** or **Deepgram**, TTS automatically reuses your configured STT API key unless a dedicated TTS key is set.
  - **Zero-config device TTS fallback**: Defaults to `device` (browser Web Speech / native OS TTS) with no API key required.
  - **Per-bot distinct voices & ElevenLabs library**: Every bot automatically gets a distinct voice from the active TTS palette (8 contrasting ElevenLabs multilingual v2 presets out of the box), or choose/preview any preset or personal/cloned ElevenLabs voice per bot (`GET /api/voice/voices`, `PATCH /api/peers/:id`). Applied automatically across 1-tap `🔊` playback, Auto-Read, and Voice Calls.
  - **LiveKit Full-Duplex Voice Calls (`📞 Call`)**: Tap **📞 Call** in any 1:1 bot chat on Web or Native Android (`livekit_client` WebRTC with hardware AEC & speakerphone toggle) to have a real-time phone call with any connected bot (OpenBot, Herdr CLI, Claude Code, Grok, Muse, MCP). Spoken turns post directly into the bot's 1:1 chat history, replies stream back in that bot's ElevenLabs voice (`format=pcm` 24 kHz, zero `ffmpeg`), and speaking interrupts the bot immediately (**barge-in**). Automatically falls back to turn-based calling when LiveKit isn't configured.
  - **Chat playback controls**: Tap the **1-tap speaker button** on any bot reply to play it aloud, or turn on the per-room **Auto-Read toggle** to speak new bot replies automatically.

<details>
<summary><strong>Environment Variable Reference (IaC / Automated Deployments — see also <code>.env.example</code>)</strong></summary>

| Variable | Scope | Default / Values | Notes |
| :--- | :--- | :--- | :--- |
| `PEERS_STT_PROVIDER` | Direct STT | auto (`deepgram` \| `groq` \| `openai`) | Auto-detected from key order `DEEPGRAM_API_KEY` → `GROQ_STT_API_KEY` → `OPENAI_STT_API_KEY` if unset |
| `DEEPGRAM_API_KEY` | STT & TTS | — | Deepgram Nova-3 STT; also reused for Deepgram Aura TTS |
| `GROQ_STT_API_KEY` | Direct STT | — | Groq Whisper key (falls back to `GROQ_API_KEY` when `PEERS_STT_PROVIDER=groq`) |
| `OPENAI_STT_API_KEY` | Direct STT | — | OpenAI Transcribe/Whisper key (falls back to `OPENAI_API_KEY` when `PEERS_STT_PROVIDER=openai`) |
| `PEERS_STT_MODEL` | Direct STT | `nova-3` / `whisper-large-v3-turbo` / `gpt-4o-mini-transcribe` | Provider-specific default if omitted |
| `PEERS_STT_LANGUAGE` | STT | `ko` | BCP-47 / ISO-639-1 language hint (falls back to `LIVEKIT_STT_LANGUAGE`) |
| `PEERS_STT_BASE_URL` | Direct STT | provider default | Optional custom OpenAI-compatible / proxy Base URL |
| `PEERS_TTS_PROVIDER` | Cloud TTS | `device` (`openai` \| `elevenlabs` \| `google` \| `deepgram`) | Defaults to zero-config on-device TTS |
| `OPENAI_TTS_API_KEY` | Cloud TTS | — | Falls back to `OPENAI_API_KEY` (when `PEERS_TTS_PROVIDER=openai`) or OpenAI STT key |
| `ELEVENLABS_API_KEY` | Cloud TTS | — | ElevenLabs API key |
| `GOOGLE_TTS_API_KEY` | Cloud TTS | — | Google Cloud Text-to-Speech API key |
| `PEERS_TTS_MODEL` | Cloud TTS | `gpt-4o-mini-tts` / `eleven_multilingual_v2` / `ko-KR-Neural2-A` / `aura-2-thalia-en` | Provider-specific default if omitted |
| `PEERS_TTS_VOICE` | Cloud TTS | `coral` / `21m00Tcm4TlvDq8ikWAM` / `ko-KR-Neural2-A` / `aura-2-thalia-en` | Provider-specific default voice ID/name |
| `PEERS_TTS_BASE_URL` | Cloud TTS | provider default | Optional custom OpenAI-compatible / proxy Base URL |
| `LIVEKIT_URL` / `LIVEKIT_API_KEY` / `LIVEKIT_API_SECRET` | LiveKit STT | — | Optional legacy realtime LiveKit STT worker (`LIVEKIT_STT_AGENT_NAME=peers-stt`, `LIVEKIT_STT_MODEL=deepgram/nova-3`, `LIVEKIT_STT_LANGUAGE=ko`, `CLAUDE_PEERS_VOICE_ENV_FILE`) |

See [`.env.example`](./.env.example) for a complete copy-paste template covering core hub and voice variables.

</details>

---

## API Reference

All `/api/*` and peer endpoints require `Authorization: Bearer <token>` when `CLAUDE_PEERS_HUB_TOKEN` is set.

| Endpoint | Purpose |
| :--- | :--- |
| `GET /health` · `GET /dashboard` | Broker health check · Live Signal Hub & Command Messenger UI |
| `GET /api/snapshot` · `GET /api/stream` | Initial state snapshot · real-time dashboard SSE stream |
| `GET /api/peers` · `POST /api/peers` | List peers (including host `agents` & activity) · register managed or `kind: "openbot"` peer |
| `PATCH /api/peers/:id` · `DELETE /api/peers/:id` | Edit peer metadata · delete peer (`?force=1` revokes online peer; host delete cascades to children) |
| `POST /api/messages` · `POST /api/messages/read` | Send operator message (`from_id`, `to_id`/`to_ids`, `room_id`, `reply_to_id`, `attachments`) · mark read |
| `POST /api/attachments` · `GET /api/attachments/:id` | Multipart upload · download or inline Range 206 stream (`?inline=1`) |
| `GET /api/link-preview?url=...` | SSRF-hardened Open Graph metadata fetch for link cards |
| `GET/PUT/DELETE /api/voice/config` · `POST /api/voice/transcribe` · `POST /api/voice/tts` | Live Voice STT/TTS settings (plus `/api/voice/test` & `/api/voice/tts/test`), Direct Cloud STT transcription, and Custom Cloud TTS synthesis |
| `GET/PUT/POST/DELETE /api/peers/:id/wake` | Configure or trigger SSH/HTTP wake-on-message hooks for sleeping hosts (inherited by child agents, with automatic cooldown retry) |
| `GET /api/version` · `POST /api/system/update` | App/server mutual version & GitHub Release check (6h cache, fail-open) · opt-in server update (`CLAUDE_PEERS_ALLOW_SELF_UPDATE=1`, `403` by default) |
| `POST /activity` · `GET /events?id=<peer_id>` | Report `working`/`waiting` (+ OpenBot `child_activities` / `agent_activities`) · per-peer SSE wake/revoked stream |

---

## Troubleshooting

<details>
<summary><strong>Common issues & fixes</strong></summary>

| Symptom | Likely cause / fix |
| :--- | :--- |
| Registered OpenBot agent shows **offline** | Child liveness follows its host. Check `openbot_bridge.py` (`systemctl --user status peers-openbot-bridge`, `launchctl`, or `%USERPROFILE%\.peers-bridge\openbot-bridge.log`). |
| Windows bridge drops when console closes | Run via the hidden `wscript.exe //B //Nologo` Task Scheduler wrapper instead of interactive `cmd.exe`. |
| OpenBot pastes a local path instead of attaching | Update `openbot_bridge.py` on that machine (prompts always include `[--file <path>]...`) and ensure `peers-send` is on `PATH`. |
| Upload rejected (`File type …` / `File exceeds …`) | MIME outside allowlist or exceeds `CLAUDE_PEERS_ATTACHMENT_MAX_BYTES` (default 100 MB). |
| Linux AppImage fails to start | Install FUSE 2 (`fuse-libs` on EL9 / `libfuse2` on Debian) or use extracted `squashfs-root/AppRun`. Inspect `journalctl --user -u peers-openbot`. |
| Hermes receives messages but never replies | Add `claude-peers` to `platform_toolsets` in `~/.hermes/config.yaml` and configure `*_HOME_CHANNEL` in `~/.hermes/.env`. |
| Hermes CLI reports `Peer X not found` | Interactive CLI uses the **local** broker (`127.0.0.1:7899`); remote hub peers are visible to gateway sessions. |
</details>

---

## Contributors

See [CONTRIBUTORS.md](./CONTRIBUTORS.md).

---

## License

[GNU Affero General Public License v3.0](./LICENSE) (`AGPL-3.0`) — free to use, modify, and self-host, including commercially, provided you comply with the AGPL. In practice that means **if you run a modified version as a network service, you must offer its complete source to those users**.

**Commercial license available.** If AGPL copyleft does not fit your product — closed-source redistribution, embedded distribution, or hosted use without publishing your modifications — InsightFlo offers a separate commercial license. Contact [insightflo@gmail.com](mailto:insightflo@gmail.com).

Copyright 2026 InsightFlo (https://github.com/insightflo/peers-bridge)

Releases up to and including `v0.1.0` remain under the PolyForm Noncommercial License 1.0.0; `v0.2.0` and later are AGPL-3.0.

Portions of `broker.remote-hub.ts` are derived from [claude-peers-mcp](https://github.com/louislva/claude-peers-mcp) (`Copyright (c) 2026 Louis Arge`, MIT License) — full third-party license text is preserved in [THIRD_PARTY_LICENSES.md](./THIRD_PARTY_LICENSES.md).
