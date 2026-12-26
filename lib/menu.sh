#!/usr/bin/env bash
# Interactive menu. Selections are applied once, when you go back to the main menu.

WM_DIRTY=0

# sets REPLY. Not used through $( ): an "exit" there would only leave the subshell
ask()   { read -rp "$1" REPLY || exit 0; }
pause() { read -rp $'\n Press Enter to continue ' _ || exit 0; }
title() { clear 2>/dev/null; printf '\n %sWARP Manager%s  %s\n\n' "$C_PRIMARY$C_BOLD" "$C_RESET" "$1"; }
item()  { printf '   %s%2s%s  %s\n' "$C_PRIMARY$C_BOLD" "$1" "$C_RESET" "$2"; }

status_show() {
    local n t now
    if engine_active; then printf ' Engine     %srunning%s\n' "$C_GREEN" "$C_RESET"
    else printf ' Engine     %sstopped%s\n' "$C_RED" "$C_RESET"; fi
    if redirect_installed; then echo " Redirect   on (transparent)"; else echo " Redirect   off"; fi
    echo " SOCKS      127.0.0.1:$WM_SOCKS_PORT"
    printf ' Services   %s selected, %s own domain(s)\n' \
        "$(services_selected | grep -c .)" "$(custom_domains | grep -c .)"
    now="$(api_now)"
    echo " Exit       ${now:-unknown}"
    for n in $(account_ids); do
        t="$(warp_trace "warp-$n")"
        printf '   account %s  warp=%-4s ip=%s loc=%s\n' "$n" "$(trace_field warp "$t")" \
            "$(trace_field ip "$t")" "$(trace_field loc "$t")"
    done
    [[ -n "$(account_ids)" ]] || echo "   no WARP account yet (wm account add)"
}

_toggle_menu() {   # <category>
    local ids i id choice mark mode
    while true; do
        mapfile -t ids < <(catalog_members "$1")
        title "$1"
        i=1
        for id in "${ids[@]}"; do
            mark=" "; service_enabled "$id" && mark="x"
            mode="$(route_mode "$id")"; [[ "$mode" == auto ]] && mode=""
            item "$i" "[$mark] $(prov_name "$id") ${C_GRAY}${mode}${C_RESET}"
            i=$((i+1))
        done
        ask $'\n Numbers to toggle, r<number> to change route, Enter to go back > '; choice="$REPLY"
        [[ -z "$choice" ]] && return
        for i in $choice; do
            if [[ "$i" == r* ]]; then
                i="${i#r}"; wm_is_uint "$i" && (( i >= 1 && i <= ${#ids[@]} )) || continue
                id="${ids[i-1]}"
                case "$(route_mode "$id")" in auto|auto-direct) route_set "$id" warp ;; warp) route_set "$id" direct ;; *) route_set "$id" auto ;; esac
            else
                wm_is_uint "$i" && (( i >= 1 && i <= ${#ids[@]} )) || continue
                id="${ids[i-1]}"
                if service_enabled "$id"; then service_disable "$id"; else service_enable "$id"; fi
            fi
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

menu_accounts() {
    local choice n
    while true; do
        title "WARP accounts  (exit in use: $(api_now))"
        for n in $(account_ids); do echo "   account $n"; done
        echo
        item 1 "Next account (change IP)"
        item 2 "Add an account"
        item 3 "Remove an account"
        item 4 "Import wgcf-account.toml"
        item 5 "WARP+ license key"
        ask $'\n Enter to go back > '; choice="$REPLY"
        case "$choice" in
            "") return ;;
            1) warp_rotate ;;
            2) if n="$(account_next_free)"; then account_register "$n" && engine_apply; else log_warn "All slots are in use."; fi ;;
            3) ask ' Which number? '; account_remove "$REPLY" && engine_apply ;;
            4) ask ' Path: '; account_import "$REPLY" && engine_apply ;;
            5) ask ' Key: '; account_license "$REPLY" && engine_apply ;;
            *) continue ;;
        esac
        pause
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
    item 1 "Show a code (with WARP+ key)"
    item 2 "Show a code without the key"
    item 3 "Import a code or file"
    ask $'\n Enter to go back > '; choice="$REPLY"
    case "$choice" in
        1) echo; preset_export; pause ;;
        2) echo; preset_export nolicense; pause ;;
        3) ask ' Paste it: '; code="$REPLY"; preset_import "$code" && WM_DIRTY=1; pause ;;
    esac
}

menu_gemini() {
    title "Gemini"
    gemini_report || { pause; return; }
    ask $'\n Search for a WARP exit that opens Gemini? [y/N] '
    [[ "$REPLY" == [yY] ]] && { gemini_find; pause; }
}

menu_dns() {
    title "DNS"
    dns_check || { pause; return; }
    ask $'\n Test another DNS server (address, or Enter to go back) > '
    [[ -n "$REPLY" ]] && { dns_check "$REPLY"; pause; }
}

menu_test() {
    title "Service test"
    test_all || { pause; return; }
    ask $'\n Move the "direct" services off WARP? [y/N] '
    [[ "$REPLY" == [yY] ]] && test_all apply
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
        item 1 "Services"
        item 2 "Own domains"
        item 3 "Test services (direct vs WARP)"
        item 4 "Gemini check / find a working WARP"
        item 5 "DNS check (which servers answer for Gemini)"
        item 6 "WARP accounts"
        item 7 "Client traffic"
        item 8 "Presets"
        item 9 "Restart / re-apply"
        item u "Uninstall"
        item 0 "Exit"
        ask $'\n > '; choice="$REPLY"
        case "$choice" in
            1) menu_services ;;
            2) menu_domains ;;
            3) menu_test ;;
            4) menu_gemini ;;
            5) menu_dns ;;
            6) menu_accounts ;;
            7) menu_clients ;;
            8) menu_preset ;;
            9) engine_apply; pause ;;
            u) ask ' Type UNINSTALL to remove everything: '
               [[ "$REPLY" == UNINSTALL ]] && { uninstall_all; exit 0; } ;;
            0|q) exit 0 ;;
        esac
    done
}
