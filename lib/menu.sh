#!/usr/bin/env bash
# Interactive menu. Selections are applied once, when you go back to the main menu.

WM_DIRTY=0

# sets REPLY. Not used through $( ): an "exit" there would only leave the subshell
ask()   { read -rp "$1" REPLY || exit 0; }
pause() { read -rp $'\n Press Enter to continue ' _ || exit 0; }
title() { clear 2>/dev/null; printf '\n %sWARP Manager%s  %s\n\n' "$C_PRIMARY$C_BOLD" "$C_RESET" "$1"; }
item()  { printf '   %s%2s%s  %s\n' "$C_PRIMARY$C_BOLD" "$1" "$C_RESET" "$2"; }

status_show() {
    local now t
    if engine_active; then printf ' Engine     %srunning%s\n' "$C_GREEN" "$C_RESET"
    else printf ' Engine     %sstopped%s\n' "$C_RED" "$C_RESET"; fi
    if redirect_installed; then echo " Redirect   on (transparent)"; else echo " Redirect   off"; fi
    echo " SOCKS      127.0.0.1:$WM_SOCKS_PORT"
    printf ' Services   %s selected, %s own domain(s)\n' \
        "$(services_selected | grep -c .)" "$(custom_domains | grep -c .)"
    printf ' Servers    %s file(s) in %s\n' "$(server_files | grep -c .)" "$(servers_dir)"
    now="$(api_now)"
    case "$now" in
        vpn-*)  t="$(exit_trace vpn)"
                printf ' In use     %s  ip=%s loc=%s\n' "${now#vpn-}" \
                    "$(trace_field ip "$t")" "$(trace_field loc "$t")" ;;
        direct) printf ' In use     %snone answers: going direct%s\n' "$C_RED" "$C_RESET" ;;
        *)      echo " In use     no server loaded yet" ;;
    esac
}

_toggle_menu() {   # <category>
    local ids i id choice mark
    while true; do
        mapfile -t ids < <(catalog_members "$1")
        title "$1"
        i=1
        for id in "${ids[@]}"; do
            mark=" "; service_enabled "$id" && mark="x"
            item "$i" "[$mark] $(prov_name "$id")"
            i=$((i+1))
        done
        echo $'\n [x] = goes through your server'
        ask ' Numbers to toggle, Enter to go back > '; choice="$REPLY"
        [[ -z "$choice" ]] && return
        for i in $choice; do
            wm_is_uint "$i" && (( i >= 1 && i <= ${#ids[@]} )) || continue
            id="${ids[i-1]}"
            if service_enabled "$id"; then service_disable "$id"; else service_enable "$id"; fi
            WM_DIRTY=1
        done
    done
}

menu_services() {
    local cats i c choice
    while true; do
        mapfile -t cats < <(catalog_categories)
        title "Services"
        i=1; for c in "${cats[@]}"; do item "$i" "$c"; i=$((i+1)); done
        ask $'\n Category (Enter to go back) > '; choice="$REPLY"
        [[ -z "$choice" ]] && return
        wm_is_uint "$choice" && (( choice >= 1 && choice <= ${#cats[@]} )) && _toggle_menu "${cats[choice-1]}"
    done
}

menu_domains() {
    local doms i d choice
    while true; do
        mapfile -t doms < <(custom_domains)
        title "Own domains"
        i=1; for d in "${doms[@]}"; do item "$i" "$d"; i=$((i+1)); done
        ask $'\n Type a domain to add, -<number> to remove, Enter to go back > '; choice="$REPLY"
        [[ -z "$choice" ]] && return
        if [[ "$choice" == -* ]]; then
            i="${choice#-}"; wm_is_uint "$i" && (( i >= 1 && i <= ${#doms[@]} )) && { domain_del "${doms[i-1]}"; WM_DIRTY=1; }
        else
            domain_add "$choice" && WM_DIRTY=1 || pause
        fi
    done
}

menu_clients() {
    local choice
    title "Client traffic (now: $(forward_mode))"
    item 1 "auto  detect VPN servers and proxy containers (default)"
    item 2 "vpn   always include tun/tap/ppp/wg clients"
    item 3 "all   VPN clients and docker containers"
    item 4 "off   only this server's own traffic"
    ask $'\n Enter to go back > '; choice="$REPLY"
    case "$choice" in
        1) conf_set forward_mode auto ;; 2) conf_set forward_mode vpn ;;
        3) conf_set forward_mode all ;;  4) conf_set forward_mode off ;;
        *) return ;;
    esac
    WM_DIRTY=1
}

menu_preset() {
    local choice code
    title "Presets"
    item 1 "Show a code"
    item 2 "Import a code or file"
    ask $'\n Enter to go back > '; choice="$REPLY"
    case "$choice" in
        1) echo; preset_export; pause ;;
        2) ask ' Paste it: '; code="$REPLY"; preset_import "$code" && WM_DIRTY=1; pause ;;
    esac
}

menu_gemini() {
    title "Gemini"
    gemini_report
    pause
}

menu_dns() {
    title "DNS"
    dns_check || { pause; return; }
    ask $'\n Test another DNS server (address, or Enter to go back) > '
    [[ -n "$REPLY" ]] && { dns_check "$REPLY"; pause; }
}

menu_servers() {
    title "Servers"
    servers_show
    pause
}

menu_test() {
    title "Service test"
    test_services
    pause
}

menu_main() {
    require_root
    local choice
    while true; do
        if (( WM_DIRTY )); then engine_apply || pause; WM_DIRTY=0; fi
        title ""
        status_show
        echo
        item 1 "Services (what goes through your server)"
        item 2 "Own domains"
        item 3 "Servers (ping, which one is in use)"
        item 4 "Private key"
        item 5 "Test services (direct vs server)"
        item 6 "Gemini check"
        item 7 "DNS check (which servers answer for Gemini)"
        item 8 "Client traffic"
        item 9 "Presets"
        item r "Restart / re-apply"
        item u "Uninstall"
        item 0 "Exit"
        ask $'\n > '; choice="$REPLY"
        case "$choice" in
            1) menu_services ;;
            2) menu_domains ;;
            3) menu_servers ;;
            4) key_set; pause ;;
            5) menu_test ;;
            6) menu_gemini ;;
            7) menu_dns ;;
            8) menu_clients ;;
            9) menu_preset ;;
            r) engine_apply; pause ;;
            u) ask ' Type UNINSTALL to remove everything: '
               [[ "$REPLY" == UNINSTALL ]] && { uninstall_all; exit 0; } ;;
            0|q) exit 0 ;;
        esac
    done
}
