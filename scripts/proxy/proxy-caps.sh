#!/bin/sh

PROXY_CAPS_FILE="${IGM_HOME}/.proxy-caps"
PROXY_CAPS_STATE="${IGM_HOME}/.proxy-caps.state"

proxy_caps_config() {
    [ -f "$PROXY_CAPS_FILE" ] || return 1
    _cfg=$(awk -F= -v s="$1" '$1 == s { print $2; exit }' "$PROXY_CAPS_FILE")
    [ -n "$_cfg" ] || return 1
    printf '%s\n' "$_cfg"
}

proxy_caps_state() {
    [ -f "$PROXY_CAPS_STATE" ] || return 1
    awk -v s="$1" '$1 == s { print $2, $3, $4; found=1; exit } END { if (!found) exit 1 }' "$PROXY_CAPS_STATE"
}

_proxy_caps_record() (
    file=$1 separator=$2 route=$3
    shift 3
    mkdir -p "$IGM_HOME" || return 1
    tmp=$(mktemp "$file.tmp.XXXXXXXX") || return 1
    trap 'rm -f "$tmp"' 0
    if [ -e "$file" ]; then
        [ -f "$file" ] && awk -F "$separator" -v route="$route" '$1 != route' "$file" > "$tmp" || return 1
    fi
    if [ "$#" != 0 ]; then printf '%s\n' "$1" >> "$tmp" || return 1; fi
    mv "$tmp" "$file"
)

proxy_caps_state_write() {
    _proxy_caps_record "$PROXY_CAPS_STATE" ' ' "$1" "$1 $2 $3 $4"
}

proxy_caps_raw() {
    stats=$("$CONTAINER_ALIAS" stats --no-stream --format '{{.Name}} {{.NetIO}}' "tun2socks-$1" 2>/dev/null) || return 1
    printf '%s\n' "$stats" | LC_ALL=C awk -v tunnel="tun2socks-$1" '
        function bytes(value,    unit, power, factor) {
            if (value !~ /^[0-9]+([.][0-9]+)?([kKMGTPE]i?)?B$/) exit 1
            unit = value; sub(/^[0-9.]+/, "", unit)
            if (unit == "B") return value + 0
            power = index("KMGTPE", toupper(substr(unit, 1, 1)))
            factor = unit ~ /iB$/ ? 1024 : 1000
            return (value + 0) * factor ^ power
        }
        $1 == tunnel && NF == 4 && $3 == "/" {
            total = bytes($2) + bytes($4); seen++
        }
        END { if (seen != 1 || total >= 9223372036854775808) exit 1; printf "%.0f\n", total }'
}

proxy_caps_usage() {
    _set=$1
    _raw=$(proxy_caps_raw "$_set") || _raw=
    _month_now=$(date +%Y-%m)
    if ! _state=$(proxy_caps_state "$_set"); then
        [ -n "$_raw" ] || return 1
        proxy_caps_state_write "$_set" "$_raw" "$_month_now" 0 || return 1
        echo 0
        return 0
    fi
    read -r _base _month _capped <<EOF
$_state
EOF
    _reset_day=$(proxy_caps_config "$_set" | cut -d, -f3)
    if [ "$_month" != "$_month_now" ] && [ "$(date +%d)" -ge "${_reset_day:-1}" ]; then
        proxy_caps_state_write "$_set" "${_raw:--1}" "$_month_now" 0 || return 1
        _base=$_raw
    elif [ -n "$_raw" ] && { [ "$_base" = -1 ] || [ "$_raw" -lt "$_base" ]; }; then
        proxy_caps_state_write "$_set" "$_raw" "$_month" "$_capped" || return 1
        _base=$_raw
    fi
    [ -n "$_raw" ] || return 1
    echo $((_raw - _base))
}

proxy_caps_limit() {
    printf '%s\n' "$1" | awk -F, '{ printf "%.0f", $1 * 1073741824 * ($2 == "" ? 100 : $2) / 100 }'
}

proxy_caps_allow() {
    _set=$1
    _cfg=$(proxy_caps_config "$_set") || return 2
    _usage=$(proxy_caps_usage "$_set") || _usage=
    _state=$(proxy_caps_state "$_set") || _state=
    [ "${_state##* }" != 1 ] || return 1
    [ -n "$_usage" ] || return 2
    _limit=$(proxy_caps_limit "$_cfg") || return 1
    [ "$_usage" -ge "$_limit" ] && return 1
    return 0
}

proxy_caps_blocked() {
    proxy_caps_allow "$1"
    [ $? = 1 ]
}

_proxy_caps_stop_set() (
    names=$("$CONTAINER_ALIAS" ps --format '{{.Names}}' --filter "label=com.docker.compose.project=proxy-app-$1") || return 1
    status=0
    for name in $names; do
        [ "$name" = "tun2socks-$1" ] || "$CONTAINER_ALIAS" stop -t 5 "$name" >/dev/null || status=1
    done
    exit "$status"
)

proxy_caps_enforce() (
    route=$1
    allowed=0
    proxy_caps_allow "$route" || allowed=$?
    [ "$allowed" != 2 ] || printf 'igm proxy: set %s usage is unavailable; cap not enforced this cycle\n' "$route" >&2
    case "$allowed" in 0|2) return 0 ;; esac
    state=$(proxy_caps_state "$route") || return 1
    set -- $state
    [ "$#" = 3 ] || return 1
    status=0
    if [ "$3" != 1 ]; then
        proxy_caps_state_write "$route" "$1" "$2" 1 || status=1
    fi
    _proxy_caps_stop_set "$route" || return 1
    [ "$3" = 1 ] || printf 'igm proxy: set %s reached its traffic cap; applications stopped\n' "$route" >&2
    return "$status"
)

proxy_caps_sets() {
    [ -f "$PROXY_CAPS_FILE" ] || return 1
    awk -F= 'NF >= 2 { print $1 }' "$PROXY_CAPS_FILE"
}

proxy_caps_status() (
    sets=$(proxy_caps_sets) || { [ ! -e "$PROXY_CAPS_FILE" ] || return 1; sets=; }
    if [ -z "$sets" ]; then printf 'No traffic caps configured.\n'; return 0; fi
    for route in $sets; do
        cfg=$(proxy_caps_config "$route") || return 1
        IFS=, read -r gb stop day <<EOF
$cfg
EOF
        if usage=$(proxy_caps_usage "$route"); then
            used=$(awk -v bytes="$usage" 'BEGIN { printf "%.2f", bytes / 1073741824 }')
        else
            used='usage unavailable'
        fi
        state=$(proxy_caps_state "$route") || state=
        suffix=
        [ "${state##* }" != 1 ] || suffix=' [capped]'
        printf 'Set %s: %s / %s GB (%s%% stop, reset day %s)%s\n' "$route" "$used" "$gb" "$stop" "$day" "$suffix"
    done
)

proxy_caps_check() (
    [ -e "$PROXY_CAPS_FILE" ] || return 0
    sets=$(proxy_caps_sets) || return 1
    status=0
    for route in $sets; do
        proxy_valid_set "$route" && proxy_caps_enforce "$route" || status=1
    done
    return "$status"
)

proxy_caps_set() (
    if [ "$#" != 2 ] || ! proxy_valid_set "$1"; then
        printf 'usage: igm proxy caps set <set> <gb[,stop%%[,reset_day]]>\n' >&2
        return 1
    fi
    spec=$(LC_ALL=C awk -v spec="$2" 'BEGIN {
        if (spec !~ /^([0-9]+([.][0-9]+)?|[.][0-9]+)(,[0-9]+(,[0-9]+)?)?$/) exit 1
        n = split(spec, values, ",")
        gb = values[1]; stop = n > 1 ? values[2] + 0 : 100; day = n > 2 ? values[3] + 0 : 1
        if (gb + 0 <= 0 || gb + 0 >= 8589934592 || stop < 1 || stop > 100 || day < 1 || day > 31) exit 1
        printf "%s,%d,%d", gb, stop, day
    }') || { printf 'igm proxy: expected a positive GB limit, stop percentage 1–100 and reset day 1–31\n' >&2; return 1; }
    _proxy_caps_record "$PROXY_CAPS_FILE" '=' "$1" "$1=$spec" || return 1
    if command -v proxy_caps_service_install >/dev/null 2>&1; then
        proxy_caps_service_install || { printf 'igm proxy: cap saved but timer installation failed\n' >&2; return 1; }
    fi
    IFS=, read -r gb stop day <<EOF
$spec
EOF
    printf 'Set %s: cap %s GB, stop at %s%%, reset day %s\n' "$1" "$gb" "$stop" "$day"
)

proxy_caps_clear() {
    [ "$#" = 1 ] && proxy_valid_set "$1" || { printf 'usage: igm proxy caps clear <set>\n' >&2; return 1; }
    if [ -e "$PROXY_CAPS_FILE" ]; then _proxy_caps_record "$PROXY_CAPS_FILE" '=' "$1" || return 1; fi
    if [ -e "$PROXY_CAPS_STATE" ]; then _proxy_caps_record "$PROXY_CAPS_STATE" ' ' "$1" || return 1; fi
    if [ ! -s "$PROXY_CAPS_FILE" ] && command -v proxy_caps_service_remove >/dev/null 2>&1; then
        proxy_caps_service_remove || return 1
    fi
    printf 'Set %s: traffic cap cleared\n' "$1"
}

proxy_caps_command() {
    case "${1:-status}" in
        status) proxy_caps_status ;;
        check) proxy_caps_check ;;
        set) shift; proxy_caps_set "$@" ;;
        clear) shift; proxy_caps_clear "$@" ;;
        *) printf 'usage: igm proxy caps [status|check|set <set> <gb[,stop[,day]]>|clear <set>]\n' >&2; return 1 ;;
    esac
}
