#!/usr/bin/env bash
# ==============================================================================
# game-ops VictoriaLogs 单机管理脚本（纯用户态运行，无需 root）
# 用法:
#   victorialogs.sh <start|stop|restart|status|health|logs> [options]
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
  victorialogs.sh <start|stop|restart|status|health|logs> [-e|--env <env>] [-n|--lines <N>]
EOF
}

ACTION="${1:-status}"
shift || true

ENV_NAME=""
LINES=80
while [[ $# -gt 0 ]]; do
    case "$1" in
        -e|--env)   ENV_NAME="$2"; shift 2 ;;
        -n|--lines) LINES="$2"; shift 2 ;;
        -h|--help)  usage; exit 0 ;;
        *)          die "未知选项: $1" ;;
    esac
done

load_ops_config "" "$ENV_NAME"

VLOGS_HOME="${VICTORIALOGS_HOME:-/server/victorialogs}"
VLOGS_BIN="${VLOGS_HOME}/bin/victoria-logs-prod"
VLOGS_DATA="${VLOGS_HOME}/data"
VLOGS_LOG_DIR="${VLOGS_HOME}/logs"
VLOGS_LOG_FILE="${VLOGS_LOG_DIR}/victorialogs.log"
VLOGS_PID_FILE="${VLOGS_HOME}/victorialogs.pid"
VLOGS_PORT="${VICTORIALOGS_PORT:-9428}"
VLOGS_LISTEN="${VICTORIALOGS_LISTEN:-:${VLOGS_PORT}}"
VLOGS_RETENTION="${VICTORIALOGS_RETENTION:-14d}"

get_vlogs_pid() {
    if [[ -f "$VLOGS_PID_FILE" ]]; then
        local pid
        pid="$(tr -dc '0-9' < "$VLOGS_PID_FILE" 2>/dev/null || true)"
        if [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null; then
            if tr '\0' ' ' < "/proc/${pid}/cmdline" 2>/dev/null | grep -q "victoria-logs-prod"; then
                printf '%s\n' "$pid"
                return 0
            fi
        fi
    fi
    pgrep -f "victoria-logs-prod" | head -n 1 || return 1
}

do_start() {
    [[ -x "$VLOGS_BIN" ]] || die "未找到 VictoriaLogs 可执行文件: ${VLOGS_BIN}"
    mkdir -p "$VLOGS_DATA" "$VLOGS_LOG_DIR"

    local pid=""
    if pid="$(get_vlogs_pid)"; then
        log_warn "VictoriaLogs 已在运行中 (PID: ${pid}, Port: ${VLOGS_PORT})"
        return 0
    fi

    log_info "启动 VictoriaLogs (listen=${VLOGS_LISTEN}, retention=${VLOGS_RETENTION}, data=${VLOGS_DATA})..."
    nohup "$VLOGS_BIN" \
        "-storageDataPath=${VLOGS_DATA}" \
        "-retentionPeriod=${VLOGS_RETENTION}" \
        "-httpListenAddr=${VLOGS_LISTEN}" \
        >> "$VLOGS_LOG_FILE" 2>&1 < /dev/null &
    pid=$!
    echo "$pid" > "$VLOGS_PID_FILE"

    local i=0
    while [[ "$i" -lt 20 ]]; do
        if ! kill -0 "$pid" 2>/dev/null; then
            log_error "VictoriaLogs 启动失败，最近日志："
            tail -n 30 "$VLOGS_LOG_FILE" >&2 || true
            rm -f "$VLOGS_PID_FILE"
            return 1
        fi
        if curl -sf "http://127.0.0.1:${VLOGS_PORT}/health" >/dev/null 2>&1; then
            log_info "VictoriaLogs 启动完成 (PID: ${pid}, Port: ${VLOGS_PORT})"
            return 0
        fi
        sleep 1
        i=$((i + 1))
    done

    log_error "VictoriaLogs 健康检查超时 (${VLOGS_PORT})"
    return 1
}

do_stop() {
    local pid=""
    if ! pid="$(get_vlogs_pid)"; then
        rm -f "$VLOGS_PID_FILE"
        log_info "VictoriaLogs 未运行"
        return 0
    fi

    log_info "停止 VictoriaLogs (PID: ${pid})..."
    kill -TERM "$pid" 2>/dev/null || true
    local i=0
    while [[ "$i" -lt 20 ]]; do
        if ! kill -0 "$pid" 2>/dev/null; then
            rm -f "$VLOGS_PID_FILE"
            log_info "VictoriaLogs 已停止"
            return 0
        fi
        sleep 1
        i=$((i + 1))
    done

    kill -KILL "$pid" 2>/dev/null || true
    rm -f "$VLOGS_PID_FILE"
    log_warn "VictoriaLogs 超时后已强制停止"
}

do_status() {
    local pid=""
    if pid="$(get_vlogs_pid)"; then
        log_info "VictoriaLogs RUNNING (PID: ${pid}, Port: ${VLOGS_PORT}, Retention: ${VLOGS_RETENTION})"
        return 0
    fi
    log_info "VictoriaLogs STOPPED (Home: ${VLOGS_HOME})"
    return 1
}

do_health() {
    if curl -sf "http://127.0.0.1:${VLOGS_PORT}/health" >/dev/null 2>&1; then
        log_info "VictoriaLogs HEALTHY (http://127.0.0.1:${VLOGS_PORT}/health)"
        return 0
    fi
    log_error "VictoriaLogs UNHEALTHY (http://127.0.0.1:${VLOGS_PORT}/health)"
    return 1
}

case "$ACTION" in
    start)   do_start ;;
    stop)    do_stop ;;
    restart) do_stop; do_start ;;
    status)  do_status ;;
    health)  do_health ;;
    logs)    [[ -f "$VLOGS_LOG_FILE" ]] && tail -n "$LINES" "$VLOGS_LOG_FILE" || log_warn "日志文件不存在: ${VLOGS_LOG_FILE}" ;;
    *)       usage; exit 1 ;;
esac
