#!/bin/sh

[ -n "$__PROXYBASE_WALLET_CACHED" ] && return
__PROXYBASE_WALLET_CACHED=1

. scripts/validators/mnemonic.sh

PROXYBASE_MNEMONIC_KEY="PROXYBASE_MASTER_MNEMONIC"

_proxybase_read_mnemonic() {
    _pb_raw=$(awk -v key="$PROXYBASE_MNEMONIC_KEY" -F= '$1 == key { sub(/^[^=]*=/, ""); print; exit }' "$ENV_FILE" 2>/dev/null)
    [ -n "$_pb_raw" ] || return 0
    _pb_decoded=$(CORE_env_decode_credential "$_pb_raw")
    case "$_pb_decoded" in
        \'*\'|\"*\")
            _pb_decoded=$(CORE_env_decode_credential "$_pb_decoded")
            ;;
    esac
    printf '%s' "$_pb_decoded"
}

_proxybase_compose_image() {
    awk '
        /^    proxybasemarkets:$/ { in_service = 1; next }
        in_service && /^    [a-z0-9][a-z0-9-]*:$/ { exit }
        in_service && /^        image:/ {
            sub(/^        image:[[:space:]]*/, "")
            print
            exit
        }
    ' "$COMPOSE_DIR/compose.hosting.yml" 2>/dev/null
}

_proxybase_legacy_data_present() {
    for _pb_dir in "$DATA_DIR"/proxybasemarkets "$DATA_DIR"/proxybasemarkets-[0-9]*; do
        [ -d "$_pb_dir" ] || continue
        if [ -d "$_pb_dir/wallet" ] || [ -f "$_pb_dir/mnemonic.txt" ] \
            || [ -f "$_pb_dir/session_token" ] || [ -f "$_pb_dir/seller_config.json" ]; then
            return 0
        fi
    done
    return 1
}

_proxybase_verify_mnemonic() {
    _pb_image=$(_proxybase_compose_image) || return 1
    [ -n "$_pb_image" ] || return 1
    printf '%s\n' "$1" | "$CONTAINER_ALIAS" run --rm -i --network none --entrypoint /bin/sh \
        "$_pb_image" -c 'IFS= read -r phrase && exec /usr/local/bin/proxybase-cli wallet import "$phrase" --hd-index 0' >/dev/null 2>&1
}

_proxybase_generate_mnemonic() {
    _pb_image=$(_proxybase_compose_image) || return 1
    [ -n "$_pb_image" ] || return 1
    _pb_output=$("$CONTAINER_ALIAS" run --rm --network none \
        --entrypoint /usr/local/bin/proxybase-cli "$_pb_image" wallet create 2>/dev/null) || return 1
    _pb_phrase=$(printf '%s\n' "$_pb_output" | awk '
        /^Mnemonic \(SAVE THIS SECURELY\):/ {
            if (getline > 0) {
                gsub(/^[ \t\r]+|[ \t\r]+$/, "")
                print
            }
            exit
        }
    ')
    validate_mnemonic_phrase "$_pb_phrase" || return 1
    printf '%s' "$_pb_phrase"
}

_proxybase_store_mnemonic() {
    _pb_encoded=$(CORE_env_encode_credential "$1") || return 1
    CORE_upsert_env "$PROXYBASE_MNEMONIC_KEY" "$_pb_encoded" "$ENV_FILE" || return 1
    chmod 600 "$ENV_FILE" 2>/dev/null || true
    return 0
}

_proxybase_rewrite_quoted_mnemonic() {
    _pb_expected=$(CORE_env_encode_credential "$1") || return 1
    _pb_current=$(awk -v key="$PROXYBASE_MNEMONIC_KEY" -F= '$1 == key { sub(/^[^=]*=/, ""); print; exit }' "$ENV_FILE" 2>/dev/null)
    [ "$_pb_current" = "$_pb_expected" ] && return 0
    CORE_upsert_env "$PROXYBASE_MNEMONIC_KEY" "$_pb_expected" "$ENV_FILE" || return 1
    chmod 600 "$ENV_FILE" 2>/dev/null || true
    return 0
}

validate_selected_service() {
    _pb_phrase=$(_proxybase_read_mnemonic)
    if [ -n "$_pb_phrase" ]; then
        if ! validate_mnemonic_phrase "$_pb_phrase"; then
            printf "Invalid recovery phrase for %s.\n" "$1" >&2
            return 1
        fi
        if ! _proxybase_verify_mnemonic "$_pb_phrase"; then
            printf "Could not restore the wallet for %s.\n" "$1" >&2
            return 1
        fi
        _proxybase_rewrite_quoted_mnemonic "$_pb_phrase" || {
            printf "Could not update the recovery phrase for %s.\n" "$1" >&2
            return 1
        }
        return 0
    fi
    if _proxybase_legacy_data_present; then
        printf "Using the existing wallet for %s.\n" "$1" >&2
        return 0
    fi
    _pb_phrase=$(_proxybase_generate_mnemonic) || {
        printf "Could not create a wallet for %s.\n" "$1" >&2
        return 1
    }
    if ! _proxybase_store_mnemonic "$_pb_phrase"; then
        printf "Could not save the recovery phrase for %s.\n" "$1" >&2
        return 1
    fi
    printf "Wallet created for %s. Back up your IGM credentials.\n" "$1" >&2
    return 0
}
