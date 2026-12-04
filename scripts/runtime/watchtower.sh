#!/bin/sh

ROOT_DIR="${ROOT_DIR:-${IGM_ROOT:-$(CDPATH='' cd -- "$(dirname -- "$0")/../.." && pwd)}}"
WATCHTOWER_ALIAS="watchtower-igm"
WATCHTOWER_PROJECT="igm-watchtower"

full_id() {
    case "$1" in *[!0-9a-f]*) return 1 ;; esac
    [ "${#1}" -eq 64 ]
}

find_updater() {
    _row=$("$CONTAINER_ALIAS" ps -a --no-trunc -f "name=^/$1$" --format '{{.ID}}|{{.Label "com.docker.compose.project"}}|{{.Label "com.docker.compose.service"}}|{{.Label "com.docker.compose.project.config_files"}}') || return 1
    managed_id='' legacy_id=''
    [ -n "$_row" ] || return 0

    case "$_row" in *'
'*) return 1 ;; esac
    IFS='|' read -r managed_id _project _service _files <<EOF
$_row
EOF
    case "$_project" in ''|*[!a-z0-9_-]*) return 1 ;; esac
    full_id "$managed_id" && [ "$_service" = "$1" ] || return 1
    # Older app projects also deployed this service from our base manifest.
    case ",$_files," in
        *,"$WATCHTOWER_SOURCE",*) ;;
        *) return 1 ;;
    esac
    [ "$_project" = "$WATCHTOWER_PROJECT" ] || legacy_id=$managed_id
}

setup_watchtower() {
    if [ -z "${ENV_SYSTEM_FILE:-}" ] || [ -z "${CONTAINER_COMPOSE:-}" ]; then
        . "$ROOT_DIR/scripts/shared-component.sh"
        . "$ROOT_DIR/scripts/runtime/container-config.sh"
    fi
    _dir=$(CDPATH='' cd -- "${COMPOSE_DIR:-$ROOT_DIR/compose}" && pwd) || return 1
    WATCHTOWER_SOURCE="$_dir/compose.yml"
    WATCHTOWER_MODE=$1
    case "$1" in
        on) WATCHTOWER_SERVICES="sockguard-igm $WATCHTOWER_ALIAS" ;;
        off|legacy) WATCHTOWER_SERVICES="$WATCHTOWER_ALIAS" ;;
        *) return 1 ;;
    esac

    find_updater "$WATCHTOWER_ALIAS" || { echo "Cannot verify $WATCHTOWER_ALIAS ownership" >&2; return 1; }
    updater_id=$managed_id old_updater=$legacy_id
    find_updater sockguard-igm || { echo 'Cannot verify sockguard-igm ownership' >&2; return 1; }
    guard_id=$managed_id old_guard=$legacy_id
    rolling_restart=true
}

watchtower_compose() {
    if [ "$WATCHTOWER_MODE" != on ]; then
        set -- -f "${WATCHTOWER_SOURCE%/*}/compose.watchtower-raw.yml" "$@"
    fi
    IGM_WATCHTOWER_ROLLING_RESTART=$rolling_restart $CONTAINER_COMPOSE --env-file "$ENV_SYSTEM_FILE" -p "$WATCHTOWER_PROJECT" -f "$WATCHTOWER_SOURCE" "$@"
}

check_proxy() {
    proxy_ids=$("$CONTAINER_ALIAS" ps -aq -f 'label=project=proxy') || return 1
    [ -z "$proxy_ids" ] || rolling_restart=false
}

handle_legacy() {
    if [ -n "$old_updater" ]; then
        "$CONTAINER_ALIAS" "$@" "$old_updater" >/dev/null || return 1
    fi
    if [ -n "$old_guard" ]; then
        "$CONTAINER_ALIAS" "$@" "$old_guard" >/dev/null || return 1
        guard_id=
    fi
}

recreate_watchtower() {
    handle_legacy rm -f || return 1
    watchtower_compose up --force-recreate -d $WATCHTOWER_SERVICES
}

install_watchtower() {
    watchtower_compose pull $WATCHTOWER_SERVICES || return 1
    recreate_watchtower
}

remove_retired_network() {
    retired="${WATCHTOWER_PROJECT}_sockguard-igm"
    network_id=$("$CONTAINER_ALIAS" network ls --no-trunc -q -f "name=^$retired$") || return 1
    [ -n "$network_id" ] || return 0
    full_id "$network_id" || return 1
    owner=$("$CONTAINER_ALIAS" network inspect --format '{{index .Labels "com.docker.compose.project"}} {{index .Labels "com.docker.compose.network"}} {{len .Containers}}' "$network_id") || return 1
    [ "$owner" = "$WATCHTOWER_PROJECT sockguard-igm 0" ] || return 0
    "$CONTAINER_ALIAS" network rm "$network_id" >/dev/null
}

sync_watchtower_state() {
    . "$ROOT_DIR/scripts/core/containers.sh"
    app_ids=$(CORE_standard_application_ids -a) || return 1
    check_proxy || return 1
    if [ -n "$app_ids$proxy_ids" ]; then
        if [ -z "$updater_id" ] || [ -n "$old_updater$old_guard" ]; then
            recreate_watchtower
        fi
    elif [ -n "$updater_id" ]; then
        "$CONTAINER_ALIAS" rm -f "$updater_id" >/dev/null
    fi
}

setup_watchtower "${2:-}" || exit 1
case "$1" in
    interval)
        [ -n "$updater_id" ] || exit 0
        [ -z "$old_updater" ] || exit 1
        running=$("$CONTAINER_ALIAS" inspect -f '{{.State.Running}}' "$updater_id") || exit 1
        [ "$running" = true ] || exit 0
        args=$("$CONTAINER_ALIAS" inspect -f '{{json .Config.Cmd}}' "$updater_id") || exit 1
        printf '%s\n' "$args" | jq -er 'index("--interval") as $i | select($i != null) | .[$i + 1] | select(test("^[1-9][0-9]{0,8}$"))'
        ;;
    install) check_proxy && install_watchtower ;;
    deploy) rolling_restart=false; install_watchtower ;;
    start)
        if [ -z "$updater_id" ] || [ -n "$old_updater$old_guard" ]; then
            check_proxy || exit 1
            if [ -n "$proxy_ids" ]; then
                install_watchtower
            else
                recreate_watchtower
            fi
        else
            watchtower_compose start $WATCHTOWER_SERVICES
        fi
        ;;
    stop) handle_legacy stop && watchtower_compose stop $WATCHTOWER_SERVICES ;;
    remove) handle_legacy rm -f && watchtower_compose down -v ;;
    switch)
        check_proxy && recreate_watchtower || exit 1
        if [ "$WATCHTOWER_MODE" != on ] && [ -n "$guard_id" ]; then
            "$CONTAINER_ALIAS" rm -f "$guard_id" >/dev/null || exit 1
        fi
        remove_retired_network
        ;;
    sync) sync_watchtower_state ;;
    *) exit 1 ;;
esac
