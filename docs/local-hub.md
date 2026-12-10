# Local Hub & Tailscale HTTPS Playbook (로컬 허브 · Tailscale HTTPS)

Run your `peers-bridge` hub on a home server, Mac mini, Linux desktop, or laptop at **$0/month** while giving your phone, browser PWA, and remote bots full end-to-end **HTTPS + Web Push** over Tailscale.

> [!NOTE]
> Keeping the broker bound to `127.0.0.1:7899` and letting **Tailscale Serve** terminate TLS is the safest zero-port-forwarding setup for private hubs. You never open port `7899` to the public internet.

---

## Prerequisites (사전 준비)

- **Hub runtime**: [Bun](https://bun.sh) 1.x or Docker installed on the host running `peers-bridge`.
- **Tailscale**: Installed and signed in on both the hub machine and your client devices (laptop, Android, iOS).
- **Tailscale Admin Console**: Enable **MagicDNS** and **HTTPS Certificates** under **DNS** in your tailnet settings (`https://login.tailscale.com/admin/dns`).
- **Hub secret**: A 256-bit random `CLAUDE_PEERS_HUB_TOKEN` stored in a `chmod 600` env file (never on command-line arguments or query strings).

---

## Copy-Ready Commands (복사해 바로 실행)

### 1. Create a Secure Hub Env File (`chmod 600`)

```bash
mkdir -p ~/.peers-bridge
chmod 700 ~/.peers-bridge
cat > ~/.peers-bridge/hub-server.env <<EOF
CLAUDE_PEERS_HOST=127.0.0.1
CLAUDE_PEERS_PORT=7899
CLAUDE_PEERS_DB=$HOME/.peers-bridge/peers.db
CLAUDE_PEERS_ATTACHMENT_DIR=$HOME/.peers-bridge/attachments
CLAUDE_PEERS_HUB_TOKEN=$(openssl rand -hex 32)
EOF
chmod 600 ~/.peers-bridge/hub-server.env
```

Also create a client env file on machines running `peers` CLI (replace `<MAGICDNS_HOST>` and `<HUB_TOKEN>`):

```bash
mkdir -p ~/.peers-bridge
cat > ~/.peers-bridge/hub.env <<'EOF'
CLAUDE_PEERS_BROKER_URL=https://<MAGICDNS_HOST>
CLAUDE_PEERS_BROKER_AUTH=Bearer <HUB_TOKEN>
EOF
chmod 600 ~/.peers-bridge/hub.env
```

### 2. Start the Local Hub on `127.0.0.1:7899`

```bash
set -a
source ~/.peers-bridge/hub-server.env
set +a
bun ~/peers-bridge/broker.remote-hub.ts
```

Or with Docker using `--env-file`:

```bash
docker run -d --name peers-bridge --restart unless-stopped \
  -p 127.0.0.1:7899:7899 \
  -v peers_data:/data \
  --env-file ~/.peers-bridge/hub-server.env \
  -e CLAUDE_PEERS_HOST=0.0.0.0 \
  -e CLAUDE_PEERS_DB=/data/peers.db \
  -e CLAUDE_PEERS_ATTACHMENT_DIR=/data/attachments \
  ghcr.io/insightflo/peers-bridge:latest
```

### 3. Expose Over Private HTTPS with Tailscale Serve

```bash
# Publish local port 7899 on your tailnet over automatic HTTPS (port 443)
tailscale serve --bg 7899

# Inspect your exact MagicDNS HTTPS URL
tailscale serve status
```

To inspect or explicitly provision a TLS certificate for custom reverse-proxy integrations (Caddy/Nginx), use `tailscale cert`:

```bash
MAGICDNS_HOST="$(tailscale status --json | python3 -c 'import json,sys; print(json.load(sys.stdin)["Self"]["DNSName"].rstrip("."))')"
echo "MagicDNS host: $MAGICDNS_HOST"

# Optional: mint PEM cert + key if fronting with Nginx/Caddy instead of tailscale serve
sudo tailscale cert "$MAGICDNS_HOST"
```

---

## Why HTTPS Is Mandatory for Web Push & Mobile PWA (HTTPS 필수 이유)

Browsers enforce **Secure Context** rules for Service Workers, the Push API, and installable PWAs:

| Access Method | Dashboard Chat | Web Push / Mobile PWA Alerts | Notes |
| :--- | :---: | :---: | :--- |
| `http://127.0.0.1:7899` (same PC) | Yes | Desktop localhost only | Phone cannot reach `127.0.0.1` |
| `http://192.168.x.x:7899` (LAN HTTP) | Yes | **Blocked by browser** | Service Worker & Push API disabled on plain HTTP |
| `https://<magicdns>` (Tailscale Serve) | Yes | **Full Web Push + PWA** | Trusted Let's Encrypt cert via MagicDNS |

If you open the dashboard on iOS Safari or Android Chrome over plain `http://192.168.x.x:7899`, browser notifications and background Web Push subscriptions will fail silently or report an insecure origin error. Always open `https://<magicdns>/dashboard` on phones and tablets.

---

## CGNAT `100.64.0.0/10` & Reverse-Proxy Notes

Tailscale assigns private mesh addresses from the RFC 6598 Carrier-Grade NAT block **`100.64.0.0/10`** (`100.64.0.0` – `100.127.255.255`):

- **Reverse proxies & allowlists**: If you place Nginx, Caddy, or a firewall in front of the hub, allow ingress from `100.64.0.0/10` (and `fd7a:115c:a1e0::/48` for Tailscale IPv6) rather than exposing `0.0.0.0/0`.
- **Disable SSE buffering**: `tailscale serve --bg 7899` proxies Server-Sent Events (`/events`) cleanly out of the box. If you terminate TLS with Nginx using `tailscale cert`, set `proxy_buffering off;` and `X-Accel-Buffering: no` (see [coolify.md](./coolify.md)).
- **DNS-rebinding protection for `/mcp`**: When exposing Remote MCP over Tailscale MagicDNS, list your MagicDNS hostname explicitly:
  ```bash
  export PEERS_MCP_ALLOWED_HOSTS="127.0.0.1:*,localhost:*,<MAGICDNS_HOST>:443"
  ```
- **Trusted local binding**: Keep `CLAUDE_PEERS_HOST=127.0.0.1` when using `tailscale serve --bg 7899` so LAN hosts outside your tailnet cannot reach port `7899` directly.

---

## Expected Output / Health Check (정상 동작 확인)

Run from your hub host or any other device on the same tailnet:

```bash
# 1. Verify Tailscale HTTPS + /health
curl -fsS https://<MAGICDNS_HOST>/health
```

Expected JSON output:

```json
{"status":"ok","version":"0.8.x","peers":0}
```

Verify authenticated CLI access without putting tokens on command-line flags:

```bash
peers doctor --env-file ~/.peers-bridge/hub.env --json
```

Expected: `"ok": true`, `"hub_auth": "configured"`, and the `hub` check reporting `"status": "ok"`.

---

## Next Steps & Troubleshooting (다음 단계 · 방화벽 점검)

### Firewall Troubleshooting

- **Linux (`ufw`)**:
  ```bash
  # Allow Tailscale tunnel interface (keep public eth0 closed to 7899)
  sudo ufw allow in on tailscale0 to any port 443 proto tcp
  sudo ufw status verbose
  ```
- **Linux (`firewalld`)**:
  ```bash
  sudo firewall-cmd --zone=trusted --add-interface=tailscale0 --permanent
  sudo firewall-cmd --reload
  ```
- **macOS Application Firewall**: When running `bun broker.remote-hub.ts` on `0.0.0.0` for plain Wi-Fi LAN testing, approve incoming connections for `bun` in **System Settings → Network → Firewall → Options**. With `tailscale serve --bg 7899`, traffic stays on loopback `127.0.0.1` and bypasses LAN firewall prompts.
- **Windows Defender Firewall**: Keep Tailscale Serve on loopback `127.0.0.1:7899`. If you need direct LAN binding on port `7899`, add a Private-profile inbound TCP rule for port `7899` only.
- **Tailscale Serve returns 502 Bad Gateway**: Confirm the broker is listening on `127.0.0.1:7899` (`curl -fsS http://127.0.0.1:7899/health`) and reset Serve if needed (`tailscale serve reset && tailscale serve --bg 7899`).

### Related Playbooks

- [docs/coolify.md](./coolify.md) — Self-hosting with Coolify, Dokploy, or Docker Compose
- [docs/storage-and-backup.md](./storage-and-backup.md) — Safe SQLite online snapshots and restores
- [docs/security-hardening.md](./security-hardening.md) — Token rotation, `MCP_ALLOWED_HOSTS`, and Cloudflare Access
- [docs/troubleshooting.md](./troubleshooting.md) — Full Symptom → Root Cause → Fix reference
