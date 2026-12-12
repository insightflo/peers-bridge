FROM oven/bun:1-slim

WORKDIR /app

COPY VERSION broker.remote-hub.ts hubbot_auth.ts hubbot_engine.ts hubbot_ops.ts hubbot_skills.ts hubbot_decision.ts hubbot_routines.ts dashboard.html peers_client.py openbot_bridge.py herdr_bridge.py grokbot_bridge.py service_bridge.py cli_bridge.py ./
COPY skills/peers/SKILL.md ./skills/peers/SKILL.md
COPY scripts/install.sh scripts/install.ps1 ./scripts/
COPY assets/pwa ./assets/pwa
COPY docs/privacy.html ./docs/privacy.html

RUN mkdir -p /data/attachments && chown -R bun:bun /app /data

USER bun

# Leave CLAUDE_PEERS_PORT unset so PaaS providers (Render, Railway, Cloud Run)
# can inject PORT automatically; falls back to 7899 when unset.
ENV CLAUDE_PEERS_HOST=0.0.0.0 \
    CLAUDE_PEERS_DB=/data/peers.db \
    CLAUDE_PEERS_ATTACHMENT_DIR=/data/attachments

EXPOSE 7899
VOLUME ["/data"]

HEALTHCHECK --interval=30s --timeout=5s --start-period=10s --retries=3 \
  CMD bun -e 'const p = process.env.CLAUDE_PEERS_PORT ?? process.env.PORT ?? "7899"; const r = await fetch(`http://127.0.0.1:${p}/health`); process.exit(r.ok ? 0 : 1);'

CMD ["bun", "broker.remote-hub.ts"]
