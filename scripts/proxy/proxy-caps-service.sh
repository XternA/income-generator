#!/bin/sh

PROXY_CAPS_TIMER_INTERVAL=300
PROXY_CAPS_SYSTEMD_TIMER="igm-proxy-caps.timer"
PROXY_CAPS_SYSTEMD_SERVICE="igm-proxy-caps.service"

proxy_caps_service_systemd() {
    [ -f /proc/1/comm ] && [ "$(tr -d '[:space:]' < /proc/1/comm)" = systemd ] && command -v systemctl >/dev/null 2>&1
}

proxy_caps_service_systemd_dir() {
    printf '%s\n' "${XDG_CONFIG_HOME:-$HOME/.config}/systemd/user"
}

proxy_caps_service_systemd_install() {
    _dir=$(proxy_caps_service_systemd_dir)
    mkdir -p "$_dir" || return 1
    cat > "$_dir/$PROXY_CAPS_SYSTEMD_SERVICE" <<UNIT
[Unit]
Description=IGM proxy traffic caps

[Service]
Type=oneshot
Environment="IGM_HOME=$IGM_HOME"
Environment="IGM_ROOT=$ROOT_DIR"
WorkingDirectory=$ROOT_DIR
ExecStart=/bin/sh start.sh proxy caps check
UNIT
    cat > "$_dir/$PROXY_CAPS_SYSTEMD_TIMER" <<UNIT
[Unit]
Description=IGM proxy traffic caps timer

[Timer]
OnBootSec=2min
OnUnitActiveSec=${PROXY_CAPS_TIMER_INTERVAL}s
AccuracySec=30s

[Install]
WantedBy=timers.target
UNIT
    systemctl --user daemon-reload || return 1
    systemctl --user enable --now "$PROXY_CAPS_SYSTEMD_TIMER" || return 1
    if command -v loginctl >/dev/null 2>&1; then
        loginctl enable-linger "$(id -un)" >/dev/null 2>&1 || true
    fi
}

proxy_caps_service_launchd_plist() {
    cat <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key><string>com.igm.proxy-caps</string>
    <key>WorkingDirectory</key><string>$ROOT_DIR</string>
    <key>ProgramArguments</key>
    <array>
        <string>/bin/sh</string>
        <string>start.sh</string>
        <string>proxy</string>
        <string>caps</string>
        <string>check</string>
    </array>
    <key>EnvironmentVariables</key>
    <dict>
        <key>IGM_HOME</key><string>$IGM_HOME</string>
        <key>IGM_ROOT</key><string>$ROOT_DIR</string>
        <key>PATH</key><string>$_launchd_path</string>
    </dict>
    <key>StartInterval</key><integer>$PROXY_CAPS_TIMER_INTERVAL</integer>
    <key>StandardOutPath</key><string>/tmp/igm-proxy-caps.out</string>
    <key>StandardErrorPath</key><string>/tmp/igm-proxy-caps.err</string>
</dict>
</plist>
PLIST
}

proxy_caps_service_launchd_install() {
    . "$ROOT_DIR/scripts/core/launchd.sh"
    _dir="$HOME/Library/LaunchAgents"
    _plist="$_dir/com.igm.proxy-caps.plist"
    mkdir -p "$_dir" || return 1
    launchd_render_plist proxy_caps_service_launchd_plist > "$_plist" || return 1
    launchctl unload "$_plist" >/dev/null 2>&1 || true
    launchctl load "$_plist" || { rm -f "$_plist"; return 1; }
}

proxy_caps_service_cron_install() {
    _line="*/5 * * * * cd \"$ROOT_DIR\" && IGM_HOME=\"$IGM_HOME\" IGM_ROOT=\"$ROOT_DIR\" sh start.sh proxy caps check >/dev/null 2>&1  # igm-proxy-caps"
    _err=$(mktemp) || return 1
    if _existing=$(crontab -l 2>"$_err"); then
        :
    elif grep -q 'no crontab' "$_err" 2>/dev/null; then
        _existing=
    else
        rm -f "$_err"; return 1
    fi
    rm -f "$_err"
    printf '%s\n' "$_existing" | grep -v '# igm-proxy-caps' | { cat; printf '%s\n' "$_line"; } | crontab -
}

proxy_caps_service_install() {
    [ "${IGM_PROXY_CAPS_SKIP_SERVICE:-0}" = "1" ] && return 0
    if proxy_caps_service_systemd; then
        proxy_caps_service_systemd_install && return 0
    fi
    if [ "$(uname -s)" = "Darwin" ] && command -v launchctl >/dev/null 2>&1; then
        proxy_caps_service_launchd_install && return 0
    fi
    proxy_caps_service_cron_install
}

proxy_caps_service_remove() {
    [ "${IGM_PROXY_CAPS_SKIP_SERVICE:-0}" = "1" ] && return 0
    _dir=$(proxy_caps_service_systemd_dir)
    if [ -f "$_dir/$PROXY_CAPS_SYSTEMD_TIMER" ]; then
        systemctl --user disable --now "$PROXY_CAPS_SYSTEMD_TIMER" >/dev/null 2>&1 || true
        rm -f "$_dir/$PROXY_CAPS_SYSTEMD_TIMER" "$_dir/$PROXY_CAPS_SYSTEMD_SERVICE"
        systemctl --user daemon-reload >/dev/null 2>&1 || true
    fi
    _plist="$HOME/Library/LaunchAgents/com.igm.proxy-caps.plist"
    if [ -f "$_plist" ]; then
        launchctl unload "$_plist" >/dev/null 2>&1 || true
        rm -f "$_plist"
    fi
    _existing=$(crontab -l 2>/dev/null || true)
    if printf '%s\n' "$_existing" | grep -q '# igm-proxy-caps'; then
        printf '%s\n' "$_existing" | grep -v '# igm-proxy-caps' | crontab -
    fi
}

proxy_caps_service_status() {
    if [ -f "$(proxy_caps_service_systemd_dir)/$PROXY_CAPS_SYSTEMD_TIMER" ]; then
        printf 'systemd\n'
    elif [ -f "$HOME/Library/LaunchAgents/com.igm.proxy-caps.plist" ]; then
        printf 'launchd\n'
    elif crontab -l 2>/dev/null | grep -q '# igm-proxy-caps'; then
        printf 'crontab\n'
    else
        printf 'none\n'
    fi
}
