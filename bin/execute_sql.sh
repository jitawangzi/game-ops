#!/usr/bin/env bash
# ==============================================================================
# game-ops 幂等数据库增量 SQL 执行脚本
# 改进点:
#   - 使用 MYSQL_PWD 环境变量传密码，避免 ps 进程列表泄露明文密码
#   - 支持 --dry-run 预览待执行语句
#   - 正确处理单引号转义，支持按服务自动选择 game / passport 库
#
# 用法:
#   execute_sql.sh <gameserver|crossserver|loginserver> [options]
#
# 选项:
#   -e, --env <env>      指定环境
#   -f, --file <sql>     指定 SQL 文件路径（默认 ${SQL_DIR}/${UPDATE_SQL_FILE}）
#   --dry-run            仅检查哪些语句尚未执行，不实际落库
#   --no-archive         执行后不重命名归档原 SQL 文件
#   -h, --help           显示帮助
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
  execute_sql.sh <service> [options]

选项:
  -e, --env <env>      指定环境
  -f, --file <sql>     指定 SQL 文件（默认 ${SQL_DIR}/${UPDATE_SQL_FILE}）
  --dry-run            只预览待执行 SQL，不修改数据库
  --no-archive         执行完成后不重命名归档源 SQL 文件
  -h, --help           显示帮助
EOF
}

run_mysql() {
    local -a cmd=("${MYSQL_BIN}" "-h${SERVICE_DB_HOST}" "-P${SERVICE_DB_PORT}" "-u${MYSQL_USER}" "--default-character-set=utf8mb4" "${SERVICE_DB_NAME}")
    if [[ -n "${MYSQL_PASS:-}" ]]; then
        MYSQL_PWD="${MYSQL_PASS}" "${cmd[@]}" "$@"
    else
        "${cmd[@]}" "$@"
    fi
}

format_sql() {
    local sql="$1"
    printf '%s' "$sql" | tr '\r\n' '  ' | sed -E 's/[[:space:]]+/ /g; s/^ //; s/ $//'
}

init_record_table() {
    run_mysql <<'SQL'
CREATE TABLE IF NOT EXISTS sql_updates (
    id INT AUTO_INCREMENT PRIMARY KEY,
    sql_hash VARCHAR(64) NOT NULL,
    sql_content TEXT NOT NULL,
    execute_time TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
    UNIQUE KEY unique_sql (sql_hash)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;
SQL
}

sql_already_executed() {
    local sql_hash="$1"
    local count
    count="$(run_mysql -N -B -e "SELECT COUNT(*) FROM sql_updates WHERE sql_hash='${sql_hash}'")"
    [[ "${count:-0}" -gt 0 ]]
}

record_sql() {
    local sql_hash="$1"
    local formatted_sql="$2"
    local escaped="${formatted_sql//\\/\\\\}"
    escaped="${escaped//\'/\'\'}"
    run_mysql -e "INSERT INTO sql_updates (sql_hash, sql_content) VALUES ('${sql_hash}', '${escaped}');"
}

main() {
    if [[ $# -lt 1 ]]; then
        usage
        exit 1
    fi

    local raw_service="$1"
    shift

    local env_name=""
    local sql_file=""
    local dry_run="0"
    local no_archive="0"

    while [[ $# -gt 0 ]]; do
        case "$1" in
            -e|--env)      [[ $# -ge 2 ]] || die "选项 $1 缺少参数值"; env_name="$2"; shift 2 ;;
            -f|--file)     [[ $# -ge 2 ]] || die "选项 $1 缺少参数值"; sql_file="$2"; shift 2 ;;
            --dry-run)     dry_run="1"; shift ;;
            --no-archive)  no_archive="1"; shift ;;
            -h|--help)     usage; exit 0 ;;
            *)             die "未知选项: $1" ;;
        esac
    done

    local service
    service="$(normalize_service_name "$raw_service")"
    load_ops_config "$service" "$env_name"

    [[ -x "${MYSQL_BIN}" ]] || has_cmd "${MYSQL_BIN}" || die "未找到 MySQL 客户端: ${MYSQL_BIN}"

    sql_file="${sql_file:-${SQL_DIR}/${UPDATE_SQL_FILE}}"
    if [[ ! -f "$sql_file" ]]; then
        log_info "未发现更新 SQL 文件 (${sql_file})，无需执行数据库迁移"
        exit 0
    fi
    [[ -r "$sql_file" ]] || die "SQL 文件不可读: ${sql_file}"

    log_info "连接数据库: ${MYSQL_USER}@${SERVICE_DB_HOST}:${SERVICE_DB_PORT}/${SERVICE_DB_NAME}"
    run_mysql -e "SELECT 1" >/dev/null || die "数据库连接失败（请检查 env.conf 与 secrets.conf）"

    init_record_table || die "初始化 sql_updates 表失败"

    _EXECUTE_SQL_TMP=""
    trap '[[ -n "${_EXECUTE_SQL_TMP:-}" ]] && rm -f "$_EXECUTE_SQL_TMP"' EXIT
    trap '[[ -n "${_EXECUTE_SQL_TMP:-}" ]] && rm -f "$_EXECUTE_SQL_TMP"; exit 130' INT
    trap '[[ -n "${_EXECUTE_SQL_TMP:-}" ]] && rm -f "$_EXECUTE_SQL_TMP"; exit 143' TERM
    _EXECUTE_SQL_TMP="$(mktemp /tmp/game_ops_sql.XXXXXX)"

    local current_sql=""
    local executed_cnt=0
    local skipped_cnt=0

    while IFS= read -r line || [[ -n "$line" ]]; do
        line="${line%$'\r'}"
        # 跳过空行与注释
        [[ -z "${line//[[:space:]]/}" ]] && continue
        [[ "$line" =~ ^[[:space:]]*-- ]] && continue
        [[ "$line" =~ ^[[:space:]]*# ]] && continue

        if [[ -z "$current_sql" ]]; then
            current_sql="$line"
        else
            current_sql="${current_sql}"$'\n'"${line}"
        fi

        if [[ "$line" =~ \;[[:space:]]*$ ]]; then
            local formatted hash
            formatted="$(format_sql "$current_sql")"
            hash="$(printf '%s' "$formatted" | md5sum | awk '{print $1}')"

            if sql_already_executed "$hash"; then
                log_debug "已跳过 (hash=${hash}): ${formatted}"
                skipped_cnt=$((skipped_cnt + 1))
            elif [[ "$dry_run" == "1" ]]; then
                log_info "[DRY-RUN 待执行] ${formatted}"
                executed_cnt=$((executed_cnt + 1))
            else
                # 执行保留原始换行的 current_sql，避免行内 -- 注释被压平后吞掉后续 SET/WHERE 子句
                printf '%s\n' "$current_sql" > "$_EXECUTE_SQL_TMP"
                if run_mysql < "$_EXECUTE_SQL_TMP"; then
                    record_sql "$hash" "$formatted"
                    log_info "执行成功: ${formatted}"
                    executed_cnt=$((executed_cnt + 1))
                else
                    die "SQL 执行失败，已中止: ${formatted}"
                fi
            fi
            current_sql=""
        fi
    done < "$sql_file"

    if [[ "$dry_run" == "1" ]]; then
        log_info "DRY-RUN 完成: 待执行 ${executed_cnt} 条，已跳过 ${skipped_cnt} 条"
        exit 0
    fi

    log_info "数据库更新完成: 新执行 ${executed_cnt} 条，跳过 ${skipped_cnt} 条"

    if [[ "$no_archive" == "0" ]]; then
        local archived
        archived="$(dirname "$sql_file")/$(date '+%Y%m%d_%H%M%S')_$(basename "$sql_file").done"
        mv "$sql_file" "$archived"
        log_info "已归档源 SQL 文件: ${archived}"
    fi
}

main "$@"
