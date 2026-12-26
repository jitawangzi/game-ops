#!/usr/bin/env bash
# ==============================================================================
# game-ops 测试环境清档工具（清空 Redis + Truncate Game/Login 业务表）
# 安全红线:
#   1. 生产环境 (IS_PRODUCTION=1 或 env=prod*) 强制禁止执行，无法绕过
#   2. 必须显式传入 --yes-wipe-all 才执行，防止误触
#   3. 保留白名单表（sql_updates, data_fix_log, t_ip_whitelist, t_notice）
#
# 用法:
#   clear_data.sh --env test --yes-wipe-all [--skip-redis] [--skip-mysql]
#
# @author shuyongqiang
# ==============================================================================

set -euo pipefail

SCRIPT_DIR="$(cd -P "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
# shellcheck source=../../lib/common.sh
source "${SCRIPT_DIR}/../../lib/common.sh"
# shellcheck source=../../lib/config.sh
source "${SCRIPT_DIR}/../../lib/config.sh"

usage() {
    cat <<'EOF'
用法:
  clear_data.sh -e <env> --yes-wipe-all [--skip-redis] [--skip-mysql]

说明:
  仅用于非生产测试环境清档：清空 Redis，并 TRUNCATE game / passport 库的业务表
  （自动跳过 sql_updates, data_fix_log, t_ip_whitelist, t_notice）。
EOF
}

mysql_query() {
    local host="$1"
    local port="$2"
    local dbname="$3"
    local sql="$4"
    local -a cmd=("${MYSQL_BIN}" "-h${host}" "-P${port}" "-u${MYSQL_USER}" "-D${dbname}" "-N" "-B" "-e" "$sql")
    if [[ -n "${MYSQL_PASS:-}" ]]; then
        MYSQL_PWD="${MYSQL_PASS}" "${cmd[@]}"
    else
        "${cmd[@]}"
    fi
}

truncate_db() {
    local host="$1"
    local port="$2"
    local dbname="$3"
    local skip_list="$4"

    if [[ ! "$dbname" =~ ^[A-Za-z0-9_$-]+$ ]]; then
        die "非法数据库名: ${dbname}"
    fi

    log_info "正在清理数据库 ${dbname} (${host}:${port})..."
    local raw_tables=""
    raw_tables="$(mysql_query "$host" "$port" "$dbname" \
        "SELECT TABLE_NAME FROM information_schema.tables WHERE TABLE_SCHEMA='${dbname}' AND TABLE_TYPE='BASE TABLE' ORDER BY TABLE_NAME;")" \
        || die "查询数据库 ${dbname} 表列表失败（请检查 MySQL 连接与权限）"
    local tables=()
    if [[ -n "$raw_tables" ]]; then
        mapfile -t tables <<< "$raw_tables"
    fi

    if [[ ${#tables[@]} -eq 0 ]]; then
        log_info "  ${dbname} 无可清理表"
        return 0
    fi

    local sql_batch="SET FOREIGN_KEY_CHECKS=0;"
    local t
    local count=0
    for t in "${tables[@]}"; do
        if [[ ! "$t" =~ ^[A-Za-z0-9_$-]+$ ]]; then
            die "非法表名: ${dbname}.${t}"
        fi
        if [[ ",${skip_list}," == *",${t},"* ]]; then
            log_info "  跳过白名单表: ${dbname}.${t}"
            continue
        fi
        sql_batch+=" TRUNCATE TABLE \`${dbname}\`.\`${t}\`;"
        count=$((count + 1))
    done
    sql_batch+=" SET FOREIGN_KEY_CHECKS=1;"

    if [[ "$count" -gt 0 ]]; then
        mysql_query "$host" "$port" "$dbname" "$sql_batch"
        log_info "  已清空 ${dbname} 共 ${count} 张表"
    fi
}

main() {
    local env_name=""
    local confirmed="0"
    local skip_redis="0"
    local skip_mysql="0"

    while [[ $# -gt 0 ]]; do
        case "$1" in
            -e|--env)       [[ $# -ge 2 ]] || die "选项 $1 缺少参数值"; env_name="$2"; shift 2 ;;
            --yes-wipe-all) confirmed="1"; shift ;;
            --skip-redis)   skip_redis="1"; shift ;;
            --skip-mysql)   skip_mysql="1"; shift ;;
            -h|--help)      usage; exit 0 ;;
            *)              die "未知选项: $1" ;;
        esac
    done

    load_ops_config "" "$env_name"

    if is_production_env; then
        die "安全拦截：禁止在生产环境 (${OPS_ENV}) 执行清档操作！"
    fi

    if [[ "$confirmed" != "1" ]]; then
        usage
        die "请显式传入 --yes-wipe-all 确认清档（当前环境: ${OPS_ENV}）"
    fi

    if [[ "$skip_redis" == "0" ]]; then
        if [[ "${REDIS_MODE:-single}" == "cluster" && -n "${REDIS_CLUSTER_NODES:-}" ]]; then
            log_info "正在清空 Redis Cluster 全部主节点 (${REDIS_CLUSTER_NODES})..."
            local -a _nodes=()
            local -a _hosts=()
            local -a _ports=()
            IFS=$' \t\r\n,' read -r -d '' -a _nodes <<< "${REDIS_CLUSTER_NODES}" || true
            local _ep _rhost _rport
            for _ep in "${_nodes[@]}"; do
                [[ -n "$_ep" ]] || continue
                parse_host_port "$_ep" _rhost _rport \
                    || die "REDIS_CLUSTER_NODES 包含非法节点地址（期望 host:port 或 [ipv6]:port）: ${_ep}"
                _hosts+=("$_rhost")
                _ports+=("$_rport")
            done
            (( ${#_hosts[@]} > 0 )) || die "REDIS_CLUSTER_NODES 未解析到任何有效节点地址"
            local _idx _role
            for _idx in "${!_hosts[@]}"; do
                _rhost="${_hosts[$_idx]}"
                _rport="${_ports[$_idx]}"
                local -a rcmd=("${REDIS_BIN}" "-h" "${_rhost}" "-p" "${_rport}" "-c")
                if [[ -n "${REDIS_PASSWORD:-}" ]]; then
                    _role="$(REDISCLI_AUTH="${REDIS_PASSWORD}" "${rcmd[@]}" ROLE 2>/dev/null | head -n 1 | tr -d '\r' || true)"
                else
                    _role="$("${rcmd[@]}" ROLE 2>/dev/null | head -n 1 | tr -d '\r' || true)"
                fi
                [[ -n "$_role" ]] || die "无法获取 Redis Cluster 节点角色: ${_rhost}:${_rport}"
                case "${_role,,}" in
                    master)
                        ;;
                    slave|replica|sentinel)
                        log_info "跳过 Redis Cluster 非主节点 ${_rhost}:${_rport} (role=${_role})"
                        continue
                        ;;
                    *)
                        die "获取 Redis Cluster 节点角色失败 (${_rhost}:${_rport}): ${_role}"
                        ;;
                esac
                if [[ -n "${REDIS_PASSWORD:-}" ]]; then
                    REDISCLI_AUTH="${REDIS_PASSWORD}" "${rcmd[@]}" FLUSHALL
                else
                    "${rcmd[@]}" FLUSHALL
                fi
            done
        else
            log_info "正在清空 Redis (${REDIS_HOST}:${REDIS_PORT}, mode=${REDIS_MODE})..."
            local -a rcmd=("${REDIS_BIN}" "-h" "${REDIS_HOST}" "-p" "${REDIS_PORT}")
            [[ "${REDIS_MODE}" == "cluster" ]] && rcmd+=("-c")
            if [[ -n "${REDIS_PASSWORD:-}" ]]; then
                REDISCLI_AUTH="${REDIS_PASSWORD}" "${rcmd[@]}" FLUSHALL
            else
                "${rcmd[@]}" FLUSHALL
            fi
        fi
        log_info "Redis 清空完成"
    fi

    if [[ "$skip_mysql" == "0" ]]; then
        truncate_db "${GAME_DB_HOST:-${MYSQL_HOST}}" "${GAME_DB_PORT:-${MYSQL_PORT}}" "${GAME_DB_NAME:-game}" "sql_updates,data_fix_log"
        truncate_db "${LOGIN_DB_HOST:-${MYSQL_HOST}}" "${LOGIN_DB_PORT:-${MYSQL_PORT}}" "${LOGIN_DB_NAME:-passport}" "t_ip_whitelist,t_notice,sql_updates,data_fix_log"
    fi

    log_info "测试环境 (${OPS_ENV}) 清档全部完成！"
}

main "$@"
