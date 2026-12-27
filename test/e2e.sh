#!/usr/bin/env bash
# End-to-end test with a real engine and real WireGuard servers. It INSTALLS,
# breaks and uninstalls WARP Manager, so it only runs where you say it is
# disposable:
#   WM_E2E_DISPOSABLE=1 bash test/e2e.sh <folder with 2 or more .conf files> [key file]
# Meant for a throwaway container or VPS. The key file holds your private key,
# for server files that carry only a placeholder. Servers are "broken" with a
# local nftables rule that drops the packets to them.
set -uo pipefail
[[ "${WM_E2E_DISPOSABLE:-}" == 1 ]] || { echo "Refusing: set WM_E2E_DISPOSABLE=1 on a throwaway machine." >&2; exit 2; }
[[ "$(id -u)" -eq 0 ]] || { echo "Run as root." >&2; exit 2; }
SRC="$(cd "$(dirname "$0")/.." && pwd)"
FILES=("${1:?folder with .conf files}"/*.conf)
KEYFILE="${2:-}"
(( ${#FILES[@]} >= 2 )) || { echo "Need at least two .conf files." >&2; exit 2; }
DIR=/root/surfshark

PASS=0 FAIL=0
is() {
    if [[ "$2" == "$3" ]]; then PASS=$((PASS+1)); printf '  ok   %s\n' "$1"
    else FAIL=$((FAIL+1)); printf '  FAIL %s\n       expected: %s\n       actual:   %s\n' "$1" "$2" "$3"; fi
}
group() { printf '\n%s\n' "$1"; }
rules() { nft list table inet warpmgr >/dev/null 2>&1 && echo on || echo off; }
api()   { curl -s --max-time 5 -H "Authorization: Bearer $(cat /var/lib/warp-manager/api.secret)" "http://127.0.0.1:47950/$1"; }
now()   { local n; n="$(api proxies/exit | jq -r '.now // empty' 2>/dev/null)"; echo "${n:-none}"; }
loaded() { jq '.endpoints | length' /etc/warp-manager/engine.json; }
health() { wm health >>/tmp/health.log 2>&1; }
kind()  { [[ "$1" == vpn-* ]] && echo vpn || echo "$1"; }

# the exit the engine used for a download that is still running
via() {   # <url> [curl options...]
    local url="$1" host out="" i; shift
    host="${url#https://}"; host="${host%%/*}"
    curl -s -o /dev/null --max-time 30 --limit-rate 20k "$@" "$url" &
    local pid=$!
    for i in $(seq 1 40); do
        out="$(api connections | jq -r --arg h "$host" \
            '[.connections[]? | select(.metadata.host == $h)] | sort_by(.start) | last | .chains[0] // empty')"
        [[ -n "$out" ]] && break
        sleep 0.25
    done
    kill "$pid" 2>/dev/null; wait "$pid" 2>/dev/null
    sleep 1
    echo "${out:-none}"
}
SELECTED='https://speed.cloudflare.com/__down?bytes=400000'
OTHER='https://cdn.jsdelivr.net/npm/jquery@3.7.1/dist/jquery.js'

port_of() { tr -d '\r' <"$1" | sed -n 's/^[[:space:]]*Endpoint[[:space:]]*=.*:\([0-9]*\)[[:space:]]*$/\1/p' | head -n1; }
host_of() { tr -d '\r' <"$1" | sed -n 's/^[[:space:]]*Endpoint[[:space:]]*=[[:space:]]*\(.*\):[0-9]*[[:space:]]*$/\1/p' | head -n1; }
block() {   # <host> <port>
    local a
    nft add table inet e2eblock
    nft add chain inet e2eblock out '{ type filter hook output priority 10; }'
    for a in $(getent ahostsv4 "$1" | awk '{ print $1 }' | sort -u); do
        nft add rule inet e2eblock out ip daddr "$a" udp dport "$2" drop
    done
}
block_server() {   # <vpn-name>
    local host port
    read -r host port <<<"$(jq -r --arg t "$1" '.endpoints[] | select(.tag==$t) | "\(.peers[0].address) \(.peers[0].port)"' /etc/warp-manager/engine.json)"
    block "$host" "$port"
}
unblock() { nft delete table inet e2eblock 2>/dev/null; return 0; }
# a server that comes back needs a new handshake, so give it a few rounds
until_server() { local i; for i in $(seq 1 12); do health; [[ "$(now)" == vpn-* ]] && return; sleep 5; done; }

mkdir -p "$DIR" /etc/warp-manager
last="${FILES[${#FILES[@]}-1]}"
for f in "${FILES[@]}"; do [[ "$f" == "$last" ]] || cp "$f" "$DIR/"; done
printf 'cloudflare-dash\ngithub\n' >/etc/warp-manager/enabled.list
printf 'speed.cloudflare.com\n' >/etc/warp-manager/custom.domains

group "install"
bash "$SRC/install.sh" </dev/null >/tmp/install.log 2>&1
is "installer succeeds" "0" "$?"
is "redirect is on" "on" "$(rules)"
if [[ -n "$KEYFILE" ]]; then
    is "without a key no server is loaded" "0 none" "$(loaded) $(now)"
    wm key <"$KEYFILE" >/tmp/key.log 2>&1
    is "the key is accepted" "0" "$?"
fi
is "every file in the folder is loaded" "$(( ${#FILES[@]} - 1 ))" "$(loaded)"

group "servers"
wm servers >/tmp/servers.log 2>&1
cat /tmp/servers.log
marked() { awk '$1 == "*" && / ms$/ { print $2 }' /tmp/servers.log; }
# the one in use is at most the switching tolerance (50 ms) behind the fastest
near_fastest() {
    awk '/ ms$/ { t = $(NF-1); if (best == "") best = t; if ($1 == "*") used = t }
         END { print (used != "" && used <= best + 50) ? "yes" : "no" }' /tmp/servers.log
}
is "one server is in use" "vpn" "$(kind "$(now)")"
is "it is the one marked" "vpn-$(marked)" "$(now)"
is "and it is (close to) the fastest" "yes" "$(near_fastest)"

group "routing (real traffic of this machine)"
is "a selected domain goes through the server in use" "$(now)" "$(via "$SELECTED")"
is "anything else goes direct" "direct" "$(via "$OTHER")"
is "the SOCKS port follows the same rules" "$(now)" "$(via "$SELECTED" -x socks5h://127.0.0.1:47930)"
is "other sites still work" "200" "$(curl -s -o /dev/null --max-time 20 -w '%{http_code}' https://example.com/)"
# an app that has both addresses of a selected name must end up on a working one
v4="$(getent ahostsv4 speed.cloudflare.com | awk 'NR==1 { print $1 }')"
is "a name with an IPv6 address still opens" "200" "$(curl -s -o /dev/null --max-time 20 -w '%{http_code}' \
    --resolve "speed.cloudflare.com:443:[2606:4700::6810:84e5],$v4" 'https://speed.cloudflare.com/__down?bytes=1000')"

group "a new file in the folder"
cp "$last" "$DIR/"
health
is "is picked up by itself" "${#FILES[@]}" "$(loaded)"
wm servers >/tmp/servers.log 2>&1
cat /tmp/servers.log
is "the fastest of the new list is in use" "yes" "$(near_fastest)"

group "a server dies"
before="$(now)"
block_server "$before"
health
is "another one takes over" "vpn changed" "$(kind "$(now)") $([[ "$(now)" != "$before" ]] && echo changed || echo same)"
is "selected traffic goes through it" "$(now)" "$(via "$SELECTED")"

group "all servers die"
unblock
for f in "$DIR"/*.conf; do block "$(host_of "$f")" "$(port_of "$f")"; done
health; health
is "selected services go direct" "direct" "$(now)"
is "and keep working" "direct" "$(via "$SELECTED")"
unblock
until_server
is "a server that is back is used again" "vpn" "$(kind "$(now)")"

group "service test and Gemini"
wm test cloudflare-dash >/tmp/test.log 2>&1
is "the service test runs" "0" "$?"
cat /tmp/test.log
wm gemini >/tmp/gemini.log 2>&1
cat /tmp/gemini.log
is "Gemini is tried both ways" "2" "$(grep -cE '^ +(direct|server .* \(in use\)) +(open|closed|unknown|unreachable)' /tmp/gemini.log)"

group "fail-open"
pid="$(pgrep -f 'sing-box.* run -c' | head -n1)"
kill -STOP "$pid"
health
is "a hung engine is replaced" "yes" "$([[ "$(pgrep -f 'sing-box.* run -c' | head -n1)" != "$pid" ]] && echo yes || echo no)"
is "the internet still works" "200" "$(curl -s -o /dev/null --max-time 20 -w '%{http_code}' https://example.com/)"
health
is "and the redirect comes back" "on" "$(rules)"
systemctl stop warp-manager.service
is "stopping the engine removes the redirect" "off" "$(rules)"
is "traffic is direct then" "200" "$(curl -s -o /dev/null --max-time 20 -w '%{http_code}' https://example.com/)"
systemctl start warp-manager.service

group "a connection with no readable domain"
chain_of() {   # <destination address> -> the exit the engine used for it
    printf 'header = "Authorization: Bearer %s"\n' "$(cat /var/lib/warp-manager/api.secret)" \
        | curl -s -K - http://127.0.0.1:47950/connections \
        | jq -r --arg ip "$1" '[.connections[] | select(.metadata.destinationIP == $ip) | .chains[-1] + " " + .chains[0]] | first // "none"'
}
send_unreadable() {   # <address>: a UDP 443 datagram no sniffer understands
    python3 -c 'import socket, sys, time
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
s.sendto(b"\xc0\xfa\xce\xb0\x02" + b"\x00" * 1200, (sys.argv[1], 443)); time.sleep(3)' "$1" &
    sleep 1.5
}
wm service on instagram >/dev/null 2>&1; wm apply >/tmp/apply.log 2>&1
is "the Meta address rule is loaded" "1" "$(jq '[.route.rules[] | select(has("ip_cidr") and .outbound == "exit")] | length' /etc/warp-manager/engine.json)"
send_unreadable 157.240.22.63
is "to a Meta address: through the server" "yes" "$(chain_of 157.240.22.63 | grep -q 'vpn-' && echo yes || chain_of 157.240.22.63)"
send_unreadable 93.184.215.14
is "to any other address: direct" "direct direct" "$(chain_of 93.184.215.14)"
wait
wm service off instagram >/dev/null 2>&1; wm apply >/dev/null 2>&1

group "Instagram music only"
way_of() {   # <name> -> the exit used by a TLS connection to it
    (sleep 4) | timeout 8 openssl s_client -quiet -connect "$1:443" -servername "$1" >/dev/null 2>&1 &
    sleep 2
    printf 'header = "Authorization: Bearer %s"\n' "$(cat /var/lib/warp-manager/api.secret)" \
        | curl -s -K - http://127.0.0.1:47950/connections \
        | jq -r --arg h "$1" '[.connections[] | select(.metadata.host == $h) | .chains[0]] | first // "none"'
    wait
}
quic_to() {   # <address> -> refused | silent
    python3 -c 'import socket, sys
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM); s.settimeout(3); s.connect((sys.argv[1], 443))
try:
    s.send(b"x" * 1200); s.recv(100)
except (ConnectionRefusedError, PermissionError):   # a client gets the first, this server the second
    print("refused")
except OSError:
    print("silent")' "$1"
}
wm service on instagram-music >/dev/null 2>&1; wm apply >/tmp/apply.log 2>&1
is "the app API goes through the server" "vpn" "$(way_of i.instagram.com | cut -c1-3)"
is "photos and reels stay direct" "direct" "$(way_of scontent.cdninstagram.com)"
is "QUIC to Meta is refused at once" "refused" "$(quic_to 157.240.22.63)"
wm service off instagram-music >/dev/null 2>&1; wm apply >/dev/null 2>&1
is "and allowed again when it is off" "silent" "$(quic_to 157.240.22.63)"

group "update"
pack() { tar -czf "$1" -C /tmp/release WARP-Manager-main; }
mkdir -p /tmp/release/WARP-Manager-main
cp -R "$SRC/bin" "$SRC/lib" "$SRC/data" "$SRC/install.sh" /tmp/release/WARP-Manager-main/
pack /tmp/same.tgz
is "nothing new: nothing is installed" "0 1" \
   "$(WM_UPDATE_URL=file:///tmp/same.tgz wm update >/tmp/update.log 2>&1; echo "$? $(grep -c 'already have the latest' /tmp/update.log)")"
echo '# newer release' >>/tmp/release/WARP-Manager-main/lib/env.sh
pack /tmp/newer.tgz
WM_UPDATE_URL=file:///tmp/newer.tgz wm update </dev/null >/tmp/update.log 2>&1
is "a newer version installs itself" "0 1" "$? $(grep -c '# newer release' /opt/warp-manager/lib/env.sh)"
is "and keeps the servers and the selection" "${#FILES[@]} cloudflare-dash,github" "$(loaded) $(paste -sd, /etc/warp-manager/enabled.list)"

group "install again, then uninstall"
bash "$SRC/install.sh" </dev/null >/tmp/install2.log 2>&1
is "installing over itself succeeds" "0 ${#FILES[@]}" "$? $(loaded)"
is "the selection is kept" "cloudflare-dash,github" "$(paste -sd, /etc/warp-manager/enabled.list)"
printf '5\n\n0\n' | wm >/tmp/menu.log 2>&1
is "the menu opens the server list" "yes" "$(grep -q '\* = in use' /tmp/menu.log && echo yes || echo no)"
wm uninstall >/tmp/uninstall.log 2>&1
is "uninstall removes the program" "off gone" "$(rules) $([[ -e /usr/local/bin/wm ]] && echo there || echo gone)"
is "your server files stay" "${#FILES[@]}" "$(find "$DIR" -name '*.conf' | wc -l | tr -d ' ')"

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
[[ "$FAIL" -eq 0 ]]
