# Storage, Backup & Restore Playbook (SQLite 저장소 · 무중단 백업 · 복구)

`peers-bridge` stores all hub state — peers, chat rooms, messages, task board cards, approvals, Web Push subscriptions, and UI-configured voice/service settings — in a single embedded **SQLite** database plus an attachments directory.

---

## Why SQLite Instead of Postgres or Supabase? (SQLite 단일 저장소 선택 이유)

A frequent question from self-hosters is why `peers-bridge` uses **SQLite** instead of requiring PostgreSQL or Supabase:

| Dimension | SQLite (peers-bridge) | External Postgres / Supabase |
| :--- | :--- | :--- |
| **Deployment** | Zero-ops single binary or single container (`bun broker.remote-hub.ts`) | Separate DB server, connection pooler, credentials, network rules |
| **Monthly cost** | **$0** (uses local disk or single `/data` volume) | Extra managed DB tier or second container RAM overhead |
| **Latency** | Sub-millisecond local reads/writes in WAL mode | Network round-trip on every heartbeat, poll, and SSE wake |
| **Backup & migration** | One atomic online snapshot (`VACUUM INTO`) + `attachments/` | `pg_dump` / WAL archiving + role/extension management |
| **Offline / local PC** | Works identically on a laptop, Raspberry Pi, or cloud VPS | Requires cloud account or local Postgres daemon |

For a personal or small-team AI agent control plane (tens to hundreds of peers and thousands of messages/day), SQLite in WAL mode handles concurrent hub reads and writes effortlessly without operational overhead.

---

## Prerequisites (사전 준비)

- Access to the host or container where `peers-bridge` runs.
- `sqlite3` CLI installed on the host (or `bun` inside the official container image).
- Know your configured data paths (from `.env` or `docker-compose.yml`):
  - `CLAUDE_PEERS_DB` — default `/data/peers.db` in Docker (`~/.claude-peers.db` when run locally without env vars).
  - `CLAUDE_PEERS_ATTACHMENT_DIR` — default `/data/attachments`.

> [!WARNING]
> **Never copy a live SQLite database with plain `cp /data/peers.db`** while the broker is running. In WAL mode, committed transactions sit in `peers.db-wal` and `peers.db-shm`; a raw file copy can produce a corrupted or truncated backup. Always use `VACUUM INTO` or `.backup`.

---

## Copy-Ready Commands (복사해 바로 실행)

### 1. Online Safe SQLite Snapshot (Zero Downtime)

#### Method A — `VACUUM INTO` (Recommended: compacted, single clean file)

```bash
mkdir -p /backup
chmod 700 /backup
STAMP="$(date -u +%Y%m%dT%H%M%SZ)"

sqlite3 /data/peers.db "VACUUM INTO '/backup/peers-${STAMP}.db';"
chmod 600 "/backup/peers-${STAMP}.db"
```

#### Method B — SQLite `.backup` API

```bash
sqlite3 /data/peers.db ".backup '/backup/peers-${STAMP}.db'"
chmod 600 "/backup/peers-${STAMP}.db"
```

#### Method C — Inside a Running Docker / Coolify Container

```bash
STAMP="$(date -u +%Y%m%dT%H%M%SZ)"
mkdir -p ./backups
chmod 700 ./backups

docker compose exec -T peers-bridge bun -e \
  "import { Database } from 'bun:sqlite'; new Database('/data/peers.db').exec(\"VACUUM INTO '/tmp/peers-backup.db'\");"
docker compose cp peers-bridge:/tmp/peers-backup.db "./backups/peers-${STAMP}.db"
docker compose exec -T peers-bridge rm -f /tmp/peers-backup.db
chmod 600 "./backups/peers-${STAMP}.db"
```

### 2. Back Up the Attachments Directory

Messages reference uploaded images, reports, and audio clips stored under `CLAUDE_PEERS_ATTACHMENT_DIR` (`/data/attachments`):

```bash
# Local / bare-metal host
tar -czf "/backup/attachments-${STAMP}.tar.gz" -C /data attachments
chmod 600 "/backup/attachments-${STAMP}.tar.gz"

# Or from Docker volume
docker compose exec -T peers-bridge tar -czf - -C /data attachments \
  > "./backups/attachments-${STAMP}.tar.gz"
chmod 600 "./backups/attachments-${STAMP}.tar.gz"
```

> [!CAUTION]
> Always store backups with `chmod 600` (or encrypt them with `age`/`gpg` before uploading to S3/R2/Backblaze). `peers.db` contains chat history and any voice/service API keys configured via the dashboard's `hub_settings` table.

### 3. Safe Restore Steps (안전 복구 절차)

```bash
# 1. Verify backup integrity BEFORE touching production data
sqlite3 "/backup/peers-${STAMP}.db" "PRAGMA integrity_check;"

# 2. Stop the hub cleanly so no process holds open WAL handles
docker compose stop peers-bridge
# (or on systemd: sudo systemctl stop claude-peers-broker)

# 3. Preserve current files as a safety rollback copy
mv /data/peers.db "/data/peers.db.old-${STAMP}" 2>/dev/null || true
rm -f /data/peers.db-wal /data/peers.db-shm

# 4. Restore the verified SQLite snapshot and attachments
cp "/backup/peers-${STAMP}.db" /data/peers.db
tar -xzf "/backup/attachments-${STAMP}.tar.gz" -C /data

# 5. Ensure permissions match the hub runtime user (UID 1000 / bun in Docker)
chmod 600 /data/peers.db
# chown -R 1000:1000 /data   # uncomment if using a Docker host bind mount

# 6. Restart the hub
docker compose start peers-bridge
# (or on systemd: sudo systemctl start claude-peers-broker)
```

---

## Expected Output / Health Check (정상 동작 확인)

Verify both the snapshot integrity and the restored hub:

```bash
# Snapshot check — must print exactly: ok
sqlite3 "/backup/peers-${STAMP}.db" "PRAGMA integrity_check;"

# Hub health after restore
curl -fsS http://127.0.0.1:7899/health
```

Expected outputs:

```text
ok
{"status":"ok","version":"0.8.x","peers":0}
```

Open `/dashboard` and confirm recent chat threads, task cards, and attached files load normally.

---

## Next Steps & Troubleshooting (다음 단계 · 문제 해결)

- **Automate nightly snapshots**: Schedule a daily `cron` or systemd timer running the `VACUUM INTO` + `tar` commands above, keeping 7–14 days of rolling backups and syncing encrypted archives off-host.
- **`database is locked` during snapshot**: Add a busy timeout before running the snapshot:
  ```bash
  sqlite3 /data/peers.db "PRAGMA busy_timeout = 10000; VACUUM INTO '/backup/peers.db';"
  ```
- **Restored hub shows old messages or SQLite malformed error**: You forgot to remove stale `/data/peers.db-wal` and `/data/peers.db-shm` files while the broker was stopped. Stop the broker, delete `-wal`/`-shm`, restore the snapshot again, and restart.
- **Attachments missing after restore**: Confirm `CLAUDE_PEERS_ATTACHMENT_DIR` matches the extracted directory path (`/data/attachments`) and that retention (`CLAUDE_PEERS_ATTACHMENT_RETENTION_HOURS`, default `168` hours) has not already garbage-collected older files.
- **Related playbooks**:
  - [docs/coolify.md](./coolify.md) — Zero-data-loss container redeploys
  - [docs/security-hardening.md](./security-hardening.md) — Protecting secrets inside `/data` and env files
  - [docs/troubleshooting.md](./troubleshooting.md) — General diagnostics
