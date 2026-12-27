#!/usr/bin/env bash
# The service catalogue, your selection and your own domains.
# Shipped services live in $WM_ROOT/data; yours in $WM_CONF_DIR/providers, which
# updates never touch.

provider_file() {
    wm_is_id "$1" || return 1
    local d
    for d in "$WM_CONF_DIR/providers" "$WM_ROOT/data/providers"; do
        [[ -f "$d/$1.conf" ]] && { printf '%s' "$d/$1.conf"; return 0; }
    done
    return 1
}

prov_field() {   # <id> <key>
    local f; f="$(provider_file "$1")" || return 1
    awk -v k="$2" 'index($0, k"=")==1 { print substr($0, length(k)+2); exit }' "$f" | tr -d '\r'
}

prov_name() { local n; n="$(prov_field "$1" name)"; printf '%s' "${n:-$1}"; }

_user_providers() {
    local f
    for f in "$WM_CONF_DIR"/providers/*.conf; do
        [[ -f "$f" ]] && { f="${f##*/}"; printf '%s\n' "${f%.conf}"; }
    done
    return 0
}

catalog_categories() {
    sed -n 's/^\[\(.*\)\][[:space:]]*$/\1/p' "$WM_ROOT/data/groups.conf" 2>/dev/null
    [[ -n "$(_user_providers)" ]] && echo "My services"
    return 0
}

catalog_members() {   # <category>
    if [[ "$1" == "My services" ]]; then _user_providers; return 0; fi
    awk -v want="[$1]" '
        /^[[:space:]]*(#|$)/ { next }
        /^\[.*\]/            { inside = ($0 == want); next }
        inside               { print $1 }
    ' "$WM_ROOT/data/groups.conf"
}

# --- selection ------------------------------------------------------------
service_enabled() { list_has "$WM_ENABLED_FILE" "$1"; }
service_enable()  { provider_file "$1" >/dev/null || return 1; list_add "$WM_ENABLED_FILE" "$1"; }
service_disable() { list_del "$WM_ENABLED_FILE" "$1"; }
services_selected() {
    local id
    while read -r id; do
        provider_file "$id" >/dev/null && printf '%s\n' "$id"
    done < <(list_read "$WM_ENABLED_FILE")
    return 0
}

# address ranges of a service that names one (network=<id>), for connections
# whose domain cannot be read
service_networks() {   # <id> [field naming the list]
    local net line
    net="$(prov_field "$1" "${2:-network}")"
    wm_is_id "$net" && [[ -f "$WM_ROOT/data/networks/$net.txt" ]] || return 0
    while read -r line; do
        [[ "$line" =~ ^[0-9a-fA-F.:]+/[0-9]{1,3}$ ]] && printf '%s\n' "$line"
    done < <(tr -d '\r' <"$WM_ROOT/data/networks/$net.txt")
    return 0
}

# --- own domains ----------------------------------------------------------
domain_clean() {   # accepts a URL, prints the bare host; fails if it is not a domain
    local d="$1"
    d="${d#*://}"; d="${d%%/*}"; d="${d%%:*}"; d="${d#\*.}"
    d="$(printf '%s' "$d" | tr 'A-Z' 'a-z')"
    wm_is_domain "$d" && printf '%s' "$d"
}
domain_add() { local d; d="$(domain_clean "$1")" || { log_error "Not a domain: $1"; return 1; }; list_add "$WM_CUSTOM_FILE" "$d"; }
domain_del() { list_del "$WM_CUSTOM_FILE" "$1"; }
custom_domains() {
    local d
    while read -r d; do wm_is_domain "$d" && printf '%s\n' "$d"; done < <(list_read "$WM_CUSTOM_FILE" | tr -d '\r')
    return 0
}
