#!/usr/bin/env bash
# WARP Manager - WARP WireGuard engine (wgcf based, non-global / fwmark routing)
# Requires common.sh to be sourced first.

WARP_ENDPOINT="${WARP_ENDPOINT:-engage.cloudflareclient.com:2408}"
WARP_MTU="${WARP_MTU:-1280}"

# --- install the wgcf helper binary --------------------------------------
# true if the file exists and is a real ELF executable (not an HTML error page)
_is_elf() { [[ -s "$1" ]] && head -c4 "$1" 2>/dev/null | grep -qa ELF; }

wgcf_install() {
    if [[ -x "$WM_WGCF_BIN" ]] && _is_elf "$WM_WGCF_BIN"; then return 0; fi
    log_step "Installing wgcf..."
    local arch
    case "$(uname -m)" in
        x86_64|amd64) arch="amd64" ;;
        aarch64|arm64) arch="arm64" ;;
        armv7l|armhf) arch="armv7" ;;
        *) die "Unsupported architecture for wgcf: $(uname -m)" ;;
    esac
    # candidate versions: latest from the API first, then known-good fallbacks
    local -a tags=()
    local latest
    latest="$(curl -fsSL --connect-timeout 10 https://api.github.com/repos/ViRb3/wgcf/releases/latest 2>/dev/null \
              | grep -oP '"tag_name":\s*"\K[^"]+' | head -n1)"
    [[ -n "$latest" ]] && tags+=("$latest")
    tags+=(v2.2.27 v2.2.24 v2.2.22 v2.2.19)
    local tag url
    for tag in "${tags[@]}"; do
        url="https://github.com/ViRb3/wgcf/releases/download/${tag}/wgcf_${tag#v}_linux_${arch}"
        log_step "  trying wgcf ${tag}..."
        if curl -fsSL --connect-timeout 15 -o "$WM_WGCF_BIN" "$url" && _is_elf "$WM_WGCF_BIN"; then
            chmod +x "$WM_WGCF_BIN"
            log_info "wgcf ${tag} installed."
            return 0
        fi
        log_warn "  wgcf ${tag} download failed."
    done
    die "Could not install a working wgcf binary (network/GitHub blocked?). Last URL: $url"
}

# --- register a WARP account & generate a profile ------------------------
# Returns 0 on success, 1 on failure (does NOT die, so callers can recover).
warp_register() {
    ensure_dirs
    wgcf_install
    cd "$WM_WGCF_DIR" || { log_error "Could not cd into $WM_WGCF_DIR."; return 1; }
    local acct="$WM_WGCF_DIR/wgcf-account.toml"
    # drop an empty/corrupt leftover so wgcf won't refuse to overwrite it
    [[ -f "$acct" && ! -s "$acct" ]] && rm -f "$acct"

    if [[ ! -s "$acct" ]]; then
        log_step "Registering a WARP account..."
        local n=0 out wait
        while [[ ! -s "$acct" ]]; do
            out="$("$WM_WGCF_BIN" register --accept-tos </dev/null 2>&1)"
            # success = the account file now exists (ignore wgcf's exit code, which
            # can be non-zero even after the account was created), or wgcf reports
            # an account already exists.
            [[ -s "$acct" ]] && break
            grep -qi 'existing account' <<<"$out" && break
            n=$((n+1))
            if [[ $n -ge 5 ]]; then
                if grep -q '429' <<<"$out"; then
                    log_error "Cloudflare rate-limited registration (429) from this server's IP."
                    log_error "Wait a few minutes and retry, or import an account from a working server."
                else
                    log_error "wgcf register failed:"; printf '%s\n' "$out" >&2
                fi
                return 1
            fi
            if grep -q '429' <<<"$out"; then wait=$(( 15 * n )); [[ $wait -gt 45 ]] && wait=45; else wait=5; fi
            log_warn "Registration attempt $n failed; retrying in ${wait}s..."
            sleep "$wait"
        done
    fi

    log_step "Generating WireGuard profile..."
    local gout
    if ! gout="$("$WM_WGCF_BIN" generate --profile "$WM_WGCF_DIR/wgcf-profile.conf" </dev/null 2>&1)"; then
        # a corrupt account can break generate: reset once and retry a fresh register
        log_warn "generate failed ($gout); re-registering a fresh account..."
        rm -f "$acct" "$WM_WGCF_DIR/wgcf-profile.conf"
        "$WM_WGCF_BIN" register --accept-tos </dev/null >/dev/null 2>&1 || true
        if ! gout="$("$WM_WGCF_BIN" generate --profile "$WM_WGCF_DIR/wgcf-profile.conf" </dev/null 2>&1)"; then
            log_error "wgcf generate failed: $gout"
            return 1
        fi
    fi
    log_info "WARP account is ready."
    return 0
}

# Import a wgcf-account.toml registered elsewhere (bypasses 429-blocked IPs).
warp_import_account() {
    require_root
    local src="$1"
    [[ -s "$src" ]] || { log_error "Account file not found: $src"; return 1; }
    grep -qE 'private_key|access_token' "$src" || { log_error "Not a valid wgcf-account.toml: $src"; return 1; }
    ensure_dirs; wgcf_install
    cp -f "$src" "$WM_WGCF_DIR/wgcf-account.toml"
    cd "$WM_WGCF_DIR" || return 1
    if ! "$WM_WGCF_BIN" generate --profile "$WM_WGCF_DIR/wgcf-profile.conf" </dev/null >/dev/null 2>&1; then
        log_error "Could not generate a profile from the imported account."
        return 1
    fi
    local lic; lic="$(conf_get license_key)"; [[ -n "$lic" ]] && warp_apply_license "$lic"
    warp_up                     # regenerates the wg config itself (warp_ensure_config)
    log_info "Account imported. WARP exit: $(warp_trace_ip)"
}

# Pick a WARP peer endpoint that actually completes a handshake. The hostname
# endpoint in the wgcf profile frequently fails on a VPS, so prefer the fixed
# anycast IPs (like every known-good WARP script) and fall back to the hostname.
# Override with `warp_endpoint = IP:PORT` in manager.conf if you need a specific one.
warp_pick_endpoint() {
    local ov; ov="$(conf_get warp_endpoint)"
    [[ -n "$ov" ]] && { printf '%s' "$ov"; return; }
    if ping -c1 -W1 "$WM_WARP_ENDPOINT_IP4" >/dev/null 2>&1; then
        printf '%s:%s' "$WM_WARP_ENDPOINT_IP4" "$WM_WARP_ENDPOINT_PORT"
    elif ping6 -c1 -W1 "$WM_WARP_ENDPOINT_IP6" >/dev/null 2>&1 \
      || ping -6 -c1 -W1 "$WM_WARP_ENDPOINT_IP6" >/dev/null 2>&1; then
        printf '[%s]:%s' "$WM_WARP_ENDPOINT_IP6" "$WM_WARP_ENDPOINT_PORT"
    else
        # ICMP may be filtered; the anycast v4 IP is still the best default on a
        # v4 VPS. Only drop to the hostname if we have no IPv4 address at all.
        if ip -4 addr show scope global 2>/dev/null | grep -q 'inet '; then
            printf '%s:%s' "$WM_WARP_ENDPOINT_IP4" "$WM_WARP_ENDPOINT_PORT"
        else
            printf '%s:%s' "$WM_WARP_ENDPOINT_HOST" "$WM_WARP_ENDPOINT_PORT"
        fi
    fi
}

# --- build our own wg config with non-global fwmark routing --------------
warp_write_conf() {
    local prof="$WM_WGCF_DIR/wgcf-profile.conf"
    [[ -f "$prof" ]] || die "wgcf profile not found; run warp_register first."

    local priv addr4 addr6 pub endpoint
    priv="$(grep -oP '^PrivateKey\s*=\s*\K.*' "$prof" | head -n1)"
    addr4="$(grep -oP '^Address\s*=\s*\K[0-9.]+/[0-9]+' "$prof" | head -n1)"
    addr6="$(grep -oP '^Address\s*=\s*\K[0-9a-fA-F:]+/[0-9]+' "$prof" | head -n1)"
    pub="$(grep -oP '^PublicKey\s*=\s*\K.*' "$prof" | head -n1)"
    endpoint="$(warp_pick_endpoint)"
    [[ -n "$endpoint" ]] || endpoint="$WARP_ENDPOINT"
    [[ -n "$priv" && -n "$pub" && -n "$addr4" ]] || die "Failed to parse wgcf profile."

    mkdir -p /etc/wireguard
    {
        cat <<EOF
# Generated by WARP Manager - do not edit by hand.
# Non-global mode: only packets marked with fwmark ${WM_FWMARK} exit via WARP.
[Interface]
PrivateKey = ${priv}
Address = ${addr4}
EOF
        [[ -n "$addr6" ]] && echo "Address = ${addr6}"
        cat <<EOF
MTU = ${WARP_MTU}
Table = off
PostUp   = ip -4 route add default dev ${WM_IFACE} table ${WM_TABLE}
PostUp   = ip -4 rule add fwmark ${WM_FWMARK} lookup ${WM_TABLE}
PostUp   = ip -4 rule add from ${addr4%%/*} lookup ${WM_TABLE}
PostUp   = ip -6 route add default dev ${WM_IFACE} table ${WM_TABLE} 2>/dev/null || true
PostUp   = ip -6 rule add fwmark ${WM_FWMARK} lookup ${WM_TABLE} 2>/dev/null || true
$( [[ -n "$addr6" ]] && echo "PostUp   = ip -6 rule add from ${addr6%%/*} lookup ${WM_TABLE} 2>/dev/null || true" )
PostDown = ip -4 rule del fwmark ${WM_FWMARK} lookup ${WM_TABLE} 2>/dev/null || true
PostDown = ip -4 rule del from ${addr4%%/*} lookup ${WM_TABLE} 2>/dev/null || true
PostDown = ip -6 rule del fwmark ${WM_FWMARK} lookup ${WM_TABLE} 2>/dev/null || true
$( [[ -n "$addr6" ]] && echo "PostDown = ip -6 rule del from ${addr6%%/*} lookup ${WM_TABLE} 2>/dev/null || true" )
PostDown = ip -4 route flush table ${WM_TABLE} 2>/dev/null || true
PostDown = ip -6 route flush table ${WM_TABLE} 2>/dev/null || true

[Peer]
PublicKey = ${pub}
AllowedIPs = 0.0.0.0/0, ::/0
Endpoint = ${endpoint}
PersistentKeepalive = 25
EOF
    } >"$WM_WG_CONF"
    chmod 600 "$WM_WG_CONF"
    log_info "WireGuard config written: ${WM_WG_CONF}"
}

# Make sure a WARP account is registered and the wg config exists (self-healing).
# Returns 1 (without dying) if registration is blocked, so callers can recover.
warp_ensure_config() {
    if [[ ! -f "$WM_WGCF_DIR/wgcf-profile.conf" ]]; then
        log_warn "WARP profile not found; setting up WARP now..."
        warp_register || return 1
    fi
    # Always regenerate the wg config from the profile so endpoint/routing fixes
    # propagate to existing installs (the file is machine-generated; do not hand-edit).
    warp_write_conf
    [[ -f "$WM_WG_CONF" ]]
}

# Hash of the wg config the interface was last brought up with, so warp_up can tell
# a real config change from a redundant call.
WM_WG_CONF_STAMP="${WM_STATE_DIR}/wgconf.sha1"
_warp_conf_stamp()   { sha1sum "$WM_WG_CONF" 2>/dev/null | cut -d' ' -f1 >"$WM_WG_CONF_STAMP" 2>/dev/null || true; }
_warp_conf_changed() {
    [[ -s "$WM_WG_CONF_STAMP" ]] || return 0     # never stamped: assume changed
    [[ "$(sha1sum "$WM_WG_CONF" 2>/dev/null | cut -d' ' -f1)" != "$(cat "$WM_WG_CONF_STAMP" 2>/dev/null)" ]]
}

# Official toggle: warp_enabled=0 keeps sing-box/nftables/adblock running in direct mode
# without starting or probing the WireGuard tunnel. Default is 1 (enabled).
warp_is_enabled() { [[ "$(conf_get warp_enabled 1)" != "0" ]]; }
warp_enable()     { conf_set warp_enabled 1; }
warp_disable()    { conf_set warp_enabled 0; }

warp_up() {
    require_root
    if ! warp_is_enabled; then
        log_info "WARP is disabled (warp_enabled=0); skipping wg-quick@${WM_IFACE}."
        return 0
    fi
    warp_ensure_config || { log_error "WARP is not configured (registration blocked?). Import an account or retry."; return 1; }
    _warp_sysctl
    systemctl enable "wg-quick@${WM_IFACE}" >/dev/null 2>&1 || true
    if systemctl is-active --quiet "wg-quick@${WM_IFACE}"; then
        # Restarting the tunnel drops every connection riding it and forces the
        # engine to reload behind it, so don't do it for nothing: if the tunnel is
        # healthy and the generated config is byte-for-byte what it is already
        # running, leave it alone.
        if warp_is_healthy && ! _warp_conf_changed; then
            log_info "WARP is already up and healthy; left untouched."
            return 0
        fi
        systemctl restart "wg-quick@${WM_IFACE}"
    else
        systemctl start "wg-quick@${WM_IFACE}"
    fi
    sleep 1
    if systemctl is-active --quiet "wg-quick@${WM_IFACE}"; then
        _warp_conf_stamp
        log_info "WARP interface (${WM_IFACE}) is up."
    else
        log_error "Failed to bring up the WARP interface:"
        journalctl -u "wg-quick@${WM_IFACE}" --no-pager -n 20 >&2 || true
        return 1
    fi
}

warp_down() {
    require_root
    systemctl disable "wg-quick@${WM_IFACE}" >/dev/null 2>&1 || true
    systemctl stop "wg-quick@${WM_IFACE}" >/dev/null 2>&1 || true
    rm -f "$WM_EXIT_IP_CACHE"        # stale IP must not linger in the header
    log_info "WARP interface stopped."
}

warp_restart() {
    require_root
    warp_ensure_config
    systemctl restart "wg-quick@${WM_IFACE}" || { log_error "Restart failed:"; journalctl -u "wg-quick@${WM_IFACE}" --no-pager -n 15 >&2; return 1; }
    sleep 1
    warp_status_short
}

_warp_sysctl() {
    # loose reverse-path filtering so WARP replies are accepted
    cat >/etc/sysctl.d/99-warp-manager.conf <<EOF
net.ipv4.conf.all.rp_filter = 2
net.ipv4.conf.default.rp_filter = 2
net.ipv6.conf.all.forwarding = 1
net.ipv4.ip_forward = 1
# TPROXY delivers diverted traffic to a 127.0.0.1 socket via a local route on lo
net.ipv4.conf.all.route_localnet = 1
net.ipv4.conf.lo.route_localnet = 1
EOF
    sysctl --system >/dev/null 2>&1 || true
}

warp_is_up() { systemctl is-active --quiet "wg-quick@${WM_IFACE}"; }

# wg-quick reports "active" as soon as the interface exists, even when the tunnel
# never completed a handshake — routing services into it then black-holes them and
# every selected site fails with a TLS "unexpected eof". Trust the handshake age
# instead: WireGuard rekeys well inside two minutes while a peer is alive.
WM_WARP_HANDSHAKE_MAX_AGE="${WM_WARP_HANDSHAKE_MAX_AGE:-180}"

# Does WARP actually carry IPv6? wg-quick happily brings up an IPv6 address whose
# path black-holes; sending traffic there shows up as tproxy6 dials timing out and
# sites failing over IPv6 while IPv4 is fine (google.com dead, github.com fine).
# So probe it instead of assuming, and cache the answer briefly — this is consulted
# whenever the config or the nft rules are rebuilt.
WM_V6_CACHE="${WM_STATE_DIR}/warp-v6-ok"
WM_V6_CACHE_TTL=300
warp_v6_works() {
    warp_is_enabled || return 1
    wm_have_v6 || return 1
    warp_is_up || return 1
    if [[ -f "$WM_V6_CACHE" ]]; then
        local age; age=$(( $(date +%s) - $(stat -c %Y "$WM_V6_CACHE" 2>/dev/null || echo 0) ))
        if (( age < WM_V6_CACHE_TTL )); then [[ "$(cat "$WM_V6_CACHE" 2>/dev/null)" == "1" ]]; return $?; fi
    fi
    local a rc=1
    a="$(ip -6 -o addr show dev "$WM_IFACE" scope global 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -n1)"
    if [[ -n "$a" ]] \
       && curl -s -6 --interface "$a" --connect-timeout 4 --max-time 8 -o /dev/null "$CF_TRACE_URL" 2>/dev/null; then
        rc=0
    fi
    mkdir -p "$WM_STATE_DIR" 2>/dev/null
    printf '%s' "$(( rc == 0 ? 1 : 0 ))" >"$WM_V6_CACHE" 2>/dev/null || true
    return $rc
}

warp_is_healthy() {
    warp_is_enabled || return 1
    warp_is_up || return 1
    local hs now
    hs="$(wg show "$WM_IFACE" latest-handshakes 2>/dev/null | awk '{print $2; exit}')"
    now="$(date +%s)"
    # Fast path: a recent handshake proves the peer is alive, no network needed.
    if [[ -n "$hs" && "$hs" != "0" ]] && (( now - hs < WM_WARP_HANDSHAKE_MAX_AGE )); then
        return 0
    fi
    # A stale handshake does NOT mean the tunnel is dead: WireGuard only rekeys while
    # data is actually flowing, so an idle WARP legitimately looks old. Judging on age
    # alone made the watchdog flip between "warp" and "degraded" and rebuild the engine
    # every few minutes. Confirm with a real probe instead — which also revives the
    # handshake when the peer is alive.
    curl -s --interface "$(_warp_bind_addr)" --connect-timeout 4 --max-time 8 \
         -o /dev/null "$CF_TRACE_URL" 2>/dev/null
}

warp_status_short() {
    if warp_is_up; then
        echo "${C_GREEN}running${C_RESET}"
    else
        echo "${C_RED}stopped${C_RESET}"
    fi
}

# Query the exit identity as seen *through* WARP (forces egress via the wgcf device).
# Bounded by --max-time so a dead tunnel can never hang the caller; the result is
# cached so the menu header can render instantly without touching the network.
# The address curl must bind to so a probe egresses through WARP. Binding to the
# tunnel's own source IP activates the `ip rule from <addr> lookup 51888` policy
# route; device binding depends on a main-table route that Table=off omits, so it
# can fail even when the tunnel is healthy. Falls back to the device name.
_warp_bind_addr() {
    local a; a="$(ip -4 -o addr show dev "$WM_IFACE" 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -n1)"
    [[ -n "$a" ]] && printf '%s' "$a" || printf '%s' "$WM_IFACE"
}

warp_trace_ip() {
    warp_is_up || { echo "-"; return; }
    local bind; bind="$(_warp_bind_addr)"
    local out
    out="$(curl -s --interface "$bind" --connect-timeout 4 --max-time 8 "$CF_TRACE_URL" 2>/dev/null \
        | awk -F= '/^ip=/{ip=$2} /^warp=/{w=$2} END{if(ip!="")printf "%s (warp=%s)",ip,w; else print "-"}')"
    [[ -z "$out" ]] && out="-"
    # refresh the cache only on a real answer, so a transient failure keeps the last IP
    [[ "$out" != "-" ]] && printf '%s' "$out" >"$WM_EXIT_IP_CACHE" 2>/dev/null
    printf '%s\n' "$out"
}

# Refresh the cached exit IP without blocking the caller. Fully detached so the
# menu never waits on it and no job-control noise reaches the terminal.
warp_cache_refresh_bg() {
    warp_is_up || return 0
    ( warp_trace_ip >/dev/null 2>&1 & ) >/dev/null 2>&1
}

# True when the cache is missing or older than the TTL.
_warp_cache_stale() {
    [[ -s "$WM_EXIT_IP_CACHE" ]] || return 0
    local age; age=$(( $(date +%s) - $(stat -c %Y "$WM_EXIT_IP_CACHE" 2>/dev/null || echo 0) ))
    (( age > WM_EXIT_IP_TTL ))
}

# Instant, non-blocking exit IP for the menu header: reads the cached value only.
# Never touches the network itself; when the value is missing or stale it kicks off
# a background refresh so the next redraw shows the real IP.
warp_exit_ip_cached() {
    warp_is_up || { echo "-"; return; }
    _warp_cache_stale && warp_cache_refresh_bg
    if [[ -s "$WM_EXIT_IP_CACHE" ]]; then cat "$WM_EXIT_IP_CACHE"; else echo "-"; fi
}

# Show geo/location of the WARP exit (country + Cloudflare datacenter + city).
warp_location() {
    warp_is_up || { echo "WARP is not running."; return; }
    local t ip loc colo bind; bind="$(_warp_bind_addr)"
    t="$(curl -s --interface "$bind" --connect-timeout 4 --max-time 8 "$CF_TRACE_URL" 2>/dev/null)"
    ip="$(awk -F= '/^ip=/{print $2}' <<<"$t")"
    loc="$(awk -F= '/^loc=/{print $2}' <<<"$t")"
    colo="$(awk -F= '/^colo=/{print $2}' <<<"$t")"
    [[ -z "$ip" ]] && { echo "Could not reach Cloudflare through WARP."; return; }
    # bonus: city/org via ipinfo (best effort, may be unavailable)
    local city org info
    info="$(curl -s --interface "$bind" --connect-timeout 4 --max-time 8 "https://ipinfo.io/${ip}/json" 2>/dev/null)"
    city="$(grep -oP '"city":\s*"\K[^"]+' <<<"$info" 2>/dev/null)"
    org="$(grep -oP '"org":\s*"\K[^"]+'  <<<"$info" 2>/dev/null)"
    printf 'IP:          %s\n' "$ip"
    printf 'Country:     %s\n' "${loc:-?}"
    printf 'CF datacenter: %s\n' "${colo:-?}"
    [[ -n "$city" ]] && printf 'City:        %s\n' "$city"
    [[ -n "$org"  ]] && printf 'Network:     %s\n' "$org"
}

# --- changing the exit IP ------------------------------------------------
# Registering a new account changes who Cloudflare thinks you are, but NOT where
# you come out: the free-WARP egress is drawn from a pool tied to the edge you
# connect to, so a fresh account very often lands on the exact same address —
# which is why "Change IP" could hand back the IP it had just replaced.
#
# The entry point is the lever that actually moves you: Cloudflare announces WARP
# on several anycast prefixes and a long list of ports, and a different one can put
# you on a different edge and pool. So a rotation registers once and then walks a
# few endpoints, keeping the first that BOTH completes a handshake AND reports a
# different exit IP. Every candidate is verified before it is kept, so a dead
# endpoint can never be left behind on a production tunnel.
WM_WARP_ENDPOINT_PREFIXES="162.159.192 162.159.193 162.159.195 188.114.96 188.114.97 188.114.98 188.114.99"
WM_WARP_ENDPOINT_PORTS="2408 500 854 859 864 878 880 890 891 894 903 908 928 934 939 942 943 945 946 955 968 987 988 1002 1010 1014 1018 1070 1074 1180 1387 1701 1843 2371 2506 3138 3476 3581 3854 4177 4198 4233 4500 5279 5956 7103 7152 7156 7281 7559 8319 8742 8854 8886"
WM_WARP_ROTATE_TRIES="${WM_WARP_ROTATE_TRIES:-6}"
WM_WARP_HANDSHAKE_WAIT="${WM_WARP_HANDSHAKE_WAIT:-8}"

# <n> — the first candidate keeps the .1 host, which is always live, so a rotation
# has a reliable baseline before it starts exploring the rest of the prefix.
_warp_candidate_endpoint() {
    local n="${1:-2}"
    local -a pfx ports
    read -ra pfx   <<<"$WM_WARP_ENDPOINT_PREFIXES"
    read -ra ports <<<"$WM_WARP_ENDPOINT_PORTS"
    local host=1
    (( n > 1 )) && host=$(( RANDOM % 254 + 1 ))
    printf '%s.%s:%s' "${pfx[RANDOM % ${#pfx[@]}]}" "$host" "${ports[RANDOM % ${#ports[@]}]}"
}

# The exit address alone, no formatting — used to compare before/after.
_warp_exit_ip_only() {
    curl -s --interface "$(_warp_bind_addr)" --connect-timeout 4 --max-time 8 \
        "$CF_TRACE_URL" 2>/dev/null | awk -F= '/^ip=/{print $2}'
}

# Bring the tunnel up on one endpoint and echo the exit IP it yields.
# Non-zero (and no output) when that endpoint never handshakes.
_warp_try_endpoint() {
    local ep="$1" n=0
    conf_set warp_endpoint "$ep"
    warp_write_conf >/dev/null 2>&1 || return 1
    systemctl restart "wg-quick@${WM_IFACE}" >/dev/null 2>&1 || return 1
    _warp_conf_stamp
    while (( n++ < WM_WARP_HANDSHAKE_WAIT )); do
        warp_is_healthy && break
        sleep 1
    done
    warp_is_healthy || return 1
    _warp_exit_ip_only
}

# Set for the caller to report honestly instead of announcing a change that may
# not have happened.
WARP_OLD_IP=""
WARP_NEW_IP=""

# Returns 0 when the tunnel is healthy afterwards (whether or not the IP moved),
# 1 when it could not be brought back at all. Compare WARP_OLD_IP/WARP_NEW_IP to
# tell the two apart.
warp_change_ip() {
    require_root
    local old_ep bkp i ep new_ip last_ok="" had_rules=0
    WARP_OLD_IP="$(_warp_exit_ip_only)"
    WARP_NEW_IP=""
    old_ep="$(conf_get warp_endpoint)"

    # This deliberately flaps the tunnel several times. Traffic aimed at a
    # half-up WARP would black-hole, so take the divert rules out of the path
    # first — everything simply flows direct while we work.
    if command -v routing_installed >/dev/null 2>&1 && routing_installed; then
        had_rules=1; routing_teardown >/dev/null 2>&1
    fi
    wm_maintenance_begin

    # A 429 halfway through must not leave this server with no WARP identity at
    # all, so the current account is kept until a new one is really in hand.
    bkp="$(mktemp -d)"
    cp -f "$WM_WGCF_DIR/wgcf-account.toml" "$bkp/" 2>/dev/null || true
    cp -f "$WM_WGCF_DIR/wgcf-profile.conf" "$bkp/" 2>/dev/null || true

    _warp_change_ip_restore() {
        cp -f "$bkp/wgcf-account.toml" "$WM_WGCF_DIR/" 2>/dev/null || true
        cp -f "$bkp/wgcf-profile.conf" "$WM_WGCF_DIR/" 2>/dev/null || true
        conf_set warp_endpoint "$old_ep"
        warp_up >/dev/null 2>&1 || true
    }
    _warp_change_ip_finish() {
        rm -rf "$bkp"
        unset -f _warp_change_ip_restore _warp_change_ip_finish
        [[ "$had_rules" -eq 1 ]] && routing_apply >/dev/null 2>&1
        wm_maintenance_end
    }

    log_step "Creating a new WARP account (changing IP)..."
    rm -f "$WM_WGCF_DIR/wgcf-account.toml" "$WM_WGCF_DIR/wgcf-profile.conf"
    if ! warp_register; then
        log_error "Registration failed (rate-limited?). Restoring the previous account."
        _warp_change_ip_restore
        WARP_NEW_IP="$(_warp_exit_ip_only)"
        _warp_change_ip_finish
        return 1
    fi
    local lic; lic="$(conf_get license_key)"
    [[ -n "$lic" ]] && warp_apply_license "$lic" >/dev/null 2>&1

    for (( i = 1; i <= WM_WARP_ROTATE_TRIES; i++ )); do
        ep="$(_warp_candidate_endpoint "$i")"
        log_step "  trying WARP endpoint ${ep}..."
        new_ip="$(_warp_try_endpoint "$ep")" || { log_warn "  ${ep} did not handshake."; continue; }
        [[ -z "$new_ip" ]] && continue
        last_ok="$ep"; WARP_NEW_IP="$new_ip"
        if [[ -z "$WARP_OLD_IP" || "$new_ip" != "$WARP_OLD_IP" ]]; then
            warp_trace_ip >/dev/null 2>&1      # refresh the cached header value
            _warp_change_ip_finish
            log_info "New WARP IP: ${new_ip} (was ${WARP_OLD_IP:-unknown}) via ${ep}."
            return 0
        fi
        log_warn "  ${ep} still exits as ${new_ip}; trying another endpoint."
    done

    if [[ -n "$last_ok" ]]; then
        # The tunnel is fine on a new account — Cloudflare just kept this server on
        # the same edge. Say so rather than claiming a change that did not happen.
        warp_trace_ip >/dev/null 2>&1
        _warp_change_ip_finish
        log_warn "Cloudflare returned the same exit IP (${WARP_OLD_IP}) on every endpoint tried."
        return 0
    fi

    log_error "No WARP endpoint completed a handshake; restoring the previous settings."
    _warp_change_ip_restore
    WARP_NEW_IP="$(_warp_exit_ip_only)"
    _warp_change_ip_finish
    return 1
}

# Apply a WARP+ license key to the current account.
warp_apply_license() {
    require_root
    local key="$1"
    [[ -n "$key" ]] || { log_warn "License key is empty."; return 1; }
    wgcf_install
    [[ -f "$WM_WGCF_DIR/wgcf-account.toml" ]] || warp_register
    cd "$WM_WGCF_DIR" || return 1
    if grep -q '^license_key' wgcf-account.toml 2>/dev/null; then
        sed -i "s|^license_key.*|license_key = '${key}'|" wgcf-account.toml
    else
        printf "license_key = '%s'\n" "$key" >>wgcf-account.toml
    fi
    log_step "Applying WARP+ license..."
    if "$WM_WGCF_BIN" update >/dev/null 2>&1; then
        "$WM_WGCF_BIN" generate --profile "$WM_WGCF_DIR/wgcf-profile.conf" >/dev/null 2>&1
        conf_set license_key "$key"
        log_info "WARP+ license applied."
    else
        log_error "Failed to apply license (invalid key or device limit reached)."
        return 1
    fi
}

warp_clear_license() {
    require_root
    conf_set license_key ""
    log_info "License cleared (free WARP). Change IP or refresh to apply."
}

# Report WARP account type (WARP vs WARP+) via trace warp= field.
warp_plan() {
    warp_is_up || { echo "-"; return; }
    local w; w="$(curl -s --interface "$(_warp_bind_addr)" --connect-timeout 4 --max-time 8 "$CF_TRACE_URL" 2>/dev/null | awk -F= '/^warp=/{print $2}')"
    case "$w" in
        plus) echo "WARP+" ;;
        on)   echo "WARP" ;;
        *)    echo "-" ;;
    esac
}
