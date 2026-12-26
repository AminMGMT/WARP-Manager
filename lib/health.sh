#!/usr/bin/env bash
# Run every 30s by a timer. Three jobs:
#   1. if traffic cannot get through the redirect, remove it (fail-open)
#   2. keep the selector on a WARP account that really works, else on "direct"
#   3. every 10 minutes, make sure Gemini still opens through that account

warp_ok() {   # <warp-N>  (two tries, so one blip does not cause a switch)
    local t i
    for i in 1 2; do
        t="$(warp_trace "$1")"
        [[ "$(trace_field warp "$t")" =~ ^(on|plus)$ ]] && return 0
    done
    return 1
}

# the server's own traffic, which the redirect sends through the engine
_path_ok() {
    curl -s --max-time 6 -o /dev/null https://www.gstatic.com/generate_204 \
        || curl -s --max-time 6 -o /dev/null https://www.cloudflare.com/cdn-cgi/trace
}

_select_logged() {   # <tag> <message>
    api_select "$1" && log_info "$2"
}

# accounts that opened Gemini last time are tried first
accounts_preferred() {
    local n
    for n in $(account_ids); do [[ "$(gemini_recorded "$n")" == open ]] && echo "$n"; done
    for n in $(account_ids); do [[ "$(gemini_recorded "$n")" == open ]] || echo "$n"; done
}

# is the stamp file older than <seconds>? then renew it
_due() {   # <file> <seconds>
    local now last
    now="$(date +%s)"; last="$(cat "$1" 2>/dev/null)"
    [[ "$last" =~ ^[1-9][0-9]{0,11}$ ]] || last=0     # epoch seconds: 10 digits
    (( now - last >= $2 )) || return 1
    echo "$now" >"$1"
}

health_gemini() {
    gemini_gate || return 0
    local now n v
    now="$(api_now)"
    [[ "$now" == warp-* ]] || return 0
    _due "$WM_STATE_DIR/gemini.checked" "$(_setting_uint gemini_interval 600)" || return 0
    v="$(gemini_exit "$now")"
    [[ "$v" == closed* || "$v" == unreachable ]] || return 0
    log_warn "health: Gemini does not open through ${now} ($v)."
    for n in $(accounts_preferred); do
        [[ "warp-$n" == "$now" ]] && continue
        warp_ok "warp-$n" && [[ "$(gemini_exit "warp-$n")" == open* ]] \
            && { _select_logged "warp-$n" "health: now using WARP account $n for Gemini."; return 0; }
    done
    # A full search registers accounts, so not more often than every 6 hours, and
    # as a unit of its own so this check keeps running meanwhile.
    _due "$WM_STATE_DIR/gemini.searched" 21600 && systemctl start --no-block warp-manager-gemini.service
    return 0
}

health_exits() {
    local now n down="$WM_STATE_DIR/all-down"
    now="$(api_now)"
    [[ -n "$now" ]] || { log_warn "health: the engine API does not answer."; return 1; }
    [[ "$now" != direct ]] && warp_ok "$now" && { rm -f "$down"; return 0; }
    for n in $(accounts_preferred); do
        [[ "warp-$n" == "$now" ]] && continue
        warp_ok "warp-$n" && { rm -f "$down"; _select_logged "warp-$n" "health: now using WARP account $n."; return 0; }
    done
    [[ "$now" == direct ]] && return 0
    # one bad round can be a blip: give up on WARP only after two in a row
    if [[ -f "$down" ]]; then
        rm -f "$down"
        _select_logged direct "health: no WARP account works; services go direct."
    else
        touch "$down"
    fi
    return 0
}

health_run() {
    require_root
    wm_lock -n || return 0                 # an apply is in progress
    engine_active || return 0              # the unit already removed the redirect
    if transparent_wanted; then
        if redirect_installed; then
            if ! _path_ok && ! _path_ok; then
                redirect_down
                touch "$WM_FAILOPEN_FLAG"
                log_warn "health: traffic is not getting through; redirect removed, restarting the engine."
                systemctl restart "$WM_SERVICE"
                return 0
            fi
        elif [[ -f "$WM_FAILOPEN_FLAG" ]] && engine_listening && [[ -n "$(warp_trace direct)" ]]; then
            rm -f "$WM_FAILOPEN_FLAG"
            redirect_up && log_info "health: engine answers again; redirect restored."
        fi
    fi
    health_exits && health_gemini
}

# move to the next account that works ("change IP")
warp_rotate() {
    require_root
    local now n ids after=() before=()
    now="$(api_now)"
    [[ -n "$now" ]] || { log_error "The engine is not running."; return 1; }
    for n in $(account_ids); do
        if [[ "$now" == warp-* ]] && (( n <= ${now#warp-} )); then before+=("$n"); else after+=("$n"); fi
    done
    for n in "${after[@]}" "${before[@]}"; do
        [[ "warp-$n" == "$now" ]] && continue
        gemini_gate && [[ "$(gemini_recorded "$n")" == closed ]] && continue
        warp_ok "warp-$n" && { _select_logged "warp-$n" "Now using WARP account $n."; return 0; }
    done
    log_warn "No other working account. Add one with: wm account add"
    return 1
}
