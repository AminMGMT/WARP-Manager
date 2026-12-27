#!/usr/bin/env bash
# Transparent mode: TCP 80/443 and UDP 443 of this server (and, when detected, of
# VPN clients and bridged containers) is handed to the engine with TPROXY.
# The engine's own sockets carry WM_ENGINE_MARK and are left alone.

redirect_installed() { nft list table inet "$WM_NFT_TABLE" >/dev/null 2>&1; }

# --- forwarded (client) traffic -------------------------------------------
# A panel that dials out from the host is covered by the output hook. Clients of
# an OpenVPN/WireGuard server, or a proxy in a bridged container, are forwarded
# packets instead and need their interfaces listed here.
forward_mode() {
    local m; m="$(conf_get forward_mode auto)"
    case "$m" in off|auto|vpn|all) printf '%s' "$m" ;; *) printf 'auto' ;; esac
}

_detect_tuntap() {
    ip -o link show 2>/dev/null | awk -F': ' '{print $2}' | cut -d@ -f1 | grep -qE '^(tun|tap|ppp)[0-9]' && return 0
    has_cmd openvpn || [[ -d /etc/openvpn ]]
}
_detect_wg() { [[ -n "$(ip -o link show type wireguard 2>/dev/null)" ]]; }
_detect_bridged_proxy() {
    has_cmd docker || return 1
    local name
    while read -r name; do
        [[ -z "$name" ]] && continue
        [[ "$(timeout 5 docker inspect -f '{{.HostConfig.NetworkMode}}' "$name" 2>/dev/null)" == host ]] && continue
        return 0
    done < <(timeout 5 docker ps --format '{{.Names}} {{.Image}}' 2>/dev/null \
             | grep -iE 'shadowbox|outline|shadowsocks|ss-server|xray|marz|hysteria|sing-?box|x-ui|hiddify|v2ray|trojan|openvpn' \
             | awk '{print $1}')
    return 1
}

forward_ifaces() {   # nft iifname patterns, one per line
    local mode custom; mode="$(forward_mode)"
    [[ "$mode" == off ]] && return 0
    custom="$(conf_get forward_ifaces)"
    if [[ -n "$custom" ]]; then
        tr ' ' '\n' <<<"$custom" | grep -E '^[A-Za-z0-9_.-]+\*?$'
        return 0
    fi
    case "$mode" in
        vpn) printf 'tun*\ntap*\nppp*\nwg*\n' ;;
        all) printf 'tun*\ntap*\nppp*\nwg*\ndocker*\nbr-*\n' ;;
        auto)
            _detect_tuntap        && printf 'tun*\ntap*\nppp*\n'
            _detect_wg            && printf 'wg*\n'
            _detect_bridged_proxy && printf 'docker*\nbr-*\n' ;;
    esac
    return 0
}

# Services whose apps must use TCP on some networks (tcp_only=<network>): only
# there can the name of each connection be read, and the name decides its way.
_tcp_only_ranges() {   # <4|6> -> "range,range"
    local id
    while read -r id; do service_networks "$id" tcp_only; done < <(services_selected) \
        | awk -v six="$([[ "$1" == 6 ]] && echo 1 || echo 0)" 'index($0, ":") ? six == 1 : six == 0' \
        | sort -u | paste -sd, -
}

# --- rules ----------------------------------------------------------------
redirect_rules() {   # <1: redirect IPv6> [1: refuse IPv6 web] -> nft ruleset on stdout
    local v6="$1" refuse6="${2:-0}" m="$WM_DIVERT_MARK" p="$WM_TPROXY_PORT" engine pat
    local tcp4 tcp6 skip=""
    engine="$(printf '0x%x' "$WM_ENGINE_MARK")"
    tcp4="$(_tcp_only_ranges 4)"; tcp6="$(_tcp_only_ranges 6)"
    # QUIC to those networks is neither redirected nor marked, but refused below
    [[ -n "$tcp4" ]] && skip="ip daddr @tcponly4 udp dport 443 return"
    [[ -n "$tcp6" ]] && skip+="${skip:+$'\n'        }ip6 daddr @tcponly6 udp dport 443 return"
    cat <<EOF
table inet $WM_NFT_TABLE {}
delete table inet $WM_NFT_TABLE
table inet $WM_NFT_TABLE {
    set local4 { type ipv4_addr; flags interval; auto-merge;
        elements = { 0.0.0.0/8, 10.0.0.0/8, 100.64.0.0/10, 127.0.0.0/8, 169.254.0.0/16,
                     172.16.0.0/12, 192.168.0.0/16, 224.0.0.0/3 } }
    set local6 { type ipv6_addr; flags interval; auto-merge;
        elements = { ::1/128, fc00::/7, fe80::/10, ff00::/8 } }
$([[ -n "$tcp4" ]] && printf '    set tcponly4 { type ipv4_addr; flags interval; auto-merge; elements = { %s } }' "$tcp4")
$([[ -n "$tcp6" ]] && printf '    set tcponly6 { type ipv6_addr; flags interval; auto-merge; elements = { %s } }' "$tcp6")

    chain from_clients {
        meta mark $engine return
        meta mark $m return
        fib daddr type local return
        ip daddr @local4 return
        ip6 daddr @local6 return
        $skip
        meta nfproto ipv4 tcp dport { 80, 443 } counter tproxy ip to 127.0.0.1:$p meta mark set $m accept
        meta nfproto ipv4 udp dport 443 counter tproxy ip to 127.0.0.1:$p meta mark set $m accept
EOF
    [[ "$v6" == 1 ]] && cat <<EOF
        meta nfproto ipv6 tcp dport { 80, 443 } counter tproxy ip6 to [::1]:$p meta mark set $m accept
        meta nfproto ipv6 udp dport 443 counter tproxy ip6 to [::1]:$p meta mark set $m accept
EOF
    cat <<EOF
    }

    chain prerouting {
        type filter hook prerouting priority mangle; policy accept;
        # our own traffic, looped back through lo by the output chain below
        meta mark $m meta nfproto ipv4 meta l4proto { tcp, udp } tproxy ip to 127.0.0.1:$p accept
EOF
    [[ "$v6" == 1 ]] && echo "        meta mark $m meta nfproto ipv6 meta l4proto { tcp, udp } tproxy ip6 to [::1]:$p accept"
    while read -r pat; do
        [[ -n "$pat" ]] && echo "        iifname \"$pat\" jump from_clients"
    done < <(forward_ifaces | sort -u)
    cat <<EOF
    }

    chain output {
        type route hook output priority mangle; policy accept;
        meta mark $engine return
        fib daddr type local return
        ip daddr @local4 return
        ip6 daddr @local6 return
        $skip
        meta nfproto ipv4 tcp dport { 80, 443 } counter meta mark set $m
        meta nfproto ipv4 udp dport 443 counter meta mark set $m
EOF
    [[ "$v6" == 1 ]] && cat <<EOF
        meta nfproto ipv6 tcp dport { 80, 443 } counter meta mark set $m
        meta nfproto ipv6 udp dport 443 counter meta mark set $m
EOF
    cat <<EOF
    }
EOF
    [[ "$refuse6" == 1 ]] && _refuse6_rules "$engine"
    [[ -n "$tcp4$tcp6" ]] && _tcp_only_rules "$engine" "$tcp4" "$tcp6"
    echo "}"
}

# refused with an ICMP answer, so the app moves to TCP instead of waiting
_tcp_only_rules() {   # <engine mark> <IPv4 ranges> <IPv6 ranges>
    local pat
    printf '    chain noquic {\n        meta mark %s return\n' "$1"
    [[ -n "$2" ]] && echo "        ip daddr @tcponly4 udp dport 443 counter reject with icmp type port-unreachable"
    [[ -n "$3" ]] && echo "        ip6 daddr @tcponly6 udp dport 443 counter reject with icmpv6 type port-unreachable"
    cat <<EOF
    }

    chain output_noquic {
        type filter hook output priority filter; policy accept;
        jump noquic
    }

    chain forward_noquic {
        type filter hook forward priority filter; policy accept;
EOF
    while read -r pat; do
        [[ -n "$pat" ]] && echo "        iifname \"$pat\" jump noquic"
    done < <(forward_ifaces | sort -u)
    echo "    }"
}

# The servers carry IPv4 only. Refused here, before a connection exists, an app
# moves on to IPv4 at once; refused later by the engine it would not.
_refuse6_rules() {   # <engine mark>
    local pat
    cat <<EOF
    chain refuse6 {
        meta nfproto != ipv6 return
        meta mark $1 return
        fib daddr type local return
        ip6 daddr @local6 return
        tcp dport { 80, 443 } counter reject with tcp reset
        udp dport 443 counter reject with icmpv6 type port-unreachable
    }

    chain output6 {
        type filter hook output priority filter; policy accept;
        jump refuse6
    }

    chain forward6 {
        type filter hook forward priority filter; policy accept;
EOF
    while read -r pat; do
        [[ -n "$pat" ]] && echo "        iifname \"$pat\" jump refuse6"
    done < <(forward_ifaces | sort -u)
    echo "    }"
}

# does the running config refuse IPv6 for the selected services?
_ipv4_only_tunnel() {
    jq -e '.route.rules | any(.ip_version == 6 and .action == "reject")' "$WM_ENGINE_CONF" >/dev/null 2>&1
}

_ip_rules_del() {
    local f
    for f in -4 -6; do
        while ip "$f" rule del fwmark "$WM_DIVERT_MARK" lookup "$WM_DIVERT_TABLE" 2>/dev/null; do :; done
        ip "$f" route flush table "$WM_DIVERT_TABLE" 2>/dev/null
    done
    return 0
}

redirect_up() {
    require_root
    has_cmd nft || die "nftables is not installed."
    local v6=0 refuse6=0; host_has_v6 && v6=1
    # never on a server that has no IPv4 to fall back to
    if _ipv4_only_tunnel && [[ -n "$(ip -4 route show default 2>/dev/null)" ]]; then v6=0 refuse6=1; fi
    sysctl -qw net.ipv4.conf.all.route_localnet=1 2>/dev/null || true
    _ip_rules_del
    ip -4 rule add fwmark "$WM_DIVERT_MARK" lookup "$WM_DIVERT_TABLE" \
        && ip -4 route replace local default dev lo table "$WM_DIVERT_TABLE" \
        || { _ip_rules_del; log_error "Could not set up policy routing."; return 1; }
    if [[ "$v6" == 1 ]]; then
        ip -6 rule add fwmark "$WM_DIVERT_MARK" lookup "$WM_DIVERT_TABLE" 2>/dev/null \
            && ip -6 route replace local default dev lo table "$WM_DIVERT_TABLE" 2>/dev/null || v6=0
    fi
    redirect_rules "$v6" "$refuse6" | nft -f - || { _ip_rules_del; log_error "Could not load the nftables rules."; return 1; }
}

redirect_down() {
    require_root
    nft delete table inet "$WM_NFT_TABLE" 2>/dev/null
    _ip_rules_del
}

transparent_wanted() { [[ "$(conf_get transparent 1)" != 0 ]]; }
