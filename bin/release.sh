#!/usr/bin/env bash
# ==============================================================================
# game-ops 远程发布脚本（替代旧版 restart.sh / restart_background.sh / install_*.sh）
# 标准发布流水线:
#   加锁 -> 校验安装包 -> 备份现网目录 -> 优雅停服 -> 清理并解压 -> 可选执行 SQL -> 启动并验活
#
# 用法:
#   release.sh <gameserver|crossserver|loginserver> [options]
#
# 选项:
#   -e, --env <env>         指定环境（默认读取 config/current_env 或 test）
#   -p, --package <path>    指定安装包路径（默认 /server/packages/<service>/<PACKAGE_NAME>）
#   --clean-lib             解压前清空 lib/*（全量更新依赖时使用，等同旧 LIB_CLEAR=1）
#   --run-sql               解压后自动执行 sql/update.sql（幂等记录到 sql_updates 表）
#   --no-backup             跳过发布前备份（仅测试调试建议）
#   --skip-start            只安装不启动
#   --force-stop            优雅停服超时后强杀
#   --sync-log4j2           备份现网 log4j2.xml 并从运维模板覆盖刷新
#   --background            后台异步执行并记录到 /server/log/<service>_release.log
#   -h, --help              显示帮助
#
# @author shuyongqiang
# ==============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd -P "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
# shellcheck source=../lib/common.sh
source "${SCRIPT_DIR}/../lib/common.sh"
# shellcheck source=../lib/config.sh
source "${SCRIPT_DIR}/../lib/config.sh"

usage() {
    cat <<'EOF'
用法:
  release.sh <service> [options]

参数:
  service   gameserver(game) | crossserver(cross) | loginserver(login)

选项:
  -e, --env <env>         指定环境
  -p, --package <path>    指定安装包路径（默认 ${PACKAGE_DIR}/${PACKAGE_NAME}）
  --clean-lib             清理目标目录 lib/* 后解压（全量包推荐）
  --run-sql               自动执行 ${SQL_DIR}/${UPDATE_SQL_FILE}
  --no-backup             跳过发布前备份
  --skip-start            安装完成后不启动服务
  --force-stop            优雅停服超时后强制 SIGKILL
  --sync-log4j2           备份现网 log4j2.xml 并从运维模板覆盖刷新
  --background            后台异步执行（供 GM/游戏内触发重启）
  -h, --help              显示帮助
EOF
}

main() {
    if [[ $# -lt 1 ]]; then
        usage
        exit 1
    fi

    local raw_service="$1"
    shift

    local env_name=""
    local pkg_path=""
    local clean_lib="${LIB_CLEAR:-0}"
    local run_sql="0"
    local no_backup="0"
    local skip_start="0"
    local force_stop="0"
    local background="0"
    local sync_log4j2="0"

    local orig_args=("$raw_service")
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -e|--env)       [[ $# -ge 2 ]] || die "选项 $1 缺少参数值"; env_name="$2"; orig_args+=("$1" "$2"); shift 2 ;;
            -p|--package)   [[ $# -ge 2 ]] || die "选项 $1 缺少参数值"; pkg_path="$2"; orig_args+=("$1" "$2"); shift 2 ;;
            --clean-lib)    clean_lib="1"; orig_args+=("$1"); shift ;;
            --run-sql)      run_sql="1"; orig_args+=("$1"); shift ;;
            --no-backup)    no_backup="1"; orig_args+=("$1"); shift ;;
            --skip-start)   skip_start="1"; orig_args+=("$1"); shift ;;
            --force-stop)   force_stop="1"; orig_args+=("$1"); shift ;;
            --sync-log4j2)  sync_log4j2="1"; orig_args+=("$1"); shift ;;
            --background)   background="1"; shift ;;
            -h|--help)      usage; exit 0 ;;
            *)              die "未知选项: $1" ;;
        esac
    done

    local service
    service="$(normalize_service_name "$raw_service")"
    [[ "$service" == "all" ]] && die "release.sh 请逐个指定具体服务（gameserver / crossserver / loginserver）"

    load_ops_config "$service" "$env_name"

    # 后台异步模式：重新派发自身到 nohup，写入独立发布日志
    if [[ "$background" == "1" ]]; then
        ensure_dir "$LOG_BASE_DIR"
        local bg_log="${LOG_BASE_DIR}/${SERVER_NAME}_release.log"
        log_info "已在后台触发 ${SERVER_NAME} 发布流程，日志: ${bg_log}"
        nohup "${SCRIPT_DIR}/release.sh" "${orig_args[@]}" >> "$bg_log" 2>&1 < /dev/null 9>&- &
        log_info "后台发布进程 PID: $!"
        exit 0
    fi

    # 1. 并发锁保护
    acquire_service_lock "$LOCK_FILE" 30 || exit 1
    ensure_dir "$LOG_BASE_DIR"
    OPS_LOG_FILE="${LOG_BASE_DIR}/${SERVER_NAME}_release.log"

    log_info "================ 开始发布 ${PROCESS_NAME} (${SERVER_NAME}, env=${OPS_ENV}) ================"

    # 2. 解析并校验安装包（兼容旧路径 ${APP_BASE_DIR}/${PACKAGE_NAME}）
    if [[ -z "$pkg_path" ]]; then
        if [[ -f "${PACKAGE_DIR}/${PACKAGE_NAME}" ]]; then
            pkg_path="${PACKAGE_DIR}/${PACKAGE_NAME}"
        elif [[ -f "${APP_BASE_DIR}/${PACKAGE_NAME}" ]]; then
            pkg_path="${APP_BASE_DIR}/${PACKAGE_NAME}"
        else
            pkg_path="${PACKAGE_DIR}/${PACKAGE_NAME}"
        fi
    fi

    verify_archive "$pkg_path" || die "安装包校验失败: ${pkg_path}"

    # 检查包新鲜度
    local file_mtime now_ts age_sec
    file_mtime="$(stat -c %Y "$pkg_path" 2>/dev/null || echo 0)"
    now_ts="$(date +%s)"
    age_sec=$((now_ts - file_mtime))
    if [[ "$file_mtime" -gt 0 && "$age_sec" -gt "${PACKAGE_STALE_WARN_SEC:-3600}" ]]; then
        log_warn "安装包 ${pkg_path} 已超过 $((age_sec / 60)) 分钟未更新，请确认是否为最新构建产物！"
    fi

    check_disk_space "$BASE_DIR" "${MIN_FREE_DISK_GB:-2}" || exit 1
    ensure_dir "$GAME_DIR"

    # 3. 发布前备份（目录非空时才备份）
    if [[ "$no_backup" == "0" ]]; then
        if [[ -n "$(ls -A "$GAME_DIR" 2>/dev/null || true)" ]]; then
            log_info "[Step 1/5] 备份现网目录..."
            "${SCRIPT_DIR}/backup.sh" "$service" --env "$OPS_ENV" 9>&-
        else
            log_info "[Step 1/5] 目标目录为空（首次部署），跳过备份"
        fi
    else
        log_warn "[Step 1/5] 已按参数 --no-backup 跳过备份"
    fi

    # 4. 优雅停服
    log_info "[Step 2/5] 停止服务..."
    local stop_args=("$service" "stop" "--env" "$OPS_ENV")
    [[ "$force_stop" == "1" ]] && stop_args+=("--force")
    GAME_OPS_LOCK_HELD=1 "${SCRIPT_DIR}/serverctl.sh" "${stop_args[@]}" 9>&-

    # 5. 清理旧文件并解压新包
    log_info "[Step 3/5] 清理旧代码并解压 ${pkg_path} -> ${GAME_DIR} ..."
    local clean_dirs=()
    read -r -a clean_dirs <<< "${CLEAN_DIRS:-cn mapping xml}"
    local dir_name
    for dir_name in "${clean_dirs[@]}"; do
        # 安全护栏：仅允许相对子路径（白名单字符，禁止绝对路径、. / .. 段与通配符）
        if [[ ! "$dir_name" =~ ^[A-Za-z0-9._-]+(/[A-Za-z0-9._-]+)*$ ]] \
            || [[ "$dir_name" == "." || "$dir_name" == ".." || "$dir_name" == */. || "$dir_name" == ./* || "$dir_name" == */./* || "$dir_name" == */.. || "$dir_name" == ../* || "$dir_name" == */../* ]]; then
            die "非法 CLEAN_DIRS 项: ${dir_name}"
        fi
        rm -rf "${GAME_DIR:?}/${dir_name}"
    done

    if [[ "$clean_lib" == "1" ]]; then
        log_info "已启用 --clean-lib，清理 ${GAME_DIR}/lib/*"
        rm -rf "${GAME_DIR:?}/lib"
        mkdir -p "${GAME_DIR}/lib"
    fi

    extract_archive "$pkg_path" "$GAME_DIR" || die "解压失败: ${pkg_path}"

    # 补齐环境级/服务级托管配置（默认首次部署自动初始化，显式传 --sync-log4j2 时备份并刷新）
    local log4j_tpl=""
    if [[ -f "${ENV_CONFIG_DIR}/servers/${SERVER_NAME}-log4j2.xml" ]]; then
        log4j_tpl="${ENV_CONFIG_DIR}/servers/${SERVER_NAME}-log4j2.xml"
    elif [[ -f "${CONFIG_DIR}/servers/${SERVER_NAME}-log4j2.xml" ]]; then
        log4j_tpl="${CONFIG_DIR}/servers/${SERVER_NAME}-log4j2.xml"
    fi
    if [[ -n "$log4j_tpl" ]]; then
        if [[ ! -f "${GAME_DIR}/log4j2.xml" ]]; then
            cp "$log4j_tpl" "${GAME_DIR}/log4j2.xml"
            log_info "已从运维模板初始化日志配置: ${log4j_tpl} -> ${GAME_DIR}/log4j2.xml"
        elif [[ "$sync_log4j2" == "1" ]]; then
            cp "${GAME_DIR}/log4j2.xml" "${GAME_DIR}/log4j2.xml.bak.$(date +%Y%m%d%H%M%S)"
            cp "$log4j_tpl" "${GAME_DIR}/log4j2.xml"
            # 仅保留最近 5 份 log4j2.xml 历史备份，避免长期积累随代码目录打包
            ls -1t "${GAME_DIR}"/log4j2.xml.bak.* 2>/dev/null | tail -n +6 | xargs -r -d '\n' rm -f -- || true
            log_info "已按 --sync-log4j2 备份并刷新日志配置: ${log4j_tpl} -> ${GAME_DIR}/log4j2.xml"
        fi
    fi

    # 6. 可选：执行增量 SQL
    if [[ "$run_sql" == "1" ]]; then
        log_info "[Step 4/5] 检查并执行数据库增量 SQL..."
        "${SCRIPT_DIR}/execute_sql.sh" "$service" --env "$OPS_ENV" 9>&-
    else
        if [[ -f "${SQL_DIR}/${UPDATE_SQL_FILE}" ]]; then
            log_info "[Step 4/5] 检测到 ${SQL_DIR}/${UPDATE_SQL_FILE}（未传 --run-sql，已跳过自动执行）"
        else
            log_info "[Step 4/5] 无需执行 SQL"
        fi
    fi

    # 7. 启动并验证
    if [[ "$skip_start" == "0" ]]; then
        log_info "[Step 5/5] 启动并验证服务..."
        GAME_OPS_LOCK_HELD=1 "${SCRIPT_DIR}/serverctl.sh" "$service" start --env "$OPS_ENV" 9>&-
    else
        log_info "[Step 5/5] 已按 --skip-start 跳过启动"
    fi

    log_info "================ ${PROCESS_NAME} 发布完成 ================"
}

main "$@"
