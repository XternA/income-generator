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

cached_image() {
    _actual=$("$CONTAINER_ALIAS" image inspect -f '{{.Os}}/{{.Architecture}}{{if .Variant}}/{{.Variant}}{{end}}' "$1" 2>/dev/null) || return 1
    case "$_actual" in "$2"|"$2"/*) return 0 ;; *) return 1 ;; esac
}

prepare_image() {
    _image=$(printf '%s\n' "$_config" | jq -ers --arg name "$1" '
        select(length == 1) | .[0].services[$name].image | strings | select(length > 0)') || return 1
    _platform=$(printf '%s\n' "$_config" | jq -er --arg name "$1" '.services[$name].platform // "" | strings') || return 1
    set -- "$_image"
    if [ -n "$_platform" ]; then
        set -- --platform "$_platform" "$_image"
    else
        _platform=$("$CONTAINER_ALIAS" version --format '{{.Server.Os}}/{{.Server.Arch}}') || return 1
    fi
    [ -n "$_platform" ] || return 1
    cached_image "$_image" "$_platform" && return 0
    _limit=$(command -v timeout || command -v gtimeout) || return 1
    "$_limit" -k 5 60 "$CONTAINER_ALIAS" pull "$@" >/dev/null || return 1
    cached_image "$_image" "$_platform"
}

recreate_watchtower() {
    if [ -n "$old_updater$old_guard" ]; then
        _config=$(watchtower_compose config --format json) || return 1
        for _service in $WATCHTOWER_SERVICES; do
            prepare_image "$_service" || return 1
        done
        handle_legacy rm -f || return 1
        set -- --pull never
    fi
    watchtower_compose up --force-recreate -d "$@" $WATCHTOWER_SERVICES
}

install_watchtower() {
    watchtower_compose pull $WATCHTOWER_SERVICES || return 1
    recreate_watchtower
}

sockguard_state() {
    _guard_config=$("$CONTAINER_ALIAS" inspect -f '{{json .Config}}' "$1") || return 1
    printf '%s\n' "$_guard_config" | jq -ers --arg image "$_guard_image" --arg prefix "$_grant_key=" \
        --arg redaction_key "SOCKGUARD_RESPONSE_REDACT_SENSITIVE_DATA=" \
        --arg redaction_value "SOCKGUARD_RESPONSE_REDACT_SENSITIVE_DATA=false" '
        select(length == 1) | .[0]
        | select(.Image | strings | length > 0)
        | (.Env | arrays | select(length > 0)) as $env
        | ($env | map(select(startswith($prefix)))) as $grants
        | select($grants | length <= 1)
        | ($env | map(select(startswith($redaction_key)))) as $redactions
        | select($redactions | length <= 1)
        | if .Image == $image and ($grants | length == 0) and $redactions == [$redaction_value] then "current" else "stale" end'
}

verify_sockguard_repair() {
    find_updater sockguard-igm && [ -n "$managed_id" ] && [ -z "$legacy_id" ] || return 1
    [ "$(sockguard_state "$managed_id")" = current ] || return 1
    _running=$("$CONTAINER_ALIAS" inspect -f '{{.State.Running}}' "$managed_id") || return 1
    [ "$_running" = true ]
}

watchtower_state() {
    _actual=$("$CONTAINER_ALIAS" inspect -f '{{json .Config.Cmd}}' "$updater_id") || return 1
    _desired=$(printf '%s\n' "$_config" | jq -ers --arg name "$WATCHTOWER_ALIAS" '
        select(length == 1) | .[0].services[$name].command | arrays') || return 1
    printf '%s\n' "$_actual" | jq -ers --argjson desired "$_desired" '
        select(length == 1) | if .[0] == $desired then "current" else "stale" end'
}

refresh_watchtower() {
    watchtower_compose up --force-recreate --no-deps -d --pull never "$WATCHTOWER_ALIAS" || return 1
    setup_watchtower on || return 1
    check_proxy || return 1
    _config=$(watchtower_compose config --format json) || return 1
    [ -n "$updater_id" ] && [ -z "$old_updater$old_guard" ] || return 1
    [ "$(watchtower_state)" = current ] || return 1
    [ "$("$CONTAINER_ALIAS" inspect -f '{{.State.Running}}' "$updater_id")" = true ]
}

ensure_sockguard() {
    [ "$WATCHTOWER_MODE" = on ] || return 0
    _grant_key=SOCKGUARD_REQUEST_BODY_CONTAINER_CREATE_ALLOWED_BIND_MOUNTS
    _config=$(watchtower_compose config --format json) || return 1
    _guard_image=$(printf '%s\n' "$_config" | jq -ers --arg key "$_grant_key" '
        select(length == 1) | .[0].services["sockguard-igm"]
        | select(.environment | objects | length > 0 and (has($key) | not))
        | .image | strings | select(length > 0)') || return 1
    _endpoint=$(printf '%s\n' "$_config" | jq -er '.services["watchtower-igm"].environment.DOCKER_HOST | strings | select(startswith("tcp://"))') || return 1
    _env=$("$CONTAINER_ALIAS" inspect -f '{{json .Config.Env}}' "$updater_id") || return 1
    _current=$(printf '%s\n' "$_env" | jq -ers '
        select(length == 1) | .[0] | arrays | map(select(startswith("DOCKER_HOST=")))
        | select(length == 1) | .[0] | ltrimstr("DOCKER_HOST=")') || return 1
    if [ "$1" = reconcile ] && [ "$_current" = unix:///var/run/docker.sock ]; then return 0; fi
    if [ "$_current" != "$_endpoint" ]; then
        echo 'Watchtower is not configured for the managed Sockguard endpoint.' >&2
        return 1
    fi
    if [ -n "$guard_id" ]; then
        _state=$(sockguard_state "$guard_id") || return 1
        if [ "$_state" = current ]; then
            [ "$1" = start ] && return 0
            _running=$("$CONTAINER_ALIAS" inspect -f '{{.State.Running}}' "$guard_id") || return 1
            [ "$_running" = true ] && return 0
            _running=$("$CONTAINER_ALIAS" inspect -f '{{.State.Running}}' "$updater_id") || return 1
            [ "$_running" = false ] && return 0
            echo 'Watchtower is running without Sockguard. Start the guarded updater.' >&2
            return 1
        fi
        if [ "$1" = reconcile ]; then
            prepare_image sockguard-igm || return 1
            _pair="$updater_id:$guard_id"
            setup_watchtower on || return 1
            [ "$updater_id:$guard_id" = "$_pair" ] && [ -z "$old_updater$old_guard" ] || return 1
            running_pair || return 1
            set -- --pull never
        else
            set --
        fi
        watchtower_compose up --force-recreate --no-deps -d "$@" sockguard-igm || return 1
    else
        watchtower_compose up --no-recreate --no-deps -d sockguard-igm || return 1
    fi

    verify_sockguard_repair || {
        echo 'Could not verify the running Sockguard image and bind policy.' >&2
        return 1
    }
}

running_pair() {
    for _id in "$updater_id" "$guard_id"; do
        _status=$("$CONTAINER_ALIAS" inspect -f '{{.State.Status}}' "$_id") || return 1
        case "$_status" in
            running) ;;
            created|paused|restarting|removing|exited|dead) return 2 ;;
            *) return 1 ;;
        esac
    done
    return 0
}

reconcile_watchtower() {
    [ -n "$updater_id" ] && [ -n "$guard_id" ] && [ -z "$old_updater$old_guard" ] || return 0
    running_pair || { [ "$?" = 2 ] && return 0; return 1; }
    check_proxy || return 1
    ensure_sockguard reconcile || return 1
    _state=$(watchtower_state) || return 1
    if [ "$_state" != current ]; then
        refresh_watchtower || {
            echo 'Could not refresh the application updater configuration.' >&2
            return 1
        }
    fi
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
        else
            ensure_sockguard sync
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
            ensure_sockguard start && watchtower_compose start $WATCHTOWER_SERVICES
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
    reconcile) reconcile_watchtower ;;
    sync) sync_watchtower_state ;;
    *) exit 1 ;;
esac
