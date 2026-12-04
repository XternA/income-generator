#!/bin/sh

proxy_valid_set() {
    case "$1" in ''|0*|*[!0-9]*|????*) return 1 ;; esac
    [ "$1" -le 256 ]
}

# guard.sh supplies the bridge when Guard is loaded by the caller.
proxy_guard_network() {
    [ -n "${IGM_GUARD_BRIDGE:-}" ] || return 0
    case "$(guard_mode)" in
        on) printf '%s\n' "$IGM_GUARD_BRIDGE" ;;
        off|legacy|unsupported) ;;
        *) return 1 ;;
    esac
}

# Only a stopped namespace owner may change uplinks: tun2socks captures its
# gateway and installs its eth0 kill switch when its entrypoint runs.
proxy_guard_prepare_owner() (
    target=$(proxy_guard_network) || return 1
    [ -n "$target" ] || return 0
    id=$1
    mode=$(guard_container_mode "$id") || return 1
    case "$mode" in host|none|container:*|'') return 1 ;; esac
    nets=$(guard_container_networks "$id") || return 1
    set -f
    set -- $nets
    [ "$#" != 1 ] || [ "$1" != "$target" ] || return 0
    guard_proxy_move_stopped "$id" "$target"
)

# Docker's user-defined networks publish a loopback DNS forwarder. Do not
# let namespace peers use it as a second (non-tunnelled) egress path.
proxy_guard_secure_owner() (
    target=${2:-$(proxy_guard_network)} || return 1
    [ -n "$target" ] || return 0
    nets=$(guard_container_networks "$1") || return 1
    id=$1
    set -f
    set -- $nets
    [ "$#" = 1 ] && [ "$1" = "$target" ] || return 1
    dns=$("$CONTAINER_ALIAS" inspect -f '{{range .HostConfig.Dns}}{{.}} {{end}}' "$id") || return 1
    set -- $dns
    [ "$#" -gt 0 ] || return 1
    "$CONTAINER_ALIAS" exec "$id" sh -ec '
        ip link show dev eth0 >/dev/null
        iptables -C OUTPUT -d 127.0.0.11 -j DROP 2>/dev/null || iptables -I OUTPUT -d 127.0.0.11 -j DROP
        if grep -q "^nameserver 127\.0\.0\.11$" /etc/resolv.conf; then
            printf "nameserver %s\n" "$@" > /etc/resolv.conf
        fi' sh "$@"
)

proxy_lifecycle_lock() {
    case "${IGM_HOME:-}" in /*) ;; *) return 1 ;; esac
    printf '%s\n' "$IGM_HOME/.proxy-lifecycle.lock"
}

_proxy_lifecycle_fence() {
    if command -v flock >/dev/null 2>&1; then
        flock -n 9
    else
        perl -MFcntl=:flock -e 'exit !flock(STDIN, LOCK_EX|LOCK_NB)' <&9
    fi
}

proxy_lifecycle_run() (
    if [ "${_proxy_lifecycle_held:-0}" = 1 ]; then
        "$@"
        exit $?
    fi
    _proxy_lifecycle_dir=$(proxy_lifecycle_lock) || exit 1
    umask 077
    exec 9>>"$_proxy_lifecycle_dir.fence"
    if ! _proxy_lifecycle_fence || [ -e "$_proxy_lifecycle_dir" ]; then
        printf 'igm: proxy lifecycle locked; retry after the active operation or recover it first\n' >&2
        exit 1
    fi
    _proxy_lifecycle_held=1
    "$@"
)
