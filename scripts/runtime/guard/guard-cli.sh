#!/bin/sh

. scripts/shared-component.sh
. scripts/runtime/container-config.sh
. scripts/runtime/guard/guard.sh
. scripts/runtime/guard/guard-lock.sh

guard_reapply_rules() {
    [ "$(guard_mode)" = on ] || return 0
    _persisted_mode=$(guard_state_get mode) || _persisted_mode=
    guard_apply_checked || return 1
    if [ "$_persisted_mode" = on ] && [ "$(guard_boot_status)" = none ]; then
        guard_boot_install
    fi
}

guard_reapply() {
    _rules_rc=0
    guard_reapply_rules || _rules_rc=$?
    if [ -n "${HAS_CONTAINER_RUNTIME:-}" ]; then
        run_watchtower reconcile on || printf 'igm: Sockguard repair deferred. Check Docker and image availability, then retry with sh scripts/runtime/guard/guard-cli.sh reapply from the IGM directory.\n' >&2
    fi
    return "$_rules_rc"
}

case "${1:-status}" in
    status) guard_status ;;
    json) guard_status_json ;;
    check) guard_check ;;
    probe) guard_probe_json ;;
    version) printf '%s\n' "$IGM_GUARD_VERSION" ;;
    on|enable) guard_locked guard_enable ;;
    off|disable) guard_locked guard_disable ;;
    apply) guard_locked guard_apply_checked ;;
    reapply) guard_locked guard_reapply ;;
    *)
        printf "usage: guard-cli.sh [status|json|check|probe|on|off|apply|reapply|version]\n" >&2
        exit 2
        ;;
esac
