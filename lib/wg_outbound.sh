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

# Validate and save a WireGuard .conf file into WM_CUSTOM_WG_DIR.
# Prints the saved filename (basename) on stdout.
custom_wg_import_file() {
    local src="$1" name="${2:-}"
    [[ -s "$src" ]] || { log_error "WireGuard file not found or empty: $src"; return 1; }
    custom_wg_parse_to_json "$src" >/dev/null || return 1
    mkdir -p "$WM_CUSTOM_WG_DIR"
    chmod 700 "$WM_CUSTOM_WG_DIR" 2>/dev/null || true
    if [[ -z "$name" ]]; then
        name="$(basename "$src")"
    fi
    local fname; fname="$(_custom_wg_sanitize_name "$name")"
    local dest="${WM_CUSTOM_WG_DIR}/${fname}"
    install -m 600 "$src" "$dest"
    printf '%s\n' "$fname"
}

custom_wg_delete() {
    local fname="$1"
    [[ -n "$fname" ]] || return 1
    rm -f "${WM_CUSTOM_WG_DIR}/${fname}"
    if [[ "$(custom_wg_active)" == "$fname" ]]; then
        conf_set custom_wg_active ""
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

# Short label for the main menu status display.
outbound_label() {
    if [[ "$(egress_mode)" == "wireguard" ]]; then
        local a; a="$(custom_wg_active)"
        if [[ -n "$a" && -s "${WM_CUSTOM_WG_DIR}/${a}" ]]; then
            printf 'WG: %s' "${a%.conf}"
        else
            printf 'WG: (none)'
        fi
    else
        printf 'WARP'
    fi
}
