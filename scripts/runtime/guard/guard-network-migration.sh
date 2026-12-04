#!/bin/sh

guard_container_networks() {
    "$CONTAINER_ALIAS" inspect -f '{{range $k,$v := .NetworkSettings.Networks}}{{$k}} {{end}}' "$1" 2>/dev/null
}

guard_container_mode() {
    "$CONTAINER_ALIAS" inspect -f '{{.HostConfig.NetworkMode}}' "$1" 2>/dev/null
}

guard_migrate_running() {
    _filter=${1:-label=project=standard}
    _target=$IGM_GUARD_BRIDGE
    _failed=0
    _ids=$("$CONTAINER_ALIAS" ps -q --filter "$_filter") || return 1
    for _id in $_ids; do
        _name=$("$CONTAINER_ALIAS" inspect -f '{{.Name}}' "$_id" 2>/dev/null | sed 's#^/##')
        _mode=$(guard_container_mode "$_id") || return 1
        case "$_mode" in
            host|container:*)
                printf 'igm guard: cannot move %s (%s)\n' "$_name" "$_mode" >&2
                _failed=1
                continue
                ;;
        esac
        _nets=$(guard_container_networks "$_id") || return 1
        case " $_nets " in
            *" $_target "*) continue ;;
        esac
        if ! "$CONTAINER_ALIAS" network connect "$_target" "$_id" >/dev/null 2>&1; then
            printf 'igm guard: failed to attach %s to %s\n' "$_name" "$_target" >&2
            _failed=1
            continue
        fi
        for _net in $_nets; do
            [ "$_net" = "$_target" ] && continue
            if ! "$CONTAINER_ALIAS" network disconnect "$_net" "$_id" >/dev/null 2>&1; then
                printf 'igm guard: failed to detach %s from %s\n' "$_name" "$_net" >&2
                _failed=1
            fi
        done
    done
    return $_failed
}

guard_migrate_back() {
    _from=$IGM_GUARD_BRIDGE
    _filter=${1:-}
    _failed=0
    if [ -n "$_filter" ]; then
        _ids=$("$CONTAINER_ALIAS" ps -q --filter "network=$_from" --filter "$_filter") || return 1
    else
        _ids=$("$CONTAINER_ALIAS" ps -q --filter "network=$_from" --filter label=project=standard) || return 1
    fi
    for _id in $_ids; do
        _name=$("$CONTAINER_ALIAS" inspect -f '{{.Name}}' "$_id" 2>/dev/null | sed 's#^/##')
        _mode=$(guard_container_mode "$_id") || return 1
        case "$_mode" in
            host|container:*)
                _failed=1
                continue
                ;;
        esac
        _target=$_mode
        case "$_target" in
            host|container:*|default|none|"$IGM_GUARD_BRIDGE") _target=bridge ;;
        esac
        if ! "$CONTAINER_ALIAS" network inspect "$_target" >/dev/null 2>&1; then
            "$CONTAINER_ALIAS" network create "$_target" >/dev/null 2>&1 || {
                printf 'igm guard: failed to create network %s for %s\n' "$_target" "$_name" >&2
                _failed=1
                continue
            }
        fi
        if ! "$CONTAINER_ALIAS" network connect "$_target" "$_id" >/dev/null 2>&1; then
            printf 'igm guard: failed to attach %s back to %s\n' "$_name" "$_target" >&2
            _failed=1
            continue
        fi
        if ! "$CONTAINER_ALIAS" network disconnect "$_from" "$_id" >/dev/null 2>&1; then
            printf 'igm guard: failed to detach %s from %s\n' "$_name" "$_from" >&2
            _failed=1
        fi
    done
    return $_failed
}
