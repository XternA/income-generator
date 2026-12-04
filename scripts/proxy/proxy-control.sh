#!/bin/sh

. scripts/shared-component.sh
. scripts/runtime/container-config.sh
. scripts/proxy/proxy-lifecycle.sh
. scripts/proxy/proxy-caps.sh
unset _proxy_lifecycle_held

case "$1" in
    caps)
        shift
        . scripts/proxy/proxy-caps-service.sh
        proxy_lifecycle_run proxy_caps_command "$@" ;;
    route)
        shift
        [ "$#" -eq 2 ] || exit 1
        . scripts/runtime/guard/guard.sh
        . scripts/proxy/proxy-exit-probe.sh
        case "$1" in
            switch|recover)
                . scripts/proxy/proxy-route-docker.sh
                . scripts/proxy/proxy-route-switch.sh
                if [ "$1" = switch ]; then proxy_switch_run "$2"; else proxy_switch_recover "$2"; fi ;;
            *)
                . scripts/proxy/proxy-route-actions.sh
                proxy_route_action "$@" ;;
        esac ;;
    *) exit 1 ;;
esac
