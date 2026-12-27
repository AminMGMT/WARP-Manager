#!/usr/bin/env bash
# Offline tests: no root, no network, nothing outside a temporary sandbox.
#   bash test/unit.sh
set -uo pipefail

HERE="$(cd "$(dirname "$0")/.." && pwd)"
SB="$(mktemp -d)"; trap 'rm -rf "$SB"' EXIT
export WM_ROOT="$SB/root" WM_CONF_DIR="$SB/etc" WM_STATE_DIR="$SB/var" WM_BIN_DIR="$SB/bin" \
       WM_SYSTEMD_DIR="$SB/systemd" WM_LOG="$SB/wm.log"
mkdir -p "$WM_ROOT" "$SB/stub"
cp -R "$HERE/lib" "$HERE/data" "$HERE/bin" "$WM_ROOT/"
for lib in env catalog servers engine redirect health svctest gemini dns preset system menu; do
    source "$WM_ROOT/lib/$lib.sh"
done

PASS=0 FAIL=0
is() {   # <name> <expected> <actual>
    if [[ "$2" == "$3" ]]; then PASS=$((PASS+1)); printf '  ok   %s\n' "$1"
    else FAIL=$((FAIL+1)); printf '  FAIL %s\n       expected: %s\n       actual:   %s\n' "$1" "$2" "$3"; fi
}
yes_() { if "${@:2}" >/dev/null 2>&1; then is "$1" yes yes; else is "$1" yes no; fi; }
no_()  { if "${@:2}" >/dev/null 2>&1; then is "$1" no yes;  else is "$1" no no;  fi; }
group() { printf '\n%s\n' "$1"; }

# --- stand-ins for the host ------------------------------------------------
require_root() { :; }
host_has_v6() { return 1; }
ip()        { case "$*" in "-4 route show default") echo "default via 10.0.0.1 dev eth0" ;; esac; }
systemctl() { echo "$*" >>"$SB/systemctl.log"; }
curl()      { return 7; }                       # nothing is ever fetched
ss()        { echo "LISTEN 0 4096 127.0.0.1:$WM_TPROXY_PORT 0.0.0.0:*"; }

cat >"$SB/stub/sing-box" <<'EOF'
#!/usr/bin/env bash
[[ "$1" == check && -f "$FAKE_CHECK_FAIL" ]] && { echo "bad config"; exit 1; }
exit 0
EOF
chmod +x "$SB/stub/sing-box"
export FAKE_CHECK_FAIL="$SB/check.fail"
WM_SINGBOX_BIN="$SB/stub/sing-box"
ruleset_fetch() { mkdir -p "$WM_RULESET_DIR"; : >"$WM_RULESET_DIR/geosite-$1.srs"; echo x >"$WM_RULESET_DIR/geosite-$1.srs"; }
ensure_dirs
# every scenario gets its own empty server folder, inside the sandbox
FOLDERS=0
new_folder() { FOLDERS=$((FOLDERS + 1)); S="$SB/servers-$FOLDERS"; mkdir -p "$S"; conf_set servers_dir "$S"; }
new_folder

# --- basics -----------------------------------------------------------------
group "validators and settings"
no_  "arithmetic injection is not a number" wm_is_uint 'x[$(id)]'
no_  "leading zero is refused" wm_is_uint 08
yes_ "a domain"              wm_is_domain a-b.example.com
no_  "a domain with a space" wm_is_domain "a b.com"
no_  "a path as an id"       wm_is_id ../etc
is "a URL becomes its host" "example.com" "$(domain_clean 'https://Example.com:8443/x?y')"
conf_set license_key abc; conf_set forward_mode vpn; conf_set license_key def
is "a setting is replaced, not repeated" "def 1" "$(conf_get license_key) $(grep -c license_key "$WM_CONF_FILE")"
conf_set license_key ""
is "an empty value removes it" "none" "$(conf_get license_key none)"
printf 'one' >"$SB/l"; list_add "$SB/l" two
is "a list without a final newline stays intact" "one,two" "$(list_read "$SB/l" | paste -sd, -)"

group "catalogue"
yes_ "shipped categories load" grep -qx AI <(catalog_categories)
yes_ "members load"            grep -qx openai <(catalog_members AI)
yes_ "all of Meta is one choice" grep -qx meta <(catalog_members "All Meta Services")
missing=""
for id in instagram facebook whatsapp threads; do
    for d in $(prov_field "$id" domains); do
        # covered when the name, or a parent of it, is listed
        ok=""; for m in $(prov_field meta domains); do [[ "$d" == "$m" || "$d" == *".$m" ]] && ok=1; done
        [[ -n "$ok" ]] || missing+="$d "
    done
done
is "and it covers each Meta service" "" "$missing"
printf 'id=mine\nname=My service\ndomains=mine.example.org bad;domain\n' >"$WM_CONF_DIR/providers/mine.conf"
yes_ "your own provider is listed" grep -qx mine <(catalog_members "My services")
no_  "an unknown id cannot be enabled" service_enable nosuchthing
service_enable openai; service_enable claude; service_enable mine; service_enable gemini
domain_add "https://custom.example.net/page" >/dev/null 2>&1
no_ "junk is not added as a domain" domain_add 'x;rm -rf /'

# --- apply ------------------------------------------------------------------
group "apply"
yes_ "a valid config is applied" engine_apply
is "config is private" "600" "$(stat -f %Lp "$WM_ENGINE_CONF" 2>/dev/null || stat -c %a "$WM_ENGINE_CONF")"
cp "$WM_ENGINE_CONF" "$SB/good.json"; : >"$FAKE_CHECK_FAIL"; domain_add new.example.com
no_ "an invalid config is not applied" engine_apply
yes_ "and the running one is kept" cmp "$SB/good.json" "$WM_ENGINE_CONF"
is "no temporary files remain" "0" "$(find "$WM_CONF_DIR" -name 'engine.??????' | wc -l | tr -d ' ')"
rm -f "$FAKE_CHECK_FAIL"
yes_ "a unit file is written" grep -q "ExecStopPost=.* hook down" "$WM_SYSTEMD_DIR/warp-manager.service"
: >"$SB/systemctl.log"
( engine_wait() { [[ ! -f "$SB/started" ]] && { : >"$SB/started"; return 1; }; return 0; }
  cp "$WM_ENGINE_CONF" "$SB/good.json"; engine_apply >/dev/null 2>&1; echo $? >"$SB/rc" )
is "a config that will not start is rolled back" "1 same 2" "$(cat "$SB/rc") $(cmp -s "$SB/good.json" "$WM_ENGINE_CONF" && echo same || echo differs) $(grep -c '^restart' "$SB/systemctl.log")"

# --- redirect ---------------------------------------------------------------
group "redirect rules"
conf_set forward_mode off
r="$(redirect_rules 0)"
is "no IPv6 rules without IPv6" "0" "$(grep -c 'nfproto ipv6' <<<"$r")"
is "no client interfaces when off" "0" "$(grep -c iifname <<<"$r")"
yes_ "the engine's own packets are skipped" grep -q 'meta mark 0xcab1 return' <<<"$r"
yes_ "IPv6 rules when the host has it" grep -q 'nfproto ipv6' <<<"$(redirect_rules 1)"
is "normally nothing is refused at the firewall" "0" "$(redirect_rules 1 | grep -c reject)"
r="$(redirect_rules 0 1)"
is "with IPv4-only servers IPv6 web is refused, not redirected" "1 1 0" \
   "$(grep -c 'reject with tcp reset' <<<"$r") $(grep -c 'reject with icmpv6' <<<"$r") $(grep -c 'ip6 to' <<<"$r")"
yes_ "for this server's own traffic" grep -q 'hook output priority filter' <<<"$r"
conf_set forward_mode vpn
is "vpn mode adds its interfaces" "4" "$(redirect_rules 0 | grep -c iifname)"
conf_set forward_mode off; conf_set forward_ifaces 'eth7 bad";drop'
is "off beats an interface list" "0" "$(redirect_rules 0 | grep -c iifname)"
conf_set forward_mode auto
is "only well-formed interface names are used" "eth7" "$(forward_ifaces | paste -sd, -)"
conf_set forward_ifaces ""

# --- servers -------------------------------------------------------------------
group "server files"
key() { head -c32 /dev/zero | tr '\0' "$1" | base64; }
K1="$(key a)" K2="$(key b)" K3="$(key c)" K4="$(key d)"
wg() {   # <file> <private key> <endpoint> [address] [public key]
    printf '[Interface]\r\nPrivateKey = %s\r\nAddress = %s\r\nDNS = 10.0.0.1\r\nPostUp = touch %s\r\n[Peer]\r\nPublicKey = %s\r\nAllowedIPs = 0.0.0.0/0\r\nEndpoint = %s\r\n' \
        "$2" "${4:-10.14.0.2/16}" "$SB/pwned" "${5:-$K2}" "$3" >"$S/$1.conf"
}
sj() { servers_json 2>/dev/null | jq -c "$1"; }
new_folder
is "an empty folder is no servers" "[]" "$(sj .)"
wg us-nyc "$K1" us-nyc.prod.surfshark.com:51820
wg "us-lax (1)" "$K1" us-lax.prod.surfshark.com:51820 10.14.0.2/16 "$K3"
wg copy "$K1" us-nyc.prod.surfshark.com:51820
is "every file becomes a server, a copy only once" '["vpn-us-lax","vpn-us-nyc"]' "$(sj 'map(.tag) | sort')"
is "with what the file says" '["us-nyc.prod.surfshark.com",51820,["10.14.0.2/16"]]' \
   "$(sj '.[] | select(.tag=="vpn-us-nyc") | [.peers[0].address, .peers[0].port, .address]')"
is "nothing else is taken from a file" "0" "$(servers_json 2>/dev/null | grep -cE 'PostUp|pwned|10\.0\.0\.1')"

new_folder
wg a "$K1" 192.0.2.10:51820 '10.2.0.2, fd00::2' "$K3"; wg b "$K1" 192.0.2.11:51820
wg us-x "$K1" x.one.example.com:51820; wg us-x2 "$K1" x.two.example.com:51820
is "an IP takes the file name, equal names are numbered" '["vpn-a","vpn-b","vpn-x","vpn-x-2"]' "$(sj 'map(.tag) | sort')"
is "a bare address gets its prefix" '["10.2.0.2/32","fd00::2/128"]' "$(sj '.[] | select(.tag=="vpn-a") | .address')"

new_folder
wg short abc v.example.com:51820; wg port "$K1" v.example.com:99999; wg noport "$K1" v.example.com
wg addr "$K1" v.example.com:51820 '$(id)'; wg pub "$K1" v.example.com:51820 10.0.0.2/32 nope
echo hello >"$S/junk.conf"
is "damaged files are left out" "[]" "$(sj .)"
is "and the reason is logged" "1" "$(servers_json 2>&1 >/dev/null | grep -c 'Skipped port.conf: no valid Endpoint')"

new_folder
wg us-nyc '<insert_your_private_key_here>' us-nyc.prod.surfshark.com:51820
is "a placeholder key is not used" "[]" "$(sj .)"
yes_ "and is noticed" servers_need_key
engine_apply() { echo applied >>"$SB/kapplied"; }
no_ "a wrong key is refused" key_set <<<"not-a-key"
yes_ "your key is saved" key_set <<<" $K4 "
is "privately" "600" "$(stat -f %Lp "$WM_KEY_FILE" 2>/dev/null || stat -c %a "$WM_KEY_FILE")"
is "and fills such files" "$K4" "$(servers_json 2>/dev/null | jq -r '.[0].private_key')"
no_ "then nothing needs a key" servers_need_key
h="$(servers_hash)"; is "an untouched folder keeps its fingerprint" "$h" "$(servers_hash)"
wg us-lax "$K1" us-lax.prod.surfshark.com:51820 10.14.0.2/16 "$K3"
no_ "a new file changes it" test "$h" = "$(servers_hash)"
unset -f engine_apply
eval "$(sed -n '/^engine_apply() {/,/^}/p' "$WM_ROOT/lib/engine.sh")"

# --- config --------------------------------------------------------------------
group "config"
: >"$WM_ENABLED_FILE"; : >"$WM_CUSTOM_FILE"; rm -f "$WM_STATE_DIR/active"
service_enable openai; service_enable google-ai; domain_add custom.example.net >/dev/null 2>&1
q() { jq -c "$1" "$SB/c.json"; }
engine_config >"$SB/c.json"
is "both servers are endpoints" '["vpn-us-lax","vpn-us-nyc"]' "$(q '.endpoints | map(.tag) | sort')"
is "the selector has them and direct" '["direct","vpn-us-lax","vpn-us-nyc"]' "$(q '.outbounds[] | select(.tag=="exit") | .outbounds | sort')"
is "it never starts on direct" "true" "$(q '.outbounds[] | select(.tag=="exit") | .default | startswith("vpn-")')"
echo vpn-us-nyc >"$WM_STATE_DIR/active"; engine_config >"$SB/c.json"
is "it starts on the last one used" '"vpn-us-nyc"' "$(q '.outbounds[] | select(.tag=="exit") | .default')"
out_exit() { q '[.route.rules[] | select(.outbound=="exit") | .domain_suffix // [] | .[]]'; }
is "selected services and your domains use it" "true" "$(out_exit | jq 'index(".openai.com") != null and index(".google.com") != null and index(".custom.example.net") != null')"
is "an unselected one does not" "true" "$(out_exit | jq 'index(".claude.ai") == null')"
is "everything else is direct" '"direct"' "$(q .route.final)"
is "QUIC is not dropped, it takes the same way" "0" "$(q '[.route.rules[] | select(.network=="udp" and .action=="reject")] | length')"
is "YouTube is carved out before Google" "true" "$(q '(.route.rules | map((.domain_suffix//[])|index(".youtube.com")!=null) | index(true)) < (.route.rules | map((.domain_suffix//[])|index(".google.com")!=null) | index(true))')"
is "IPv4-only servers refuse IPv6 for those services" "true" "$(q '[.route.rules[] | select(.ip_version==6 and .action=="reject") | .domain_suffix // [] | .[]] | index(".google.com") != null')"
is "and look names up as IPv4" '"ipv4_only"' "$(q '[.route.rules[] | select(.inbound=="probe-vpn" and .action=="resolve")][0].strategy')"
wg us-nyc "$K1" us-nyc.prod.surfshark.com:51820 '10.14.0.2/16, fd00::2'
wg us-lax "$K1" us-lax.prod.surfshark.com:51820 '10.14.0.2/16, fd00::2' "$K3"
engine_config >"$SB/c.json"
is "servers with IPv6 refuse nothing" "0" "$(q '[.route.rules[] | select(.ip_version==6)] | length')"
FILLED="$S"; new_folder; engine_config >"$SB/c.json"; S="$FILLED"; conf_set servers_dir "$S"
is "without servers there is no tunnel and nothing is refused" "0" "$(q '[.endpoints[], (.outbounds[] | select(.tag!="direct")), (.route.rules[] | select(.outbound=="exit" or .action=="reject"))] | length')"

# a service with its own networks is also matched by address
service_enable instagram; engine_config >"$SB/ig.json"; service_disable instagram
g() { jq -r "$1" "$SB/ig.json"; }
is "Meta's addresses go through the server" "exit" \
   "$(g '.route.rules[] | select((.ip_cidr // []) | index("157.240.0.0/16")) | select(.action != "reject") | .outbound')"
is "and the rule comes after the domain rules" "true" "$(g '.route.rules[-1] | has("ip_cidr")')"
is "Instagram includes the Facebook servers its app uses" "exit" \
   "$(g '.route.rules[] | select((.domain // []) | index("fbcdn.net")) | select(.outbound) | .outbound')"
is "no address rules without such a service" "0" "$(engine_config | jq '[.route.rules[] | select(has("ip_cidr"))] | length')"
is "every listed range is well formed" "$(grep -vc '^#' "$WM_ROOT/data/networks/meta.txt")" "$(service_networks meta | grep -c /)"

# music only: the app API through the server, media left direct
is "Instagram Music is under Music" "1" "$(catalog_members Music | grep -cx instagram-music)"
cp "$WM_ENABLED_FILE" "$SB/enabled.bak"; : >"$WM_ENABLED_FILE"; service_enable instagram-music; engine_config >"$SB/music.json"
g() { jq -r "$1" "$SB/music.json"; }
is "its API goes through the server" "exit" \
   "$(g '.route.rules[] | select((.domain // []) | index("i.instagram.com")) | select(.outbound) | .outbound')"
is "media hosts and Meta's addresses are not routed" "0" \
   "$(g '[.route.rules[] | select(has("ip_cidr") or ((.domain // []) | index("fbcdn.net") or index("cdninstagram.com")))] | length')"
r="$(redirect_rules 0)"
is "QUIC to Meta is refused, to make the app use TCP" "1" "$(grep -c 'reject with icmp type port-unreachable' <<<"$r")"
is "and is not redirected, from the server or its clients" "2" "$(grep -c '@tcponly4 udp dport 443 return' <<<"$r")"
yes_ "for Meta's networks" grep -q 'set tcponly4 .*157\.240\.0\.0/16' <<<"$r"
service_disable instagram-music
is "nothing of this without it" "0" "$(redirect_rules 0 | grep -c -e noquic -e tcponly)"
cp "$SB/enabled.bak" "$WM_ENABLED_FILE"

# the firewall follows what the engine config says about IPv6
cp "$SB/c.json" "$WM_ENGINE_CONF"; no_ "servers with IPv6: nothing to refuse" _ipv4_only_tunnel
wg us-nyc "$K1" us-nyc.prod.surfshark.com:51820
engine_config >"$WM_ENGINE_CONF"; yes_ "an IPv4-only server: refuse IPv6" _ipv4_only_tunnel

# --- picking the fastest -------------------------------------------------------
group "fastest server"
NOW=vpn-us-nyc
api_now() { echo "$NOW"; }
api_select() { NOW="$1"; }
LIST=""
servers_measure() { echo m >>"$SB/measured.n"; printf '%s' "$LIST" | tr ',' '\n' | grep . | sort -n; }
server_alive() { [[ ",$LIST," == *" $1,"* ]]; }
LIST="90 vpn-us-lax,120 vpn-us-nyc"; servers_pick >/dev/null 2>&1; is "a small difference changes nothing" "vpn-us-nyc" "$NOW"
LIST="60 vpn-us-lax,130 vpn-us-nyc"; servers_pick >/dev/null 2>&1; is "a clearly faster one is used" "vpn-us-lax" "$NOW"
conf_set switch_tolerance 0; LIST="59 vpn-us-nyc,60 vpn-us-lax"; servers_pick >/dev/null 2>&1; is "with no tolerance, always the fastest" "vpn-us-nyc" "$NOW"
conf_set switch_tolerance ""
LIST="150 vpn-us-lax"; servers_pick >/dev/null 2>&1; is "a silent one is left at once" "vpn-us-lax" "$NOW"
LIST=""; no_ "no answer at all is reported" servers_pick

group "health"
rm -f "$WM_STATE_DIR/all-down" "$WM_STATE_DIR/measured"; NOW=vpn-us-nyc
LIST="80 vpn-us-lax,100 vpn-us-nyc"; health_servers >/dev/null 2>&1; : >"$SB/measured.n"
health_servers >/dev/null 2>&1; is "a working server is not re-measured every time" "0" "$(grep -c . "$SB/measured.n")"
LIST="80 vpn-us-lax"; health_servers >/dev/null 2>&1; is "a dead one is replaced at once" "vpn-us-lax" "$NOW"
LIST="20 vpn-us-nyc,80 vpn-us-lax"; health_servers >/dev/null 2>&1; is "a faster one waits for the next round" "vpn-us-lax" "$NOW"
echo 1000000000 >"$WM_STATE_DIR/measured"; health_servers >/dev/null 2>&1; is "and is taken then" "vpn-us-nyc" "$NOW"
LIST=""; health_servers >/dev/null 2>&1; is "one silent round is tolerated" "vpn-us-nyc" "$NOW"
health_servers >/dev/null 2>&1; is "the second goes direct" "direct" "$NOW"
LIST="300 vpn-us-lax"; health_servers >/dev/null 2>&1; is "and returns when a server does" "vpn-us-lax" "$NOW"

group "health applies changed files"
engine_apply() { servers_hash >"$WM_HASH_FILE"; echo applied >>"$SB/fapplied"; }
engine_active() { return 1; }
: >"$SB/fapplied"; servers_hash >"$WM_HASH_FILE"
health_run >/dev/null 2>&1; is "nothing new, nothing done" "0" "$(grep -c . "$SB/fapplied")"
wg us-sea "$K1" us-sea.prod.surfshark.com:51820 10.14.0.2/16 "$K1"
health_run >/dev/null 2>&1; health_run >/dev/null 2>&1
is "a new file is applied once" "1" "$(grep -c . "$SB/fapplied")"

group "daily restart"
printf '{"endpoints":[{},{}]}' >"$WM_ENGINE_CONF"
: >"$SB/systemctl.log"; LIST="80 vpn-us-lax,90 vpn-us-nyc"; daily_run >/dev/null 2>&1
is "all servers answer: the engine is left alone" "0" "$(grep -c '^restart' "$SB/systemctl.log")"
: >"$SB/systemctl.log"; LIST="80 vpn-us-lax"; daily_run >/dev/null 2>&1
is "one is silent: restart, to resolve its name again" "1" "$(grep -c '^restart' "$SB/systemctl.log")"

# --- service test -------------------------------------------------------------
group "service test"
is "200 is ok"            ok        "$(verdict 200 https://a.com/)"
is "404 still answers"    ok        "$(verdict 404 https://a.com/)"
is "403 is refused"       refused   "$(verdict 403 https://a.com/)"
is "region page is refused" refused "$(verdict 200 https://claude.ai/app-unavailable-in-region)"
is "a domain name is not mistaken" ok "$(verdict 200 https://unavailable.com/home)"
is "timeout"              no-answer "$(verdict 000 https://a.com/)"
engine_active() { return 0; }
NOW=vpn-us-lax
probe_url() { if [[ "$1" == direct ]]; then echo "refused 403"; else echo "ok 200"; fi; }
out="$(test_services 2>&1)"
is "every selected service is shown both ways" "2" "$(grep -cE 'refused\(403\) +ok\(200\)' <<<"$out")"
yes_ "one domain can be tested" grep -q 'example.org' <(test_services example.org 2>&1)
NOW=direct; no_ "not while no server answers" test_services

# --- presets -------------------------------------------------------------------
group "presets"
service_enable claude; service_enable mine; service_enable gemini; service_enable openai
conf_set forward_mode vpn
code="$(preset_export)"
: >"$WM_ENABLED_FILE"; : >"$WM_CUSTOM_FILE"; conf_set forward_mode off
preset_import "$code" >/dev/null 2>&1
is "a code restores the selection" "claude,gemini,google-ai,mine,openai" "$(services_selected | sort | paste -sd, -)"
is "and settings" "vpn" "$(conf_get forward_mode)"
is "a code carries no key or server" "0" "$(preset_payload | grep -cE "$K4|surfshark")"
no_ "a damaged code is refused" preset_import "WMP1.AAAA.1"
printf '# warp-manager preset v1\n[settings]\nforward_mode=$(touch %s)\nlicense_key=a b\nquic_mode=light\n[services]\n../../etc\n_custom\nopenai\n[custom-domains]\n$(id).com\nok.example.com\n' "$SB/pwned" >"$SB/evil"
preset_import "$SB/evil" >/dev/null 2>&1
is "a hostile preset runs nothing" "no" "$([[ -e "$SB/pwned" ]] && echo yes || echo no)"
is "and only valid entries get in" "openai ok.example.com vpn" "$(services_selected | paste -sd, -) $(custom_domains | paste -sd, -) $(conf_get forward_mode)"
# a code made by version 1
preset_import "$(cat "$HERE/test/v1-preset.txt")" >/dev/null 2>&1
is "a version 1 code imports" "spotify v1.example.com" "$(services_selected | paste -sd, -) $(custom_domains | paste -sd, -)"

group "gemini"
page() { printf '%s' "$1" >"$SB/page"; gemini_judge "$SB/page" "${2:-200}"; }
is "flag present means open"       "open DEU"   "$(page 'x 45631641,null,true y ,2,1,200,"DEU" z')"
is "the newer flag form too"       "open "      "$(page '{"45631641":true}')"
is "app page without it is closed" "closed IRN" "$(page 'x ,2,1,200,"IRN" z')"
is "a captcha page is unknown"     unknown      "$(page '<title>Sorry</title>')"
is "no answer"                     unreachable  "$(page '' 000)"
is "a supported country is open without any flag" "open USA"   "$(page 'x ,2,1,200,"USA" z')"
is "a blocked one is closed even with the flag"   "closed IRN" "$(page 'x 45631641,null,true ,2,1,200,"IRN" z')"
is "so is Russia"                                 "closed RUS" "$(page ',2,1,200,"RUS"')"
gemini_check() { [[ "$1" == "$WM_PROBE_PORT" ]] && echo "closed IRN" || echo "open USA"; }
NOW=vpn-us-lax
out="$(gemini_report 2>&1)"
is "both ways are reported" "closed IRN|open USA" "$(awk '/direct/ { a=$(NF-1)" "$NF } /us-lax/ { b=$(NF-1)" "$NF } END { print a"|"b }' <<<"$out")"

group "dns"
is "every listed server is an address" "0" "$(dns_servers | cut -d'|' -f1 | while read -r a; do wm_is_ip "$a" || echo "$a"; done | grep -c .)"
is "the list from the gist is complete" "157 89" "$(dns_servers | grep -c .) $(dns_servers | cut -d'|' -f1 | grep -vc :)"
# two real shapes of dig output: an answer behind a CNAME, and a timeout
dig() { case "$1" in
            @8.8.8.8|@1.1.1.1) printf 'gemini.google.com.\t60\tIN\tCNAME\tx.\nx.\t60\tIN\tA\t142.250.0.1\n;; Query time: 12 msec\n' ;;
            @9.9.9.9) printf 'gemini.google.com.\t60\tIN\tA\t142.250.0.2\n;; Query time: 3 msec\n' ;;
            @192.0.2.1) [[ -f "$SB/hijack" ]] && printf 'a.\t1\tIN\tA\t10.0.0.9\n;; Query time: 1 msec\n' ;;
            *) echo ';; connection timed out' ;;
        esac; }
_gemini_page() { echo "$*" >>"$SB/pages"; case "$*" in *142.250.0.2*) echo "open DEU" ;; *) echo "closed IRN" ;; esac; }
engine_active() { return 0; }
NOW=vpn-us-lax
is "address and time are read" "142.250.0.1 12" "$(dns_query 8.8.8.8)"
is "a silent server gives nothing" "" "$(dns_query 77.88.8.8)"
: >"$SB/pages"; out="$(dns_check 2>&1)"
is "answers are counted" "3 of 89 answered." "$(grep -o '3 of 89 answered\.' <<<"$out")"
is "IPv6 servers are skipped without IPv6" "68" "$(grep -oE '[0-9]+ IPv6 servers skipped' <<<"$out" | cut -d' ' -f1)"
is "each address is opened once per exit" "4" "$(grep -c . "$SB/pages")"
is "the fastest is listed first" "9.9.9.9" "$(awk '$3 ~ /ms$/ { print $1; exit }' <<<"$out")"
is "a server whose address opens is counted" "Gemini opens with 1 of them." "$(grep -o 'Gemini opens with .*' <<<"$out")"
no_ "no interception warning normally" grep -q intercepts <<<"$out"
: >"$SB/hijack"; out="$(dns_check 8.8.8.8 2>&1)"; rm -f "$SB/hijack"
yes_ "interception is reported" grep -q intercepts <<<"$out"
yes_ "explains why DNS does not help" grep -q 'smart DNS' <<<"$out"
no_ "a name is not accepted as a server" dns_check evil.example.com
no_ "nor a dig option" dns_check -f/etc/passwd
no_ "all silent is reported" dns_check 77.88.8.8
unset -f dig

group "version 1 upgrade"
printf 'id=homemade\nname=Homemade\ndomains=homemade.example.org\n' >"$WM_ROOT/data/providers/homemade.conf"
printf 'homemade\n_custom\nopenai\n' >"$WM_ENABLED_FILE"
v1_import_data "$HERE/data/providers" >/dev/null 2>&1
yes_ "your own provider is kept" test -f "$WM_CONF_DIR/providers/homemade.conf"
is "shipped providers are not copied" "2" "$(ls "$WM_CONF_DIR/providers" | wc -l | tr -d ' ')"
is "the old generated entry is dropped" "homemade,openai" "$(services_selected | paste -sd, -)"

group "update"
pack() {   # <name of a folder under $SB/release> -> a tarball shaped like GitHub's
    tar -czf "$SB/$1.tgz" -C "$SB/release/$1" WARP-Manager-main
}
release() {   # <name>: a copy of the installed version with an installer that only notes it ran
    local d="$SB/release/$1/WARP-Manager-main"
    mkdir -p "$d" && cp -R "$WM_ROOT/bin" "$WM_ROOT/lib" "$WM_ROOT/data" "$d/"
    printf 'echo ran >>"%s"\n' "$SB/updated" >"$d/install.sh"
}
# "downloading" copies the file named in the URL
fetch() { local out="" url=""; while (($#)); do case "$1" in -o) out="$2"; shift ;; file://*) url="${1#file://}" ;; esac; shift; done
          cp "$url" "$out" 2>/dev/null; }
update_to() { ( curl() { fetch "$@"; }; WM_UPDATE_URL="file://$SB/$1.tgz"; update_run ) 2>&1; }
release same; pack same
release newer; echo '# newer' >>"$SB/release/newer/WARP-Manager-main/lib/env.sh"; pack newer
release broken; echo 'if then' >>"$SB/release/broken/WARP-Manager-main/lib/env.sh"; pack broken
: >"$SB/updated"
yes_ "the same version is not installed again" grep -q 'already have the latest' <<<"$(update_to same)"
is "and no installer runs" "0" "$(grep -c . "$SB/updated")"
update_to newer >/dev/null; is "a newer one runs its installer" "1" "$(grep -c . "$SB/updated")"
no_ "a damaged download is refused" update_to broken
no_ "so is a failed download" update_to nothing
is "without running anything" "1" "$(grep -c . "$SB/updated")"

group "menu"
out="$(printf '' | ( engine_active() { return 1; }; redirect_installed() { return 1; }; exit_trace() { :; }; api_now() { :; }; menu_main ) 2>&1; echo "rc=$?")"
is "no input ends the menu instead of looping" "rc=0" "$(tail -n1 <<<"$out")"
menu() {   # <keys> -> everything the menu printed, without a server
    printf "$1" | ( engine_active() { return 1; }; redirect_installed() { return 1; }; exit_trace() { :; }
                    api_now() { :; }; require_root() { :; }; clear() { :; }; menu_main ) 2>&1
}
out="$(menu '0\n')"
is "the main screen is grouped" "Routing Servers Checks System" \
   "$(grep -xE ' (Routing|Servers|Checks|System)' <<<"$out" | tr -d ' ' | paste -sd' ' -)"
for key in 1 2 3 4; do
    is "screen $key goes back with Enter and with 0" "3" "$(grep -c '^ WARP Manager' <<<"$(menu "$key\n\n$key\n0\n0\n")" | awk '{ print ($1 >= 3) ? 3 : $1 }')"
done
usage_of="$(sed -n '/^usage()/,/^}/p' "$WM_ROOT/bin/wm")"
is "the command help uses the same groups" "Routing Servers Checks System" \
   "$(grep -xE '(Routing|Servers|Checks|System)' <<<"$usage_of" | paste -sd' ' -)"

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
[[ "$FAIL" -eq 0 ]]
