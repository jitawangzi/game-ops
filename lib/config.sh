#!/usr/bin/env bash
# ==============================================================================
# game-ops 分层配置加载器
# 加载顺序（后者覆盖前者）：
#   1. config/common/base.conf
#   2. config/common/jvm.conf
#   3. config/envs/<ENV>/env.conf
#   4. config/envs/<ENV>/secrets.conf               (可选，不入 Git)
#   5. config/servers/<SERVICE>.conf                (当指定 service 时)
#   6. config/envs/<ENV>/servers/<SERVICE>.conf     (可选，单环境单服覆盖)
# @author shuyongqiang
# ==============================================================================

if [[ -n "${__GAME_OPS_CONFIG_LOADED:-}" ]]; then
    return 0
fi
readonly __GAME_OPS_CONFIG_LOADED=1

# 解析当前环境名称（优先级: 参数 > OPS_ENV > config/current_env > test）
resolve_ops_env() {
    local requested="${1:-${OPS_ENV:-}}"
    if [[ -n "$requested" ]]; then
        printf '%s' "$requested"
        return 0
    fi

    local env_marker="${OPS_ROOT}/config/current_env"
    if [[ -f "$env_marker" ]]; then
        local val
        val="$(head -n 1 "$env_marker" | tr -d '[:space:]')"
        val="${val#$'\xef\xbb\xbf'}"
        if [[ -n "$val" ]]; then
            printf '%s' "$val"
            return 0
        fi
    fi

    printf '%s' "test"
}

# 标准化服务名称（支持简写 game/cross/login）
normalize_service_name() {
    case "${1:-}" in
        game|gameserver)   printf '%s' "gameserver" ;;
        cross|crossserver) printf '%s' "crossserver" ;;
        login|loginserver) printf '%s' "loginserver" ;;
        all)               printf '%s' "all" ;;
        "")                printf '%s' "" ;;
        *)                 printf '%s' "$1" ;;
    esac
}

# 主加载入口: load_ops_config [service_name] [env_name]
load_ops_config() {
    local raw_service="${1:-}"
    local raw_env="${2:-}"

    local service
    service="$(normalize_service_name "$raw_service")"
    case "$service" in
        ""|all|gameserver|crossserver|loginserver) ;;
        *) die "非法服务名: ${service}（允许: gameserver|crossserver|loginserver|all）" ;;
    esac
    local env_name
    env_name="$(resolve_ops_env "$raw_env")"
    if [[ ! "$env_name" =~ ^[A-Za-z0-9._-]+$ || "$env_name" == "." || "$env_name" == ".." ]]; then
        die "非法环境名: ${env_name}（仅允许字母/数字/._- 且禁止 . 或 ..）"
    fi

    export OPS_ENV="$env_name"
    export CONFIG_DIR="${OPS_ROOT}/config"
    export ENV_CONFIG_DIR="${CONFIG_DIR}/envs/${OPS_ENV}"

    [[ -d "$ENV_CONFIG_DIR" ]] || die "环境配置目录不存在: ${ENV_CONFIG_DIR}"

    # 1. 公共基础与 JVM 默认配置
    # shellcheck disable=SC1091
    [[ -f "${CONFIG_DIR}/common/base.conf" ]] && source "${CONFIG_DIR}/common/base.conf"
    # shellcheck disable=SC1091
    [[ -f "${CONFIG_DIR}/common/jvm.conf" ]] && source "${CONFIG_DIR}/common/jvm.conf"

    # 2. 环境级配置（覆盖公共默认）
    [[ -f "${ENV_CONFIG_DIR}/env.conf" ]] || die "缺少环境配置文件: ${ENV_CONFIG_DIR}/env.conf"
    # shellcheck disable=SC1090
    source "${ENV_CONFIG_DIR}/env.conf"

    # 3. 密钥配置（可选，服务器本地维护，不进 Git）
    if [[ -f "${ENV_CONFIG_DIR}/secrets.conf" ]]; then
        # shellcheck disable=SC1090
        source "${ENV_CONFIG_DIR}/secrets.conf"
    fi

    # 4. 服务级配置
    if [[ -n "$service" && "$service" != "all" ]]; then
        local srv_conf="${CONFIG_DIR}/servers/${service}.conf"
        [[ -f "$srv_conf" ]] || die "缺少服务配置文件: ${srv_conf}"
        # shellcheck disable=SC1090
        source "$srv_conf"

        local env_srv_conf="${ENV_CONFIG_DIR}/servers/${service}.conf"
        if [[ -f "$env_srv_conf" ]]; then
            # shellcheck disable=SC1090
            source "$env_srv_conf"
        fi
    fi

    # 5. 计算派生路径（确保环境/服务覆盖后路径始终一致）
    BASE_DIR="${BASE_DIR:-/server}"
    APP_BASE_DIR="${APP_BASE_DIR:-${BASE_DIR}/game}"
    BACKUP_BASE_DIR="${BACKUP_BASE_DIR:-${BASE_DIR}/backup}"
    PACKAGE_BASE_DIR="${PACKAGE_BASE_DIR:-${BASE_DIR}/packages}"
    LOG_BASE_DIR="${LOG_BASE_DIR:-${BASE_DIR}/log}"
    LOCK_DIR="${LOCK_DIR:-${LOG_BASE_DIR}/locks}"
    BIN_DIR="${OPS_ROOT}/bin"

    if [[ -n "${SERVER_NAME:-}" ]]; then
        if [[ ! "$SERVER_NAME" =~ ^[A-Za-z0-9._-]+$ || "$SERVER_NAME" == "." || "$SERVER_NAME" == ".." ]]; then
            die "非法 SERVER_NAME: ${SERVER_NAME}（仅允许字母/数字/._- 且禁止 . 或 ..）"
        fi
        GAME_DIR="${GAME_DIR:-${APP_BASE_DIR}/${SERVER_NAME}}"
        while [[ "$GAME_DIR" != "/" && "$GAME_DIR" == */ ]]; do
            GAME_DIR="${GAME_DIR%/}"
        done
        BACKUP_DIR="${BACKUP_DIR:-${BACKUP_BASE_DIR}/${SERVER_NAME}}"
        PACKAGE_DIR="${PACKAGE_DIR:-${PACKAGE_BASE_DIR}/${SERVER_NAME}}"
        SQL_DIR="${SQL_DIR:-${GAME_DIR}/sql}"
        SERVICE_LOG_DIR="${SERVICE_LOG_DIR:-${GAME_DIR}/logs}"
        PID_FILE="${PID_FILE:-${GAME_DIR}/${PROCESS_NAME:-${SERVER_NAME}}.pid}"
        STDOUT_LOG="${STDOUT_LOG:-${SERVICE_LOG_DIR}/${SERVER_STDOUT_LOG:-out.log}}"
        LOCK_FILE="${LOCK_FILE:-${LOCK_DIR}/${SERVER_NAME}.lock}"
    fi

    # 默认 Java 路径加载
    if [[ -n "${JAVA_ENV_SCRIPT:-}" && -f "${JAVA_ENV_SCRIPT}" ]]; then
        # shellcheck disable=SC1090
        source "${JAVA_ENV_SCRIPT}"
    elif [[ -n "${JAVA_HOME:-}" && -d "${JAVA_HOME}/bin" ]]; then
        case ":${PATH}:" in
            *":${JAVA_HOME}/bin:"*) ;;
            *) export PATH="${JAVA_HOME}/bin:${PATH}" ;;
        esac
    fi

    export BASE_DIR APP_BASE_DIR BACKUP_BASE_DIR PACKAGE_BASE_DIR LOG_BASE_DIR LOCK_DIR BIN_DIR
    export SERVER_NAME PROCESS_NAME GAME_DIR BACKUP_DIR PACKAGE_DIR SQL_DIR SERVICE_LOG_DIR PID_FILE STDOUT_LOG LOCK_FILE
}
