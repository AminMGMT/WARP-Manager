#!/usr/bin/env bash
# The Gemini test. Google answers 200 even where Gemini is not available, so the
# page itself is read: it names the country Google places the connection in, and
# Gemini is closed exactly in the countries listed below.

WM_GEMINI_URL="https://gemini.google.com"
WM_GEMINI_BLOCKED="CHN HKG MAC RUS BLR IRN PRK SYR CUB"
# an availability flag some versions of the page carry; used when no country is named
WM_GEMINI_MARK="${WM_GEMINI_MARK:-45631641,null,true|\"45631641\":true}"

gemini_judge() {   # <page file> <http code> -> open CC | closed CC | unknown | unreachable
    [[ -z "$2" || "$2" == 000 ]] && { echo unreachable; return; }
    local cc; cc="$(grep -oE ',2,1,200,"[A-Z]{3}"' "$1" | head -n1 | cut -d'"' -f2)"
    if [[ -n "$cc" ]]; then
        [[ " $WM_GEMINI_BLOCKED " == *" $cc "* ]] && echo "closed $cc" || echo "open $cc"
    elif grep -qE "$WM_GEMINI_MARK" "$1"; then echo "open "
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

gemini_report() {
    require_root
    engine_active || { log_error "The engine is not running (wm apply)."; return 1; }
    local now
    now="$(api_now)"
    printf '  %-28s %s\n' "direct" "$(gemini_check "$(probe_port direct)")"
    if [[ -z "$now" ]]; then echo "  No server is loaded (wm servers)."
    elif [[ "$now" != direct ]]; then
        printf '  %-28s %s\n' "server ${now#vpn-} (in use)" "$(gemini_check "$(probe_port vpn)")"
    fi
}
