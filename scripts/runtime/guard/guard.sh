#!/bin/sh

[ -n "${__GUARD_SH_CACHED:-}" ] && return
__GUARD_SH_CACHED=1

IGM_GUARD_VERSION=${IGM_GUARD_VERSION:-1.0.0}
IGM_GUARD_IMAGE=${IGM_GUARD_IMAGE:-ghcr.io/xterna/igm-guard:$IGM_GUARD_VERSION}
export IGM_GUARD_BRIDGE=${IGM_GUARD_BRIDGE:-igm-guard}
IGM_GUARD_TABLE=${IGM_GUARD_TABLE:-igm_guard}
IGM_GUARD_PROBE_HOST=${IGM_GUARD_PROBE_HOST:-1.1.1.1}
_guard_myst_service=mysterium

if [ -n "${ROOT_DIR:-}" ] && [ -f "$ROOT_DIR/scripts/runtime/guard/guard-boot-service.sh" ]; then
    . "$ROOT_DIR/scripts/runtime/guard/guard-boot-service.sh"
fi

# POSIX sh does not expose the pathname of a dotted script. Keep the standalone
# render, state and Compose helpers usable without a checkout root.
if [ -n "${ROOT_DIR:-${IGM_ROOT:-}}" ]; then
    . "${ROOT_DIR:-$IGM_ROOT}/scripts/runtime/guard/guard-network-migration.sh"
    . "${ROOT_DIR:-$IGM_ROOT}/scripts/runtime/guard/guard-proxy-migration.sh"
    . "${ROOT_DIR:-$IGM_ROOT}/scripts/runtime/guard/guard-diagnostics.sh"
fi

guard_run() {
    _guard_network=$1
    _guard_entry=$2
    shift 2
    "$CONTAINER_ALIAS" run --rm -i \
        --network "$_guard_network" --entrypoint "$_guard_entry" \
        --cap-drop ALL \
        --cap-add NET_ADMIN \
        --cap-add NET_RAW \
        --security-opt no-new-privileges \
        --read-only \
        --tmpfs /run:size=1m \
        --tmpfs /tmp:size=1m \
        --memory "$HELPER_MEMORY" \
        --memory-swap "$HELPER_MEMORY" \
        --cpus "$HELPER_CPUS" \
        --pids-limit "$HELPER_PIDS" \
        -e IGM_GUARD_BRIDGE="$IGM_GUARD_BRIDGE" \
        -e IGM_GUARD_TABLE="$IGM_GUARD_TABLE" \
        -e IGM_GUARD_BACKEND="${IGM_GUARD_BACKEND:-}" \
        "$IGM_GUARD_IMAGE" "$@"
}

guard_helper() {
    guard_run "${IGM_GUARD_HELPER_NETWORK:-host}" /igm-guard "$@"
}

guard_backend() {
    guard_helper detect
}

guard_valid_bridge() {
    case "$IGM_GUARD_BRIDGE" in
        ''|*[!A-Za-z0-9_.-]*) return 1 ;;
    esac
    [ "${#IGM_GUARD_BRIDGE}" -le 15 ]
}

guard_valid_list() {
    _guard_list=$(printf '%s' "$1" | tr ' ' ',')
    case "$_guard_list" in
        *[!0-9./,]*) return 1 ;;
    esac
}

guard_ensure_bridge() {
    guard_valid_bridge || {
        printf 'igm guard: invalid bridge name: %s\n' "$IGM_GUARD_BRIDGE" >&2
        return 1
    }
    if ! "$CONTAINER_ALIAS" network inspect "$IGM_GUARD_BRIDGE" >/dev/null 2>&1; then
        "$CONTAINER_ALIAS" network create \
            --driver bridge \
            --opt "com.docker.network.bridge.name=$IGM_GUARD_BRIDGE" \
            --opt com.docker.network.bridge.enable_ip_masquerade=false \
            --opt com.docker.network.bridge.enable_icc=false \
            "$IGM_GUARD_BRIDGE" >/dev/null || return 1
    fi
}

guard_subnet() {
    guard_ensure_bridge || return 1
    "$CONTAINER_ALIAS" network inspect -f '{{range .IPAM.Config}}{{.Subnet}}{{end}}' "$IGM_GUARD_BRIDGE"
}

_guard_hostinfo() {
    if [ "${1:-}" != strict ]; then guard_helper hostinfo; return; fi
    # 1.0.0 hostinfo uses pipelines that mask ip failures. Do not interpret a
    # failed address/route read as a request to remove the corresponding rules.
    guard_run "${IGM_GUARD_HELPER_NETWORK:-host}" /bin/sh -ec '
        ip -4 -o addr show scope global > /tmp/addrs
        ip -4 route show > /tmp/routes
        awk "$1" /tmp/addrs
        awk "$2" /tmp/routes
        awk "$3" /etc/resolv.conf
    ' guard '{sub(/\/.*/, "", $4); print "HOST_IP", $4}' \
        '$2 == "dev" && $1 != "default" {print "CONNECTED", $1}' \
        '$1 == "nameserver" && $2 !~ /:/ {print "DNS", $2}'
}

guard_load_hostinfo() {
    _guard_tmp=$(mktemp) || return 1
    if ! _guard_hostinfo "${1:-}" > "$_guard_tmp"; then
        rm -f "$_guard_tmp"
        return 1
    fi
    GUARD_HOST_IPS=""
    GUARD_CONNECTED=""
    GUARD_DNS=""
    while IFS=' ' read -r kind value; do
        case "$kind" in
            HOST_IP) GUARD_HOST_IPS="$GUARD_HOST_IPS $value" ;;
            CONNECTED) GUARD_CONNECTED="$GUARD_CONNECTED $value" ;;
            DNS) GUARD_DNS="$GUARD_DNS $value" ;;
        esac
    done < "$_guard_tmp"
    rm -f "$_guard_tmp"
    GUARD_HOST_IPS=${GUARD_HOST_IPS# }
    GUARD_CONNECTED=${GUARD_CONNECTED# }
    GUARD_DNS=${GUARD_DNS# }
}

guard_prepare() {
    _guard_subnet=${IGM_GUARD_SUBNET:-$(guard_subnet)} || return 1
    [ -n "$_guard_subnet" ] || {
        printf 'igm guard: bridge %s has no IPv4 subnet\n' "$IGM_GUARD_BRIDGE" >&2
        return 1
    }
    guard_valid_list "$_guard_subnet" || {
        printf 'igm guard: invalid subnet: %s\n' "$_guard_subnet" >&2
        return 1
    }

    _guard_dns=${IGM_GUARD_DNS-${GUARD_DNS-}}
    _guard_hosts=${IGM_GUARD_HOST_IPS-${GUARD_HOST_IPS-}}
    _guard_wan=${IGM_GUARD_WAN_IP-}
    _guard_connected=${IGM_GUARD_CONNECTED-${GUARD_CONNECTED-}}

    guard_valid_list "$_guard_dns" || _guard_dns=""
    guard_valid_list "$_guard_hosts" || _guard_hosts=""
    guard_valid_list "$_guard_wan" || _guard_wan=""
    guard_valid_list "$_guard_connected" || _guard_connected=""
}

guard_render_nft() {
    printf 'table ip %s {\n' "$IGM_GUARD_TABLE"
    printf '  set blocked4 { type ipv4_addr; flags interval; auto-merge; elements = { 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16, 100.64.0.0/10, 169.254.0.0/16 } }\n'
    [ -n "$_guard_dns" ] && printf '  set dns4 { type ipv4_addr; flags interval; auto-merge; elements = { %s } }\n' "$(printf '%s' "$_guard_dns" | sed 's/ /, /g')"
    [ -n "$_guard_hosts" ] && printf '  set hosts4 { type ipv4_addr; flags interval; auto-merge; elements = { %s } }\n' "$(printf '%s' "$_guard_hosts" | sed 's/ /, /g')"
    [ -n "$_guard_wan" ] && printf '  set wan4 { type ipv4_addr; flags interval; auto-merge; elements = { %s } }\n' "$_guard_wan"
    [ -n "$_guard_connected" ] && printf '  set connected4 { type ipv4_addr; flags interval; auto-merge; elements = { %s } }\n' "$(printf '%s' "$_guard_connected" | sed 's/ /, /g')"

    printf '  chain forward {\n'
    printf '    type filter hook forward priority -150; policy accept;\n'
    printf '    ct state established,related accept\n'
    [ -n "$_guard_dns" ] && printf '    iifname "%s" ip daddr @dns4 accept\n' "$IGM_GUARD_BRIDGE"
    printf '    iifname "%s" ip daddr @blocked4 drop\n' "$IGM_GUARD_BRIDGE"
    [ -n "$_guard_hosts" ] && printf '    iifname "%s" ip daddr @hosts4 drop\n' "$IGM_GUARD_BRIDGE"
    [ -n "$_guard_wan" ] && printf '    iifname "%s" ip daddr @wan4 drop\n' "$IGM_GUARD_BRIDGE"
    [ -n "$_guard_connected" ] && printf '    iifname "%s" ip daddr @connected4 drop\n' "$IGM_GUARD_BRIDGE"
    printf '  }\n'

    printf '  chain input {\n'
    printf '    type filter hook input priority -150; policy accept;\n'
    printf '    ct state established,related accept\n'
    printf '    iifname "%s" drop\n' "$IGM_GUARD_BRIDGE"
    printf '  }\n'

    printf '  chain postrouting {\n'
    printf '    type nat hook postrouting priority srcnat; policy accept;\n'
    printf '    ip saddr %s masquerade\n' "$_guard_subnet"
    printf '  }\n'
    printf '}\n'

    printf 'table ip6 %s {\n' "$IGM_GUARD_TABLE"
    printf '  chain forward {\n'
    printf '    type filter hook forward priority -150; policy accept;\n'
    printf '    iifname "%s" drop\n' "$IGM_GUARD_BRIDGE"
    printf '  }\n'
    printf '  chain input {\n'
    printf '    type filter hook input priority -150; policy accept;\n'
    printf '    iifname "%s" drop\n' "$IGM_GUARD_BRIDGE"
    printf '  }\n'
    printf '}\n'
}

guard_render_iptables() {
    printf '# igm-guard ipv4\n'
    printf '*nat\n'
    printf ':IGM-POST - [0:0]\n'
    printf -- '-A IGM-POST -s %s -j MASQUERADE\n' "$_guard_subnet"
    printf -- '-A POSTROUTING -j IGM-POST\n'
    printf 'COMMIT\n'
    printf '*filter\n'
    printf ':IGM-FWD - [0:0]\n'
    printf ':IGM-IN - [0:0]\n'
    printf -- '-A IGM-FWD -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT\n'
    if [ -n "$_guard_dns" ]; then
        for _cidr in $_guard_dns; do
            printf -- '-A IGM-FWD -i %s -d %s -j ACCEPT\n' "$IGM_GUARD_BRIDGE" "$_cidr"
        done
    fi
    for _cidr in 10.0.0.0/8 172.16.0.0/12 192.168.0.0/16 100.64.0.0/10 169.254.0.0/16; do
        printf -- '-A IGM-FWD -i %s -d %s -j DROP\n' "$IGM_GUARD_BRIDGE" "$_cidr"
    done
    if [ -n "$_guard_hosts" ]; then
        for _cidr in $_guard_hosts; do
            printf -- '-A IGM-FWD -i %s -d %s -j DROP\n' "$IGM_GUARD_BRIDGE" "$_cidr"
        done
    fi
    if [ -n "$_guard_wan" ]; then
        for _cidr in $_guard_wan; do
            printf -- '-A IGM-FWD -i %s -d %s -j DROP\n' "$IGM_GUARD_BRIDGE" "$_cidr"
        done
    fi
    if [ -n "$_guard_connected" ]; then
        for _cidr in $_guard_connected; do
            printf -- '-A IGM-FWD -i %s -d %s -j DROP\n' "$IGM_GUARD_BRIDGE" "$_cidr"
        done
    fi
    printf -- '-A FORWARD -j IGM-FWD\n'
    printf -- '-A IGM-IN -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT\n'
    printf -- '-A IGM-IN -i %s -j DROP\n' "$IGM_GUARD_BRIDGE"
    printf -- '-A INPUT -j IGM-IN\n'
    printf 'COMMIT\n'
    printf '# igm-guard ipv6\n'
    printf '*filter\n'
    printf ':IGM6-FWD - [0:0]\n'
    printf ':IGM6-IN - [0:0]\n'
    printf -- '-A IGM6-FWD -i %s -j DROP\n' "$IGM_GUARD_BRIDGE"
    printf -- '-A FORWARD -j IGM6-FWD\n'
    printf -- '-A IGM6-IN -i %s -j DROP\n' "$IGM_GUARD_BRIDGE"
    printf -- '-A INPUT -j IGM6-IN\n'
    printf 'COMMIT\n'
}

guard_render() {
    guard_prepare || return 1
    _backend=${IGM_GUARD_BACKEND:-$(guard_backend)} || return 1
    case "$_backend" in
        nft) guard_render_nft ;;
        iptables) guard_render_iptables ;;
        *)
            printf 'igm guard: unsupported backend: %s\n' "$_backend" >&2
            return 1
            ;;
    esac
}

guard_apply() {
    _backend=$(guard_backend) || return 1
    IGM_GUARD_BACKEND=$_backend
    export IGM_GUARD_BACKEND
    guard_render | guard_helper apply && guard_helper verify
}

guard_cleanup() {
    guard_helper cleanup
}

IGM_GUARD_STATE=${IGM_GUARD_STATE:-${IGM_HOME:-.}/.guard.state}

guard_state_get() {
    [ -f "$IGM_GUARD_STATE" ] || return 1
    sed -n "s/^$1=//p" "$IGM_GUARD_STATE" | head -n 1
}

guard_state_write() {
    _mode=$1
    _present=$2
    _error=$3
    _tmp="$IGM_GUARD_STATE.tmp.$$"
    {
        printf 'version=1\n'
        printf 'mode=%s\n' "$_mode"
        printf 'bridge=%s\n' "$IGM_GUARD_BRIDGE"
        printf 'backend=%s\n' "${IGM_GUARD_BACKEND:-unknown}"
        printf 'present=%s\n' "$_present"
        printf 'applied_at=%s\n' "$(date +%s)"
        printf 'error=%s\n' "$(printf '%s' "$_error" | tr '\n' ' ')"
    } > "$_tmp" || return 1
    mv "$_tmp" "$IGM_GUARD_STATE"
}

guard_mode() {
    if _mode=$(guard_state_get mode) && [ -n "$_mode" ]; then
        printf '%s\n' "$_mode"
        return 0
    fi
    if [ -n "${IGM_GUARD_MODE:-}" ]; then
        printf '%s\n' "$IGM_GUARD_MODE"
        return 0
    fi
    if guard_helper status 2>/dev/null | grep -q 'guard=present'; then
        printf 'on\n'
        return 0
    fi
    if "$CONTAINER_ALIAS" ps -aq --filter label=project=standard 2>/dev/null | head -n 1 | grep -q .; then
        printf 'legacy\n'
    else
        printf 'on\n'
    fi
}

guard_app_count() (
    ids=$("$CONTAINER_ALIAS" ps -q --no-trunc --filter label=project) || return 1
    if [ -z "$ids" ]; then printf '0\n'; return 0; fi
    fmt='{{.State.Running}} {{index .Config.Labels "project"}} {{with index .Config.Labels "role"}}{{.}}{{else}}app{{end}} {{with index .Config.Labels "com.docker.compose.project"}}{{.}}{{else}}-{{end}} {{.Id}} {{.Name}} {{.HostConfig.NetworkMode}} {{range $name,$v := .NetworkSettings.Networks}}{{$name}},{{end}}'
    rows=$(printf '%s\n' "$ids" | xargs -n 64 "$CONTAINER_ALIAS" inspect -f "$fmt") || return 1
    printf '%s\n' "$rows" | awk -v net="$IGM_GUARD_BRIDGE," '
        $1 != "true" { next }
        $2 == "standard" && $3 == "app" && $8 == net { count++ }
        $2 == "proxy" && $3 == "infra" && $8 == net && $4 ~ /^proxy-app-[1-9][0-9]*$/ && $6 == "/tun2socks-" substr($4,11) {
            owners[$4, "container:" $5] = owners[$4, "container:" substr($6,2)] = 1
        }
        $2 == "proxy" && $3 == "app" { apps[$4, $7]++ }
        END { for (binding in apps) if (binding in owners) count += apps[binding]; print count+0 }'
)

guard_ensure_image() {
    "$CONTAINER_ALIAS" image inspect "$IGM_GUARD_IMAGE" >/dev/null 2>&1 && return 0
    printf 'igm guard: pulling %s...\n' "$IGM_GUARD_IMAGE"
    if "$CONTAINER_ALIAS" pull "$IGM_GUARD_IMAGE" >/dev/null 2>&1; then
        return 0
    fi
    printf 'igm guard: cannot pull helper image %s (offline?)\n' "$IGM_GUARD_IMAGE" >&2
    return 1
}

guard_apply_checked() {
    _apply_mode=$(guard_mode) || return 1
    guard_ensure_image || return 1
    guard_load_hostinfo || return 1
    guard_apply || return 1
    if [ "$_apply_mode" = on ]; then guard_proxy_transition on || return 1; fi
    guard_state_write "$_apply_mode" present ""
}

guard_mysterium_compose() {
    $CONTAINER_COMPOSE $SYSTEM_ENV_FILES --env-file "$ENV_FILE" \
        -f "$COMPOSE_DIR/compose.hosting.yml" --profile '*' "$@" "$_guard_myst_service"
}

guard_mysterium_running() {
    set -- --filter label=project=standard --filter "label=com.docker.compose.service=$_guard_myst_service"
    if [ -n "${COMPOSE_PROJECT_NAME:-}" ]; then
        set -- "$@" --filter "label=com.docker.compose.project=$COMPOSE_PROJECT_NAME"
    fi
    _myst_id=$("$CONTAINER_ALIAS" ps -q --no-trunc "$@") || return 1
    case "$_myst_id" in
        *[!0-9a-f]*) echo 'igm guard: ambiguous Mysterium container identity' >&2; return 1 ;;
    esac
    printf '%s\n' "$_myst_id"
}

run_watchtower() {
    [ "${IGM_SKIP_WATCHTOWER:-0}" = 1 ] && return 0
    case "$1" in
        deploy|sync) set -- "$1" "$(guard_mode)" ;;
    esac
    sh "$ROOT_DIR/scripts/runtime/watchtower.sh" "$@"
}

guard_enable() {
    _prior_mode=$(guard_mode) || return 1
    guard_ensure_image || return 1
    _myst=$(guard_mysterium_running) || return 1
    _migrate=0
    if [ -n "$_myst" ]; then
        _nets=$(guard_container_networks "$_myst") || return 1
        case " $_nets " in *" $IGM_GUARD_BRIDGE "*) ;; *) _migrate=1 ;; esac
    fi
    if [ "$_migrate" = 1 ]; then
        [ -f "$ROOT_DIR/scripts/runtime/guard/guard-mysterium.sh" ] \
            || { printf 'igm guard: Mysterium migration script is missing.\n' >&2; return 1; }
        printf 'igm guard: migrating Mysterium behind the guard (one graceful recreate)...\n'
        IGM_ROOT="$ROOT_DIR" sh "$ROOT_DIR/scripts/runtime/guard/guard-mysterium.sh" "$_myst" || return 1
    else
        guard_ensure_bridge || return 1
        guard_load_hostinfo || return 1
        guard_apply || {
            guard_state_write "$_prior_mode" unknown "apply failed"
            return 1
        }
    fi
    guard_proxy_transition on || return 1
    if ! guard_migrate_running; then
        guard_state_write on present "some applications could not be moved"
        return 1
    fi
    guard_set_restart_policy on-failure || {
        guard_state_write on present "application restart policy could not be set"
        return 1
    }
    guard_boot_install || {
        guard_state_write on present "boot service could not be installed"
        return 1
    }
    guard_state_write on present ""
    if [ -f "$ROOT_DIR/scripts/runtime/watchtower.sh" ]; then
        run_watchtower switch on || {
            guard_state_write on present "Watchtower socket switch failed"
            printf 'igm guard: Watchtower is still on the raw socket; retry enable.\n' >&2
            return 1
        }
    fi
}

guard_disable() {
    guard_proxy_transition off || return 1
    if ! guard_restore_containers; then
        guard_state_write on present "application restart policy could not be restored"
        return 1
    fi
    if ! guard_migrate_back label=project=standard; then
        guard_state_write on present "some applications could not be moved back"
        return 1
    fi
    if guard_helper cleanup; then
        guard_boot_remove || true
        guard_state_write off absent ""
        if [ -f "$ROOT_DIR/scripts/runtime/watchtower.sh" ]; then
            run_watchtower switch off || {
                guard_state_write off absent "Watchtower socket switch failed"
                printf 'igm guard: Watchtower socket switch failed; retry disable.\n' >&2
                return 1
            }
        fi
        return 0
    fi
    guard_state_write on unknown "cleanup failed"
    return 1
}

guard_ensure_ready() {
    if [ "${1:-}" = boot ]; then guard_locked guard_boot_migrate; return $?; fi
    _mode=$(guard_mode)
    case "$_mode" in
        on)
            [ "${1:-}" = migrating ] || guard_proxy_recovery_clear || return 1
            guard_ensure_image || return 1
            guard_ensure_bridge || return 1
            if ! guard_helper status 2>/dev/null | grep -q 'guard=present'; then
                guard_load_hostinfo || return 1
                guard_apply || return 1
            fi
            guard_helper verify || return 1
            if [ "$(guard_boot_status 2>/dev/null || echo none)" = none ]; then
                guard_boot_install || return 1
            fi
            guard_state_write on present "$(guard_state_get error 2>/dev/null || true)"
            ;;
        legacy|off|unsupported)
            return 0
            ;;
        *)
            printf 'igm guard: unknown mode: %s\n' "$_mode" >&2
            return 1
            ;;
    esac
}

guard_set_restart_policy() {
    _policy=$1
    _guard_ids=$("$CONTAINER_ALIAS" ps -aq --filter "network=$IGM_GUARD_BRIDGE" --filter label=project=standard) || return 1
    for _id in $_guard_ids; do
        _service=$("$CONTAINER_ALIAS" inspect -f '{{index .Config.Labels "project"}}:{{index .Config.Labels "com.docker.compose.service"}}' "$_id") || return 1
        [ "$_service" != "standard:$_guard_myst_service" ] || continue
        "$CONTAINER_ALIAS" update --restart "$_policy" "$_id" >/dev/null 2>&1 || return 1
    done
}

guard_gate_containers() {
    [ "$(guard_mode 2>/dev/null)" = on ] || return 0
    guard_set_restart_policy on-failure
}

guard_restore_containers() {
    guard_set_restart_policy always
}

guard_boot_wait_docker() {
    _i=0
    while ! "$CONTAINER_ALIAS" info >/dev/null 2>&1; do
        _i=$((_i + 1))
        [ "$_i" -ge 120 ] && return 1
        sleep 1
    done
    return 0
}

guard_boot_retry_sleep() {
    sleep 30
}

guard_boot_migrate() {
    [ "$(guard_mode)" = on ] || return 0
    guard_ensure_ready migrating && guard_proxy_transition on && guard_state_write on present ""
}

guard_boot_prepare() {
    _attempt=1
    while :; do
        if guard_boot_wait_docker; then
            case "$(guard_mode)" in
                on)
                    guard_ensure_ready boot && guard_gate_containers && return 0
                    ;;
                legacy|off|unsupported) return 0 ;;
            esac
        fi
        [ "$_attempt" -ge "${IGM_GUARD_BOOT_RETRIES:-3}" ] && return 1
        _attempt=$((_attempt + 1))
        guard_boot_retry_sleep
    done
}

guard_check() {
    _backend=$(guard_backend) || return 1
    IGM_GUARD_BACKEND=$_backend
    export IGM_GUARD_BACKEND
    guard_render | guard_helper check
}

# Use the same userspace and kernel to canonicalise both sides (including
# interval-set merging, address masks and conntrack state ordering).
guard_dump() {
    guard_run "$1" /bin/sh -ec '
        if [ "$1" = reference ]; then
            /igm-guard apply
        fi
        if [ "$IGM_GUARD_BACKEND" = nft ]; then
            nft list tables > /tmp/tables
            for family in ip ip6; do
                if grep -Fx "table $family $IGM_GUARD_TABLE" /tmp/tables >/dev/null; then
                    nft -s -n -a list table "$family" "$IGM_GUARD_TABLE"
                elif [ "$1" = reference ]; then
                    exit 1
                fi
            done
        else
            filter=$2
            for spec in "iptables-legacy nat POSTROUTING IGM-POST" \
                "iptables-legacy filter FORWARD IGM-FWD" "iptables-legacy filter INPUT IGM-IN" \
                "ip6tables-legacy filter FORWARD IGM6-FWD" "ip6tables-legacy filter INPUT IGM6-IN"; do
                set -- $spec
                "$1" -t "$2" -S > /tmp/table
                printf "%s\n" "$spec"
                awk -v parent="$3" -v chain="$4" "$filter" /tmp/table
            done
        fi
    ' guard "$2" "$3"
}

guard_dump_filter() {
    guard_dump "$1" "$2" '
        $1 == "-N" && $2 == chain {print}
        $1 == "-A" && $2 == chain {print}
        $1 == "-A" && $2 == parent {position++}
        $1 == "-A" && $2 != chain && $NF == chain && $(NF-1) ~ /^-[jg]$/ {
            print ($2 == parent && position == 1 ? "first" : "other"), $0
        }'
}

guard_reference() { guard_dump_filter none reference; }
guard_snapshot() { guard_dump_filter "${IGM_GUARD_HELPER_NETWORK:-host}" live; }

guard_compare() {
    if [ "$IGM_GUARD_BACKEND" = nft ]; then
        sed 's/[[:space:]]*# handle [0-9][0-9]*$//' "$1" > "$_work/a" || return 2
        sed 's/[[:space:]]*# handle [0-9][0-9]*$//' "$2" > "$_work/b" || return 2
        cmp -s "$_work/a" "$_work/b"
    else
        cmp -s "$1" "$2"
    fi
}

guard_repair_iptables() {
    while read -r tool table parent chain; do
        awk -v section="$tool $table $parent $chain" -v table="$table" -v parent="$parent" -v chain="$chain" '
            /^(ip6?tables-legacy) / {active = $0 == section; next}
            !active {next}
            FNR == NR {if ($1 == "-A") want[++n] = $0; next}
            $1 == "-N" {exists = 1; next}
            $1 == "-A" {have[++m] = $0; next}
            {if ($1 == "first" && $0 == "first -A " parent " -j " chain) wired = 1
             else {sub(/^[^ ]+ -A /,"-D "); remove[++r] = $0}}
            END {
                print "*" table
                if (!exists) print ":" chain " - [0:0]"
                if (wired && r) {print "-D " parent " -j " chain; wired=0}
                for (j=1; j<=r; j++) print remove[j]
                if (!wired) print "-I " parent " 1 -j " chain
                j=1
                for (i=1; i<=n; i++) {
                    for (k=j; k<=m && have[k]!=want[i]; k++) {}
                    if (k<=m) {
                        while (j<k) {print "-D " chain " " i; j++}
                        j++
                    } else {sub(/^-A [^ ]+ /,"",want[i]); print "-I " chain " " i " " want[i]}
                }
                while (j++<=m) print "-D " chain " " n+1
                print "COMMIT"
            }' "$_work/want" "$_work/live" > "$_work/batch" || return 1
        [ "$(wc -l < "$_work/batch")" -gt 2 ] || continue
        guard_run "${IGM_GUARD_HELPER_NETWORK:-host}" "$tool-restore" --noflush < "$_work/batch" || return 1
    done < "$_work/sections"
}

# Patch rule-only drift by handle. Structural drift (sets or chain hooks)
# needs an atomic replacement of the affected family table instead.
_guard_nft_delta() {
    awk -v family="$family" -v table="$IGM_GUARD_TABLE" '
        FNR==1 {chain=""; side=(FILENAME==ARGV[1] ? 1 : 2)}
        {handle=$NF; tagged=sub(/[[:space:]]*# handle [0-9]+$/, "")}
        $1=="chain" {chain=$2; chains[chain]=1}
        $1=="}" {chain=""}
        chain!="" && tagged && $1!="chain" {
            sub(/^[[:space:]]+/, ""); key=side SUBSEP chain
            i=++count[key]; rule[key,i]=$0; id[key,i]=handle; next
        }
        {structure[side]=structure[side] $0 "\n"}
        END {
            if (structure[1]!=structure[2]) exit 3
            for (chain in chains) {
                a=1 SUBSEP chain; b=2 SUBSEP chain; j=1
                loc=family " " table " " chain
                for (i=1; i<=count[a]; i++) {
                    for (k=j; k<=count[b] && rule[a,i]!=rule[b,k]; k++) {}
                    if (k<=count[b]) {
                        while (j<k) {print "delete rule",loc,"handle",id[b,j]; j++}
                        j++
                    } else if (j<=count[b]) print "insert rule",loc,"position",id[b,j],rule[a,i]
                    else print "add rule",loc,rule[a,i]
                }
                while (j<=count[b]) {print "delete rule",loc,"handle",id[b,j]; j++}
            }
        }' "$_work/want.table" "$_work/live.table"
}

guard_repair() {
    if [ "$IGM_GUARD_BACKEND" = iptables ]; then
        grep -E '^ip6?tables-legacy ' "$_work/want" > "$_work/sections" || return 1
        guard_repair_iptables
    else
        : > "$_work/batch" || return 1
        for family in ip ip6; do
            for side in want live; do
                awk -v family="$family" '$1=="table" {active=$2==family} active' \
                    "$_work/$side" > "$_work/$side.table" || return 1
            done
            if guard_compare "$_work/want.table" "$_work/live.table"; then continue; else [ "$?" = 1 ] || return 1; fi
            if _guard_nft_delta >> "$_work/batch"; then continue; else [ "$?" = 3 ] || return 1; fi
            if [ -s "$_work/live.table" ]; then
                printf 'delete table %s %s\n' "$family" "$IGM_GUARD_TABLE" >> "$_work/batch" || return 1
            fi
            sed 's/[[:space:]]*# handle [0-9][0-9]*$//' "$_work/want.table" >> "$_work/batch" || return 1
        done
        guard_run "${IGM_GUARD_HELPER_NETWORK:-host}" nft -f - < "$_work/batch"
    fi
}

_guard_verified_digest() {
    printf 'v1\n%s\n%s\n' "$IGM_GUARD_BACKEND" "$IGM_GUARD_IMAGE" > "$_work/key" || return 1
    cat "$_work/rules" >> "$_work/key" || return 1
    printf '\000' >> "$_work/key" || return 1
    sed 's/[[:space:]]*# handle [0-9][0-9]*$//' "$_work/live" >> "$_work/key" || return 1
    if command -v sha256sum >/dev/null; then sha256sum < "$_work/key"; else shasum -a 256 < "$_work/key"; fi
}

guard_reconcile() (
    if [ -e "$IGM_GUARD_STATE" ]; then
        _mode=$(guard_state_get mode) || return 1
    else
        _mode=${IGM_GUARD_MODE:-}
    fi
    case "$_mode" in
        off|legacy|unsupported) return 0 ;;
        on) ;;
        *) return 1 ;;
    esac
    guard_valid_bridge || return 1
    case "$IGM_GUARD_TABLE" in ''|*[!a-zA-Z0-9_]*) return 1 ;; esac
    IGM_GUARD_IMAGE=$("$CONTAINER_ALIAS" image inspect -f '{{.Id}}' "$IGM_GUARD_IMAGE") || return 1
    case "$IGM_GUARD_IMAGE" in sha256:*) ;; *) return 1 ;; esac
    IGM_GUARD_BACKEND=${IGM_GUARD_BACKEND:-$(guard_backend)} || return 1
    case "$IGM_GUARD_BACKEND" in nft|iptables) ;; *) return 1 ;; esac
    export IGM_GUARD_BACKEND
    _work=$(mktemp -d) || return 1
    trap 'rm -rf "$_work"' EXIT
    guard_load_hostinfo strict || return 1
    for _list in "${IGM_GUARD_DNS-${GUARD_DNS-}}" "${IGM_GUARD_HOST_IPS-${GUARD_HOST_IPS-}}" \
        "${IGM_GUARD_WAN_IP-}" "${IGM_GUARD_CONNECTED-${GUARD_CONNECTED-}}"; do
        guard_valid_list "$_list" || return 1
    done
    guard_render > "$_work/rules" || return 1
    guard_snapshot > "$_work/live" || return 1
    _cache=$IGM_GUARD_STATE.verified
    _guard_verified_digest > "$_work/digest" || return 1
    if [ -f "$_cache" ] && cmp -s "$_work/digest" "$_cache"; then return 0; fi

    guard_reference < "$_work/rules" > "$_work/want" || return 1
    [ -s "$_work/want" ] || return 1
    if guard_compare "$_work/want" "$_work/live"; then :; else
        [ "$?" = 1 ] || return 1
        guard_repair || return 1
        guard_snapshot > "$_work/live" || return 1
        guard_compare "$_work/want" "$_work/live" || return 1
        _guard_verified_digest > "$_work/digest" || return 1
    fi
    _tmp=$(mktemp "$_cache.XXXXXX") || return 1
    if cat "$_work/digest" > "$_tmp" && mv -f "$_tmp" "$_cache"; then return 0; fi
    rm -f "$_tmp"
    return 1
)
