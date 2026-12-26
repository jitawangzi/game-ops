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
    sql_content MEDIUMTEXT NOT NULL,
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
    # 通过 stdin 传参，避免大迁移脚本触发 ARG_MAX (E2BIG)
    printf "INSERT INTO sql_updates (sql_hash, sql_content) VALUES ('%s', '%s');\n" "$sql_hash" "$escaped" | run_mysql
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
    [[ "$service" == "all" ]] && die "execute_sql.sh 请逐个指定具体服务（gameserver / crossserver / loginserver）"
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

    if [[ "${dry_run:-0}" != "1" ]]; then
        if declare -F acquire_service_lock >/dev/null 2>&1; then
            acquire_service_lock "${LOCK_DIR:-${LOG_BASE_DIR:-/tmp}/locks}/sql_${SERVER_NAME:-default}.lock" 60 || die "获取 SQL 迁移锁失败"
        fi
        init_record_table || die "初始化 sql_updates 表失败"
    fi

    _EXECUTE_SQL_TMP=""
    _cleanup_execute_sql() {
        local rc=$?
        trap - EXIT INT TERM
        if [[ -n "${_EXECUTE_SQL_TMP:-}" ]]; then
            rm -f -- "$_EXECUTE_SQL_TMP" || true
        fi
        if declare -F _cleanup_fallback_locks >/dev/null 2>&1; then
            _cleanup_fallback_locks "$rc" || true
        fi
        if [[ "$rc" -ne 0 ]]; then
            exit "$rc"
        fi
    }
    trap _cleanup_execute_sql EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    _EXECUTE_SQL_TMP="$(mktemp /tmp/game_ops_sql.XXXXXX)"

    local py_bin
    py_bin="$(command -v python3 || command -v python || true)"
    [[ -n "$py_bin" ]] || die "未找到 python3（用于安全解析 SQL 引号、注释与多行语句）"
    "$py_bin" -c 'import sys; sys.exit(0 if sys.version_info[0] >= 3 else 1)' >/dev/null 2>&1 \
        || die "需要 Python 3（当前 ${py_bin} 版本过低）"

    local -a sql_stmts=()
    if ! "$py_bin" - "$sql_file" "$_EXECUTE_SQL_TMP" <<'PY'
import sys

path, out_path = sys.argv[1], sys.argv[2]
with open(path, "r", encoding="utf-8-sig") as f:
    src = f.read()

if "\x00" in src:
    sys.stderr.write("SQL 解析失败: 文件包含非法 NUL 字节 (\\x00)\n")
    sys.exit(2)

stmts = []
buf = []
n = len(src)
i = 0
state = "normal"  # normal, sq, dq, bt, line_comment, block_comment
comment_is_conditional = False
comment_quote = ""
comment_line_comment = False
has_code = False

while i < n:
    ch = src[i]
    nxt = src[i + 1] if i + 1 < n else ""
    if state == "normal":
        if (
            not has_code
            and ch in ("d", "D")
            and src[i : i + 9].upper() == "DELIMITER"
            and (i + 9 >= n or not (src[i + 9].isalnum() or src[i + 9] == "_"))
        ):
            line_no = src.count("\n", 0, i) + 1
            sys.stderr.write(
                f"SQL 解析失败: 第 {line_no} 行使用了 DELIMITER 指令（当前切分器不支持存储过程/触发器自定义分隔符），请改用 mysql 客户端直接执行\n"
            )
            sys.exit(2)
        if ch == "'":
            state = "sq"
            has_code = True
            buf.append(ch)
            i += 1
        elif ch == '"':
            state = "dq"
            has_code = True
            buf.append(ch)
            i += 1
        elif ch == "`":
            state = "bt"
            has_code = True
            buf.append(ch)
            i += 1
        elif ch == "#":
            state = "line_comment"
            if has_code:
                buf.append(ch)
            i += 1
        elif ch == "-" and nxt == "-" and (i + 2 >= n or src[i + 2] in " \t\r\n\f\v"):
            state = "line_comment"
            if has_code:
                buf.append("--")
            i += 2
        elif ch == "/" and nxt == "*":
            state = "block_comment"
            comment_is_conditional = (i + 2 < n and src[i + 2] == "!")
            comment_quote = ""
            comment_line_comment = False
            comment_started_stmt = comment_is_conditional and not has_code
            comment_last_code_ch = ""
            if comment_is_conditional:
                has_code = True
            if has_code:
                buf.append("/*")
            i += 2
        elif ch == ";":
            if has_code:
                stmt = "".join(buf).strip()
                if stmt:
                    stmts.append(stmt)
            buf = []
            has_code = False
            i += 1
        else:
            if not ch.isspace():
                has_code = True
                buf.append(ch)
            elif has_code:
                buf.append(ch)
            i += 1
    elif state == "sq":
        buf.append(ch)
        if ch == "\\" and i + 1 < n:
            buf.append(nxt)
            i += 2
        elif ch == "'" and nxt == "'":
            buf.append(nxt)
            i += 2
        elif ch == "'":
            state = "normal"
            i += 1
        else:
            i += 1
    elif state == "dq":
        buf.append(ch)
        if ch == "\\" and i + 1 < n:
            buf.append(nxt)
            i += 2
        elif ch == '"' and nxt == '"':
            buf.append(nxt)
            i += 2
        elif ch == '"':
            state = "normal"
            i += 1
        else:
            i += 1
    elif state == "bt":
        buf.append(ch)
        if ch == "`" and nxt == "`":
            buf.append(nxt)
            i += 2
        elif ch == "`":
            state = "normal"
            i += 1
        else:
            i += 1
    elif state == "line_comment":
        if has_code:
            buf.append(ch)
        i += 1
        if ch == "\n":
            state = "normal"
    elif state == "block_comment":
        if comment_is_conditional:
            if comment_line_comment:
                if ch == "*" and nxt == "/":
                    if has_code:
                        buf.append("*/")
                    i += 2
                    state = "normal"
                    if comment_started_stmt and comment_last_code_ch == ";":
                        stmt = "".join(buf).strip()
                        if stmt:
                            stmts.append(stmt)
                        buf = []
                        has_code = False
                    comment_is_conditional = False
                    comment_started_stmt = False
                    comment_last_code_ch = ""
                    comment_quote = ""
                    comment_line_comment = False
                    continue
                if has_code:
                    buf.append(ch)
                if ch == "\n":
                    comment_line_comment = False
                i += 1
                continue
            if comment_quote:
                if has_code:
                    buf.append(ch)
                if ch == "\\" and comment_quote in ("'", '"') and i + 1 < n:
                    buf.append(src[i + 1])
                    i += 2
                    continue
                if ch == comment_quote:
                    if nxt == comment_quote:
                        buf.append(nxt)
                        i += 2
                        continue
                    comment_quote = ""
                i += 1
                continue
            if ch == "#":
                comment_line_comment = True
                if has_code:
                    buf.append(ch)
                i += 1
                continue
            if ch == "-" and nxt == "-" and (i + 2 >= n or src[i + 2] in " \t\r\n\f\v"):
                comment_line_comment = True
                if has_code:
                    buf.append("--")
                i += 2
                continue
            if ch in ("'", '"', "`"):
                comment_quote = ch
                comment_last_code_ch = ch
                if has_code:
                    buf.append(ch)
                i += 1
                continue
        if ch == "*" and nxt == "/":
            if has_code:
                buf.append("*/")
            i += 2
            state = "normal"
            if comment_is_conditional and comment_started_stmt and comment_last_code_ch == ";":
                stmt = "".join(buf).strip()
                if stmt:
                    stmts.append(stmt)
                buf = []
                has_code = False
            comment_is_conditional = False
            comment_started_stmt = False
            comment_last_code_ch = ""
            comment_quote = ""
            comment_line_comment = False
        else:
            if comment_is_conditional and not ch.isspace():
                comment_last_code_ch = ch
            if has_code:
                buf.append(ch)
            i += 1

if state in ("sq", "dq", "bt", "block_comment"):
    sys.stderr.write(f"SQL 解析失败: 文件末尾存在未闭合的语法结构 ({state})\n")
    sys.exit(2)

if has_code:
    tail = "".join(buf).strip()
    if tail:
        sys.stderr.write(f"SQL 解析失败: 文件末尾存在缺少分号 ';' 的未终止语句: {tail[:120]}\n")
        sys.exit(2)

with open(out_path, "wb") as out:
    for s in stmts:
        out.write(s.encode("utf-8") + b"\x00")
PY
    then
        die "SQL 文件解析失败，已中止且未归档: ${sql_file}"
    fi
    mapfile -d '' -t sql_stmts < "$_EXECUTE_SQL_TMP"

    local executed_cnt=0
    local skipped_cnt=0
    if [[ ${#sql_stmts[@]} -gt 0 ]]; then
        local current_sql
        for current_sql in "${sql_stmts[@]}"; do
            local formatted hash
            # 保留单行 format_sql 口径以兼容既有 sql_updates.sql_hash 记录；展示与执行保留原始换行
            formatted="$(format_sql "$current_sql")"
            hash="$(printf '%s' "$formatted" | md5sum | awk '{print $1}')"

            if sql_already_executed "$hash"; then
                log_debug "已跳过 (hash=${hash}): ${formatted}"
                skipped_cnt=$((skipped_cnt + 1))
            elif [[ "$dry_run" == "1" ]]; then
                log_info "[DRY-RUN 待执行]"$'\n'"${current_sql}"
                executed_cnt=$((executed_cnt + 1))
            else
                printf '%s\n;\n' "$current_sql" > "$_EXECUTE_SQL_TMP"
                if run_mysql < "$_EXECUTE_SQL_TMP"; then
                    record_sql "$hash" "$formatted"
                    log_info "执行成功 (hash=${hash}): ${formatted}"
                    executed_cnt=$((executed_cnt + 1))
                else
                    die "SQL 执行失败，已中止:"$'\n'"${current_sql}"
                fi
            fi
        done
    fi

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
