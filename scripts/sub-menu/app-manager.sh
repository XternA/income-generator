#!/bin/sh

[ -n "$__APP_MANAGER_CACHED" ] && return
__APP_MANAGER_CACHED=1

. scripts/util/app-import-reader.sh
. scripts/validators/app-credentials.sh
. scripts/core/containers.sh
. scripts/runtime/guard/guard.sh
. scripts/proxy/proxy-exit-probe.sh
. scripts/proxy/proxy-caps.sh
. scripts/proxy/proxy-lifecycle.sh
. scripts/validators/app-validator.sh
unset _proxy_lifecycle_held

LOADED_ENV_FILES="
$SYSTEM_ENV_FILES
--env-file $ENV_DEPLOY_FILE
"

BASE_APP_COMPOSE_FILES="
-f $COMPOSE_DIR/compose.unlimited.yml
-f $COMPOSE_DIR/compose.hosting.yml
-f $COMPOSE_DIR/compose.local.yml
-f $COMPOSE_DIR/compose.single.yml
-f $COMPOSE_DIR/compose.service.yml
"

guard_bulk_start() {
    if [ "$(guard_mode)" != on ]; then
        _myst=$("$CONTAINER_ALIAS" ps -aq -f 'label=project=standard' -f 'label=com.docker.compose.service=mysterium') || return 1
        if [ -n "$_myst" ]; then
            printf "Mysterium requires network isolation. Enable it with 'igm guard enable'.\n" >&2
            return 1
        fi
    fi
    guard_ensure_ready
}

refresh_guard_compose() {
    case "$(guard_mode 2>/dev/null)" in
        on) GUARD_COMPOSE_FILE="-f $COMPOSE_DIR/compose.guard.yml" ;;
        *)  GUARD_COMPOSE_FILE="" ;;
    esac
    APP_COMPOSE_FILES="
$GUARD_COMPOSE_FILE
$BASE_APP_COMPOSE_FILES"
}

refresh_guard_compose

load_app_service_data() {
    app_data=$(extract_app_data .service_enabled .is_enabled)
    has_apps_services=$(echo "$app_data" | awk '{if ($2 == "true" || $3 == "true") {print "true"; exit}}')
}

print_total_apps_info() {
    printf "Total Available:\n ${GREEN}Applications: ${RED}${TOTAL_APPS}${NC} | ${YELLOW}Services: ${RED}${TOTAL_SERVICES}${NC}\n\n"
}

display_install_info() {
    display_banner

    is_reinstall_state="$1"

    install_type="installed"
    [ "$is_reinstall_state" = "redeploy" ] && install_type="redeployed"

    if [ "$is_reinstall_state" = "redeploy" ]; then
        if [ -f "$ENV_DEPLOY_FILE.save" ]; then
            app_data=$(jq -r "$(CORE_selection_filter "$ENV_DEPLOY_FILE.save") | .[] | \"\(.name) \(.service_enabled) \(.is_enabled)\"" "$JSON_FILE" 2>/dev/null)
            has_apps_services=$(echo "$app_data" | awk '{if ($2 == "true" || $3 == "true") {print "true"; exit}}')
        else
            app_data=""
            has_apps_services=""
        fi
    else
        load_app_service_data
        print_total_apps_info
    fi

    if [ -z "$has_apps_services" ]; then
        can_install="false"

        if [ "$is_reinstall_state" = "redeploy" ]; then
            printf "No save state to redeploy from.\nInstall normally to save state first.\n"
        else
            printf "No applications/services currently selected to ${install_type}.\n"
        fi
    else
        printf "The following applications will be ${install_type}.\n\n"

        display_app_table "$app_data" install
        can_install="true"
    fi

    printf "\nOption:\n"
    if [ "$is_reinstall_state" != "redeploy" ]; then
        printf "  ${GREEN}a${NC} = ${GREEN}select applications${NC}\n"
        printf "  ${YELLOW}s${NC} = ${YELLOW}select services${NC}\n"
    else
        if [ "$can_install" = "true" ]; then
            printf "  ${RED}c${NC} = ${RED}clear redeploy state${NC}\n"
        fi
    fi

    if [ "$can_install" = "false" ]; then
        if [ "$is_reinstall_state" = "redeploy" ]; then
            printf "\nPress Enter to quit. "
        else
            printf "\nSelect an option or press Enter to return: "
        fi
    else
        printf "\nDo you want to proceed? (Y/N): "
    fi
    read -r input
}

validate_mysterium_deploy() {
    if [ -z "$GUARD_COMPOSE_FILE" ]; then
        printf "Mysterium requires network isolation. Enable it with 'igm guard enable'.\n" >&2
        return 1
    fi
}

deploy_selected_apps() {
    refresh_guard_compose
    set -- $LOADED_ENV_FILES --profile ENABLED $GUARD_COMPOSE_FILE $compose_files
    _services=$($CONTAINER_COMPOSE "$@" config --services) || return 1
    if printf '%s\n' "$_services" | grep -Fxq "$_guard_myst_service"; then
        validate_mysterium_deploy || return 1
    fi
    if ! guard_ensure_ready; then
        printf "Network isolation could not be applied. Run 'igm guard status' for details.\n" >&2
        return 1
    fi
    validate_app_predeploy "$_services" || return 1

    printf "Pulling latest image...\n\n"
    $CONTAINER_COMPOSE "$@" pull || return 1
    echo
    $CONTAINER_ALIAS container prune -f --filter "label=$IGM_PROJECT_LABEL" --filter 'label!=role=infra'
    sleep 1.5
    display_banner
    printf '%s\n\n' "$install_type"
    if [ "$is_selective" = true ]; then
        ensure_enabled_apps_data_dirs
    else
        ensure_all_apps_data_dirs
    fi
    $CONTAINER_COMPOSE "$@" up --force-recreate -d || return 1
}

deploy_app_watchtower() {
    if [ -n "$(CORE_has_containers proxy)" ]; then
        run_watchtower deploy
    else
        run_watchtower install "$(guard_mode)"
    fi
}

install_applications() {
    while true; do
        display_banner
        [ ! "$HAS_CONTAINER_RUNTIME" ] && print_no_runtime && return

        if [ "$1" = "quick_menu" ]; then
            printf "How would you like to install?\n\n"
            exit_option="0. Exit"
        else
            exit_option="0. Return to Main Menu"
        fi
        is_selective=false
        compose_files=

        options="(1-4)"

        echo "1. Selective applications"
        echo "2. All applications available"
        echo "3. Only VPS/Hosting applications"
        echo "4. All service applications"
        echo "$exit_option"

        printf "\nSelect an option $options: "; read -r option
        case "$option" in
            1)
                while true; do
                    display_install_info

                    case "$input" in
                        "")
                            break
                            ;;
                        [Yy])
                            if [ "$can_install" = "true" ]; then
                                install_type="Installing selective applications..."
                                compose_files=$BASE_APP_COMPOSE_FILES
                                is_selective=true
                                break
                            fi
                            printf "\nInvalid option.\n\nPress Enter to continue..."; read -r input
                            ;;
                        [Nn])
                            if [ "$can_install" = "true" ]; then
                                compose_files=""
                                break
                            fi
                            printf "\nInvalid option.\n\nPress Enter to continue..."; read -r input
                            ;;
                        a)
                            $APP_SELECTION
                            ;;
                        s)
                            $APP_SELECTION service
                            ;;
                        *)
                            printf "\nInvalid option.\n\nPress Enter to continue..."; read -r input
                            ;;
                    esac
                done
                ;;
            2)
                install_type="Installing all applications..."
                compose_files=$BASE_APP_COMPOSE_FILES
                ;;
            3)
                install_type="Installing only applications supporting VPS/Hosting..."
                compose_files="-f $COMPOSE_DIR/compose.unlimited.yml -f $COMPOSE_DIR/compose.hosting.yml"
                ;;
            4)
                install_type="Installing all available services application..."
                compose_files="-f $COMPOSE_DIR/compose.service.yml"
                ;;
            0)
                break
                ;;
            *)
                printf "\nInvalid option. Please select a valid option $options.\n"
                printf "\nPress Enter to continue..."; read -r input
                ;;
        esac

        [ -z "$compose_files" ] && continue

        display_banner
        if [ ! -s "$ENV_FILE" ]; then
            printf "No configuration for applications found. Configure app credentials first.\n"
            printf "Running setup configuration now...\n\n"
            sleep 0.6
            $APP_CONFIG
            return
        fi

        if (
            if [ "$is_selective" = false ]; then
                for _app in $(jq -r '.[].name' "$JSON_FILE" 2>/dev/null); do
                    export "$_app=ENABLED"
                    export "${_app}_SERVICE=ENABLED"
                done
            fi
            deploy_selected_apps
        ); then
            $APP_SELECTION --save > /dev/null 2>&1
            deploy_app_watchtower || printf 'Could not deploy the application updater.\n' >&2
        fi

        printf "\nPress Enter to continue..."; read -r input
    done
}

reinstall_applications() {
    [ ! "$HAS_CONTAINER_RUNTIME" ] && print_no_runtime && return

    while true; do
        display_install_info redeploy

        case "$can_install" in
            false) break ;;
        esac

        case "$input" in
            "")
                break
                ;;
            [Yy])
                display_banner
                if (
                    if [ -f "$ENV_DEPLOY_FILE.save" ]; then
                        while IFS='=' read -r _k _v; do
                            case "$_k" in
                                "" | *[!A-Za-z0-9_]*) continue ;;
                            esac
                            case "$_v" in
                                ENABLED | DISABLED) export "$_k=$_v" ;;
                            esac
                        done < "$ENV_DEPLOY_FILE.save"
                    fi
                    install_type="Redeploying last application install state..."
                    compose_files=$BASE_APP_COMPOSE_FILES
                    is_selective=false
                    deploy_selected_apps
                ); then
                    deploy_app_watchtower || printf 'Could not deploy the application updater.\n' >&2
                fi

                printf "\nPress Enter to continue..."; read -r input
                break
                ;;
            [Nn])
                break
                ;;
            c)
                rm -f "$ENV_DEPLOY_FILE.save"
                printf "\nRedeploy save state has been cleared.\n"
                printf "\nPress Enter to continue..."; read -r input
                ;;
            *)
                printf "\nInvalid option.\n\nPress Enter to continue..."; read -r input
                ;;
        esac
    done
}

start_standard_apps() {
    guard_bulk_start || return 1
    repair_redacted_containers || return 1
    _ids=$(CORE_standard_application_ids -a) || return 1
    [ -n "$_ids" ] || return 0
    guard_with_start_network "$_ids" $CONTAINER_COMPOSE $LOADED_ENV_FILES --profile ENABLED --profile DISABLED $APP_COMPOSE_FILES start
}

start_applications() {
    display_banner
    [ ! "$HAS_CONTAINER_RUNTIME" ] && print_no_runtime && return
    refresh_guard_compose

    has_apps=$(CORE_standard_application_ids -a) || return 1
    if [ -z "$has_apps" ]; then
        printf "No installed applications to start.\n"
        printf "\nPress Enter to continue..."; read -r _
        return
    fi

    printf "Starting applications...\n\n"
    if ! proxy_lifecycle_run start_standard_apps; then
        printf "Could not start applications. Check network isolation and container state.\n"
        printf "Run 'igm guard status' for details.\n"
        printf "\nPress Enter to continue..."; read -r _
        return 1
    fi

    guard_gate_containers || true
    run_watchtower start "$(guard_mode)" || return 1
    printf "\nAll installed applications started.\n"
    printf "\nPress Enter to continue..."; read -r _
}

start_applications_noninteractive() {
    [ ! "$HAS_CONTAINER_RUNTIME" ] && return 1
    refresh_guard_compose

    has_apps=$(CORE_standard_application_ids -a) || return 1
    [ -z "$has_apps" ] && return 0

    proxy_lifecycle_run start_standard_apps || return 1
    guard_gate_containers || return 1
    run_watchtower start "$(guard_mode)"
}

valid_container_id() {
    case "$1" in *[!0-9a-f]*) return 1 ;; esac
    [ "${#1}" -eq 64 ]
}

app_start_binding() {
    _fmt='{{.Id}} {{.Name}} {{with index .Config.Labels "project"}}{{.}}{{else}}-{{end}} {{with index .Config.Labels "role"}}{{.}}{{else}}app{{end}} {{with index .Config.Labels "com.docker.compose.project"}}{{.}}{{else}}-{{end}} {{.HostConfig.NetworkMode}}'
    _info=$("$CONTAINER_ALIAS" inspect -f "$_fmt" "$1") || return 1
    IFS=' ' read -r _id _name _project _role _compose _net <<EOF
$_info
EOF
    valid_container_id "$_id" && [ -n "$_net" ] || return 1
    if [ "$_project" != proxy ]; then
        case "$_net" in container:*) return 1 ;; esac
        printf '%s\n' "$_id"
        return
    fi
    _set=${_compose#proxy-app-}
    [ "$_compose" = "proxy-app-$_set" ] || return 1
    proxy_valid_set "$_set" || return 1
    _tunnel=tun2socks-$_set
    if [ "$_name" = "/$_tunnel" ]; then
        [ "$_role" = infra ] || return 1
        _owner_mode=$_net
        _owner=$_id
    else
        [ "$_role" = app ] || return 1
        _info=$("$CONTAINER_ALIAS" inspect -f "$_fmt" "$_tunnel") || return 1
        _owner=${_info%% *}
        _owner_mode=${_info##* }
        valid_container_id "$_owner" && [ "$_info" = "$_owner /$_tunnel proxy infra $_compose $_owner_mode" ] || return 1
        case "$_net" in "container:$_owner"|"container:$_tunnel") ;; *) return 1 ;; esac
    fi
    case "$_owner_mode" in bridge|"${IGM_GUARD_BRIDGE:-}") ;; *) return 1 ;; esac
    printf '%s %s %s\n' "$_id" "$_tunnel" "$_owner"
}

start_application() {
    repair_redacted_container "$1" || return 1
    proxy_lifecycle_run _start_application "$1"
}

verify_app_start() {
    if ! guard_ensure_ready; then
        printf "Network isolation could not be applied. Refusing to start ${RED}%s${NC}.\n" "$1"
        return 1
    fi
    _target=$1
    _expected=${2:-}
    _binding=$(app_start_binding "$_target") || { printf 'Cannot verify network ownership for %s.\n' "$_target" >&2; return 1; }
    [ -z "$_expected" ] || [ "$_binding" = "$_expected" ] || return 1
    _probe=${3:-}
    set -- $_binding
    if [ "$#" = 3 ]; then
        if proxy_caps_blocked "${2#tun2socks-}"; then
            printf 'Proxy set %s has reached its traffic cap; not starting %s.\n' "${2#tun2socks-}" "$_target"
            return 1
        fi
        if [ "$1" != "$3" ]; then
            proxy_guard_secure_owner "$3" || return 1
            _snapshot=$(_proxy_probe_snapshot "$2") || return 1
            [ "${_snapshot%% *}" = "$3" ] || return 1
            if [ -n "$_expected" ] && [ "$_probe" != probe ]; then
                case "|$_exit_proofs|" in *"|$_snapshot|"*) ;; *) return 1 ;; esac
            else
                proxy_exit_probe "$2" && [ "$(_proxy_probe_snapshot "$2")" = "$_snapshot" ] || return 1
            fi
        fi
    fi
}

_start_application() {
    [ ! "$HAS_CONTAINER_RUNTIME" ] && print_no_runtime && return
    verify_app_start "$@" || return 1
    set -- $_binding
    if [ "$#" = 3 ] && [ "$1" = "$3" ]; then
        proxy_guard_prepare_owner "$3" || return 1
    fi
    if [ "$#" = 1 ]; then
        result=$(guard_with_start_network "$1" CORE_start_container "$1")
    else
        result=$(CORE_start_container "$1")
    fi && [ "$result" = "$1" ] || {
        printf 'Failed to start application %s\n%s\n' "$_target" "$result" >&2
        return 1
    }
    if [ "$#" = 3 ] && [ "$1" = "$3" ]; then
        proxy_guard_secure_owner "$3" || return 1
    fi
    guard_gate_containers || true
    printf "Starting application ${RED}%s${NC}\n" "$_target"
}

stop_applications() {
    display_banner
    [ ! "$HAS_CONTAINER_RUNTIME" ] && print_no_runtime && return

    has_running=$(CORE_standard_application_ids) || return 1
    if [ -z "$has_running" ]; then
        printf "No running applications to stop.\n"
        printf "\nPress Enter to continue..."; read -r _
        return
    fi

    printf "Stopping applications...\n\n"
    $CONTAINER_COMPOSE $LOADED_ENV_FILES --profile ENABLED --profile DISABLED $APP_COMPOSE_FILES stop || return 1
    if [ -z "$(CORE_has_containers proxy)" ]; then
        run_watchtower stop "$(guard_mode)" || return 1
    fi
    printf "\nAll running applications stopped.\n"
    printf "\nPress Enter to continue..."; read -r _
}

stop_application() {
    proxy_lifecycle_run _stop_application "$@"
}

_stop_application() {
    [ ! "$HAS_CONTAINER_RUNTIME" ] && print_no_runtime && return
    result="$(CORE_stop_container "$1")"
    if [ "$result" = "$1" ]; then
        printf "Stopping application ${RED}$1${NC}\n"
    else
        printf "Failed to stop application ${RED}$1${NC}\n$result\n"
    fi
}

restart_application() {
    restart_application_group "$1"
}

restart_proxy_app() {
    verify_app_start "$1" "$2" probe || return 1
    _exit_proofs=${_snapshot:-}
    _id=${2%% *}
    result=$(CORE_stop_container "$_id") && [ "$result" = "$_id" ] || {
        printf 'Failed to stop application %s\n%s\n' "$1" "$result" >&2
        return 1
    }
    _start_application "$1" "$2" || return 1
    set -- $2
    [ "$1" != "$3" ] || proxy_wait_tunnel "$3"
}

remove_applications() {
    display_banner
    [ ! "$HAS_CONTAINER_RUNTIME" ] && print_no_runtime && return

    has_apps=$(CORE_standard_application_ids -a) || return 1
    if [ -z "$has_apps" ]; then
        printf "No installed applications to remove.\n"
        printf "\nPress Enter to continue..."; read -r _
        return
    fi

    printf "Stopping and removing applications and volumes...\n\n"
    $CONTAINER_COMPOSE $LOADED_ENV_FILES --profile ENABLED --profile DISABLED $APP_COMPOSE_FILES down -v || return 1
    echo

    if [ -n "$(CORE_has_containers proxy)" ]; then
        run_watchtower deploy || return 1
    else
        run_watchtower remove "$(guard_mode)" || return 1
    fi

    $CONTAINER_ALIAS container prune -f --filter "label=$IGM_PROJECT_LABEL" --filter 'label!=role=infra'
    printf "\nAll installed applications and volumes removed.\n"
    printf "\nPress Enter to continue..."; read -r _
}

remove_application() {
    proxy_lifecycle_run _remove_application "$@"
}

_remove_application() {
    [ ! "$HAS_CONTAINER_RUNTIME" ] && print_no_runtime && return
    result="$(CORE_remove_container "$1")"
    if [ "$result" = "$1" ]; then
        printf "Removing application ${RED}$1${NC}\n"
        run_watchtower sync # Remove if no apps remain
    else
        printf "Failed to remove application ${RED}$1${NC}\n$result\n"
    fi
}

container_is_redacted() {
    _log_config=$("$CONTAINER_ALIAS" inspect -f '{{json .HostConfig.LogConfig.Config}}' "$1" 2>/dev/null) || return 1
    case "$_log_config" in *'<redacted>'*) return 0 ;; *) return 1 ;; esac
}

repair_redacted_container() {
    _running=$("$CONTAINER_ALIAS" inspect -f '{{.State.Running}}' "$1" 2>/dev/null) || return 0
    [ "$_running" = false ] || return 0
    container_is_redacted "$1" || return 0
    _id=$("$CONTAINER_ALIAS" inspect -f '{{.Id}}' "$1" 2>/dev/null) || return 1
    _name=$("$CONTAINER_ALIAS" inspect -f '{{.Name}}' "$_id" 2>/dev/null) || return 1
    _name=${_name#/}
    _project=$("$CONTAINER_ALIAS" inspect -f '{{index .Config.Labels "com.docker.compose.project"}}' "$_id" 2>/dev/null) || return 1
    _workdir=$("$CONTAINER_ALIAS" inspect -f '{{index .Config.Labels "com.docker.compose.project.working_dir"}}' "$_id" 2>/dev/null) || return 1
    _files=$("$CONTAINER_ALIAS" inspect -f '{{index .Config.Labels "com.docker.compose.project.config_files"}}' "$_id" 2>/dev/null) || return 1
    _envfiles=$("$CONTAINER_ALIAS" inspect -f '{{index .Config.Labels "com.docker.compose.project.environment_file"}}' "$_id" 2>/dev/null) || return 1
    _service=$("$CONTAINER_ALIAS" inspect -f '{{index .Config.Labels "com.docker.compose.service"}}' "$_id" 2>/dev/null) || return 1
    if [ -z "$_project" ] || [ -z "$_service" ] || [ -z "$_files" ]; then
        printf 'Cannot repair application %s automatically; reinstall it.\n' "$_name" >&2
        return 1
    fi
    set -- -p "$_project"
    [ -z "$_workdir" ] || set -- "$@" --project-directory "$_workdir"
    _old_ifs=$IFS
    IFS=,
    set -f
    for _file in $_files; do
        [ -f "$_file" ] && set -- "$@" -f "$_file"
    done
    for _file in $_envfiles; do
        [ -f "$_file" ] && set -- "$@" --env-file "$_file"
    done
    set +f
    IFS=$_old_ifs
    if ! $CONTAINER_COMPOSE "$@" --profile '*' up --no-start --no-deps --force-recreate "$_service" >/dev/null; then
        printf 'Could not repair application %s automatically; reinstall it.\n' "$_name" >&2
        return 1
    fi
}

repair_redacted_containers() {
    _ids=$(CORE_standard_application_ids -a) || return 1
    for _id in $_ids; do
        repair_redacted_container "$_id" || return 1
    done
}

ensure_tun2socks_for_apps() {
    _owners=
    _start_plan=
    _exit_proofs=
    for _target in "$@"; do
        repair_redacted_container "$_target" || return 1
        _binding=$(app_start_binding "$_target") || { printf 'Cannot verify network ownership for %s.\n' "$_target" >&2; return 1; }
        set -- $_binding
        if [ "$#" = 3 ]; then
            case " $_owners " in *" $2:$3 "*) ;; *) _owners="$_owners $2:$3" ;; esac
            [ "$1" != "$3" ] || continue
        elif [ "${_proxy_only:-0}" = 1 ]; then
            return 1
        fi
        _start_plan="$_start_plan
$_target $_binding"
    done
    for _pair in $_owners; do
        _tunnel=${_pair%:*}; _owner=${_pair#*:}
        _expected="$_owner $_tunnel $_owner"
        proxy_lifecycle_run _start_application "$_tunnel" "$_expected" && proxy_wait_tunnel "$_tunnel" || return 1
        _snapshot=$(_proxy_probe_snapshot "$_tunnel") && [ "${_snapshot%% *}" = "$_owner" ] || return 1
        proxy_exit_probe "$_tunnel" && [ "$(_proxy_probe_snapshot "$_tunnel")" = "$_snapshot" ] || return 1
        _exit_proofs="$_exit_proofs|$_snapshot"
    done
}

start_verified_apps() {
    ensure_tun2socks_for_apps "$@" || return 1
    while IFS=' ' read -r _name _binding; do
        [ -n "$_name" ] || continue
        proxy_lifecycle_run _start_application "$_name" "$_binding" </dev/null || return 1
    done <<EOF
$_start_plan
EOF
}

start_proxy_applications() {
    proxy_lifecycle_run _start_proxy_applications "$@"
}

_start_proxy_applications() {
    [ ! "$HAS_CONTAINER_RUNTIME" ] && print_no_runtime && return
    all_proxy=$("$CONTAINER_ALIAS" ps -a --format '{{.Names}}' -f 'label=project=proxy') || return 1
    [ -n "$all_proxy" ] || return 0
    _proxy_only=1 start_verified_apps $all_proxy
}

stop_proxy_applications() {
    proxy_lifecycle_run _stop_proxy_applications "$@"
}

_stop_proxy_applications() {
    [ ! "$HAS_CONTAINER_RUNTIME" ] && print_no_runtime && return
    proxy_names=$($CONTAINER_ALIAS ps --format "{{.Names}}" -f "label=project=proxy")
    for c in $proxy_names; do stop_application "$c"; done
}

remove_proxy_applications() {
    proxy_lifecycle_run _remove_proxy_applications "$@"
}

_remove_proxy_applications() {
    [ ! "$HAS_CONTAINER_RUNTIME" ] && print_no_runtime && return
    proxy_names=$($CONTAINER_ALIAS ps -a --format "{{.Names}}" -f "label=project=proxy")
    for c in $proxy_names; do remove_application "$c"; done
}

start_application_group() {
    proxy_lifecycle_run _start_application_group "$@"
}

_start_application_group() {
    [ ! "$HAS_CONTAINER_RUNTIME" ] && print_no_runtime && return
    expand_mode=
    names=
    for arg in "$@"; do
        case "$arg" in
            --all)   expand_mode=all ;;
            --proxy) expand_mode=proxy ;;
            *)       names="$names $arg" ;;
        esac
    done
    to_start=$(CORE_expand_containers_by_base "$expand_mode" $names) || return 1
    if [ "$expand_mode" = proxy ]; then
        _proxy_only=1 start_verified_apps $to_start || return 1
    else
        start_verified_apps $to_start || return 1
    fi
    for n in $CORE_UNMATCHED_PROXY; do
        printf "No proxy variants of ${RED}%s${NC} found.\n" "$n"
    done
}

stop_application_group() {
    proxy_lifecycle_run _stop_application_group "$@"
}

_stop_application_group() {
    [ ! "$HAS_CONTAINER_RUNTIME" ] && print_no_runtime && return
    expand_mode=
    names=
    for arg in "$@"; do
        case "$arg" in
            --all)   expand_mode=all ;;
            --proxy) expand_mode=proxy ;;
            *)       names="$names $arg" ;;
        esac
    done
    to_stop=$(CORE_expand_containers_by_base "$expand_mode" $names) || return 1
    for n in $to_stop; do stop_application "$n"; done
    for n in $CORE_UNMATCHED_PROXY; do
        printf "No proxy variants of ${RED}%s${NC} found.\n" "$n"
    done
}

restart_ordinary_batch() {
    guard_ensure_ready || return 1
    _ids=
    for _pair do _ids="$_ids ${_pair##*:}"; done
    guard_with_start_network "$_ids" restart_prepared_batch "$@"
}

restart_prepared_batch() {
    _pids=
    for _pair do
        (
            _name=${_pair%:*}; _id=${_pair##*:}
            result=$(CORE_restart_container "$_id") && [ "$result" = "$_id" ] || {
                printf 'Failed to restart application %s\n%s\n' "$_name" "$result" >&2
                exit 1
            }
            printf "Application ${RED}%s${NC} restarted successfully.\n" "$_name"
        ) &
        _pids="$_pids $!"
    done
    _rc=0
    for _pid in $_pids; do wait "$_pid" || _rc=1; done
    return "$_rc"
}

restart_application_group() {
    proxy_lifecycle_run _restart_application_group "$@"
}

_restart_application_group() {
    [ ! "$HAS_CONTAINER_RUNTIME" ] && print_no_runtime && return
    expand_mode=
    names=
    for arg in "$@"; do
        case "$arg" in
            --all)   expand_mode=all ;;
            --proxy) expand_mode=proxy ;;
            *)       names="$names $arg" ;;
        esac
    done
    to_restart=$(CORE_expand_containers_by_base "$expand_mode" $names) || return 1
    no_match_names=$CORE_UNMATCHED_PROXY

    case "$OS" in
        Linux)  cores=$(nproc 2>/dev/null || echo 1) ;;
        Darwin) cores=$(sysctl -n hw.physicalcpu 2>/dev/null || echo 1) ;;
        *)      cores=1 ;;
    esac
    batch_size=$((cores / 2))
    [ "$batch_size" -lt 1 ] && batch_size=1
    [ "$batch_size" -gt 3 ] && batch_size=3
    batch_delay=1
    [ "$batch_size" -eq 1 ] && batch_delay=0

    case "$expand_mode" in
        all)
            [ -n "$to_restart" ] && printf "Restarting all available${YELLOW}%s${NC} applications...\n\n" "$names"
            ;;
        proxy)
            [ -n "$to_restart" ] && printf "Restarting all proxy variants of${YELLOW}%s${NC}...\n\n" "$names"
            ;;
    esac

    _tunnels= _members= _ordinary=
    for name in $to_restart; do
        _binding=$(app_start_binding "$name") || { printf 'Cannot verify network ownership for %s.\n' "$name" >&2; return 1; }
        set -- $_binding
        if [ "$#" = 1 ]; then
            [ "$expand_mode" != proxy ] || return 1
            _ordinary="$_ordinary $name:$1"
        elif [ "$1" = "$3" ]; then
            _tunnels="$_tunnels
$name $_binding"
        else
            _members="$_members
$name $_binding"
        fi
    done
    while IFS=' ' read -r name _binding; do
        [ -n "$name" ] || continue
        restart_proxy_app "$name" "$_binding" </dev/null || return 1
    done <<EOF
$_tunnels
$_members
EOF

    set -- $_ordinary
    while [ "$#" -gt 0 ]; do
        batch= count=0
        while [ "$#" -gt 0 ] && [ "$count" -lt "$batch_size" ]; do
            batch="$batch $1"; shift
            count=$((count + 1))
        done
        restart_ordinary_batch $batch || return 1
        [ "$#" -eq 0 ] || [ "$batch_delay" -eq 0 ] || sleep "$batch_delay"
    done

    for name in $no_match_names; do
        printf "No proxy variants of ${RED}%s${NC} found.\n" "$name"
    done
}

show_application_log() {
    [ ! "$HAS_CONTAINER_RUNTIME" ] && print_no_runtime && return

    clear_screen
    CORE_get_container_logs "$1"
    printf "\nPress Enter to continue..."; read -r _
}

igm_cleanup() {
    clean_all=false
    cli_mode=false

    for arg in "$@"; do
        case "$arg" in
            --all|all) clean_all=true ;;
            --cli) cli_mode=true ;;
        esac
    done

    printf "Cleaning up IGM resources...\n\n"
    if [ "$cli_mode" = true ]; then        
        if [ "$clean_all" = true ]; then
            printf "${RED}Mode: ${YELLOW}Deep cleanup\n  - Remove stopped applications and images${NC}\n\n"
        else
            printf "${RED}Mode: ${YELLOW}Light cleanup\n  - Remove stopped applications, keep images${NC}\n\n"
        fi
    fi

    if [ "$clean_all" = true ]; then
        if ! igm_images=$($CONTAINER_COMPOSE $LOADED_ENV_FILES --profile '*' $APP_COMPOSE_FILES \
            -f "$COMPOSE_DIR/compose.proxy.yml" -f "$COMPOSE_DIR/compose.yml" config --images); then
            printf 'Could not render IGM images; cleanup cancelled.\n' >&2
            return 1
        fi
        printf "${BLUE}[1/4] Removing stopped/orphaned applications${NC}\n"
    else
        printf "${BLUE}[1/3] Removing stopped/orphaned applications${NC}\n"
    fi
    $CONTAINER_ALIAS container prune -f --filter "label=$IGM_PROJECT_LABEL"
    printf "\n"

    if [ "$clean_all" = true ]; then
        printf "${BLUE}[2/4] Removing unused application images${NC}\n"

        while IFS= read -r img; do
            [ -n "$img" ] || continue
            "$CONTAINER_ALIAS" rmi -- "$img" 2>/dev/null || true
        done <<EOF
$igm_images
EOF
        printf "\n"
    fi

    if [ "$clean_all" = true ]; then
        printf "${BLUE}[3/4] Removing unused volumes${NC}\n"
    else
        printf "${BLUE}[2/3] Removing unused volumes${NC}\n"
    fi
    $CONTAINER_ALIAS volume prune -f --filter "label=$IGM_PROJECT_LABEL"
    printf "\n"

    if [ "$clean_all" = true ]; then
        printf "${BLUE}[4/4] Removing unused networks${NC}\n"
    else
        printf "${BLUE}[3/3] Removing unused networks${NC}\n"
    fi
    $CONTAINER_ALIAS network prune -f --filter "label=$IGM_PROJECT_LABEL"

    printf "\n${GREEN}Cleanup completed.${NC}\n"
    printf "\nPress Enter to continue..."; read -r _
}

show_applications() {
    display_banner --noline

    if [ -z "$HAS_CONTAINER_RUNTIME" ]; then
        echo
        print_no_runtime
        return
    fi


    proxy_number="${2:-}"

    show_apps() {
        container_type="$1"
        should_group="$2"

        case "$container_type" in
            proxy*) app_type_name="Proxy" ;;
            *) app_type_name="Standard" ;;
        esac

        print_table_output() {
            table="$1"
            app_type_name="$2"
            index="$3"
            line_count="$4"

            count=$((line_count - 1))
            if [ "$index" ]; then
                printf "\n${GREEN}[ ${YELLOW}%s Applications ${NC}| ${RED}%s ${GREEN}]${NC} (%s containers)\n\n" "$app_type_name" "$index" "$count"
            else
                printf "\n${GREEN}[ ${YELLOW}%s Applications ${GREEN}]${NC} (%s containers)\n\n" "$app_type_name" "$count"
            fi
            printf '%s\n' "$table" | sed 's/[0-9][0-9]*\.[0-9][0-9]*\.[0-9][0-9]*\.[0-9][0-9]*://g; s/\[::\]://g; s/\([0-9][0-9]*\)->[0-9][0-9]*/\1/g; s/\([0-9][0-9]*\/[a-z][a-z]*\), \1/\1/g'
        }

        if [ "$should_group" = "group" ]; then
            CORE_show_proxy_groups
            return
        else
            if [ -n "$proxy_number" ] && [ "$proxy_number" != "group" ]; then
                filter_label="label=com.docker.compose.project=${container_type}-app-${proxy_number}"
            else
                filter_label="label=project=${container_type}"
            fi
            table=$(CORE_get_container_table "$filter_label")

            line_count=$(CORE_count_table_rows "$table")
            if [ "$line_count" -le 1 ]; then
                return 1
            fi

            print_table_output "$table" "$app_type_name" "" "$line_count"
            return 0
        fi
    }

    case "$1" in
        ""|"group")
            if [ "$1" = "group" ]; then
                __showed=
                show_apps standard && __showed=1
                show_apps proxy group && __showed=1
                [ -z "$__showed" ] && printf "\nNo applications installed.\n"
            else
                CORE_show_all_containers || printf "\nNo applications installed.\n"
            fi
            ;;
        proxy)
            if [ "$proxy_number" = "group" ]; then
                show_apps proxy group
            else
                show_apps proxy
            fi || {
                if [ -n "$proxy_number" ] && [ "$proxy_number" != "group" ]; then
                    printf "\nNo proxy set ${RED}%s${NC} applications installed.\n" "$proxy_number"
                else
                    printf "\nNo proxy applications installed.\n"
                fi
            }
            ;;
        app)
            show_apps standard || printf "\nNo applications installed.\n"
            ;;
        *)
            printf "\nigm: '$1' is not a valid command. See 'igm help'.\n"
            ;;
    esac
    printf "\nPress Enter to continue..."; read -r _
}

# Resolve catalogue aliases to Compose service names.
resolve_app_service() {
    _lookup=$(printf '%s' "$1" | tr 'a-z' 'A-Z')
    _alias_name="$(extract_app_data_fields_only "$_lookup" ".alias")"
    if [ -z "$_alias_name" ] || [ "$_alias_name" = "null" ]; then
        printf '%s' "$_lookup" | tr 'A-Z' 'a-z'
    else
        printf '%s' "$_alias_name" | tr 'A-Z' 'a-z'
    fi
}

ensure_enabled_apps_data_dirs() {
    for _app in $(jq -r '.[] | select(.is_enabled == true) | .name' "$JSON_FILE" 2>/dev/null); do
        CORE_ensure_data_dir "$(resolve_app_service "$_app")"
    done
}

ensure_all_apps_data_dirs() {
    for _app in $(jq -r '.[].name' "$JSON_FILE" 2>/dev/null); do
        CORE_ensure_data_dir "$(resolve_app_service "$_app")"
    done
}

sync_installed_app_watchtower() {
    run_watchtower sync || {
        printf 'Automatic update setup failed. %s may already be running.\n' "$1" >&2
        return 1
    }
}

install_single_application() {
    display_banner
    [ ! "$HAS_CONTAINER_RUNTIME" ] && print_no_runtime && return

    app_data=$(extract_all_app_data ".service_enabled != null" ".is_enabled != null")
    total_apps=$(($TOTAL_APPS + $TOTAL_SERVICES))

    while :; do
        display_banner
        printf "Select an application to install.\n\n"
        display_app_table "$app_data" "install"
        printf "\nEnter number to install (0 to cancel): "; read -r user_input

        if [ -z "$user_input" ] || [ "$user_input" = "0" ]; then
            return
        fi

        if ! [ "$user_input" -ge 1 ] 2>/dev/null || ! [ "$user_input" -le "$total_apps" ] 2>/dev/null; then
            printf "\nInvalid input. Enter number between 1 and $total_apps.\n\nPress enter to continue... "; read -r _
            continue
        fi

        selected_app=$(printf '%s\n' "$app_data" | awk -v n="$user_input" 'BEGIN { c = 1 }
        {
            if ($3 == "true") { if (c == n) { print $1":app"; exit }; c++ }
            if ($2 == "true") { if (c == n) { print $1":service"; exit }; c++ }
        }')
        app_name=${selected_app%:*}
        app_type=${selected_app##*:}

        validated=false
        if ! validate_app_credentials "$app_name" > /dev/null; then
            if sh scripts/app-config.sh --config "$app_name"; then
                display_banner
                unfilled_fields=$(validate_app_credentials "$app_name" --list)
                if [ -n "$unfilled_fields" ]; then
                    printf "${RED}Ensure all fields are filled in and try again.${NC}\n"
                    printf "${RED}Required fields still missing:${NC}\n\n"
                    for field in $unfilled_fields; do
                        printf "  ${YELLOW}- $field${NC}\n"
                    done
                    printf "\nUnable to proceed with installation.\n"
                    printf "\nPress Enter to continue..."; read -r _
                    continue
                fi
                validated=true
            fi
            display_banner --noline
        else
            validated=true
        fi

        type_display="App"
        [ "$app_type" = "service" ] && type_display="Service"

        printf "\n${GREEN}Ready to install:${NC}\n"
        printf "  ${YELLOW}$app_name${NC} ($type_display)\n"
        if [ "$validated" = true ]; then
            printf "\nOption:\n  ${RED}e${NC} = ${RED}edit credentials${NC}\n"
        fi
        printf "\nProceed with installation? (Y/N): "; read -r user_input

        case "$user_input" in
            e)
                if [ "$validated" = true ]; then
                    sh scripts/app-config.sh --config "$app_name"
                    continue
                fi
                ;;
            [Yy]*)
                display_banner
                printf "${GREEN}Installing $app_name ($type_display)...${NC}\n\n"

                selected_app=$(resolve_app_service "$app_name")
                [ "$app_type" = "service" ] && selected_app="${selected_app}-pot"

                refresh_guard_compose
                if [ "$app_name" = MYSTERIUM ] && ! validate_mysterium_deploy; then
                    printf "\nPress Enter to continue..."; read -r _
                    continue
                fi
                if ! guard_ensure_ready; then
                    printf "\nNetwork isolation could not be applied. Aborting install.\n"
                    printf "Run 'igm guard status' for details.\n"
                    printf "\nPress Enter to continue..."; read -r _
                    continue
                fi

                CORE_ensure_data_dir "$selected_app"

                _install_ok=1
                $CONTAINER_COMPOSE $SYSTEM_ENV_FILES --env-file "$ENV_FILE" $APP_COMPOSE_FILES pull "$selected_app" || _install_ok=0
                echo
                if [ "$_install_ok" = 1 ] && ! validate_app_predeploy "$selected_app"; then
                    _install_ok=0
                fi
                if [ "$_install_ok" = 1 ]; then
                    $CONTAINER_COMPOSE $SYSTEM_ENV_FILES --env-file "$ENV_FILE" $APP_COMPOSE_FILES up --force-recreate -d "$selected_app" || _install_ok=0
                fi

                if [ "$_install_ok" = 1 ]; then
                    if ! sync_installed_app_watchtower "$app_name"; then
                        printf "\nPress Enter to continue..."; read -r _
                        return 1
                    fi

                    printf "\n${GREEN}✓ $app_name installed successfully!${NC}\n"
                    printf "\nInstall another application? (Y/N): "; read -r user_input
                    case "$user_input" in
                        [Yy]*) continue ;;
                        *) break ;;
                    esac
                else
                    printf "\n${RED}✗ Installation failed.${NC}\n\nPress Enter to continue..."; read -r _
                    continue
                fi
                ;;
        esac
    done
}

install_target_service() {
    case "$1" in
        *_SERVICE) printf '%s-pot' "$(resolve_app_service "${1%_SERVICE}")" ;;
        *) resolve_app_service "$1" ;;
    esac
}

install_app_noninteractive() {
    app_name="$1"
    [ -z "$app_name" ] && { echo "usage: install <APP_NAME>" >&2; return 2; }
    [ ! "$HAS_CONTAINER_RUNTIME" ] && { echo "no container runtime available" >&2; return 3; }

    app_name=$(printf '%s' "$app_name" | tr 'a-z' 'A-Z')
    _install_target="$app_name"

    refresh_guard_compose
    if [ "$_install_target" = MYSTERIUM ] && ! validate_mysterium_deploy; then
        return 6
    fi
    if ! guard_ensure_ready; then
        echo "network isolation could not be applied" >&2
        return 6
    fi

    if ! validate_app_credentials "$app_name" > /dev/null; then
        missing=$(validate_app_credentials "$app_name" --list)
        echo "missing required credentials: $missing" >&2
        return 4
    fi

    selected_app=$(install_target_service "$_install_target")
    if ! validate_app_predeploy "$selected_app"; then
        return 5
    fi
    CORE_ensure_data_dir "$selected_app"
    if [ "${IGM_SKIP_PULL:-0}" != "1" ]; then
        $CONTAINER_COMPOSE $SYSTEM_ENV_FILES --env-file "$ENV_FILE" $APP_COMPOSE_FILES pull "$selected_app" || return 5
    fi
    $CONTAINER_COMPOSE $SYSTEM_ENV_FILES --env-file "$ENV_FILE" $APP_COMPOSE_FILES up --force-recreate -d "$selected_app" || return 5
    guard_gate_containers || return 5

    sync_installed_app_watchtower "$_install_target" || return 7
    return 0
}

uninstall_app_noninteractive() {
    app_name="$1"
    [ -z "$app_name" ] && { echo "usage: uninstall <APP_NAME>" >&2; return 2; }
    [ ! "$HAS_CONTAINER_RUNTIME" ] && { echo "no container runtime available" >&2; return 3; }

    _uninstall_target=$(printf '%s' "$app_name" | tr 'a-z' 'A-Z')
    selected_app=$(install_target_service "$_uninstall_target")
    id=$(CORE_standard_application_ids -a -f "label=com.docker.compose.service=$selected_app") || return 5
    if ! valid_container_id "$id"; then
        printf 'Expected one managed container for service %s.\n' "$selected_app" >&2
        return 5
    fi
    result=$(CORE_remove_container "$id") && [ "$result" = "$id" ] || { echo "$result" >&2; return 5; }
    run_watchtower sync
    return 0
}

limit_noninteractive() {
    tier="$1"
    case "$tier" in
        base|min|low|mid|max) ;;
        *) echo "invalid tier: $tier (use base/min/low/mid/max)" >&2; return 2 ;;
    esac
    sh scripts/set-limit.sh "$tier" || return 3
}
