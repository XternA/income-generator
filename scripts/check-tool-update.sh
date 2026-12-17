#!/bin/sh

. scripts/core/version.sh
. scripts/core/update.sh

DEFER_RESULT=0
AUTO_YES=0
for _arg in "$@"; do
    [ "$_arg" = "--defer-result" ] && DEFER_RESULT=1
    [ "$_arg" = "--yes" ] && AUTO_YES=1
done

case "$1" in
    --force)
        if CORE_is_git_repo; then
            printf "Forcing update to latest version..."
            if CORE_apply_update; then
                printf "\nUpdate complete ✅\n"
                exit 0
            fi
            printf "\n"
        fi
        printf "Update failed ❌\n"
        exit 1
        ;;
    --update)
        approved=0
        for _attempt in 1 2 3; do
            CURRENT_COMMIT=
            if CORE_is_git_repo; then
                CURRENT_COMMIT=$(git rev-parse --verify HEAD 2>/dev/null) || break
            fi
            CORE_get_current_version
            CURRENT=$CORE_CURRENT_VERSION
            CORE_get_latest_version || continue
            LATEST=$CORE_LATEST_VERSION

            target=
            if CORE_is_update_available "$CURRENT" "$LATEST" || [ "${CURRENT#v}" = "${LATEST#v}" ]; then
                [ -n "$CURRENT_COMMIT" ] || break
                CORE_fetch_update "$LATEST" 2>/dev/null || continue
                target=$LATEST
            fi

            if [ -n "$CURRENT_COMMIT" ]; then
                head=$(git rev-parse --verify HEAD 2>/dev/null) || break
                [ "$head" = "$CURRENT_COMMIT" ] || continue
            fi
            if [ -z "$target" ] || git merge-base --is-ancestor "$CORE_UPDATE_COMMIT" "$CURRENT_COMMIT" 2>/dev/null; then
                [ -z "$target" ] || git update-ref "refs/tags/$target" "$CORE_UPDATE_REF" 2>/dev/null || break
                [ "$DEFER_RESULT:$approved" = 1:1 ] && exit 12
                exit 10
            fi

            if [ "$approved" = 0 ]; then
                printf "New update available 🚀\n"
                printf "Current version: %s → Update to: %s\n\n" "$CURRENT" "$target"
                if [ "$AUTO_YES" = "1" ] || [ ! -t 0 ]; then
                    choice=Y
                else
                    printf "Do you want to update now? [Y/N]: "; read -r choice
                fi
                case "$choice" in
                    [Yy]*) approved=1 ;;
                    *)
                        printf "\nUpdate skipped ❌\n"
                        exit 11
                        ;;
                esac
            fi

            CORE_get_latest_version && [ "$CORE_LATEST_VERSION" = "$target" ] || continue
            remote_ref=$(git ls-remote --exit-code --refs origin "refs/tags/$target" 2>/dev/null) || continue
            [ "$remote_ref" = "$(printf '%s\trefs/tags/%s' "$CORE_UPDATE_REF" "$target")" ] || continue

            CORE_apply_update "$target" "$CURRENT_COMMIT" 2>/dev/null
            case "$?" in
                0)
                    [ "$DEFER_RESULT" = 1 ] || printf "Update complete ✅\n"
                    rm -f /tmp/igm_updater
                    exit 0
                    ;;
                2) continue ;;
                *) break ;;
            esac
        done
        [ "$DEFER_RESULT" = 1 ] || printf "Update failed ❌\n" >&2
        exit 1
        ;;
    *)
        CACHE="/tmp/igm_updater"

        # Use cache if fresh (< 15 minutes = 900 seconds)
        if [ -f "$CACHE" ]; then
            CACHE_TIME=$(head -n 1 "$CACHE" 2>/dev/null)
            NOW=$(date +%s 2>/dev/null || echo 0)
            [ "$NOW" -gt 0 ] && [ "$CACHE_TIME" -gt 0 ] 2>/dev/null && [ $((NOW - CACHE_TIME)) -lt 900 ] && tail -n +2 "$CACHE" && exit 0
        fi

        CORE_is_git_repo && git fetch --tags --quiet 2>/dev/null
        CORE_get_current_version
        CURRENT=$CORE_CURRENT_VERSION
        CORE_get_latest_version
        LATEST=$CORE_LATEST_VERSION

        # Store timestamp on first line, message on remaining lines
        NOW=$(date +%s 2>/dev/null)
        if CORE_is_update_available "$CURRENT" "$LATEST"; then
            {
                echo "$NOW"
                printf "\033[1;5;31m%s\033[0m\n" "New tool update available! 🚀\n"
            } > "$CACHE"
            tail -n +2 "$CACHE"
        else
            echo "$NOW" > "$CACHE"
        fi
        ;;
esac
