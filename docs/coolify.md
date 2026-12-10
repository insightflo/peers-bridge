# Self-Hosting with Coolify, Dokploy, or Docker Compose (셀프호스팅 배포)

Deploy `peers-bridge` 24/7 on your own VPS, home server, or Oracle/Hetzner node using **Coolify**, **Dokploy**, or plain **Docker Compose**, with persistent SQLite storage, automatic HTTPS, and clean SSE streaming.

---

## Prerequisites (사전 준비)

- A Linux server (amd64 or arm64) running **Coolify**, **Dokploy**, or **Docker Engine + Docker Compose v2**.
- A domain or subdomain (e.g., `peers.example.com`) pointed at your server's IP for HTTPS/TLS.
- `openssl` installed locally to generate a 256-bit `CLAUDE_PEERS_HUB_TOKEN`.

---

## Copy-Ready Commands (복사해 바로 실행)

### 1. Generate a Strong Hub Token

```bash
# Generate a 64-hex-character (256-bit) token — never commit or share it
openssl rand -hex 32
```

For plain Docker Compose, store it in a `chmod 600` `.env` file alongside `docker-compose.yml`:

```bash
mkdir -p ~/peers-bridge-hub
cd ~/peers-bridge-hub
cat > .env <<EOF
CLAUDE_PEERS_HUB_TOKEN=$(openssl rand -hex 32)
CLAUDE_PEERS_PORT=7899
EOF
chmod 600 .env
```

In **Coolify** or **Dokploy**, paste the generated token into the service's **Environment Variables / Secrets** panel as `CLAUDE_PEERS_HUB_TOKEN` instead of committing `.env`.

### 2. Persistent `docker-compose.yml` (`/data` Volume)

Save this as `docker-compose.yml` (or paste directly into Coolify → **Docker Compose** / Dokploy → **Compose**):

```yaml
services:
  peers-bridge:
    image: ghcr.io/insightflo/peers-bridge:latest
    restart: unless-stopped
    ports:
      - "127.0.0.1:${CLAUDE_PEERS_PORT:-7899}:7899"
    environment:
      CLAUDE_PEERS_HOST: "0.0.0.0"
      CLAUDE_PEERS_PORT: "7899"
      CLAUDE_PEERS_DB: "/data/peers.db"
      CLAUDE_PEERS_ATTACHMENT_DIR: "/data/attachments"
      CLAUDE_PEERS_HUB_TOKEN: "${CLAUDE_PEERS_HUB_TOKEN:?Set CLAUDE_PEERS_HUB_TOKEN before starting}"
      # Optional: restrict remote /mcp against DNS rebinding
      # PEERS_MCP_ALLOWED_HOSTS: "peers.example.com:443,127.0.0.1:*"
    volumes:
      - peers_data:/data
    healthcheck:
      test: ["CMD", "bun", "-e", "const r = await fetch('http://127.0.0.1:7899/health'); process.exit(r.ok ? 0 : 1);"]
      interval: 30s
      timeout: 5s
      start_period: 10s
      retries: 3

volumes:
  peers_data:
```

> [!IMPORTANT]
> In **Coolify** and **Dokploy**, remove the host `ports:` binding if your platform's built-in Traefik/Caddy proxy routes directly to container port `7899` over the Docker network. Always keep the named volume `peers_data:/data` (or a persistent host bind mount) attached so `/data/peers.db` and `/data/attachments` survive redeploys.

### 3. Launch the Container

```bash
docker compose --env-file .env up -d
docker compose ps
```

---

## Reverse-Proxy HTTPS/TLS & SSE Buffering Off (리버스 프록시 · SSE 버퍼링 해제)

`peers-bridge` relies on long-lived **Server-Sent Events (SSE)** (`/events`, `/api/alerts/stream`) and **WebSocket** upgrades. Reverse proxies that buffer upstream responses delay bot wakeups or drop idle streams.

### Nginx

```nginx
server {
    listen 443 ssl http2;
    server_name peers.example.com;

    # TLS managed by certbot / acme.sh
    client_max_body_size 110M;

    location / {
        proxy_pass http://127.0.0.1:7899;
        proxy_http_version 1.1;

        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto $scheme;

        # WebSocket support
        proxy_set_header Upgrade $http_upgrade;
        proxy_set_header Connection "upgrade";

        # Disable buffering for real-time SSE wakeups
        proxy_buffering off;
        proxy_cache off;
        proxy_read_timeout 3600s;
        proxy_send_timeout 3600s;
        add_header X-Accel-Buffering "no" always;
    }
}
```

### Caddy (Automatic HTTPS + Streaming)

```caddyfile
peers.example.com {
    reverse_proxy 127.0.0.1:7899 {
        flush_interval -1
        header_down X-Accel-Buffering no
    }
}
```

### Coolify / Dokploy (Traefik)

- Set the service domain to `https://peers.example.com` and target container port `7899`.
- Traefik streams SSE automatically when compression middleware is not buffering `text/event-stream`. If you attach a custom Traefik response-header or compression middleware, exclude `text/event-stream` and preserve `X-Accel-Buffering: no`.

---

## Expected Output / Health Check (정상 동작 확인)

### Container & External HTTPS Check

```bash
# Local container health
docker compose exec peers-bridge bun -e "console.log(await (await fetch('http://127.0.0.1:7899/health')).text())"

# External HTTPS health check
curl -fsS https://peers.example.com/health
```

Expected output:

```json
{"status":"ok","version":"0.8.x","peers":0}
```

Verify authenticated bot connectivity using a `chmod 600` env file (`~/.peers-bridge/hub.env`):

```bash
peers doctor --env-file ~/.peers-bridge/hub.env --json
```

---

## Safe Zero-Data-Loss Redeploys (무손실 업그레이드 · 재배포)

Follow this sequence whenever upgrading `ghcr.io/insightflo/peers-bridge:latest`:

1. **Snapshot SQLite online first** (see [docs/storage-and-backup.md](./storage-and-backup.md)):
   ```bash
   docker compose exec peers-bridge sh -c \
     'bun -e "import { Database } from \"bun:sqlite\"; new Database(\"/data/peers.db\").exec(\"VACUUM INTO '\''/data/peers.pre-upgrade.db'\''\");"'
   ```
2. **Pull & recreate cleanly without wiping volumes** (never pass `-v` to `docker compose down`):
   ```bash
   docker compose --env-file .env pull
   docker compose --env-file .env up -d --remove-orphans
   ```
3. **Verify `/health` and peer count**:
   ```bash
   curl -fsS https://peers.example.com/health
   docker compose logs --tail 50 peers-bridge
   ```

Because all peers reconnect outbound with automatic SSE retry, connected coding CLIs and bots return online within seconds without re-registering tokens.

---

## Next Steps & Troubleshooting (다음 단계 · 문제 해결)

- **Container exits immediately on startup**: `peers-bridge` refuses to bind `0.0.0.0` without a valid `CLAUDE_PEERS_HUB_TOKEN`. Verify the token is set and not a placeholder.
- **Permission denied on `/data/peers.db`**: The container runs as non-root user `bun` (`UID 1000`). For host bind mounts, ensure ownership matches (`chown -R 1000:1000 /srv/peers-data`).
- **SSE reconnect loops every 60s**: Increase proxy `proxy_read_timeout` to `3600s` and confirm `X-Accel-Buffering: no` and `proxy_buffering off`.
- **Next playbooks**:
  - [docs/storage-and-backup.md](./storage-and-backup.md) — Automated SQLite backup and restore
  - [docs/security-hardening.md](./security-hardening.md) — Token rotation, Cloudflare Access, and `MCP_ALLOWED_HOSTS`
  - [docs/troubleshooting.md](./troubleshooting.md) — Complete diagnostics guide
