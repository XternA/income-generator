#!/bin/sh

proxy_switch_preflight() {
    sh scripts/proxy/proxy-preflight.sh >/dev/null
}

_rs_start_owner() {
    proxy_guard_prepare_owner "$1" && _rs_start "$1" && proxy_guard_secure_owner "$1"
}

_rs_verify() {
    proxy_wait_tunnel "$tunnel" && proxy_exit_probe "$tunnel"
}

_rs_started() { _rs_docker inspect -f '{{.State.StartedAt}}' "$1"; }

_rs_cap_sample() (
    sample_id=$1 expected_start=$2
    bytes=$(proxy_caps_usage "$setno") && state=$(proxy_caps_state "$setno") || return 1
    case "$bytes" in ''|*[!0-9]*) return 1 ;; esac
    set -- $state
    [ "$#" = 3 ] || return 1
    case "$3" in 0|1) capped=$3 ;; *) return 1 ;; esac
    cfg=$(proxy_caps_config "$setno") && limit=$(proxy_caps_limit "$cfg") || return 1
    [ "$bytes" -lt "$limit" ] || capped=1
    started=$(_rs_started "$sample_id") || return 1
    [ "$started" = "$expected_start" ] || capped=1
    jq -ce --argjson bytes "$bytes" --arg month "$2" --argjson capped "$capped" '
        .cap={bytes:$bytes,month:$month,capped:$capped} | .cap_pending=false | .resumed=null' "$journal" > "$journal.tmp" &&
        mv "$journal.tmp" "$journal" && sync
)

_rs_cap_snapshot() {
    pending=$(jq -r .cap_pending "$journal") || return 1
    case "$pending" in false) return 0 ;; true) ;; *) return 1 ;; esac
    initial=$(jq -er .owner_started "$journal") && _rs_cap_sample "$owner" "$initial"
}

_rs_cap_resume() {
    resume_apps=true
    cap=$(jq -c .cap "$journal") || return 1
    [ "$cap" != null ] || return 0
    started=$(_rs_started "$1") && [ -n "$started" ] || return 1
    stamp=$1:$started
    bytes=$(printf '%s\n' "$cap" | jq -er .bytes) && month=$(printf '%s\n' "$cap" | jq -er .month) &&
        capped=$(printf '%s\n' "$cap" | jq -er .capped) || return 1
    previous=$(jq -r '.resumed // ""' "$journal") || return 1
    if [ "$previous" != "$stamp" ]; then
        if [ -n "$previous" ]; then capped=1; month=$(date +%Y-%m) || return 1; fi
        base=$((-bytes))
        if [ "$stamp" = "$owner:$(jq -er .owner_started "$journal")" ]; then
            state=$(proxy_caps_state "$setno") || return 1
            base=${state%% *}
        fi
        [ "$base" != -1 ] || base=-2
        proxy_caps_state_write "$setno" "$base" "$month" "$capped" || return 1
    fi
    proxy_caps_state "$setno" >/dev/null || return 1
    usage=$(proxy_caps_usage "$setno") && state=$(proxy_caps_state "$setno") &&
        cfg=$(proxy_caps_config "$setno") && limit=$(proxy_caps_limit "$cfg") || return 1
    set -- $state
    [ "$#" = 3 ] || return 1
    if [ "$3" != 0 ] || ! [ "$usage" -lt "$limit" ]; then
        proxy_caps_state_write "$setno" "$1" "$2" 1 || return 1
        resume_apps=false
    fi
    jq -ce --arg stamp "$stamp" '.resumed=$stamp' "$journal" > "$journal.tmp" && mv "$journal.tmp" "$journal" && sync
}

_rs_apply() {
    [ -z "$updater" ] || _rs_stop "$updater" || return 1
    listed=$(_rs_list) && [ "$(printf '%s\n' "$listed" | sort)" = "$ids" ] || return 1
    : > "$lock/mutating" && sync || return 1
    printf '%s\n' "$members" | while read -r id name running policy; do
        [ "$id" = "$owner" ] || _rs_stop "$id" || exit 1
    done || return 1
    _rs_cap_snapshot || return 1
    jq -e '.cap == null or .cap.capped == 0' "$journal" >/dev/null || return 1
    _rs_stop "$owner" || return 1
    next=$(_rs_copy "$owner" "$tunnel" '') && _rs_start_owner "$next" && _rs_verify || {
        printf 'igm proxy: replacement tunnel could not be verified\n' >&2
        return 1
    }
    _rs_scratch_verify "$owner" "$next" || {
        printf 'igm proxy: tunnel scratch state not reproduced; retaining original\n' >&2
        return 1
    }
    printf '%s\n' "$members" | while read -r id name running policy; do
        [ "$id" != "$owner" ] || continue
        app=$(_rs_copy "$id" "$name" "$next") || exit 1
        _rs_binding "$app" "$next" false || exit 1
    done || return 1
    _rs_cap_resume "$next" && [ "$resume_apps" = true ] && _rs_resume_copies || return 1
    _rs_verify && : > "$lock/committed" && sync
}

_rs_drop_copy() {
    current=$(_rs_id "$2") || return 1
    case "$current" in ''|"$1") return 0 ;; esac
    [ "$(_rs_docker inspect -f '{{index .Config.Labels "igm.route.switch"}}' "$current")" = "$token" ] &&
        _rs_docker rm -f "$current" >/dev/null
}

_rs_rollback() {
    printf '%s\n' "$members" | while read -r id name running policy; do
        [ "$id" = "$owner" ] || _rs_drop_copy "$id" "$name" || exit 1
    done || return 1
    previous=$(jq -r '.resumed // ""' "$journal") && current=$(_rs_id "$tunnel") || return 1
    if [ -n "$current" ] && [ "$current" != "$owner" ] && [ "${previous%%:*}" = "$current" ]; then
        [ "$(_rs_docker inspect -f '{{index .Config.Labels "igm.route.switch"}}' "$current")" = "$token" ] || return 1
        if _rs_binding "$current" "$current" true; then _rs_cap_sample "$current" "${previous#*:}" || return 1; fi
    fi
    _rs_drop_copy "$owner" "$tunnel" || return 1
    printf '%s\n' "$members" | while read -r id name running policy; do
        current=$(_rs_docker inspect -f '{{.Name}}' "$id") || exit 1
        case "$current" in
            "/$name") ;;
            "/igm-route-old-$token-$name") _rs_docker rename "$id" "$name" || exit 1 ;;
            *) exit 1 ;;
        esac
        [ "$id" = "$owner" ] || _rs_stop "$id" || exit 1
    done || return 1
    guard_ensure_ready && _rs_start_owner "$owner" && _rs_cap_snapshot && _rs_verify && _rs_cap_resume "$owner" || return 1
    printf '%s\n' "$members" | while read -r id name running policy; do
        if [ "$id" != "$owner" ]; then
            [ "$resume_apps" = true ] || running=false
            if [ "$running" = true ]; then _rs_start "$id" || exit 1; fi
        fi
        _rs_binding "$id" "$owner" "$running" && _rs_policy "$id" "$policy" || exit 1
    done
}

_rs_remove_original() {
    current=$(_rs_id "igm-route-old-$token-$2") || return 1
    [ -n "$current" ] || return 0
    [ "$current" = "$1" ] && _rs_docker rm "$current" >/dev/null
}

_rs_rehydrate() {
    printf '%s\n' "$members" | while read -r id name running policy; do
        current=$(_rs_id "$name") && [ -n "$current" ] && [ "$current" != "$id" ] || exit 1
        [ "$(_rs_docker inspect -f '{{index .Config.Labels "igm.route.switch"}}' "$current")" = "$token" ] || exit 1
        [ "$id" = "$owner" ] || { _rs_stop "$current" && _rs_binding "$current" "$next" false; } || exit 1
    done || return 1
    guard_ensure_ready && _rs_start_owner "$next" && _rs_verify && _rs_cap_resume "$next" && _rs_resume_copies
}

_rs_resume_copies() {
    printf '%s\n' "$members" | while read -r id name running policy; do
        current=$(_rs_id "$name") && [ -n "$current" ] || exit 1
        [ "$(_rs_docker inspect -f '{{index .Config.Labels "igm.route.switch"}}' "$current")" = "$token" ] || exit 1
        if [ "$id" != "$owner" ]; then
            [ "$resume_apps" = true ] || running=false
            if [ "$running" = true ]; then _rs_start "$current" || exit 1; fi
        fi
        _rs_binding "$current" "$next" "$running" || exit 1
    done
}

_rs_finish() {
    next=$(_rs_id "$tunnel") && [ -n "$next" ] && [ "$next" != "$owner" ] || return 1
    if [ "${1:-}" = replay ]; then _rs_rehydrate || return 1; fi
    printf '%s\n' "$members" | while read -r id name running policy; do
        current=$(_rs_id "$name") && [ -n "$current" ] || exit 1
        [ "$(_rs_docker inspect -f '{{index .Config.Labels "igm.route.switch"}}' "$current")" = "$token" ] || exit 1
        [ "$id" = "$owner" ] || [ "$resume_apps" = true ] || running=false
        _rs_binding "$current" "$next" "$running" && _rs_policy "$current" "$policy" || exit 1
    done || return 1
    printf '%s\n' "$members" | while read -r id name running policy; do
        [ "$id" = "$owner" ] || _rs_remove_original "$id" "$name" || exit 1
    done && _rs_remove_original "$owner" "$tunnel"
}

_rs_load() {
    jq -e --arg engine "$engine" --arg set "$setno" --arg tunnel "$tunnel" '
        def id: type == "string" and test("^[0-9a-f]{64}\\z");
        .version == 2 and .engine == $engine and .set == $set and
        (.members | length >= 2 and length <= 64) and .members[0].name == $tunnel and
        all(.members[]; (.id|id) and (.name|test("^[a-zA-Z0-9][a-zA-Z0-9_.-]{0,127}\\z")) and (.running|type == "boolean")) and
        (.updater == null or ((.updater.id|id) and (.updater.running|type == "boolean"))) and
        (.cap_pending|type == "boolean") and has("cap") and
        (.cap == null or (.cap_pending == false and (.cap.bytes|type == "number" and . >= 0 and . == floor) and
            (.cap.month|test("^[0-9]{4}-[0-9]{2}\\z")) and (.cap.capped == 0 or .cap.capped == 1)))' "$journal" >/dev/null || return 1
    token=$(jq -er '.token | select(test("^[0-9a-f]{16}$"))' "$journal") || return 1
    members=$(jq -er '.members[] | [.id,.name,.running,.policy] | @tsv' "$journal") && [ -n "$members" ] || return 1
    owner=$(jq -er '.members[0].id' "$journal") || return 1
    ids=$(printf '%s\n' "$members" | cut -f1 | sort)
    updater=$(jq -er '.updater.id // ""' "$journal")
}

_rs_clear() {
    if [ -n "$updater" ]; then
        if [ "$(jq -r .updater.running "$journal")" = true ]; then _rs_start "$updater" || return 1; fi
        _rs_policy "$updater" always || return 1
    fi
    mv "$lock" "$lock.retired-$token" && sync && rm -rf "$lock.retired-$token"
}

proxy_switch_run() (
    set +ax
    umask 077
    setno=$1 tunnel=tun2socks-$1
    proxy_valid_set "$setno" || return 1
    unset url extra
    IFS= read -r url || return 1
    [ "${#url}" -le 2048 ] || return 1
    case "$url" in socks5://?*) ;; *) return 1 ;; esac
    case "$url" in *[[:space:][:cntrl:]]*) return 1 ;; esac
    if IFS= read -r extra || [ -n "${extra:-}" ]; then return 1; fi
    proxy_switch_preflight <<EOF || return 1
$url
EOF
    _rs_connect || return 1
    lock=$(proxy_lifecycle_lock) || return 1
    exec 9>>"$lock.fence"
    _proxy_lifecycle_fence && [ ! -e "$lock" ] || return 1
    token=$(od -An -N8 -tx1 /dev/urandom | tr -d ' \n') || return 1
    if proxy_caps_blocked "$setno" || ! guard_ensure_ready; then return 1; fi
    snapshot=$(_rs_snapshot) && updater=$(_rs_updater) || return 1
    watcher=null
    if [ -n "$updater" ]; then
        watcher=$(_rs_docker inspect "$updater" | jq -ce '.[0] | select(.HostConfig.RestartPolicy.Name == "always") | {id:.Id,running:.State.Running}') || return 1
    fi
    pending=false
    if proxy_caps_config "$setno" >/dev/null; then
        proxy_caps_usage "$setno" >/dev/null || return 1
        pending=true
    fi
    stage=$(mktemp -d "$lock.prepare.XXXXXXXX") || return 1
    journal=$stage/route.json
    printf '%s\n' "$snapshot" | jq -ce --argjson watcher "$watcher" --argjson pending "$pending" '
        .updater=$watcher | .cap_pending=$pending | .cap=null' > "$journal" && _rs_load && sync || return 1
    mv "$stage" "$lock" || return 1
    journal=$lock/route.json
    sync || return 2
    if _rs_apply; then
        _rs_finish && _rs_clear || return 2
    elif [ ! -e "$lock/mutating" ]; then
        _rs_clear || return 2
        return 1
    elif [ ! -e "$lock/committed" ] && _rs_rollback && _rs_clear; then
        printf 'igm proxy: switch rejected; previous route restored\n' >&2
        return 1
    else
        printf 'igm proxy: switch needs recovery; lifecycle lock retained\n' >&2
        return 2
    fi
)

proxy_switch_recover() (
    umask 077
    setno=$1 tunnel=tun2socks-$1
    proxy_valid_set "$setno" || return 1
    _rs_connect && lock=$(proxy_lifecycle_lock) || return 1
    journal=$lock/route.json
    exec 9>>"$lock.fence"
    _proxy_lifecycle_fence || return 1
    [ -f "$journal" ] && _rs_load || return 1
    if [ -n "$updater" ]; then _rs_stop "$updater" || return 2; fi
    if [ -e "$lock/committed" ]; then
        if _rs_finish replay; then _rs_clear; return $?; fi
    elif [ ! -e "$lock/mutating" ] || _rs_rollback; then
        _rs_clear
        return $?
    fi
    return 2
)
