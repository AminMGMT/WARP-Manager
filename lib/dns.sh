#!/usr/bin/env bash
# "wm dns": which DNS servers answer for gemini.google.com, and does Gemini open
# at the address each one gives. It only reports; no setting on the server changes.

WM_DNS_NAME="gemini.google.com"

dns_servers() { list_read "$WM_ROOT/data/dns.conf"; }          # "address|provider"
wm_is_ip() { [[ "$1" =~ ^([0-9]{1,3}(\.[0-9]{1,3}){3}|[0-9A-Fa-f]*:[0-9A-Fa-f:]+)$ ]]; }

dns_query() {   # <server> -> "<address> <ms>", nothing when it does not answer
    dig "@$1" "$WM_DNS_NAME" A +time="${WM_DNS_TIMEOUT:-3}" +tries=2 +noall +answer +stats 2>/dev/null \
        | awk '$4 == "A" && ip == "" { ip = $5 } /^;; Query time:/ { ms = $4 }
               END { if (ip != "") print ip, ms + 0 }'
}

# the page at one particular address, through one of the probe ports
_dns_page() {   # <exit> <address>
    _gemini_page "$(probe_port "$1")" --resolve "$WM_DNS_NAME:443:$2"
}

# run "<function> <item>" for every item, a few at a time, one output file each
_dns_each() {   # <jobs> <out-prefix> <function> <item...>
    local jobs="$1" out="$2" fn="$3" i=0 running=0 item
    shift 3
    for item in "$@"; do
        "$fn" "$item" >"$out$i" 9>&- &
        i=$((i + 1)); running=$((running + 1))
        (( running >= jobs )) && { wait -n; running=$((running - 1)); }
    done
    wait
}

dns_check() {   # [server...]   (default: the list in data/dns.conf)
    require_root
    has_cmd dig || { log_error "'dig' is missing: apt install dnsutils  (dnf install bind-utils)"; return 1; }
    engine_active || { log_error "The engine is not running (wm apply)."; return 1; }

    local -a servers=() names=() addrs=()
    local s name skipped=0 v6=""
    [[ -n "$(ip -6 route show default 2>/dev/null)" ]] && v6=1
    if (( $# )); then
        for s in "$@"; do
            wm_is_ip "$s" || { log_error "Not an IP address: $s"; return 1; }
            servers+=("$s"); names+=("-")
        done
    else
        while IFS='|' read -r s name; do
            wm_is_ip "$s" || continue
            [[ "$s" == *:* && -z "$v6" ]] && { skipped=$((skipped + 1)); continue; }
            servers+=("$s"); names+=("$name")
        done < <(dns_servers)
    fi
    (( ${#servers[@]} )) || { log_warn "Nothing to test."; return 1; }

    # an address reserved for documentation: if it answers, something in between
    # is answering for every server
    [[ -n "$(dns_query 192.0.2.1)" ]] \
        && log_warn "This network intercepts DNS: the results below may all come from one resolver."

    local dir i ans ms
    dir="$(mktemp -d)" || return 1
    log_step "Asking ${#servers[@]} DNS servers for $WM_DNS_NAME..."
    _dns_each 24 "$dir/q" dns_query "${servers[@]}"

    # many servers give the same address: fetch each page only once
    for (( i = 0; i < ${#servers[@]}; i++ )); do
        read -r ans ms <"$dir/q$i" 2>/dev/null && wm_is_ip "$ans" && addrs+=("$ans")
    done
    if (( ! ${#addrs[@]} )); then
        rm -rf "$dir"; log_warn "None of the ${#servers[@]} servers answered (is outgoing port 53 blocked here?)."; return 1
    fi
    mapfile -t addrs < <(printf '%s\n' "${addrs[@]}" | sort -u)

    local now exit_tag=""
    now="$(api_now)"
    [[ "$now" == warp-* ]] && exit_tag="$now"
    log_step "Opening Gemini at the ${#addrs[@]} different addresses they gave..."
    local -A direct=() warp=()
    _dns_direct() { _dns_page direct "$1"; }
    _dns_warp() { _dns_page "$exit_tag" "$1"; }
    _dns_each 6 "$dir/d" _dns_direct "${addrs[@]}"
    [[ -n "$exit_tag" ]] && _dns_each 6 "$dir/w" _dns_warp "${addrs[@]}"
    for (( i = 0; i < ${#addrs[@]}; i++ )); do
        direct[${addrs[i]}]="$(cat "$dir/d$i" 2>/dev/null)"
        warp[${addrs[i]}]="$(cat "$dir/w$i" 2>/dev/null)"
    done

    printf '\n  %-24s %-11s %7s  %-15s %-12s %s\n' "DNS server" provider time answer direct "${exit_tag:-warp}"
    local answered=0 open=0
    local -a rows=()
    for (( i = 0; i < ${#servers[@]}; i++ )); do
        ans=""; read -r ans ms <"$dir/q$i" 2>/dev/null
        wm_is_ip "$ans" || continue
        answered=$((answered + 1))
        [[ "${direct[$ans]}" == open* || "${warp[$ans]}" == open* ]] && open=$((open + 1))
        rows+=("$ms|$(printf '  %-24s %-11s %5sms  %-15s %-12s %s' \
            "${servers[i]}" "${names[i]}" "$ms" "$ans" "${direct[$ans]}" "${warp[$ans]:--}")")
    done
    printf '%s\n' "${rows[@]}" | sort -t'|' -k1,1n | cut -d'|' -f2-
    rm -rf "$dir"

    printf '\n  %s of %s answered.' "$answered" "${#servers[@]}"
    (( skipped )) && printf '  (%s IPv6 servers skipped: this server has no IPv6.)' "$skipped"
    printf '\n  Gemini opens with %s of them.\n' "$open"
    if (( ! open )); then
        echo "  A DNS server only turns the name into an address. Google decides by the address"
        echo "  your connection comes from, so another DNS does not help, unless it is a"
        echo "  proxying \"smart DNS\". You can test one with: wm dns <its address>"
    fi
}
