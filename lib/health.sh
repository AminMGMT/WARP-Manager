#!/usr/bin/env bash
# Run every 30s by a timer. Its jobs:
#   1. apply again when the server files change
#   2. if traffic cannot get through the redirect, remove it (fail-open)
#   3. stay on the fastest server; leave a dead one at once; go direct only when
#      none answers

# the server's own traffic, which the redirect sends through the engine
_path_ok() {
    curl -s --max-time 6 -o /dev/null https://www.gstatic.com/generate_204 \
        || curl -s --max-time 6 -o /dev/null https://www.cloudflare.com/cdn-cgi/trace
}

# is the stamp file older than <seconds>? then renew it
_due() {   # <file> <seconds>
    local now last
    now="$(date +%s)"; last="$(cat "$1" 2>/dev/null)"
    [[ "$last" =~ ^[1-9][0-9]{0,11}$ ]] || last=0     # epoch seconds: 10 digits
    (( now - last >= $2 )) || return 1
    echo "$now" >"$1"
}

health_servers() {
    local now down="$WM_STATE_DIR/all-down"
    now="$(api_now)"
    [[ -n "$now" ]] || return 0                      # no servers in the engine
    # measure them all at intervals, while direct, and when the current one fails
    if [[ "$now" != direct ]] && ! _due "$WM_STATE_DIR/measured" "$(_setting_uint test_interval 180)"; then
        { server_alive "$now" || server_alive "$now"; } && { rm -f "$down"; return 0; }
        log_warn "health: server ${now#vpn-} does not answer."
    fi
    if servers_pick; then rm -f "$down"; return 0; fi
    [[ "$now" == direct ]] && return 0
    # one bad round can be a blip: give up only after two in a row
    if [[ -f "$down" ]]; then
        rm -f "$down"
        api_select direct && log_warn "health: no server answers; the selected services go direct."
    else
        touch "$down"
    fi
    return 0
}

health_run() {
    require_root
    wm_lock -n || return 0                 # an apply is in progress
    if [[ "$(servers_hash)" != "$(cat "$WM_HASH_FILE" 2>/dev/null)" ]]; then
        log_info "health: the server files changed; applying."
        engine_apply
        return 0
    fi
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
        elif [[ -f "$WM_FAILOPEN_FLAG" ]] && engine_listening && [[ -n "$(exit_trace direct)" ]]; then
            rm -f "$WM_FAILOPEN_FLAG"
            redirect_up && log_info "health: engine answers again; redirect restored."
        fi
    fi
    health_servers
}
