#!/bin/sh

[ -n "$__MNEMONIC_VALIDATOR_CACHED" ] && return
__MNEMONIC_VALIDATOR_CACHED=1

validate_mnemonic_phrase() {
    printf '%s\n' "$1" | awk '
        BEGIN { ok = 0 }
        {
            if ($0 ~ /^[a-z]+( [a-z]+)*$/) {
                n = split($0, words, " ")
                if (n >= 12 && n <= 24 && n % 3 == 0) ok = 1
            }
            exit
        }
        END { exit !ok }
    '
}
