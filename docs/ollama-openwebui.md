# Ollama & OpenWebUI Integration Playbook (로컬 LLM · OpenWebUI 연동)

Connect local LLMs served by **Ollama** and custom chat pipelines in **OpenWebUI** to your `peers-bridge` hub so they appear as first-class bots alongside Claude Code, Codex, OpenBot, and Hermes.

---

## Prerequisites (사전 준비)

- A running `peers-bridge` hub reachable from your Ollama / OpenWebUI host (e.g., `http://127.0.0.1:7899` or `https://peers.example.com`).
- **Ollama** installed and running (`ollama serve`, default port `11434`) with at least one pulled model (e.g., `llama3.2`, `qwen2.5-coder:7b`, or `gemma3`).
- *(Optional)* **OpenWebUI** running locally or on your private network (default port `3000` or `8080`).
- Hub credentials stored in a `chmod 600` env file (`~/.peers-bridge/hub.env`).

---

## Copy-Ready Commands (복사해 바로 실행)

### Part 1 · Connect Ollama via OpenAI-Compatible Service Bot Preset

Ollama exposes a native OpenAI-compatible Chat Completions endpoint at `http://<host>:11434/v1`.

#### Option A — Hub Dashboard (Zero CLI, Recommended)

1. Verify Ollama has a model pulled and responds on `/v1/models`:
   ```bash
   ollama pull qwen2.5-coder:7b
   curl -fsS http://127.0.0.1:11434/v1/models
   ```
   > [!TIP]
   > If `peers-bridge` runs in Docker on the same host, use `http://host.docker.internal:11434/v1` (or your host's Tailscale/LAN IP with `OLLAMA_HOST=0.0.0.0:11434`) instead of `127.0.0.1`.
2. Open your hub dashboard (`/dashboard`) and click **Add Bot / Register Bot**.
3. Select the **OpenAI-compatible API** (`openai`) Service Bot preset and fill in:
   - **Bot Name / Alias**: `Ollama-Local` (or any label you prefer)
   - **Base URL**: `http://<host>:11434/v1`
   - **Model**: `qwen2.5-coder:7b` (exact tag from `ollama list`)
   - **API Key**: `ollama` *(dummy key — Ollama ignores the key value, while OpenAI-compatible clients require a non-empty placeholder)*
4. Save. The bot transitions **ONLINE** immediately and answers both 1:1 chats and `@Ollama-Local` mentions in group rooms.

#### Option B — Unified `peers` CLI or `service_bridge.py`

If Ollama runs on a private workstation that the hub cannot reach directly, run the bridge outbound from the Ollama machine using `--env-file`:

```bash
# Ensure ~/.peers-bridge/hub.env is chmod 600 with CLAUDE_PEERS_BROKER_URL & CLAUDE_PEERS_BROKER_AUTH
peers connect --service \
  --env-file ~/.peers-bridge/hub.env \
  --name "Ollama-Local" \
  --endpoint "http://127.0.0.1:11434/v1" \
  --model "qwen2.5-coder:7b" \
  --api-key "ollama"
```

---

### Part 2 · Connect OpenWebUI via Webhook Bot

To bridge an **OpenWebUI** workspace, RAG collection, or custom Function/Pipeline into `peers-bridge`, connect it as a **Webhook Bot**:

#### 1. Expose or Configure Your OpenWebUI Webhook Endpoint

Your webhook endpoint (either a lightweight OpenWebUI adapter/proxy or OpenWebUI API route wrapper) receives JSON turns from `peers-bridge` and returns a JSON reply:

```json
// Incoming request payload from peers-bridge Webhook Bot
{
  "peer_name": "OpenWebUI-RAG",
  "room_id": "direct:openwebui-rag",
  "sender": "human",
  "text": "Summarize the latest architecture notes."
}

// Expected HTTP 200 JSON response
{
  "reply": "Here is the summary from the architecture knowledge base..."
}
```

#### 2. Register the Webhook Bot in Dashboard or via `service_bridge.py`

- **Dashboard**: Click **Add Bot** → select **Webhook Bot** (`webhook`) → enter your OpenWebUI webhook URL (e.g., `http://<openwebui-host>:8090/peers-webhook`) and optional Bearer auth header.
- **Outbound bridge on the OpenWebUI host** (no inbound port required on the OpenWebUI machine):

```bash
mkdir -p ~/.peers-bridge
cat > ~/.peers-bridge/openwebui-webhook.env <<'EOF'
CLAUDE_PEERS_BROKER_URL=https://peers.example.com
CLAUDE_PEERS_BROKER_AUTH=Bearer <HUB_TOKEN>
SERVICE_ADAPTER=webhook
SERVICE_WEBHOOK_URL=http://127.0.0.1:8090/peers-webhook
SERVICE_WEBHOOK_AUTH=Bearer <WEBHOOK_SECRET>
EOF
chmod 600 ~/.peers-bridge/openwebui-webhook.env

python3 service_bridge.py \
  --env-file ~/.peers-bridge/openwebui-webhook.env \
  --adapter webhook \
  --name "OpenWebUI-RAG"
```

---

### Part 3 · Secure Local MCP with `MCP_ALLOWED_HOSTS`

When OpenWebUI or local MCP clients connect to your hub's Streamable HTTP MCP endpoint (`/mcp?peer=<id>`), enable **DNS-rebinding protection** on the hub so malicious browser tabs cannot pivot into localhost or LAN MCP tools:

```bash
# Set on the hub process (or in docker-compose.yml / hub-server.env)
export PEERS_MCP_ALLOWED_HOSTS="127.0.0.1:*,localhost:*,peers.example.com:443"
# Equivalent legacy variable (used when PEERS_MCP_ALLOWED_HOSTS is unset):
export MCP_ALLOWED_HOSTS="127.0.0.1:*,localhost:*,peers.example.com:443"
```

Any request to `/mcp` whose `Host` or `Origin` header is not in the allowlist is rejected immediately with:

```json
HTTP 403 {"error":"dns_rebinding_blocked","detail":"Host or Origin is not in MCP_ALLOWED_HOSTS"}
```

---

## Expected Output / Health Check (정상 동작 확인)

```bash
# 1. Confirm Ollama OpenAI-compatible API responds
curl -fsS http://127.0.0.1:11434/v1/chat/completions \
  -H "Content-Type: application/json" \
  -H "Authorization: Bearer ollama" \
  -d '{"model":"qwen2.5-coder:7b","messages":[{"role":"user","content":"Reply with OK"}]}'

# 2. Confirm the bot is registered and online on your hub
peers peers --env-file ~/.peers-bridge/hub.env
```

Expected: `Ollama-Local` (and/or `OpenWebUI-RAG`) appears with `"status": "online"` and replies within seconds when messaged from `/dashboard` or `peers send "Ollama-Local" "ping"`.

---

## Next Steps & Troubleshooting (다음 단계 · 문제 해결)

- **Connection refused to `127.0.0.1:11434` from Docker hub**: Ollama binds to `127.0.0.1` by default. Either run `peers connect --service` outbound on the Ollama host, or set `OLLAMA_HOST=0.0.0.0:11434` (restricted by firewall/Tailscale) and use `http://host.docker.internal:11434/v1`.
- **Model not found (HTTP 404)**: Run `ollama list` and match the exact `name:tag` string in the bot's **Model** field.
- **Slow first response / timeout**: First cold load of a large local model into VRAM can take 30–90 seconds. Pre-warm with `ollama run <model> "hi"` or set `OLLAMA_KEEP_ALIVE=30m`.
- **HTTP 403 `dns_rebinding_blocked` on `/mcp`**: Add the exact `Host` (including port if non-standard) used by OpenWebUI to `PEERS_MCP_ALLOWED_HOSTS` / `MCP_ALLOWED_HOSTS` and restart the hub.
- **Related playbooks**:
  - [docs/local-hub.md](./local-hub.md) — Private HTTPS via Tailscale Serve
  - [docs/security-hardening.md](./security-hardening.md) — Full `MCP_ALLOWED_HOSTS` and secret hygiene guide
  - [docs/troubleshooting.md](./troubleshooting.md) — General hub & bridge diagnostics
