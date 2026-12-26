#!/usr/bin/env bash
# End-to-end test with a real engine and a real WARP tunnel. It INSTALLS, breaks
# and uninstalls WARP Manager, so it only runs where you say it is disposable:
#   WM_E2E_DISPOSABLE=1 bash test/e2e.sh [path/to/wgcf-account.toml]
# Meant for a throwaway container or VPS. With an account file no new WARP account
# is registered (both slots are filled with copies of it).
set -uo pipefail
[[ "${WM_E2E_DISPOSABLE:-}" == 1 ]] || { echo "Refusing: set WM_E2E_DISPOSABLE=1 on a throwaway machine." >&2; exit 2; }
[[ "$(id -u)" -eq 0 ]] || { echo "Run as root." >&2; exit 2; }
SRC="$(cd "$(dirname "$0")/.." && pwd)"
ACCOUNT="${1:-}"

PASS=0 FAIL=0
is() {
    if [[ "$2" == "$3" ]]; then PASS=$((PASS+1)); printf '  ok   %s\n' "$1"
    else FAIL=$((FAIL+1)); printf '  FAIL %s\n       expected: %s\n       actual:   %s\n' "$1" "$2" "$3"; fi
}
group() { printf '\n%s\n' "$1"; }
warp_of() { curl -s --max-time 20 "$@" | sed -n 's/^warp=//p'; }
rules()   { nft list table inet warpmgr >/dev/null 2>&1 && echo on || echo off; }
now()     { wm status 2>/dev/null | awk '$1 == "Exit" { print $2 }'; }
# the engine's own view of one exit
exit_warp() { warp_of -x "socks5h://127.0.0.1:$1" https://www.cloudflare.com/cdn-cgi/trace; }

if [[ -n "$ACCOUNT" ]]; then
    dir="$(dirname "$ACCOUNT")"
    for n in 1 2; do
        mkdir -p "/var/lib/warp-manager/accounts/$n"
        cp "$dir/wgcf-account.toml" "$dir/wgcf-profile.conf" "/var/lib/warp-manager/accounts/$n/"
    done
fi
mkdir -p /etc/warp-manager
printf 'cloudflare-dash\ngithub\n' >/etc/warp-manager/enabled.list
printf 'cloudflare.com\n' >/etc/warp-manager/custom.domains

group "install"
bash "$SRC/install.sh" >/tmp/install.log 2>&1
is "installer succeeds" "0" "$?"
is "redirect is on" "on" "$(rules)"

group "routing (real traffic of this machine)"
is "a selected domain exits through WARP" "on" "$(warp_of https://cloudflare.com/cdn-cgi/trace)"
is "anything else stays direct" "off" "$(warp_of https://www.cloudflare.com/cdn-cgi/trace)"
is "other sites still work" "200" "$(curl -s -o /dev/null --max-time 20 -w '%{http_code}' https://example.com/)"
is "the SOCKS port routes too" "on" "$(warp_of -x socks5h://127.0.0.1:47930 https://cloudflare.com/cdn-cgi/trace)"

group "service test"
wm test >/tmp/test.log 2>&1
is "the test runs" "0" "$?"
cat /tmp/test.log

group "gemini"
wm gemini >/tmp/gemini.log 2>&1
is "every exit gets a verdict" "3" "$(grep -cE '^ +(direct|account [0-9]) +(open|closed|unknown|unreachable)' /tmp/gemini.log)"
cat /tmp/gemini.log
is "no temporary engine is left behind" "1" "$(pgrep -fc 'sing-box.* run -c')"

group "failover"
p1=/var/lib/warp-manager/accounts/1/wgcf-profile.conf
p2=/var/lib/warp-manager/accounts/2/wgcf-profile.conf
cp "$p1" /tmp/p1; cp "$p2" /tmp/p2
badkey() { head -c32 /dev/urandom | base64; }
sed -i "s|^PrivateKey.*|PrivateKey = $(badkey)|" "$p1"
wm apply >/dev/null 2>&1
wm health >/dev/null 2>&1
is "a dead account is left for a working one" "warp-2" "$(now)"
is "traffic still exits through WARP" "on" "$(warp_of https://cloudflare.com/cdn-cgi/trace)"
sed -i "s|^PrivateKey.*|PrivateKey = $(badkey)|" "$p2"
wm apply >/dev/null 2>&1
wm health >/dev/null 2>&1; wm health >/dev/null 2>&1
is "with none working, services go direct" "direct" "$(now)"
is "and keep working" "off" "$(warp_of https://cloudflare.com/cdn-cgi/trace)"
cp /tmp/p1 "$p1"; cp /tmp/p2 "$p2"
wm apply >/dev/null 2>&1; wm health >/dev/null 2>&1
is "a recovered account is used again" "on" "$(warp_of https://cloudflare.com/cdn-cgi/trace)"

group "fail-open"
pid="$(pgrep -f 'sing-box.* run -c' | head -n1)"
kill -STOP "$pid"
wm health >/dev/null 2>&1
is "a hung engine is replaced" "yes" "$([[ "$(pgrep -f 'sing-box.* run -c' | head -n1)" != "$pid" ]] && echo yes || echo no)"
is "the internet still works" "200" "$(curl -s -o /dev/null --max-time 20 -w '%{http_code}' https://example.com/)"
wm health >/dev/null 2>&1
is "and the redirect comes back" "on" "$(rules)"
systemctl stop warp-manager.service
is "stopping the engine removes the redirect" "off" "$(rules)"
is "traffic is direct then" "off" "$(warp_of https://cloudflare.com/cdn-cgi/trace)"
systemctl start warp-manager.service

if [[ -n "${WM_E2E_CLIENT_WAIT:-}" ]]; then
    group "waiting for the client test"
    wm apply >/dev/null 2>&1
    touch /tmp/client-ready
    for _ in $(seq 1 120); do [[ -f /tmp/client-done ]] && break; sleep 1; done
    is "client packets reached the redirect" "yes" \
        "$(nft list chain inet warpmgr from_clients | grep -q 'tcp dport.*packets [1-9]' && echo yes || echo no)"
fi

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
[[ "$FAIL" -eq 0 ]]
