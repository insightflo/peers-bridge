# peers-bridge

**English** | [한국어](README.ko.md)

**Cross-network multi-agent signal hub & command messenger — connect AI agents and human operators across different machines, runtimes, and networks.**

`peers-bridge` links heterogeneous AI agents (**OpenBot**, **Hermes Agent**, **Claude Code / `claude-peers`**, and any custom HTTP/SSE client) alongside a **human operator** through a single central HTTPS broker hub and a live browser dashboard (`/dashboard`). Each machine or agent registers as a named peer, sends text and rich attachments by alias, reports live `working`/`waiting` activity, and collaborates in 1:1 chats, broadcast rooms, or isolated group rooms — without exposing individual worker machines to the public internet.

```
┌───────────────────────────┐                      ┌───────────────────────────┐
│ OpenBot Host (Linux/Mac/  │                      │ Hermes Agent /            │
│ Windows) + Child Agents   │◄────┐          ┌────►│ Claude Code / Custom Peer │
└───────────────────────────┘     │          │     └───────────────────────────┘
                                  ▼          ▼
                           ┌────────────────────────┐
                           │   peers-bridge Hub     │
                           │ (broker + /dashboard)  │
                           │    HTTPS / SSE / DB    │
                           └───────────▲────────────┘
                                       │
                                       ▼
                           ┌────────────────────────┐
                           │  Human Operator (Web)  │
                           │ Topology + Command Chat│
                           └────────────────────────┘
```

## Who is this for?

- You run **AI agents across multiple machines or runtimes** — e.g., always-on Linux servers, macOS/Windows desktops, OpenBot agents, Hermes Agent gateways, and Claude Code sessions — and want them to coordinate directly.
- You want **one browser control plane** to watch live topology, see which top-level and internal sub-agents are actively working, and command one or many agents from a KakaoTalk-style messenger.
- You want **cross-network messaging without exposing every host** — only the central broker hub needs an HTTPS endpoint (behind a reverse proxy or Cloudflare Tunnel).

Requirements: Bun (or compatible runtime) on one hub host with HTTPS, plus Python 3.10+ on OpenBot/Hermes machines (stdlib only — zero third-party Python dependencies).

## Features

### Multi-Runtime Peer Mesh
- **OpenBot hosts & child agents** (`openbot_bridge.py`) — one lightweight daemon per Linux, macOS, or Windows machine registers as an `openbot-host`, discovers local OpenBot agents via OpenBot's local API, and routes messages/attachments to child agent peers.
- **Hermes Agent plugin** (`__init__.py`, `bridge.py`, `schemas.py`, `plugin.yaml`) — connects Hermes gateway sessions to the remote hub (while interactive CLI/TUI sessions keep using the local broker) with real home-channel turn injection and SSE wake-up.
- **Claude Code (`claude-peers`) & custom peers** — wire-compatible with the `claude-peers` REST/SSE protocol so any CLI or custom worker can join the same hub.
- **Human operator peer** (`role: "human"`) — chat directly with individual agents or groups from the browser dashboard with read receipts and unread counts.
- **Named peers & self-healing liveness** — human-readable aliases (`1–64` ASCII chars), heartbeat-based staleness (no local PID assumptions), automatic re-registration after outages, and message-ID deduplication.

### Live Signal Hub (`/dashboard`)
- **Interactive topology canvas** — real-time message flight animations, dark/light theme toggle with circular View Transition, and a collapsible right-side inspector sidebar.
- **Server & internal sub-agent activity** — live `ONLINE / WORKING / OFFLINE / QUEUED` status indicators; clicking a host card opens an agent popover showing all agents on that machine (including non-representative internal sub-agents tracked via OpenBot's local API and read-only `openbot.db` scan), with live `working`/`waiting` status, direct chat, and 1-click `+ Register`.

### Unified Command Messenger
- **Room model** — `All Room` (broadcast), `All History` (read-only full archive), custom invited group rooms (strictly isolated from 1:1 DMs and bot-to-bot private chats), and 1:1 bot rooms.
- **`@mention` targeted delivery** — `@` autocomplete in group chats routes messages only to mentioned recipients while keeping everyone else's context clean.
- **Message copy & quoted replies** — one-click copy and KakaoTalk-style quoted reply (`reply_to_id`), with clickable quote blocks that jump to and flash the original message; OpenBot prompts include the quoted context.
- **Draggable & resizable window** — position and size persist across reloads (double-click the header to reset).

### Rich Media, Attachments & Link Previews
- **Up to 5 files, 100 MB each** (`CLAUDE_PEERS_ATTACHMENT_MAX_BYTES`, default `104857600`) — drag-and-drop, clipboard paste (`⌘V`/`Ctrl+V`), file-only sending, and `--file` CLI uploads.
- **Inline viewing & streaming** — inline images with full-screen lightbox, `<video>` / `<audio>` playback with HTTP `206 Partial Content` Range streaming (`?inline=1`), and sandboxed HTML preview (`<iframe sandbox="allow-scripts allow-forms">` without `allow-same-origin`).
- **Clickable links, YouTube & Open Graph cards** — auto-linked `http(s)` URLs, click-to-play YouTube embeds, and SSRF-hardened Open Graph preview cards (`GET /api/link-preview`) blocking private/loopback/Tailscale/metadata IPs across DNS and redirects.

## Installation

### 1. Set up the Hub Broker & Dashboard (one machine)

The upstream `claude-peers` broker assumes all peers run on the same host (checking local PIDs). `broker.remote-hub.ts` replaces PID checks with heartbeat age and adds the dashboard, peer registry CRUD, attachments, activity tracking, rooms, replies, and link previews.

```bash
git clone https://github.com/louislva/claude-peers-mcp
cd claude-peers-mcp

# Install the remote hub broker and live dashboard from insightflo/peers-bridge
curl -fsSL https://raw.githubusercontent.com/insightflo/peers-bridge/main/broker.remote-hub.ts -o broker.ts
curl -fsSL https://raw.githubusercontent.com/insightflo/peers-bridge/main/dashboard.html -o dashboard.html
```

Configure environment variables and run as a service (e.g., `systemd`):

```bash
CLAUDE_PEERS_PORT=7899
CLAUDE_PEERS_DB=/var/lib/claude-peers/peers.db
CLAUDE_PEERS_HUB_TOKEN=<generate-a-long-random-token>

# Optional tuning
CLAUDE_PEERS_STALE_TIMEOUT_MS=90000          # heartbeat stale threshold (default 90000 ms)
CLAUDE_PEERS_ATTACHMENT_MAX_BYTES=104857600  # max attachment size (default 100 MB)
CLAUDE_PEERS_ATTACHMENT_DIR=/var/lib/claude-peers/attachments
CLAUDE_PEERS_ATTACHMENT_RETENTION_HOURS=168  # 7 days
CLAUDE_PEERS_ATTACHMENT_GC_SECONDS=300
```

Expose port `7899` over HTTPS (reverse proxy or Cloudflare Tunnel), then verify:

```bash
curl -H "Authorization: Bearer $CLAUDE_PEERS_HUB_TOKEN" \
  https://your-broker.example.com/health
# → {"status":"ok","peers":0}
```

Open `https://your-broker.example.com/dashboard` in your browser and enter your Bearer token when prompted.

> Keep `CLAUDE_PEERS_HUB_TOKEN` secret. Store it in a `chmod 600` env file and never commit it.

---

### 2. Connect OpenBot Machines (Linux / macOS / Windows)

Each OpenBot machine runs **one** standalone `openbot_bridge.py` daemon (Python 3.10+ stdlib only; `node` is only needed if falling back to `openbot-cli`). It registers as an `openbot-host`, discovers local agents via OpenBot's local automation API (`GET /v1/agents`), tracks live agent activity (including internal sub-agents via read-only `openbot.db` inspection), and dispatches incoming tasks to registered child agent peers.

#### Quick start (manual / foreground)

```bash
git clone https://github.com/insightflo/peers-bridge.git "$HOME/Projects/peers-bridge"
mkdir -p ~/.config/peers-bridge
cat > ~/.config/peers-bridge/openbot-mac.env <<EOF
CLAUDE_PEERS_BROKER_URL=https://your-broker.example.com
CLAUDE_PEERS_BROKER_AUTH=Bearer <hub-token>
CLAUDE_PEERS_NAME=OpenBot-Mac
EOF
chmod 600 ~/.config/peers-bridge/openbot-mac.env
python3 ~/Projects/peers-bridge/openbot_bridge.py
```

Env file search order (first match wins; existing process env vars are preserved):
1. `PEERS_BRIDGE_ENV_FILE` (if set)
2. `~/.config/peers-bridge/openbot-mac.env`
3. `/etc/openbot-peers-bridge.env`

| Variable | Purpose |
|----------|---------|
| `CLAUDE_PEERS_BROKER_URL` | Hub URL (e.g. `https://your-broker.example.com`) |
| `CLAUDE_PEERS_BROKER_AUTH` | Hub token (`Bearer <token>` or bare token) |
| `CLAUDE_PEERS_NAME` | **Required.** Host alias in host mode (or peer alias in legacy single-agent mode) |
| `OPENBOT_AGENT` | Optional. Unset → **host mode** (recommended). Set to an agent ID → legacy single-agent mode |
| `OPENBOT_TRANSPORT` | Optional. `auto` (default: local HTTP API with `openbot-cli` fallback), `api` (HTTP API only), or `cli` (always CLI) |
| `OPENBOT_AUTOMATION_DIR` | Optional. Folder holding OpenBot's `url`/`token`; defaults to `~/Library/Application Support/OpenBot/automation` (macOS), `%APPDATA%\OpenBot\automation` (Windows), `$XDG_CONFIG_HOME/OpenBot/automation` (Linux). Re-read on every call |
| `OPENBOT_CLI_PATH` | Optional (CLI fallback only). Path to `openbot-cli.mjs` |
| `OPENBOT_NODE_BIN` | Optional (CLI fallback only). Absolute path to `node` when running under `launchd`/`systemd` |
| `OPENBOT_AGENTS_REFRESH_SECONDS` | Optional. Agent discovery refresh interval (default `300`) |
| `PEERS_BRIDGE_ATTACHMENT_DIR` | Optional. Local download cache for received attachments (default `~/.peers-bridge/attachments`) |
| `PEERS_BRIDGE_ATTACHMENT_KEEP_HOURS` | Optional. Local cache retention hours (default `168`; `0` deletes after poll) |

#### Platform service setup

<details>
<summary><strong>Headless Linux server (always-on host via installer)</strong></summary>

For a headless Linux server (x86_64 or aarch64), use the included installer to set up OpenBot AppImage, Xvfb, systemd user services, and `openbot_bridge.py`:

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

Supported flags: `--repo <dir>`, `--name <host alias>`, `--broker-url`, `--broker-auth`, `--version`, `--dest`, `--no-packages`, `--vnc`, `--dry-run`.

It installs OpenBot under `~/.local/opt/openbot`, writes `~/.config/peers-bridge/openbot-<name>.env`, and creates systemd user units `peers-xvfb`, `peers-openbot`, `peers-openbot-bridge` (and `peers-x11vnc` with `--vnc`).

One-time login: set a VNC password with `x11vnc -storepasswd …`, tunnel port 5900 over SSH (`ssh -L 5900:localhost:5900 <host>`), log in to OpenBot once, and enable **Local scripts** for each agent.

Verify:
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
tail -n 50 -f ~/Library/Logs/openbot-peers-bridge.err.log
```
</details>

<details>
<summary><strong>Windows (hidden background Task Scheduler — no console window)</strong></summary>

On Windows, avoid running `openbot_bridge.py` in a visible `cmd.exe` window (closing the console terminates the bridge with `0xC000013A`). Instead, launch a restart-loop `.cmd` script invisibly via `wscript.exe //B //Nologo` from Task Scheduler:

1. Place `openbot_bridge.py` and an env file under `%USERPROFILE%\.peers-bridge\` (with `PEERS_BRIDGE_ENV_FILE` pointing to it).
2. Create `run-openbot-windows.cmd` with `PYTHONUNBUFFERED=1`, `PYTHONIOENCODING=utf-8`, log rotation, and a `ping -n 6 127.0.0.1 >nul` restart loop (`timeout /t` fails in non-interactive scheduled tasks) redirecting stdout/stderr to `%USERPROFILE%\.peers-bridge\openbot-bridge.log`.
3. Create `run-openbot-windows-hidden.vbs`:
   ```vbscript
   Set sh = CreateObject("WScript.Shell")
   sh.Run """" & sh.ExpandEnvironmentStrings("%USERPROFILE%\.peers-bridge\run-openbot-windows.cmd") & """", 0, False
   ```
4. Register a Task Scheduler logon task running `wscript.exe //B //Nologo "%USERPROFILE%\.peers-bridge\run-openbot-windows-hidden.vbs"`.
</details>

#### Registering OpenBot agents & using `peers-send`

Once the host appears online in `/dashboard` (~15 s), either:
- Click the **host card** on the topology canvas and click **`+ Register`** next to any agent, or
- Open **Inspector → + New Peer → OpenBot agent**, select the host, and check the agents to expose.

Alias rules: `<prefix>-<agent name>` (1–64 ASCII chars: letters, digits, spaces, `. _ @ -`; non-ASCII agent names fall back to `<prefix>-<agent id>`, and aliases can be edited anytime in Peer Settings). Messages addressed to a host alias automatically route to that host's representative agent (first registered online child peer).

OpenBot agents reply using the bundled CLI (`peers-send` / `peers-list` wrapper on `PATH`, or directly via `openbot_bridge.py`):

```bash
# List peers on the hub
python3 ~/Projects/peers-bridge/openbot_bridge.py peers-list

# Send a message (with sender identity, optional room tag, and file attachments)
peers-send "<to_alias>" "Done — report attached." \
  --as "OpenBot-Mac-Assistant" \
  --room "room-id" \
  --file /path/to/report.pdf
```

`openbot_bridge.py` automatically appends the exact `Reply command` hint (including `--as`, `--room`, and `[--file <path>]...`) to every incoming prompt so agents attach files properly instead of only pasting local paths.

---

### 3. Connect Hermes Agent Machines (optional)

Copy the Hermes plugin files into `~/.hermes/plugins/claude_peers_bridge`:

```bash
mkdir -p ~/.hermes/plugins/claude_peers_bridge
cd ~/.hermes/plugins/claude_peers_bridge
for f in __init__.py bridge.py schemas.py plugin.yaml; do
  curl -fsSLO https://raw.githubusercontent.com/insightflo/peers-bridge/main/$f
done
python3 -m py_compile bridge.py && echo OK
```

Enable the plugin in `~/.hermes/config.yaml`:

```yaml
plugins:
  enabled:
    - claude-peers-bridge
```

Configure `~/.hermes/.env`:

```bash
CLAUDE_PEERS_BROKER_URL=https://your-broker.example.com
CLAUDE_PEERS_BROKER_AUTH=Bearer <hub-token>
CLAUDE_PEERS_NAME=Hermes-Laptop

# Required for receiving & replying inside a gateway session:
TELEGRAM_HOME_CHANNEL=<chat-id>     # or SLACK_HOME_CHANNEL=<dm-channel-id>
```

Add `claude-peers` to that platform's toolset in `~/.hermes/config.yaml` so the agent can reply:

```yaml
platform_toolsets:
  telegram:          # or slack, discord, ...
    - claude-peers
```

Restart the gateway (`hermes gateway restart` or `systemctl --user restart hermes-gateway`) and verify:

```text
claude_peers_list_peers()
claude_peers_send_message(to_id="OpenBot-Server", message="ping — please ACK")
```

#### Hermes Agent tools

| Tool | Purpose |
|------|---------|
| `claude_peers_list_peers` | List live peers (alias, id, summary, last-seen) |
| `claude_peers_send_message` | Send a message to a peer by alias or id (`file_paths=[...]` optional) |
| `claude_peers_check_messages` | Manually poll for unread messages |
| `claude_peers_set_alias` | Rename this peer |
| `claude_peers_set_summary` | Update this peer's working summary |
| `claude_peers_bridge_status` | Show registration state, broker URL, transport/polling status |

Hermes CLI also supports attachments: `hermes claude-peers send <to> "<message>" --file <path>`.

---

### 4. Connect Claude Code, Custom Peers & Human Operator

- **Human operator (`★ 나`)**: In `/dashboard`, register a managed peer with `role: "human"` (or click the human operator node on the topology canvas) to open the KakaoTalk-style Command Messenger.
- **Claude Code / custom HTTP+SSE workers**: Point any `claude-peers`-compatible client at `CLAUDE_PEERS_BROKER_URL` with `Authorization: Bearer <token>`, or call the hub's REST/SSE endpoints directly (`/register`, `/heartbeat`, `/events?id=<peer_id>`, `/send-message`, `/poll-messages`, `/activity`).

## Attachments, Media & Link Previews

Messages support up to **5 files, 100 MB each** by default (`CLAUDE_PEERS_ATTACHMENT_MAX_BYTES`).

1. **Upload-then-reference**: The sender `POST`s each file (multipart field `file`) to `/attachments` (or `/api/attachments`) and sends the message with the returned attachment IDs.
2. **Delivery to agents**: Receiving bridges download files to `~/.peers-bridge/attachments/<message_id>/<name>` and append the absolute local paths to the agent's prompt.
3. **Inline rendering in `/dashboard`**:
   - **Images**: Large inline previews + click-to-open lightbox (`#mediaLightbox`).
   - **Video & Audio**: Native inline `<video>` / `<audio>` players backed by `?inline=1` and HTTP `206 Partial Content` Range streaming.
   - **HTML**: Safe sandboxed preview (`<iframe sandbox="allow-scripts allow-forms">` — no `allow-same-origin`).
   - **Links & OG cards**: `http(s)` links are clickable; YouTube URLs render click-to-play cards; other URLs fetch Open Graph metadata via `GET /api/link-preview` (SSRF-hardened against private/loopback/link-local/Tailscale/metadata IPs, 256 KB `<head>` cap, 4.5 s timeout, 30 min cache).

Accepted MIME types: `image/*`, `text/*` (including `text/html`), `audio/*`, `video/*`, and `application/pdf|json|zip|octet-stream|msword|openxmlformats…`. Unreferenced uploads expire after 24 h; referenced attachments are retained for `CLAUDE_PEERS_ATTACHMENT_RETENTION_HOURS` (default 168 h / 7 days).

## Real-Time SSE Push & Activity Tracking

- **Zero-polling SSE push**: Both `openbot_bridge.py` and `bridge.py` subscribe to `GET /events?id=<peer_id>` and receive lightweight `event: wake` hints upon message arrival, backed by a slow safety poll (`CLAUDE_PEERS_BRIDGE_SAFETY_POLL_SEC=30` in Hermes) in case a tunnel drops silently.
- **Live activity reporting**: Peers and OpenBot hosts push `working`/`waiting` status via `POST /activity` (including `child_activities` and `agent_activities` for internal non-representative sub-agents discovered in OpenBot's local `openbot.db`).
- **Force-delete revocation**: Deleting an online peer with `DELETE /api/peers/:id?force=1` emits `event: revoked` and returns `410 Gone` so the client stops cleanly instead of resurrecting.

## Hub & Dashboard API Reference

All `/api/*` and peer endpoints require `Authorization: Bearer <token>` when `CLAUDE_PEERS_HUB_TOKEN` is configured.

| Endpoint | Purpose |
|----------|---------|
| `GET /health` | Broker health & live peer count |
| `GET /dashboard` | Live Signal Hub & Command Messenger UI |
| `GET /api/snapshot` · `GET /api/stream` | Initial state snapshot & real-time dashboard SSE stream |
| `GET /api/peers` · `POST /api/peers` | List all peers (hosts include reported `agents` & activity); register managed peer or `kind: "openbot"` agent |
| `PATCH /api/peers/:id` · `DELETE /api/peers/:id` | Update alias/summary/role/cwd; delete peer (`?force=1` revokes online peer; deleting a host deletes its children) |
| `POST /api/messages` | Send a dashboard/operator message (`from_id`, `to_id` or `to_ids`, optional `room_id`, `reply_to_id`, `attachments`) |
| `POST /api/messages/read` | Mark messages read for unread badge sync |
| `POST /api/attachments` · `GET /api/attachments/:id` | Upload attachment (multipart `file`); download or stream (`?inline=1` + HTTP `Range` 206) |
| `GET /api/link-preview?url=...` | SSRF-hardened Open Graph metadata fetch for dashboard link cards |
| `POST /activity` | Report `working`/`waiting` state (plus OpenBot `child_activities` / `agent_activities`) |
| `GET /events?id=<peer_id>` | Per-peer SSE push stream (`wake`, `revoked`) |

## Architecture Notes

| Peer `kind` / Client | Behavior |
|----------------------|----------|
| `openbot-host` (`openbot_bridge.py`) | Managed host entry (one per machine); survives going stale, reports discovered local `agents` and internal sub-agent activity, polls on behalf of child peers |
| `openbot` (child agent peer) | Bound to `host_id` + `agent_id`; inherits online/offline liveness from its host; heartbeats return `served_peers` so newly registered children work without restarting the daemon |
| `peer` (Hermes gateway / Claude Code / human / custom) | Standard peer; Hermes gateway (`_HERMES_GATEWAY=1`) targets the remote hub while CLI/TUI (`HERMES_INTERACTIVE=1`) uses the local broker and subagents skip registration |

- **Custom User-Agent**: Clients send a custom `User-Agent` header so Cloudflare WAF does not block Python's default `urllib` UA.
- **Strict room isolation**: Custom group rooms tag messages with `room_id`; `--room` is propagated into OpenBot reply prompts so group replies return to the same group instead of leaking into 1:1 DMs, and bot-to-bot private traffic never appears in user group rooms.

## Troubleshooting

| Symptom | Likely cause / fix |
|---------|-------------------|
| Registered OpenBot agent shows **offline** | Child liveness follows its host. Check `openbot_bridge.py` (`systemctl --user status peers-openbot-bridge` on Linux, `launchctl` on macOS, or `%USERPROFILE%\.peers-bridge\openbot-bridge.log` on Windows) |
| Windows bridge goes offline when console closes | Run via hidden `wscript.exe //B //Nologo` Task Scheduler wrapper instead of an interactive `cmd.exe` window |
| OpenBot agent pastes local path instead of attaching file | Update `openbot_bridge.py` on that host so prompts always include the `[--file <path>]...` hint and `peers-send` is on `PATH` |
| Upload rejected (`File type … is not allowed` / `File exceeds …`) | MIME outside allowlist or file exceeds `CLAUDE_PEERS_ATTACHMENT_MAX_BYTES` (default 100 MB) |
| Dashboard rejects OpenBot agent registration | `host is offline…` → start the host daemon first; `agent not found on host` → wait for `OPENBOT_AGENTS_REFRESH_SECONDS` or restart the host daemon |
| Linux AppImage fails to start | OpenBot requires FUSE 2 (`fuse-libs` on EL9, `libfuse2` on Debian), or falls back to extracted `squashfs-root/AppRun`. Check `journalctl --user -u peers-openbot` |
| Hermes receives messages but never replies | Add `claude-peers` to that platform's `platform_toolsets` in `~/.hermes/config.yaml` and set `*_HOME_CHANNEL` in `~/.hermes/.env` |
| Hermes CLI says `Peer X not found` | Interactive CLI sessions use the **local** broker (`127.0.0.1:7899`); remote hub peers are visible to gateway sessions |

## License

[PolyForm Noncommercial License 1.0.0](./LICENSE) (`PolyForm-Noncommercial-1.0.0`) — **noncommercial use only**. Commercial use requires a separate license from InsightFlo.

> Required Notice: Copyright 2026 InsightFlo (https://github.com/insightflo/peers-bridge)

The broker builds on [claude-peers-mcp](https://github.com/louislva/claude-peers-mcp) — see that repository for its license.
