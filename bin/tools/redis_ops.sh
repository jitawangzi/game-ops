#!/usr/bin/env bash
# ==============================================================================
# game-ops Redis 运维诊断工具（替代旧版带硬编码密码的多个零散 Redis 脚本）
#
# 用法:
#   redis_ops.sh <info|clients|slowlog|cleanup-idle> [-e|--env <env>] [--idle-sec <N>]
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
  redis_ops.sh <action> [-e|--env <env>] [--idle-sec <N>]

动作:
  info          查看 Redis 关键运行指标（内存、连接数、命中率）
  clients       汇总当前连接数与最长空闲时间
  slowlog       查看最近 20 条慢查询
  cleanup-idle  清理空闲超过 --idle-sec（默认 600 秒）的客户端连接
EOF
}

redis_exec() {
    local host="$1"
    local port="$2"
    shift 2
    local -a cmd=("${REDIS_BIN}" "-h" "$host" "-p" "$port")
    if [[ -n "${REDIS_PASSWORD:-}" ]]; then
        REDISCLI_AUTH="${REDIS_PASSWORD}" "${cmd[@]}" "$@"
    else
        "${cmd[@]}" "$@"
    fi
}

get_target_endpoints() {
    if [[ "${REDIS_MODE:-single}" == "cluster" && -n "${REDIS_CLUSTER_NODES:-}" ]]; then
        local -a nodes=()
        IFS=$' \t\r\n,' read -r -d '' -a nodes <<< "${REDIS_CLUSTER_NODES}" || true
        local _ep
        for _ep in "${nodes[@]}"; do
            [[ -n "$_ep" ]] && printf '%s\n' "$_ep"
        done
    else
        local _rhost="${REDIS_HOST}"
        if [[ "$_rhost" == *:* && "$_rhost" != "["* ]]; then
            printf '[%s]:%s\n' "$_rhost" "${REDIS_PORT}"
        else
            printf '%s:%s\n' "$_rhost" "${REDIS_PORT}"
        fi
    fi
}

main() {
    if [[ $# -lt 1 ]]; then
        usage
        exit 1
    fi

    local action="$1"
    shift

    local env_name=""
    local idle_sec="600"

    while [[ $# -gt 0 ]]; do
        case "$1" in
            -e|--env)    [[ $# -ge 2 ]] || die "选项 $1 缺少参数值"; env_name="$2"; shift 2 ;;
            --idle-sec)  [[ $# -ge 2 ]] || die "选项 $1 缺少参数值"; idle_sec="$2"; shift 2 ;;
            -h|--help)   usage; exit 0 ;;
            *)           die "未知选项: $1" ;;
        esac
    done

    load_ops_config "" "$env_name"
    parse_uint_bounded "$idle_sec" 0 315360000 idle_sec || die "无效的 --idle-sec 参数: ${idle_sec}（必须是 0..315360000 的整数）"
    [[ -x "${REDIS_BIN}" ]] || has_cmd "${REDIS_BIN}" || die "未找到 redis-cli: ${REDIS_BIN}"

    local ep host port
    while IFS= read -r ep; do
        [[ -n "$ep" ]] || continue
        parse_host_port "$ep" host port || die "非法 Redis 节点地址（期望 host:port 或 [ipv6]:port）: ${ep}"
        log_info "=== Redis ${host}:${port} ==="
        case "$action" in
            info)
                redis_exec "$host" "$port" INFO server clients memory stats | grep -E '^(redis_version|connected_clients|used_memory_human|used_memory_rss_human|keyspace_hits|keyspace_misses|instantaneous_ops_per_sec):' || true
                ;;
            clients)
                local list total max_idle
                list="$(redis_exec "$host" "$port" CLIENT LIST)" || die "执行 Redis CLIENT LIST 失败: ${host}:${port}"
                [[ "$list" != "(error)"* ]] || die "Redis CLIENT LIST 返回错误 (${host}:${port}): ${list%%$'\n'*}"
                total="$(printf '%s\n' "$list" | sed '/^$/d' | wc -l)"
                max_idle="$(printf '%s\n' "$list" | awk '{ for (i=1; i<=NF; i++) if ($i ~ /^idle=[0-9]+$/) { v=substr($i,6)+0; if (v>m) m=v } } END { print m+0 }')"
                log_info "Total connections: ${total}, Max idle: ${max_idle:-0}s"
                ;;
            slowlog)
                redis_exec "$host" "$port" SLOWLOG GET 20
                ;;
            cleanup-idle)
                local addr idle
                redis_exec "$host" "$port" CLIENT LIST | awk '
                    {
                        addr=""; idle="";
                        for (i = 1; i <= NF; i++) {
                            if ($i ~ /^addr=/) addr = substr($i, 6);
                            else if ($i ~ /^idle=[0-9]+$/) idle = substr($i, 6);
                        }
                        if (addr != "" && idle != "") print addr "\t" idle;
                    }
                ' | while IFS=$'\t' read -r addr idle; do
                    if [[ -n "$addr" ]] && (( 10#${idle:-0} >= idle_sec )); then
                        log_warn "Killing idle client ${addr} (idle=${idle}s)"
                        redis_exec "$host" "$port" CLIENT KILL "$addr" >/dev/null || true
                    fi
                done
                ;;
            *)
                die "未知动作: ${action}"
                ;;
        esac
    done < <(get_target_endpoints)
}

main "$@"
