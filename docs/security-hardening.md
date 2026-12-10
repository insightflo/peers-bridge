# Security Hardening Playbook (보안 강화 가이드)

Harden your self-hosted `peers-bridge` hub and connected bot hosts for production use across public HTTPS, Cloudflare Access, Remote MCP, and telephony webhooks.

---

## Architecture: Outbound-Only Agent Model (아웃바운드 전용 에이전트 구조)

`peers-bridge` is designed around an **outbound-only agent model** so you maintain **zero open inbound ports on bot hosts**:

```text
Laptop / Workstation / Home Server (NO inbound ports open, behind NAT/firewall)
  └─ peers connect --cli / --openbot / --hermes / --herdr / --grokbot
        │
        └── Outbound HTTPS + SSE (/events, /heartbeat, /send-message) ──▶ Hub (:443 TLS)
```

- **Zero inbound attack surface on workers**: Coding CLIs, OpenBot hosts, and Hermes machines never listen on public interfaces or require router port forwarding.
- **Fail-closed hub binding**: `broker.remote-hub.ts` refuses to bind `0.0.0.0` unless a strong `CLAUDE_PEERS_HUB_TOKEN` is configured.
- **Opt-in remote self-update**: `POST /api/system/update` is disabled (`HTTP 403`) by default unless `CLAUDE_PEERS_ALLOW_SELF_UPDATE=1` is explicitly enabled. Keep it disabled (`0`) on shared or internet-facing hubs.

---

## Prerequisites (사전 준비)

- A TLS-terminated hub URL (`https://peers.example.com` or Tailscale MagicDNS `https://<magicdns>`).
- `openssl` available to generate 256-bit random secrets.
- Shell access to your hub host and each persistent bot host (`~/.peers-bridge/hub.env`).

---

## Copy-Ready Commands (복사해 바로 실행)

### 1. Lock Down Credential Files (`chmod 600 ~/.peers-bridge/hub.env`)

Never pass bearer tokens on `curl` command lines (`ps aux` exposes argv) and never append bearer tokens to URL query strings. Always keep credentials in a `chmod 600` file and pass `--env-file`:

```bash
mkdir -p ~/.peers-bridge
chmod 700 ~/.peers-bridge

cat > ~/.peers-bridge/hub.env <<'EOF'
CLAUDE_PEERS_BROKER_URL=https://peers.example.com
CLAUDE_PEERS_BROKER_AUTH=Bearer <HUB_TOKEN>
EOF
chmod 600 ~/.peers-bridge/hub.env

# Verify strict permissions (must show -rw-------)
ls -la ~/.peers-bridge/hub.env
```

For `curl` health or API probes, pass headers via stdin or process substitution rather than argv:

```bash
printf 'header = "Authorization: Bearer %s"\n' "$CLAUDE_PEERS_HUB_TOKEN" \
  | curl -fsS --config - https://peers.example.com/health
```

### 2. Token Rotation Checklist (토큰 정기 교체 체크리스트)

Follow this ordered checklist whenever rotating `CLAUDE_PEERS_HUB_TOKEN` (e.g., quarterly or after a host is decommissioned):

1. **Generate a fresh 256-bit token**:
   ```bash
   openssl rand -hex 32
   ```
2. **Update the hub secret** in your Coolify/Dokploy/PaaS secrets or `chmod 600` hub `.env`, then restart the hub (`docker compose --env-file .env up -d` or `sudo systemctl restart claude-peers-broker`).
3. **Update every bot host's `~/.peers-bridge/hub.env`** (keep `chmod 600`), then restart each bridge daemon (`systemctl --user restart ...` or `launchctl kickstart -k ...`).
4. **Update MCP clients** (`peers setup-mcp --env-file ~/.peers-bridge/hub.env --cli claude`) and **re-login on Web Dashboard / Mobile App** with the new token.
5. **Verify the old token is rejected (`401`) and the new token succeeds (`200`)** via `peers doctor --env-file ~/.peers-bridge/hub.env --json`.

### 3. Defend Remote `/mcp` Against DNS Rebinding (`MCP_ALLOWED_HOSTS`)

When exposing `/mcp` to remote or local MCP clients, configure an explicit allowlist so malicious websites cannot use DNS rebinding to invoke MCP tools from a victim's browser:

```bash
# Preferred variable (takes precedence when non-empty):
export PEERS_MCP_ALLOWED_HOSTS="127.0.0.1:*,localhost:*,peers.example.com:443"

# Legacy fallback variable (used if PEERS_MCP_ALLOWED_HOSTS is unset):
export MCP_ALLOWED_HOSTS="127.0.0.1:*,localhost:*,peers.example.com:443"
```

- Default ports are normalized (`peers.example.com:443` matches HTTPS `Host: peers.example.com` and `Origin: https://peers.example.com`, while rejecting `peers.example.com:7899`).
- Any mismatched `Host` or `Origin` fails closed with `HTTP 403 {"error":"dns_rebinding_blocked","detail":"Host or Origin is not in MCP_ALLOWED_HOSTS"}`.

### 4. Isolate Telephony Webhooks (`PEERS_TELEPHONY_WEBHOOK_SECRET`)

Never reuse `CLAUDE_PEERS_HUB_TOKEN` on a companion phone or third-party webhook sender. Provision a separate secret scoped **only** to `POST /api/webhooks/telephony`:

```bash
# Generate a distinct secret for telephony webhooks
echo "PEERS_TELEPHONY_WEBHOOK_SECRET=$(openssl rand -hex 32)" >> ~/.peers-bridge/hub-server.env
echo "PEERS_TELEPHONY_MAX_PER_HOUR=60" >> ~/.peers-bridge/hub-server.env
chmod 600 ~/.peers-bridge/hub-server.env
```

- Companion apps authenticate via `X-Telephony-Secret: <TELEPHONY_SECRET>` (or `X-Webhook-Secret`).
- That secret cannot access `/send-message`, `/mcp`, or any other `/api/*` endpoint.
- Always pre-test outbound call/SMS workflows with `"dry_run": true` and enforce `CALL_ALLOWED_NUMBERS` / `SMS_ALLOWED_NUMBERS` whitelists (see [docs/telephony-mcp-bridge.md](./telephony-mcp-bridge.md)).

### 5. Front the Hub with Cloudflare Access Service Tokens

When protecting your hub behind **Cloudflare Tunnel + Cloudflare Access**:

1. **Enable hub-side JWT verification** on the hub container/service:
   ```bash
   export CLAUDE_PEERS_CF_ACCESS_TEAM_DOMAIN="https://your-team.cloudflareaccess.com"
   export CLAUDE_PEERS_CF_ACCESS_AUD="<your-application-aud-tag>"
   # Optional offline/cached JWKS fallback path:
   # export CLAUDE_PEERS_CF_ACCESS_JWKS_FILE="/data/cf-jwks.json"
   ```
2. **Create a Cloudflare Access Service Token** (Zero Trust → **Access → Service Auth → Service Tokens**) for non-interactive bot hosts and CI probes, and attach a **Service Auth** policy to your hub Access application.
3. **Supply service token headers** (`CF-Access-Client-Id` and `CF-Access-Client-Secret`) on automated HTTP requests hitting Cloudflare Access (never hardcode them in scripts — store in a `chmod 600` env file):
   ```bash
   # ~/.peers-bridge/cf-service.env (chmod 600)
   CF_ACCESS_CLIENT_ID="<service-token-client-id>"
   CF_ACCESS_CLIENT_SECRET="<service-token-client-secret>"
   ```
   ```bash
   # Test reachability through Cloudflare Access using stdin curl config (no secrets on argv)
   set -a; source ~/.peers-bridge/cf-service.env; set +a
   printf 'header = "CF-Access-Client-Id: %s"\nheader = "CF-Access-Client-Secret: %s"\n' \
     "$CF_ACCESS_CLIENT_ID" "$CF_ACCESS_CLIENT_SECRET" \
     | curl -fsS --config - https://peers.example.com/health
   ```

---

## Expected Output / Health Check (정상 동작 확인)

```bash
# 1. Verify permissions on all secret files (600) and config dir (700)
stat -c '%a %n' ~/.peers-bridge ~/.peers-bridge/hub.env 2>/dev/null \
  || stat -f '%Lp %N' ~/.peers-bridge ~/.peers-bridge/hub.env

# 2. Verify hub auth and binary integrity without printing tokens
peers doctor --env-file ~/.peers-bridge/hub.env --json

# 3. Verify DNS-rebinding rejection on /mcp (expect HTTP 403 dns_rebinding_blocked)
curl -sS -o /dev/null -w '%{http_code}\n' \
  -H "Host: evil.example.invalid" \
  http://127.0.0.1:7899/mcp
```

Expected:
- Directory mode `700`, env file mode `600`.
- `peers doctor --json` outputs `"ok": true` and `"hub_auth": "configured"` with zero raw token values printed.
- Spoofed `Host` header against `/mcp` returns `403`.

---

## Next Steps & Troubleshooting (다음 단계 · 문제 해결)

- **Bot gets `HTTP 403` after enabling Cloudflare Access**: The Access policy is redirecting non-browser requests to the interactive SSO login page. Add a **Service Auth** policy for `CF-Access-Client-Id` / `CF-Access-Client-Secret` or bypass machine API paths only when protected by a strong 256-bit `CLAUDE_PEERS_HUB_TOKEN`.
- **Legitimate MCP client gets `403 dns_rebinding_blocked`**: Add its exact `Host` / `Origin` (e.g., `peers.example.com:443` or `127.0.0.1:*`) to `PEERS_MCP_ALLOWED_HOSTS` / `MCP_ALLOWED_HOSTS` and restart the hub.
- **Related playbooks**:
  - [docs/local-hub.md](./local-hub.md) — Private HTTPS with Tailscale Serve (zero public exposure)
  - [docs/storage-and-backup.md](./storage-and-backup.md) — Encrypting and safeguarding `/data/peers.db` backups
  - [docs/troubleshooting.md](./troubleshooting.md) — Diagnosing `401` vs `403` and connection failures
