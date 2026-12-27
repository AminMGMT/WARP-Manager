#!/usr/bin/env bash
# Interactive menu. Every screen has the same parts: a title saying where you are,
# its content, and one prompt. Enter or 0 goes back. Selections are applied once,
# when you return to the main menu.

WM_DIRTY=0

# sets REPLY. Not used through $( ): an "exit" there would only leave the subshell
ask()     { read -rp $'\n '"$1 > " REPLY || exit 0; }
back()    { [[ -z "$REPLY" || "$REPLY" == 0 ]]; }
pause()   { read -rp $'\n Press Enter to go back ' _ || exit 0; }
title()   { clear 2>/dev/null; printf '\n %sWARP Manager%s%s\n\n' "$C_PRIMARY$C_BOLD" "$C_RESET" "${1:+  >  $1}"; }
section() { printf '\n %s%s%s\n' "$C_BOLD" "$1" "$C_RESET"; }
item() {   # <key> <label> [note]
    printf '   %s%2s%s  ' "$C_PRIMARY$C_BOLD" "$1" "$C_RESET"
    if [[ -n "${3:-}" ]]; then printf '%-*s %s%s%s\n' "${ITEM_W:-18}" "$2" "$C_GRAY" "$3" "$C_RESET"
    else printf '%s\n' "$2"; fi
}

_row() { printf ' %-10s %s\n' "$1" "$2"; }

status_show() {
    local now t engine redirect="off"
    if engine_active; then engine="${C_GREEN}running${C_RESET}"; else engine="${C_RED}stopped${C_RESET}"; fi
    redirect_installed && redirect="on"
    _row Engine "$engine, redirect $redirect, SOCKS 127.0.0.1:$WM_SOCKS_PORT"
    now="$(api_now)"
    case "$now" in
        vpn-*)  t="$(exit_trace vpn)"
                _row Server "${now#vpn-}  ip=$(trace_field ip "$t") loc=$(trace_field loc "$t")" ;;
        direct) _row Server "${C_RED}none answers: going direct${C_RESET}" ;;
        *)      _row Server "none loaded yet" ;;
    esac
    _row Files "$(server_files | grep -c .) server file(s) in $(servers_dir)"
    _row Selected "$(services_selected | grep -c .) service(s), $(custom_domains | grep -c .) own domain(s)"
}

_toggle_menu() {   # <category>
    local ids i id choice mark
    while true; do
        mapfile -t ids < <(catalog_members "$1")
        title "Services  >  $1"
        i=1
        for id in "${ids[@]}"; do
            mark=" "; service_enabled "$id" && mark="x"
            item "$i" "[$mark] $(prov_name "$id")"
            i=$((i+1))
        done
        printf '\n %s[x] = goes through your server%s\n' "$C_GRAY" "$C_RESET"
        ask "Numbers to switch on or off (Enter = back)"; back && return
        choice="$REPLY"
        for i in $choice; do
            wm_is_uint "$i" && (( i >= 1 && i <= ${#ids[@]} )) || continue
            id="${ids[i-1]}"
            if service_enabled "$id"; then service_disable "$id"; else service_enable "$id"; fi
            WM_DIRTY=1
        done
    done
}

_category_count() {   # <category> -> "2 of 5 on", nothing when none is on
    local id on=0 all=0
    while read -r id; do
        all=$((all+1)); service_enabled "$id" && on=$((on+1))
    done < <(catalog_members "$1")
    (( on )) && printf '%s of %s on' "$on" "$all"
    return 0
}

menu_services() {
    local cats i c ITEM_W=38   # category names are long
    while true; do
        mapfile -t cats < <(catalog_categories)
        title "Services"
        i=1; for c in "${cats[@]}"; do item "$i" "$c" "$(_category_count "$c")"; i=$((i+1)); done
        ask "Category (Enter = back)"; back && return
        wm_is_uint "$REPLY" && (( REPLY >= 1 && REPLY <= ${#cats[@]} )) && _toggle_menu "${cats[REPLY-1]}"
    done
}

menu_domains() {
    local doms i d
    while true; do
        mapfile -t doms < <(custom_domains)
        title "Own domains"
        i=1; for d in "${doms[@]}"; do item "$i" "$d"; i=$((i+1)); done
        (( ${#doms[@]} )) || echo "   None yet."
        ask "A domain to add, -number to remove (Enter = back)"; back && return
        if [[ "$REPLY" == -* ]]; then
            i="${REPLY#-}"; wm_is_uint "$i" && (( i >= 1 && i <= ${#doms[@]} )) && { domain_del "${doms[i-1]}"; WM_DIRTY=1; }
        else
            domain_add "$REPLY" && WM_DIRTY=1 || pause
        fi
    done
}

menu_clients() {
    title "Client traffic"
    echo " Whose traffic is redirected, besides this server's own. Now: $(forward_mode)"
    echo
    item 1 auto "VPN clients and detected proxy containers (default)"
    item 2 vpn  "also every tun/tap/ppp/wg client"
    item 3 all  "VPN clients and all docker containers"
    item 4 off  "only this server itself"
    ask "Number (Enter = back)"
    case "$REPLY" in
        1) conf_set forward_mode auto ;; 2) conf_set forward_mode vpn ;;
        3) conf_set forward_mode all ;;  4) conf_set forward_mode off ;;
        *) return ;;
    esac
    WM_DIRTY=1
}

menu_preset() {
    title "Presets"
    item 1 "Show the code of this server"
    item 2 "Import a code or file"
    ask "Number (Enter = back)"
    case "$REPLY" in
        1) echo; preset_export; pause ;;
        2) ask "Paste it (Enter = back)"; back && return
           preset_import "$REPLY" && WM_DIRTY=1; pause ;;
    esac
}

menu_dns() {
    title "DNS check"
    dns_check || { pause; return; }
    ask "Another DNS server to test (Enter = back)"; back && return
    dns_check "$REPLY"; pause
}

# a screen that runs one thing and waits
_screen() {   # <title> <command...>
    title "$1"; shift
    "$@"
    pause
}

_main_screen() {
    title ""
    status_show
    section "Routing"
    item 1 "Services" "what goes through your server"
    item 2 "Own domains"
    item 3 "Client traffic" "now: $(forward_mode)"
    item 4 "Presets" "copy your choices to another server"
    section "Servers"
    item 5 "Server list" "ping, which one is in use"
    item 6 "Private key"
    section "Checks"
    item 7 "Test services" "direct vs your server"
    item 8 "Gemini"
    item 9 "DNS" "which servers answer for Gemini"
    section "System"
    item r "Restart"
    item u "Update"
    item x "Uninstall"
    item 0 "Exit"
}

menu_main() {
    require_root
    while true; do
        if (( WM_DIRTY )); then engine_apply || pause; WM_DIRTY=0; fi
        _main_screen
        ask "Choose"
        case "$REPLY" in
            1) menu_services ;;
            2) menu_domains ;;
            3) menu_clients ;;
            4) menu_preset ;;
            5) _screen "Server list" servers_show ;;
            6) _screen "Private key" key_set ;;
            7) _screen "Test services" test_services ;;
            8) _screen "Gemini" gemini_report ;;
            9) menu_dns ;;
            r) _screen "Restart" engine_apply ;;
            u) _screen "Update" update_run menu ;;
            x) title "Uninstall"
               echo " This removes the program. Your server files stay."
               ask "Type UNINSTALL to confirm (Enter = back)"
               [[ "$REPLY" == UNINSTALL ]] && { uninstall_all; exit 0; } ;;
            0|q) exit 0 ;;
        esac
    done
}
