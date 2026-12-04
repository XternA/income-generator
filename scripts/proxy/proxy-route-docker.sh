#!/bin/sh

_rs_docker() { "$CONTAINER_ALIAS" "$@"; }

_rs_connect() {
    if [ -n "${DOCKER_CONTEXT:-}" ] || [ -z "${DOCKER_HOST:-}" ]; then
        endpoint=$(_rs_docker context inspect --format '{{.Endpoints.docker.Host}}') || return 1
    else
        endpoint=$DOCKER_HOST
    fi
    case "$endpoint" in unix:///*) socket=${endpoint#unix://} ;; *) return 1 ;; esac
    [ -S "$socket" ] || return 1
    engine=$(_rs_docker info --format '{{.ID}}') || return 1
    [ -n "$engine" ] && [ "$engine" = "$(curl -fsS --noproxy '*' --max-time 10 --unix-socket "$socket" http://localhost/info | jq -er .ID)" ]
}

_rs_list() {
    _rs_docker ps -aq --no-trunc --filter "label=com.docker.compose.project=proxy-app-$setno"
}

_rs_snapshot() {
    ids=$(_rs_list) && [ -n "$ids" ] || return 1
    _rs_docker inspect $ids | jq -ce --argjson expected "$(printf '%s\n' "$ids" | wc -l | tr -d ' ')" --arg tunnel "$tunnel" --arg set "$setno" --arg engine "$engine" --arg token "$token" '
        map(select(.Name == ("/" + $tunnel))) as $owners |
        select(($owners|length) == 1 and length == $expected and length > 1 and length <= 64) |
        $owners[0] as $owner |
        select($owner.Config.Labels.role == "infra" and $owner.State.Status == "running" and
            ($owner.Config.Env | map(select(startswith("PROXY="))) | length) == 1) |
        select(all(.[]; .Config.Labels.project == "proxy" and
            .Config.Labels["com.docker.compose.project"] == ("proxy-app-" + $set) and
            (.Id | test("^[0-9a-f]{64}$")) and (.Name | test("^/[a-zA-Z0-9][a-zA-Z0-9_.-]{0,127}$")) and
            (.State.Status == "running" or .State.Status == "exited" or .State.Status == "created") and
            (.HostConfig.AutoRemove | not) and
            (.Id == $owner.Id or ((.Config.Labels.role // "app") == "app" and
                (.HostConfig.NetworkMode == ("container:" + $owner.Id) or
                 .HostConfig.NetworkMode == ("container:" + $tunnel)) and
                ((.HostConfig.RestartPolicy.Name // "no") == "no"))))) |
        {version:2,engine:$engine, token:$token, set:$set, owner_started:$owner.State.StartedAt, members:(sort_by(.Id != $owner.Id) |
            map({id:.Id, name:(.Name|ltrimstr("/")), running:.State.Running,
                policy:(.HostConfig.RestartPolicy | if .Name == "on-failure" and .MaximumRetryCount > 0 then
                    "on-failure:" + (.MaximumRetryCount|tostring) else (.Name // "no") end)}))}
    '
}

_rs_id() { _rs_docker ps -aq --no-trunc --filter "name=^/$1$"; }
_rs_start() { _rs_docker start "$1" >/dev/null; }
_rs_policy() { _rs_docker update --restart "$2" "$1" >/dev/null; }
_rs_stop() {
    _rs_policy "$1" no && _rs_docker stop -t 5 "$1" >/dev/null &&
        [ "$(_rs_docker inspect -f '{{.State.Running}} {{.HostConfig.RestartPolicy.Name}}' "$1")" = 'false no' ]
}

_rs_updater() {
    _updater_id=$(_rs_docker ps -aq --no-trunc --filter label=project=standard --filter label=role=infra \
        --filter label=com.docker.compose.service=watchtower-igm) || return 1
    case "$_updater_id" in '') return 0 ;; *[!0-9a-f]*) return 1 ;; esac
    [ "${#_updater_id}" -eq 64 ] && printf '%s\n' "$_updater_id"
}

_rs_changes() {
    curl -fsS --noproxy '*' --max-time 30 --max-filesize 1048576 --unix-socket "$socket" "http://localhost/containers/$1/changes"
}

_rs_scratch_digest() {
    curl -fsS --noproxy '*' --max-time 15 --max-filesize 1048576 --unix-socket "$socket" \
        "http://localhost/containers/$1/archive?path=/$2" | perl -MDigest::SHA -e '
        use strict; my ($archive, $record, $size) = ("", "", 0);
        while (read(STDIN, $record, 8192)) {
            $archive .= $record; exit 1 if length($archive) > 1048576;
        }
        my $sha = Digest::SHA->new(256);
        while (length($archive) >= 512) {
            my $h = substr($archive, 0, 512, "");
            if ($h eq "\0" x 512) {
                exit 1 unless $size && length($archive) >= 512 && $archive !~ /[^\0]/;
                print $sha->hexdigest; exit 0;
            }
            exit 1 unless substr($h,257,8) eq "ustar\00000" && substr($h,156,1) =~ /^[05]$/;
            my ($n) = substr($h,124,12) =~ /^([0-7]+)\0$/ or exit 1;
            my $blocks = 512 * int((oct($n) + 511) / 512); exit 1 if $blocks > length($archive);
            substr($h,136,20) = "\0" x 20;
            $sha->add($h, substr($archive, 0, $blocks, "")); ++$size;
        }
        exit 1;'
}

_rs_scratch_verify() (
    changes=$(_rs_changes "$1") || return 1
    for dir in run tmp; do
        if printf '%s\n' "$changes" | jq -e --arg p "/$dir" 'any(.[]?; .Path == $p or (.Path|startswith($p + "/")))' >/dev/null; then
            old=$(_rs_scratch_digest "$1" "$dir") && new=$(_rs_scratch_digest "$2" "$dir") &&
                [ -n "$old" ] && [ "$old" = "$new" ] || return 1
        fi
    done
)

_rs_copy() (
    original=$1 name=$2 network_owner=$3
    before=$(_rs_docker inspect "$original" | jq -ce '.[0].Mounts | sort_by(.Destination)') || return 1
    changes=$(_rs_changes "$original") || return 1
    if ! printf '%s\n' "$changes" | jq -e --arg owner "$network_owner" --argjson mounts "$before" '
        def scratch: . == "/run" or . == "/tmp" or startswith("/run/") or startswith("/tmp/");
        (. // []) | all(.[]; . as $change | (.Kind == 0 or .Kind == 1) and
            (any($mounts[]; .Destination == $change.Path) or ($owner == "" and (.Path|scratch))))' >/dev/null; then
        printf 'igm proxy: %s has unmounted changes; cannot recreate safely\n' "$name" >&2
        return 1
    fi
    _rs_docker rename "$original" "igm-route-old-$token-$name" || return 1
    guard_net=$(proxy_guard_network) || return 1
    copy=$(_rs_docker inspect "$original" | IGM_SWITCH_URL="$url" jq -ce --arg token "$token" --arg owner "$network_owner" --arg net "$guard_net" '
        .[0] as $c | $c.Config | .Labels["igm.route.switch"] = $token |
        if $owner == "" then .Env |= map(if startswith("PROXY=") then "PROXY=" + env.IGM_SWITCH_URL else . end)
        else del(.Hostname, .Domainname) end |
        . + {Image:$c.Image, HostConfig:($c.HostConfig |
            .RestartPolicy = {Name:"no",MaximumRetryCount:0} |
            if $owner != "" then .NetworkMode = ("container:" + $owner)
            elif $net != "" then .NetworkMode = $net
            else .NetworkMode = ($c.NetworkSettings.Networks | keys | select(length == 1) | first) end)}
    ' | curl -fsS --noproxy '*' --max-time 30 --unix-socket "$socket" -H 'Content-Type: application/json' \
        --data-binary @- "http://localhost/containers/create?name=$name" | jq -er '.Id | select(test("^[0-9a-f]{64}$"))') || return 1
    after=$(_rs_docker inspect "$copy" | jq -ce '.[0].Mounts | sort_by(.Destination)') || return 1
    if [ "$before" != "$after" ]; then
        printf 'igm proxy: recreated mounts differ for %s\n' "$name" >&2
        return 1
    fi
    printf '%s\n' "$copy"
)

_rs_binding() {
    expected="container:$2 $3"
    [ "$1" != "$2" ] || expected="$3"
    if [ "$1" = "$2" ]; then
        actual=$(_rs_docker inspect -f '{{.State.Running}}' "$1") || return 1
    else
        actual=$(_rs_docker inspect -f '{{.HostConfig.NetworkMode}} {{.State.Running}}' "$1") || return 1
        [ "$actual" != "container:$tunnel $3" ] || actual=$expected
    fi
    [ "$actual" = "$expected" ]
}
