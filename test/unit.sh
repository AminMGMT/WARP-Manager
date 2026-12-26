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
for lib in env catalog accounts engine redirect health svctest gemini dns preset system menu; do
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
ss()        { echo "LISTEN 0 4096 127.0.0.1:$WM_TPROXY_PORT 0.0.0.0:*"; }

# a fake wgcf: deterministic files, switchable failures
cat >"$SB/stub/wgcf" <<'EOF'
#!/usr/bin/env bash
case "$1" in
    register) [[ -f "$FAKE_WGCF_FAIL" ]] && { echo "429 Too Many Requests"; exit 1; }
              printf "access_token = 'a'\nprivate_key = 'P%s'\n" "$RANDOM$RANDOM" >wgcf-account.toml ;;
    update)   ! grep -q "BADKEY" wgcf-account.toml ;;
    generate) printf '[Interface]\nPrivateKey = %s\nAddress = 172.16.0.2/32, 2606:4700:110::2/128\n[Peer]\nPublicKey = PUB\n' \
                  "$(sed -n "s/^private_key = '\(.*\)'/\1/p" wgcf-account.toml)" >wgcf-profile.conf ;;
esac
EOF
chmod +x "$SB/stub/wgcf"
export FAKE_WGCF_FAIL="$SB/wgcf.fail"
WM_WGCF_BIN="$SB/stub/wgcf"; WM_REGISTER_WAIT=0
wgcf_install() { :; }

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

group "catalogue and routes"
yes_ "shipped categories load" grep -qx AI <(catalog_categories)
yes_ "members load"            grep -qx openai <(catalog_members AI)
printf 'id=mine\nname=My service\ndomains=mine.example.org bad;domain\n' >"$WM_CONF_DIR/providers/mine.conf"
yes_ "your own provider is listed" grep -qx mine <(catalog_members "My services")
no_  "an unknown id cannot be enabled" service_enable nosuchthing
service_enable openai; service_enable claude; service_enable mine; service_enable gemini
route_set claude direct; route_set gemini auto-direct
is "routes are stored" "direct auto-direct auto" "$(route_mode claude) $(route_mode gemini) $(route_mode openai)"
domain_add "https://custom.example.net/page" >/dev/null 2>&1
no_ "junk is not added as a domain" domain_add 'x;rm -rf /'

# --- accounts ---------------------------------------------------------------
group "WARP accounts"
accounts_ensure 2 >/dev/null 2>&1
is "two accounts are registered" "1,2" "$(account_ids | paste -sd, -)"
before="$(profile_get 1 PrivateKey)"
: >"$FAKE_WGCF_FAIL"
no_ "a rate-limited registration fails" account_register 1
is "and leaves the old account alone" "$before" "$(profile_get 1 PrivateKey)"
rm -f "$FAKE_WGCF_FAIL"
no_ "a malformed license key is refused" account_license "x'; y"
no_ "a rejected key changes nothing" account_license BADKEY
is "the account survives a rejected key" "$before" "$(profile_get 1 PrivateKey)"
is "and the key is not saved" "" "$(conf_get license_key)"
yes_ "a good key is applied" account_license GOOD-KEY
account_remove 2
is "an account can be removed" "1" "$(account_ids | paste -sd, -)"
printf "private_key = 'IMPORTED'\n" >"$SB/acct.toml"
account_import "$SB/acct.toml" >/dev/null 2>&1
is "an account can be imported" "IMPORTED" "$(profile_get 2 PrivateKey)"

# --- engine config ----------------------------------------------------------
group "engine config"
rulesets_refresh >/dev/null 2>&1
engine_config >"$SB/c.json"
q() { jq -rc "$1" "$SB/c.json"; }
is "one endpoint per account" '["warp-1","warp-2"]' "$(q '[.endpoints[].tag]')"
is "both addresses are read from one line" '["172.16.0.2/32","2606:4700:110::2/128"]' "$(q '.endpoints[0].address')"
is "selector falls back to direct" '["warp-1","warp-2","direct"]' "$(q '.outbounds[1].outbounds')"
is "selected domain goes via WARP" "true" "$(q '[.route.rules[] | select(.outbound=="warp") | .domain // [] | .[]] | index("mine.example.org") != null')"
is "your own domain too" "true" "$(q '[.route.rules[] | select(.outbound=="warp") | .domain // [] | .[]] | index("custom.example.net") != null')"
is "a pinned-direct service is direct" "true" "$(q '[.route.rules[] | select(.outbound=="direct") | .domain // [] | .[]] | index("claude.ai") != null')"
is "and wins over the WARP rules" "true" "$(q '(.route.rules | map((.outbound=="direct") and ((.domain//[])|index("claude.ai")!=null)) | index(true)) < (.route.rules | map(.outbound=="warp") | index(true))')"
is "junk domains never reach the config" "0" "$(grep -c 'bad;domain' "$SB/c.json")"
is "probe ports map to their account" "47941,47942" "$(q '[.inbounds[] | select(.tag|startswith("probe-warp")) | .listen_port] | join(",")')"
is "the engine marks its own sockets" "51889" "$(q '.route.default_mark')"
echo warp-2 >"$WM_STATE_DIR/active"; engine_config >"$SB/c.json"
is "the chosen account survives a restart" "warp-2" "$(q '.outbounds[1].default')"
echo direct >"$WM_STATE_DIR/active"; engine_config >"$SB/c.json"
is "direct is never baked in as the default" "warp-1" "$(q '.outbounds[1].default')"
echo warp-9 >"$WM_STATE_DIR/active"; engine_config >"$SB/c.json"
is "a vanished account is not selected" "warp-1" "$(q '.outbounds[1].default')"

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
conf_set forward_mode vpn
is "vpn mode adds its interfaces" "4" "$(redirect_rules 0 | grep -c iifname)"
conf_set forward_mode off; conf_set forward_ifaces 'eth7 bad";drop'
is "off beats an interface list" "0" "$(redirect_rules 0 | grep -c iifname)"
conf_set forward_mode auto
is "only well-formed interface names are used" "eth7" "$(forward_ifaces | paste -sd, -)"
conf_set forward_ifaces ""

# --- health -----------------------------------------------------------------
group "failover"
NOW=warp-1; WORKING=""
api_now() { echo "$NOW"; }
api_select() { NOW="$1"; }
warp_ok() { [[ " $WORKING " == *" $1 "* ]]; }
WORKING="warp-1 warp-2"; health_exits >/dev/null 2>&1; is "a working account is kept" "warp-1" "$NOW"
WORKING="warp-2";        health_exits >/dev/null 2>&1; is "a dead one is replaced" "warp-2" "$NOW"
WORKING="";              health_exits >/dev/null 2>&1; is "one bad round is not enough" "warp-2" "$NOW"
health_exits >/dev/null 2>&1; is "with none left twice, go direct" "direct" "$NOW"
WORKING="warp-1";        health_exits >/dev/null 2>&1; is "and come back when one recovers" "warp-1" "$NOW"
WORKING="warp-1 warp-2"; warp_rotate >/dev/null 2>&1;  is "rotate moves to the next" "warp-2" "$NOW"
warp_rotate >/dev/null 2>&1; is "and wraps around" "warp-1" "$NOW"
WORKING="warp-1"; no_ "rotate reports when there is no other" warp_rotate

# --- service test -------------------------------------------------------------
group "service test"
is "200 is ok"            ok        "$(verdict 200 https://a.com/)"
is "404 still answers"    ok        "$(verdict 404 https://a.com/)"
is "403 is refused"       refused   "$(verdict 403 https://a.com/)"
is "region page is refused" refused "$(verdict 200 https://claude.ai/app-unavailable-in-region)"
is "a domain name is not mistaken" ok "$(verdict 200 https://unavailable.com/home)"
is "timeout"              no-answer "$(verdict 000 https://a.com/)"
is "direct works"         direct    "$(recommend ok ok)"
is "only WARP works"      warp      "$(recommend refused ok)"
is "neither"              unclear   "$(recommend refused refused)"
route_set claude warp; route_set gemini auto-direct; route_set openai auto; route_set mine auto
engine_active() { return 0; }
engine_apply() { echo applied >>"$SB/applied"; }
test_exit_tag() { echo warp-1; }
# openai and claude work directly, gemini and mine do not
probe_url() {
    if [[ "$1" == direct && ( "$2" == *gemini* || "$2" == *mine* ) ]]; then echo "refused 403"; else echo "ok 200"; fi
}
test_all >/dev/null 2>&1
is "a plain test changes nothing" "warp auto-direct auto auto" "$(route_mode claude) $(route_mode gemini) $(route_mode openai) $(route_mode mine)"
test_all apply >/dev/null 2>&1
is "apply moves only what it should" "warp auto auto-direct auto" "$(route_mode claude) $(route_mode gemini) $(route_mode openai) $(route_mode mine)"
is "and restarts once" "1" "$(grep -c applied "$SB/applied")"

# --- presets -------------------------------------------------------------------
group "presets"
conf_set license_key SECRET-KEY; conf_set forward_mode vpn
code="$(preset_export)"; safe="$(preset_export nolicense)"
: >"$WM_ENABLED_FILE"; : >"$WM_CUSTOM_FILE"; conf_set license_key ""; conf_set forward_mode off
preset_import "$code" >/dev/null 2>&1
is "a code restores the selection" "claude,gemini,mine,openai" "$(services_selected | sort | paste -sd, -)"
is "and settings" "SECRET-KEY vpn" "$(conf_get license_key) $(conf_get forward_mode)"
conf_set license_key ""; preset_import "$safe" >/dev/null 2>&1
is "a code without the key carries none" "" "$(conf_get license_key)"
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

# a fake world: VERDICT[n] is what account n answers through the engine
rm -rf "$WM_ACCOUNTS_DIR"; accounts_ensure 2 >/dev/null 2>&1
declare -A VERDICT
engine_active() { return 0; }
engine_apply() { echo applied >>"$SB/gapplied"; }
api_now() { echo "$NOW"; }
api_select() { NOW="$1"; }
warp_ok() { return 0; }
gemini_check() { local n=$(( $1 - WM_PROBE_PORT )); echo "${VERDICT[$n]:-unknown}"; }
TRY_NEW="closed IRN"; TRY_IDLE="closed IRN"
gemini_try() { echo "$2" >>"$SB/tried"; [[ "$1" == "$WM_ACCOUNTS_DIR"/* ]] && echo "$TRY_IDLE" || echo "$TRY_NEW"; }
reset() { NOW=warp-1; : >"$SB/tried"; : >"$SB/gapplied"; rm -f "$WM_ACCOUNTS_DIR"/*/{gemini,endpoint}; }
registered="$SB/registered"
eval "$(declare -f account_new | sed '1s/account_new/_real_account_new/')"
account_new() { echo x >>"$registered"; _real_account_new; }

reset; : >"$registered"; VERDICT=([1]="open DEU" [2]="closed IRN")
yes_ "a working account is kept" gemini_find
is "without any search" "warp-1 0" "$NOW $(grep -c . "$SB/tried")"
reset; VERDICT=([1]="closed IRN" [2]="open DEU")
gemini_find >/dev/null 2>&1
is "the next account is used when it opens" "warp-2 open closed" "$NOW $(gemini_recorded 2) $(gemini_recorded 1)"

reset; VERDICT=([1]="closed IRN" [2]="closed IRN"); TRY_IDLE="open DEU"
gemini_find >/dev/null 2>&1
is "then another endpoint of an idle account" "warp-2 1 1" "$NOW $(grep -c . "$SB/gapplied") $(wm_endpoint_ok "$(cat "$WM_ACCOUNTS_DIR/2/endpoint")" && echo 1)"
is "and that endpoint is used in the config" "$(cat "$WM_ACCOUNTS_DIR/2/endpoint")" "$(account_endpoint 2)"
is "the account in use is never re-tried elsewhere" "1" "$(grep -c . "$SB/tried")"

reset; : >"$registered"; TRY_IDLE="closed IRN"; TRY_NEW="open DEU"
gemini_find >/dev/null 2>&1
is "then a new account" "warp-3 1" "$NOW $(grep -c . "$registered")"
is "which takes a free slot" "1,2,3" "$(account_ids | paste -sd, -)"

account_remove 3 >/dev/null 2>&1; reset; : >"$registered"; TRY_NEW="closed IRN"
no_ "nothing found is reported" gemini_find
is "the current account stays, not direct" "warp-1" "$NOW"
is "the search is bounded" "3 8" "$(grep -c . "$registered") $(grep -c . "$SB/tried" | awk '{ print ($1 <= 8) ? 8 : $1 }')"
is "and leaves no extra accounts" "1,2" "$(account_ids | paste -sd, -)"
conf_set gemini_new_accounts 0; reset; : >"$registered"
gemini_find >/dev/null 2>&1
is "registration can be turned off" "0" "$(grep -c . "$registered")"
conf_set gemini_new_accounts ""

reset; : >"$registered"; VERDICT=([1]="unknown" [2]="unknown")
gemini_find >/dev/null 2>&1; is "an unclear page does not start a search" "2 0 0" "$? $(grep -c . "$SB/tried") $(grep -c . "$registered")"

reset; VERDICT=([1]="closed IRN" [2]="open DEU"); rm -f "$WM_STATE_DIR"/gemini.{checked,searched}
health_gemini >/dev/null 2>&1; is "health moves to an account that opens Gemini" "warp-2" "$NOW"
VERDICT=([1]="closed IRN" [2]="closed IRN"); health_gemini >/dev/null 2>&1
is "but only checks every few minutes" "0" "$(grep -c . "$SB/tried")"
rm -f "$WM_STATE_DIR/gemini.checked"; : >"$SB/systemctl.log"; health_gemini >/dev/null 2>&1
is "when all fail it starts a search of its own" "1" "$(grep -c '^start --no-block warp-manager-gemini' "$SB/systemctl.log")"
rm -f "$WM_STATE_DIR/gemini.checked"; : >"$SB/systemctl.log"; health_gemini >/dev/null 2>&1
is "at most once in six hours" "0" "$(grep -c gemini "$SB/systemctl.log")"
conf_set gemini_gate 0; rm -f "$WM_STATE_DIR/gemini.checked"; NOW=warp-1; VERDICT=([1]="closed IRN" [2]="open DEU")
health_gemini >/dev/null 2>&1; is "the gate can be switched off" "warp-1" "$NOW"
conf_set gemini_gate ""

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
NOW=warp-1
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
rm -rf "$WM_ACCOUNTS_DIR"; mkdir -p "$WM_STATE_DIR/wgcf"
printf "private_key = 'V1KEY'\n" >"$WM_STATE_DIR/wgcf/wgcf-account.toml"
printf '[Interface]\nPrivateKey = V1KEY\n' >"$WM_STATE_DIR/wgcf/wgcf-profile.conf"
printf 'id=homemade\nname=Homemade\ndomains=homemade.example.org\n' >"$WM_ROOT/data/providers/homemade.conf"
printf 'homemade\n_custom\nopenai\n' >"$WM_ENABLED_FILE"
v1_import_data "$HERE/data/providers" >/dev/null 2>&1
is "the account is kept" "V1KEY" "$(profile_get 1 PrivateKey)"
yes_ "your own provider is kept" test -f "$WM_CONF_DIR/providers/homemade.conf"
is "shipped providers are not copied" "2" "$(ls "$WM_CONF_DIR/providers" | wc -l | tr -d ' ')"
is "the old generated entry is dropped" "homemade,openai" "$(services_selected | paste -sd, -)"

group "menu"
out="$(printf '' | ( engine_active() { return 1; }; redirect_installed() { return 1; }; warp_trace() { :; }; menu_main ) 2>&1; echo "rc=$?")"
is "no input ends the menu instead of looping" "rc=0" "$(tail -n1 <<<"$out")"

printf '\n%d passed, %d failed\n' "$PASS" "$FAIL"
[[ "$FAIL" -eq 0 ]]
