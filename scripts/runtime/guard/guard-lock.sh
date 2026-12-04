#!/bin/sh

guard_locked() (
    case "$1" in
        guard_enable|guard_disable|guard_apply_checked|guard_reapply|guard_boot_migrate)
            . "${ROOT_DIR:-$IGM_ROOT}/scripts/proxy/proxy-lifecycle.sh"
            proxy_lifecycle_run _guard_locked "$@"
            ;;
        *) _guard_locked "$@" ;;
    esac
)

_guard_locked() (
    case "$IGM_HOME" in /*) ;; *) return 1 ;; esac
    umask 077
    exec 8>>"$IGM_HOME/.guard.lock" || return 1
    if command -v flock >/dev/null 2>&1; then
        flock -n 8 || return 1
    else
        perl -MFcntl=:flock -e 'exit !flock(STDIN, LOCK_EX|LOCK_NB)' <&8 || return 1
    fi
    "$@"
)
