#!/usr/bin/env bash
set -euo pipefail

TAG='[openbot-host]'
RELEASES_API='https://api.github.com/repos/nightly-labs/openbot/releases'
DEFAULT_BROKER_URL='http://127.0.0.1:7899'

say() {
    printf '%s %s\n' "$TAG" "$*"
}

warn() {
    printf '%s %s\n' "$TAG" "$*" >&2
}

die() {
    warn "$*"
    exit 1
}

usage() {
    cat <<'EOF'
Usage: install-openbot-host-linux.sh [options]

Options:
  --repo <dir>        Repository checkout containing openbot_bridge.py
  --name <alias>      Host alias registered with the broker
  --broker-url <url>  Broker base URL
  --broker-auth <v>   Broker token or full Authorization value (never printed)
  --version <tag>     OpenBot release tag (default: latest GitHub release)
  --dest <dir>        OpenBot install directory
  --no-packages       Check required packages without installing them
  --vnc               Also install and enable x11vnc on display :99
  --strict            Fail with exit 1 if optional post-install checks fail (e.g. missing VNC password file)
  --force-duplicate-openbot
                      Allow installing peers-openbot.service even if openbot.service exists
  --uninstall         Stop/disable and remove only the OpenBot host user systemd units installed by this script
  --dry-run           Print all actions without side effects
  -h, --help          Show this help
EOF
}

REPO=''
NAME=''
BROKER_URL=$DEFAULT_BROKER_URL
BROKER_AUTH=''
VERSION=''
DEST="$HOME/.local/opt/openbot"
NO_PACKAGES=0
VNC=0
STRICT=0
FORCE_DUPLICATE_OPENBOT=0
UNINSTALL=0
DRY_RUN=0

while [ $# -gt 0 ]; do
    case "$1" in
        --repo)
            [ $# -ge 2 ] || die '--repo needs a directory'
            REPO=$2
            shift 2
            ;;
        --repo=*) REPO=${1#*=}; shift ;;
        --name)
            [ $# -ge 2 ] || die '--name needs a value'
            NAME=$2
            shift 2
            ;;
        --name=*) NAME=${1#*=}; shift ;;
        --broker-url)
            [ $# -ge 2 ] || die '--broker-url needs a URL'
            BROKER_URL=$2
            shift 2
            ;;
        --broker-url=*) BROKER_URL=${1#*=}; shift ;;
        --broker-auth)
            [ $# -ge 2 ] || die '--broker-auth needs a value'
            BROKER_AUTH=$2
            shift 2
            ;;
        --broker-auth=*) BROKER_AUTH=${1#*=}; shift ;;
        --version)
            [ $# -ge 2 ] || die '--version needs a tag'
            VERSION=$2
            shift 2
            ;;
        --version=*) VERSION=${1#*=}; shift ;;
        --dest)
            [ $# -ge 2 ] || die '--dest needs a directory'
            DEST=$2
            shift 2
            ;;
        --dest=*) DEST=${1#*=}; shift ;;
        --no-packages) NO_PACKAGES=1; shift ;;
        --vnc) VNC=1; shift ;;
        --strict) STRICT=1; shift ;;
        --force-duplicate-openbot) FORCE_DUPLICATE_OPENBOT=1; shift ;;
        --uninstall) UNINSTALL=1; shift ;;
        --dry-run) DRY_RUN=1; shift ;;
        -h|--help) usage; exit 0 ;;
        *) die "unknown option: $1" ;;
    esac
done

MANAGED_UNITS='peers-openbot-bridge.service peers-openbot.service peers-xvfb.service peers-x11vnc.service'

if [ $UNINSTALL -eq 1 ]; then
    if [ -z "${HOME:-}" ] || [ "$HOME" = '/' ]; then
        die 'refusing to uninstall with an empty or root HOME directory'
    fi
    UNIT_DIR="$HOME/.config/systemd/user"
    if [ $DRY_RUN -eq 1 ]; then
        say 'dry-run: no systemd state or unit files will be changed'
        for unit in $MANAGED_UNITS; do
            say "would run: systemctl --user disable --now $unit"
            unit_path="$UNIT_DIR/$unit"
            if [ -e "$unit_path" ] || [ -L "$unit_path" ]; then
                say "would remove unit file: $unit_path"
            else
                say "unit file already absent: $unit_path"
            fi
        done
        say 'would run: systemctl --user daemon-reload'
        say 'uninstall dry-run completed'
        exit 0
    fi

    [ "$(uname -s)" = 'Linux' ] || die 'this uninstaller supports Linux; use --dry-run to inspect the plan on other systems'
    command -v systemctl >/dev/null 2>&1 || die 'systemctl is required'
    systemctl --user show-environment >/dev/null 2>&1 || die 'systemctl --user is unavailable; start a user session or fix systemd user support first'

    removed_any=0
    for unit in $MANAGED_UNITS; do
        systemctl --user disable --now "$unit" >/dev/null 2>&1 || true
        unit_path="$UNIT_DIR/$unit"
        if [ -f "$unit_path" ] || [ -L "$unit_path" ]; then
            rm -f "$unit_path"
            say "removed unit file: $unit_path"
            removed_any=1
        else
            say "unit file already absent: $unit_path"
        fi
    done
    systemctl --user daemon-reload
    if [ $removed_any -eq 1 ]; then
        say 'uninstall completed (OpenBot user config and env files were left untouched)'
    else
        say 'uninstall completed (no managed OpenBot host unit files were present)'
    fi
    exit 0
fi

reject_newlines() {
    case "$1" in
        *$'\n'*|*$'\r'*) die "$2 must not contain newlines" ;;
    esac
}

reject_newlines "$REPO" '--repo'
reject_newlines "$NAME" '--name'
reject_newlines "$BROKER_URL" '--broker-url'
reject_newlines "$BROKER_AUTH" '--broker-auth'
reject_newlines "$VERSION" '--version'
reject_newlines "$DEST" '--dest'

if [ -z "$REPO" ]; then
    SCRIPT_DIR=$(cd "$(dirname "$0")" && pwd -P)
    REPO=$(cd "$SCRIPT_DIR/.." && pwd -P)
else
    [ -d "$REPO" ] || die "--repo does not exist: $REPO"
    REPO=$(cd "$REPO" && pwd -P)
fi

if [ -z "$NAME" ]; then
    HOST_SHORT=$(hostname -s 2>/dev/null || hostname 2>/dev/null || printf 'host')
    HOST_SLUG=$(printf '%s' "$HOST_SHORT" | tr '[:upper:]' '[:lower:]' | tr -c 'a-z0-9\n' '-')
    NAME="openbot-$HOST_SLUG"
fi

validate_alias() {
    val=$1
    if command -v python3 >/dev/null 2>&1; then
        python3 -c '
import sys, unicodedata
s = unicodedata.normalize("NFKC", sys.argv[1]).strip()
if not s or len(s) > 64:
    sys.exit(1)
def is_ln(ch):
    return unicodedata.category(ch).startswith(("L", "N"))
if not is_ln(s[0]):
    sys.exit(1)
allowed_punct = set("._@ -")
if any(not (is_ln(ch) or ch in allowed_punct) for ch in s[1:]):
    sys.exit(1)
' "$val"
        return $?
    fi
    [ ${#val} -ge 1 ] && [ ${#val} -le 64 ] && printf '%s' "$val" | grep -q '^[[:alnum:]][[:alnum:] ._@-]*$'
}

if ! validate_alias "$NAME"; then
    die "invalid --name '$NAME': use 1-64 characters starting with a letter or digit (Unicode/Korean, ASCII, spaces, or . _ @ -)"
fi

case "$DEST" in
    /*) ;;
    *) DEST="$PWD/$DEST" ;;
esac
DEST=${DEST%/}

if [ $DRY_RUN -eq 0 ]; then
    [ "$(uname -s)" = 'Linux' ] || die 'this installer supports Linux; use --dry-run to inspect the plan on other systems'
    command -v systemctl >/dev/null 2>&1 || die 'systemctl is required'
    systemctl --user show-environment >/dev/null 2>&1 || die 'systemctl --user is unavailable; start a user session or fix systemd user support first'
    [ -f "$REPO/openbot_bridge.py" ] || die "openbot_bridge.py not found in repo: $REPO"
    if [ $FORCE_DUPLICATE_OPENBOT -eq 0 ]; then
        CONFLICT_UNIT=''
        for scope in '' '--user'; do
            if [ -n "$scope" ]; then
                st_act=$(systemctl --user is-active openbot.service 2>/dev/null || true)
                st_ena=$(systemctl --user is-enabled openbot.service 2>/dev/null || true)
            else
                st_act=$(systemctl is-active openbot.service 2>/dev/null || true)
                st_ena=$(systemctl is-enabled openbot.service 2>/dev/null || true)
            fi
            case "$st_act:$st_ena" in
                active:*|activating:*|reloading:*|*:enabled|*:enabled-runtime)
                    CONFLICT_UNIT="${scope:-system} openbot.service (active=$st_act, enabled=$st_ena)"
                    break
                    ;;
            esac
        done
        if [ -n "$CONFLICT_UNIT" ]; then
            die "conflict: $CONFLICT_UNIT is already active or enabled and shares ~/.config/OpenBot. Running both openbot.service and peers-openbot.service causes crash-loop CPU overheating. Disable openbot.service first, or pass --force-duplicate-openbot."
        fi
    fi
else
    say 'dry-run: no packages, files, downloads, or systemd state will be changed'
fi

MACHINE=$(uname -m)
case "$MACHINE" in
    aarch64|arm64)
        ARCH=arm64
        ASSET_TOKEN=arm64
        ;;
    x86_64|amd64)
        ARCH=x64
        ASSET_TOKEN=x86_64
        ;;
    *) die "unsupported architecture: $MACHINE" ;;
esac

ENV_DIR="$HOME/.config/peers-bridge"
ENV_FILE="$ENV_DIR/openbot-$NAME.env"
UNIT_DIR="$HOME/.config/systemd/user"
VNC_PASSWD="$HOME/.config/openbot/vnc.passwd"
CLI_PATH="$DEST/squashfs-root/resources/cli/openbot-cli.mjs"
APP_IMAGE="$DEST/OpenBot.AppImage"
VERSION_FILE="$DEST/VERSION"

say "plan: repo=$REPO dest=$DEST name=$NAME broker-url=$BROKER_URL arch=$ARCH"
say 'package plan: Xvfb, FUSE2 (dnf: fuse fuse-libs; apt: libfuse2 or libfuse2t64), Electron runtime libraries (GTK3 and friends); x11vnc is included only with --vnc'

fuse2_present() {
    command -v ldconfig >/dev/null 2>&1 || return 2
    ldconfig -p 2>/dev/null | grep -q 'libfuse\.so\.2'
}

fuse2_state() {
    if fuse2_present; then
        printf 'present'
    else
        rc=$?
        if [ "$rc" -eq 2 ]; then
            printf 'unknown'
        else
            printf 'missing'
        fi
    fi
}

install_packages() {
    missing_items=''
    need_xvfb=0
    need_fuse=0
    need_electron=0
    need_x11vnc=0

    if command -v Xvfb >/dev/null 2>&1; then
        say 'check: Xvfb is present'
    else
        need_xvfb=1
        missing_items="$missing_items Xvfb"
    fi

    FUSE_STATE=$(fuse2_state)
    case "$FUSE_STATE" in
        present) say 'check: FUSE2 runtime library is present' ;;
        unknown) say 'check: ldconfig is unavailable, so FUSE2 detection was skipped' ;;
        missing)
            need_fuse=1
            missing_items="$missing_items FUSE2"
            ;;
    esac

    # Electron (OpenBot) needs GTK3 and friends that minimal server images omit;
    # without libgtk-3.so.0 the AppImage mount helper exits 127.
    if command -v ldconfig >/dev/null 2>&1 && ldconfig -p 2>/dev/null | grep -q 'libgtk-3\.so\.0'; then
        say 'check: GTK3 runtime library is present'
    else
        need_electron=1
        missing_items="$missing_items Electron-runtime-libs"
    fi

    if [ $VNC -eq 1 ]; then
        if command -v x11vnc >/dev/null 2>&1; then
            say 'check: x11vnc is present'
        else
            need_x11vnc=1
            missing_items="$missing_items x11vnc"
        fi
    fi

    if [ $need_xvfb -eq 0 ] && [ $need_fuse -eq 0 ] && [ $need_electron -eq 0 ] && [ $need_x11vnc -eq 0 ]; then
        say 'packages: all required binaries/libraries are already present'
        return 0
    fi

    if [ $NO_PACKAGES -eq 1 ]; then
        warn "missing required packages:$missing_items; --no-packages was requested, so continuing without installing them"
        return 0
    fi

    if command -v dnf >/dev/null 2>&1; then
        pkgs=''
        [ $need_xvfb -eq 1 ] && pkgs="$pkgs xorg-x11-server-Xvfb"
        if [ $need_fuse -eq 1 ]; then
            pkgs="$pkgs fuse fuse-libs"
        fi
        [ $need_electron -eq 1 ] && pkgs="$pkgs gtk3 libnotify libXScrnSaver libgbm alsa-lib nss at-spi2-atk libdrm libxkbcommon libXcomposite libXdamage libXrandr"
        [ $need_x11vnc -eq 1 ] && pkgs="$pkgs x11vnc"
        if [ $DRY_RUN -eq 1 ]; then
            say "would run: sudo dnf install -y$pkgs"
        else
            say "installing packages with sudo dnf install -y$pkgs"
            # shellcheck disable=SC2086
            sudo dnf install -y $pkgs
        fi
    elif command -v apt-get >/dev/null 2>&1; then
        fuse_pkg=libfuse2
        if command -v apt-cache >/dev/null 2>&1 && ! apt-cache show libfuse2 >/dev/null 2>&1; then
            fuse_pkg=libfuse2t64
        fi
        pkgs=''
        [ $need_xvfb -eq 1 ] && pkgs="$pkgs xvfb"
        [ $need_fuse -eq 1 ] && pkgs="$pkgs $fuse_pkg"
        [ $need_electron -eq 1 ] && pkgs="$pkgs libgtk-3-0 libnotify4 libxss1 libgbm1 libasound2 libnss3 libatk-bridge2.0-0 libdrm2 libxkbcommon0 libxcomposite1 libxdamage1 libxrandr2"
        [ $need_x11vnc -eq 1 ] && pkgs="$pkgs x11vnc"
        if [ $DRY_RUN -eq 1 ]; then
            say "would run: sudo apt-get update"
            say "would run: sudo apt-get install -y$pkgs"
        else
            say "installing packages with sudo apt-get install -y$pkgs"
            sudo apt-get update
            # shellcheck disable=SC2086
            sudo apt-get install -y $pkgs
        fi
    else
        if [ $DRY_RUN -eq 1 ]; then
            say 'would install missing packages with dnf (xorg-x11-server-Xvfb fuse fuse-libs gtk3 libnotify … x11vnc) or apt (xvfb libfuse2/libfuse2t64 libgtk-3-0 … x11vnc), depending on the host package manager'
        else
            die "missing required packages:$missing_items, and neither dnf nor apt-get was found"
        fi
    fi
}

install_packages

if command -v node >/dev/null 2>&1; then
    NODE_BIN=$(command -v node)
    USE_ELECTRON_AS_NODE=0
    say 'node runtime: using system node'
else
    NODE_BIN=$APP_IMAGE
    USE_ELECTRON_AS_NODE=1
    say 'node runtime: system node not found; OpenBot AppImage will be used with ELECTRON_RUN_AS_NODE=1'
fi

resolve_release() {
    api_url=$1
    command -v python3 >/dev/null 2>&1 || return 1
    if command -v curl >/dev/null 2>&1; then
        json=$(curl -fsSL --connect-timeout 5 --max-time 20 "$api_url" 2>/dev/null) || return 1
    elif command -v wget >/dev/null 2>&1; then
        json=$(wget -qO- "$api_url" 2>/dev/null) || return 1
    else
        return 1
    fi
    info=$(printf '%s' "$json" | python3 -c '
import json
import sys
arch = sys.argv[1]
data = json.load(sys.stdin)
tag = str(data.get("tag_name") or "")
for asset in data.get("assets") or []:
    name = str(asset.get("name") or "")
    url = str(asset.get("browser_download_url") or "")
    low = name.lower()
    if not low.endswith(".appimage"):
        continue
    if arch == "arm64":
        matches = "arm64" in low or "aarch64" in low
    else:
        matches = "x86_64" in low or "x64" in low or "amd64" in low
    if matches and url:
        sys.stdout.write(tag + "\n" + url + "\n")
        sys.exit(0)
sys.exit(2)
' "$ARCH" 2>/dev/null) || return 1
    RESOLVED_TAG=$(printf '%s\n' "$info" | sed -n '1p')
    RESOLVED_URL=$(printf '%s\n' "$info" | sed -n '2p')
    [ -n "$RESOLVED_TAG" ] && [ -n "$RESOLVED_URL" ]
}

fallback_download_url() {
    tag=$1
    version_no_v=${tag#v}
    printf 'https://github.com/nightly-labs/openbot/releases/download/%s/OpenBot-%s-%s.AppImage' "$tag" "$version_no_v" "$ASSET_TOKEN"
}

if [ $DRY_RUN -eq 1 ]; then
    if [ -n "$VERSION" ]; then
        RESOLVED_TAG=$VERSION
    else
        RESOLVED_TAG='<latest-release-tag>'
    fi
    if [ -n "$VERSION" ]; then
        RESOLVED_URL=$(fallback_download_url "$VERSION")
    else
        RESOLVED_URL="https://github.com/nightly-labs/openbot/releases/download/<latest-release-tag>/OpenBot-<latest-version>-$ASSET_TOKEN.AppImage"
    fi
    say "download plan: resolve $RELEASES_API/latest, then use $RESOLVED_URL"
else
    release_ok=0
    if [ -z "$VERSION" ]; then
        if resolve_release "$RELEASES_API/latest"; then
            release_ok=1
        fi
    else
        if resolve_release "$RELEASES_API/tags/$VERSION"; then
            release_ok=1
        else
            case "$VERSION" in
                v*) ;;
                *)
                    if resolve_release "$RELEASES_API/tags/v$VERSION"; then
                        release_ok=1
                    fi
                    ;;
            esac
        fi
    fi
    if [ $release_ok -eq 0 ]; then
        if [ -z "$VERSION" ]; then
            die "could not resolve the latest OpenBot release from GitHub; pass --version <tag> and retry"
        fi
        warn "could not query release metadata for $VERSION; falling back to the conventional AppImage asset URL"
        RESOLVED_TAG=$VERSION
        RESOLVED_URL=$(fallback_download_url "$VERSION")
    fi
fi

say "OpenBot release: $RESOLVED_TAG"
say "OpenBot download URL: $RESOLVED_URL"

download_openbot() {
    need_download=0
    if [ ! -f "$APP_IMAGE" ]; then
        need_download=1
    elif [ ! -f "$VERSION_FILE" ]; then
        need_download=1
    elif [ "$(cat "$VERSION_FILE" 2>/dev/null || printf '')" != "$RESOLVED_TAG" ]; then
        need_download=1
    fi

    if [ $need_download -eq 0 ]; then
        say "OpenBot AppImage is already at $RESOLVED_TAG"
        return 0
    fi

    if [ $DRY_RUN -eq 1 ]; then
        say "would create directory: $DEST"
        say "would download $RESOLVED_URL to $APP_IMAGE.part, chmod +x, move it to $APP_IMAGE, and write $VERSION_FILE"
        return 0
    fi

    mkdir -p "$DEST"
    part="$APP_IMAGE.part"
    say "downloading OpenBot AppImage to $part"
    if command -v curl >/dev/null 2>&1; then
        curl -fL --retry 3 -o "$part" "$RESOLVED_URL"
    elif command -v wget >/dev/null 2>&1; then
        wget -O "$part" "$RESOLVED_URL"
    else
        die 'curl or wget is required to download OpenBot'
    fi
    chmod +x "$part"
    mv "$part" "$APP_IMAGE"
    printf '%s\n' "$RESOLVED_TAG" > "$VERSION_FILE"
}

download_openbot

if [ ! -f "$CLI_PATH" ]; then
    if [ $DRY_RUN -eq 1 ]; then
        say "would run inside $DEST: ./OpenBot.AppImage --appimage-extract"
    else
        say "extracting AppImage CLI with --appimage-extract"
        (cd "$DEST" && ./OpenBot.AppImage --appimage-extract)
    fi
else
    say 'extracted OpenBot CLI is already present'
fi

FUSE_STATE=$(fuse2_state)
if [ "$FUSE_STATE" = 'missing' ]; then
    OPENBOT_EXEC="$DEST/squashfs-root/AppRun --no-sandbox"
    OPENBOT_MODE='extracted AppRun (FUSE2 is unavailable)'
else
    OPENBOT_EXEC="$APP_IMAGE --no-sandbox"
    if [ "$FUSE_STATE" = 'unknown' ]; then
        OPENBOT_MODE='AppImage direct mode (FUSE2 detection was skipped because ldconfig is unavailable)'
    else
        OPENBOT_MODE='AppImage direct mode (FUSE2 is available)'
    fi
fi
say "OpenBot runtime mode: $OPENBOT_MODE"

write_env_file() {
    if [ -f "$ENV_FILE" ]; then
        say "env file exists and will not be overwritten: $ENV_FILE"
        while IFS= read -r line; do
            case "$line" in
                ''|'#'*) ;;
                *=*)
                    key=${line%%=*}
                    say "existing env key: $key=<hidden>"
                    ;;
            esac
        done < "$ENV_FILE"
    else
        if [ $DRY_RUN -eq 1 ]; then
            say "would create env file: $ENV_FILE"
            say 'would write keys: CLAUDE_PEERS_BROKER_URL CLAUDE_PEERS_NAME OPENBOT_CLI_PATH OPENBOT_NODE_BIN OPENBOT_AGENTS_REFRESH_SECONDS PEERS_BRIDGE_ATTACHMENT_DIR (plus CLAUDE_PEERS_BROKER_AUTH and ELECTRON_RUN_AS_NODE when applicable)'
        else
            mkdir -p "$ENV_DIR"
            tmp="$ENV_FILE.tmp.$$"
            (
                umask 077
                {
                    printf 'CLAUDE_PEERS_BROKER_URL=%s\n' "$BROKER_URL"
                    printf 'CLAUDE_PEERS_NAME=%s\n' "$NAME"
                    if [ -n "$BROKER_AUTH" ]; then
                        printf 'CLAUDE_PEERS_BROKER_AUTH=%s\n' "$BROKER_AUTH"
                    fi
                    printf 'OPENBOT_CLI_PATH=%s\n' "$CLI_PATH"
                    printf 'OPENBOT_NODE_BIN=%s\n' "$NODE_BIN"
                    if [ $USE_ELECTRON_AS_NODE -eq 1 ]; then
                        printf 'ELECTRON_RUN_AS_NODE=1\n'
                    fi
                    printf 'OPENBOT_AGENTS_REFRESH_SECONDS=30\n'
                    printf 'PEERS_BRIDGE_ATTACHMENT_DIR=%s\n' "$HOME/.local/share/peers-bridge/attachments"
                } > "$tmp"
            )
            chmod 600 "$tmp"
            mv "$tmp" "$ENV_FILE"
            say "created env file: $ENV_FILE (values hidden)"
        fi
    fi

    if [ -f "$ENV_FILE" ] && { grep -q '^[[:space:]]*OPENBOT_AGENT=' "$ENV_FILE" || grep -q '^[[:space:]]*export[[:space:]][[:space:]]*OPENBOT_AGENT=' "$ENV_FILE"; }; then
        warn "WARNING: $ENV_FILE contains OPENBOT_AGENT; remove that line for host mode"
    elif [ $DRY_RUN -eq 1 ]; then
        say "would check that $ENV_FILE contains no active OPENBOT_AGENT line"
    fi
}

write_env_file

write_unit_file() {
    unit_name=$1
    content=$2
    unit_path="$UNIT_DIR/$unit_name"
    if [ $DRY_RUN -eq 1 ]; then
        say "would write systemd user unit: $unit_path"
        printf '%s\n' "$content" | sed 's/^/[openbot-host] unit: /'
        return 0
    fi
    mkdir -p "$UNIT_DIR"
    tmp="$unit_path.tmp.$$"
    printf '%s\n' "$content" > "$tmp"
    mv "$tmp" "$unit_path"
    say "wrote systemd user unit: $unit_path"
}

XVFB_UNIT=$(cat <<'EOF'
[Unit]
Description=X virtual display for OpenBot
StartLimitIntervalSec=120
StartLimitBurst=5

[Service]
ExecStart=Xvfb :99 -screen 0 1280x900x24 -nolisten tcp
Restart=always
RestartSec=5

[Install]
WantedBy=default.target
EOF
)

OPENBOT_UNIT=$(cat <<EOF
# Runtime mode: $OPENBOT_MODE
# --no-sandbox is needed on hosts without unprivileged user namespaces (common on hardened or enterprise Linux).
# If your host allows unprivileged user namespaces, you may remove --no-sandbox from ExecStart and run systemctl --user daemon-reload.
[Unit]
Description=OpenBot desktop app
After=peers-xvfb.service
StartLimitIntervalSec=120
StartLimitBurst=5

[Service]
Environment=DISPLAY=:99
ExecStart=$OPENBOT_EXEC
Restart=always
RestartSec=10

[Install]
WantedBy=default.target
EOF
)

BRIDGE_UNIT=$(cat <<EOF
[Unit]
Description=peers-bridge OpenBot host daemon
After=network-online.target
StartLimitIntervalSec=120
StartLimitBurst=5

[Service]
Environment="PEERS_BRIDGE_ENV_FILE=$ENV_FILE"
ExecStart=/usr/bin/env python3 $REPO/openbot_bridge.py
Restart=always
RestartSec=5

[Install]
WantedBy=default.target
EOF
)

write_unit_file 'peers-xvfb.service' "$XVFB_UNIT"
write_unit_file 'peers-openbot.service' "$OPENBOT_UNIT"
write_unit_file 'peers-openbot-bridge.service' "$BRIDGE_UNIT"

if [ $VNC -eq 1 ]; then
    if [ $DRY_RUN -eq 1 ]; then
        say "would create directory: $HOME/.config/openbot"
    else
        mkdir -p "$HOME/.config/openbot"
    fi
    X11VNC_UNIT=$(cat <<EOF
[Unit]
Description=x11vnc for the OpenBot virtual display
After=peers-xvfb.service
StartLimitIntervalSec=120
StartLimitBurst=5

[Service]
Environment=DISPLAY=:99
# -rfbauth reads the 8-byte file written by 'x11vnc -storepasswd' (-passwdfile expects plaintext).
ExecStart=x11vnc -display :99 -localhost -forever -shared -rfbauth $VNC_PASSWD
Restart=always
RestartSec=5

[Install]
WantedBy=default.target
EOF
)
    write_unit_file 'peers-x11vnc.service' "$X11VNC_UNIT"
fi

UNITS='peers-xvfb peers-openbot peers-openbot-bridge'
[ $VNC -eq 1 ] && UNITS="$UNITS peers-x11vnc"

if [ $DRY_RUN -eq 1 ]; then
    say 'would run: systemctl --user daemon-reload'
    say "would run: systemctl --user enable --now $UNITS"
    say "would run: loginctl enable-linger $USER (best effort)"
else
    systemctl --user daemon-reload
    # shellcheck disable=SC2086
    systemctl --user enable --now $UNITS
    if ! loginctl enable-linger "$USER" >/dev/null 2>&1; then
        warn 'loginctl enable-linger failed or was already unavailable; continuing because it is best effort'
    fi
fi

verify_units() {
    for unit in $UNITS; do
        if [ $DRY_RUN -eq 1 ]; then
            say "would run: systemctl --user is-active $unit"
        elif systemctl --user is-active --quiet "$unit"; then
            say "unit active: $unit"
        else
            warn "unit is not active yet: $unit"
        fi
    done
}

verify_units

if [ -f "$HOME/.config/OpenBot/automation/url" ]; then
    say 'OpenBot automation metadata exists: ~/.config/OpenBot/automation/url'
else
    if [ $VNC -eq 1 ]; then
        say "OpenBot needs a one-time login: open an SSH tunnel first (ssh -L 5900:localhost:5900 <this-host>), then connect a VNC client to localhost:5900 (x11vnc listens on localhost only); then enable 'Local scripts' for each agent"
    else
        say "OpenBot needs a one-time login: rerun with --vnc, open an SSH tunnel (ssh -L 5900:localhost:5900 <this-host>) and connect a VNC client to localhost:5900, or run the app once on a desktop; then enable 'Local scripts' for each agent"
    fi
fi

say 'next check: after OpenBot login, the host should appear as openbot-host in the dashboard'
if [ $DRY_RUN -eq 1 ]; then
    say "would run best-effort: python3 $REPO/openbot_bridge.py peers-list"
elif command -v python3 >/dev/null 2>&1; then
    if python3 "$REPO/openbot_bridge.py" peers-list >/dev/null 2>&1; then
        say 'peers-list succeeded; the host should appear as openbot-host in the dashboard'
    else
        warn 'peers-list best-effort check failed; after OpenBot login, verify that the host appears as openbot-host in the dashboard'
    fi
else
    warn 'python3 is unavailable, so the peers-list best-effort check could not run'
fi

if [ $VNC -eq 1 ]; then
    say 'VNC: localhost only; reach it with: ssh -L 5900:localhost:5900 <this-host>, then connect to localhost:5900'
    say "VNC password file path: $VNC_PASSWD"
    if [ ! -f "$VNC_PASSWD" ]; then
        warn "VNC password file is missing: $VNC_PASSWD"
        warn 'Create it first, then restart peers-x11vnc:'
        warn '  mkdir -p ~/.config/openbot && x11vnc -storepasswd ~/.config/openbot/vnc.passwd'
        if [ $DRY_RUN -eq 0 ] && [ $STRICT -eq 1 ]; then
            die 'failing because --strict was set and the VNC password file is missing'
        fi
    fi
fi

say 'installation flow completed'
