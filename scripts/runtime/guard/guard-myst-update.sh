#!/bin/sh

umask 077
cd "${IGM_ROOT:?}" || exit 1
: "${IGM_HOME:?}"
. scripts/shared-component.sh
. scripts/runtime/container-config.sh
. scripts/runtime/guard/guard.sh

fail() { printf 'igm guard: Mysterium update: %s\n' "$1" >&2; exit 1; }
engine() { "$CONTAINER_ALIAS" "$@" 2>/dev/null; }
compose() {
    runtime_compose --env-file "$ENV_SYSTEM_FILE" --profile '*' \
        -f "$COMPOSE_DIR/compose.guard.yml" -f "$COMPOSE_DIR/compose.hosting.yml" "$@" 2>/dev/null
}
member() { compose ps -aq --no-trunc mysterium; }
full_id() { case $1 in *[!0-9a-f]*) return 1;; esac; [ "${#1}" = 64 ]; }
owned() {
    full_id "$1" && [ "$(member)" = "$1" ] || return 1
    engine inspect "$1" | jq -ce --arg id "$1" --arg dir "$COMPOSE_DIR" --arg project "$project" '
        .[0] | select(.Id == $id) | .Config.Labels as $l |
        select($l.project == "standard" and $l["com.docker.compose.service"] == "mysterium") |
        select($l["com.docker.compose.project"] == $project) |
        select(($l["com.docker.compose.project.config_files"] | split(",")) |
            .[0] == ($dir+"/compose.guard.yml") and index($dir+"/compose.hosting.yml") != null) |
        {Image,Name,State:{Running:.State.Running},HostConfig:{NetworkMode:.HostConfig.NetworkMode,RestartPolicy:.HostConfig.RestartPolicy},
         NetworkSettings:{Networks:.NetworkSettings.Networks},Mounts,Config:{Labels:{
             "com.centurylinklabs.watchtower.monitor-only":$l["com.centurylinklabs.watchtower.monitor-only"],
             "com.centurylinklabs.watchtower.enable":$l["com.centurylinklabs.watchtower.enable"]}}}'
}
reconcile() ( [ "$(guard_mode)" = on ] && guard_reconcile >/dev/null 2>&1 )
identity() {
    attempt=0
    while [ "$attempt" -lt 10 ]; do
        result=$(engine exec "$1" wget -qO- -T 5 http://127.0.0.1:4050/identities |
            jq -ce '.identities | arrays | select(length > 0) | map(.id) |
                select(all(.[]; type == "string" and test("^0x[0-9a-fA-F]{40}$"))) | sort' 2>/dev/null) &&
            { printf '%s\n' "$result"; return 0; }
        attempt=$((attempt + 1))
        sleep 1
    done
    return 1
}

pending=$IGM_HOME/.guard-myst-pending
case ${1:-} in
    recover) [ -f "$pending" ] || exit 0;;
    '') ;;
    *) fail 'unknown operation';;
esac
project=$(compose config --format json mysterium | jq -er '.name | select(type == "string" and length > 0)') || fail 'cannot resolve Compose project'
stop_pending() {
    IFS= read -r recorded < "$pending" || return 1
    snapshot=$(owned "$recorded") || return 1
    if printf '%s\n' "$snapshot" | jq -e '.State.Running' >/dev/null; then
        engine stop -t 30 "$recorded" >/dev/null || return 1
    fi
    rm -f "$pending"
}
if [ -f "$pending" ]; then
    stop_pending || fail 'cannot safely clear interrupted transaction; inspect the recorded container'
    fail 'interrupted update; candidate left stopped for inspection'
fi
old=$(member) || fail 'cannot inspect Compose service'
[ -n "$old" ] || exit 0
original=$(owned "$old") || fail 'service is foreign or ambiguous'
printf '%s\n' "$original" | jq -e '.State.Running == true' >/dev/null || exit 0
# Watchtower monitors the guarded service; it must not also recreate it.
printf '%s\n' "$original" | jq -e '.Config.Labels |
    .["com.centurylinklabs.watchtower.monitor-only"] == "true" and
    (.["com.centurylinklabs.watchtower.enable"] // "true") == "true"' >/dev/null || exit 0

model=$(compose config --format json mysterium | jq -ce --arg net "$IGM_GUARD_BRIDGE" '
    select(.networks.default.name == $net and .networks.default.external == true) |
    .services.mysterium | select((.networks|keys) == ["default"] and (.depends_on|length) == 0 and .restart == "no") |
    select((.volumes|length) == 1) | .volumes[0] as $v |
    select($v.type == "bind" and $v.target == "/var/lib/mysterium-node" and ($v.read_only != true)) |
    {image,name:.container_name,source:$v.source,target:$v.target}') || fail 'unsupported guarded service configuration'
image=$(printf '%s\n' "$model" | jq -er '.image | select(test("^[a-z0-9][a-z0-9._/:-]*$"))') || fail 'invalid floating image'
previous=$(printf '%s\n' "$original" | jq -er '.Image') || fail 'no previous image'
full_id "${previous#sha256:}" && [ "$previous" != "${previous#sha256:}" ] || fail 'invalid previous image'

matches() {
    jq -se --argjson model "$model" --arg net "$IGM_GUARD_BRIDGE" --arg img "$1" --arg run "$2" '
        length == 1 and (.[0] |
            .Image == $img and .Name == ("/"+$model.name) and (.State.Running|tostring) == $run and
            .HostConfig.RestartPolicy.Name == "no" and .HostConfig.NetworkMode == $net and
            (.NetworkSettings.Networks|keys) == [$net] and (.Mounts|length) == 1 and
            (.Mounts[0] | .Type == "bind" and .Source == $model.source and .Destination == $model.target and .RW == true))' >/dev/null
}
printf '%s\n' "$original" | matches "$previous" true || fail 'original mount or isolation differs from Compose'
unset original
if limit=$(command -v timeout || command -v gtimeout); then
    set -- "$limit" -k 5 120
else
    set -- perl -e '
        defined(my $pid = fork) or exit 1;
        if (!$pid) { exec @ARGV or exit 1 }
        $SIG{ALRM} = sub { kill "KILL", $pid; waitpid $pid, 0; exit 124 };
        alarm 120; waitpid($pid, 0) == $pid && $? == 0 or exit 1' --
fi
"$@" "$CONTAINER_ALIAS" pull "$image" >/dev/null 2>&1 || fail 'bounded pull failed'
next=$(engine image inspect -f '{{.Id}}' "$image") || fail 'cannot inspect pulled image'
full_id "${next#sha256:}" && [ "$next" != "${next#sha256:}" ] || fail 'invalid pulled image'
[ "$next" != "$previous" ] || exit 0
before=$(identity "$old") || fail 'original identities unavailable'
owned "$old" | matches "$previous" true || fail 'original changed during pull'

work=$(mktemp -d) || fail 'temporary directory unavailable'
trap 'rm -rf "$work"' EXIT
trap 'if [ -f "$pending" ]; then stop_pending || :; fi; exit 1' HUP INT TERM
rollback_tag=igm-myst-rollback:${work##*/}
if engine image inspect "$rollback_tag" >/dev/null; then fail 'rollback tag already exists'; fi
engine tag "$previous" "$rollback_tag" || fail 'could not retain previous image'
drop_pin() {
    if [ "$(engine image inspect -f '{{.Id}}' "$rollback_tag")" = "$previous" ]; then
        engine rmi "$rollback_tag" >/dev/null || echo 'igm guard: rollback tag retained' >&2
    fi
}
# Create stopped. Validate immutable ID, image, mount and guard before start.
replace() {
    expected=$1
    shift
    reconcile || return 1
    compose "$@" create --force-recreate --no-build --pull never mysterium >/dev/null || return 1
    candidate=$(member) || return 1
    owned "$candidate" | matches "$expected" false || return 1
    stamp=$(mktemp "$pending.XXXXXX") || return 1
    printf '%s\n' "$candidate" > "$stamp" && mv -f "$stamp" "$pending" || return 1
    reconcile && engine start "$candidate" >/dev/null && reconcile &&
        owned "$candidate" | matches "$expected" true &&
        actual=$(identity "$candidate") && [ "$actual" = "$before" ] && reconcile &&
        owned "$candidate" | matches "$expected" true && rm -f "$pending"
}
if replace "$next"; then
    drop_pin
    echo 'igm guard: Mysterium updated; identity preserved.'
    exit 0
fi
if [ -f "$pending" ]; then
    stop_pending || fail 'cannot confirm candidate stopped; intervention required'
fi
# Never roll back over a foreign member, a running original or an absent node.
if owned "$old" | matches "$previous" true; then
    drop_pin
    fail 'replacement refused; original still running'
fi
current=$(member) && owned "$current" | matches "$next" false || fail 'replacement not confirmed safe for rollback'
[ "$(engine image inspect -f '{{.Id}}' "$rollback_tag")" = "$previous" ] || fail 'previous image unavailable; candidate stopped'
printf 'services:\n    mysterium:\n        image: %s\n' "$rollback_tag" > "$work/compose.rollback.yml" || fail 'rollback configuration unavailable'
if replace "$previous" -f "$work/compose.rollback.yml"; then
    fail 'previous image and identities restored'
fi
[ ! -f "$pending" ] || stop_pending || fail 'cannot confirm rollback stopped; intervention required'
fail 'rollback not verified; inspect service before restarting'
