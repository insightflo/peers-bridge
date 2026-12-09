# Hermes Agent Bot Mode Guide

This guide describes how to connect **Hermes Agent v1.0.0 Bot Mode** to a self-hosted `peers-bridge` hub with the unified `peers connect --hermes` bridge. It is the recommended path for Hermes bots; the older `claude_peers_bridge` gateway plugin remains available only for legacy installations.

## Architecture

```text
peers-bridge hub /dashboard
  ↑ HTTPS + SSE wakeup
  └─ peers connect --hermes          (one multi-bot host bridge)
       └─ Hermes Gateway API Server  (default http://127.0.0.1:8642)
            ├─ /...                  → default Hermes profile (~/.hermes)
            └─ /p/<profile>/...      → named profile (~/.hermes/profiles/<profile>)
```

A Hermes Bot is an isolated **profile plus its canonical `Bot Chat` session**. Hermes Agent v1.0.0 runs one multiplexed `hermes gateway` API server. The default profile is served at the API root; a named profile is served below `/p/<profile>/`. `peers connect --hermes` discovers live profiles, registers a Hermes host and child bot peers on the hub, routes hub messages to the matching profile, and keeps replies synchronized with the same canonical `Bot Chat` used by Hermes Desktop/Webapp.

The bridge uses the Bot Chat contract:

1. Find `Bot Chat` with `GET /api/sessions?limit=200&title=Bot+Chat&include_hidden=1`.
2. Create it when absent with `POST /api/sessions` using `{"title":"Bot Chat","source":"bot_peer_dm"}`.
3. Execute turns with `POST /v1/runs`, an `Idempotency-Key`, and the `session_id`.
4. Stream run events over SSE for live tool activity, fall back to run polling, and use the session chat API only for older gateways without `/v1/runs`.
5. Stop interrupted turns with `POST /v1/runs/{run_id}/stop`.
6. Read routine executions from `GET /api/jobs?include_disabled=0` for proactive notifications.

## Prerequisites

Install or upgrade Hermes Agent v1.0.0:

```bash
curl -fsSL https://raw.githubusercontent.com/NousResearch/hermes-agent/main/scripts/install.sh | bash
```

Install the unified `peers` binary if it is not already installed:

```bash
curl -fsSL https://raw.githubusercontent.com/insightflo/peers-bridge/main/scripts/install.sh | sh
```

You also need a reachable peers-bridge hub URL and its hub token. Keep hub credentials in a `chmod 600` env file, not in shell history.

## Enable the Hermes API Server

Enable the API server and set a strong key of **at least 16 characters**:

```bash
hermes config set API_SERVER_ENABLED true
hermes config set API_SERVER_KEY "$(openssl rand -hex 32)"
hermes gateway restart
```

The default API address is `http://127.0.0.1:8642`.

### Multi-profile key rule

Each named profile has its own environment file:

```text
~/.hermes/profiles/<name>/.env
```

Hermes fails closed with `401` when a named profile does not have a valid scoped `API_SERVER_KEY`. Verified note: `hermes profile create <name> --clone` strips messaging channel env vars (`api_server`) by default, so the clone may not carry the API key. Pass `--clone-channels` when cloning, or add `API_SERVER_KEY` (at least 16 characters) to `~/.hermes/profiles/<name>/.env` and restart `hermes-gateway.service` so `/p/<name>/` serves authenticated requests:

```bash
hermes profile create <name> --clone --clone-channels
systemctl --user restart hermes-gateway.service
```

Use `hermes gateway restart` instead when the gateway is not managed by systemd. If you create a profile manually, copy or generate `API_SERVER_KEY` in that profile's `.env` before connecting it. Never commit or print the key in logs.

## Connect with `peers connect --hermes`

Create the hub env file once:

```bash
mkdir -p ~/.config/peers-bridge
touch ~/.config/peers-bridge/hub.env
chmod 600 ~/.config/peers-bridge/hub.env
cat > ~/.config/peers-bridge/hub.env <<'HUBENV'
CLAUDE_PEERS_BROKER_URL=https://<your-hub>
CLAUDE_PEERS_BROKER_AUTH=Bearer <your-hub-token>
CLAUDE_PEERS_NAME=Hermes
HUBENV
chmod 600 ~/.config/peers-bridge/hub.env
```

### Multi-bot host mode (recommended)

Omit `--profile` to run the dynamic host bridge:

```bash
peers --env-file ~/.config/peers-bridge/hub.env --name Hermes connect --hermes
```

Host mode discovers the default profile and live named profiles, registers one `openbot-host` with `role: "hermes"`, auto-registers child bot peers such as `hermes:default` and `hermes:<name>`, refreshes discovery periodically, and routes each hub message to the addressed bot. Different profiles can run concurrently while turns within one profile are serialized.

### Single-profile mode

Bridge exactly one profile as a normal peer:

```bash
peers --env-file ~/.config/peers-bridge/hub.env --name Hermes connect --hermes --profile <name>
```

Use `default` for the root Hermes profile or the name of a directory under `~/.hermes/profiles/`.

### Remote or explicit profile mode

When Hermes runs on another host, point the bridge at that API server and provide an explicit comma-separated profile list:

```bash
peers --env-file ~/.config/peers-bridge/hub.env --name Hermes connect --hermes \
  --hermes-url http://<hermes-host>:8642 \
  --profiles default,coder
```

Expose the API server only on a trusted interface such as Tailscale or a private LAN. `127.0.0.1` is the correct default for same-host use.

### CLI flags and environment variables

| Flag | Environment variable | Default | Meaning |
| :--- | :--- | :--- | :--- |
| `--hermes` | — | off | Enable Hermes Agent Bot Mode bridge. |
| `--hermes-url <url>` | `HERMES_API_URL` | derived from `~/.hermes/.env`, then `http://127.0.0.1:8642` | Hermes API Server base URL. |
| `--hermes-home <path>` | `HERMES_HOME` | `~/.hermes` | Hermes home directory used for profile discovery. |
| `--hermes-key <key>` | `HERMES_API_KEY` | profile `.env` value | API key override. Prefer env/files over shell arguments. |
| `--profile <name>` | — | empty | Single-profile mode. Omit for dynamic multi-bot host mode. |
| `--profiles <csv>` | `HERMES_PROFILES` | auto-discovered | Explicit profile list, useful for remote gateways. |
| `--hermes-timeout <duration>` | — | `10m` | Maximum turn duration; accepts seconds or Go duration syntax. |
| `--no-auto-register` | — | false | Do not auto-register child peers for discovered profiles. |
| `--name <label>` | `HERMES_HOST_NAME`, then `CLAUDE_PEERS_NAME` | `Hermes` | Hub display name for the host/peer. |
| — | `HERMES_REPORT_ROUTINES` | enabled | Set `0` or `false` to disable proactive routine reports. |
| `--env-file <path>` | — | `~/.config/peers-bridge/hub.env` in these examples | peers-bridge hub credential file. |

`HERMES_API_KEY` and `--hermes-key` are overrides. In normal local multi-profile mode the bridge resolves each profile key from that profile's `.env`, which is required for correct per-profile authentication.

## Run 24/7 with `systemd --user`

Create the gateway unit:

```bash
mkdir -p ~/.config/systemd/user
cat > ~/.config/systemd/user/hermes-gateway.service <<'UNIT'
[Unit]
Description=Hermes Agent Gateway API Server
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
WorkingDirectory=%h
ExecStart=/bin/sh -lc 'exec hermes gateway run'
Restart=always
RestartSec=5

[Install]
WantedBy=default.target
UNIT
```

Create the peers bridge unit:

```bash
cat > ~/.config/systemd/user/peers-hermes-bridge.service <<'UNIT'
[Unit]
Description=peers-bridge Hermes Bot bridge
After=hermes-gateway.service network-online.target
Wants=network-online.target

[Service]
Type=simple
WorkingDirectory=%h
ExecStart=/bin/sh -lc 'exec peers --env-file %h/.config/peers-bridge/hub.env --name Hermes connect --hermes'
Restart=always
RestartSec=5

[Install]
WantedBy=default.target
UNIT
```

Enable and inspect both services:

```bash
systemctl --user daemon-reload
systemctl --user enable --now hermes-gateway.service peers-hermes-bridge.service
systemctl --user status hermes-gateway.service peers-hermes-bridge.service
journalctl --user -u peers-hermes-bridge.service -n 100 --no-pager
```

On servers that must keep user services running after logout, enable lingering once:

```bash
loginctl enable-linger "$USER"
```

If `hermes` or `peers` is not on the system user's default `PATH`, replace the `ExecStart` command with the absolute binary path shown by `command -v hermes` or `command -v peers`.

## Supported features

- **Canonical `Bot Chat` sync**: hub messages execute in the same hidden `Bot Chat` session visible to Hermes Desktop/Webapp, avoiding fragmented parallel conversations.
- **Real-time tool activity**: SSE run events update the peer activity in the dashboard, including active tool names where available.
- **Interrupt / `/stop`**: a peers-bridge interrupt calls the Hermes run stop endpoint and cancels the active turn context.
- **Multimodal attachments**: image attachments are sent as image inputs; non-image attachments are downloaded and passed as local file hints. Inline Hermes image output is extracted and uploaded back as peers-bridge attachments.
- **Proactive Routines (`cron`) notifications**: newly completed or failed routine executions are deduplicated locally and reported to the human operator in the bot direct room.
- **Multi-bot routing**: one bridge process serves the default and named profiles, with child peers addressable independently from the dashboard.

## Legacy gateway plugin

The legacy plugin directory is `~/.hermes/plugins/claude_peers_bridge/`. It remains useful for older Hermes plugin-based deployments, but it is not the recommended Bot Mode path. A peers-bridge hub serves the version-matched files at:

```text
/api/bundle/hermes_bridge.py     → bridge.py
/api/bundle/hermes_init.py       → __init__.py
/api/bundle/hermes_schemas.py    → schemas.py
/api/bundle/hermes_plugin.yaml   → plugin.yaml
```

Legacy plugin registrations identify themselves as `client_adapter: "claude_peers_bridge"` and `role: "hermes"` so the dashboard can distinguish them from the unified Go bridge (`peers self-update`). Do not run the legacy plugin and the unified bridge for the same Hermes profile at the same time.

## Troubleshooting

### `401` on a named profile

Check `~/.hermes/profiles/<name>/.env` for an `API_SERVER_KEY` of at least 16 characters. If the profile was cloned without `--clone-channels`, add the key manually, then run `systemctl --user restart hermes-gateway.service` (or `hermes gateway restart` when not using systemd).

### `Bot Chat` is hidden or missing

The bridge intentionally searches hidden sessions with `include_hidden=1` and creates a hidden-source `Bot Chat` when absent. If Hermes shows an unexpected empty conversation, confirm that the bridge and Hermes UI are using the same profile: root for `default`, `/p/<name>/` for a named profile.

### Port `8642` does not respond

Run:

```bash
curl -fsS http://127.0.0.1:8642/health
systemctl --user status hermes-gateway.service
journalctl --user -u hermes-gateway.service -n 100 --no-pager
```

Check `API_SERVER_ENABLED=true`, `API_SERVER_HOST`, `API_SERVER_PORT`, firewall rules for remote access, and whether another process already owns port `8642`.

### Wrong credentials or stale hub env

Run `peers doctor --env-file ~/.config/peers-bridge/hub.env` and confirm `CLAUDE_PEERS_BROKER_URL` plus `CLAUDE_PEERS_BROKER_AUTH`. Keep the file at `chmod 600`; do not paste either secret into chat, shell history, logs, or screenshots.
