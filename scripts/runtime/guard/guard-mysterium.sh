#!/bin/sh

cd "$IGM_ROOT" || { echo "igm guard: cannot cd to $IGM_ROOT" >&2; exit 1; }
. "$IGM_ROOT/scripts/shared-component.sh"
. "$IGM_ROOT/scripts/runtime/container-config.sh"
. "$IGM_ROOT/scripts/sub-menu/app-manager.sh"
IGM_SKIP_WATCHTOWER=1

_replacement=
myst_fail() {
    echo "igm guard: Mysterium migration failed: $1" >&2
    exit 1
}

myst_identity() {
    _attempt=0
    while [ "$_attempt" -lt 10 ]; do
        _identity=$("$CONTAINER_ALIAS" exec "$1" wget -qO- -T 5 http://127.0.0.1:4050/identities 2>/dev/null |
            jq -ce '.identities | arrays | select(length > 0) | map(.id) |
                select(all(.[]; type == "string" and test("^0x[0-9a-fA-F]{40}$"))) | sort' 2>/dev/null) &&
            [ -n "$_identity" ] && { printf '%s\n' "$_identity"; return 0; }
        _attempt=$((_attempt + 1))
        sleep 1
    done
    return 1
}

myst_rollback() {
    _reason=$1
    if [ -n "$_replacement" ]; then
        "$CONTAINER_ALIAS" stop "$_replacement" >/dev/null || myst_fail "$_reason; could not stop replacement"
    fi
    if ! "$CONTAINER_ALIAS" inspect "$_old" >/dev/null 2>&1; then
        myst_fail "$_reason; Compose already removed the original container; check the data mount $_data before retrying"
    fi
    if [ -n "$_replacement" ]; then
        "$CONTAINER_ALIAS" rm "$_replacement" >/dev/null || myst_fail "$_reason; could not remove replacement"
    fi
    "$CONTAINER_ALIAS" rename "$_old" "$_old_name" || myst_fail "$_reason; could not restore $_backup"
    echo "igm guard: Mysterium migration failed: $_reason" >&2
    echo "igm guard: the old node was restored but left stopped; fix the cause and retry." >&2
    exit 1
}

_old=$(guard_mysterium_running) || myst_fail 'cannot identify the deployed service'
[ "${1-$_old}" = "$_old" ] || myst_fail 'the deployed service changed during migration'
if [ -z "$_old" ]; then
    echo "igm guard: no Mysterium container; nothing to migrate."
    exit 0
fi
[ "$("$CONTAINER_ALIAS" inspect -f '{{.State.Running}}' "$_old" 2>/dev/null)" = "true" ] \
    || myst_fail "the node is not running; start it or redeploy it normally"
_old_name=$("$CONTAINER_ALIAS" inspect -f '{{.Name}}' "$_old") || myst_fail 'cannot inspect the original name'
_old_name=${_old_name#/}
_backup=$_old_name-pre-guard
_members=$(guard_mysterium_compose ps -aq --no-trunc) || myst_fail 'cannot inspect the Compose project'
[ "$_members" = "$_old" ] || myst_fail 'the running node is not the sole Mysterium service in the configured Compose project; check COMPOSE_PROJECT_NAME'

if "$CONTAINER_ALIAS" inspect "$_backup" >/dev/null 2>&1; then
    myst_fail "$_backup already exists; remove it after checking the node"
fi

_data=$("$CONTAINER_ALIAS" inspect -f '{{range .Mounts}}{{if eq .Destination "/var/lib/mysterium-node"}}{{.Source}}{{end}}{{end}}' "$_old" 2>/dev/null)
[ -n "$_data" ] || myst_fail "cannot find the original node data mount"
_expected=$(guard_mysterium_compose config --format json | jq -ce --arg service "$_guard_myst_service" --arg source "$_data" '
    .services[$service] |
    [.volumes[] | select(.type == "bind" and .source == $source)] as $mounts |
    [.ports[] | select(.protocol == "tcp")] as $ui |
    select(($mounts | length) == 1 and ($ui | length) == 1) |
    {mount:$mounts[0].target, ui:($ui[0].target | tostring), published:$ui[0].published}
') || myst_fail 'configured data mount or UI port does not match the migration requirements'

_old_id=$(myst_identity "$_old") || myst_fail "cannot read the node identity; refusing to touch it"

echo "igm guard: stopping Mysterium gracefully"
"$CONTAINER_ALIAS" stop -t 30 "$_old" >/dev/null || myst_fail "graceful stop failed"
"$CONTAINER_ALIAS" rename "$_old" "$_backup" >/dev/null || {
    "$CONTAINER_ALIAS" start "$_old" >/dev/null 2>&1 || true
    myst_fail "could not rename the old container"
}

guard_ensure_bridge || myst_rollback "could not create the guarded bridge"
guard_load_hostinfo || myst_rollback "could not read the host network"
guard_apply || myst_rollback "could not apply the guard"
guard_state_write on present ""

refresh_guard_compose
_deployed=1
install_app_noninteractive MYSTERIUM || _deployed=0
_candidates=$(guard_mysterium_compose ps -aq --no-trunc) || myst_fail 'cannot identify the replacement'
for _candidate in $_candidates; do
    [ "$_candidate" != "$_old" ] || continue
    [ -z "$_replacement" ] || myst_fail 'multiple replacement containers; check the deployment'
    _replacement=$_candidate
done
[ "$_deployed" = 1 ] || myst_rollback 'the guarded redeploy failed'
[ -n "$_replacement" ] || myst_rollback 'the guarded redeploy did not create a replacement'

[ "$("$CONTAINER_ALIAS" inspect -f '{{.State.Running}}' "$_replacement" 2>/dev/null)" = "true" ] \
    || myst_rollback "the new node is not running"

_new_id=$(myst_identity "$_replacement") || myst_rollback 'replacement identity endpoint did not become ready'
[ "$_new_id" = "$_old_id" ] \
    || myst_rollback "the new node has a different identity"

_nets=$(guard_container_networks "$_replacement")
case " $_nets " in
    *" $IGM_GUARD_BRIDGE "*) ;;
    *) myst_rollback "the new node is not on $IGM_GUARD_BRIDGE" ;;
esac

"$CONTAINER_ALIAS" inspect "$_replacement" | jq -e --arg data "$_data" --argjson expected "$_expected" '
    .[0] | .NetworkSettings.Ports as $p |
    any(.Mounts[]; .Destination == $expected.mount and .Source == $data) and
    ($p[$expected.ui + "/tcp"] | length > 0 and all(.[]; .HostPort == $expected.published))
' >/dev/null || myst_rollback 'replacement data mount or UI publication does not match'

if "$CONTAINER_ALIAS" inspect "$_old" >/dev/null 2>&1; then
    "$CONTAINER_ALIAS" rm "$_old" >/dev/null 2>&1 ||
        echo "igm guard: the guarded node is running, but the old container $_backup could not be removed; remove it manually." >&2
fi
echo "igm guard: Mysterium migrated behind the guard; identity preserved."
