#!/bin/sh

guard_proxy_inspect() {
    "$CONTAINER_ALIAS" inspect -f "$1" "$2"
}

guard_proxy_move_stopped() (
    id=$1 target=$2
    case "$target" in bridge|"$IGM_GUARD_BRIDGE") ;; *) return 1 ;; esac
    [ "$(guard_proxy_inspect '{{.State.Running}}' "$id")" = false ] || return 1
    nets=$(guard_container_networks "$id") || return 1
    set -f
    set -- $nets
    [ "$#" = 1 ] || return 1
    source=$1
    case "$source" in bridge|"$IGM_GUARD_BRIDGE") ;; *) return 1 ;; esac
    [ "$source" != "$target" ] || return 0
    "$CONTAINER_ALIAS" network connect "$target" "$id" >/dev/null || return 1
    if ! "$CONTAINER_ALIAS" network disconnect "$source" "$id" >/dev/null; then
        "$CONTAINER_ALIAS" network disconnect "$target" "$id" >/dev/null || return 1
        return 1
    fi
    nets=$(guard_container_networks "$id") || return 1
    set -- $nets
    [ "$#" = 1 ] && [ "$1" = "$target" ]
)

guard_proxy_started() {
    _stamp=$(guard_proxy_inspect '{{.State.StartedAt}}' "$1") || return 1
    case "$_stamp" in ''|*[!0-9TZ.:+-]*) return 1 ;; esac
    [ "${#_stamp}" -le 40 ] && printf '%s\n' "$_stamp"
}

guard_proxy_resume() {
    proxy_wait_tunnel "$tunnel" || return 1
    if [ "$target" != bridge ]; then proxy_guard_secure_owner "$owner" "$target" || return 1; fi
    proxy_exit_probe "$tunnel" >/dev/null || return 1
    [ "$(guard_proxy_started "$owner")" = "$started" ] || return 1
    if [ "$capped" = 0 ] && [ -n "$running" ]; then
        if proxy_caps_config "$route" >/dev/null; then proxy_caps_allow "$route" || return 1; fi
        # Once starts begin a later stop may be intentional. Do not replay.
        printf 'resuming\n' >> "$pending" || return 1
        for member in $running; do "$CONTAINER_ALIAS" start "$member" >/dev/null || return 1; done
    fi
    rm "$pending"
}

guard_proxy_set_network() (
    owner=$1 target=$2
    set -f
    identity='{{.Name}} {{index .Config.Labels "project"}} {{if index .Config.Labels "role"}}{{index .Config.Labels "role"}}{{else}}app{{end}} {{index .Config.Labels "com.docker.compose.project"}}'
    info=$(guard_proxy_inspect "$identity" "$owner") || return 1
    tunnel=${info%% *}; tunnel=${tunnel#/}; route=${tunnel#tun2socks-}
    proxy_valid_set "$route" && [ "$info" = "/tun2socks-$route proxy infra proxy-app-$route" ] || return 1
    networks=$(guard_container_networks "$owner") || return 1
    set -- $networks
    [ "$#" = 1 ] || return 1
    source=$1
    case "$source" in bridge|"$IGM_GUARD_BRIDGE") ;; *) return 1 ;; esac
    status=$(guard_proxy_inspect '{{.State.Status}}' "$owner") || return 1
    case "$status" in running|exited|created) ;; *) return 1 ;; esac
    pending=$IGM_HOME/.guard-proxy-pending-$route

    members=$("$CONTAINER_ALIAS" ps -aq --no-trunc --filter "label=com.docker.compose.project=proxy-app-$route") || return 1
    set -- $members
    [ "$#" -le 64 ] || return 1
    roster=$(printf '%s\n' "$@" | LC_ALL=C sort | tr '\n' ' ')
    running= seen=
    for member in $members; do
        [ "${#member}" = 64 ] || return 1
        case "$member" in *[!0-9a-f]*) return 1 ;; esac
        if [ "$member" = "$owner" ]; then seen=yes; continue; fi
        info=$(guard_proxy_inspect "$identity" "$member") || return 1
        case "$info" in /*" proxy app proxy-app-$route") ;; *) return 1 ;; esac
        mode=$(guard_container_mode "$member") || return 1
        case "$mode" in "container:$owner"|"container:$tunnel") ;; *) return 1 ;; esac
        [ "$(guard_proxy_inspect '{{.HostConfig.RestartPolicy.Name}}' "$member")" = no ] || return 1
        state=$(guard_proxy_inspect '{{.State.Status}}' "$member") || return 1
        case "$state" in
            running) [ "$status" = running ] || return 1; running="$running $member" ;;
            exited|created) ;;
            *) return 1 ;;
        esac
    done
    [ "$seen" = yes ] || return 1
    if [ -e "$pending" ]; then
        [ -f "$pending" ] && [ ! -L "$pending" ] && [ "$(wc -c < "$pending")" -le 10000 ] || return 1
        [ "$source" = "$target" ] && [ "$status" = running ] && [ -z "$running" ] || return 1
        {
            IFS= read -r header && IFS= read -r snapshot && IFS= read -r running &&
                IFS= read -r capped && IFS= read -r started || return 1
            if IFS= read -r extra || [ -n "$extra" ]; then return 1; fi
        } < "$pending"
        [ "$header" = "$owner $target running" ] && [ "$snapshot" = "$roster" ] || return 1
        case "$capped" in 0|1) ;; *) return 1 ;; esac
        intended=' '
        for member in $running; do
            [ "${#member}" = 64 ] && [ "$member" != "$owner" ] || return 1
            case " $roster" in *" $member "*) ;; *) return 1 ;; esac
            case "$intended" in *" $member "*) return 1 ;; esac
            intended="$intended$member "
        done
        [ -n "$started" ] && [ "$(guard_proxy_started "$owner")" = "$started" ] || return 1
        guard_proxy_resume
        return $?
    fi
    if [ "$source" = "$target" ]; then
        [ "$status" != running ] || [ "$target" = bridge ] || {
            proxy_guard_secure_owner "$owner" "$target" && proxy_exit_probe "$tunnel" >/dev/null
        }
        return $?
    fi

    # NetIO restarts at zero with the tunnel. Carry the previous usage forward
    # before stopping it; a failure must not silently grant a fresh allowance.
    capped=0 month=
    if [ "$status" = running ] && proxy_caps_config "$route" >/dev/null; then
        usage=$(proxy_caps_usage "$route") && state=$(proxy_caps_state "$route") || return 1
        case "$usage" in ''|0?*|*[!0-9]*) return 1 ;; esac
        [ "${#usage}" -le 18 ] || return 1
        set -- $state
        [ "$#" = 3 ] || return 1
        capped=$3
        case "$capped" in 0|1) ;; *) return 1 ;; esac
        month=$2
        cfg=$(proxy_caps_config "$route") && limit=$(proxy_caps_limit "$cfg") || return 1
        [ "$usage" -lt "$limit" ] || capped=1
        base=$((0 - usage)); [ "$base" != -1 ] || base=-2
    fi
    # Do not infer original running intent from stopped containers on retry.
    (umask 077; set -C; printf '%s\n' "$owner $target $status" "$roster" "$running" "$capped" > "$pending") || return 1
    for member in $running; do "$CONTAINER_ALIAS" stop "$member" >/dev/null || return 1; done
    if [ -n "${month:-}" ]; then
        proxy_caps_state_write "$route" "$base" "$month" "$capped" || return 1
    fi
    if [ "$status" = running ]; then "$CONTAINER_ALIAS" stop "$owner" >/dev/null || return 1; fi
    guard_proxy_move_stopped "$owner" "$target" || return 1
    if [ "$status" != running ]; then rm "$pending"; return $?; fi
    "$CONTAINER_ALIAS" start "$owner" >/dev/null || return 1
    networks=$(guard_container_networks "$owner") || return 1
    set -- $networks
    [ "$#" = 1 ] && [ "$1" = "$target" ] || return 1
    started=$(guard_proxy_started "$owner") || return 1
    printf '%s\n' "$started" >> "$pending" || return 1
    guard_proxy_resume
)

guard_proxy_recovery_clear() {
    for _pending in "$IGM_HOME"/.guard-proxy-pending-*; do
        [ -e "$_pending" ] || continue
        printf 'igm guard: retry the same transition; if the owner or applications changed, inspect %s before manual recovery\n' "${_pending##*/}" >&2
        return 1
    done
}

guard_migrate_proxy_routes() (
    case "$1" in on) target=$IGM_GUARD_BRIDGE ;; off) target=bridge ;; *) return 1 ;; esac
    _proxy_dir=${ROOT_DIR:-$IGM_ROOT}/scripts/proxy
    command -v proxy_valid_set >/dev/null || . "$_proxy_dir/proxy-lifecycle.sh"
    command -v proxy_exit_probe >/dev/null || . "$_proxy_dir/proxy-exit-probe.sh"
    command -v proxy_caps_allow >/dev/null || . "$_proxy_dir/proxy-caps.sh"
    owners=$("$CONTAINER_ALIAS" ps -aq --no-trunc --filter label=project=proxy --filter label=role=infra) || return 1
    failed=0
    for owner in $owners; do
        if ! guard_proxy_set_network "$owner" "$target"; then
            printf 'igm guard: incomplete proxy migration for container %s; check its network and stopped applications before resuming\n' "$owner" >&2
            failed=1
        fi
    done
    guard_proxy_recovery_clear || return 1
    return "$failed"
)

guard_proxy_transition() {
    guard_migrate_proxy_routes "$1" && return 0
    guard_state_write on present 'proxy route migration incomplete; check stopped applications'
    return 1
}
