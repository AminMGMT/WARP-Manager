#!/usr/bin/env bash
# The engine (sing-box): install, generate config, apply, and its control API.
# Your VPN servers run inside it as WireGuard endpoints "vpn-<name>"; the selector
# "exit" holds the one in use, or "direct" when none of them answers.

WM_SERVICE="warp-manager.service"

engine_install() {
    [[ -x "$WM_SINGBOX_BIN" ]] && return 0
    local arch want name tmp url
    arch="$(wm_arch)" || exit 1
    case "$arch" in
        amd64) want="$WM_SINGBOX_SHA256_AMD64" ;;
        arm64) want="$WM_SINGBOX_SHA256_ARM64" ;;
        armv7) want="$WM_SINGBOX_SHA256_ARMV7" ;;
    esac
    name="sing-box-${WM_SINGBOX_VER}-linux-${arch}-musl"
    url="https://github.com/SagerNet/sing-box/releases/download/v${WM_SINGBOX_VER}/${name}.tar.gz"
    log_step "Installing sing-box $WM_SINGBOX_VER..."
    mkdir -p "$WM_BIN_DIR"
    tmp="$(mktemp -d)" || return 1
    curl -fsSL --connect-timeout 20 --max-time 600 --retry 3 -o "$tmp/sb.tgz" "$url" \
        || { rm -rf "$tmp"; die "Could not download sing-box: $url"; }
    # checked before unpacking: nothing from an unexpected archive touches the disk
    wm_sha256_ok "$tmp/sb.tgz" "$want" || { rm -rf "$tmp"; die "sing-box checksum mismatch: $url"; }
    tar -xzf "$tmp/sb.tgz" -C "$tmp" && install -m 755 "$tmp/$name/sing-box" "$WM_SINGBOX_BIN" \
        || { rm -rf "$tmp"; die "Could not unpack or install sing-box."; }
    rm -rf "$tmp"
}

# --- rule-sets ------------------------------------------------------------
# Downloaded by us and used as local files, so GitHub is never needed while the
# engine is on the traffic path. A missing category just goes unmatched.
wm_is_category() { [[ "$1" =~ ^[a-z0-9][a-z0-9!@_-]{0,63}$ ]]; }

ruleset_fetch() {   # <name> [max-age-seconds]
    local name="$1" max="${2:-604800}" dest tmp age
    wm_is_category "$name" || return 1
    dest="$WM_RULESET_DIR/geosite-$name.srs"
    mkdir -p "$WM_RULESET_DIR"
    if [[ -s "$dest" ]]; then
        age=$(( $(date +%s) - $(stat -c %Y "$dest" 2>/dev/null || echo 0) ))
        (( age < max )) && return 0
    fi
    tmp="$(mktemp)"
    if curl -fsSL --connect-timeout 15 --max-time 90 -o "$tmp" \
         "https://raw.githubusercontent.com/SagerNet/sing-geosite/rule-set/geosite-$name.srs" \
       && [[ -s "$tmp" ]]; then
        install -m 644 "$tmp" "$dest"
    fi
    rm -f "$tmp"
    [[ -s "$dest" ]]
}

rulesets_refresh() {
    local id cat
    while read -r id; do
        cat="$(prov_field "$id" category)"
        [[ -n "$cat" ]] && { ruleset_fetch "$cat" 518400 || log_warn "Rule-set '$cat' is unavailable."; }
    done < <(services_selected)
    return 0
}

# --- config ---------------------------------------------------------------
# what is selected, as "<kind> <value>" lines:
#   dom = domain through the VPN, pri = the same and it beats the YouTube
#   carve-out, cat = geosite category through the VPN, ip = address range
#   through the VPN
_engine_selection() {
    local id kind d cat
    while read -r id; do
        kind=dom
        [[ "$(prov_field "$id" priority)" == 1 ]] && kind=pri
        cat="$(prov_field "$id" category)"
        if [[ -n "$cat" ]] && wm_is_category "$cat" && [[ -s "$WM_RULESET_DIR/geosite-$cat.srs" ]]; then
            echo "cat $cat"
        fi
        for d in $(prov_field "$id" domains | tr -d '*'); do
            wm_is_domain "$d" && echo "$kind $d"
        done
        service_networks "$id" | sed 's/^/ip /' 
    done < <(services_selected)
    custom_domains | sed 's/^/dom /'
}

_json_list() {   # <kind> from the selection on stdin -> JSON array
    awk -v k="$1" '$1 == k { print $2 }' | sort -u | jq -R . | jq -sc .
}

host_has_v6() { ip -6 addr show dev lo 2>/dev/null | grep -q '::1'; }

engine_config() {   # -> JSON on stdout
    local sel servers active secret has_v6=false
    sel="$(_engine_selection)"
    servers="$(servers_json)"
    active="$(cat "$WM_STATE_DIR/active" 2>/dev/null)"
    secret="$(api_secret)"
    host_has_v6 && has_v6=true

    # the servers carry private keys: through the environment, not the process list
    SERVERS="$servers" jq -n \
        --argjson dom "$(_json_list dom <<<"$sel")" \
        --argjson pri "$(_json_list pri <<<"$sel")" \
        --argjson cat "$(_json_list cat <<<"$sel")" \
        --argjson ips "$(_json_list ip <<<"$sel")" \
        --argjson has_v6 "$has_v6" \
        --arg rsdir "$WM_RULESET_DIR" --arg active "$active" --arg secret "$secret" \
        --argjson tport "$WM_TPROXY_PORT" --argjson sport "$WM_SOCKS_PORT" \
        --argjson pport "$WM_PROBE_PORT" --argjson vport "$WM_VPN_PROBE_PORT" \
        --argjson aport "$WM_API_PORT" --argjson mark "$WM_ENGINE_MARK" '
    (env.SERVERS | fromjson) as $servers
    | ($servers | map(.tag)) as $tags
    | ($tags | length > 0) as $vpn
    # a server with an IPv4 address only cannot carry IPv6
    | ($servers | any(.address | any(contains(":")) | not)) as $v4
    | def subs: map("." + .);
      # refuse IPv6 then, so apps fall back to IPv4, and look names up as IPv4
      def v4_first($match):
        if $v4 then
          [ $match + { ip_version:6, action:"reject" },
            $match + { action:"resolve", strategy:"ipv4_only" } ] else [] end;
      # QUIC (UDP) goes through the tunnel like TCP: refusing it here would only
      # drop the packets, and clients would sit waiting before they try TCP
      def via($d):
        if ($d|length) == 0 or ($vpn|not) then [] else
          v4_first({ domain:$d }) + v4_first({ domain_suffix:($d|subs) }) +
          [ { domain:$d, outbound:"exit" },
            { domain_suffix:($d|subs), outbound:"exit" } ] end;
      def via_sets($c):
        if ($c|length) == 0 or ($vpn|not) then [] else
          v4_first({ rule_set:($c|map("geosite-" + .)) }) +
          [ { rule_set:($c|map("geosite-" + .)), outbound:"exit" } ] end;
      # by address, for connections whose domain the engine cannot read
      def via_ips($i):
        if ($i|length) == 0 or ($vpn|not) then [] else
          (if $v4 then [ { ip_cidr:$i, ip_version:6, action:"reject" } ] else [] end)
          + [ { ip_cidr:$i, outbound:"exit" } ] end;
    {
      log: { level:"warn", timestamp:true },
      dns: { servers: [ { type:"local", tag:"local" } ] },
      endpoints: $servers,
      inbounds: (
        [ { type:"tproxy", tag:"tproxy4", listen:"127.0.0.1", listen_port:$tport } ]
        + (if $has_v6 then [ { type:"tproxy", tag:"tproxy6", listen:"::1", listen_port:$tport } ] else [] end)
        + [ { type:"mixed", tag:"socks", listen:"127.0.0.1", listen_port:$sport },
            { type:"mixed", tag:"probe-direct", listen:"127.0.0.1", listen_port:$pport } ]
        + (if $vpn then [ { type:"mixed", tag:"probe-vpn", listen:"127.0.0.1", listen_port:$vport } ] else [] end)
      ),
      outbounds: ([ { type:"direct", tag:"direct" } ]
        + (if $vpn then
             [ { type:"selector", tag:"exit", outbounds:($tags + ["direct"]),
                 # never start on "direct": the health check decides that, and a
                 # restart must not inherit it from a bad moment
                 default:( if ($tags | index($active)) then $active else $tags[0] end ) } ]
           else [] end)),
      route: {
        default_mark: $mark,
        default_domain_resolver: "local",
        rules: (
          # the probe ports always use their own exit
          [ { inbound:"probe-direct", outbound:"direct" } ]
          + (if $vpn then
               (if $v4 then [ { inbound:"probe-vpn", action:"resolve", strategy:"ipv4_only" } ] else [] end)
               + [ { inbound:"probe-vpn", outbound:"exit" } ]
             else [] end)
          + [ { action:"sniff" },
              # never tunnelled: the connectivity checks client apps measure
              # their ping against
              { domain_suffix:[".gstatic.com",".msftconnecttest.com",".msftncsi.com"], outbound:"direct" },
              { domain:["clients3.google.com","clients4.google.com","gstatic.com","www.apple.com",
                        "captive.apple.com","msftconnecttest.com","msftncsi.com",
                        "detectportal.firefox.com","www.cloudflare.com"],
                outbound:"direct" } ]
          + via($pri)
          # YouTube video stays off the tunnel
          + [ { domain_suffix:[".youtube.com",".googlevideo.com",".ytimg.com",".ggpht.com"], outbound:"direct" },
              { domain:["youtube.com","youtu.be","googlevideo.com","ytimg.com","youtubei.googleapis.com"],
                outbound:"direct" } ]
          + via_sets($cat)
          + via($dom)
          + via_ips($ips)
        ),
        rule_set: ($cat | map({ type:"local", tag:("geosite-" + .), format:"binary",
                                path:($rsdir + "/geosite-" + . + ".srs") })),
        final: "direct"
      },
      experimental: { clash_api: { external_controller:("127.0.0.1:" + ($aport|tostring)), secret:$secret } }
    }'
}

# --- apply ----------------------------------------------------------------
engine_listening() { ss -lnt 2>/dev/null | grep -q ":${WM_TPROXY_PORT}[[:space:]]"; }
engine_wait() {
    local n="${1:-20}"
    while (( n-- > 0 )); do engine_listening && return 0; sleep 1; done
    return 1
}
engine_active() { systemctl is-active --quiet "$WM_SERVICE"; }

# Build the config and test it. The running engine is not touched.
engine_prepare() {   # -> prints the path of a checked candidate config
    local tmp out
    ensure_dirs
    tmp="$(mktemp "$WM_CONF_DIR/engine.XXXXXX")" || return 1
    chmod 600 "$tmp"
    if ! engine_config >"$tmp" || [[ ! -s "$tmp" ]]; then
        rm -f "$tmp"; log_error "Could not build the engine config."; return 1
    fi
    if ! out="$("$WM_SINGBOX_BIN" check -c "$tmp" 2>&1)"; then
        rm -f "$tmp"; log_error "The engine rejected the new config:"; printf '%s\n' "$out" >&2
        return 1
    fi
    printf '%s' "$tmp"
}

engine_apply() {
    require_root
    wm_lock
    engine_install
    rulesets_refresh
    # what this config is built from; the health check applies again when it changes
    mkdir -p "$WM_STATE_DIR"; servers_hash >"$WM_HASH_FILE"
    local new
    new="$(engine_prepare)" || { log_warn "Nothing changed: the previous config keeps running."; wm_unlock; return 1; }
    [[ -f "$WM_ENGINE_CONF" ]] && cp -p "$WM_ENGINE_CONF" "$WM_ENGINE_CONF.prev"
    mv -f "$new" "$WM_ENGINE_CONF"
    rm -f "$WM_FAILOPEN_FLAG" "$WM_STATE_DIR/all-down"
    units_install
    if _engine_restart; then
        servers_pick || true                  # start on the fastest one
        wm_unlock; log_info "Applied."; return 0
    fi

    # valid on paper but it does not start: go back to what worked
    if [[ -f "$WM_ENGINE_CONF.prev" ]]; then
        mv -f "$WM_ENGINE_CONF.prev" "$WM_ENGINE_CONF"
        _engine_restart && log_warn "The new config did not start; the previous one is running again."
    fi
    if ! engine_listening; then
        systemctl stop "$WM_SERVICE" >/dev/null 2>&1
        log_error "The engine did not start; traffic is flowing directly."
    fi
    wm_unlock; return 1
}

# the unit removes the redirect when it stops and adds it back once it listens
_engine_restart() { systemctl restart "$WM_SERVICE" && engine_wait 20; }

# --- control API ----------------------------------------------------------
api_secret() {
    local f="$WM_STATE_DIR/api.secret"
    [[ -s "$f" ]] || ( mkdir -p "$WM_STATE_DIR"; umask 077; head -c16 /dev/urandom | od -An -tx1 | tr -d ' \n' >"$f" )
    cat "$f"
}
# the secret goes through stdin so it never shows up in the process list
_api() {
    printf 'header = "Authorization: Bearer %s"\n' "$(api_secret)" \
        | curl -s --max-time 5 --noproxy '*' -K - "$@"
}
api_now() {   # the server in use: vpn-<name> or direct; nothing without servers
    _api "http://127.0.0.1:$WM_API_PORT/proxies/exit" | jq -r '.now // empty' 2>/dev/null
}
api_select() {   # <vpn-name|direct>
    local code
    code="$(_api -X PUT -d "{\"name\":\"$1\"}" -o /dev/null -w '%{http_code}' \
            "http://127.0.0.1:$WM_API_PORT/proxies/exit")"
    [[ "$code" == 204 ]] || return 1
    printf '%s\n' "$1" >"$WM_STATE_DIR/active"
}

probe_port() {   # <direct|vpn>
    [[ "$1" == direct ]] && echo "$WM_PROBE_PORT" || echo "$WM_VPN_PROBE_PORT"
}

exit_trace() {   # <direct|vpn> -> Cloudflare's view of that exit
    curl -s --max-time "${WM_PROBE_TIMEOUT:-8}" -x "socks5h://127.0.0.1:$(probe_port "$1")" \
        https://www.cloudflare.com/cdn-cgi/trace
}
trace_field() { sed -n "s/^$1=//p" <<<"$2" | head -n1; }
