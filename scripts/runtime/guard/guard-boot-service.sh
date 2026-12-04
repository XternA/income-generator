#!/bin/sh

GUARD_BOOT_MARKER_BEGIN="# >>> igm-guard-boot >>>"
GUARD_BOOT_MARKER_END="# <<< igm-guard-boot <<<"
GUARD_BOOT_UNIT="igm-guard-boot.service"
GUARD_BOOT_LABEL="com.igm.guard"
GUARD_BOOT_LEGACY_LABEL="com.igm.guard-boot"
GUARD_MAINT_UNIT="igm-guard-maintenance"
GUARD_MAINT_LABEL="com.igm.guard-maintenance"

guard_boot_go_file() {
    printf '%s\n' "${IGM_GO_FILE:-/boot/config/go}"
}

guard_boot_unraid() {
    [ -f /etc/unraid-version ] || [ "${IGM_FORCE_UNRAID:-0}" = "1" ]
}

guard_boot_systemd() {
    [ -f /proc/1/comm ] && [ "$(tr -d '[:space:]' < /proc/1/comm)" = systemd ] && command -v systemctl >/dev/null 2>&1
}

guard_boot_systemd_dir() {
    printf '%s\n' "${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user"
}

guard_boot_systemd_install() {
    _dir=$(guard_boot_systemd_dir)
    mkdir -p "$_dir" || return 1
    _unit="$_dir/$GUARD_BOOT_UNIT"
    cat > "$_unit" <<UNIT
[Unit]
Description=IGM Guard boot
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
Environment="IGM_HOME=$IGM_HOME"
Environment="IGM_ROOT=$ROOT_DIR"
WorkingDirectory=$ROOT_DIR
ExecStart=/bin/sh start.sh guard boot
Restart=on-failure
RestartSec=5

[Install]
WantedBy=default.target
UNIT
    cat > "$_dir/$GUARD_MAINT_UNIT.service" <<UNIT || return 1
[Unit]
Description=IGM Guard maintenance

[Service]
Type=oneshot
Environment="IGM_HOME=$IGM_HOME"
Environment="IGM_ROOT=$ROOT_DIR"
Environment="PATH=$PATH"
WorkingDirectory=$ROOT_DIR
ExecStart=/bin/sh scripts/runtime/guard-maintenance.sh
UNIT
    cat > "$_dir/$GUARD_MAINT_UNIT.timer" <<UNIT || return 1
[Unit]
Description=IGM Guard maintenance timer

[Timer]
OnStartupSec=5min
OnUnitActiveSec=5min
AccuracySec=30s

[Install]
WantedBy=timers.target
UNIT
    systemctl --user daemon-reload || { rm -f "$_unit"; return 1; }
    systemctl --user enable "$GUARD_BOOT_UNIT" || { rm -f "$_unit"; return 1; }
    systemctl --user enable --now "$GUARD_MAINT_UNIT.timer" || return 1
    if command -v loginctl >/dev/null 2>&1; then
        loginctl enable-linger "$(id -un)" >/dev/null 2>&1 || true
    fi
}

guard_boot_go_install() {
    _file=$(guard_boot_go_file)
    [ -f "$_file" ] || return 1
    _tmp="$_file.tmp.$$"
    cp -p "$_file" "$_tmp" || return 1
    awk -v b="$GUARD_BOOT_MARKER_BEGIN" -v e="$GUARD_BOOT_MARKER_END" '
        $0 == b { skip=1; next }
        $0 == e { skip=0; next }
        !skip { print }
    ' "$_file" > "$_tmp" || return 1
    {
        printf '%s\n' "$GUARD_BOOT_MARKER_BEGIN"
        printf '(\n'
        printf '    root="%s"\n' "$ROOT_DIR"
        printf '    i=0\n'
        printf '    while [ ! -f "$root/start.sh" ]; do\n'
        printf '        if [ "$i" -ge 60 ]; then\n'
        printf '            echo "igm guard: runtime not available at $root" >&2\n'
        printf '            exit 1\n'
        printf '        fi\n'
        printf '        i=$((i + 1))\n'
        printf '        sleep 5\n'
        printf '    done\n'
        printf '    cd "$root" || exit 1\n'
        printf '    IGM_HOME="%s" IGM_ROOT="$root" sh scripts/runtime/guard/guard-maintenance-cron.sh periodic || echo "igm guard: cron restore failed" >&2\n' "$IGM_HOME"
        printf '    IGM_HOME="%s" IGM_ROOT="$root" sh start.sh guard boot\n' "$IGM_HOME"
        printf ') >>/var/log/igm-guard-boot.log 2>&1 &\n'
        printf '%s\n' "$GUARD_BOOT_MARKER_END"
    } >> "$_tmp" || return 1
    mv "$_tmp" "$_file"
}

guard_boot_launchd_plist() {
    cat <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key><string>${_job_label}</string>
    <key>WorkingDirectory</key><string>$ROOT_DIR</string>
    <key>ProgramArguments</key>
    <array>
        <string>/bin/sh</string>
$(if [ "$_job_label" = "$GUARD_BOOT_LABEL" ]; then
    printf '        <string>%s</string>\n' start.sh guard boot
else
    printf '        <string>scripts/runtime/guard-maintenance.sh</string>\n'
fi)
    </array>
    <key>EnvironmentVariables</key>
    <dict>
        <key>IGM_HOME</key><string>$IGM_HOME</string>
        <key>IGM_ROOT</key><string>$ROOT_DIR</string>
        <key>PATH</key><string>$_launchd_path</string>
    </dict>
$(if [ "$_job_label" = "$GUARD_BOOT_LABEL" ]; then
    printf '    <key>RunAtLoad</key><true/>\n'
else
    printf '    <key>StartInterval</key><integer>300</integer>\n'
fi)
    <key>StandardOutPath</key><string>/tmp/${_log_name}.out</string>
    <key>StandardErrorPath</key><string>/tmp/${_log_name}.err</string>
</dict>
</plist>
PLIST
}

guard_boot_launchd_install() {
    . "$ROOT_DIR/scripts/core/launchd.sh"
    _dir="$HOME/Library/LaunchAgents"
    mkdir -p "$_dir" || return 1
    for _job_label in "$GUARD_BOOT_LABEL" "$GUARD_MAINT_LABEL"; do
        _plist="$_dir/$_job_label.plist"
        _log_name=igm-guard-boot
        [ "$_job_label" = "$GUARD_BOOT_LABEL" ] || _log_name=$GUARD_MAINT_UNIT
        launchd_render_plist guard_boot_launchd_plist > "$_plist" || return 1
        launchctl unload "$_plist" >/dev/null 2>&1 || true
        launchctl load "$_plist" || { rm -f "$_plist"; return 1; }
    done
    guard_boot_launchd_remove "$_dir/$GUARD_BOOT_LEGACY_LABEL.plist"
}

guard_boot_launchd_remove() {
    [ -f "$1" ] || return 0
    launchctl unload "$1" >/dev/null 2>&1 || true
    rm -f "$1"
}

guard_boot_cron() {
    IGM_HOME="$IGM_HOME" IGM_ROOT="$ROOT_DIR" sh "$ROOT_DIR/scripts/runtime/guard/guard-maintenance-cron.sh" "$1"
}

guard_boot_cloudstorage() {
    [ "$(uname -s)" = "Darwin" ] || return 1
    case "$ROOT_DIR" in
        *"/Library/CloudStorage/"*) return 0 ;;
        *) return 1 ;;
    esac
}

guard_boot_install() {
    [ "${IGM_GUARD_SKIP_BOOT_SERVICE:-0}" = "1" ] && return 0
    if guard_boot_cloudstorage; then
        printf 'igm guard: boot supervisor skipped (dev runtime is in CloudStorage).\n' >&2
        return 0
    fi
    if guard_boot_unraid && [ -f "$(guard_boot_go_file)" ]; then
        guard_boot_go_install && guard_boot_cron periodic
        return $?
    fi
    if guard_boot_systemd; then
        guard_boot_systemd_install && return 0
    fi
    if [ "$(uname -s)" = "Darwin" ] && command -v launchctl >/dev/null 2>&1; then
        guard_boot_launchd_install && return 0
    fi
    guard_boot_cron install
}

guard_boot_remove() {
    [ "${IGM_GUARD_SKIP_BOOT_SERVICE:-0}" = "1" ] && return 0
    _dir=$(guard_boot_systemd_dir)
    _unit="$_dir/$GUARD_BOOT_UNIT"
    if [ -f "$_dir/$GUARD_MAINT_UNIT.timer" ] || [ -f "$_dir/$GUARD_MAINT_UNIT.service" ]; then
        systemctl --user disable --now "$GUARD_MAINT_UNIT.timer" >/dev/null 2>&1 || true
        rm -f "$_dir/$GUARD_MAINT_UNIT.timer" "$_dir/$GUARD_MAINT_UNIT.service"
        systemctl --user daemon-reload >/dev/null 2>&1 || true
    fi
    if [ -f "$_unit" ]; then
        systemctl --user disable --now "$GUARD_BOOT_UNIT" >/dev/null 2>&1 || true
        rm -f "$_unit"
        systemctl --user daemon-reload >/dev/null 2>&1 || true
    fi
    if guard_boot_unraid; then
        _file=$(guard_boot_go_file)
        if [ -f "$_file" ]; then
            _tmp="$_file.tmp.$$"
            cp -p "$_file" "$_tmp" || return 1
            awk -v b="$GUARD_BOOT_MARKER_BEGIN" -v e="$GUARD_BOOT_MARKER_END" '
                $0 == b { skip=1; next }
                $0 == e { skip=0; next }
                !skip { print }
            ' "$_file" > "$_tmp" && mv "$_tmp" "$_file"
        fi
    fi
    guard_boot_launchd_remove "$HOME/Library/LaunchAgents/$GUARD_BOOT_LABEL.plist"
    guard_boot_launchd_remove "$HOME/Library/LaunchAgents/$GUARD_BOOT_LEGACY_LABEL.plist"
    guard_boot_launchd_remove "$HOME/Library/LaunchAgents/$GUARD_MAINT_LABEL.plist"
    if command -v crontab >/dev/null 2>&1; then
        guard_boot_cron remove
    fi
}

guard_boot_status() {
    if guard_boot_unraid && grep -Fq 'sh scripts/runtime/guard/guard-maintenance-cron.sh periodic' "$(guard_boot_go_file)" 2>/dev/null; then
        printf 'unraid\n'
    elif [ -f "$(guard_boot_systemd_dir)/$GUARD_BOOT_UNIT" ] && [ -f "$(guard_boot_systemd_dir)/$GUARD_MAINT_UNIT.timer" ] && [ -f "$(guard_boot_systemd_dir)/$GUARD_MAINT_UNIT.service" ]; then
        printf 'systemd\n'
    elif [ -f "$HOME/Library/LaunchAgents/$GUARD_BOOT_LABEL.plist" ] && [ -f "$HOME/Library/LaunchAgents/$GUARD_MAINT_LABEL.plist" ]; then
        printf 'launchd\n'
    elif crontab -l 2>/dev/null | awk '/^@reboot .*  # igm-guard-boot$/ {b=1} /^\*\/5 .*  # igm-guard-maintenance$/ {m=1} END {exit !(b && m)}'; then
        printf 'crontab\n'
    else
        printf 'none\n'
    fi
}
