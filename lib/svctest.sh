#!/usr/bin/env bash
# Ask each service how it answers this server directly and through WARP.
# This is an HTTP probe of the front page: it sees refusals (403/451), timeouts and
# "not available in your region" redirects. It cannot see a block that only shows
# up after sign-in, so "test --apply" is your decision, and any service can be
# pinned with "wm route <id> warp".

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

recommend() {   # <direct-verdict> <warp-verdict> -> direct | warp | unclear
    if   [[ "$1" == ok ]]; then echo direct
    elif [[ "$2" == ok ]]; then echo warp
    else echo unclear; fi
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

# <url> <warp-tag> -> "<dv> <dc> <wv> <wc>"
_probe_both() { printf '%s %s' "$(probe_url direct "$1")" "$(probe_url "$2" "$1")"; }

test_exit_tag() {   # the WARP exit to test with
    local now n
    now="$(api_now)"
    [[ "$now" == warp-* ]] && { echo "$now"; return 0; }
    for n in $(account_ids); do warp_ok "warp-$n" && { echo "warp-$n"; return 0; }; done
    return 1
}

_test_header() { printf '%s%-24s %-14s %-14s %s%s\n' "$C_BOLD" SERVICE DIRECT WARP RESULT "$C_RESET"; }
_test_row() {   # <name> <dv> <dc> <wv> <wc> <result>
    printf '%-24.24s %-14s %-14s %s\n' "$1" "$2($3)" "$4($5)" "$6"
}

test_one() {   # <id or domain>
    local tag url name dv dc wv wc
    engine_active || { log_error "The engine is not running (wm apply)."; return 1; }
    tag="$(test_exit_tag)" || { log_error "No WARP account works right now."; return 1; }
    if provider_file "$1" >/dev/null; then url="$(service_url "$1")"; name="$(prov_name "$1")"
    else name="$(domain_clean "$1")" || { log_error "Unknown service or domain: $1"; return 1; }; url="https://$name/"; fi
    read -r dv dc wv wc <<<"$(_probe_both "$url" "$tag")"
    _test_header
    _test_row "$name" "$dv" "$dc" "$wv" "$wc" "$(recommend "$dv" "$wv")"
}

# test every selected service; with "apply", update the automatic routes
test_all() {
    local apply="${1:-}" tag tmp id n=0 dv dc wv wc rec mode note changed=0
    engine_active || { log_error "The engine is not running (wm apply)."; return 1; }
    tag="$(test_exit_tag)" || { log_error "No WARP account works right now."; return 1; }
    local ids; ids="$(services_selected)"
    [[ -n "$ids" ]] || { log_warn "No service is selected."; return 1; }
    log_step "Testing $(grep -c . <<<"$ids") service(s), direct and through $tag..."
    tmp="$(mktemp -d)" || return 1
    for id in $ids; do
        _probe_both "$(service_url "$id")" "$tag" >"$tmp/$id" &
        (( ++n % 6 )) || wait
    done
    wait
    _test_header
    for id in $ids; do
        read -r dv dc wv wc <"$tmp/$id"
        rec="$(recommend "$dv" "$wv")"; mode="$(route_mode "$id")"; note="$rec"
        case "$mode" in warp|direct) note="$rec (pinned: $mode)" ;; esac
        _test_row "$(prov_name "$id")" "$dv" "$dc" "$wv" "$wc" "$note"
        [[ "$apply" == apply ]] || continue
        if [[ "$rec" == direct && "$mode" == auto ]]; then route_set "$id" auto-direct; changed=1
        elif [[ "$rec" != direct && "$mode" == auto-direct ]]; then route_set "$id" auto; changed=1
        fi
    done
    rm -rf "$tmp"
    if [[ "$apply" == apply ]]; then
        if (( changed )); then engine_apply; else log_info "Routes already match the results."; fi
    else
        printf '\n%sdirect = works without WARP. "wm test --apply" moves those off WARP.%s\n' "$C_GRAY" "$C_RESET"
    fi
}
