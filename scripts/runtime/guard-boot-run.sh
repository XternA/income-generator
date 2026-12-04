#!/bin/sh
PATH="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin:${PATH:-}"
export PATH
: "${IGM_HOME:?IGM_HOME is required}"
IGM_ROOT="${IGM_ROOT:-$IGM_HOME}"
export IGM_ROOT
cd "$IGM_ROOT" || exit 1
exec sh start.sh guard boot
