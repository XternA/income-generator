#!/bin/sh

CORE_fetch_update() {
    _update_ref="refs/igm/update/$$"
    git fetch --no-tags --depth=1 origin "refs/tags/$1:$_update_ref" --quiet || return 1
    CORE_UPDATE_REF=$(git rev-parse --verify "$_update_ref") || return 1
    git update-ref -d "$_update_ref" "$CORE_UPDATE_REF" && CORE_UPDATE_COMMIT=$(git rev-parse --verify "$CORE_UPDATE_REF^{commit}")
}

CORE_apply_update() {
    _target="$1"
    _rc=0

    if [ -n "$_target" ]; then
        git diff --cached --quiet 2>/dev/null
        _staged=$?
        _head=$(git rev-parse --verify HEAD 2>/dev/null) || return 1
        [ "$_head" = "$2" ] || return 2
        [ "$_staged" -eq 0 ] || return 1
        git reset --hard --quiet "$CORE_UPDATE_COMMIT" &&
            git update-ref "refs/tags/$_target" "$CORE_UPDATE_REF" || return 1
    else
        git fetch --quiet 2>/dev/null && git reset --hard --quiet 2>/dev/null
        _rc=$?
        if [ "$_rc" -eq 0 ]; then
            if git symbolic-ref --quiet --short HEAD >/dev/null 2>&1; then
                git pull --quiet 2>/dev/null
            else
                _branch=$(git symbolic-ref --quiet --short refs/remotes/origin/HEAD 2>/dev/null)
                [ -n "$_branch" ] || _branch="origin/main"
                git checkout -B "${_branch#origin/}" "$_branch" --quiet 2>/dev/null
            fi
            _rc=$?
        fi
    fi

    return "$_rc"
}
