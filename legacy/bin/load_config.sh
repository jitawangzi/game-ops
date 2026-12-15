#!/bin/bash

# 可见标记，便于调试
echo "[load_config.sh] entered"

# --- 在加载系统 profile 前临时关闭 nounset（-u），加载后恢复 ---
__restore_nounset=0
if set -o | grep -q 'nounset.*on'; then
  __restore_nounset=1
  set +u
fi

# 加载系统环境（与旧版一致）
[ -f /etc/profile ] && . /etc/profile
[ -f /etc/profile.d/server_env.sh ] && . /etc/profile.d/server_env.sh

# 恢复 nounset
if [ "$__restore_nounset" = "1" ]; then
  set -u
fi
unset __restore_nounset

# --- 统一的临时文件清理机制（安全，支持 set -u，多次 source） ---
# 确保数组存在，即便多次 source 也不出错
if ! declare -p __CFG_TMP_FILES >/dev/null 2>&1; then
  declare -a __CFG_TMP_FILES=()
fi

__cleanup_cfg_tmp() {
  # 以容错方式执行，避免 set -e/-u 导致退出
  set +e
  # 数组不存在直接返回
  if ! declare -p __CFG_TMP_FILES >/dev/null 2>&1; then
    return 0
  fi
  # 拷贝快照，避免遍历中修改
  local files=()
  if [ ${#__CFG_TMP_FILES[@]} -gt 0 ]; then
    files=("${__CFG_TMP_FILES[@]}")
  fi
  for f in "${files[@]}"; do
    if [ -n "$f" ] && [ -e "$f" ] && [ -f "$f" ] && [[ "$f" == /tmp/* ]]; then
      rm -f -- "$f"
    fi
  done
  set -e
}
# 仅设置一次 EXIT trap
if ! trap -p EXIT | grep -q "__cleanup_cfg_tmp"; then
  trap '__cleanup_cfg_tmp' EXIT
fi

# --- 预处理并加载配置文件（保留迭代展开行为，加入安全防护） ---
process_and_load_configs() {
    local dir="$1"

    # 生成唯一临时文件并登记
    local temp_config
    temp_config="$(mktemp /tmp/combined_config.XXXXXX)"
    __CFG_TMP_FILES+=("$temp_config")

    local max_iterations=10

    # 收集 KEY=VALUE 行（与旧版相同的筛选规则）
    if [ -d "$dir" ]; then
      for conf in "$dir"/*.conf; do
        [ -f "$conf" ] || continue
        awk -F= '/^[A-Za-z_][A-Za-z0-9_]*=/{print}' "$conf" >> "$temp_config"
      done
    fi

    # 排序去重（按 key 去重）
    if [ -s "$temp_config" ]; then
      local sorted="${temp_config}.sorted"
      sort -u -t '=' -k 1,1 "$temp_config" > "$sorted"
      mv "$sorted" "$temp_config"
    fi

    # 默认 BASE_DIR
    : "${BASE_DIR:=/server}"
    export BASE_DIR

    local iteration=0
    local changes=1

    # 通过多轮迭代，让组合变量在依赖就绪后收敛（保留旧功能）
    while [ $changes -eq 1 ] && [ $iteration -lt $max_iterations ]; do
        changes=0
        iteration=$((iteration + 1))

        [ -f "$temp_config" ] || break

        while IFS='=' read -r key value; do
            [ -n "$key" ] || continue
            # 合法变量名校验
            if ! echo "$key" | grep -q '^[A-Za-z_][A-Za-z0-9_]*$'; then
                continue
            fi

            # 去掉值两端引号
            value=$(echo "$value" | sed -e 's/^[[:space:]]*["\x27]//' -e 's/["\x27][[:space:]]*$//')

            # 安全尝试展开：在子 shell 中 set +e +u，失败则跳过该键，等待下一轮
            # 这样避免 set -e/-u 导致退出，同时保留“组合变量最终展开”的旧行为
            local expanded_value current_value
            if expanded_value="$(
                  ( set +e; set +u; eval 'printf "%s" "'"$value"'"' ) 2>/dev/null
                )"; then
                :
            else
                # 本轮无法安全展开（多为依赖未就绪或语法不完整），跳过该键
                continue
            fi

            # 读取当前值（安全方式获取，未定义则为空）
            eval "current_value=\${$key-}"

            # 值发生变化则导出并标记变化
            if [ "${expanded_value-}" != "${current_value-}" ]; then
                export "$key=$expanded_value"
                changes=1
                if [ -n "${DEBUG-}" ]; then
                    echo "DEBUG: Setting $key = $expanded_value"
                fi
            fi
        done < "$temp_config"
    done

    if [ -n "${DEBUG-}" ]; then
        echo "=== Final Configuration (snapshot) ==="
        echo "BASE_DIR = ${BASE_DIR-}"
        echo "SERVER_TYPE = ${SERVER_TYPE-}"
        echo "SERVER_NAME = ${SERVER_NAME-}"
        echo "BACKUP_BASE_DIR = ${BACKUP_BASE_DIR-}"
        echo "BACKUP_DIR = ${BACKUP_DIR-}"
        echo "MYSQL_HOST = ${MYSQL_HOST-}, MYSQL_DB = ${MYSQL_DB-}, MYSQL_BIN = ${MYSQL_BIN-}"
        echo "MYSQL_CONNECT_CMD = ${MYSQL_CONNECT_CMD-}"
        echo "REDIS_BIN = ${REDIS_BIN-}, REDIS_HOST1 = ${REDIS_HOST1-}, REDIS_PORT1 = ${REDIS_PORT1-}"
        echo "======================================"
    fi
}

# --- 调试函数（保留） ---
debug_config() {
    echo "=== 配置变量列表 ==="
    echo "当前配置目录: $1"
    echo "------------------"
    env | sort | while IFS='=' read -r key value; do
        if echo "$key" | grep -q '^[A-Za-z_]'; then
            printf "%-30s = %s\n" "$key" "$value"
        fi
    done
    echo "------------------"
}

# --- 主配置加载（与旧版顺序一致） ---
load_config() {
    local server_type="${1-}"
    local config_base="/server/config"

    # 避免重复加载
    if [ -n "${CONFIG_LOADED-}" ]; then
        return 0
    fi

    # 如果调用未传参，尝试用环境变量 SERVER_TYPE
    if [ -z "$server_type" ] && [ -n "${SERVER_TYPE-}" ]; then
        server_type="$SERVER_TYPE"
    fi

    if [ -z "$server_type" ]; then
        echo "错误: 必须指定服务器类型(SERVER_TYPE)给 load_config" >&2
        return 1
    fi

    # 1) 通用配置
    if [ -d "${config_base}/common" ]; then
        process_and_load_configs "${config_base}/common"
    fi

    # 2) 服务器特定配置（覆盖通用配置）
    local server_config_dir="${config_base}/servers/${server_type}"
    if [ -d "$server_config_dir" ]; then
        process_and_load_configs "$server_config_dir"
    else
        echo "错误: 服务器配置目录不存在: ${server_config_dir}" >&2
        return 1
    fi

    # 基本校验
    if [ -z "${SERVER_NAME-}" ]; then
        echo "错误: SERVER_NAME 未定义（检查 ${server_config_dir}/*.conf）" >&2
        return 1
    fi

    export CONFIG_LOADED=1
    return 0
}

# --- 初始化入口（默认“兼容旧行为”：总是从 get_server_type 获取） ---
init_config() {
    echo "[load_config.sh] init_config begin, SERVER_TYPE=${SERVER_TYPE-<unset>}"
    # 加载公共函数
    source "/server/bin/common_functions.sh"

    # 是否尊重调用方的 SERVER_TYPE：默认不尊重（与旧版一致，保证兼容）
    if [ "${RESPECT_CALLER_SERVER_TYPE-0}" = "1" ] && [ -n "${SERVER_TYPE-}" ]; then
        : # 使用调用方提供的 SERVER_TYPE
    else
        SERVER_TYPE="$(get_server_type)" || return 1
        export SERVER_TYPE
    fi

    load_config "${SERVER_TYPE}" || return 1
}

init_config