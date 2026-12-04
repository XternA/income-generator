#!/bin/sh

guard_status_json() {
    _mode=$(guard_mode 2>/dev/null || echo unknown)
    _backend=${IGM_GUARD_BACKEND:-$(guard_backend 2>/dev/null || echo unknown)}
    _present=absent
    if guard_helper status 2>/dev/null | grep -q 'guard=present'; then
        _present=present
    fi
    _apps=$(guard_app_count 2>/dev/null || echo 0)
    _error=$(guard_state_get error 2>/dev/null || true)
    if command -v jq >/dev/null 2>&1; then
        jq -n \
            --arg mode "$_mode" \
            --arg bridge "$IGM_GUARD_BRIDGE" \
            --arg backend "$_backend" \
            --arg present "$_present" \
            --arg apps "$_apps" \
            --arg error "$_error" \
            --arg image "$IGM_GUARD_IMAGE" \
            --arg guard_version "$IGM_GUARD_VERSION" \
            '{ok:true, mode:$mode, bridge:$bridge, backend:$backend, present:$present, apps:($apps|tonumber), error:$error, image:$image, guard_version:$guard_version}'
    else
        printf '{"ok":true,"mode":"%s","bridge":"%s","backend":"%s","present":"%s","apps":%s,"error":"","image":"%s","guard_version":"%s"}\n' \
            "$_mode" "$IGM_GUARD_BRIDGE" "$_backend" "$_present" "$_apps" "$IGM_GUARD_IMAGE" "$IGM_GUARD_VERSION"
    fi
}

guard_status() {
    _mode=$(guard_mode 2>/dev/null || echo unknown)
    _rules=$(guard_helper status 2>/dev/null) || _rules=unknown
    case "$_mode:$_rules" in
        on:guard=present) _status=enabled ;;
        on:guard=absent) _status='enabled (rules not active)' ;;
        on:*) _status='enabled (rules unverified)' ;;
        off:guard=present|legacy:guard=present) _status='disabled (rules still present)' ;;
        off:*|legacy:*) _status=disabled ;;
        *) _status=unknown ;;
    esac

    _boot=$(guard_boot_status 2>/dev/null) || _boot=unknown
    case "$_boot" in
        none) _boot=off ;;
        unraid|systemd|launchd|crontab) _boot=on ;;
    esac

    printf 'Protection:  %s\n' "$_status"
    printf 'Guarded apps: %s\n' "$(guard_app_count 2>/dev/null || echo unknown)"
    printf 'Autostart:    %s\n' "$_boot"
    _error=$(guard_state_get error 2>/dev/null || true)
    [ -z "$_error" ] || printf 'Needs attention. Run igm guard json for diagnostics.\n'
    return 0
}

guard_probe_json() (
    _listener=igm-guard-probe-host
    _port=${IGM_GUARD_PROBE_PORT:-18083}
    _mode=$(guard_mode 2>/dev/null || echo unknown)
    if [ "$_mode" != on ]; then
        printf '{"ok":false,"error":"guard mode is %s"}\n' "$_mode"
        exit 1
    fi
    if ! guard_helper status 2>/dev/null | grep -q 'guard=present'; then
        printf '{"ok":false,"error":"guard table is not present"}\n'
        exit 1
    fi
    guard_load_hostinfo || {
        printf '{"ok":false,"error":"cannot read host network info"}\n'
        exit 1
    }
    _host_ip=$(printf '%s\n' "${GUARD_HOST_IPS:-}" | awk '{print $1; exit}')
    if [ -z "$_host_ip" ]; then
        printf '{"ok":false,"error":"no host IP"}\n'
        exit 1
    fi

    "$CONTAINER_ALIAS" rm -f "$_listener" >/dev/null 2>&1 || true
    trap '"$CONTAINER_ALIAS" rm -f "$_listener" >/dev/null 2>&1 || true' EXIT
    "$CONTAINER_ALIAS" run -d --name "$_listener" --network host --entrypoint sh "$IGM_GUARD_IMAGE" \
        -c "while true; do nc -l -p $_port >/dev/null 2>&1; done" >/dev/null 2>&1 || {
        printf '{"ok":false,"error":"cannot start host probe"}\n'
        exit 1
    }
    sleep 1

    _internet=0; _host_blocked=1; _metadata_blocked=1; _control=0
    "$CONTAINER_ALIAS" run --rm --network "$IGM_GUARD_BRIDGE" --entrypoint sh "$IGM_GUARD_IMAGE" \
        -c "nc -w 5 $IGM_GUARD_PROBE_HOST 443 </dev/null" >/dev/null 2>&1 && _internet=1
    "$CONTAINER_ALIAS" run --rm --network "$IGM_GUARD_BRIDGE" --entrypoint sh "$IGM_GUARD_IMAGE" \
        -c "nc -w 2 $_host_ip $_port </dev/null" >/dev/null 2>&1 && _host_blocked=0
    "$CONTAINER_ALIAS" run --rm --network "$IGM_GUARD_BRIDGE" --entrypoint sh "$IGM_GUARD_IMAGE" \
        -c 'nc -w 2 169.254.169.254 80 </dev/null' >/dev/null 2>&1 && _metadata_blocked=0
    "$CONTAINER_ALIAS" run --rm --network bridge --entrypoint sh "$IGM_GUARD_IMAGE" \
        -c "nc -w 2 $_host_ip $_port </dev/null" >/dev/null 2>&1 && _control=1

    _ok=false
    [ "$_internet" = 1 ] && [ "$_host_blocked" = 1 ] && [ "$_metadata_blocked" = 1 ] && [ "$_control" = 1 ] && _ok=true
    if command -v jq >/dev/null 2>&1; then
        jq -n --argjson internet "$_internet" --argjson host_blocked "$_host_blocked" \
            --argjson metadata_blocked "$_metadata_blocked" --argjson control "$_control" \
            --arg host_ip "$_host_ip" --argjson port "$_port" --argjson ok "$_ok" \
            '{ok:$ok, internet:$internet, host_blocked:$host_blocked, metadata_blocked:$metadata_blocked, control:$control, host_ip:$host_ip, port:$port}'
    else
        printf '{"ok":%s,"internet":%s,"host_blocked":%s,"metadata_blocked":%s,"control":%s,"host_ip":"%s","port":%s}\n' \
            "$_ok" "$_internet" "$_host_blocked" "$_metadata_blocked" "$_control" "$_host_ip" "$_port"
    fi
    [ "$_ok" = true ]
)
