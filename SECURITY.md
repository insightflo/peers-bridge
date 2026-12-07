# Security Policy

## Supported Versions

Security fixes are released on the latest minor branch of `peers-bridge`.

| Version | Supported |
| :--- | :---: |
| `0.5.x` | Yes |
| `< 0.5.0` | No |

## Reporting a Vulnerability

**Please do not report security vulnerabilities through public GitHub issues, discussions, or pull requests.**

Instead, report vulnerabilities privately through either of the following channels:

1. **GitHub Security Advisories (Preferred):**
   Open a private report at [https://github.com/insightflo/peers-bridge/security/advisories/new](https://github.com/insightflo/peers-bridge/security/advisories/new).
2. **Email:**
   Send details to [insightflo@gmail.com](mailto:insightflo@gmail.com) with `[SECURITY]` in the subject line.

Please include:

- A clear description of the vulnerability and its potential impact.
- Affected component(s) and version (`GET /health` or git commit SHA).
- Step-by-step reproduction instructions or a minimal proof of concept.
- Any suggested fix or mitigation, if available.

We aim to acknowledge reports within **3 business days** and coordinate disclosure once a fix is ready.

## Self-Hosted Deployment Security Checklist

`peers-bridge` is a 100% self-hosted control plane for your AI agents. Before exposing your hub outside `127.0.0.1`, verify every item below:

- [ ] **Set a strong random `CLAUDE_PEERS_HUB_TOKEN`**: Generate at least 256 bits of entropy (e.g., `openssl rand -hex 32`). The hub **refuses to bind `0.0.0.0`** without a valid token — never use placeholder values or weak passwords.
- [ ] **Protect environment and secret files**: Store `CLAUDE_PEERS_HUB_TOKEN` and provider API keys in files with `chmod 600` permissions (or your PaaS secret manager) and never commit them to version control.
- [ ] **Always terminate TLS (HTTPS)**: Expose remote hubs only over HTTPS (PaaS TLS, Caddy/Nginx reverse proxy, Tailscale Serve, or Cloudflare Tunnel) so bearer tokens, attachments, and messages are encrypted in transit.
- [ ] **Restrict hub data permissions**: Voice provider and service-bot credentials configured through the dashboard are stored in your hub SQLite database (`CLAUDE_PEERS_DB`). Restrict filesystem access to the database and attachment directory (`/data`).
- [ ] **Keep remote self-update disabled by default**: `POST /api/system/update` returns `403` unless `CLAUDE_PEERS_ALLOW_SELF_UPDATE=1` is explicitly enabled. Leave it off unless you control every holder of the hub token.
- [ ] **No inbound ports on worker machines**: Coding CLI and OpenBot bridges connect outbound to the hub. Keep worker hosts behind your firewall/NAT.
- [ ] **Keep hub, bridges, and mobile app updated**: Run `git pull` / pull the latest container image and update bridges via `--self-update` so security fixes apply across all peers.
