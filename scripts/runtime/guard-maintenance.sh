#!/bin/sh

cd "${IGM_ROOT:?}" || exit 1
: "${IGM_HOME:?}"
ROOT_DIR=$PWD
. scripts/runtime/guard/guard.sh
[ "$(guard_state_get mode)" = on ] || exit 0
. scripts/shared-component.sh
. scripts/runtime/container-config.sh
. scripts/runtime/guard/guard-lock.sh

guard_maintenance() {
    [ "$(guard_state_get mode)" = on ] || return 0
    if [ -f "$IGM_HOME/.guard-myst-pending" ]; then
        sh scripts/runtime/guard/guard-myst-update.sh recover || return 1
    fi
    guard_reconcile || return 1
    sh scripts/runtime/watchtower.sh reconcile on >/dev/null 2>&1 || \
        printf 'igm guard: Sockguard repair deferred.\n' >&2
    interval=$(sh scripts/runtime/watchtower.sh interval on) || return 1
    case "$interval" in '') return 0 ;; 0*|*[!0-9]*|??????????*) return 1 ;; esac
    now=$(date +%s) || return 1
    stamp="$IGM_HOME/.guard-image-check"
    last=0
    if [ -f "$stamp" ]; then
        IFS= read -r last < "$stamp" || last=0
        case "$last" in ''|*[!0-9]*|???????????*) last=0 ;; esac
    fi
    if [ "$now" -ge "$last" ] && [ "$((now - last))" -lt "$interval" ]; then return 0; fi
    printf '%s\n' "$now" > "$stamp.tmp" && mv "$stamp.tmp" "$stamp" || return 1
    sh scripts/runtime/guard/guard-myst-update.sh
}

guard_locked guard_maintenance
