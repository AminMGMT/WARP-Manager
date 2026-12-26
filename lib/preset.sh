#!/usr/bin/env bash
# Copy your choices to another server: services, own domains, client-traffic mode
# and WARP+ key. Accounts and test results stay per server (they depend on its IP).
# Same "WMP1" format as version 1, so old codes still import.

_preset_section() {   # <file> <section>
    awk -v s="[$2]" '
        $0 == s    { inside = 1; next }
        /^\[.*\]$/ { inside = 0 }
        inside && !/^[[:space:]]*(#|$)/ { print }
    ' "$1" | tr -d '\r'
}

preset_payload() {   # [nolicense]
    local key val
    printf '# warp-manager preset v1\n\n[settings]\n'
    for key in forward_mode license_key; do
        [[ "${1:-}" == nolicense && "$key" == license_key ]] && continue
        val="$(conf_get "$key")"
        [[ -n "$val" ]] && printf '%s=%s\n' "$key" "$val"
    done
    printf '\n[services]\n'; services_selected | sort
    printf '\n[custom-domains]\n'; custom_domains
}

preset_export() {   # [nolicense] -> one-line code (encoded, not encrypted)
    local tmp; tmp="$(mktemp)" || return 1
    preset_payload "${1:-}" >"$tmp"
    printf 'WMP1.%s.%s\n' "$(gzip -9 -c "$tmp" | base64 | tr -d '\n\r ')" "$(cksum <"$tmp" | awk '{print $1}')"
    rm -f "$tmp"
}

_preset_decode() {   # <code> <out-file>
    local tok body crc
    tok="$(printf '%s' "$1" | tr -d '[:space:]')"
    [[ "$tok" == WMP1.*.* ]] || return 1
    tok="${tok#WMP1.}"; body="${tok%.*}"; crc="${tok##*.}"
    printf '%s' "$body" | base64 -d 2>/dev/null | gzip -dc 2>/dev/null | head -c 100000 >"$2" || return 1
    [[ "$(cksum <"$2" | awk '{print $1}')" == "$crc" ]]
}

# A code is pasted from chats, so nothing in it is trusted: every value must have
# the shape its consumer expects.
preset_import() {   # <code or file>
    local src="$1" tmp line id d n=0
    tmp="$(mktemp)" || return 1
    if [[ -f "$src" ]]; then cp "$src" "$tmp"; else _preset_decode "$src" "$tmp" || { rm -f "$tmp"; log_error "Damaged or unknown preset."; return 1; }; fi
    head -n1 "$tmp" | grep -q '^# warp-manager preset v' || { rm -f "$tmp"; log_error "Not a warp-manager preset."; return 1; }
    mkdir -p "$WM_CONF_DIR"

    while IFS= read -r line; do
        case "$line" in
            forward_mode=off|forward_mode=auto|forward_mode=vpn|forward_mode=all)
                conf_set forward_mode "${line#*=}" ;;
            license_key=*)
                wm_license_ok "${line#*=}" && conf_set license_key "${line#*=}" ;;
        esac
    done < <(_preset_section "$tmp" settings)

    : >"$WM_ENABLED_FILE"
    while IFS= read -r id; do
        if service_enable "$id"; then n=$((n+1)); else log_warn "Unknown service skipped: $(printf '%q' "$id")"; fi
    done < <(_preset_section "$tmp" services | grep -vx '_custom')

    : >"$WM_CUSTOM_FILE"
    while IFS= read -r d; do
        wm_is_domain "$d" && list_add "$WM_CUSTOM_FILE" "$d"
    done < <(_preset_section "$tmp" custom-domains)

    rm -f "$tmp"
    log_info "Imported $n service(s)."
}
