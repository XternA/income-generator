#!/bin/sh

if [ "${1:-}" = proxy ]; then
    case "${2:-}" in
        test) shift 2; exec sh scripts/proxy/proxy-preflight.sh "$@" ;;
        caps|route) shift; exec sh scripts/proxy/proxy-control.sh "$@" ;;
    esac
fi

if [ "${1:-}" = update ] && [ "${2:-}" != --force ]; then
    shift
    sh scripts/check-tool-update.sh --update "$@"
    _urc=$?
    if [ "$_urc" -eq 0 ]; then
        . scripts/shared-component.sh
        $APP_SELECTION --import
    fi
    exit "$_urc"
fi

. scripts/banner.sh
. scripts/shared-component.sh
. scripts/core/system.sh
. scripts/core/resources.sh
. scripts/init.sh

. scripts/editor.sh
. scripts/arch-image-tag.sh
. scripts/arch-platform-runtime.sh
. scripts/sub-menu/app-manager.sh
. scripts/runtime/container-config.sh
. scripts/runtime/guard/guard-lock.sh
. scripts/runtime/runtime-manager.sh

get_stats() {
    CORE_read_resource_limit
    current_limit="$CORE_RESOURCE_LIMIT"

    if [ "$current_limit" != "$__CACHED_LIMIT" ] || [ -z "$STATS" ]; then
        LIMIT_TYPE="$current_limit"
        . scripts/limits.sh
        __CACHED_LIMIT="$current_limit"
    fi
}

stats() {
    printf "%s\n\n" "$SYS_INFO"
    printf "$STATS\n"
    printf "${GREEN}------------------------------------------${NC}\n\n"
}

option_2() {
    options="(1-5)"
    
    while true; do
        display_banner

        echo "1. Set up configuration"
        echo "2. View config file"
        echo "3. Edit config file"
        echo "4. Enable or disable applications"
        echo "5. Backup & restore config"
        echo "0. Return to Main Menu"
        echo
        printf "Select an option $options: "; read -r option

        case $option in
            1)
                display_banner
                printf "Setting up application configuration...\n\n"
                $APP_CONFIG
                ;;
            2)
                display_banner
                $VIEW_CONFIG
                ;;
            3)
                display_banner
                get_editor_description
                printf "\nPress Enter to continue..."; read -r input
                run_editor $ENV_FILE
                ;;
            4)
                $APP_SELECTION
                ;;
            5)
                $BACKUP_RESTORE
                ;;
            0)
                break  # Return to the main menu
                ;;
            *)
                printf "\nInvalid option. Please select a valid option $options.\n"
                printf "\nPress Enter to continue..."; read -r input
                ;;
        esac
    done
}

option_8() {
    if [ "$1" = "quick_menu" ]; then
        return_option="0. Exit"
    else
        return_option="0. Return to Main Menu"
    fi

    options="(1-5)"
    while true; do
        display_banner    
        printf "Pick a new resource limit utilization based\non the current hardware limits.\n\n"
        printf "$STATS\n\n"
        echo "1. BASE   -->   350MB RAM"
        echo "2. MIN    -->   12.5% Total RAM"
        echo "3. LOW    -->   18.75% Total RAM"
        echo "4. MID    -->   25% Total RAM"
        echo "5. MAX    -->   50% Total RAM"
        echo "$return_option"
        printf "\nSelect an option $options: "; read -r option

        case $option in
            1|2|3|4|5)
                limit_type=""
                case $option in
                    1) limit_type="base" ;;
                    2) limit_type="min" ;;
                    3) limit_type="low" ;;
                    4) limit_type="mid" ;;
                    5) limit_type="max" ;;
                esac
                echo
                $SET_LIMIT "$limit_type"
                get_stats
                printf "\nResource limit applied, live and active.\n"
                ;;
            0)
                break ;; # Return to the main menu
            *)
                printf "\nInvalid option. Please select a valid option $options.\n" ;;
        esac
        printf "\nPress Enter to continue..."; read -r _
    done
}

run_updater() {
    display_banner
    _urc=0
    case "$1" in
        --force)
            $UPDATE_CHECKER --force; _urc=$?
            $APP_SELECTION --import
            ;;
        *)
            case "${IGM_UPDATE_BIN:-}" in
                /*) "$IGM_UPDATE_BIN" update; _urc=$? ;;
                *)
                    $UPDATE_CHECKER --update; _urc=$?
                    $APP_SELECTION --import
                    ;;
            esac
            unset NEW_UPDATE
            ;;
    esac
    printf "\nPress Enter to continue..."; read -r _
    return $_urc
}

manage_tool() {
    while true; do
        options="(1-7)"
        display_banner
        echo "1. Backup & restore config"
        echo "2. Manage application state"
        echo "3. Reset resource limit"
        echo "4. Reset all back to default"
        echo "5. Check and get update"
        echo "6. Change editor tool"
        echo "7. Network Isolation"
        echo "0. Return to Main Menu"
        printf "\nSelect an option $options: "; read -r option

        case $option in
            1)
                $BACKUP_RESTORE
                ;;
            2)
                options="(1-2)"

                while true; do
                    display_banner
                    printf "Re-enable, restore saved application state.\n\n"
                    echo "1. Re-enable all applications"
                    echo "2. Restore from saved application state"
                    echo "0. Return to Main Menu"
                    printf "\nSelect an option $options: "; read -r choice

                    case $choice in
                        1)
                            $APP_SELECTION --default
                            printf "\nAll applications have been re-enabled.\n"
                            printf "\nPress Enter to continue..."; read -r input
                            ;;
                        2)
                            $APP_SELECTION --restore
                            printf "\nPress Enter to continue..."; read -r input
                            ;;
                        0)
                            break
                            ;;
                        *)
                            printf "\nInvalid option. Please select a valid option $options.\n"
                            printf "\nPress Enter to continue..."; read -r input
                            ;;
                    esac
                done
                ;;
            3)
                echo
                $SET_LIMIT low
                CORE_persist_limits
                get_stats
                printf "\nPress Enter to continue..."; read -r input
                ;;
            4)
                while true; do
                    display_banner
                    printf "${RED}WARNING!${NC}\n\nAbout to reset everything back to default.\n"
                    printf "This will remove all configured credentials as well.\n"
                    printf "Disabled apps will be re-enabled for deployment again.\n"

                    printf "\nDo you want to backup credentials first? (Y/N): "; read -r yn
                    case $yn in
                        [Yy]*)
                            $BACKUP_RESTORE
                            $APP_SELECTION --backup
                            break
                            ;;
                        [Nn]*)
                            break
                            ;;
                        *)
                            printf "\nPlease input yes (Y/y) or no (N/n).\n"
                            ;;
                    esac
                    printf "\nPress Enter to continue..."; read -r input
                done

                display_banner
                rm -rf "$ENV_FILE" "$VAULT_FILE" "$VAULT_FILE.key" "$ENV_SYSTEM_FILE" "${ENV_DEPLOY_FILE}.save" "$ENV_DEPLOY_PROXY_FILE" "$ENV_IMAGE_TAG_FILE" "$ENV_PLATFORM_OVERRIDE_FILE"
                
                sh scripts/init.sh > /dev/null 2>&1
                get_stats
                $APP_SELECTION --default
                run_arch_image_tag
                run_platform_override

                printf "All settings have been reset. Please run ${PINK}Setup Configuration${NC} again.\n"
                printf "Resource limits will need to be re-applied if previously set.\n"
                printf "Settings for Income Generator Proxy are left alone.\n"
                printf "\nWhat settings can be restored?\n"
                printf "  - Application credentials if previously backed up.\n"
                printf "  - State of applications that's been ${GREEN}enabled${NC}/${RED}disabled${NC} for use.\n"
                printf "\nPress Enter to continue..."; read -r _
                ;;
            5)
                run_updater
                ;;
            6)
                display_banner
                set_editor
                ;;
            7) guard_menu ;;
            0)
                break  # Return to the main menu
                ;;
            *)
                printf "\nInvalid option. Please select a valid option $options.\n"
                printf "\nPress Enter to continue..."; read -r input
                ;;
        esac
    done
}

tool_reset() {
    while true; do
        display_banner
        printf "Do you want to reset IGM system settings? (Y/N): "; read -r yn
        case $yn in
            [Yy]*)
                display_banner
                rm -rf .env.system
                echo "IGM system setting has been reset."
                printf "\nPress Enter to continue..."; read -r input
                break
                ;;
            ''|[Nn]*)
                break
                ;;
            *)
                printf "\nPlease input yes (Y/y) or no (N/n).\n"
                printf "\nPress Enter to continue..."; read -r input
                ;;
        esac
    done
}

guard_menu() {
    while true; do
        display_banner
        guard_status
        echo
        echo "1. Enable isolation"
        echo "2. Disable isolation"
        echo "0. Return to Manage Tool"
        printf "\nSelect an option (0-2): "; read -r _guard_choice
        case "$_guard_choice" in
            1) guard_locked guard_enable >/dev/null 2>&1 && printf "\nIsolation enabled.\n" || printf "\nCould not enable isolation. Run igm guard on for diagnostics.\n" ;;
            2) guard_locked guard_disable >/dev/null 2>&1 && printf "\nIsolation disabled.\n" || printf "\nCould not disable isolation. Run igm guard off for diagnostics.\n" ;;
            0) break ;;
            *) printf "\nInvalid option.\n" ;;
        esac
        printf "\nPress Enter to continue..."; read -r _
    done
}

main_menu() {
    NEW_UPDATE=$($UPDATE_CHECKER)

    while true; do
        options="(1-9)"
        display_banner --noline
        stats
        [ -n "$NEW_UPDATE" ] && printf "$NEW_UPDATE\n"

        echo "1. Install & Run Applications"
        echo "2. Setup Configuration"
        echo "3. Start Applications"
        echo "4. Stop Applications"
        echo "5. Remove Applications"
        echo "6. Show Installed Applications"
        echo "7. Manage Runtime"
        echo "8. Change Resource Limits"
        echo "9. Manage Tool"
        echo "0. Quit"
        printf "\nSelect an option $options: "; read -r choice

        case $choice in
            0) display_banner; echo "Quitting..."; sleep 0.62; clear_screen; break ;;
            1) install_applications ;;
            2) option_2 ;;
            3) start_applications ;;
            4) stop_applications ;;
            5) remove_applications ;;
            6) show_applications group ;;
            7) runtime_menu ;;
            8) option_8 ;;
            9) manage_tool ;;
            *)
                printf "\nInvalid option. Please select a valid option $options.\n"
                printf "\nPress Enter to continue..."; read -r input
                ;;
        esac
    done
}


SYS_INFO="Hostname:         $CORE_HOSTNAME
Platform:         $CORE_OS_DISPLAY ($CORE_OS_ID)
Distro Ver:       ${CORE_OS_CODENAME:+$CORE_OS_CODENAME }$CORE_OS_DISTRO_VERSION
Architecture:     $CORE_OS_ARCH ($CORE_DOCKER_DISPLAY_ARCH)"
__CACHED_LIMIT=""
get_stats

trap '$POST_OPS; clear_screen; exit 0' INT TERM HUP
if ! CORE_require_unlocked_vault $DECRYPT_CRED; then
    trap - INT TERM HUP
    exit 1
fi

case "$1" in
    -h|--help|help)
        display_banner
        . scripts/help.sh
        ;;
    -v|--version|version)
        . scripts/core/version.sh
        CORE_get_current_version
        printf "version: %s\n" "${CORE_CURRENT_VERSION:-unknown}"
        ;;
    "")
        $APP_SELECTION --import
        main_menu
        ;;
    tool)
        if [ "$2" = "reset" ]; then
            tool_reset
            clear_screen
        fi
        ;;
    proxy)
        shift
        . scripts/proxy/proxy-menu.sh
        _proxy_rc=$?
        if [ "${1:-}" = install ] && [ "$_proxy_rc" -ne 0 ]; then
            $POST_OPS
            exit "$_proxy_rc"
        fi
        clear_screen
        ;;
    guard)
        shift
        case "${1:-status}" in
            status) guard_status ;;
            json) guard_status_json ;;
            check) guard_check ;;
            probe) guard_probe_json ;;
            on|enable) guard_locked guard_enable ;;
            off|disable) guard_locked guard_disable ;;
            apply) guard_locked guard_apply_checked ;;
            version) printf '%s\n' "$IGM_GUARD_VERSION" ;;
            boot)
                guard_boot_prepare || exit 1
                start_applications_noninteractive || exit 1
                start_proxy_applications || exit 1
                exit 0
                ;;
            *)
                printf "usage: igm guard [status|on|off]\n" >&2
                exit 2
                ;;
        esac
        _guard_rc=$?
        $POST_OPS
        exit "$_guard_rc"
        ;;
    start)
        shift
        if [ "${1:-}" = "--proxy" ] && [ "$#" -eq 1 ]; then
            start_proxy_applications
            _start_rc=$?
        elif [ "$#" -gt 0 ]; then
            start_application_group "$@"
            _start_rc=$?
        else
            start_applications
            _start_rc=$?
            [ "$_start_rc" -ne 0 ] || clear_screen
        fi
        $POST_OPS
        exit "$_start_rc"
        ;;
    stop)
        shift
        if [ "${1:-}" = "--proxy" ] && [ "$#" -eq 1 ]; then
            stop_proxy_applications
        elif [ "$#" -gt 0 ]; then
            stop_application_group "$@"
        else
            stop_applications
            clear_screen
        fi
        ;;
    restart)
        shift
        restart_application_group "$@"
        _restart_rc=$?
        $POST_OPS
        exit "$_restart_rc"
        ;;
    remove)
        shift
        if [ "${1:-}" = "--proxy" ] && [ "$#" -eq 1 ]; then
            remove_proxy_applications
        elif [ "$#" -gt 0 ]; then
            for app in "$@"; do
                remove_application "$app"
            done
        else
            remove_applications
            clear_screen
        fi
        ;;
    logs)
        show_application_log "$2"
        clear_screen
        ;;
    show)
        show_applications "$2" "$3"
        clear_screen
        ;;
    deploy)
        $APP_SELECTION --import
        install_applications quick_menu
        clear_screen
        ;;
    install)
        if [ -n "$2" ]; then
            $APP_SELECTION --import
            install_app_noninteractive "$2"
        else
            install_single_application
        fi
        _install_rc=$?
        if [ "$_install_rc" -eq 0 ]; then
            clear_screen
        fi
        $POST_OPS
        exit "$_install_rc"
        ;;
    uninstall)
        if [ -n "$2" ]; then
            $APP_SELECTION --import
            uninstall_app_noninteractive "$2"
        fi
        clear_screen
        ;;
    redeploy)
        $APP_SELECTION --import
        reinstall_applications
        clear_screen
        ;;
    clean)
        display_banner
        igm_cleanup "$2" --cli
        clear_screen
        ;;
    app|service)
        $APP_SELECTION --import
        $APP_SELECTION "$1"
        clear_screen
        ;;
    setup)
        display_banner
        $APP_SELECTION --import
        $APP_CONFIG
        clear_screen
        ;;
    view)
        display_banner
        $VIEW_CONFIG
        clear_screen
        ;;
    edit)
        run_editor $ENV_FILE
        clear_screen
        ;;
    limit)
        if [ -n "$2" ]; then
            $APP_SELECTION --import
            limit_noninteractive "$2"
        else
            option_8 quick_menu
        fi
        clear_screen
        ;;
    editor)
        display_banner
        set_editor
        clear_screen
        ;;
    update)
        run_updater --force; _urc=$?
        clear_screen
        $POST_OPS
        exit $_urc
        ;;
    runtime)
        runtime_menu --cli
        clear_screen
        ;;
    ip)
        . scripts/ip/ip-score.sh
        clear_screen
        ;;
    wsl)
        case "${OS_IS_WSL}:$2" in
            true:mirror)
                sh scripts/runtime/wsl/wsl-networking.sh "$3"
                ;;
            true:*)
                display_banner
                . scripts/help/wsl-help.sh
                ;;
            *)
                echo "igm: '$1' is not a valid command. See 'igm help'."
                ;;
        esac
        ;;
    *)
        echo "igm: '$1' is not a valid command. See 'igm help'."
        ;;
esac
$POST_OPS
exit 0
