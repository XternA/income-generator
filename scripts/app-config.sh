#!/bin/sh

[ -n "$__APP_CONFIG_CACHED" ] && return
__APP_CONFIG_CACHED=1

BANNER_MODE=config
. scripts/banner.sh
. scripts/util/uuid-generator.sh
. scripts/util/app-import-reader.sh

__reorder_config_file() { CORE_reorder_config_file; }

write_entry() {
    _encoded_input=$(CORE_env_encode_credential "$input")
    if [ "$is_update" = true ]; then
        CORE_env_set "$ENV_FILE" "$entry_name" "$_encoded_input"
    else
        if [ ! -s "$ENV_FILE" ]; then
            CORE_env_append "$ENV_FILE" "$entry_name" "$_encoded_input"
        else
            [ "$is_new_app" = true ] && {
                printf '\n' >> "$ENV_FILE"
                is_new_app=false
            }
            CORE_env_append "$ENV_FILE" "$entry_name" "$_encoded_input"
        fi
    fi
}

input_new_value() {
    printf "Enter a new value for $RED$entry_name$NC (or press Enter to skip): "; read -r input < /dev/tty
    [ -n "$input" ] && write_entry
}

process_new_entry() {
    if [ "$entry" != "$entry_name" ]; then
        input="$(generate_uuid $uuid_type)"
        write_entry
        printf "A new UUID has been auto-generated for $RED$entry_name$NC: $YELLOW$input$NC\n\n"
        [ -n "$registration" ] && printf "${YELLOW}$registration$input${NC}\n\n"
        printf "Press Enter to continue..."; read -r input </dev/tty
    else
        input_new_value
    fi
}

process_uuid_user_choice() {
    printf "Do you want to auto-generate a new UUID for $RED$entry_name$NC? (Y/N): "; read -r input < /dev/tty
    case "$input" in
        [yY]) process_new_entry ;;
        *)
            printf "Do you want to define an existing UUID? (Y/N): "; read -r input < /dev/tty
            case "$input" in
                [yY])
                    input_new_value
                    return
                    ;;
            esac
            ;;
    esac
}

display_app_details() {
    printf "\n[ ${GREEN}%s${NC} ]\n" "$name"
    if [ -n "$url" ]; then
        [ "$OS_IS_DARWIN" = "true" ] && key_modifier="Command" || key_modifier="CTRL"
        if [ "${no_registration:-}" = true ]; then
            printf "Go to ${BLUE}%s${NC} ($key_modifier + Click)\n" "$url"
        else
            printf "Go to ${BLUE}%s${NC} to register an account. ($key_modifier + Click)\n" "$url"
        fi
    fi
    [ -n "$description" ] && printf "Description: ${YELLOW}%s${NC}\n" "$description"
    [ -n "$description_ext" ] && printf "${YELLOW}%s${NC}\n" "$description_ext"
    echo
}

process_entries() {
    app_data=$(extract_and_map_app_data_field .name .is_enabled .service_enabled .url .no_registration .description .description_ext .registration .properties:array .uuid_type)
    total_enabled_apps=$(printf '%s\n' "$app_data" | awk 'NF{n++} END{print n+0}')

    if [ "$total_enabled_apps" -eq 0 ]; then
        display_banner
        printf "\n${YELLOW}No applications currently enabled.${NC}\n\n"
        printf "Please select and enable applications first\nto configure their credentials.\n"
        return
    fi

    : > "$REF_FILE"
    existing_entries=$([ -f "$ENV_FILE" ] && awk -F '=' '{print $1}' "$ENV_FILE" | tr '\n' '|')

    printf '%s\n' "$app_data" | while IFS= read -r config_entry; do
        eval "$config_entry" || continue

        [ "$is_enabled" = "false" ] && [ "$service_enabled" != "true" ] && continue
        entry_count=$((entry_count + 1))
        is_new_app=true

        display_banner
        printf "Total applications: ${RED}$TOTAL_APPS${NC}\n"
        printf "\nConfiguring application ${RED}$entry_count${NC} of ${RED}$total_enabled_apps${NC}\n"
        display_app_details

        if [ -n "$properties" ]; then
            for entry in $properties; do
                case "$entry" in
                    "#"*)
                        require_uuid="#"
                        entry_name="${entry#\#}"
                        ;;
                    *)
                        require_uuid=""
                        entry_name="${entry#\?}"
                        ;;
                esac

                is_update=false
                case "|$existing_entries|" in
                    *"|$entry_name|"*) is_update=true ;;
                esac

                if [ "$require_uuid" = "#" ]; then
                    process_uuid_user_choice
                else
                    input_new_value
                fi
            done
        else
            printf "Press Enter to continue..."; read -r _ < /dev/tty
        fi
    done

    display_banner
    if [ "$ENV_FILE" -nt "$REF_FILE" ]; then
        __reorder_config_file
        printf "${YELLOW}Done configuring config file.${NC}\n"
    elif [ "$config_interrupted" = "true" ]; then
        printf "${RED}Configuration cancelled.${NC}\n"
    else
        printf "${RED}No changes made to config file.${NC}\n"
    fi
    rm -f "$REF_FILE"
}

configure_app_inline() {
    app_name="$1"

    app_data=$(extract_and_map_single_app_field "$app_name" .name .url .no_registration .description .description_ext .properties:array .uuid_type .registration)
    eval "$app_data"

    : > "$REF_FILE"

    display_banner
    printf "Setting up credentials for...\n"
    display_app_details

    if [ -n "$properties" ]; then
        existing_entries=$([ -f "$ENV_FILE" ] && awk -F '=' '{print $1}' "$ENV_FILE" | tr '\n' '|')

        for entry in $properties; do
            case "$entry" in
                "#"*)
                    require_uuid="#"
                    entry_name="${entry#\#}"
                    ;;
                *)
                    require_uuid=""
                    entry_name="${entry#\?}"
                    ;;
            esac

            is_update=false
            case "|$existing_entries|" in
                *"|$entry_name|"*) is_update=true ;;
            esac

            if [ "$require_uuid" = "#" ]; then
                process_uuid_user_choice
            else
                input_new_value
            fi
        done
    fi

    if [ "$ENV_FILE" -nt "$REF_FILE" ]; then
        __reorder_config_file
        printf "\nDone configuring ${GREEN}$name${NC}.\n"
    elif [ "$config_interrupted" = "true" ]; then
        printf "\n${RED}Configuration cancelled.${NC}\n"
    else
        printf "\n${GREEN}$name${NC} not configured.\n"
    fi
    rm -f "$REF_FILE"

    printf "\nPress Enter to continue..."; read -r _ < /dev/tty
    return 0
}

# Main script
REF_FILE=".igm_config_ref_$$"
config_interrupted=false
trap 'config_interrupted=true' INT

[ ! -f "$ENV_FILE" ] && : > "$ENV_FILE"

if [ "$1" = "--config" ] && [ -n "$2" ]; then
    configure_app_inline "$2"
else
    printf "Start application setup process? (Y/N): "; read -r input
    case "$input" in
        [yY]) process_entries ;;
        *) printf "\n${RED}No changes made to config file.${NC}\n" ;;
    esac
    printf "\nPress Enter to continue..."; read -r _ < /dev/tty
fi
