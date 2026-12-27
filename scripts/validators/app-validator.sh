#!/bin/sh

[ -n "$__APP_VALIDATOR_CACHED" ] && return
__APP_VALIDATOR_CACHED=1

validate_app_predeploy() (
    [ -n "$1" ] || return 0
    validators=$(jq -r --arg selected "$1" '
        ($selected | ascii_downcase | split("\n")) as $selection
        | .[] | select(has("predeploy_validator"))
        | (.name | ascii_downcase) as $name
        | ((.alias // .name) | ascii_downcase) as $service
        | has("service_enabled") as $has_service
        | select(any($selection[];
            . == $name or . == $service or ($has_service and . == ($service + "-pot"))
        ))
        | if (.predeploy_validator | test("^[a-z0-9]+(-[a-z0-9]+)*\\z"))
          then [.predeploy_validator, .name] | @tsv
          else error("Invalid validator") end
    ' "$JSON_FILE" 2>/dev/null) || {
        printf 'Could not resolve validators for selected applications.\n' >&2
        return 1
    }
    [ -n "$validators" ] || return 0

    printf '%s\n' "$validators" | while read -r validator app; do
        (
            path="scripts/validators/$validator.sh"
            if [ ! -f "$path" ] || [ -L "$path" ] || [ ! -r "$path" ]; then
                printf "Could not load the validator for %s.\n" "$app" >&2
                exit 1
            fi
            validate_selected_service() {
                printf "Invalid validator for %s.\n" "$app" >&2
                return 1
            }
            # The catalogue selects the validator at runtime.
            # shellcheck source=/dev/null
            . "$path" || exit 1
            validate_selected_service "$app"
        ) || return $?
    done
)
