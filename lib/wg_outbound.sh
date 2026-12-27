#!/usr/bin/env bash
# WARP Manager - custom WireGuard outbound manager (userspace inside sing-box).
# Lets the user switch selected traffic between Cloudflare WARP and any standard
# WireGuard .conf file (ProtonVPN, Surfshark, Mullvad, Windscribe, self-hosted).
# Requires common.sh sourced first.

WM_CUSTOM_WG_DIR="${WM_CUSTOM_WG_DIR:-${WM_CONF_DIR}/wireguard}"

# Active egress mode for selected services: "warp" (default) or "wireguard".
egress_mode() {
    local m; m="$(conf_get egress_mode warp)"
    [[ "$m" == "wireguard" ]] && printf 'wireguard' || printf 'warp'
}
egress_set_mode() {
    case "$1" in
        warp|wireguard) conf_set egress_mode "$1" ;;
        *) return 1 ;;
    esac
}

custom_wg_active() { conf_get custom_wg_active ""; }
custom_wg_active_path() {
    local a; a="$(custom_wg_active)"
    [[ -n "$a" ]] && printf '%s/%s' "$WM_CUSTOM_WG_DIR" "$a"
}

custom_wg_list() {
    [[ -d "$WM_CUSTOM_WG_DIR" ]] || return 0
    local f
    for f in "$WM_CUSTOM_WG_DIR"/*.conf; do
        [[ -e "$f" ]] || continue
        basename "$f"
    done | sort
}

# Sanitize a config name into a safe filename ending in .conf.
_custom_wg_sanitize_name() {
    local raw="${1:-}"
    raw="${raw%.conf}"
    raw="$(printf '%s' "$raw" | tr '[:space:]#' '--' | tr -cd 'a-zA-Z0-9._-')"
    raw="${raw##-}"; raw="${raw%%-}"
    [[ -n "$raw" ]] && printf '%s.conf' "$raw" || printf 'wg-%s.conf' "$(date +%s)"
}

# Parse a standard WireGuard .conf file and emit a sing-box 1.10.x outbound JSON
# object with tag "warp" and the provided routing_mark (to avoid TPROXY loops).
# Returns non-zero with an error message on stderr if required fields are missing.
custom_wg_parse_to_json() {
    local conf_file="$1" mark="${2:-${WM_MARK_DIRECT:-51889}}"
    [[ -s "$conf_file" ]] || { log_error "WireGuard config file not found: $conf_file"; return 1; }

    local section="" line key val
    local priv="" pub="" psk="" endpoint="" mtu="1280"
    local -a addrs=()

    while IFS= read -r line || [[ -n "$line" ]]; do
        line="${line%$'\r'}"
        # Trim leading/trailing whitespace
        line="${line#"${line%%[![:space:]]*}"}"
        line="${line%"${line##*[![:space:]]}"}"
        # Skip empty lines and full-line comments
        [[ -z "$line" || "$line" == \#* || "$line" == \;* ]] && continue
        if [[ "$line" =~ ^\[([^]]+)\]$ ]]; then
            section="${BASH_REMATCH[1],,}"
            continue
        fi
        [[ "$line" == *=* ]] || continue
        key="${line%%=*}"
        val="${line#*=}"
        key="${key%"${key##*[![:space:]]}"}"
        key="${key,,}"
        val="${val#"${val%%[![:space:]]*}"}"
        # Strip inline comments starting with whitespace + #
        val="${val%% #*}"
        val="${val%"${val##*[![:space:]]}"}"

        case "${section}:${key}" in
            interface:privatekey) priv="$val" ;;
            interface:address)
                local a
                for a in ${val//,/ }; do
                    [[ -n "$a" ]] && addrs+=("$a")
                done ;;
            interface:mtu)
                [[ "$val" =~ ^[0-9]+$ ]] && mtu="$val" ;;
            peer:publickey) pub="$val" ;;
            peer:presharedkey) psk="$val" ;;
            peer:endpoint) endpoint="$val" ;;
        esac
    done <"$conf_file"

    [[ -n "$priv" ]]     || { log_error "WireGuard config missing PrivateKey."; return 1; }
    [[ ${#addrs[@]} -gt 0 ]] || { log_error "WireGuard config missing Address."; return 1; }
    [[ -n "$pub" ]]      || { log_error "WireGuard config missing PublicKey."; return 1; }
    [[ -n "$endpoint" ]] || { log_error "WireGuard config missing Endpoint."; return 1; }

    local server="" port=""
    if [[ "$endpoint" =~ ^\[([^]]+)\]:([0-9]+)$ ]]; then
        server="${BASH_REMATCH[1]}"
        port="${BASH_REMATCH[2]}"
    elif [[ "$endpoint" =~ ^([^:]+):([0-9]+)$ ]]; then
        server="${BASH_REMATCH[1]}"
        port="${BASH_REMATCH[2]}"
    else
        log_error "Invalid WireGuard Endpoint format: $endpoint"
        return 1
    fi

    local addrs_json
    addrs_json="$(printf '%s\n' "${addrs[@]}" | jq -R . | jq -s .)"

    jq -n \
        --arg server "$server" \
        --argjson port "$port" \
        --argjson addrs "$addrs_json" \
        --arg priv "$priv" \
        --arg pub "$pub" \
        --arg psk "$psk" \
        --argjson mtu "$mtu" \
        --argjson mark "$mark" '
    {
      type: "wireguard",
      tag: "warp",
      server: $server,
      server_port: $port,
      local_address: $addrs,
      private_key: $priv,
      peer_public_key: $pub,
      mtu: $mtu,
      routing_mark: $mark
    } + (if $psk != "" then { pre_shared_key: $psk } else {} end)
    '
}

# Extract the endpoint host/IP (without :port) from a WireGuard .conf file.
_custom_wg_endpoint_ip() {
    local conf_file="$1" ep=""
    [[ -s "$conf_file" ]] || return 0
    ep="$(grep -iE '^[[:space:]]*Endpoint[[:space:]]*=' "$conf_file" 2>/dev/null \
        | grep -vE '^[[:space:]]*#' | head -n1 | cut -d= -f2- \
        | tr -d '\r' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//;s/[[:space:]]*#.*$//')"
    [[ -z "$ep" ]] && return 0
    if [[ "$ep" =~ ^\[([^]]+)\]:[0-9]+$ ]]; then
        printf '%s' "${BASH_REMATCH[1]}"
    elif [[ "$ep" =~ ^([^:]+):[0-9]+$ ]]; then
        printf '%s' "${BASH_REMATCH[1]}"
    else
        printf '%s' "$ep"
    fi
}

# Auto-derive a human-readable config name from a WireGuard .conf file:
# prefer a descriptive comment under [Peer] (e.g. "# US-FREE#6" in ProtonVPN),
# otherwise fall back to the endpoint IP/host — never a mktemp filename.
_custom_wg_extract_name() {
    local conf_file="$1" section="" line comment=""
    while IFS= read -r line || [[ -n "$line" ]]; do
        line="${line%$'\r'}"
        line="${line#"${line%%[![:space:]]*}"}"
        if [[ "$line" =~ ^\[([^]]+)\]$ ]]; then
            section="${BASH_REMATCH[1],,}"
            continue
        fi
        if [[ "$section" == "peer" && "$line" =~ ^#[[:space:]]*(.+)$ ]]; then
            local c="${BASH_REMATCH[1]}"
            # Skip boilerplate comments like "Uncomment the following..." or key=value notes
            [[ "$c" == *=* ]] && continue
            [[ "$c" =~ ^([Uu]ncomment|[Dd]elete|[Nn]ote) ]] && continue
            comment="$c"
            break
        fi
    done <"$conf_file"
    if [[ -n "$comment" ]]; then
        printf '%s' "$comment"
        return 0
    fi
    local ip; ip="$(_custom_wg_endpoint_ip "$conf_file")"
    [[ -n "$ip" ]] && { printf '%s' "$ip"; return 0; }
    printf 'wg-%s' "$(date +%s)"
}

# Validate and save a WireGuard .conf file into WM_CUSTOM_WG_DIR.
# Prints the saved filename (basename) on stdout.
custom_wg_import_file() {
    local src="$1" name="${2:-}"
    [[ -s "$src" ]] || { log_error "WireGuard file not found or empty: $src"; return 1; }
    custom_wg_parse_to_json "$src" >/dev/null || return 1
    mkdir -p "$WM_CUSTOM_WG_DIR"
    chmod 700 "$WM_CUSTOM_WG_DIR" 2>/dev/null || true
    if [[ -z "$name" ]]; then
        name="$(_custom_wg_extract_name "$src")"
    fi
    local fname; fname="$(_custom_wg_sanitize_name "$name")"
    local dest="${WM_CUSTOM_WG_DIR}/${fname}"
    install -m 600 "$src" "$dest"
    printf '%s\n' "$fname"
}

WM_WG_EXIT_IP_CACHE="${WM_STATE_DIR}/wg-exit-ip"
WM_WG_EXIT_IP_TTL="${WM_EXIT_IP_TTL:-120}"

# Query the REAL IPv4 exit IP and country through the active custom WireGuard outbound
# via the loopback-only SOCKS5 probe inbound (WM_PROBE_PORT).
# api4.ipify.org is IPv4-only (no AAAA record), so it never leaks an IPv6 address even
# when curl uses --socks5-hostname on a dual-stack WireGuard tunnel.
custom_wg_trace_ip() {
    local port="${WM_PROBE_PORT:-47920}" ip4="" cc="" out=""
    ip4="$(curl -4 -s --socks5-hostname "127.0.0.1:${port}" --connect-timeout 4 --max-time 8 \
        "https://api4.ipify.org" 2>/dev/null | tr -d '[:space:]')"
    if [[ "$ip4" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]]; then
        cc="$(curl -4 -s --socks5-hostname "127.0.0.1:${port}" --connect-timeout 4 --max-time 8 \
            "http://ip-api.com/json/${ip4}?fields=status,countryCode" 2>/dev/null \
            | jq -r 'if .status=="success" and (.countryCode//"")!="" then .countryCode else empty end' 2>/dev/null)"
        [[ -n "$cc" ]] && out="${ip4} (${cc})" || out="${ip4}"
    fi
    [[ -z "$out" ]] && out="-"
    if [[ "$out" != "-" ]]; then
        mkdir -p "$WM_STATE_DIR" 2>/dev/null || true
        printf '%s' "$out" >"$WM_WG_EXIT_IP_CACHE" 2>/dev/null || true
    fi
    printf '%s\n' "$out"
}

custom_wg_cache_clear() {
    rm -f "$WM_WG_EXIT_IP_CACHE" 2>/dev/null || true
}

custom_wg_cache_refresh_bg() {
    ( custom_wg_trace_ip >/dev/null 2>&1 & ) >/dev/null 2>&1
}

_custom_wg_cache_stale() {
    [[ -s "$WM_WG_EXIT_IP_CACHE" ]] || return 0
    local age; age=$(( $(date +%s) - $(stat -c %Y "$WM_WG_EXIT_IP_CACHE" 2>/dev/null || echo 0) ))
    (( age > WM_WG_EXIT_IP_TTL ))
}

custom_wg_exit_ip_cached() {
    local a p
    a="$(custom_wg_active)"
    p="${WM_CUSTOM_WG_DIR}/${a}"
    [[ -n "$a" && -s "$p" ]] || { echo "-"; return; }
    _custom_wg_cache_stale && custom_wg_cache_refresh_bg
    if [[ -s "$WM_WG_EXIT_IP_CACHE" ]]; then
        cat "$WM_WG_EXIT_IP_CACHE"
    else
        echo "checking..."
    fi
}

custom_wg_delete() {
    local fname="$1"
    [[ -n "$fname" ]] || return 1
    rm -f "${WM_CUSTOM_WG_DIR}/${fname}"
    if [[ "$(custom_wg_active)" == "$fname" ]]; then
        conf_set custom_wg_active ""
        custom_wg_cache_clear
        if [[ "$(egress_mode)" == "wireguard" ]]; then
            local next; next="$(custom_wg_list | head -n1)"
            if [[ -n "$next" ]]; then
                conf_set custom_wg_active "$next"
            else
                egress_set_mode warp
            fi
        fi
    fi
}

# Short label for the main menu status display (includes endpoint IP for WireGuard).
outbound_label() {
    if [[ "$(egress_mode)" == "wireguard" ]]; then
        local a p ip
        a="$(custom_wg_active)"
        p="${WM_CUSTOM_WG_DIR}/${a}"
        if [[ -n "$a" && -s "$p" ]]; then
            ip="$(_custom_wg_endpoint_ip "$p")"
            if [[ -n "$ip" && "$ip" != "${a%.conf}" ]]; then
                printf 'WG: %s (%s)' "${a%.conf}" "$ip"
            else
                printf 'WG: %s' "${a%.conf}"
            fi
        else
            printf 'WG: (none)'
        fi
    else
        printf 'WARP'
    fi
}
