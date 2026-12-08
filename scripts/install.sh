#!/bin/sh
set -eu

log() {
  printf '%s\n' "$*"
}

fail() {
  printf 'install.sh: %s\n' "$*" >&2
  exit 1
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
  if [ -n "$auth" ]; then
    escaped_auth=$(curl_config_escape "$auth")
    status=$(printf 'header = "Authorization: %s"\n' "$escaped_auth" | curl -sS --connect-timeout 10 --max-time 120 --config - -o "$output" -w '%{http_code}' "$url" 2>/dev/null || true)
  else
    status=$(curl -sS -L --connect-timeout 10 --max-time 120 -o "$output" -w '%{http_code}' "$url" 2>/dev/null || true)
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

need_cmd curl
need_cmd awk
need_cmd sed
if ! command -v sha256sum >/dev/null 2>&1 && ! command -v shasum >/dev/null 2>&1; then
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

broker_url=${CLAUDE_PEERS_BROKER_URL:-}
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

if [ -n "$broker_url" ]; then
  manifest_file="$workdir/manifest.json"
  manifest_status=$(http_get "$broker_url/api/bundle/manifest" "$manifest_file" "$auth_header")
  if [ "$manifest_status" = "200" ]; then
    expected_sha=$(extract_manifest_sha256 "$binary_name" "$manifest_file")
    expected_sha=$(lower_hex "$expected_sha")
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
      fi
    fi
  fi
fi

if [ -z "$source_kind" ]; then
  release_base=${PEERS_RELEASE_BASE_URL:-https://github.com/insightflo/peers-bridge/releases/latest/download}
  release_base=$(trim_ws "$release_base")
  while [ "${release_base%/}" != "$release_base" ]; do
    release_base=${release_base%/}
  done
  case $release_base in
    http://*|https://*) ;;
    *) fail "PEERS_RELEASE_BASE_URL must start with http:// or https://" ;;
  esac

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
fi

install_dir=${PEERS_INSTALL_DIR:-$HOME/.local/bin}
mkdir -p "$install_dir" || fail "unable to create install directory: $install_dir"
target="$install_dir/peers"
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
if [ -n "$installed_version" ]; then
  log "Installed $installed_version to $target ($source_kind source)"
else
  log "Installed peers to $target ($source_kind source)"
fi

case ":${PATH:-}:" in
  *":$install_dir:"*) ;;
  *)
    if [ "$install_dir" = "$HOME/.local/bin" ]; then
      log "Note: $HOME/.local/bin is not in PATH; add it to your shell profile to run peers directly."
    else
      log "Note: $install_dir is not in PATH; add it to your shell profile to run peers directly."
    fi
    ;;
esac
