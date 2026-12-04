#!/bin/sh

[ -n "$__SHARED_COMPONENT_CACHED" ] && return
__SHARED_COMPONENT_CACHED=1

# Shared paths
export ROOT_DIR=$(pwd)
export IGM_HOME="${IGM_HOME:-$ROOT_DIR}"
export ENV_FILE="$IGM_HOME/.env.run"
export VAULT_FILE="$IGM_HOME/.env"
export ENV_SYSTEM_FILE="$IGM_HOME/.env.system"
export ENV_DEPLOY_FILE="$IGM_HOME/.env.deploy"
export ENV_DEPLOY_PROXY_FILE="$IGM_HOME/.env.deploy.proxy"
export ENV_IMAGE_TAG_FILE="$IGM_HOME/.env.image.tag"
export ENV_PLATFORM_OVERRIDE_FILE="$IGM_HOME/.env.platform.override"
export JSON_FILE="$IGM_HOME/apps.json"
export COMPOSE_DIR="$ROOT_DIR/compose"
export PROXY_FILE="$IGM_HOME/proxies.txt"
export PROXY_INSTALL_LIMIT="$IGM_HOME/.env.proxy.limit"

# Docker project labels
export IGM_PROJECT_LABEL="project=standard"
export IGM_PROXY_PROJECT_LABEL="project=proxy"

# Compose environment files
export SYSTEM_ENV_FILES="
--env-file $ENV_FILE
--env-file $ENV_SYSTEM_FILE
--env-file $ENV_IMAGE_TAG_FILE
--env-file $ENV_PLATFORM_OVERRIDE_FILE
"

. scripts/system-detect.sh


case "$OS_DOCKER_ARCH" in
    arm32v7) IGM_WATCHTOWER_PLATFORM=${IGM_WATCHTOWER_PLATFORM:-linux/arm/v6} ;;
    *)       IGM_WATCHTOWER_PLATFORM=${IGM_WATCHTOWER_PLATFORM:-} ;;
esac
export IGM_WATCHTOWER_PLATFORM

# Runtime commands
export SYS_INFO="sh scripts/arch.sh"
export ENCRYPTOR="sh scripts/encryptor.sh"
export CLEANUP="sh scripts/cleanup.sh"
export POST_OPS="sh scripts/post-operation.sh"
export APP_SELECTION="sh scripts/app-selection.sh"
export APP_CONFIG="sh scripts/app-config.sh"
export BACKUP_RESTORE="sh scripts/backup-restore.sh"
export SET_LIMIT="sh scripts/set-limit.sh"
export UPDATE_CHECKER="sh scripts/check-tool-update.sh"
export VIEW_CONFIG="sh scripts/config-viewer.sh"

export ENCRYPT_CRED="$ENCRYPTOR -e"
export DECRYPT_CRED="$ENCRYPTOR -d"

case "$OS" in
    Linux)
        export SED="sed" 
        export SED_INPLACE="sed -i"
        ;;
    Darwin) 
        export SED="gsed"
        export SED_INPLACE="gsed -i"
        ;;
esac
