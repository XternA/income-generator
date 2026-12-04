#!/bin/sh

PROXY_PROBE_URL="https://1.1.1.1/cdn-cgi/trace"
PROXY_PROBE_DIR="${IGM_HOME}/.proxy-state"

_proxy_probe_fetch() {
    _out=$("$CONTAINER_ALIAS" run --rm --network "$1" --entrypoint sh "$2" \
        -c "wget -qO- -T 10 '$PROXY_PROBE_URL'" 2>/dev/null) || return 1
    printf '%s\n' "$_out" | LC_ALL=C awk '
        /^ip=/ { n++; ip = substr($0, 4) }
        END {
            if (!n || (n == 1 && ip == "")) exit 1
            if (n != 1 || ip ~ /[^0-9A-Fa-f:.]/) exit 2
            print ip
        }'
}

_proxy_probe_public() {
    printf '%s\n' "$1" | LC_ALL=C awk '
        function ipv4(ip, octets,    i) {
            if (split(ip, octets, /\./) != 4) return 0
            for (i = 1; i <= 4; i++) {
                if (octets[i] !~ /^(0|[1-9][0-9]?[0-9]?)$/ || octets[i] + 0 > 255) return 0
            }
            return 1
        }
        function hextets(part, groups,    n, i) {
            if (part == "") return 0
            n = split(part, groups, ":")
            for (i = 1; i <= n; i++) {
                if (groups[i] !~ /^[0-9a-f]+$/ || length(groups[i]) > 4) return -1
                groups[i] = substr("0000" groups[i], length(groups[i]) + 1)
            }
            return n
        }
        NR == 1 { ip = tolower($0) }
        END {
            if (NR != 1 || ip ~ /[^0-9a-f:.]/) exit 1
            if (ip !~ /:/) {
                if (!ipv4(ip, octets)) exit 1
                a = octets[1] + 0; b = octets[2] + 0
                if (a == 0 || a == 10 || a == 127 || a >= 224 ||
                    (a == 169 && b == 254) || (a == 172 && b >= 16 && b <= 31) ||
                    (a == 192 && b == 168) || (a == 100 && b >= 64 && b <= 127)) exit 1
                print ip
                exit
            }
            if (ip !~ /^[23][0-9a-f][0-9a-f][0-9a-f]:/) exit 1
            if (ip ~ /\./) {
                tail = ip; sub(/^.*:/, "", tail)
                if (!ipv4(tail, octets)) exit 1
                sub(/[^:]+$/, sprintf("%x:%x", octets[1]*256+octets[2], octets[3]*256+octets[4]), ip)
            }
            gap = index(ip, "::")
            n = hextets(gap ? substr(ip, 1, gap - 1) : ip, left)
            m = hextets(gap ? substr(ip, gap + 2) : "", right)
            if (n < 1 || m < 0 || (gap ? n + m >= 8 : n != 8)) exit 1
            key = ""
            for (i = 1; i <= n; i++) key = key ":" left[i]
            for (i = n + m; i < 8; i++) key = key ":0000"
            for (i = 1; i <= m; i++) key = key ":" right[i]
            print key
        }'
}

_proxy_probe_snapshot() {
    _snapshot=$("$CONTAINER_ALIAS" inspect --type container -f \
        '{{.Name}} {{.Id}} {{.Image}} {{.State.StartedAt}} {{.State.Running}} {{.State.Status}} {{if .State.Health}}{{.State.Health.Status}}{{end}}' \
        "$1" 2>/dev/null) || return 1
    case "$_snapshot" in
        "/$1 "*' true running healthy') ;;
        *) return 1 ;;
    esac
    _identity=${_snapshot#* }
    _identity=${_identity% true running healthy}
    _id=${_identity%% *}
    _rest=${_identity#* }
    _image=${_rest%% *}
    _digest=${_image#sha256:}
    [ "$_image" = "sha256:$_digest" ] && [ "${#_digest}" -eq 64 ] || return 1
    case "$_digest" in *[!0123456789abcdef]*) return 1 ;; esac
    _started=${_rest#* }
    case "$_id" in *[!0123456789abcdef]*) return 1 ;; esac
    [ "${#_id}" -eq 64 ] || return 1
    case "$_started" in
        ''|*[!0123456789TZ.:+-]*|0001-01-01T00:00:00Z) return 1 ;;
    esac
    printf '%s\n' "$_started" | LC_ALL=C grep -Eq \
        '^[0-9]{4}-(0[1-9]|1[0-2])-(0[1-9]|[12][0-9]|3[01])T([01][0-9]|2[0-3]):[0-5][0-9]:[0-5][0-9](\.[0-9]{1,9})?(Z|[+-]([01][0-9]|2[0-3]):[0-5][0-9])$' || return 1
    printf '%s\n' "$_identity"
}

_proxy_probe_write() (
    _checked_at=$(date +%s) || return 1
    case "$_checked_at" in ''|*[!0123456789]*|0?*) return 1 ;; esac
    mkdir -p "$PROXY_PROBE_DIR" || return 1
    _state="$PROXY_PROBE_DIR/$1.json"
    [ ! -d "$_state" ] || return 1
    _tmp=$(mktemp "$_state.tmp.XXXXXX") || return 1
    if {
        printf '{"tunnel":"%s","ok":%s,"exit_ip":"%s","host_ip":"%s","checked_at":%s,"error":"%s"' \
            "$1" "$2" "$3" "$4" "$_checked_at" "$5" &&
        { [ "$2" = false ] || printf ',"container_id":"%s","started_at":"%s"' "$6" "$7"; } &&
        printf '}\n'
    } > "$_tmp" && mv -f "$_tmp" "$_state"; then
        return 0
    fi
    rm -f "$_tmp"
    return 1
)

_proxy_probe_refuse() {
    if ! _proxy_probe_write "$1" false "$2" "$3" "$4"; then
        printf 'igm proxy: cannot record probe state for %s\n' "$1" >&2
    fi
    printf 'igm proxy: %s: %s; refusing to start its applications\n' "$1" "$4" >&2
    return 1
}

proxy_wait_tunnel() {
    _i=0
    while [ "$_i" -lt 30 ]; do
        _health=$("$CONTAINER_ALIAS" inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{end}}' "$1" 2>/dev/null)
        [ "$_health" = healthy ] && return 0
        sleep 1
        _i=$((_i + 1))
    done
    return 1
}

proxy_exit_probe() (
    _tunnel=${1:-}
    case "$_tunnel" in
        ''|[!ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789]*|*[!ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_.-]*)
            printf 'igm proxy: invalid tunnel name; refusing\n' >&2
            return 1 ;;
    esac
    _before=$(_proxy_probe_snapshot "$_tunnel") || {
        _proxy_probe_refuse "$_tunnel" '' '' 'tunnel is not healthy or identity is unavailable'
        return 1
    }
    _id=${_before%% *}
    _rest=${_before#* }
    _image=${_rest%% *}
    _started=${_rest#* }
    _exit_ip=$(_proxy_probe_fetch "container:$_id" "$_image") || {
        if [ "$?" -eq 2 ]; then
            _proxy_probe_refuse "$_tunnel" '' '' 'private or invalid exit ip'
        else
            _proxy_probe_refuse "$_tunnel" '' '' 'no exit ip'
        fi
        return 1
    }
    _exit_key=$(_proxy_probe_public "$_exit_ip") || {
        _proxy_probe_refuse "$_tunnel" '' '' 'private or invalid exit ip'
        return 1
    }
    if ! _host_ip=$(_proxy_probe_fetch bridge "$_image") || ! _host_key=$(_proxy_probe_public "$_host_ip"); then
        _proxy_probe_refuse "$_tunnel" "$_exit_ip" '' 'host ip unavailable'
        return 1
    fi
    if [ "$_exit_key" = "$_host_key" ]; then
        _proxy_probe_refuse "$_tunnel" "$_exit_ip" "$_host_ip" 'exit ip matches host'
        return 1
    fi
    if ! _after=$(_proxy_probe_snapshot "$_tunnel") || [ "$_after" != "$_before" ]; then
        _proxy_probe_refuse "$_tunnel" "$_exit_ip" "$_host_ip" 'tunnel changed or is not healthy'
        return 1
    fi
    if ! _proxy_probe_write "$_tunnel" true "$_exit_ip" "$_host_ip" '' "$_id" "$_started"; then
        printf 'igm proxy: cannot record probe state for %s; refusing\n' "$_tunnel" >&2
        return 1
    fi
    printf 'igm proxy: %s exit %s\n' "$_tunnel" "$_exit_ip"
)

proxy_probe_all() {
    _failed=0
    for _tunnel in $("$CONTAINER_ALIAS" ps --format '{{.Names}}' --filter name=tun2socks 2>/dev/null); do
        proxy_exit_probe "$_tunnel" || _failed=1
    done
    [ "$_failed" = 0 ]
}
