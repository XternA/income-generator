#!/bin/sh

set +ax
umask 077
LC_ALL=C
export LC_ALL

fail() {
    printf 'igm proxy preflight: %s\n' "$1" >&2
    exit 1
}

[ "$#" -eq 0 ] && [ ! -t 0 ] || fail 'supply one SOCKS5 URL on stdin, not as an argument or at the terminal'
unset PROXY_URL candidate_url extra_line authority endpoint
IFS= read -r candidate_url || [ -n "$candidate_url" ] || fail 'expected a SOCKS5 URL on stdin'
if IFS= read -r extra_line || [ -n "$extra_line" ]; then
    fail 'expected exactly one line on stdin'
fi
case "$candidate_url" in
    *[[:space:][:cntrl:]]*) fail 'invalid SOCKS5 URL' ;;
    socks5://?*) ;;
    *) fail 'expected a socks5:// URL' ;;
esac
authority=${candidate_url#socks5://}
case "$authority" in */*|*\?*|*\#*|*@*@*) fail 'invalid SOCKS5 authority' ;; esac
endpoint=${authority##*@}
host=${endpoint%:*}
port=${endpoint##*:}
case "$host" in
    "$endpoint"|'') fail 'expected a SOCKS5 host and port' ;;
    \[*:*\]) ;;
    *[!a-zA-Z0-9.-]*) fail 'invalid SOCKS5 host' ;;
esac
case "$port" in ''|*[!0-9]*|??????*) fail 'invalid SOCKS5 port' ;; esac
[ "$port" -ge 1 ] && [ "$port" -le 65535 ] || fail 'invalid SOCKS5 port'

root=$(CDPATH='' cd -- "$(dirname -- "$0")/../.." && pwd) || exit 1
work=$(mktemp -d "${TMPDIR:-/tmp}/igm-preflight.XXXXXXXXXX") || fail 'could not create temporary workspace'
container_id=
launch_attempted=false
probe_result=

owned_id() {
    info=$("$CONTAINER_ALIAS" inspect --type container -f '{{.Id}} {{index .Config.Labels "igm.preflight.owner"}}' "$tunnel" 2>/dev/null) || return 1
    [ "${info#* }" = "$token" ] || return 1
    id=${info%% *}
    case "$id" in ''|*[!0-9a-f]*) return 1 ;; esac
    [ "${#id}" -eq 64 ] || return 1
    printf '%s\n' "$id"
}

cleanup() {
    result=$?
    trap - 0
    trap '' HUP INT TERM
    if [ "$launch_attempted" = true ]; then
        if [ -z "$container_id" ]; then
            container_id=$(owned_id) || container_id=
        fi
        if [ -n "$container_id" ] && ! "$CONTAINER_ALIAS" rm -f "$container_id" >/dev/null 2>&1; then
            printf 'igm proxy preflight: could not remove owned candidate %s\n' "$container_id" >&2
            result=1
        fi
    fi
    rm -rf -- "$work" || result=1
    if [ "$result" -eq 0 ] && [ -n "${probe_result:-}" ]; then
        printf '%s\n' "$probe_result"
    fi
    exit "$result"
}
trap cleanup 0
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

IGM_HOME=$work/home
mkdir "$IGM_HOME" || fail 'could not create isolated IGM_HOME'
export IGM_HOME
unset COMPOSE_FILE COMPOSE_PROJECT_NAME COMPOSE_ENV_FILES COMPOSE_PROFILES
. "$root/scripts/runtime/container-config.sh"

token=${work##*.}
case "$token" in ''|*[!a-zA-Z0-9]*) fail 'could not allocate candidate identity' ;; esac
serial=$(printf '%s' "$token" | od -An -v -tu1 | awk '{for (i=1; i<=NF; i++) printf "%03d", $i}')
[ -n "$serial" ] || fail 'could not allocate candidate identity'
project=igm-preflight-$serial
tunnel=$project
manifest=$work/compose.preflight.yml

awk -v tunnel="$tunnel" -v token="$token" -v cpus="$HELPER_CPUS" \
    -v mem="$HELPER_MEMORY" -v res="$HELPER_MEMORY_RESERVATION" '
    /^services:$/ { print; next }
    /^    tun2socks(-[0-9]+)?:$/ { print "    tun2socks:"; services++; next }
    /^    [^ ]/ || /^[^ ]/ { invalid=1; next }
    /^        [^ ]/ {
        key=$1
        if (key == "container_name:") { print "        container_name: " tunnel; names++; next }
        if (key == "hostname:") { print "        hostname: " tunnel; next }
        if (key == "restart:") { print "        restart: \"no\""; next }
        if (key == "labels:") {
            print "        labels:\n            - igm.preflight.owner=" token
            print "        tmpfs:\n            - /run/igm-preflight:mode=0700"
            next
        }
        if (key == "logging:") { print "        logging:\n            driver: none"; next }
        if (key == "cpus:") { print "        cpus: " cpus; next }
        if (key == "mem_limit:") { print "        mem_limit: " mem; next }
        if (key == "mem_reservation:") { print "        mem_reservation: " res; next }
        if (key !~ /^(image|environment|entrypoint|healthcheck|cap_add|security_opt|pids_limit|network_mode|dns|devices):$/) {
            invalid=1; next
        }
        if (key == "network_mode:") {
            if (NF != 2 || $2 != "${IGM_PROXY_NETWORK:-bridge}") invalid=1
            print "        network_mode: bridge"; bridge++; next
        }
        print; next
    }
    key == "labels:" || key == "logging:" { next }
    key == "environment:" && $1 == "PROXY:" { next }
    key == "entrypoint:" && $1 == "iptables" && !bootstrap {
        bootstrap=1
        print "                for tick in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15; do [ ! -f /run/igm-preflight/url ] || break; sleep 1; done;"
        print "                IFS= read -r PROXY < /run/igm-preflight/url &&"
        print "                rm -f /run/igm-preflight/url && export PROXY &&"
    }
    { print }
    END { if (invalid || services != 1 || names != 1 || bridge != 1 || bootstrap != 1) exit 1 }
' "$root/compose/compose.proxy.yml" > "$manifest" || fail 'unsupported proxy Compose template'

. "$root/scripts/proxy/proxy-exit-probe.sh"

launch_attempted=true
(
    trap '' HUP INT TERM
    runtime_compose --env-file /dev/null -p "$project" -f "$manifest" run \
        --detach --no-deps -T --name "$tunnel" tun2socks
) </dev/null >/dev/null 2>&1 \
    || fail 'could not launch candidate tunnel'
container_id=$(owned_id) || fail 'could not confirm candidate ownership'

printf '%s\n' "$candidate_url" | "$CONTAINER_ALIAS" exec -i "$container_id" sh -ec '
    umask 077
    cat > /run/igm-preflight/input
    mv /run/igm-preflight/input /run/igm-preflight/url
' >/dev/null 2>&1 || fail 'could not supply candidate credentials'
unset candidate_url authority endpoint

proxy_wait_tunnel "$tunnel" >/dev/null 2>&1 || fail 'candidate tunnel did not become healthy'
probe_result=$(proxy_exit_probe "$tunnel" 2>/dev/null) || fail 'candidate tunnel failed exit verification'
