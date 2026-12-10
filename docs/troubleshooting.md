# Troubleshooting Playbook (문제 해결 가이드)

Structured **Symptom → Root Cause → Exact Fix Command** reference for diagnosing hub connectivity, authentication, bot heartbeats, SSE streaming, Web Push, and OS environment issues.

---

## Prerequisites & First-Step Triage (사전 준비 · 1단계 진단)

Before changing configuration, always run `peers doctor --json` against your `chmod 600` env file. It tests hub reachability, auth presence (redacted — never prints your token), installed CLIs, binary SHA-256, and optional Chrome CDP health in one command:

```bash
peers doctor --env-file ~/.peers-bridge/hub.env --json
```

If you are not running GrokBot / Chrome CDP on this machine, silence the default `127.0.0.1:9222` probe with `--cdp off`:

```bash
peers doctor --env-file ~/.peers-bridge/hub.env --cdp off --json
```

---

## Copy-Ready Fixes by Symptom (증상별 원인 · 즉시 해결 명령)

### 1. Hub Unreachable / DNS Failure / Port `7899` Refused

- **Symptom**: `peers doctor --json` reports `"hub": "error"` (`broker unreachable or unhealthy`), or `curl` fails with `Could not resolve host` / `Connection refused` on port `7899`.
- **Root Cause**:
  1. The hub process/container is stopped or crashed (often because `CLAUDE_PEERS_HUB_TOKEN` was missing when binding `0.0.0.0`).
  2. The hub is bound to `127.0.0.1:7899` while a remote machine is trying to connect directly to port `7899` over LAN/public IP, or a firewall blocks `7899`.
  3. MagicDNS / custom DNS record is stale or Tailscale is disconnected.
- **Exact Fix Command**:
  ```bash
  # On the hub host: verify listener and container/service status
  curl -fsS http://127.0.0.1:7899/health
  docker compose ps && docker compose logs --tail 40 peers-bridge
  # (Or for systemd: sudo systemctl status claude-peers-broker && journalctl -u claude-peers-broker -n 50 --no-pager)

  # On the client host: check DNS resolution and HTTPS reachability
  curl -fsS https://peers.example.com/health
  # If using Tailscale Serve:
  tailscale status && tailscale serve status
  ```

---

### 2. HTTP `401 Unauthorized` vs HTTP `403 Forbidden` (Cloudflare Access / Origin)

- **Symptom**: API or bridge calls fail with `HTTP 401` or `HTTP 403`.
- **Root Cause**:
  - **`HTTP 401`**: Hub token mismatch, missing `CLAUDE_PEERS_BROKER_AUTH` / `CLAUDE_PEERS_HUB_TOKEN` in the loaded env file, stray placeholder `<HUB_TOKEN>`, or a rotated hub token not yet updated on the bot host.
  - **`HTTP 403` (Cloudflare Access)**: Cloudflare Access is intercepting the request with an interactive SSO login/block page because `CF-Access-Client-Id` / `CF-Access-Client-Secret` service token headers are missing, or `CLAUDE_PEERS_CF_ACCESS_AUD` / `CLAUDE_PEERS_CF_ACCESS_TEAM_DOMAIN` does not match the JWT.
  - **`HTTP 403` (`dns_rebinding_blocked` / `origin_mismatch`)**: The request `Host` or `Origin` to `/mcp` is not listed in `PEERS_MCP_ALLOWED_HOSTS` / `MCP_ALLOWED_HOSTS`.
- **Exact Fix Command**:
  ```bash
  # Check which env file is active and verify permissions (never print the token itself)
  ls -la ~/.peers-bridge/hub.env
  peers doctor --env-file ~/.peers-bridge/hub.env --json

  # Distinguish hub 401 vs Cloudflare Access 403 by inspecting response headers (no secrets on argv)
  curl -sS -D - -o /dev/null https://peers.example.com/api/version | head -n 20
  # Look for `cf-ray` + `location: https://<team>.cloudflareaccess.com/...` (Cloudflare Access)
  # vs JSON `{"error":"unauthorized"}` (hub token mismatch)

  # If behind Cloudflare Access, test with a chmod 600 cf-service.env:
  set -a; source ~/.peers-bridge/cf-service.env; set +a
  printf 'header = "CF-Access-Client-Id: %s"\nheader = "CF-Access-Client-Secret: %s"\n' \
    "$CF_ACCESS_CLIENT_ID" "$CF_ACCESS_CLIENT_SECRET" \
    | curl -fsS --config - https://peers.example.com/health
  ```

---

### 3. Bot Stuck Offline / Stale Heartbeat

- **Symptom**: A connected bot appears `offline` in `/dashboard` or stops answering messages even though it worked earlier.
- **Root Cause**:
  1. The bridge daemon exited or lost network connectivity and missed heartbeats beyond `CLAUDE_PEERS_STALE_TIMEOUT_MS` (default `90000` ms = 90s; cloud peers use `CLAUDE_PEERS_CLOUD_STALE_TIMEOUT_MS`, default `5400000` ms = 90 min).
  2. Linux `systemd --user` stopped services on SSH logout because lingering was not enabled.
  3. Two services share the same state directory or OpenBot profile (e.g., duplicate `openbot.service` and `peers-openbot.service`).
- **Exact Fix Command**:
  ```bash
  # Send a manual heartbeat and inspect peer status
  peers heartbeat --env-file ~/.peers-bridge/hub.env
  peers peers --env-file ~/.peers-bridge/hub.env

  # Linux systemd --user: keep user services alive after logout and inspect crash logs
  loginctl enable-linger "$USER"
  systemctl --user status peers-hermes-bridge.service peers-openbot-bridge.service
  journalctl --user -u peers-openbot-bridge.service -n 80 --no-pager

  # macOS launchd: inspect LaunchAgent logs
  tail -n 80 ~/Library/Logs/peers-broker.err.log
  ```

---

### 4. SSE Drops / Delayed Bot Wakeups

- **Symptom**: Messages wait for the fallback poll interval instead of arriving instantly, or bridge logs show repeated SSE disconnects every 30–60 seconds.
- **Root Cause**: An intermediate reverse proxy (Nginx, Traefik, Cloudflare, or corporate proxy) is buffering `text/event-stream` responses or enforcing a short upstream read timeout.
- **Exact Fix Command**:
  ```bash
  # Probe the SSE endpoint headers directly (expect Content-Type: text/event-stream & X-Accel-Buffering: no)
  set -a; source ~/.peers-bridge/hub.env; set +a
  printf 'header = "Authorization: %s"\n' "$CLAUDE_PEERS_BROKER_AUTH" \
    | curl -sS -N --max-time 5 -D - --config - "$CLAUDE_PEERS_BROKER_URL/api/alerts/stream" | head -n 20
  ```
  In Nginx, ensure `proxy_buffering off;`, `proxy_read_timeout 3600s;`, and `add_header X-Accel-Buffering "no" always;` are set, then reload:
  ```bash
  sudo nginx -t && sudo systemctl reload nginx
  ```

---

### 5. Mobile Push Notifications Not Arriving (HTTP vs HTTPS)

- **Symptom**: Browser notifications or mobile PWA alerts never prompt or never fire on iOS/Android.
- **Root Cause**:
  1. Dashboard was opened over plain `http://192.168.x.x:7899` instead of `https://` — browsers block Service Workers and the Web Push API on non-HTTPS origins.
  2. On iOS, Web Push only works after **Share → Add to Home Screen** and launching the installed PWA.
  3. The target peer is muted (`muted: true`) or `CLAUDE_PEERS_VAPID_SUBJECT` is invalid.
- **Exact Fix Command**:
  ```bash
  # Switch a local hub to automatic Tailscale HTTPS
  tailscale serve --bg 7899
  tailscale serve status

  # Confirm the hub responds over HTTPS (not plain HTTP)
  curl -fsS https://<MAGICDNS_HOST>/health
  ```
  Then open `https://<MAGICDNS_HOST>/dashboard` on your phone, install the PWA (on iOS: **Add to Home Screen**), and re-enable Notifications in Dashboard Settings.

---

### 6. macOS Gatekeeper / `launchd` PATH & Windows PowerShell `PATH`

- **Symptom**:
  - **macOS**: `"peers" cannot be opened because the developer cannot be verified` (Gatekeeper quarantine), or `launchd` fails with `peers: command not found`.
  - **Windows**: `peers : The term 'peers' is not recognized` immediately after running `install.ps1`.
- **Root Cause**:
  - macOS adds `com.apple.quarantine` to manually downloaded binaries, and `launchd` starts with a minimal `PATH` (`/usr/bin:/bin:/usr/sbin:/sbin`) that omits `~/.local/bin`.
  - Windows `install.ps1` appends `%LOCALAPPDATA%\peers-bridge\bin` to the **User** `PATH`, which existing terminals do not inherit until reopened or refreshed.
- **Exact Fix Command**:
  ```bash
  # macOS: clear quarantine attribute if downloaded via browser, and print absolute binary path for launchd
  xattr -d com.apple.quarantine ~/.local/bin/peers 2>/dev/null || true
  chmod 0755 ~/.local/bin/peers
  command -v peers && ~/.local/bin/peers --version
  ```
  ```powershell
  # Windows PowerShell: refresh PATH in the current window (or open a new PowerShell window)
  $env:Path = [Environment]::GetEnvironmentVariable('Path', 'Machine') + ';' + [Environment]::GetEnvironmentVariable('Path', 'User')
  Get-Command peers
  peers --version
  ```

---

## Expected Output / Health Check (정상 동작 확인)

After applying a fix, run `peers doctor --json`:

```bash
peers doctor --env-file ~/.peers-bridge/hub.env --cdp off --json
```

Expected healthy output:

```json
{
  "ok": true,
  "broker_url": "https://peers.example.com",
  "hub_auth": "configured",
  "executable": "/home/user/.local/bin/peers",
  "version": "0.8.x",
  "sha256": "<64-hex-chars>",
  "checks": [
    { "Name": "hub", "Status": "ok", "Detail": "broker reachable" }
  ]
}
```

---

## Next Steps (추가 참고 가이드)

- [docs/install.md](./install.md) — Cross-platform installer flags, env vars, and SHA-256 verification
- [docs/local-hub.md](./local-hub.md) — Tailscale Serve HTTPS and firewall rules
- [docs/coolify.md](./coolify.md) — Docker Compose, Nginx/Caddy SSE settings, and zero-data-loss redeploys
- [docs/security-hardening.md](./security-hardening.md) — Token rotation, Cloudflare Access, and `MCP_ALLOWED_HOSTS`
