#!/usr/bin/env bash
# Ask a service how it answers this server directly and through the VPN. This is
# an HTTP probe of the front page: it sees refusals (403/451), timeouts and
# "not available in your region" redirects, not a block that appears after sign-in.
# It only reports; what goes through the VPN is what you select.

WM_UA="Mozilla/5.0 (X11; Linux x86_64; rv:140.0) Gecko/20100101 Firefox/140.0"

verdict() {   # <http-code> <final-url> -> ok | refused | error | no-answer
    local code="$1" url="$2" path
    path="${url#*://}"
    [[ "$path" == */* ]] && path="${path#*/}" || path=""     # never the host name
    case "$code" in
        ""|000)  echo no-answer ;;
        403|451) echo refused ;;
        5??)     echo error ;;
        *)
            if [[ "${path,,}" =~ unavailable|unsupported[-_](country|region)|not[-_]available|geo[-_]?block|region[-_]?block ]]; then
                echo refused
            else echo ok; fi ;;
    esac
}

probe_url() {   # <exit> <url> -> "<verdict> <code>"
    local out code final
    out="$(curl -s -L --max-redirs 5 -o /dev/null --max-time "${WM_TEST_TIMEOUT:-12}" -A "$WM_UA" \
           -x "socks5h://127.0.0.1:$(probe_port "$1")" -w '%{http_code} %{url_effective}' "$2")"
    code="${out%% *}"; final="${out#* }"
    printf '%s %s' "$(verdict "$code" "$final")" "${code:-000}"
}

service_url() {   # <id>
    local u; u="$(prov_field "$1" url)"
    if [[ -z "$u" ]]; then u="$(prov_field "$1" domains)"; u="https://${u%% *}/"; fi
    printf '%s' "$u"
}

_test_row() { printf '%-24.24s %-18s %-18s\n' "$1" "$2" "$3"; }

_test_both() {   # <name> <url> -> one table row
    local d v
    d="$(probe_url direct "$2")"; v="$(probe_url vpn "$2")"
    _test_row "$1" "${d/ /(})" "${v/ /(})"
}

test_services() {   # [id or domain]   (default: every selected service)
    local ids id name tmp n=0 i
    engine_active || { log_error "The engine is not running (wm apply)."; return 1; }
    [[ "$(api_now)" == vpn-* ]] || { log_error "No server answers right now (wm servers)."; return 1; }
    if [[ -n "${1:-}" ]]; then
        if provider_file "$1" >/dev/null; then ids="$1"
        else name="$(domain_clean "$1")" || { log_error "Unknown service or domain: $1"; return 1; }; ids=""; fi
    else
        ids="$(services_selected)"
        [[ -n "$ids" ]] || { log_warn "No service is selected."; return 1; }
    fi
    printf '%s%-24s %-18s %-18s%s\n' "$C_BOLD" SERVICE DIRECT VPN "$C_RESET"
    [[ -z "$ids" ]] && { _test_both "$name" "https://$name/"; return; }
    tmp="$(mktemp -d)" || return 1
    for id in $ids; do
        _test_both "$(prov_name "$id")" "$(service_url "$id")" >"$tmp/$n" &
        (( ++n % 6 )) || wait
    done
    wait
    for (( i = 0; i < n; i++ )); do cat "$tmp/$i"; done
    rm -rf "$tmp"
}
