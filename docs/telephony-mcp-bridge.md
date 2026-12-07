# Telephony MCP Bridge & Webhook Safety Guide

This guide describes how to connect a 010 phone/SMS/RCS automation agent such as `android-call-agent` to a self-hosted `peers-bridge` hub without giving telephony traffic permission to wake bots or mutate Task Board state.

## Architecture

```text
Android phone / 010 number
  └─ android-call-agent
       ├─ Streamable HTTP MCP client ──> <hub>/mcp
       └─ admin_webhook event POST ────> <hub>/api/webhooks/telephony
                                            └─ direct human summary + push/alert stream
```

Use the MCP endpoint only for explicitly approved agent operations. Use the telephony webhook for completed/missed calls, inbound SMS/RCS, outbound SMS reports, and voicemail summaries. Webhook summaries are inserted directly as human-facing system-note-style reports: they do **not** wake the attributed bot, update `last_seen`, flip Task Board cards, or fan out bot-relay group messages.

## Mandatory outbound safety guardrails

Never let an agent place arbitrary calls or send arbitrary SMS/RCS messages.

1. **`dry_run=true` pre-validation**: before any real outbound call/SMS dispatch, send the exact payload with `dry_run: true` and verify the formatted summary, target, and room returned by the hub.
2. **Explicit recipient whitelist**: configure and enforce `CALL_ALLOWED_NUMBERS` and `SMS_ALLOWED_NUMBERS` in the telephony agent. Never dial or text a number that is not explicitly approved in the relevant whitelist.
3. **Hourly outbound rate cap**: enforce `PEERS_TELEPHONY_MAX_PER_HOUR` on the hub (default `60`, clamped to `1..1000`). For outbound voice calls, use a stricter local cap, recommended **10 or fewer calls/hour**.
4. **Human approval gate**: require explicit human approval immediately before the first real outbound 010 call/SMS and whenever the recipient, script, or purpose materially changes.
5. **No unsolicited communication**: do not place unsolicited marketing, probing, or repeated calls/SMS. Stop on failure, ambiguity, recipient opt-out, or missing approval.

## Webhook ingestion

Point the telephony agent's `admin_webhook` at:

```text
POST <hub>/api/webhooks/telephony
```

Authentication accepts either:

- the normal hub credential: `Authorization: Bearer <CLAUDE_PEERS_HUB_TOKEN>`, or
- the dedicated secret in `PEERS_TELEPHONY_WEBHOOK_SECRET`, supplied as one of:
  - `X-Telephony-Secret: <secret>`
  - `X-Webhook-Secret: <secret>`
  - `Authorization: Bearer <secret>`

The dedicated secret is valid **only** for `POST /api/webhooks/telephony`; it never weakens authentication on any other `/api/*` route. Always configure `PEERS_TELEPHONY_WEBHOOK_SECRET` to a distinct random secret different from `CLAUDE_PEERS_HUB_TOKEN`. If neither the hub token nor the telephony secret is configured/provided correctly, the endpoint returns `401 {"error":"unauthorized"}`. As with other `/api/*` routes, requests must send `Content-Type: application/json`, and browser requests carrying a mismatched cross-origin `Origin` header are rejected (`403 origin_mismatch`).

### Example event

```bash
curl -X POST "$HUB/api/webhooks/telephony" \
  -H 'Content-Type: application/json' \
  -H "X-Telephony-Secret: $PEERS_TELEPHONY_WEBHOOK_SECRET" \
  -d '{
    "event_type": "call_completed",
    "direction": "inbound",
    "phone": "010-1234-5678",
    "duration_sec": 83,
    "summary": "Caller asked whether the 2pm maintenance window is confirmed.",
    "peer_id": "phonebot",
    "dry_run": true
  }'
```

A dry run returns the exact formatted summary without writing a message or sending push notifications:

```json
{
  "ok": true,
  "dry_run": true,
  "summary": "📞 전화/문자 알림 · 통화 완료 / Call Completed ...",
  "target_id": "<human-peer-id-or-dashboard>",
  "room_id": "direct:<bot-id>"
}
```

When `dry_run` is omitted or false, the hub stores the formatted Korean/bilingual summary in the attributed bot's 1:1 room (`direct:<bot-id>`, or `all` for unattributed system reports), notifies the primary human operator, and emits Web Push plus alert-stream frames. Counterparty phone numbers are trimmed and partially masked before display.

Supported event types are `call_completed`, `call_missed`, `call_started`, `sms_received`, `sms_sent`, `rcs_received`, and `voicemail`; omitted or unrecognized values fall back to a sanitized `telephony_event`-style label. `summary`, `text`, `body`, or `transcript_summary` is required unless a counterparty is present. `duration_sec` must be finite and non-negative when supplied.

Non-dry-run deliveries share a sliding one-hour in-memory rate limit. Configure it with:

```bash
export PEERS_TELEPHONY_MAX_PER_HOUR=60
```

When the cap is reached the endpoint returns `429 {"ok":false,"error":"rate_limit_exceeded"}`. Dry-run validation never consumes this quota.

## Securing remote `/mcp` against DNS rebinding

Remote MCP access is backward compatible when no allowlist is configured. To restrict which browser/origin hosts may use the endpoint, set either variable (`PEERS_MCP_ALLOWED_HOSTS` takes precedence only when non-empty):

```bash
export PEERS_MCP_ALLOWED_HOSTS='127.0.0.1:*,localhost:*,peers.example.com:443'
# or legacy fallback:
export MCP_ALLOWED_HOSTS='127.0.0.1:*,peers.example.com'
```

Entries are comma-separated host rules:

- `example.com` — match that hostname on any request port
- `example.com:7899` — exact hostname and port
- `example.com:*` — explicit wildcard port
- `::1`, `[::1]`, `[::1]:*` — IPv6 loopback forms

When configured, the hub validates the request `Host` and, when present, the `Origin` host before any MCP method handling. Malformed hosts/origins, wildcard ports in incoming requests, non-HTTP(S) origins, and mismatches fail closed with:

```json
HTTP 403 {"error":"dns_rebinding_blocked","detail":"Host or Origin is not in MCP_ALLOWED_HOSTS"}
```

Default ports are normalized for both `Host` and `Origin`, so `peers.example.com:443` matches standard HTTPS clients sending portless `Host: peers.example.com` and `Origin: https://peers.example.com`, while still rejecting non-default ports such as `peers.example.com:7899`. For simpler configs across ports, use bare `peers.example.com` or `peers.example.com:*`.
