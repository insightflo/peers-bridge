#!/bin/sh
set -eu

log() {
  printf '%s\n' "$*"
}

fail() {
  printf 'install.sh: %s\n' "$*" >&2
  exit 1
}

usage_error() {
  printf 'install.sh: %s\n' "$1" >&2
  printf 'Try: sh scripts/install.sh --help\n' >&2
  exit 2
}

usage() {
  cat <<'EOF'
Usage: install.sh [options]

Downloads and installs the peers CLI for macOS or Linux. With no options the
installer keeps the original behavior: hub bundle first when configured, then
the GitHub release fallback, installed into PEERS_INSTALL_DIR or ~/.local/bin.

Options:
  -h, --help           Show this help and exit
  --dry-run            Print the detected platform, source, destination, and
                       verification plan without downloading or changing files
  --install-dir <dir>  Install into <dir> (overrides PEERS_INSTALL_DIR)
  --force              Download and reinstall even when the installed version
                       already matches the target version
  --uninstall          Remove only <install-dir>/peers and exit

Environment:
  PEERS_INSTALL_DIR       Install destination (default: ~/.local/bin)
  PEERS_RELEASE_BASE_URL  Release asset base URL
  PEERS_ENV_FILE          hub.env path read for hub connection settings
  PEERS_BRIDGE_ENV_FILE   Alternate hub.env path
  CLAUDE_PEERS_BROKER_URL Hub base URL (fallback: PEERS_HUB_URL)
  CLAUDE_PEERS_BROKER_AUTH or CLAUDE_PEERS_HUB_TOKEN  Hub bearer token

Examples:
  sh scripts/install.sh
  sh scripts/install.sh --dry-run --install-dir /tmp/peers-bin
  sh scripts/install.sh --force
  sh scripts/install.sh --uninstall --install-dir ~/.local/bin
EOF
}

need_cmd() {
  command -v "$1" >/dev/null 2>&1 || fail "required command not found: $1"
}

trim_ws() {
  printf '%s' "$1" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//'
}

normalize_auth() {
  printf '%s' "$1" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//; s/^[Bb]earer[[:space:]][[:space:]]*//'
}

lower_hex() {
  printf '%s' "$1" | tr 'A-F' 'a-f'
}

is_sha256() {
  [ "${#1}" -eq 64 ] || return 1
  case $1 in
    *[!0-9a-fA-F]*) return 1 ;;
  esac
  return 0
}

env_file_value() {
  [ -f "$2" ] || return 0
  awk -v want="$1" '
    BEGIN { sq = sprintf("%c", 39) }
    {
      line = $0
      sub(/\r$/, "", line)
      sub(/^[[:space:]]+/, "", line)
      if (line == "" || line ~ /^#/) next
      sub(/^export[[:space:]]+/, "", line)
      eq = index(line, "=")
      if (eq == 0) next
      key = substr(line, 1, eq - 1)
      val = substr(line, eq + 1)
      gsub(/^[[:space:]]+/, "", key)
      gsub(/[[:space:]]+$/, "", key)
      gsub(/^[[:space:]]+/, "", val)
      gsub(/[[:space:]]+$/, "", val)
      if (key != want) next
      len = length(val)
      if (len >= 2) {
        first = substr(val, 1, 1)
        last = substr(val, len, 1)
        if ((first == "\"" && last == "\"") || (first == sq && last == sq)) {
          val = substr(val, 2, len - 2)
        }
      }
      sub(/^[Bb]earer[[:space:]]+/, "", val)
      if (val == "<YOUR_HUB_TOKEN>") val = ""
      print val
      exit
    }
  ' "$2"
}

extract_manifest_sha256() {
  [ -f "$2" ] || return 0
  awk -v key="$1" '
    BEGIN { json = "" }
    { json = json $0 "\n" }
    END {
      quoted = "\"" key "\""
      start = 1
      while (1) {
        segment = substr(json, start)
        rel = index(segment, quoted)
        if (rel == 0) break
        pos = start + rel - 1
        rest = substr(json, pos + length(quoted))
        if (rest ~ /^[[:space:]]*:/) {
          sub(/^[[:space:]]*:/, "", rest)
          sub(/^[[:space:]]*/, "", rest)
          if (substr(rest, 1, 1) == "{") {
            rest = substr(rest, 2)
            endpos = index(rest, "}")
            if (endpos > 0) {
              obj = substr(rest, 1, endpos - 1)
              if (match(obj, /"sha256"[[:space:]]*:[[:space:]]*"[0-9A-Fa-f]+"/)) {
                token = substr(obj, RSTART, RLENGTH)
                sub(/^"sha256"[[:space:]]*:[[:space:]]*"/, "", token)
                sub(/"$/, "", token)
                print token
                break
              }
            }
          }
        }
        start = pos + length(quoted)
      }
    }
  ' "$2"
}

extract_manifest_version() {
  [ -f "$1" ] || return 0
  awk '
    BEGIN { json = "" }
    { json = json $0 "\n" }
    END {
      if (match(json, /"version"[[:space:]]*:[[:space:]]*"[^"]+"/)) {
        token = substr(json, RSTART, RLENGTH)
        sub(/^"version"[[:space:]]*:[[:space:]]*"/, "", token)
        sub(/"$/, "", token)
        print token
      }
    }
  ' "$1"
}

sha256_file() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{ print $1 }'
  elif command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$1" | awk '{ print $1 }'
  else
    return 1
  fi
}

curl_config_escape() {
  printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g'
}

http_get() {
  url=$1
  output=$2
  auth=$3
  status=""
  if [ "$downloader" = "curl" ]; then
    if [ -n "$auth" ]; then
      escaped_auth=$(curl_config_escape "$auth")
      status=$(printf 'header = "Authorization: %s"\n' "$escaped_auth" | curl -sS --connect-timeout 10 --max-time 120 --config - -o "$output" -w '%{http_code}' "$url" 2>/dev/null || true)
    else
      status=$(curl -sS -L --connect-timeout 10 --max-time 120 -o "$output" -w '%{http_code}' "$url" 2>/dev/null || true)
    fi
  elif [ "$downloader" = "wget" ]; then
    if [ -n "$auth" ]; then
      wget_config="$workdir/wgetrc"
      if (umask 077; printf 'header = Authorization: %s\n' "$auth" > "$wget_config"); then
        if wget -q --config="$wget_config" -O "$output" "$url" 2>/dev/null; then
          status=200
        else
          status=000
        fi
        rm -f "$wget_config"
      else
        status=000
      fi
    else
      if wget -q -O "$output" "$url" 2>/dev/null; then
        status=200
      else
        status=000
      fi
    fi
  fi
  [ -n "$status" ] || status="000"
  printf '%s' "$status"
}

checksum_for_file() {
  awk -v name="$1" '
    {
      file = $2
      sub(/^\*/, "", file)
      sub(/\r$/, "", file)
      if (file == name) {
        print tolower($1)
        exit
      }
    }
  ' "$2"
}

version_token() {
  printf '%s\n' "$1" | awk '
    {
      for (i = 1; i <= NF; i++) {
        token = $i
        if (match(token, /^[vV]?[0-9]+\.[0-9]+\.[0-9]+([-+][0-9A-Za-z.-]+)?/)) {
          out = substr(token, RSTART, RLENGTH)
          sub(/^[vV]/, "", out)
          print out
          exit
        }
      }
    }
  '
}

versions_match() {
  [ -n "$1" ] || return 1
  [ -n "$2" ] || return 1
  target_norm=$(version_token "$1")
  installed_norm=$(version_token "$2")
  if [ -n "$target_norm" ] && [ -n "$installed_norm" ]; then
    [ "$target_norm" = "$installed_norm" ]
    return $?
  fi
  [ "$(trim_ws "$1")" = "$(trim_ws "$2")" ]
}

version_from_release_base() {
  case $1 in
    */download/*)
      release_tag=${1##*/download/}
      case $release_tag in
        ''|latest|latest/*|*/*) ;;
        *) printf '%s' "$release_tag" ;;
      esac
      ;;
  esac
}

resolve_release_base() {
  release_base=${PEERS_RELEASE_BASE_URL:-https://github.com/insightflo/peers-bridge/releases/latest/download}
  release_base=$(trim_ws "$release_base")
  while [ "${release_base%/}" != "$release_base" ]; do
    release_base=${release_base%/}
  done
  case $release_base in
    http://*|https://*) ;;
    *) fail "PEERS_RELEASE_BASE_URL must start with http:// or https://" ;;
  esac
}

path_contains_dir() {
  case ":${PATH:-}:" in
    *":$1:"*) return 0 ;;
  esac
  return 1
}

print_next_steps() {
  log ""
  log "Next steps:"
  if path_contains_dir "$install_dir"; then
    log "  1. PATH check: $install_dir is already in PATH"
  else
    log "  1. PATH check: export PATH=\"$install_dir:\$PATH\""
  fi
  log "  2. peers doctor --env-file ~/.peers-bridge/hub.env"
  log "  3. peers connect --cli auto --env-file ~/.peers-bridge/hub.env"
}

is_octal_mode() {
  [ -n "$1" ] || return 1
  case $1 in
    *[!0-7]*) return 1 ;;
  esac
  return 0
}

audit_env_file_permissions() {
  env_audit_path=${PEERS_ENV_FILE:-}
  if [ -z "$env_audit_path" ]; then
    env_audit_path=${PEERS_BRIDGE_ENV_FILE:-}
  fi
  if [ -z "$env_audit_path" ]; then
    env_audit_path="$HOME/.peers-bridge/hub.env"
  fi
  [ -f "$env_audit_path" ] || return 0

  perm_mode=""
  perm_insecure=0
  stat_out=$(stat -f %Lp "$env_audit_path" 2>/dev/null || true)
  if is_octal_mode "$stat_out"; then
    perm_mode=$stat_out
  else
    stat_out=$(stat -c %a "$env_audit_path" 2>/dev/null || true)
    if is_octal_mode "$stat_out"; then
      perm_mode=$stat_out
    else
      perm_text=$(ls -ld "$env_audit_path" 2>/dev/null | awk 'NR == 1 { print substr($1, 5, 6) }')
      if [ -n "$perm_text" ] && [ "$perm_text" != "------" ]; then
        perm_insecure=1
      fi
    fi
  fi

  if [ -n "$perm_mode" ]; then
    perm_digits=$(printf '%s' "$perm_mode" | sed 's/^0*//')
    [ -n "$perm_digits" ] || perm_digits=0
    case $perm_digits in
      0|*00) perm_insecure=0 ;;
      *) perm_insecure=1 ;;
    esac
  fi

  if [ "$perm_insecure" -eq 1 ]; then
    printf 'install.sh: WARNING: %s has loose permissions; group/other users may read hub credentials. Run: chmod 600 %s\n' "$env_audit_path" "$env_audit_path" >&2
  fi
}

DRY_RUN=0
FORCE=0
UNINSTALL=0
install_dir_override=""

while [ $# -gt 0 ]; do
  case $1 in
    -h|--help)
      usage
      exit 0
      ;;
    --dry-run)
      DRY_RUN=1
      shift
      ;;
    --force)
      FORCE=1
      shift
      ;;
    --uninstall)
      UNINSTALL=1
      shift
      ;;
    --install-dir)
      [ $# -ge 2 ] || usage_error "--install-dir requires a directory"
      install_dir_override=$(trim_ws "$2")
      [ -n "$install_dir_override" ] || usage_error "--install-dir must not be empty"
      shift 2
      ;;
    --install-dir=*)
      install_dir_override=$(trim_ws "${1#*=}")
      [ -n "$install_dir_override" ] || usage_error "--install-dir must not be empty"
      shift
      ;;
    --)
      shift
      [ $# -eq 0 ] || usage_error "unexpected positional argument: $1"
      ;;
    *)
      usage_error "unknown option: $1"
      ;;
  esac
done

if [ -n "$install_dir_override" ]; then
  install_dir=$install_dir_override
elif [ "${PEERS_INSTALL_DIR+set}" = "set" ]; then
  install_dir=$(trim_ws "$PEERS_INSTALL_DIR")
else
  install_dir="${HOME:-}/.local/bin"
fi
if [ "$UNINSTALL" -eq 0 ] && [ -z "$install_dir" ]; then
  install_dir="${HOME:-}/.local/bin"
fi
while [ "${install_dir%/}" != "$install_dir" ] && [ "$install_dir" != "/" ]; do
  install_dir=${install_dir%/}
done
target="$install_dir/peers"

if [ "$UNINSTALL" -eq 1 ]; then
  if [ -z "$install_dir" ] || [ "$install_dir" = "/" ]; then
    usage_error "refusing to uninstall from an empty or root install directory"
  fi
  if [ "$DRY_RUN" -eq 1 ]; then
    if [ -e "$target" ] || [ -L "$target" ]; then
      log "Dry run: would remove $target"
    else
      log "Dry run: $target is already absent"
    fi
    exit 0
  fi
  if [ -e "$target" ] || [ -L "$target" ]; then
    if [ -f "$target" ] || [ -L "$target" ]; then
      rm -f "$target" || fail "unable to remove $target"
      log "Removed $target"
    else
      log "Not removing $target because it is not a regular file or symlink"
    fi
  else
    log "peers is already absent at $target"
  fi
  exit 0
fi

need_cmd awk
need_cmd sed
if command -v curl >/dev/null 2>&1; then
  downloader=curl
elif command -v wget >/dev/null 2>&1; then
  downloader=wget
elif [ "$DRY_RUN" -eq 0 ]; then
  fail "required command not found: curl or wget"
else
  downloader=none
fi
if [ "$DRY_RUN" -eq 0 ] && ! command -v sha256sum >/dev/null 2>&1 && ! command -v shasum >/dev/null 2>&1; then
  fail "required command not found: sha256sum or shasum"
fi

os=$(uname -s 2>/dev/null || true)
machine=$(uname -m 2>/dev/null || true)
case $os in
  Darwin) goos="darwin" ;;
  Linux) goos="linux" ;;
  *) fail "unsupported operating system: ${os:-unknown}" ;;
esac
case $machine in
  arm64|aarch64) goarch="arm64" ;;
  x86_64|amd64) goarch="amd64" ;;
  *) fail "unsupported CPU architecture: ${machine:-unknown}" ;;
esac
case ${goos}/${goarch} in
  darwin/arm64|linux/arm64|linux/amd64) ;;
  *) fail "unsupported peers binary target: ${goos}/${goarch}" ;;
esac
binary_name="peers-${goos}-${goarch}"

broker_url=${CLAUDE_PEERS_BROKER_URL:-${PEERS_HUB_URL:-}}
broker_auth=${CLAUDE_PEERS_BROKER_AUTH:-}
hub_token=${CLAUDE_PEERS_HUB_TOKEN:-}

for env_file in \
  "${PEERS_ENV_FILE:-}" \
  "${PEERS_BRIDGE_ENV_FILE:-}" \
  "${HOME}/.peers-bridge/hub.env" \
  "${HOME}/.config/peers-bridge/hub.env"
do
  [ -n "$env_file" ] || continue
  [ -f "$env_file" ] || continue
  if [ -z "$broker_url" ]; then
    broker_url=$(env_file_value CLAUDE_PEERS_BROKER_URL "$env_file")
  fi
  if [ -z "$broker_auth" ]; then
    broker_auth=$(env_file_value CLAUDE_PEERS_BROKER_AUTH "$env_file")
  fi
  if [ -z "$hub_token" ]; then
    hub_token=$(env_file_value CLAUDE_PEERS_HUB_TOKEN "$env_file")
  fi
done

broker_url=$(trim_ws "$broker_url")
broker_auth=$(normalize_auth "$broker_auth")
hub_token=$(normalize_auth "$hub_token")
if [ "$broker_auth" = "<YOUR_HUB_TOKEN>" ]; then
  broker_auth=""
fi
if [ "$hub_token" = "<YOUR_HUB_TOKEN>" ]; then
  hub_token=""
fi
auth_token=$broker_auth
if [ -z "$auth_token" ]; then
  auth_token=$hub_token
fi

case $broker_url in
  *[[:space:]]*) fail "CLAUDE_PEERS_BROKER_URL must not contain whitespace" ;;
esac
case $auth_token in
  *[[:space:]]*) fail "hub token must not contain whitespace" ;;
esac

while [ "${broker_url%/}" != "$broker_url" ]; do
  broker_url=${broker_url%/}
done
if [ -n "$broker_url" ]; then
  case $broker_url in
    http://*|https://*) ;;
    *) fail "CLAUDE_PEERS_BROKER_URL must start with http:// or https://" ;;
  esac
fi

auth_header=""
if [ -n "$auth_token" ]; then
  auth_header="Bearer $auth_token"
fi

audit_env_file_permissions

if [ "$DRY_RUN" -eq 1 ]; then
  resolve_release_base
  dry_target_version=$(version_from_release_base "$release_base")
  log "Dry run: no files will be downloaded, written, or changed."
  log "Detected platform: $goos/$goarch ($binary_name)"
  log "Install destination: $target"
  if [ -n "$broker_url" ]; then
    log "Download source: $broker_url/api/bundle/$binary_name (hub bundle; manifest $broker_url/api/bundle/manifest)"
    log "Fallback download source: $release_base/$binary_name"
    log "Expected checksum source: hub manifest sha256 entry for $binary_name, with $release_base/peers-checksums.txt as fallback"
    log "Expected version source: hub manifest version, with release metadata as fallback"
  else
    log "Download source: $release_base/$binary_name"
    log "Expected checksum source: $release_base/peers-checksums.txt"
    if [ -n "$dry_target_version" ]; then
      log "Expected version source: release metadata version $dry_target_version"
    else
      log "Expected version source: release metadata (version unknown for this release URL)"
    fi
  fi
  log "Planned action: download $binary_name, verify its SHA-256, install it atomically as $target, then verify peers --version."
  print_next_steps
  exit 0
fi

workdir=$(mktemp -d "${TMPDIR:-/tmp}/peers-install.XXXXXX") || fail "unable to create temporary directory"
tmp_install=""
cleanup() {
  if [ -n "$workdir" ]; then
    rm -rf "$workdir"
  fi
  if [ -n "$tmp_install" ]; then
    rm -f "$tmp_install"
  fi
}
trap cleanup EXIT
trap 'exit 1' HUP INT TERM

download_file="$workdir/$binary_name"
expected_sha=""
source_kind=""
target_version=""
target_version_source=""
release_version=""

if [ -n "$broker_url" ]; then
  manifest_file="$workdir/manifest.json"
  manifest_status=$(http_get "$broker_url/api/bundle/manifest" "$manifest_file" "$auth_header")
  if [ "$manifest_status" = "200" ]; then
    manifest_version=$(extract_manifest_version "$manifest_file")
    expected_sha=$(extract_manifest_sha256 "$binary_name" "$manifest_file")
    expected_sha=$(lower_hex "$expected_sha")
    if [ "$FORCE" -eq 0 ] && [ -n "$manifest_version" ] && [ -x "$target" ]; then
      current_version=$("$target" --version 2>/dev/null || true)
      if versions_match "$manifest_version" "$current_version"; then
        log "peers is already up to date at $target (version $current_version)"
        print_next_steps
        exit 0
      fi
    fi
    if is_sha256 "$expected_sha"; then
      binary_status=$(http_get "$broker_url/api/bundle/$binary_name" "$download_file" "$auth_header")
      if [ "$binary_status" = "200" ] && [ -s "$download_file" ]; then
        actual_sha=$(lower_hex "$(sha256_file "$download_file")")
        if ! is_sha256 "$actual_sha"; then
          fail "unable to calculate SHA-256 for downloaded hub binary"
        fi
        if [ "$actual_sha" != "$expected_sha" ]; then
          fail "SHA-256 mismatch for $binary_name from hub; refusing to install"
        fi
        source_kind="hub"
        target_version=$manifest_version
        target_version_source="hub manifest"
      fi
    fi
  fi
fi

if [ -z "$source_kind" ]; then
  resolve_release_base
  release_version=$(version_from_release_base "$release_base")
  if [ "$FORCE" -eq 0 ] && [ -n "$release_version" ] && [ -x "$target" ]; then
    current_version=$("$target" --version 2>/dev/null || true)
    if versions_match "$release_version" "$current_version"; then
      log "peers is already up to date at $target (version $current_version)"
      print_next_steps
      exit 0
    fi
  fi

  checksums_file="$workdir/peers-checksums.txt"
  binary_status=$(http_get "$release_base/$binary_name" "$download_file" "")
  if [ "$binary_status" != "200" ] || [ ! -s "$download_file" ]; then
    fail "unable to download $binary_name from $release_base (HTTP $binary_status)"
  fi
  checksums_status=$(http_get "$release_base/peers-checksums.txt" "$checksums_file" "")
  if [ "$checksums_status" != "200" ] || [ ! -s "$checksums_file" ]; then
    fail "unable to download peers-checksums.txt from $release_base (HTTP $checksums_status)"
  fi
  expected_sha=$(checksum_for_file "$binary_name" "$checksums_file")
  expected_sha=$(lower_hex "$expected_sha")
  if ! is_sha256 "$expected_sha"; then
    fail "peers-checksums.txt does not contain a valid SHA-256 entry for $binary_name"
  fi
  actual_sha=$(lower_hex "$(sha256_file "$download_file")")
  if [ "$actual_sha" != "$expected_sha" ]; then
    fail "SHA-256 mismatch for $binary_name from release; refusing to install"
  fi
  source_kind="release"
  target_version=$release_version
  target_version_source="release metadata"
fi

mkdir -p "$install_dir" || fail "unable to create install directory: $install_dir"
tmp_install=$(mktemp "$install_dir/.peers.XXXXXX") || fail "unable to create temporary install file in $install_dir"
if ! cp "$download_file" "$tmp_install"; then
  rm -f "$tmp_install"
  tmp_install=""
  fail "unable to copy downloaded binary into $install_dir"
fi
if ! chmod 0755 "$tmp_install"; then
  rm -f "$tmp_install"
  tmp_install=""
  fail "unable to mark downloaded binary executable"
fi
if ! mv -f "$tmp_install" "$target"; then
  rm -f "$tmp_install"
  tmp_install=""
  fail "unable to install $target atomically"
fi
tmp_install=""

installed_version=$("$target" --version 2>/dev/null || true)
if [ -n "$target_version" ]; then
  if versions_match "$target_version" "$installed_version"; then
    log "Version verified against $target_version_source: $target_version"
  else
    printf 'install.sh: WARNING: installed version "%s" does not match target version "%s" from %s\n' "$installed_version" "$target_version" "$target_version_source" >&2
  fi
fi
if [ -n "$installed_version" ]; then
  log "Installed $installed_version to $target ($source_kind source)"
else
  log "Installed peers to $target ($source_kind source)"
fi

if ! path_contains_dir "$install_dir"; then
  if [ "$install_dir" = "$HOME/.local/bin" ]; then
    log "Note: $HOME/.local/bin is not in PATH; add it to your shell profile to run peers directly."
  else
    log "Note: $install_dir is not in PATH; add it to your shell profile to run peers directly."
  fi
fi
print_next_steps
