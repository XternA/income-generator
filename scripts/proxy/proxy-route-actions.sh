#!/bin/sh

proxy_route_action() {
    [ "$#" -eq 2 ] || return 1
    case "$1" in check|start|stop) ;; *) return 1 ;; esac
    proxy_valid_set "$2" || return 1
    proxy_lifecycle_run _proxy_route_action "$@"
}

_proxy_route_action() (
    action=$1
    tunnel=tun2socks-$2
    project=proxy-app-$2
    route_docker() { "$CONTAINER_ALIAS" "$@"; }
    label_fmt='{{.Id}} {{.Name}} {{index .Config.Labels "project"}} {{if index .Config.Labels "role"}}{{index .Config.Labels "role"}}{{else}}app{{end}} {{index .Config.Labels "com.docker.compose.project"}}'
    owner_info=$(route_docker inspect -f "$label_fmt" "$tunnel") || return 1
    owner=${owner_info%% *}
    [ "${#owner}" -eq 64 ] && [ "$owner_info" = "$owner /$tunnel proxy infra $project" ] || return 1
    case "$owner" in *[!0-9a-f]*) return 1 ;; esac
    if [ "$action" = check ]; then
        proxy_exit_probe "$tunnel"
        return $?
    fi

    ids=$(route_docker ps -aq --no-trunc --filter "label=com.docker.compose.project=$project") || return 1
    apps=
    for id in $ids; do
        [ "${#id}" -eq 64 ] || return 1
        case "$id" in *[!0-9a-f]*) return 1 ;; esac
        [ "$id" != "$owner" ] || continue
        info=$(route_docker inspect -f "$label_fmt {{.HostConfig.NetworkMode}}" "$id") || return 1
        case "$info" in
            "$id /"*" proxy app $project container:$tunnel"|"$id /"*" proxy app $project container:$owner") apps="$apps $id" ;;
            *) return 1 ;;
        esac
    done

    if [ "$action" = stop ]; then
        for id in $apps; do route_docker stop "$id" >/dev/null || return 1; done
        route_docker stop "$owner" >/dev/null
        return $?
    fi

    cap=0
    proxy_caps_allow "$2" || cap=$?
    case "$cap" in
        0|2) ;;
        *) printf 'igm proxy: set %s has reached its traffic cap; not starting\n' "$2" >&2; return 1 ;;
    esac
    guard_ensure_ready && proxy_guard_prepare_owner "$owner" && route_docker start "$owner" >/dev/null &&
        proxy_guard_secure_owner "$owner" &&
        proxy_wait_tunnel "$tunnel" && proxy_exit_probe "$tunnel" || return 1
    [ "$(route_docker inspect -f "$label_fmt" "$tunnel")" = "$owner_info" ] || return 1
    for id in $apps; do route_docker start "$id" >/dev/null || return 1; done
)
