#!/bin/sh

BANNER_MODE=proxy
. scripts/banner.sh
. scripts/proxy/proxy-uuid-generator.sh
. scripts/util/app-import-reader.sh
. scripts/proxy/proxy-app-limiter.sh
. scripts/proxy/proxy-port-mapping.sh
. scripts/runtime/guard/guard.sh
. scripts/proxy/proxy-exit-probe.sh
. scripts/proxy/proxy-caps.sh
. scripts/proxy/proxy-lifecycle.sh
unset _proxy_lifecycle_held
. scripts/validators/app-validator.sh
. scripts/proxy/proxy-caps-service.sh

PROXY_APP_NAME="tun2socks"
ENV_PROXY_FILE="$ROOT_DIR/.env.proxy"
TUNNEL_COMPOSE_FILE="$COMPOSE_DIR/compose.proxy.yml"

LOADED_ENV_FILES="
$SYSTEM_ENV_FILES
--env-file $ENV_DEPLOY_PROXY_FILE
--env-file $ENV_PROXY_FILE
"

COMPOSE_FILES="
-f $COMPOSE_DIR/compose.unlimited.yml
-f $COMPOSE_DIR/compose.hosting.yml
-f $COMPOSE_DIR/compose.local.yml
-f $COMPOSE_DIR/compose.single.yml
"

__cleanup_proxy_installation() {
    [ -n "$docker_bg_pid" ] && kill -TERM $docker_bg_pid 2>/dev/null && wait $docker_bg_pid 2>/dev/null

    printf "\n\n${YELLOW}Installation interrupted. Cleaning up...${NC}\n"

    # Restore all backup files
    for compose_file in $COMPOSE_FILES; do
        [ "$compose_file" != "-f" ] && [ -f "${compose_file}.bak" ] && mv "${compose_file}.bak" "$compose_file"
    done
    [ -f "${TUNNEL_COMPOSE_FILE}.bak" ] && mv "${TUNNEL_COMPOSE_FILE}.bak" "$TUNNEL_COMPOSE_FILE"
    [ -f "${ENV_FILE}.bak" ] && mv "${ENV_FILE}.bak" "$ENV_FILE"
    [ -f "$TMP_ENV_DEPLOY_PROXY_FILE" ] && mv "$TMP_ENV_DEPLOY_PROXY_FILE" "$ENV_DEPLOY_PROXY_FILE" 2>/dev/null

    # Collect all proxy container IDs
    all_containers=$($CONTAINER_ALIAS ps -a -q -f "label=project=proxy" | tr '\n' ' ')

    # Batch remove proxy containers and prune unused proxy resources
    if [ -n "$all_containers" ]; then
        $CONTAINER_ALIAS rm -f $all_containers > /dev/null 2>&1
        $CONTAINER_ALIAS volume prune -f --filter "label=$IGM_PROXY_PROJECT_LABEL" > /dev/null 2>&1
        $CONTAINER_ALIAS network prune -f --filter "label=$IGM_PROXY_PROJECT_LABEL" > /dev/null 2>&1
    fi

    temp_files="$ENV_PROXY_FILE ${TUNNEL_COMPOSE_FILE}.bk"
    for compose_file in $COMPOSE_FILES; do
        [ "$compose_file" != "-f" ] && temp_files="$temp_files ${compose_file}.bk"
    done
    rm -f $temp_files 2>/dev/null
    rm -rf $PROXY_FOLDER_ACTIVE

    printf "${GREEN}Cleanup complete.${NC}\n"
    sleep 3
    exit 130
}


retrieve_app_data() {
    APP_DATA=$(extract_app_data .alias .is_enabled .proxy_uuid) || return 1
    skipped_mysterium=false
    if [ "${1:-}" = install ]; then
        eligible=$(printf '%s\n' "$APP_DATA" | awk '$1 != "MYSTERIUM"') || return 1
        [ "$APP_DATA" = "$eligible" ] || skipped_mysterium=true
        APP_DATA=$eligible
    fi
}

__validate_limit_data_format() {
    [ -z "$limit_data" ] && return 0
    if ! echo "$limit_data" | head -n 1 | grep -Eq '^[A-Za-z][A-Za-z0-9_]*[[:space:]]+[^[:space:]]+$'; then
        printf "Internal error: limit_data format mismatch.\n" >&2
        return 1
    fi
}

has_installable_apps() {
    printf '%s\n%s\n' "$limit_data" "$APP_DATA" | awk -v count="$1" '
    NF == 2 { limits[$1] = $2; next }
    $3 == "true" {
        limit_val = limits[$1]
        if (limit_val == "" || limit_val == "-" || count <= limit_val+0) { found=1; exit }
    }
    END { exit !found }
    '
}

set_host_suffix() {
    local suffix="${1:-}"

    if grep -q "^DEVICE_ID=" "$ENV_SYSTEM_FILE"; then
        $SED_INPLACE "s/^DEVICE_ID=.*/DEVICE_ID=${HOSTNAME}${suffix}/" "$ENV_SYSTEM_FILE"
    else
        echo "DEVICE_ID=${HOSTNAME}${suffix}" >> "$ENV_SYSTEM_FILE"
    fi
}

ensure_proxy_app_data_dir() {
    _app_name="$1"
    _found=false
    for _cf in $COMPOSE_FILES; do
        [ "$_cf" = "-f" ] && continue
        if grep -Fqs "\$DATA_DIR/${_app_name}:" "$_cf"; then
            _found=true
            break
        fi
    done
    [ "$_found" = true ] || return 0
    _data_dir=$(awk -F= '$1=="DATA_DIR"{v=substr($0,index($0,"=")+1)} END{print v}' "$ENV_SYSTEM_FILE" 2>/dev/null)
    if [ -z "$_data_dir" ]; then
        if [ "$OS_IS_DARWIN" = "true" ]; then
            _data_dir="$HOME/.data"
        else
            _data_dir="/data"
        fi
    fi
    _data_dir="${_data_dir%/}"
    [ -n "$_data_dir" ] || _data_dir="/"
    [ -d "$_data_dir/$_app_name" ] && return 0
    mkdir -p "$_data_dir" && mkdir -m 777 "$_data_dir/$_app_name"
}

__wait_for_proxy_containers() {
    proxy_batch="$1"

    deployed_containers=$($CONTAINER_ALIAS ps -a -q -f "label=com.docker.compose.project=proxy-app-${proxy_batch}")
    [ -z "$deployed_containers" ] && return 0

    printf " ${YELLOW}→${NC} Waiting for containers to initialise..."
    max_wait=25
    elapsed=0

    while [ $elapsed -lt $max_wait ]; do
        statuses=$($CONTAINER_ALIAS inspect -f '{{.State.Status}}' $deployed_containers 2>/dev/null)
        all_running=true
        for status in $statuses; do
            [ "$status" != "running" ] && all_running=false && break
        done

        [ "$all_running" = "true" ] && printf " ${GREEN}ready (${elapsed}s)${NC}\n" && return 0

        sleep 2
        elapsed=$((elapsed + 2))
    done

    printf " ${YELLOW}continuing (${elapsed}s)${NC}\n"
    return 0
}

display_info() {
    display_banner
    type="$1"
    is_install="${2-true}"
    can_install="true"
    if [ "$skipped_mysterium" = true ]; then
        printf '%s\n' 'Skipping Mysterium for proxy deployment; its standalone node is unchanged.'
    fi

    can_install_app=$(printf '%s\n' "$APP_DATA" | awk '$3 == "true" { print "true"; exit }')

    if [ -z "$can_install_app" ]; then
        printf "No applications selected to install.\n"
        can_install="false"
    else
        printf "The following proxy applications will be $type.\n\n"
        printf "Total Proxies: ${RED}$ACTIVE_PROXIES${NC}\n\n"

        display_app_table "$APP_DATA" basic
    fi

    if [ "$is_install" = "true" ]; then
        printf "\nOption:\n"
        printf "  ${RED}a = select applications${NC}\n"
        printf "  ${YELLOW}l = set install limit${NC}\n"
    fi

    if [ "$can_install" = "false" ]; then
        printf "\nSelect applications or press Enter to return: "
    else
        printf "\nDo you want to proceed? (Y/N): "
    fi
    read -r input
}

display_proxy_info() {
    local proxy_url="$1"
    local protocol_name
    local protocol="${proxy_url%%://*}"
    local host_port="${proxy_url#*://}"
    host_port="${host_port#*@}"  # Remove credentials
    host_port="${host_port%%[/?]*}"  # Remove anything after port or ? (for Relay)

    case "$protocol" in
        http) protocol_name="HTTP" ;;
        socks5) protocol_name="Socks5" ;;
        socks4) protocol_name="Socks4" ;;
        ss) protocol_name="Shadowsocks" ;;
        relay) protocol_name="Relay" ;;
        *) protocol_name="Unknown" ;;
    esac

    printf "Proxy Address:  ${RED}$host_port${NC}\n"
    printf "Proxy Protocol: ${RED}$protocol_name${NC}\n"
}

update_app_uuid() {
    local app_name="$1"
    local index="$2"

    if [ "$proxy_uuid" != null ]; then
        proxy_file="$(get_proxy_file "$app_name")"
        uuid="$(awk "NR == $index { print; exit }" "$proxy_file")"

        id_name_type=$(echo "$proxy_uuid" | jq -r '.name_type')
        key_name="${app_name}_${id_name_type}"

        $SED_INPLACE "s/^${key_name}=[^ ]*/${key_name}=${uuid}/" "$ENV_FILE"
        export_active_uuid "$uuid" "$app_name"
    fi
}

install_proxy_instance() {
    proxy_lifecycle_run _install_proxy_instance "$@"
}

_install_proxy_instance() {
    __validate_limit_data_format || exit 1

    while true; do
        display_info installed

        case "$input" in
            "")
                [ "$can_install" = "false" ] && exit 0
                printf "\nInvalid option.\n\nPress Enter to continue..."; read -r input
                ;;
            a)
                $APP_SELECTION proxy proxy
                retrieve_app_data install || return 1
                ;;
            l)
                proxy_app_limiter
                ;;
            [Yy])
                if [ "$can_install" = "true" ]; then
                    generate_uuid_files
                    break
                fi
                printf "\nInvalid option.\n\nPress Enter to continue..."; read -r input
                ;;
            [Nn])
                if [ "$can_install" = "true" ]; then
                    clear_screen
                    exit 0
                fi
                printf "\nInvalid option.\n\nPress Enter to continue..."; read -r input
                ;;
            *)
                printf "\nInvalid option.\n\nPress Enter to continue..."; read -r input
                ;;
        esac
    done

    export MYSTERIUM=DISABLED

    guard_ensure_ready || return 1
    IGM_PROXY_NETWORK=$(proxy_guard_network) || return 1
    export IGM_PROXY_NETWORK

    (
        selected_apps=$(printf '%s\n' "$APP_DATA" | awk 'NF { print $1 }') || exit 1
        validate_app_predeploy "$selected_apps"
    ) || return 1

    > "$ENV_PROXY_FILE"

    for compose_file in $COMPOSE_FILES; do
        [ "$compose_file" = "-f" ] && continue
        [ -f "${compose_file}.bak" ] && mv "${compose_file}.bak" "$compose_file"
        cp "$compose_file" "${compose_file}.bak"
    done
    [ -f "${TUNNEL_COMPOSE_FILE}.bak" ] && mv "${TUNNEL_COMPOSE_FILE}.bak" "$TUNNEL_COMPOSE_FILE"
    cp "$TUNNEL_COMPOSE_FILE" "${TUNNEL_COMPOSE_FILE}.bak"
    [ -f "${ENV_FILE}.bak" ] && mv "${ENV_FILE}.bak" "$ENV_FILE"
    cp "$ENV_FILE" "${ENV_FILE}.bak"

    trap '__cleanup_proxy_installation' INT TERM HUP

    display_banner
    printf "Pulling latest image...\n\n"
    $CONTAINER_COMPOSE $LOADED_ENV_FILES --profile ENABLED $COMPOSE_FILES -f $TUNNEL_COMPOSE_FILE pull &
    docker_bg_pid=$!
    wait $docker_bg_pid
    docker_bg_pid=""
    sleep 1.5

    display_banner
    printf "Installing proxy applications...\n\n"
    printf "Total Proxies: ${RED}$ACTIVE_PROXIES${NC}\n\n"

    TMP_ENV_DEPLOY_PROXY_FILE="$ENV_DEPLOY_PROXY_FILE.bak"
    cp "$ENV_DEPLOY_PROXY_FILE" "$TMP_ENV_DEPLOY_PROXY_FILE"

    install_count=1
    proxy_entry_pointer=1
    install_failed=false
    while IFS= read -r proxy_url; do
        case "$proxy_url" in
            "") continue ;;
            "#"*)
                proxy_entry_pointer=$((proxy_entry_pointer + 1)) # Skip UUID entry position matching proxy entry.
                continue ;;
        esac

        if ! has_installable_apps "$install_count"; then
            break
        fi

        if proxy_caps_blocked "$install_count"; then
            printf 'Proxy set %s refused: traffic cap already reached.\n' "$install_count" >&2
            install_failed=true
            break
        fi

        printf "${GREEN}[ ${YELLOW}Installing Proxy Set ${RED}${install_count} ${GREEN}]${NC}\n"
        display_proxy_info "$proxy_url"
        echo "PROXY_URL=$proxy_url" > "$ENV_PROXY_FILE"

        echo "$APP_DATA" | (while read -r name alias is_enabled proxy_uuid; do
            app_limit=$(get_app_install_limit "$name")
            if [ "$app_limit" != "null" ] && [ "$install_count" -gt "$app_limit" ]; then
                tmp=$(mktemp)
                while IFS= read -r line; do
                    case $line in
                        "$name="ENABLED)  printf '%s=DISABLED\n' "$name" ;;
                        *) printf '%s\n' "$line" ;;
                    esac
                done < "$ENV_DEPLOY_PROXY_FILE" > "$tmp"
                mv "$tmp" "$ENV_DEPLOY_PROXY_FILE"
                continue
            fi

            if [ "$alias" = "null" ]; then
                app_name=$(printf '%s' "$name" | tr '[:upper:]' '[:lower:]')
            else
                app_name=$(printf '%s' "$alias" | tr '[:upper:]' '[:lower:]')
            fi
            new_app_name="${app_name}-${install_count}"
            printf " ${GREEN}->${NC} ${app_name}-${install_count}\n"

            for compose_file in $COMPOSE_FILES; do
                if [ "$compose_file" != "-f" ]; then
                    grep -q "$app_name" "$compose_file" || continue

                    # Move selected services into the tunnel namespace
                    if ! grep -q "${app_name}-[0-9]:" "$compose_file"; then
                        if ! grep -q "depends_on:" "$compose_file"; then
                            awk '/restart:/ {
                                print $0 "\n        depends_on:\n            '"${PROXY_APP_NAME}-${install_count}"':\n                condition: service_healthy"
                                next
                            } 1' "$compose_file" > tmp && mv tmp "$compose_file"
                        fi

                        awk '
                            BEGIN { skip_ports = 0 }

                            /^[[:space:]]*ports:/ { skip_ports = 1; next }
                            skip_ports && /^[[:space:]]*-/ { next }
                            skip_ports && !/^[[:space:]]*-/ { skip_ports = 0 }
                            /^[[:space:]]*dns:/ {
                                print "        cap_drop:"
                                print "            - NET_RAW"
                                print "            - NET_ADMIN"
                            }
                            { print }
                        ' "$compose_file" > tmp && mv tmp "$compose_file"
        
                        $SED -i \
                            -e "s/project=standard/project=proxy/" \
                            -e 's/^        restart:.*$/        restart: "no"/' \
                            -e "/^\([[:space:]]*\)- [0-9]\{1,3\}\(\.[0-9]\{1,3\}\)\{3\}$/d" \
                            -e "s/dns:/network_mode: \"container:${PROXY_APP_NAME}-${install_count}\"/" \
                            -e "/hostname:/d" \
                            -e "s/^\([[:space:]]*\)${app_name}\(-[0-9][0-9]*\)\?:[[:space:]]*/\1${new_app_name}:/" \
                            -e "s/container_name: ${app_name}\(-[0-9][0-9]*\)\?/container_name: ${new_app_name}/" \
                            -e "s/\(${PROXY_APP_NAME}-\)[0-9]*/\1${install_count}/g" \
                            -e "s#\(\$DATA_DIR/\)$app_name\(-[^:/]*\)\?:#\1$new_app_name:#" \
                            "$compose_file"
                    else
                        $SED -i \
                            -e "s/^\([[:space:]]*\)${app_name}\(-[0-9][0-9]*\)\?:[[:space:]]*/\1${new_app_name}:/" \
                            -e "s/container_name: ${app_name}\(-[0-9][0-9]*\)\?/container_name: ${new_app_name}/" \
                            -e "s/\(${PROXY_APP_NAME}-\)[0-9]*/\1${install_count}/g" \
                            -e "s#\(\$DATA_DIR/\)$app_name\(-[^:/]*\)\?:#\1$new_app_name:#" \
                            "$compose_file"
                    fi
                fi
            done

            ensure_proxy_app_data_dir "$new_app_name" || exit 1
            update_app_uuid "$name" "$proxy_entry_pointer"
        done; exit 0) || {
            install_failed=true
            break
        }

        new_proxy_name="$PROXY_APP_NAME-${install_count}"
        if grep -q "${PROXY_APP_NAME}-[0-9]*:" "$TUNNEL_COMPOSE_FILE"; then
            $SED_INPLACE "s/${PROXY_APP_NAME}-[0-9]*:/${new_proxy_name}:/" "$TUNNEL_COMPOSE_FILE"
            $SED_INPLACE "s/container_name: ${PROXY_APP_NAME}-[0-9]*/container_name: ${new_proxy_name}/" "$TUNNEL_COMPOSE_FILE"
        else
            $SED_INPLACE "s/${PROXY_APP_NAME}:/${new_proxy_name}:/" "$TUNNEL_COMPOSE_FILE"
            $SED_INPLACE "s/container_name: ${PROXY_APP_NAME}/container_name: ${new_proxy_name}/" "$TUNNEL_COMPOSE_FILE"
        fi

        sync_port_mapping "$install_count"

        echo
        set_host_suffix "-${install_count}"
        $CONTAINER_ALIAS container prune -f --filter "label=com.docker.compose.project=proxy-app-${install_count}" > /dev/null 2>&1
        $CONTAINER_COMPOSE -p proxy-app-${install_count} $LOADED_ENV_FILES --profile ENABLED -f $TUNNEL_COMPOSE_FILE up --force-recreate -d &
        docker_bg_pid=$!
        if ! wait "$docker_bg_pid"; then
            docker_bg_pid=""
            install_failed=true
            break
        fi
        docker_bg_pid=""

        if ! proxy_guard_secure_owner "$new_proxy_name"; then
            install_failed=true
            break
        fi
        if ! proxy_wait_tunnel "$new_proxy_name" || ! proxy_exit_probe "$new_proxy_name"; then
            printf 'Proxy set %s refused: tunnel health or exit check failed.\n' "$install_count" >&2
            install_failed=true
            break
        fi
        if proxy_caps_blocked "$install_count"; then
            printf 'Proxy set %s refused: traffic cap already reached.\n' "$install_count" >&2
            install_failed=true
            break
        fi

        IGM_PROXY_INDEX=$install_count $CONTAINER_COMPOSE -p proxy-app-${install_count} $LOADED_ENV_FILES --profile ENABLED -f $TUNNEL_COMPOSE_FILE $COMPOSE_FILES up -d &
        docker_bg_pid=$!
        if ! wait "$docker_bg_pid"; then
            docker_bg_pid=""
            install_failed=true
            break
        fi
        docker_bg_pid=""

        if [ "$ACTIVE_PROXIES" -gt 1 ] && [ "$install_count" -lt "$ACTIVE_PROXIES" ]; then
            __wait_for_proxy_containers "$install_count"
        fi

        install_count=$((install_count + 1))
        proxy_entry_pointer=$((proxy_entry_pointer + 1))
        echo
    done < "$PROXY_FILE"

    [ "$install_failed" = true ] || run_watchtower deploy
    set_host_suffix

    for compose_file in $COMPOSE_FILES; do
        if [ "$compose_file" != "-f" ]; then
            mv "${compose_file}.bak" "$compose_file"
            rm -f "${compose_file}.bk"
        fi
    done
    mv "$TMP_ENV_DEPLOY_PROXY_FILE" "$ENV_DEPLOY_PROXY_FILE"
    mv "${TUNNEL_COMPOSE_FILE}.bak" "$TUNNEL_COMPOSE_FILE"
    mv "${ENV_FILE}.bak" "$ENV_FILE"
    rm -f "${TUNNEL_COMPOSE_FILE}.bk" "$ENV_PROXY_FILE"

    trap - INT TERM HUP

    if [ "$install_failed" = true ]; then
        printf 'Proxy set %s failed to start.\n' "$install_count" >&2
        return 1
    fi

    echo "Proxy application install complete."
    printf "\nPress Enter to continue..."; read -r _
}

remove_proxy_instance() {
    proxy_lifecycle_run _remove_proxy_instance "$@"
}

_remove_proxy_instance() {
    _has_proxy=$($CONTAINER_ALIAS ps -a -q -f "label=project=proxy" | head -n 1)
    if [ -z "$_has_proxy" ]; then
        display_banner
        echo "No installed proxy applications."
        printf "\nPress Enter to continue..."; read -r input
        return
    fi

    while true; do
        display_info removed false

        case "$input" in
            [Yy])
                break
                ;;
            [Nn])
                clear_screen
                exit 0
                ;;
            *)
                printf "\nInvalid option.\n\nPress Enter to continue..."; read -r input
                ;;
        esac
    done

    display_banner
    echo "Removing proxy applications..."
    printf "\nTotal Proxies: ${RED}$ACTIVE_PROXIES${NC}\n\n"

    install_count=1
    while test "$install_count" -le "$ACTIVE_PROXIES"; do
        if ! has_installable_apps "$install_count"; then
            break
        fi

        printf "${GREEN}[ ${YELLOW}Removing Proxy Set ${RED}${install_count} ${GREEN}]${NC}\n"

        echo "$APP_DATA" | while read -r name alias is_enabled proxy_uuid; do
            app_limit=$(get_app_install_limit "$name")
            if [ "$app_limit" != "null" ] && [ "$install_count" -gt "$app_limit" ]; then
                continue # Skip because install count is greater than app limit
            fi

            if [ "$alias" = null ]; then
                app_name=$(printf '%s' "$name" | tr '[:upper:]' '[:lower:]')
            else
                app_name=$(printf '%s' "$alias" | tr '[:upper:]' '[:lower:]')
            fi
            app_name="${app_name}-${install_count}"
            printf " ${GREEN}->${NC} $app_name\n"
            $CONTAINER_ALIAS rm -f "$app_name" > /dev/null 2>&1
        done

        $CONTAINER_ALIAS rm -f ${PROXY_APP_NAME}-${install_count} > /dev/null 2>&1
        install_count=$((install_count + 1))
        echo
    done < "$PROXY_FILE"

    run_watchtower sync
    $CONTAINER_ALIAS volume prune -f --filter "label=$IGM_PROXY_PROJECT_LABEL" > /dev/null 2>&1
    strip_port_mapping
    rm -rf $PROXY_FOLDER_ACTIVE

    echo "Proxy application uninstall complete."
    printf "\nPress Enter to continue..."; read -r input
}

check_proxy_file() {
    if [ ! -e "$PROXY_FILE" ]; then
        printf "Proxy file doesn't exist.\nSetup proxy entries first.\n"
        printf "\nPress Enter to continue..."; read -r input
        exit 0
    elif [ ! -s "$PROXY_FILE" ]; then
        printf "Proxy file is empty. Add entries first.\n"
        printf "\nPress Enter to continue..."; read -r input
        exit 0
    fi

    if ! awk -v red="$RED" -v yellow="$YELLOW" -v reset="$NC" '
    /^[^#]/ {
        if ($0 !~ /^(socks5|socks4|http|ss|relay):\/\//) {
            printf "Found missing or invalid schema on line %s%d%s.\n", red, NR, reset
            print "Ensure proxy entries are correct."
            printf "\nSupported schema & format entry:\n"
            printf "\n  %ssocks5|socks4|http|shadowsocks|relay%s \n\n", yellow, reset
            printf "  %s->%s protocol://user:password@ip:port\n", red, reset
            printf "  %s->%s protocol://ip:port\n", red, reset
            exit 1
        }
    }
    ' "$PROXY_FILE"; then
        printf "\nPress Enter to continue..."; read -r input
        exit 1
    fi
}

display_banner
check_proxy_file
retrieve_app_data "$1" || exit 1

case "$1" in
    install) install_proxy_instance ;;
    remove) remove_proxy_instance ;;
esac
