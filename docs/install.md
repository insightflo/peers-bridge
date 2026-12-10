# Cross-Platform Installer Reference (크로스플랫폼 설치 스크립트 레퍼런스)

Complete reference for installing, verifying, configuring, and uninstalling the unified `peers` Go CLI binary and Linux OpenBot host services across macOS, Linux, and Windows.

---

## Prerequisites (사전 준비)

- **macOS / Linux (`scripts/install.sh`)**: `sh`, `curl`, `awk`, `sed`, and either `sha256sum` or `shasum`. Supported targets: `darwin/arm64`, `linux/amd64`, `linux/arm64`.
- **Windows (`scripts/install.ps1`)**: Windows 10/11 (x64 / `AMD64`) with PowerShell 5.1+ or PowerShell 7+.
- **Linux OpenBot Host (`scripts/install-openbot-host-linux.sh`)**: Linux with `bash`, `curl`, and `systemd --user` (`systemctl --user`).
- *(Optional)* A `chmod 600` hub env file (`~/.peers-bridge/hub.env` or `~/.config/peers-bridge/hub.env`) so the installer can fetch the version-matched binary directly from your hub's `/api/bundle/` before falling back to GitHub Releases.

---

## Copy-Ready Commands (복사해 바로 실행)

### 1. macOS & Linux — `scripts/install.sh`

```bash
# Standard install to ~/.local/bin/peers
curl -fsSL https://raw.githubusercontent.com/insightflo/peers-bridge/main/scripts/install.sh | sh

# Safer two-step inspect & run (supports flags such as --help, --dry-run, --install-dir, --uninstall, --strict)
curl -fsSL https://raw.githubusercontent.com/insightflo/peers-bridge/main/scripts/install.sh -o /tmp/peers-install.sh
sh /tmp/peers-install.sh --help
sh /tmp/peers-install.sh --dry-run
sh /tmp/peers-install.sh --install-dir "$HOME/.local/bin"
rm -f /tmp/peers-install.sh
```

### 2. Windows PowerShell — `scripts/install.ps1`

```powershell
# Standard install to %LOCALAPPDATA%\peers-bridge\bin\peers.exe
irm https://raw.githubusercontent.com/insightflo/peers-bridge/main/scripts/install.ps1 | iex

# Download locally first to inspect or pass flags / custom env vars
Invoke-WebRequest -Uri "https://raw.githubusercontent.com/insightflo/peers-bridge/main/scripts/install.ps1" -OutFile "$env:TEMP\peers-install.ps1"
$env:PEERS_INSTALL_DIR = "$env:LOCALAPPDATA\peers-bridge\bin"
& "$env:TEMP\peers-install.ps1"
```

> [!TIP]
> After `install.ps1` adds `%LOCALAPPDATA%\peers-bridge\bin` to your User `PATH`, **open a new PowerShell window** (or refresh `$env:Path`) so `peers` resolves cleanly.

### 3. Linux OpenBot 24/7 Host — `scripts/install-openbot-host-linux.sh`

```bash
# Always preview the full install plan first with --dry-run (zero side effects)
bash scripts/install-openbot-host-linux.sh --help
bash scripts/install-openbot-host-linux.sh \
  --dry-run \
  --name "OpenBot-Linux" \
  --broker-url "https://peers.example.com" \
  --vnc

# Run the real install using credentials from a chmod 600 env file (never paste raw tokens into shell history)
set -a; source ~/.peers-bridge/hub.env; set +a
bash scripts/install-openbot-host-linux.sh \
  --name "OpenBot-Linux" \
  --broker-url "$CLAUDE_PEERS_BROKER_URL" \
  --broker-auth "$CLAUDE_PEERS_BROKER_AUTH" \
  --vnc
```

---

## Environment Variables (환경 변수 레퍼런스)

All three installers respect these environment variables without requiring secrets on command-line arguments:

| Environment Variable | Applies To | Default | Purpose |
| :--- | :--- | :--- | :--- |
| `PEERS_INSTALL_DIR` | `install.sh`, `install.ps1` | `~/.local/bin` (POSIX) / `%LOCALAPPDATA%\peers-bridge\bin` (Windows) | Target directory where `peers` / `peers.exe` is installed atomically. |
| `PEERS_RELEASE_BASE_URL` | `install.sh`, `install.ps1` | `https://github.com/insightflo/peers-bridge/releases/latest/download` | Custom mirror or release base URL hosting `peers-<os>-<arch>` and `peers-checksums.txt`. |
| `PEERS_ENV_FILE` | `install.sh`, `install.ps1`, `peers` CLI | `~/.peers-bridge/hub.env` | Primary `chmod 600` env file checked first for `CLAUDE_PEERS_BROKER_URL` and `CLAUDE_PEERS_BROKER_AUTH`. |
| `PEERS_BRIDGE_ENV_FILE` | `install.sh`, `install.ps1`, `install-openbot-host-linux.sh`, bridges | `~/.config/peers-bridge/hub.env` | Secondary `chmod 600` env file fallback (also written into generated systemd units). |
| `CLAUDE_PEERS_BROKER_URL` | All installers | *(from env file)* | Hub base URL used to download version-matched binaries from `/api/bundle/`. |
| `CLAUDE_PEERS_BROKER_AUTH` / `CLAUDE_PEERS_HUB_TOKEN` | All installers | *(from env file)* | Hub Bearer credential read from `chmod 600` env files; passed to `curl --config -` stdin so tokens never appear in `ps` argv. |

---

## Installer Flags Reference (설치 스크립트 플래그)

### Unified Binary Installers (`scripts/install.sh` · `scripts/install.ps1`)

| Flag | Purpose |
| :--- | :--- |
| `--help` (`-h`) | Print usage, supported platforms, environment variables, and exit `0`. |
| `--dry-run` | Resolve platform, download source (hub vs release), and target install path without modifying the filesystem. |
| `--install-dir <path>` | Override the installation directory (equivalent to `PEERS_INSTALL_DIR=<path>`). |
| `--uninstall` | Remove the installed `peers` / `peers.exe` binary cleanly from the install directory. |
| `--strict` | Fail closed instead of falling back when the primary hub bundle source or strict verification preconditions are unmet. |

### Linux OpenBot Host Installer (`scripts/install-openbot-host-linux.sh`)

| Flag | Purpose |
| :--- | :--- |
| `-h`, `--help` | Print all options and exit `0`. |
| `--dry-run` | Print every planned package, download, env file (`chmod 600`), and systemd unit without modifying the host. |
| `--repo <dir>` | Path to `peers-bridge` checkout containing `openbot_bridge.py`. |
| `--name <alias>` | Host alias registered with the hub (default: `openbot-<hostname>`). |
| `--broker-url <url>` | Hub base URL (`https://...` or `http://127.0.0.1:7899`). |
| `--broker-auth <val>` | Hub token or `Bearer <HUB_TOKEN>` value (written to `chmod 600` env file; never printed). |
| `--version <tag>` | Specific OpenBot release tag (default: latest GitHub release). |
| `--dest <dir>` | OpenBot install directory (default: `~/.local/opt/openbot`). |
| `--no-packages` | Skip apt/dnf package installation and only check prerequisites. |
| `--vnc` | Also install and enable localhost-bound `x11vnc` on `:99` for one-time GUI login. |
| `--force-duplicate-openbot` | Override the duplicate `openbot.service` crash-loop guard (use only if intentional). |

---

## SHA-256 Checksum Verification (무결성 검증)

Both `scripts/install.sh` and `scripts/install.ps1` **always verify SHA-256 checksums before moving the binary into place** and refuse to install on any mismatch:

1. **Hub bundle source (tried first when `CLAUDE_PEERS_BROKER_URL` is configured)**:
   - Fetches `<hub>/api/bundle/manifest` (with `Authorization` passed via stdin config on POSIX, never on argv).
   - Reads `files["peers-<os>-<arch>"].sha256`, downloads `<hub>/api/bundle/peers-<os>-<arch>`, computes local SHA-256 (`sha256sum` / `shasum -a 256` / `Get-FileHash -Algorithm SHA256`), and aborts on mismatch.
2. **GitHub Release fallback (`PEERS_RELEASE_BASE_URL`)**:
   - Downloads `peers-<os>-<arch>` and `peers-checksums.txt`, extracts the matching 64-hex SHA-256 line, verifies the downloaded binary, and aborts on mismatch.
3. **Atomic installation**:
   - Writes to a temporary file inside `PEERS_INSTALL_DIR`, sets `chmod 0755` (POSIX), and atomically moves it over `peers` / `peers.exe`.

You can also verify an already-installed binary manually at any time:

```bash
# macOS
shasum -a 256 "$(command -v peers)"

# Linux
sha256sum "$(command -v peers)"

# Or inspect version + SHA-256 directly via peers doctor
peers doctor --env-file ~/.peers-bridge/hub.env --cdp off --json
```

---

## Expected Output / Health Check (정상 동작 확인)

```bash
peers --version
peers doctor --env-file ~/.peers-bridge/hub.env --cdp off --json
```

Expected install confirmation line:

```text
Installed peers 0.8.x to /home/user/.local/bin/peers (hub source)
```

(Or `(release source)` when installed without a pre-configured hub env file.)

---

## Next Steps & Troubleshooting (다음 단계 · 문제 해결)

- **`~/.local/bin` not in `PATH` on macOS/Linux**:
  ```bash
  echo 'export PATH="$HOME/.local/bin:$PATH"' >> ~/.zshrc   # or ~/.bashrc
  source ~/.zshrc
  ```
- **Windows `peers` not found after `install.ps1`**: Open a fresh PowerShell window so the updated User `PATH` takes effect.
- **macOS `launchd` cannot find `peers`**: Use the absolute path (e.g., `/Users/<user>/.local/bin/peers`) in your `.plist` `ProgramArguments`.
- **Keep updated later**: Run `peers self-update --check` and `peers self-update` (uses the same `/api/bundle/manifest` SHA-256 check).
- **Related playbooks**:
  - [docs/troubleshooting.md](./troubleshooting.md) — Gatekeeper, PATH, 401/403, and SSE fixes
  - [docs/security-hardening.md](./security-hardening.md) — `chmod 600` env files and token rotation
  - [skills/peers/SKILL.md](../skills/peers/SKILL.md) — Day-to-day CLI flags and agent usage
