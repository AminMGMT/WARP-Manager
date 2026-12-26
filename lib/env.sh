#!/usr/bin/env bash
# Paths, pinned versions, logging, validators and settings. Sourced first.
# shellcheck disable=SC2034

WM_ROOT="${WM_ROOT:-/opt/warp-manager}"
WM_CONF_DIR="${WM_CONF_DIR:-/etc/warp-manager}"
WM_STATE_DIR="${WM_STATE_DIR:-/var/lib/warp-manager}"
WM_BIN_DIR="${WM_BIN_DIR:-/usr/local/lib/warp-manager}"
WM_SYSTEMD_DIR="${WM_SYSTEMD_DIR:-/etc/systemd/system}"
WM_LOG="${WM_LOG:-/var/log/warp-manager.log}"

WM_CONF_FILE="$WM_CONF_DIR/manager.conf"            # key=value settings
WM_ENABLED_FILE="$WM_CONF_DIR/enabled.list"         # selected service ids
WM_CUSTOM_FILE="$WM_CONF_DIR/custom.domains"        # your own domains
WM_ROUTES_FILE="$WM_CONF_DIR/routes"                # "<id> <mode>" overrides
WM_ACCOUNTS_DIR="$WM_STATE_DIR/accounts"            # one folder per WARP account
WM_RULESET_DIR="$WM_STATE_DIR/rulesets"
WM_ENGINE_CONF="$WM_CONF_DIR/engine.json"           # holds private keys: mode 600
WM_FAILOPEN_FLAG="$WM_STATE_DIR/failopen"

# Pinned engine and account tool. The hashes are the ones GitHub publishes for
# these release assets; change them together with the version.
WM_SINGBOX_VER="1.14.11"                            # static (musl) build
WM_SINGBOX_SHA256_AMD64="95f82cd869cb8589c8f76964bfb9d6ec9eb60cfc16bcaf6ba9c16cba5378036e"
WM_SINGBOX_SHA256_ARM64="e3baa266d0cdc3e893802c49464455fc043cf0e2712946ea438d01aad2a0624a"
WM_SINGBOX_SHA256_ARMV7="bbbf851708e233266da44a2e9634bfdd25ed9a892febe343380cbde7bb8c1a18"
WM_SINGBOX_BIN="${WM_SINGBOX_BIN:-$WM_BIN_DIR/sing-box-$WM_SINGBOX_VER}"
WM_WGCF_VER="2.3.1"
WM_WGCF_SHA256_AMD64="4fb7a136aa470ece11d17949c7db07b040ec9c604742dc8680bcf1889f85d0c8"
WM_WGCF_SHA256_ARM64="710ab2d8ac145d81a4cf0c11bdb0e05914f77ae2a45f67b87e718d84b4cb7301"
WM_WGCF_SHA256_ARMV7="de57cf6cdc8678cb15ae1cde75dacca39959e30a3a27482a14b9828da2308f03"
WM_WGCF_BIN="${WM_WGCF_BIN:-$WM_BIN_DIR/wgcf}"

# loopback ports
WM_TPROXY_PORT=47921
WM_SOCKS_PORT=47930                                 # SOCKS/HTTP for panels
WM_PROBE_PORT=47940                                 # 47940 direct, 4794N account N
WM_API_PORT=47950
WM_MAX_ACCOUNTS=5                                   # WARP+ allows 5 devices

# packet marks and the policy-routing table of the transparent redirect
WM_ENGINE_MARK=51889                                # 0xcab1: the engine's own sockets
WM_DIVERT_MARK="0xcab2"
WM_DIVERT_TABLE=51890
WM_NFT_TABLE="warpmgr"

if [[ -t 1 || "${WM_FORCE_COLOR:-0}" == 1 ]]; then
    C_RESET=$'\033[0m'; C_BOLD=$'\033[1m'; C_DIM=$'\033[2m'
    C_PRIMARY=$'\033[38;5;124m'; C_RED=$'\033[38;5;196m'; C_GREEN=$'\033[38;5;40m'
    C_YELLOW=$'\033[38;5;214m'; C_GRAY=$'\033[38;5;245m'
else
    C_RESET=; C_BOLD=; C_DIM=; C_PRIMARY=; C_RED=; C_GREEN=; C_YELLOW=; C_GRAY=
fi

# --- logging --------------------------------------------------------------
_log() {
    local level="$1" color="$2"; shift 2
    printf '%s[%s]%s %s\n' "$color" "$level" "$C_RESET" "$*" >&2
    { printf '[%s] [%s] %s\n' "$(date '+%F %T')" "$level" "$*" >>"$WM_LOG"; } 2>/dev/null || true
}
log_info()  { _log INFO  "$C_GREEN"   "$@"; }
log_warn()  { _log WARN  "$C_YELLOW"  "$@"; }
log_error() { _log ERROR "$C_RED"     "$@"; }
log_step()  { _log STEP  "$C_PRIMARY" "$@"; }
die()       { log_error "$@"; exit 1; }

require_root() { [[ "$(id -u)" -eq 0 ]] || die "Run this as root (sudo)."; }
has_cmd()      { command -v "$1" >/dev/null 2>&1; }

ensure_dirs() {
    mkdir -p "$WM_CONF_DIR/providers" "$WM_STATE_DIR" "$WM_ACCOUNTS_DIR" "$WM_RULESET_DIR" "$WM_BIN_DIR" \
        || die "Cannot create the data directories."
    chmod 700 "$WM_ACCOUNTS_DIR"
}

# --- validators -----------------------------------------------------------
# Anything that reaches bash arithmetic MUST pass wm_is_uint first: there
# "x[$(cmd)]" runs cmd. Leading zeros are refused (bash reads them as octal).
wm_is_uint()     { [[ "$1" =~ ^(0|[1-9][0-9]{0,8})$ ]]; }
wm_is_id()       { [[ "$1" =~ ^[a-z0-9][a-z0-9_-]{0,63}$ ]]; }
wm_is_domain()   { [[ "$1" =~ ^([A-Za-z0-9_]([A-Za-z0-9_-]{0,61}[A-Za-z0-9_])?\.)+[A-Za-z]{2,63}$ ]]; }
wm_license_ok()  { [[ "$1" =~ ^[A-Za-z0-9-]{1,64}$ ]]; }
wm_endpoint_ok() { [[ "$1" =~ ^([0-9]{1,3}(\.[0-9]{1,3}){3}|\[[0-9A-Fa-f:]+\]):[0-9]{1,5}$ ]]; }
wm_sha256_ok()   { [[ "$(sha256sum "$1" 2>/dev/null | cut -d' ' -f1)" == "$2" ]]; }

wm_arch() {
    case "$(uname -m)" in
        x86_64|amd64)  echo amd64 ;;
        aarch64|arm64) echo arm64 ;;
        armv7l|armhf)  echo armv7 ;;
        *) die "Unsupported CPU architecture: $(uname -m)" ;;
    esac
}

# --- settings and line lists ----------------------------------------------
conf_get() {   # <key> [default]
    local v=""
    [[ -f "$WM_CONF_FILE" ]] && v="$(awk -v k="$1" 'index($0, k"=")==1 { v = substr($0, length(k)+2) } END { print v }' "$WM_CONF_FILE")"
    printf '%s' "${v:-${2:-}}"
}
conf_set() {   # <key> <value>   (an empty value removes the key)
    mkdir -p "$WM_CONF_DIR"
    local tmp="$WM_CONF_FILE.tmp"
    ( umask 077
      { [[ -f "$WM_CONF_FILE" ]] && awk -v k="$1" 'index($0, k"=")!=1' "$WM_CONF_FILE"
        [[ -n "$2" ]] && printf '%s=%s\n' "$1" "$2"
        true; } >"$tmp" ) && mv -f "$tmp" "$WM_CONF_FILE"
}

list_read() { grep -vE '^[[:space:]]*(#|$)' "$1" 2>/dev/null || true; }
list_has()  { grep -qxF -- "$2" "$1" 2>/dev/null; }
list_add() {
    list_has "$1" "$2" && return 0
    mkdir -p "$(dirname "$1")"
    [[ -s "$1" && -n "$(tail -c1 "$1")" ]] && echo >>"$1"
    printf '%s\n' "$2" >>"$1"
}
list_del() {
    [[ -f "$1" ]] || return 0
    grep -vxF -- "$2" "$1" >"$1.tmp" || true
    mv -f "$1.tmp" "$1"
}

# one writer at a time (apply, health check)
wm_lock() {   # [-n]  -> fd 9 holds the lock until the process exits
    has_cmd flock || return 0
    mkdir -p "$WM_STATE_DIR"
    exec 9>"$WM_STATE_DIR/lock"
    flock ${1:-} 9
}
wm_unlock() { has_cmd flock && flock -u 9 2>/dev/null; return 0; }
