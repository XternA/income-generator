#!/bin/sh

set -eu
_tmp=$(mktemp -d)
trap 'rm -rf "$_tmp"' EXIT
if ! LC_ALL=C crontab -l > "$_tmp/current" 2> "$_tmp/error"; then
    grep -qi 'no crontab' "$_tmp/error" || exit 1
    : > "$_tmp/current"
fi

awk '!(/^@reboot .*  # igm-guard-boot$/ || /^\*\/5 .*  # igm-guard-maintenance$/)' "$_tmp/current" > "$_tmp/new"
if [ "$1" != remove ]; then
    quote() {
        printf "'"; printf '%s' "$1" | sed "s/'/'\\\\''/g"; printf "'"
    }
    case "$IGM_ROOT$IGM_HOME$PATH" in *'
'*) exit 1 ;; esac
    _env="cd $(quote "$IGM_ROOT") && IGM_ROOT=$(quote "$IGM_ROOT") IGM_HOME=$(quote "$IGM_HOME") PATH=$(quote "$PATH")"
    {
        if [ "$1" = install ]; then
            printf '@reboot %s sh start.sh guard boot >/dev/null 2>&1  # igm-guard-boot\n' "$_env"
        fi
        printf '*/5 * * * * %s sh scripts/runtime/guard-maintenance.sh >/dev/null 2>&1  # igm-guard-maintenance\n' "$_env"
    } | sed 's/%/\\%/g' >> "$_tmp/new"
fi
cmp -s "$_tmp/current" "$_tmp/new" || crontab - < "$_tmp/new"
