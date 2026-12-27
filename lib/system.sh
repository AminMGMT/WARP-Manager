#!/usr/bin/env bash
# systemd units, hooks, uninstall and the move from version 1.

WM_CMD="${WM_CMD:-/usr/local/bin/wm}"

units_install() {
    mkdir -p "$WM_SYSTEMD_DIR"
    cat >"$WM_SYSTEMD_DIR/$WM_SERVICE" <<EOF
[Unit]
Description=WARP Manager engine
After=network-online.target
Wants=network-online.target
StartLimitIntervalSec=0

[Service]
ExecStart=$WM_SINGBOX_BIN run -c $WM_ENGINE_CONF
# the redirect exists only while the engine is up
ExecStartPost=$WM_CMD hook up
ExecStopPost=$WM_CMD hook down
Restart=always
RestartSec=3
LimitNOFILE=1048576

[Install]
WantedBy=multi-user.target
EOF
    _timer_unit warp-manager-health "health" "OnBootSec=40" "OnUnitActiveSec=30" "AccuracySec=5"
    _timer_unit warp-manager-daily  "daily"  "OnCalendar=daily" "RandomizedDelaySec=1h" "Persistent=true"
    rm -f "$WM_SYSTEMD_DIR/warp-manager-gemini.service"      # from version 2
    systemctl daemon-reload
    systemctl enable "$WM_SERVICE" >/dev/null 2>&1
    systemctl enable --now warp-manager-health.timer warp-manager-daily.timer >/dev/null 2>&1
    return 0
}

_timer_unit() {   # <name> <wm-command> <timer lines...>
    local name="$1" cmd="$2"; shift 2
    printf '[Unit]\nDescription=WARP Manager %s\n\n[Service]\nType=oneshot\nExecStart=%s %s\n' \
        "$cmd" "$WM_CMD" "$cmd" >"$WM_SYSTEMD_DIR/$name.service"
    { printf '[Unit]\nDescription=WARP Manager %s timer\n\n[Timer]\n' "$cmd"
      printf '%s\n' "$@"
      printf '\n[Install]\nWantedBy=timers.target\n'; } >"$WM_SYSTEMD_DIR/$name.timer"
}

hook_up() {
    require_root
    engine_wait 30 || { log_error "The engine is not listening."; return 1; }
    transparent_wanted || return 0
    [[ -f "$WM_FAILOPEN_FLAG" ]] && return 0      # the health check restores it
    redirect_up || log_error "Redirect not installed; only the SOCKS port works."
    return 0
}
hook_down() { require_root; redirect_down; }

daily_run() {
    require_root
    rulesets_refresh                             # the engine reloads changed files itself
    # server names are resolved when the engine starts: if one stopped answering,
    # a restart picks up its new address
    local loaded answering
    loaded="$(jq '.endpoints | length' "$WM_ENGINE_CONF" 2>/dev/null)"
    answering="$(servers_measure | grep -c .)"
    (( answering < ${loaded:-0} )) && systemctl restart "$WM_SERVICE"
    return 0
}

WM_UPDATE_URL="${WM_UPDATE_URL:-https://github.com/AminMGMT/WARP-Manager/archive/refs/heads/main.tar.gz}"

# fetch the latest version from GitHub and run its installer over this one
update_run() {   # [menu: open the new version's menu afterwards]
    require_root
    local tmp src f back="${1:-}"
    tmp="$(mktemp -d)" || return 1
    log_step "Downloading the latest version..."
    if ! curl -fsSL --connect-timeout 15 --max-time 300 --retry 3 -o "$tmp/wm.tar.gz" "$WM_UPDATE_URL" \
       || ! tar -xzf "$tmp/wm.tar.gz" -C "$tmp"; then
        rm -rf "$tmp"; log_error "Could not download the update. Nothing was changed."; return 1
    fi
    src="$(echo "$tmp"/*/)"; src="${src%/}"
    for f in "$src/install.sh" "$src/bin/wm" "$src"/lib/*.sh; do
        [[ -f "$f" ]] && bash -n "$f" 2>/dev/null \
            || { rm -rf "$tmp"; log_error "The download is incomplete or damaged. Nothing was changed."; return 1; }
    done
    if diff -rq "$src/bin" "$WM_ROOT/bin" >/dev/null 2>&1 && diff -rq "$src/lib" "$WM_ROOT/lib" >/dev/null 2>&1 \
       && diff -rq "$src/data" "$WM_ROOT/data" >/dev/null 2>&1; then
        rm -rf "$tmp"; log_info "You already have the latest version."; return 0
    fi
    # the installer replaces the files that are running now, so hand over to it
    exec bash -c 'WM_UPDATING=1 bash "$1/install.sh"; rc=$?; rm -rf "$2"
        [ "$rc" = 0 ] && [ "$3" = menu ] && [ -t 0 ] && [ -t 1 ] && exec /usr/local/bin/wm
        exit "$rc"' wm-update "$src" "$tmp" "$back"
}

stop_all() {
    require_root
    systemctl disable --now warp-manager-health.timer warp-manager-daily.timer "$WM_SERVICE" >/dev/null 2>&1
    redirect_down
}

uninstall_all() {
    require_root
    stop_all
    rm -f "$WM_SYSTEMD_DIR/$WM_SERVICE" "$WM_SYSTEMD_DIR"/warp-manager-{health,daily}.{service,timer}
    systemctl daemon-reload
    rm -f /usr/local/bin/wm /usr/local/bin/warp-manager "$WM_LOG"
    rm -rf "$WM_CONF_DIR" "$WM_STATE_DIR" "$WM_BIN_DIR" "$WM_ROOT" "$WM_ROOT.v1"
    log_info "Removed."
}

# --- version 1 ------------------------------------------------------------
v1_present() {
    [[ -f "$WM_SYSTEMD_DIR/warp-manager-singbox.service" || -s "$WM_STATE_DIR/wgcf/wgcf-account.toml" ]]
}

# copies only; version 1 keeps running
v1_import_data() {
    local shipped="$1" f name
    ensure_dirs
    # services you added yourself move next to your settings
    for f in "$WM_ROOT"/data/providers/*.conf; do
        [[ -f "$f" ]] || continue
        name="${f##*/}"
        [[ "$name" == _custom.conf || -f "$shipped/$name" ]] && continue
        cp -n "$f" "$WM_CONF_DIR/providers/$name"
    done
    list_del "$WM_ENABLED_FILE" _custom
}

v1_stop() {
    require_root
    local u
    for u in watchdog.timer ipcheck.timer autorestart.timer adblock.timer boot.service singbox.service \
             watchdog.service ipcheck.service autorestart.service adblock.service; do
        systemctl disable --now "warp-manager-$u" >/dev/null 2>&1
        rm -f "$WM_SYSTEMD_DIR/warp-manager-$u"
    done
    nft delete table inet warp 2>/dev/null
    # only a tunnel that version 1 itself wrote
    if grep -q 'Generated by WARP Manager' /etc/wireguard/wgcf.conf 2>/dev/null; then
        systemctl disable --now wg-quick@wgcf >/dev/null 2>&1
        rm -f /etc/wireguard/wgcf.conf
    fi
    rm -f /etc/sysctl.d/99-warp-manager.conf "$WM_CONF_DIR/sing-box.json"
    systemctl daemon-reload
}
