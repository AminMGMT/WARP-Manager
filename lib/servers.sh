#!/usr/bin/env bash
# Your VPN servers: every WireGuard file in one folder (default /root/surfshark),
# for example all the US locations Surfshark offers. The engine measures them all
# and sends the selected services through the one that answers fastest. Only the
# fields below are read from a file: PostUp and the like are never run.

WM_SERVERS_DIR_DEFAULT="/root/surfshark"
WM_KEY_FILE="$WM_STATE_DIR/private.key"   # for files that carry no key of their own
WM_HASH_FILE="$WM_STATE_DIR/servers.hash" # what the running config was built from
WM_MAX_SERVERS=60

servers_dir() { conf_get servers_dir "$WM_SERVERS_DIR_DEFAULT"; }

server_files() {
    local f
    for f in "$(servers_dir)"/*.conf; do [[ -f "$f" ]] && printf '%s\n' "$f"; done
    return 0
}

_wg_field() {   # <file> <key>
    tr -d '\r' <"$1" | sed -n "s/^[[:space:]]*$2[[:space:]]*=[[:space:]]*//p" | head -n1 | sed 's/[[:space:]]*$//'
}
_wg_key_ok() { [[ "$1" =~ ^[A-Za-z0-9+/]{42}[AEIMQUYcgkosw048]=$ ]]; }

# sets S_PRIV S_PUB S_PSK S_HOST S_PORT S_ADDR; on failure S_WHY says why
_server_read() {   # <file>
    local ep a
    S_PRIV="$(_wg_field "$1" PrivateKey)"
    # a downloaded file may carry only a placeholder instead of your key
    _wg_key_ok "$S_PRIV" || S_PRIV="$(cat "$WM_KEY_FILE" 2>/dev/null)"
    _wg_key_ok "$S_PRIV" || { S_WHY="no private key in the file (set it once: wm key)"; return 1; }
    S_PUB="$(_wg_field "$1" PublicKey)"
    _wg_key_ok "$S_PUB" || { S_WHY="no valid PublicKey"; return 1; }
    S_PSK="$(_wg_field "$1" PresharedKey)"
    [[ -z "$S_PSK" ]] || _wg_key_ok "$S_PSK" || { S_WHY="damaged PresharedKey"; return 1; }
    ep="$(_wg_field "$1" Endpoint)"
    S_HOST="${ep%:*}"; S_PORT="${ep##*:}"; S_HOST="${S_HOST#[}"; S_HOST="${S_HOST%]}"
    { [[ "$ep" == *:* ]] && { wm_is_domain "$S_HOST" || wm_is_ip "$S_HOST"; } \
        && wm_is_uint "$S_PORT" && (( S_PORT > 0 && S_PORT < 65536 )); } \
        || { S_WHY="no valid Endpoint"; return 1; }
    S_ADDR=""
    for a in $(_wg_field "$1" Address | tr ',' ' '); do
        [[ "$a" =~ ^[0-9A-Fa-f.:]+(/[0-9]{1,3})?$ ]] && wm_is_ip "${a%/*}" || { S_WHY="invalid Address"; return 1; }
        [[ "$a" == */* ]] || { [[ "$a" == *:* ]] && a="$a/128" || a="$a/32"; }
        S_ADDR+="${S_ADDR:+,}$a"
    done
    [[ -n "$S_ADDR" ]] || { S_WHY="no Address"; return 1; }
}

# "us-nyc.prod.surfshark.com" is shown as us-nyc; an IP address takes the file name
_server_name() {   # <file> <host>
    local n="$2"
    if wm_is_ip "$n"; then n="${1##*/}"; n="${n%.conf}"; fi
    n="${n%%.*}"
    n="$(printf '%s' "$n" | tr 'A-Z' 'a-z' | tr -cs 'a-z0-9' '-')"
    n="${n#-}"; n="${n%-}"
    printf '%s' "${n:-server}"
}

# the usable servers as sing-box WireGuard endpoints (a JSON array, tags "vpn-<name>")
servers_json() {
    local f name base i key used=" " seen=" " count=0
    while IFS= read -r f; do
        _server_read "$f" || { log_warn "Skipped ${f##*/}: $S_WHY"; continue; }
        key="$S_HOST:$S_PORT:$S_PUB"
        [[ "$seen" == *" $key "* ]] && continue          # the same server twice
        seen+="$key "
        (( count < WM_MAX_SERVERS )) || { log_warn "Only the first $WM_MAX_SERVERS servers are used."; break; }
        count=$((count + 1))
        base="$(_server_name "$f" "$S_HOST")"; name="$base"; i=2
        while [[ "$used" == *" $name "* ]]; do name="$base-$i"; i=$((i + 1)); done
        used+="$name "
        # keys go through the environment, not the process list
        PRIV="$S_PRIV" PSK="$S_PSK" jq -cn --arg tag "vpn-$name" --arg pub "$S_PUB" --arg addr "$S_ADDR" \
               --arg host "$S_HOST" --argjson port "$S_PORT" --argjson mark "$WM_ENGINE_MARK" '
          { type:"wireguard", tag:$tag, system:false, mtu:1280, routing_mark:$mark,
            address:($addr | split(",")), private_key:env.PRIV,
            peers:[{ address:$host, port:$port, public_key:$pub,
                     allowed_ips:["0.0.0.0/0","::/0"], persistent_keepalive_interval:25 }
                   + (if env.PSK != "" then { pre_shared_key:env.PSK } else {} end)] }'
    done < <(server_files) | jq -sc .
}

# changes when a file is added, removed or edited, or the key is replaced
servers_hash() {
    local f
    { printf '%s\n' "$(servers_dir)"
      while IFS= read -r f; do printf '%s %s\n' "${f##*/}" "$(cksum <"$f")"; done < <(server_files)
      [[ -f "$WM_KEY_FILE" ]] && cksum <"$WM_KEY_FILE"
      true; } | cksum
}

servers_need_key() {
    local f
    while IFS= read -r f; do
        _server_read "$f" || [[ "$S_WHY" != "no private key"* ]] || return 0
    done < <(server_files)
    return 1
}

key_set() {
    require_root
    ensure_dirs
    local k=""
    if [[ -t 0 ]]; then read -rsp "PrivateKey (it stays hidden): " k; echo; else read -r k; fi
    k="$(tr -d '[:space:]' <<<"$k")"
    _wg_key_ok "$k" || { log_error "That is not a WireGuard key (44 characters, ending in =)."; return 1; }
    ( umask 077; printf '%s\n' "$k" >"$WM_KEY_FILE" )
    log_info "Key saved."
    engine_apply
}

# --- picking the fastest ------------------------------------------------------
# The engine times a small web request (to Google) through each server.

# "<ms> <tag>" for every server that answers now, fastest first
servers_measure() {
    _api --max-time 40 "http://127.0.0.1:$WM_API_PORT/group/exit/delay?timeout=5000" \
        | jq -r 'to_entries[] | select((.key | startswith("vpn-")) and (.value | type == "number"))
                 | "\(.value) \(.key)"' 2>/dev/null | sort -n
}

server_alive() {   # <tag>
    _api --max-time 8 "http://127.0.0.1:$WM_API_PORT/proxies/$1/delay?timeout=5000" \
        | jq -e '.delay > 0' >/dev/null 2>&1
}

# Use the fastest server. The current one is kept unless another is clearly
# faster, so the exit IP does not jump around on every small difference.
# Fails when no server answers.
servers_pick() {   # [measurements]
    local list best best_ms now now_ms
    if (( $# )); then list="$1"; else list="$(servers_measure)"; fi
    [[ -n "$list" ]] || return 1
    read -r best_ms best <<<"$list"
    now="$(api_now)"
    now_ms="$(awk -v t="$now" '$2 == t { print $1; exit }' <<<"$list")"
    [[ -n "$now_ms" ]] && (( now_ms <= best_ms + $(_setting_uint switch_tolerance 50) )) && return 0
    api_select "$best" && log_info "Now using server ${best#vpn-} (${best_ms} ms)."
}

servers_show() {
    require_root
    local dir f now list ms tag mark tags
    dir="$(servers_dir)"
    printf '  folder   %s\n' "$dir"
    if [[ -z "$(server_files)" ]]; then
        echo "  No server files yet. Copy your WireGuard .conf files into that folder."
        return 0
    fi
    while IFS= read -r f; do
        _server_read "$f" || printf '  skipped  %s: %s\n' "${f##*/}" "$S_WHY"
    done < <(server_files)
    engine_active || { echo "  The engine is not running (wm apply)."; return 1; }
    tags="$(jq -r '.endpoints[].tag' "$WM_ENGINE_CONF" 2>/dev/null)"
    [[ -n "$tags" ]] || { echo "  No usable server is loaded (wm apply)."; return 1; }
    echo "  Measuring..."
    list="$(servers_measure)"
    servers_pick "$list" || true
    now="$(api_now)"
    echo
    while read -r ms tag; do
        mark=" "; [[ "$tag" == "$now" ]] && mark="*"
        printf '  %s %-24s %5s ms\n' "$mark" "${tag#vpn-}" "$ms"
    done < <(printf '%s\n' "$list" | grep .)
    for tag in $tags; do
        grep -q " $tag\$" <<<"$list" || printf '    %-24s %s\n' "${tag#vpn-}" "no answer"
    done
    echo
    echo "  * = in use. The time is a small web request through that server."
    [[ "$now" == direct ]] && echo "  No server answers: the selected services go direct until one does."
    return 0
}
