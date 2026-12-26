#!/usr/bin/env bash
# The Gemini test: a WARP exit is only good if gemini.google.com really opens
# through it. Google answers 200 even where Gemini is not available, so the page
# itself is read: it carries an availability flag and the country Google sees.
#
# "wm gemini find" (also run by the installer and the health check) looks for a
# working exit in this order: the accounts already loaded, other endpoints for the
# idle accounts, then new accounts.

WM_GEMINI_URL="https://gemini.google.com"
# the page's availability flag, in the two forms it has been seen
WM_GEMINI_MARK="${WM_GEMINI_MARK:-45631641,null,true|\"45631641\":true}"
WM_SEARCH_PORT=47960                                  # temporary engine for a candidate
WM_ENDPOINT_PREFIXES=(162.159.192 162.159.193 162.159.195 188.114.96 188.114.97 188.114.98 188.114.99)
WM_ENDPOINT_PORTS=(2408 500 1701 4500)

gemini_gate() { [[ "$(conf_get gemini_gate 1)" != 0 ]]; }

_setting_uint() {   # <key> <default>
    local v; v="$(conf_get "$1" "$2")"
    wm_is_uint "$v" && printf '%s' "$v" || printf '%s' "$2"
}

gemini_judge() {   # <page file> <http code> -> open CC | closed CC | unknown | unreachable
    [[ -z "$2" || "$2" == 000 ]] && { echo unreachable; return; }
    local cc; cc="$(grep -oE ',2,1,200,"[A-Z]{3}"' "$1" | head -n1 | cut -d'"' -f2)"
    if grep -qE "$WM_GEMINI_MARK" "$1"; then echo "open $cc"
    elif [[ -n "$cc" ]]; then echo "closed $cc"       # the app page, without the flag
    else echo unknown; fi                             # captcha or a changed page
}

_gemini_page() {   # <socks port> [curl options...] -> verdict
    local port="$1" tmp code; shift
    tmp="$(mktemp)"
    code="$(curl -s -L --max-redirs 5 --max-time "${WM_GEMINI_TIMEOUT:-25}" -A "$WM_UA" "$@" \
            -x "socks5://127.0.0.1:$port" -o "$tmp" -w '%{http_code}' "$WM_GEMINI_URL")"
    gemini_judge "$tmp" "$code"
    rm -f "$tmp"
}

# IPv4, and IPv6 as well when this server would really use it
gemini_check() {   # <socks port>
    local v4 v6 addr
    v4="$(_gemini_page "$1" -4)"
    if [[ "$v4" == open* && -n "$(ip -6 route show default 2>/dev/null)" ]]; then
        addr="$(getent ahostsv6 "${WM_GEMINI_URL#https://}" | awk '$1 !~ /^::ffff:/ { print $1; exit }')"
        if [[ -n "$addr" ]]; then
            v6="$(_gemini_page "$1" --resolve "${WM_GEMINI_URL#https://}:443:[$addr]")"
            [[ "$v6" == closed* ]] && { echo "$v6"; return; }
        fi
    fi
    echo "$v4"
}

# through the running engine; remembers a clear answer for the account
gemini_exit() {   # <warp-N|direct>
    local v; v="$(gemini_check "$(probe_port "$1")")"
    if [[ "$1" == warp-* && ( "$v" == open* || "$v" == closed* ) ]]; then
        printf '%s\n' "${v%% *}" >"$(account_dir "${1#warp-}")/gemini" 2>/dev/null
    fi
    echo "$v"
}

gemini_recorded() { cat "$(account_dir "$1")/gemini" 2>/dev/null; }   # open | closed | ""

random_endpoint() {
    printf '%s.%s:%s' "${WM_ENDPOINT_PREFIXES[RANDOM % ${#WM_ENDPOINT_PREFIXES[@]}]}" \
        $(( RANDOM % 254 + 1 )) "${WM_ENDPOINT_PORTS[RANDOM % ${#WM_ENDPOINT_PORTS[@]}]}"
}

_candidate_stop() {
    has_cmd pkill && pkill -f "run -c $WM_STATE_DIR/candidate.json" 2>/dev/null
    return 0
}

# Test an account and endpoint in a second, short-lived engine, so live traffic is
# not touched. Prints: open CC | closed CC | unknown | unreachable | no-tunnel
gemini_try() {   # <account dir> <endpoint>
    local dir="$1" ep="$2" pid n=0 v="no-tunnel" t
    local conf="$WM_STATE_DIR/candidate.json"
    _candidate_stop                                  # left over from an interrupted search
    ( umask 077; : >"$conf" )
    jq -n --argjson w "$(endpoint_json "$dir" "$ep" try)" --argjson port "$WM_SEARCH_PORT" '
        { log:{level:"error"}, dns:{servers:[{type:"local",tag:"local"}]}, endpoints:[$w],
          inbounds:[{type:"mixed",tag:"in",listen:"127.0.0.1",listen_port:$port}],
          route:{default_domain_resolver:"local",final:"try"} }' >"$conf"
    "$WM_SINGBOX_BIN" run -c "$conf" >/dev/null 2>&1 9>&- &
    pid=$!
    while (( n++ < 20 )); do
        ss -lnt 2>/dev/null | grep -q ":${WM_SEARCH_PORT}[[:space:]]" && break
        sleep 0.5
    done
    t="$(curl -s --max-time 12 -x "socks5h://127.0.0.1:$WM_SEARCH_PORT" https://www.cloudflare.com/cdn-cgi/trace)"
    [[ "$(trace_field warp "$t")" =~ ^(on|plus)$ ]] && v="$(gemini_check "$WM_SEARCH_PORT")"
    kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null
    _candidate_stop
    rm -f "$conf"
    echo "$v"
}

_gemini_use() {   # <slot> <country>
    api_select "warp-$1" || return 1
    printf 'open\n' >"$(account_dir "$1")/gemini"
    log_info "Gemini opens through WARP account $1${2:+ (Google sees $2)}."
}

# a slot for a newly found account: a free one, else one that is known not to work
_gemini_slot() {   # <slot in use>
    local n
    account_next_free && return 0
    for n in $(account_ids); do
        [[ "$n" != "$1" && "$(gemini_recorded "$n")" == closed ]] && { echo "$n"; return 0; }
    done
    for n in $(account_ids); do [[ "$n" != "$1" ]] && { echo "$n"; return 0; }; done
    return 1
}

# 0: the selected exit opens Gemini; 1: none found; 2: could not tell
gemini_find() {
    require_root
    # its own lock: a search takes minutes and must not stop the health check
    if has_cmd flock; then
        mkdir -p "$WM_STATE_DIR"
        exec 8>"$WM_STATE_DIR/gemini.lock"
        flock -n 8 || { log_warn "A Gemini search is already running."; return 2; }
    fi
    engine_active || { log_error "The engine is not running (wm apply)."; return 2; }
    local now active="" n v ep i slot tmp seen="" clear=0
    local budget new
    budget="$(_setting_uint gemini_tries 8)"
    new="$(_setting_uint gemini_new_accounts 3)"
    now="$(api_now)"
    [[ "$now" == warp-* ]] && active="${now#warp-}"

    # 1. accounts the engine already has, the one in use first
    for n in $active $(account_ids | grep -vx "${active:-0}"); do
        v="$(gemini_exit "warp-$n")"
        log_step "account $n: $v"
        [[ "$v" == open* ]] && { _gemini_use "$n" "${v#open }"; return; }
        [[ "$v" == closed* ]] && { clear=1; seen="${v#closed }"; }
        [[ "$v" == unreachable ]] && clear=1
    done
    # captcha or a changed page: searching would only burn accounts
    (( clear )) || { log_warn "Could not tell whether Gemini is available; not searching."; return 2; }

    # 2. other endpoints for the accounts that are not carrying traffic
    for n in $(account_ids | grep -vx "${active:-0}"); do
        for i in 1 2; do
            (( budget > 0 )) || break 2
            budget=$((budget - 1))
            ep="$(random_endpoint)"
            v="$(gemini_try "$(account_dir "$n")" "$ep")"
            log_step "account $n via $ep: $v"
            [[ "$v" == open* ]] || { [[ "$v" == closed* ]] && seen="${v#closed }"; continue; }
            printf '%s\n' "$ep" >"$(account_dir "$n")/endpoint"
            engine_apply && _gemini_use "$n" "${v#open }"
            return
        done
    done

    # 3. new accounts
    for (( i = 1; i <= new && budget > 0; i++ )); do
        tmp="$(account_new)" || break                 # rate limited: stop asking
        for ep in "$(warp_endpoint)" "$(random_endpoint)"; do
            (( budget > 0 )) || break
            budget=$((budget - 1))
            v="$(gemini_try "$tmp" "$ep")"
            log_step "new account via $ep: $v"
            if [[ "$v" == open* ]]; then
                slot="$(_gemini_slot "$active")" || { rm -rf "$tmp"; log_warn "No free account slot."; return 1; }
                printf '%s\n' "$ep" >"$tmp/endpoint"
                _account_store "$tmp" "$slot"
                engine_apply && _gemini_use "$slot" "${v#open }"
                return
            fi
            [[ "$v" == closed* ]] && seen="${v#closed }"
        done
        rm -rf "$tmp"
    done

    log_warn "No WARP exit that opens Gemini was found from this server${seen:+ (Google places them in: $seen)}."
    log_warn "Keeping the current account for the other services. Try again later: wm gemini find"
    return 1
}

gemini_report() {
    require_root
    engine_active || { log_error "The engine is not running (wm apply)."; return 1; }
    local now n v
    now="$(api_now)"
    printf '  %-10s %s\n' direct "$(gemini_exit direct)"
    for n in $(account_ids); do
        v="$(gemini_exit "warp-$n")"
        printf '  %-10s %s%s\n' "account $n" "$v" "$([[ "$now" == "warp-$n" ]] && echo '   <- in use')"
    done
}
