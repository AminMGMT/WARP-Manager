#!/usr/bin/env bash
# WARP accounts. wgcf only registers and writes a profile; the tunnel itself runs
# inside the engine. Every change is prepared in a temporary folder and swapped in
# only when complete, so a failure never damages a working account.

wgcf_install() {
    if [[ -x "$WM_WGCF_BIN" ]] && wm_sha256_ok "$WM_WGCF_BIN" "$(_wgcf_sha)"; then return 0; fi
    log_step "Installing wgcf $WM_WGCF_VER..."
    local arch tmp url
    arch="$(wm_arch)" || exit 1
    url="https://github.com/ViRb3/wgcf/releases/download/v${WM_WGCF_VER}/wgcf_${WM_WGCF_VER}_linux_${arch}"
    mkdir -p "$WM_BIN_DIR"
    tmp="$(mktemp)"
    curl -fsSL --connect-timeout 15 --max-time 300 --retry 3 -o "$tmp" "$url" \
        || { rm -f "$tmp"; die "Could not download wgcf: $url"; }
    wm_sha256_ok "$tmp" "$(_wgcf_sha)" || { rm -f "$tmp"; die "wgcf checksum mismatch: $url"; }
    install -m 755 "$tmp" "$WM_WGCF_BIN" || { rm -f "$tmp"; die "Cannot install wgcf."; }
    rm -f "$tmp"
}
_wgcf_sha() {
    case "$(wm_arch)" in
        amd64) echo "$WM_WGCF_SHA256_AMD64" ;;
        arm64) echo "$WM_WGCF_SHA256_ARM64" ;;
        armv7) echo "$WM_WGCF_SHA256_ARMV7" ;;
    esac
}

account_dir() { printf '%s/%s' "$WM_ACCOUNTS_DIR" "$1"; }

account_ids() {
    local n
    for n in $(seq 1 "$WM_MAX_ACCOUNTS"); do
        [[ -s "$WM_ACCOUNTS_DIR/$n/wgcf-profile.conf" ]] && echo "$n"
    done
    return 0
}
account_count() { account_ids | grep -c . || true; }
account_next_free() {
    local n
    for n in $(seq 1 "$WM_MAX_ACCOUNTS"); do
        [[ -s "$WM_ACCOUNTS_DIR/$n/wgcf-profile.conf" ]] || { echo "$n"; return 0; }
    done
    return 1
}

_profile_of() {   # <dir> <PrivateKey|PublicKey|Address>
    sed -n "s/^$2[[:space:]]*=[[:space:]]*//p" "$1/wgcf-profile.conf" | tr -d '\r'
}
profile_get() { _profile_of "$(account_dir "$1")" "$2"; }   # <n> <key>

# an endpoint found for this account wins over the server-wide one
account_endpoint() {   # <n>
    local e; e="$(cat "$(account_dir "$1")/endpoint" 2>/dev/null)"
    if [[ -n "$e" ]] && wm_endpoint_ok "$e"; then printf '%s' "$e"; else warp_endpoint; fi
}

_wgcf_in() { local dir="$1"; shift; ( cd "$dir" && "$WM_WGCF_BIN" "$@" </dev/null 2>&1 ); }

_account_set_license() {   # <dir> <key>
    local f="$1/wgcf-account.toml"
    { grep -v '^license_key' "$f"; printf "license_key = '%s'\n" "$2"; } >"$f.tmp" && mv -f "$f.tmp" "$f"
    _wgcf_in "$1" update >/dev/null
}

# swap a finished temporary folder into slot <n>
_account_store() {   # <tmpdir> <n>
    local dst; dst="$(account_dir "$2")"
    mkdir -p "$WM_ACCOUNTS_DIR"; chmod 700 "$WM_ACCOUNTS_DIR"
    rm -rf "$dst" && mv "$1" "$dst" && chmod 700 "$dst"
}

# <dir with a wgcf-account.toml>: add the license and build the profile
_account_profile() {
    local tmp="$1" key out
    key="$(conf_get license_key)"
    if [[ -n "$key" ]] && wm_license_ok "$key"; then
        _account_set_license "$tmp" "$key" || log_warn "The WARP+ key was not accepted for this account."
    fi
    if ! out="$(_wgcf_in "$tmp" generate)" || [[ ! -s "$tmp/wgcf-profile.conf" ]]; then
        log_error "Could not build a profile: $(printf '%s' "$out" | tail -n3)"
        rm -rf "$tmp"; return 1
    fi
}

# register into a temporary folder and print its path; nothing else changes
account_new() {
    wgcf_install
    local tmp try out=""
    tmp="$(mktemp -d)" || return 1
    for try in 1 2 3; do
        out="$(_wgcf_in "$tmp" register --accept-tos)"
        [[ -s "$tmp/wgcf-account.toml" ]] && break
        (( try < 3 )) && { log_warn "Registration attempt $try failed; retrying..."; sleep "${WM_REGISTER_WAIT:-15}"; }
    done
    if [[ ! -s "$tmp/wgcf-account.toml" ]]; then
        if grep -q 429 <<<"$out"; then
            log_error "Cloudflare rate-limited registration (429). Try later, or import an account: wm account import FILE"
        else
            log_error "WARP registration failed: $(printf '%s' "$out" | tail -n3)"
        fi
        rm -rf "$tmp"; return 1
    fi
    _account_profile "$tmp" && printf '%s' "$tmp"
}

account_register() {   # <slot>
    local tmp
    tmp="$(account_new)" || return 1
    _account_store "$tmp" "$1" && log_info "WARP account $1 is ready."
}

# make sure there are at least <count> accounts; succeeds if there is at least one
accounts_ensure() {
    local want="${1:-2}" n
    while (( $(account_count) < want )); do
        n="$(account_next_free)" || break
        account_register "$n" || break
    done
    (( $(account_count) > 0 ))
}

account_import() {   # <wgcf-account.toml>
    [[ -s "$1" ]] && grep -q '^private_key' "$1" || { log_error "Not a wgcf-account.toml: $1"; return 1; }
    wgcf_install
    local n tmp
    n="$(account_next_free)" || { log_error "All $WM_MAX_ACCOUNTS account slots are in use."; return 1; }
    tmp="$(mktemp -d)" || return 1
    cp "$1" "$tmp/wgcf-account.toml"
    _account_profile "$tmp" && _account_store "$tmp" "$n" && log_info "Imported as account $n."
}

account_remove() {   # <slot>
    wm_is_uint "$1" && [[ -d "$(account_dir "$1")" ]] || { log_error "No such account: $1"; return 1; }
    rm -rf "$(account_dir "$1")"
}

account_license() {   # <WARP+ key>
    local key="$1" n tmp ok=0
    wm_license_ok "$key" || { log_error "That does not look like a WARP+ license key."; return 1; }
    wgcf_install
    for n in $(account_ids); do
        tmp="$(mktemp -d)" || return 1
        cp "$(account_dir "$n")"/* "$tmp/"
        if _account_set_license "$tmp" "$key" && _wgcf_in "$tmp" generate >/dev/null; then
            _account_store "$tmp" "$n"; ok=$((ok+1))
        else
            rm -rf "$tmp"; log_warn "Account $n: key rejected (invalid, or device limit reached)."
        fi
    done
    (( ok > 0 )) || return 1
    conf_set license_key "$key"
    log_info "WARP+ key applied to $ok account(s)."
}

warp_endpoint() {
    local e; e="$(conf_get warp_endpoint)"
    if [[ -n "$e" ]] && wm_endpoint_ok "$e"; then printf '%s' "$e"; return; fi
    if [[ -n "$(ip -4 route show default 2>/dev/null)" ]]; then printf '162.159.192.1:2408'
    else printf '[2606:4700:d0::a29f:c001]:2408'; fi
}
