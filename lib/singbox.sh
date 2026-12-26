#!/usr/bin/env bash
# WARP Manager - sing-box engine (SNI-based selective routing)
# Requires common.sh (and providers.sh for prov_field/providers_list) sourced first.
#
# sing-box listens on loopback as a `tproxy` inbound (TCP + UDP), sniffs the domain
# from each connection (TLS SNI and QUIC ClientHello), and sends the selected
# services out via WARP (routing_mark 51888 -> table 51888 -> wgcf) while everything
# else goes direct. Apps work because routing is decided by the real domain, not by
# pre-resolved IPs, and because QUIC/UDP 443 is routed too (not just TCP).

WM_SINGBOX_SERVICE="warp-manager-singbox.service"

_is_elf_sb() { [[ -s "$1" ]] && head -c4 "$1" 2>/dev/null | grep -qa ELF; }

# --- install the sing-box binary -----------------------------------------
singbox_install() {
    if [[ -x "$WM_SINGBOX_BIN" ]] && _is_elf_sb "$WM_SINGBOX_BIN"; then return 0; fi
    log_step "Installing sing-box..."
    local arch
    case "$(uname -m)" in
        x86_64|amd64) arch="amd64" ;;
        aarch64|arm64) arch="arm64" ;;
        armv7l|armhf) arch="armv7" ;;
        *) die "Unsupported architecture for sing-box: $(uname -m)" ;;
    esac
    local ver tmp url
    for ver in "$WM_SINGBOX_VER" 1.10.6 1.10.5 1.10.3; do
        url="https://github.com/SagerNet/sing-box/releases/download/v${ver}/sing-box-${ver}-linux-${arch}.tar.gz"
        tmp="$(mktemp -d)"
        log_step "  trying sing-box ${ver}..."
        if curl -fsSL --connect-timeout 20 -o "$tmp/sb.tgz" "$url" \
           && tar -xzf "$tmp/sb.tgz" -C "$tmp" \
           && [[ -f "$tmp/sing-box-${ver}-linux-${arch}/sing-box" ]]; then
            install -m 755 "$tmp/sing-box-${ver}-linux-${arch}/sing-box" "$WM_SINGBOX_BIN"
            rm -rf "$tmp"
            if _is_elf_sb "$WM_SINGBOX_BIN"; then log_info "sing-box ${ver} installed."; return 0; fi
        fi
        rm -rf "$tmp"
        log_warn "  sing-box ${ver} download failed."
    done
    die "Could not install sing-box (network/GitHub blocked?)."
}

# --- geosite rule-sets, cached locally -----------------------------------
# sing-box can fetch remote rule-sets itself, but that makes GitHub a RUNTIME
# dependency: on a server where raw.githubusercontent.com is slow or filtered the
# engine stalls or crash-loops at startup — and because every outbound 80/443 is
# already being diverted into it, that takes the whole server's traffic down with
# it. So we download them ourselves, keep them on disk, and hand sing-box local
# files only. A failed download degrades to "this category is not matched" instead
# of breaking the engine.
WM_RULESET_DIR="${WM_STATE_DIR}/rulesets"
WM_RULESET_MAX_AGE=$(( 7 * 86400 ))
_singbox_geosite_url() {
    printf '%s/geosite-%s.srs' "$WM_IRAN_RULES_SRS_BASE" "$1"
}
_singbox_geosite_fallback_url() {
    printf '%s/geosite-%s.srs' "$WM_SAGERNET_GEOSITE_BASE" "$1"
}
_singbox_geoip_url() {
    printf '%s/%s.srs' "$WM_IRAN_RULES_SRS_BASE" "$1"
}

# Download a geosite rule-set if missing or stale. Tries Iran-v2ray-rules first,
# then SagerNet/sing-geosite for categories not published by Iran-v2ray-rules.
# Never removes a usable file.
singbox_fetch_ruleset() {
    # NOTE: declare first, then assign. A single `local a=$1 b=${a}` expands every
    # value before any assignment happens, so under `set -u` (which the CLI enables)
    # the second one aborts the function with "unbound variable" — silently turning
    # every rule-set download into a failure.
    local name dest age tmp url
    name="$1"
    dest="${WM_RULESET_DIR}/geosite-${name}.srs"
    mkdir -p "$WM_RULESET_DIR"
    if [[ -s "$dest" ]]; then
        age=$(( $(date +%s) - $(stat -c %Y "$dest" 2>/dev/null || echo 0) ))
        (( age < WM_RULESET_MAX_AGE )) && return 0
    fi
    tmp="$(mktemp)"
    for url in "$(_singbox_geosite_url "$name")" "$(_singbox_geosite_fallback_url "$name")"; do
        if curl -fsSL --connect-timeout 15 --max-time 90 -o "$tmp" "$url" 2>/dev/null \
           && [[ -s "$tmp" ]] && install -m 644 "$tmp" "$dest"; then
            rm -f "$tmp"; return 0
        fi
    done
    rm -f "$tmp"
    # keep whatever we already had; only report failure when there is nothing
    [[ -s "$dest" ]]
}

# Download a geoip rule-set from Iran-v2ray-rules if missing or stale.
singbox_fetch_geoip_ruleset() {
    local name dest age tmp
    name="$1"
    dest="${WM_RULESET_DIR}/geoip-${name}.srs"
    mkdir -p "$WM_RULESET_DIR"
    if [[ -s "$dest" ]]; then
        age=$(( $(date +%s) - $(stat -c %Y "$dest" 2>/dev/null || echo 0) ))
        (( age < WM_RULESET_MAX_AGE )) && return 0
    fi
    tmp="$(mktemp)"
    if curl -fsSL --connect-timeout 15 --max-time 90 -o "$tmp" "$(_singbox_geoip_url "$name")" 2>/dev/null \
       && [[ -s "$tmp" ]] && install -m 644 "$tmp" "$dest"; then
        rm -f "$tmp"; return 0
    fi
    rm -f "$tmp"
    [[ -s "$dest" ]]
}

# Echo the geosite names we actually have a local rule-set for. The check is the
# file on disk, never the fetch's exit status: sing-box refuses to start if the
# config points at a rule-set that is not there, which would take the engine — and
# with it every diverted connection — down. A missing category just goes unmatched.
singbox_available_rulesets() {
    local n f
    for n in "$@"; do
        [[ -z "$n" ]] && continue
        singbox_fetch_ruleset "$n" || true
        f="${WM_RULESET_DIR}/geosite-${n}.srs"
        if [[ -s "$f" ]]; then printf '%s\n' "$n"
        else log_warn "geosite '${n}' is unavailable; its category will not be matched."; fi
    done
}

singbox_available_geoip_rulesets() {
    local n f
    for n in "$@"; do
        [[ -z "$n" ]] && continue
        singbox_fetch_geoip_ruleset "$n" || true
        f="${WM_RULESET_DIR}/geoip-${n}.srs"
        if [[ -s "$f" ]]; then printf '%s\n' "$n"
        else log_warn "geoip '${n}' is unavailable; its IP set will not be matched."; fi
    done
}

# --- generate the sing-box config from the enabled providers -------------
singbox_write_config() {
    ensure_dirs
    local geosf geoipf dgeosf dgeoipf domsf priof id cat gip
    geosf="$(mktemp)"; geoipf="$(mktemp)"; dgeosf="$(mktemp)"; dgeoipf="$(mktemp)"; domsf="$(mktemp)"; priof="$(mktemp)"
    while read -r id; do
        [[ -z "$id" ]] && continue
        [[ -f "$WM_PROVIDERS_DIR/${id}.conf" ]] || continue
        cat="$(prov_field "$id" category)"
        [[ -n "$cat" ]] && printf '%s\n' "$cat" >>"$geosf"
        gip="$(prov_field "$id" geoip)"
        [[ -n "$gip" ]] && printf '%s\n' "${gip//,/ }" | tr ' ' '\n' >>"$geoipf"
        # split the space-separated domain list into one-per-line (shell-agnostic).
        # priority=1 providers are matched ahead of the always-direct carve-outs
        # below (that is the only way to route e.g. music.youtube.com while the
        # rest of *.youtube.com stays direct).
        if [[ "$(prov_field "$id" priority)" == "1" ]]; then
            prov_field "$id" domains | tr ' ' '\n' >>"$priof"
        else
            prov_field "$id" domains | tr ' ' '\n' >>"$domsf"
        fi
    done < <(grep -vE '^[[:space:]]*(#|$)' "$WM_ENABLED_FILE" 2>/dev/null)

    # Extra manual rule-sets from manager.conf (space or comma separated)
    local _cfg
    _cfg="$(conf_get warp_geosite "")";   [[ -n "$_cfg" ]] && printf '%s\n' "${_cfg//,/ }" | tr ' ' '\n' >>"$geosf"
    _cfg="$(conf_get warp_geoip "")";     [[ -n "$_cfg" ]] && printf '%s\n' "${_cfg//,/ }" | tr ' ' '\n' >>"$geoipf"
    _cfg="$(conf_get direct_geosite "")"; [[ -n "$_cfg" ]] && printf '%s\n' "${_cfg//,/ }" | tr ' ' '\n' >>"$dgeosf"
    _cfg="$(conf_get direct_geoip "")";   [[ -n "$_cfg" ]] && printf '%s\n' "${_cfg//,/ }" | tr ' ' '\n' >>"$dgeoipf"

    # Optional per-domain / per-geosite custom DNS resolution (sing-box dns block).
    # Off by default; only activates when dns_server AND at least one domain/geosite are set.
    local dns_server dns_detour dnsgeosf dnsdomsf
    dns_server="$(conf_get dns_server "")"
    dns_detour="$(conf_get dns_detour direct)"
    [[ "$dns_detour" == "warp" ]] || dns_detour="direct"
    dnsgeosf="$(mktemp)"; dnsdomsf="$(mktemp)"
    _cfg="$(conf_get dns_geosite "")"; [[ -n "$_cfg" ]] && printf '%s\n' "${_cfg//,/ }" | tr ' ' '\n' >>"$dnsgeosf"
    _cfg="$(conf_get dns_domains "")"; [[ -n "$_cfg" ]] && printf '%s\n' "${_cfg//,/ }" | tr ' ' '\n' >>"$dnsdomsf"

    # keep only the categories we have a local rule-set for (see above)
    local avail
    avail="$(singbox_available_rulesets $(grep -vE '^[[:space:]]*$' "$geosf" | sort -u))"
    printf '%s\n' "$avail" >"$geosf"
    avail="$(singbox_available_geoip_rulesets $(grep -vE '^[[:space:]]*$' "$geoipf" | sort -u))"
    printf '%s\n' "$avail" >"$geoipf"
    avail="$(singbox_available_rulesets $(grep -vE '^[[:space:]]*$' "$dgeosf" | sort -u))"
    printf '%s\n' "$avail" >"$dgeosf"
    avail="$(singbox_available_geoip_rulesets $(grep -vE '^[[:space:]]*$' "$dgeoipf" | sort -u))"
    printf '%s\n' "$avail" >"$dgeoipf"
    if [[ -n "$dns_server" ]]; then
        avail="$(singbox_available_rulesets $(grep -vE '^[[:space:]]*$' "$dnsgeosf" | sort -u))"
        printf '%s\n' "$avail" >"$dnsgeosf"
    else
        : >"$dnsgeosf"
    fi

    local geos_json geoip_json dgeos_json dgeoip_json dnsgeos_json dnsdoms_json doms_json prio_json
    geos_json="$(grep -vE '^[[:space:]]*$' "$geosf" | sort -u | jq -R . | jq -s .)"
    geoip_json="$(grep -vE '^[[:space:]]*$' "$geoipf" | sort -u | jq -R . | jq -s .)"
    dgeos_json="$(grep -vE '^[[:space:]]*$' "$dgeosf" | sort -u | jq -R . | jq -s .)"
    dgeoip_json="$(grep -vE '^[[:space:]]*$' "$dgeoipf" | sort -u | jq -R . | jq -s .)"
    dnsgeos_json="$(grep -vE '^[[:space:]]*$' "$dnsgeosf" | sort -u | jq -R . | jq -s .)"
    dnsdoms_json="$(grep -vE '^[[:space:]]*$' "$dnsdomsf" | sort -u | jq -R . | jq -s .)"
    doms_json="$(grep -vE '^[[:space:]]*$' "$domsf" | sort -u | jq -R . | jq -s .)"
    prio_json="$(grep -vE '^[[:space:]]*$' "$priof" | sort -u | jq -R . | jq -s .)"
    [[ -z "$geos_json" ]] && geos_json='[]'
    [[ -z "$geoip_json" ]] && geoip_json='[]'
    [[ -z "$dgeos_json" ]] && dgeos_json='[]'
    [[ -z "$dgeoip_json" ]] && dgeoip_json='[]'
    [[ -z "$dnsgeos_json" ]] && dnsgeos_json='[]'
    [[ -z "$dnsdoms_json" ]] && dnsdoms_json='[]'
    [[ -z "$doms_json" ]] && doms_json='[]'
    [[ -z "$prio_json" ]] && prio_json='[]'
    local dns_active=false
    if [[ -n "$dns_server" ]] && { [[ "$dnsgeos_json" != "[]" ]] || [[ "$dnsdoms_json" != "[]" ]]; }; then
        dns_active=true
    else
        dnsgeos_json='[]'
        dnsdoms_json='[]'
    fi
    local ng nd
    ng=$(( $(grep -vcE '^[[:space:]]*$' "$geosf") + $(grep -vcE '^[[:space:]]*$' "$geoipf") + $(grep -vcE '^[[:space:]]*$' "$dgeosf") + $(grep -vcE '^[[:space:]]*$' "$dgeoipf") ))
    [[ "$dns_active" == true ]] && ng=$(( ng + $(grep -vcE '^[[:space:]]*$' "$dnsgeosf") ))
    nd=$(grep -vcE '^[[:space:]]*$' "$domsf")
    nd=$(( nd + $(grep -vcE '^[[:space:]]*$' "$priof") ))
    rm -f "$geosf" "$geoipf" "$dgeosf" "$dgeoipf" "$dnsgeosf" "$dnsdomsf" "$domsf" "$priof"

    # Multi-IP source-address (sendThrough) preservation
    local sips_json='[]'
    if command -v wm_source_ip_entries >/dev/null 2>&1; then
        sips_json="$(wm_source_ip_entries | jq -R -s '
            split("\n")
            | map(select(length > 0) | split(" "))
            | map({ ip: .[0], port: (.[1] | tonumber), tag: .[2] })
        ')"
        [[ -z "$sips_json" ]] && sips_json='[]'
    fi

    # A tproxy inbound handles both TCP and UDP (QUIC), so sing-box can sniff the
    # SNI out of QUIC ClientHello too and route apps (not just browsers) via WARP.
    # The IPv6 inbound exists only when IPv6 is actually diverted to us (see
    # warp_v6_works); otherwise sing-box would accept v6 it cannot deliver.
    local has_v6=false; warp_v6_works && has_v6=true

    # Ad blocker. The locally built list is the primary source and the only one that
    # has to be present; the ready-made remote rule-set is a bonus.
    #
    # These used to be one condition, which meant a server that cannot reach
    # raw.githubusercontent.com — the normal case for the VPSes this runs on — got
    # NO ad blocking at all, silently, while holding a perfectly good 105k-domain
    # local list. The remote set is now added only if its file is really on disk
    # (sing-box refuses to start when a rule-set path is missing).
    local ads=false ads_path="" ads_format="" allow_json='[]' ads_geosite=""
    local ads_prio=false prio_path="" prio_format=""
    if adblock_is_enabled && adblock_has_list; then
        ads=true
        ads_path="$(adblock_ruleset_path)"
        ads_format="$(adblock_ruleset_format)"
        if adblock_has_prio; then
            ads_prio=true
            prio_path="$(adblock_prio_path)"
            prio_format="$(adblock_prio_format)"
        fi
        allow_json="$(adblock_allow_domains | jq -R . | jq -s .)"
        [[ -z "$allow_json" ]] && allow_json='[]'
        [[ -n "$(singbox_available_rulesets "$WM_ADBLOCK_GEOSITE")" ]] && ads_geosite="$WM_ADBLOCK_GEOSITE"
        [[ -z "$ads_geosite" ]] && log_warn "ads rule-set '${WM_ADBLOCK_GEOSITE}' unavailable; using the local list only."
    fi

    # In light mode QUIC never reaches the engine (nft drops it), so the inbound is
    # TCP-only and the per-service QUIC block rules are pointless.
    local qmode; qmode="$(routing_quic_mode)"
    local net_json='null'; [[ "$qmode" == light ]] && net_json='"tcp"'

    # Routing services into a dead tunnel black-holes them (mark -> table 51888 ->
    # a device with no peer), which is what surfaces as TLS "unexpected eof" on every
    # selected site. Judge by a real handshake, not just "the interface exists", and
    # degrade to direct when there is none: the services lose their clean IP but keep
    # working, and the watchdog switches back as soon as WARP recovers.
    local warp_mode="warp"; warp_is_healthy || warp_mode="degraded"
    [[ "$warp_mode" == "degraded" ]] && log_warn "WARP has no live handshake; selected services go direct until it recovers."

    jq -n \
        --argjson geos "$geos_json" \
        --argjson geoips "$geoip_json" \
        --argjson dgeos "$dgeos_json" \
        --argjson dgeoips "$dgeoip_json" \
        --argjson dnsactive "$dns_active" \
        --arg dnsserver "$dns_server" \
        --arg dnsdetour "$dns_detour" \
        --argjson dnsgeos "$dnsgeos_json" \
        --argjson dnsdoms "$dnsdoms_json" \
        --argjson sips "$sips_json" \
        --argjson domains "$doms_json" \
        --argjson prio "$prio_json" \
        --argjson has_v6 "$has_v6" \
        --argjson ads "$ads" \
        --argjson adsprio "$ads_prio" \
        --argjson allow "$allow_json" \
        --arg adspath "$ads_path" \
        --arg adsformat "$ads_format" \
        --arg priopath "$prio_path" \
        --arg prioformat "$prio_format" \
        --arg adsgeosite "$ads_geosite" \
        --arg rsdir "$WM_RULESET_DIR" \
        --arg warpmode "$warp_mode" \
        --argjson net "$net_json" \
        --arg port "$WM_SINGBOX_PORT" \
        --arg warpmark "$WM_MARK_WARP" \
        --arg dirmark "$WM_MARK_DIRECT" '
    def direct_rules($rule):
      if ($sips | length) > 0 then
        ($sips | map($rule + { inbound: [("tproxy4-" + .tag)], outbound: ("direct-" + .tag) }))
        + [ $rule + { outbound: "direct" } ]
      else
        [ $rule + { outbound: "direct" } ]
      end;
    ( {
      log: { level: "warn", timestamp: true },
      inbounds: (
        [ ( { type:"tproxy", tag:"tproxy4", listen:"127.0.0.1", listen_port:($port|tonumber),
              sniff:true, sniff_override_destination:$dnsactive }
            + ( if $net then {network:$net} else {} end ) ) ]
        + ( $sips | map(
            { type:"tproxy", tag:("tproxy4-" + .tag), listen:"127.0.0.1", listen_port:.port,
              sniff:true, sniff_override_destination:$dnsactive }
            + ( if $net then {network:$net} else {} end ) ) )
        + ( if $has_v6 then
              [ ( { type:"tproxy", tag:"tproxy6", listen:"::1", listen_port:($port|tonumber),
                    sniff:true, sniff_override_destination:$dnsactive }
                  + ( if $net then {network:$net} else {} end ) ) ]
            else [] end )
      ),
      outbounds: (
        [
          # In degraded mode the "warp" outbound is a plain direct one: the tunnel is
          # down, so marking would only send the traffic into a black hole.
          ( if $warpmode == "warp"
            then { type:"direct", tag:"warp", routing_mark:($warpmark|tonumber) }
            else { type:"direct", tag:"warp", routing_mark:($dirmark|tonumber) } end ),
          { type:"direct", tag:"direct", routing_mark:($dirmark|tonumber) },
          { type:"block",  tag:"block" }
        ]
        + ( $sips | map(
            { type:"direct", tag:("direct-" + .tag), routing_mark:($dirmark|tonumber),
              inet4_bind_address:.ip } ) )
      ),
      route: {
        rules: (
          # Carve-outs that always stay direct, placed first so they win over the
          # broad google.com / googleapis.com WARP rules below:
          #  - YouTube: keeps heavy video off the tunnel (youtubei.googleapis.com is
          #    YouTube''s API).
          #  - clients3/clients4.google.com: Android/client connectivity checks
          #    (generate_204) — client apps measure their "config ping" against
          #    these; they must never depend on WARP''s health.
          # Connectivity-check endpoints are pinned to direct on purpose: client apps
          # (V2rayNG & co) measure their "config ping" against them, so they must
          # never depend on WARP being healthy.
          # Two deliberate omissions:
          #  - ".apple.com" would pull music.apple.com out of the Apple Music routing.
          #  - "www.google.com" stays on WARP: the Gemini app talks to it, and routing
          #    is per-domain, so it cannot be direct for /generate_204 and WARP for the
          #    app. Point clients at gstatic.com/generate_204 for a WARP-independent ping.
          # 1) Connectivity checks. Nothing may ever block or tunnel these: client
          # apps (V2rayNG & co) measure their "config ping" against them, so the
          # moment one stops answering, every user sees a dead tunnel.
          # www.cloudflare.com is here because the manager measures the server''s own
          # non-WARP internet against it and the auto IP health check refuses to
          # rotate when that probe fails — it must not ride on WARP even when the
          # Cloudflare service is selected.
          # Deliberately absent: ".apple.com" (would pull music.apple.com out of the
          # Apple Music routing) and "www.google.com" (the Gemini app talks to it, and
          # routing is per-domain — point clients at gstatic.com/generate_204 for a
          # WARP-independent ping).
          direct_rules({ domain_suffix: [".gstatic.com",".msftconnecttest.com",".msftncsi.com"] })
          +
          direct_rules({ domain: ["clients3.google.com","clients4.google.com",
                                  "gstatic.com","www.gstatic.com","connectivitycheck.gstatic.com",
                                  "www.apple.com","captive.apple.com",
                                  "msftconnecttest.com","www.msftconnecttest.com","msftncsi.com","www.msftncsi.com",
                                  "detectportal.firefox.com","www.cloudflare.com"] })
          +
          # 2) The small hand-verified ad list, before the media carve-outs below.
          # This is the only position from which a ".youtube.com" ad host can be
          # blocked at all: ".youtube.com" and ".googlevideo.com" are pinned to
          # direct further down to keep heavy video off the tunnel, and that pin
          # would shadow every ad rule underneath it.
          # Deliberately NOT the bulk list. Anything here also runs before the
          # routing rules, so a false positive would beat a service the user
          # selected — or a custom domain added since the last list build, which the
          # build-time guard could not have known about. Only WM_ADBLOCK_PRIORITY_LISTS
          # feeds this set; the bulk lists are matched at step 8 where routing wins.
          ( if $adsprio then [ { rule_set:["adguard-ads-prio"], outbound:"block" } ] else [] end )
          +
          # 4) Priority services (priority=1 in their provider file) — matched ahead
          # of the carve-outs so a single domain can be lifted out of a broad direct
          # rule. music.youtube.com riding over the ".youtube.com" carve-out is why
          # this exists. QUIC is blocked as for any selected service, so apps fall
          # back to TCP.
          ( if ($prio|length) > 0 then
              ( if $net then [] else [ { network:"udp", domain: $prio, outbound:"block" } ] end )
              + [ { domain: $prio, outbound:"warp" } ]
            else [] end )
          +
          # 5) Media carve-outs: keep YouTube video off the tunnel. Routing only —
          # ad domains under these names were already handled at step 3.
          direct_rules({ domain_suffix: [".youtube.com",".googlevideo.com",".ytimg.com",".ggpht.com"] })
          +
          direct_rules({ domain: ["youtube.com","youtu.be","googlevideo.com","ytimg.com",
                                  "youtubei.googleapis.com"] })
          +
          # 5b) Explicit direct geosite/geoip rules from manager.conf (e.g. direct_geosite=ir, direct_geoip=ir)
          ( if ($dgeos|length)   > 0 then direct_rules({ rule_set: ($dgeos|map("geosite-"+.)) }) else [] end )
          +
          ( if ($dgeoips|length) > 0 then direct_rules({ rule_set: ($dgeoips|map("geoip-"+.)) }) else [] end )
          +
          # Block QUIC (UDP) of the SELECTED services, so the app falls back to TCP —
          # which we route through WARP reliably. QUIC-over-WARP is flaky (UDP through
          # the tunnel), and a native app that sticks to QUIC would otherwise hang.
          # Skipped entirely in light mode: there, nft already drops QUIC before it
          # can reach the engine, so no UDP ever arrives here.
          ( if $net then [] else
            ( if ($geos|length)    > 0 then [ { network:"udp", rule_set: ($geos|map("geosite-"+.)), outbound:"block" } ] else [] end )
            +
            ( if ($geoips|length)  > 0 then [ { network:"udp", rule_set: ($geoips|map("geoip-"+.)), outbound:"block" } ] else [] end )
            +
            ( if ($domains|length) > 0 then [ { network:"udp", domain: $domains, outbound:"block" },
                                              { network:"udp", domain_suffix: ($domains|map("."+.)), outbound:"block" } ] else [] end )
            end )
          +
          ( if ($geos|length)    > 0 then [ { rule_set: ($geos|map("geosite-"+.)), outbound:"warp" } ] else [] end )
          +
          ( if ($geoips|length)  > 0 then [ { rule_set: ($geoips|map("geoip-"+.)), outbound:"warp" } ] else [] end )
          +
          ( if ($domains|length) > 0 then [ { domain: $domains, outbound:"warp" },
                                            { domain_suffix: ($domains|map("."+.)), outbound:"warp" } ] else [] end )
          +
          # 7) Ad-blocker allow list — "never blocked", NOT "force direct".
          #
          # This used to sit at the very top, which quietly broke the product: the
          # allow set contains the connectivity-safe domains (google.com, apple.com,
          # cloudflare.com, ...) and it emits domain_suffix rules, so ".google.com"
          # matched everything under Google and sent it DIRECT. Turning the ad
          # blocker on therefore disabled WARP routing for Google, Apple Music and
          # Cloudflare — aistudio.google.com and analytics.google.com went out on the
          # server IP and failed, and switching the blocker off "fixed" it.
          # It only ever needs to outrank the BLOCK rules below, so it belongs here,
          # after everything that decides routing. The early list at step 2 needs no
          # runtime allow: the same domains are subtracted from it at build time.
          ( if $ads and ($allow|length) > 0
            then direct_rules({ domain: $allow }) + direct_rules({ domain_suffix: ($allow|map("."+.) ) })
            else [] end )
          +
          # 8) The bulk ad lists, after every routing rule: a service the user chose
          # to route always wins over a generic ad list. Then the remote rule-set,
          # dead last — it is not ours to edit, so nothing filters it at build time.
          ( if $ads then [ { rule_set:["adguard-ads"], outbound:"block" } ] else [] end )
          +
          ( if $ads and $adsgeosite != ""
            then [ { rule_set: ["geosite-"+$adsgeosite], outbound:"block" } ]
            else [] end )
          +
          # 9) Multi-IP fallback: keep remaining direct traffic bound to its original source IP.
          ( if ($sips|length) > 0
            then ($sips | map({ inbound: [("tproxy4-" + .tag)], outbound: ("direct-" + .tag) }))
            else [] end )
        ),
        # All rule-sets are local files: sing-box never reaches out to GitHub while
        # it is on the traffic path (see singbox_fetch_ruleset).
        rule_set: ( ( ($geos + $dgeos + $dnsgeos) | unique | map({
          tag:("geosite-"+.), type:"local", format:"binary",
          path:($rsdir + "/geosite-" + . + ".srs")
        }) )
        + ( ($geoips + $dgeoips) | unique | map({
          tag:("geoip-"+.), type:"local", format:"binary",
          path:($rsdir + "/geoip-" + . + ".srs")
        }) )
        + ( if $ads
            then [ # locally built from the enabled uBlock filter lists
                   { tag:"adguard-ads", type:"local", format:$adsformat, path:$adspath } ]
                 + ( if $adsprio
                     then [ { tag:"adguard-ads-prio", type:"local", format:$prioformat, path:$priopath } ]
                     else [] end )
                 # second source: the ready-made ads rule-set, only when its file was
                 # really cached — naming a path that does not exist stops the engine
                 + ( if $adsgeosite != ""
                     then [ { tag:("geosite-"+$adsgeosite), type:"local", format:"binary",
                              path:($rsdir + "/geosite-" + $adsgeosite + ".srs") } ]
                     else [] end )
            else [] end ) ),
        final: "direct"
      }
    } + ( if $dnsactive then {
      dns: {
        servers: [
          { tag:"custom-dns", address:$dnsserver, address_resolver:"local-dns", detour:$dnsdetour },
          { tag:"local-dns", address:"local", detour:"direct" }
        ],
        rules: (
          ( if ($dnsdoms|length) > 0
            then [ { domain:$dnsdoms, server:"custom-dns" },
                   { domain_suffix:($dnsdoms|map("."+.)), server:"custom-dns" } ]
            else [] end )
          +
          ( if ($dnsgeos|length) > 0
            then [ { rule_set:($dnsgeos|map("geosite-"+.)), server:"custom-dns" } ]
            else [] end )
        ),
        final: "local-dns"
      }
    } else {} end ) )' > "$WM_SINGBOX_CONF"
    chmod 644 "$WM_SINGBOX_CONF"
    # remember which mode this config was written for, so the watchdog can rebuild
    # it when WARP comes back (or goes away) instead of leaving it stale
    printf '%s\n' "$warp_mode" >"${WM_STATE_DIR}/singbox.mode" 2>/dev/null || true
    if [[ "$ads" == true ]]; then
        log_info "sing-box config written (${ng} rule-sets, ${nd} domains, ad blocker on: $(adblock_count) domains)."
    else
        log_info "sing-box config written (${ng} rule-sets, ${nd} domains)."
    fi
}

# --- systemd service -----------------------------------------------------
singbox_service_setup() {
    require_root
    cat >/etc/systemd/system/${WM_SINGBOX_SERVICE} <<EOF
[Unit]
Description=WARP Manager - sing-box selective routing engine
After=network-online.target wg-quick@${WM_IFACE}.service
Wants=network-online.target

[Service]
Type=simple
ExecStart=${WM_SINGBOX_BIN} run -c ${WM_SINGBOX_CONF}
Restart=on-failure
RestartSec=3
# needs CAP_NET_ADMIN (runs as root) to set the routing mark on outbound sockets

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
    systemctl enable "${WM_SINGBOX_SERVICE}" >/dev/null 2>&1 || true
}

singbox_reload() {
    require_root
    # Tell the watchdog everything below is intentional, so the gap while sing-box
    # is down is not mistaken for a fault.
    wm_maintenance_begin
    # Take the divert rules down BEFORE anything else. Two reasons:
    #  * writing the config downloads rule-sets, and with the rules up those very
    #    downloads get diverted into the engine we are about to replace — which is
    #    why every geosite fetch failed while plain curl worked from the shell.
    #  * while sing-box restarts its tproxy socket is gone, so anything still being
    #    diverted would be blackholed and look like the whole tunnel dropping.
    # With the rules off, traffic (ours included) simply flows direct meanwhile.
    local had_rules=0
    if routing_installed; then had_rules=1; routing_teardown >/dev/null 2>&1; fi

    singbox_write_config
    if "$WM_SINGBOX_BIN" check -c "$WM_SINGBOX_CONF" >/dev/null 2>&1; then
        systemctl restart "${WM_SINGBOX_SERVICE}"
        if ! singbox_wait_ready 15; then
            log_error "sing-box did not start listening on ${WM_SINGBOX_PORT}; leaving traffic direct."
            wm_maintenance_end
            return 1
        fi
        # Only now is it safe to send traffic back through the engine.
        [[ "$had_rules" -eq 1 ]] && routing_apply >/dev/null 2>&1
        wm_maintenance_end
    else
        log_error "sing-box config check failed:"
        "$WM_SINGBOX_BIN" check -c "$WM_SINGBOX_CONF" 2>&1 | sed 's/^/   /' >&2
        # The divert rules are already down; leave them down so traffic keeps
        # flowing directly rather than into an engine we could not configure.
        wm_maintenance_end
        log_warn "Traffic is flowing directly (engine left out of the path)."
        return 1
    fi
    if singbox_is_up; then log_info "sing-box reloaded."; else
        log_error "sing-box failed to start:"; journalctl -u "${WM_SINGBOX_SERVICE}" --no-pager -n 15 >&2
        return 1
    fi
}

singbox_is_up() { systemctl is-active --quiet "${WM_SINGBOX_SERVICE}"; }

# systemd calling the unit "active" is not enough: traffic is only safe once the
# tproxy socket is really accepting. Everything diverted before that is blackholed.
singbox_is_listening() {
    ss -lnt 2>/dev/null | grep -q ":${WM_SINGBOX_PORT}[[:space:]]" \
        || ss -lnu 2>/dev/null | grep -q ":${WM_SINGBOX_PORT}[[:space:]]"
}

# Wait up to N seconds for the engine to actually accept connections.
singbox_wait_ready() {
    local n="${1:-15}"
    while (( n-- > 0 )); do
        singbox_is_listening && return 0
        sleep 1
    done
    return 1
}
