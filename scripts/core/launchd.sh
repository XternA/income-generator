#!/bin/sh

launchd_xml_text() {
    printf '%s\n' "$1" | sed 's/&/\&amp;/g; s/</\&lt;/g; s/>/\&gt;/g'
}

launchd_render_plist() (
    _launchd_path="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
    for _tool in brew docker docker-compose; do
        _tool_path=$(command -v "$_tool" 2>/dev/null) || continue
        case "$_tool_path" in
            /*) _launchd_path="${_tool_path%/*}:$_launchd_path" ;;
        esac
    done

    ROOT_DIR=$(launchd_xml_text "$ROOT_DIR") || return 1
    IGM_HOME=$(launchd_xml_text "$IGM_HOME") || return 1
    _launchd_path=$(launchd_xml_text "$_launchd_path") || return 1
    "$1"
)
