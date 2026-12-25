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
        -e|--env)   [[ $# -ge 2 ]] || die "选项 $1 缺少参数值"; ENV_NAME="$2"; shift 2 ;;
        -n|--lines)
            [[ $# -ge 2 ]] || die "选项 $1 缺少参数值"
            [[ "$2" =~ ^[0-9]+$ ]] && (( 10#$2 >= 1 )) || die "选项 $1 需要正整数参数，收到: $2"
            LINES="$((10#$2))"
            shift 2
            ;;
        -h|--help)  usage; exit 0 ;;
        *)          die "未知选项: $1" ;;
    esac
done

load_ops_config "" "$ENV_NAME"

if [[ ( -n "${VICTORIALOGS_AUTH_USER:-}" && -z "${VICTORIALOGS_AUTH_PASS:-}" ) || ( -z "${VICTORIALOGS_AUTH_USER:-}" && -n "${VICTORIALOGS_AUTH_PASS:-}" ) ]]; then
    die "Basic Auth 配置不完整：VICTORIALOGS_AUTH_USER 与 VICTORIALOGS_AUTH_PASS 必须同时配置，禁止单边配置导致静默无鉴权"
fi
if [[ -n "${VICTORIALOGS_AUTH_USER:-}" && -z "${VICTORIALOGS_AUTH_USER//[[:space:]]/}" ]] || [[ -n "${VICTORIALOGS_AUTH_PASS:-}" && -z "${VICTORIALOGS_AUTH_PASS//[[:space:]]/}" ]]; then
    die "Basic Auth 配置非法：VICTORIALOGS_AUTH_USER / VICTORIALOGS_AUTH_PASS 不能为纯空白字符"
fi
if [[ -n "${VICTORIALOGS_AUTH_TOKEN:-}" && -z "${VICTORIALOGS_AUTH_TOKEN//[[:space:]]/}" ]]; then
    die "Bearer Token 配置非法：VICTORIALOGS_AUTH_TOKEN 不能为纯空白字符"
fi
if [[ -n "${VICTORIALOGS_AUTH_TOKEN:-}" && -z "${VICTORIALOGS_AUTH_USER:-}" && -z "${VICTORIALOGS_AUTH_PASS:-}" ]]; then
    log_warn "检测到配置了 VICTORIALOGS_AUTH_TOKEN 但未配置 Basic Auth：VictoriaLogs 原生仅支持 Basic Auth，Bearer Token 须依赖前置 vmauth/Nginx 反代验签；如直连暴露请改配 VICTORIALOGS_AUTH_USER/PASS"
fi
assert_no_control_chars "VICTORIALOGS_AUTH_USER" "${VICTORIALOGS_AUTH_USER:-}"
assert_no_control_chars "VICTORIALOGS_AUTH_PASS" "${VICTORIALOGS_AUTH_PASS:-}"
assert_no_control_chars "VICTORIALOGS_AUTH_TOKEN" "${VICTORIALOGS_AUTH_TOKEN:-}"
if [[ "${VICTORIALOGS_AUTH_USER:-}" == *:* ]]; then
    die "VICTORIALOGS_AUTH_USER 不能包含冒号 ':'（RFC 7617 Basic Auth 限制）"
fi
VLOGS_START_TIMEOUT_SEC="${VICTORIALOGS_START_TIMEOUT_SEC:-45}"
if [[ ! "$VLOGS_START_TIMEOUT_SEC" =~ ^[0-9]+$ ]] || (( 10#$VLOGS_START_TIMEOUT_SEC < 1 )); then
    die "VICTORIALOGS_START_TIMEOUT_SEC 必须为正整数秒，当前值: ${VLOGS_START_TIMEOUT_SEC}"
fi
VLOGS_START_TIMEOUT_SEC="$((10#$VLOGS_START_TIMEOUT_SEC))"
VLOGS_MAX_LINE_SIZE_BYTES="${VICTORIALOGS_MAX_LINE_SIZE_BYTES:-2097152}"
if [[ ! "$VLOGS_MAX_LINE_SIZE_BYTES" =~ ^[0-9]+$ ]] || (( 10#$VLOGS_MAX_LINE_SIZE_BYTES < 1024 )); then
    die "VICTORIALOGS_MAX_LINE_SIZE_BYTES 必须为 >= 1024 的整数，当前值: ${VLOGS_MAX_LINE_SIZE_BYTES}"
fi
VLOGS_MAX_LINE_SIZE_BYTES="$((10#$VLOGS_MAX_LINE_SIZE_BYTES))"

VLOGS_HOME="${VICTORIALOGS_HOME:-/server/victorialogs}"
while [[ "$VLOGS_HOME" != "/" && "$VLOGS_HOME" == */ ]]; do
    VLOGS_HOME="${VLOGS_HOME%/}"
done
if [[ "$VLOGS_HOME" != /* ]]; then
    die "VICTORIALOGS_HOME 必须为绝对路径，当前值: ${VLOGS_HOME}"
fi
VLOGS_BIN="${VLOGS_HOME}/bin/victoria-logs-prod"
VLOGS_DATA="${VLOGS_HOME}/data"
VLOGS_LOG_DIR="${VLOGS_HOME}/logs"
VLOGS_LOG_FILE="${VLOGS_LOG_DIR}/victorialogs.log"
VLOGS_PID_FILE="${VLOGS_HOME}/victorialogs.pid"
VLOGS_PORT="${VICTORIALOGS_PORT:-9428}"
if [[ ! "$VLOGS_PORT" =~ ^[0-9]+$ ]] || (( 10#$VLOGS_PORT < 1 || 10#$VLOGS_PORT > 65535 )); then
    die "VICTORIALOGS_PORT 必须为 1..65535 整数，当前值: ${VLOGS_PORT}"
fi
VLOGS_PORT="$((10#$VLOGS_PORT))"
if [[ -z "${VICTORIALOGS_LISTEN:-}" ]]; then
    if [[ "${IS_PRODUCTION:-0}" == "1" ]]; then
        VLOGS_LISTEN="127.0.0.1:${VLOGS_PORT}"
    else
        VLOGS_LISTEN=":${VLOGS_PORT}"
    fi
else
    VLOGS_LISTEN="${VICTORIALOGS_LISTEN}"
fi
VLOGS_RETENTION="${VICTORIALOGS_RETENTION:-14d}"
if [[ ! "$VLOGS_RETENTION" =~ ^[1-9][0-9]*([hHdDwWyY]|M)$ ]]; then
    die "VICTORIALOGS_RETENTION 格式非法（必须带单位且最低 1d，示例: 14d / 30d / 72h / 1y / 2M），当前值: ${VLOGS_RETENTION}"
fi
if [[ "$VLOGS_RETENTION" =~ ^([0-9]+)[hH]$ ]] && (( 10#${BASH_REMATCH[1]} < 24 )); then
    die "VICTORIALOGS_RETENTION 不可低于 1d (24h)，当前值: ${VLOGS_RETENTION}"
fi
VLOGS_MAX_DISK="${VICTORIALOGS_MAX_DISK:-}"
if [[ -n "$VLOGS_MAX_DISK" && ! "$VLOGS_MAX_DISK" =~ ^[0-9]+([KkMmGgTt][iI]?[Bb]?)?$ ]]; then
    die "VICTORIALOGS_MAX_DISK 格式非法（示例: 50GiB / 20GB / 10737418240），当前值: ${VLOGS_MAX_DISK}"
fi
VLOGS_MEMORY_ALLOWED_PERCENT="${VICTORIALOGS_MEMORY_ALLOWED_PERCENT:-}"
if [[ -n "$VLOGS_MEMORY_ALLOWED_PERCENT" ]]; then
    if [[ ! "$VLOGS_MEMORY_ALLOWED_PERCENT" =~ ^[0-9]+$ ]] || (( 10#$VLOGS_MEMORY_ALLOWED_PERCENT < 1 || 10#$VLOGS_MEMORY_ALLOWED_PERCENT > 100 )); then
        die "VICTORIALOGS_MEMORY_ALLOWED_PERCENT 必须是 1..100 的整数，当前值: ${VLOGS_MEMORY_ALLOWED_PERCENT}"
    fi
    VLOGS_MEMORY_ALLOWED_PERCENT="$((10#$VLOGS_MEMORY_ALLOWED_PERCENT))"
fi

# 推导本机健康检查 host 与 port：兼容 IPv4、通配端口、带/不带端口 IPv6（校验 1..65535）
if [[ "$VLOGS_LISTEN" == *[[:space:]]* ]]; then
    die "VICTORIALOGS_LISTEN 格式非法（不允许包含空白字符），当前值: ${VLOGS_LISTEN}"
fi
if [[ "$VLOGS_LISTEN" =~ ^\[([^]]+)\]:([0-9]+)$ ]]; then
    VLOGS_LISTEN_HOST="[${BASH_REMATCH[1]}]"
    VLOGS_HEALTH_PORT="${BASH_REMATCH[2]}"
elif [[ "$VLOGS_LISTEN" =~ ^\[([^]]+)\]$ ]]; then
    VLOGS_LISTEN_HOST="[${BASH_REMATCH[1]}]"
    VLOGS_HEALTH_PORT="${VLOGS_PORT}"
elif [[ "$VLOGS_LISTEN" != *[* && "$VLOGS_LISTEN" != *]* && "$VLOGS_LISTEN" =~ ^([^:]*):([0-9]+)$ ]]; then
    VLOGS_LISTEN_HOST="${BASH_REMATCH[1]}"
    VLOGS_HEALTH_PORT="${BASH_REMATCH[2]}"
elif [[ "$VLOGS_LISTEN" =~ ^[0-9A-Fa-f:]+$ && "$VLOGS_LISTEN" == *:* ]]; then
    # 裸 IPv6 地址（如 :: 或 ::1）不含端口，包方括号并补默认端口
    VLOGS_LISTEN_HOST="[${VLOGS_LISTEN}]"
    VLOGS_HEALTH_PORT="${VLOGS_PORT}"
elif [[ -n "$VLOGS_LISTEN" && "$VLOGS_LISTEN" != *:* && "$VLOGS_LISTEN" != *[* && "$VLOGS_LISTEN" != *]* ]]; then
    VLOGS_LISTEN_HOST="$VLOGS_LISTEN"
    VLOGS_HEALTH_PORT="${VLOGS_PORT}"
else
    die "VICTORIALOGS_LISTEN 格式非法（期望 :port / host:port / [ipv6]:port），当前值: ${VLOGS_LISTEN}"
fi
if [[ -n "$VLOGS_LISTEN_HOST" && "$VLOGS_LISTEN_HOST" == -* ]]; then
    die "VICTORIALOGS_LISTEN 主机名非法（禁止以 '-' 开头），当前值: ${VLOGS_LISTEN}"
fi
if [[ ! "$VLOGS_HEALTH_PORT" =~ ^[0-9]+$ ]] || (( 10#$VLOGS_HEALTH_PORT < 1 || 10#$VLOGS_HEALTH_PORT > 65535 )); then
    die "VICTORIALOGS_LISTEN 端口非法（必须为 1..65535），当前值: ${VLOGS_LISTEN}"
fi
VLOGS_HEALTH_PORT="$((10#$VLOGS_HEALTH_PORT))"
# 规范化回写带端口监听地址（补全裸地址端口并去除端口前导零），确保 -httpListenAddr 合法
if [[ -z "$VLOGS_LISTEN_HOST" ]]; then
    VLOGS_LISTEN=":${VLOGS_HEALTH_PORT}"
else
    VLOGS_LISTEN="${VLOGS_LISTEN_HOST}:${VLOGS_HEALTH_PORT}"
fi
if [[ -z "$VLOGS_LISTEN_HOST" || "$VLOGS_LISTEN_HOST" == "0.0.0.0" ]]; then
    VLOGS_HEALTH_HOST="127.0.0.1"
elif [[ "$VLOGS_LISTEN_HOST" == "[::]" ]]; then
    VLOGS_HEALTH_HOST="[::1]"
else
    VLOGS_HEALTH_HOST="$VLOGS_LISTEN_HOST"
fi
if [[ "$VLOGS_HEALTH_HOST" == \[*%*\] && "$VLOGS_HEALTH_HOST" != *%25* ]]; then
    VLOGS_HEALTH_HOST="${VLOGS_HEALTH_HOST//%/%25}"
fi
VLOGS_HEALTH_URL="http://${VLOGS_HEALTH_HOST}:${VLOGS_HEALTH_PORT}/health"

rotate_daemon_log() {
    rotate_daemon_log_file "$VLOGS_LOG_FILE" "${1:-52428800}"
}

curl_health() {
    if [[ -n "${VICTORIALOGS_AUTH_USER:-}" && -n "${VICTORIALOGS_AUTH_PASS:-}" ]]; then
        local esc_cred
        esc_cred="$(curl_config_escape "${VICTORIALOGS_AUTH_USER}:${VICTORIALOGS_AUTH_PASS}")"
        printf 'user = "%s"\n' "$esc_cred" | curl -sf --noproxy '*' --connect-timeout 2 --max-time 5 -K - "$VLOGS_HEALTH_URL" >/dev/null 2>&1
    else
        curl -sf --noproxy '*' --connect-timeout 2 --max-time 5 "$VLOGS_HEALTH_URL" >/dev/null 2>&1
    fi
}

list_vlogs_pids() {
    local escaped_bin
    escaped_bin="$(regex_escape "$VLOGS_BIN")"
    local -a pids=()
    mapfile -t pids < <(pgrep -f "^${escaped_bin}([[:space:]]|$)" 2>/dev/null || true)
    if [[ ${#pids[@]} -eq 0 && -f "$VLOGS_PID_FILE" ]]; then
        local pid
        pid="$(tr -dc '0-9' < "$VLOGS_PID_FILE" 2>/dev/null || true)"
        if [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null; then
            local cmd0=""
            IFS= read -r -d '' cmd0 < "/proc/${pid}/cmdline" 2>/dev/null || true
            if [[ "$cmd0" == "$VLOGS_BIN" || "$(basename -- "$cmd0")" == "victoria-logs-prod" ]]; then
                pids=("$pid")
            fi
        fi
    fi
    if [[ ${#pids[@]} -gt 0 ]]; then
        printf '%s\n' "${pids[@]}"
    fi
}

get_vlogs_pid() {
    local -a pids=()
    mapfile -t pids < <(list_vlogs_pids)
    if [[ ${#pids[@]} -eq 1 ]]; then
        printf '%s\n' "${pids[0]}"
        return 0
    fi
    if [[ ${#pids[@]} -gt 1 ]]; then
        log_error "检测到多个 VictoriaLogs 实例同时运行 (PIDs: ${pids[*]})，请先执行 stop 清理后再操作"
        return 2
    fi
    return 1
}

do_start() {
    [[ -x "$VLOGS_BIN" ]] || die "未找到 VictoriaLogs 可执行文件: ${VLOGS_BIN}"
    mkdir -p "$VLOGS_DATA" "$VLOGS_LOG_DIR"

    local pid=""
    local pid_rc=0
    pid="$(get_vlogs_pid)" || pid_rc=$?
    if [[ "$pid_rc" -eq 2 ]]; then
        return 1
    fi
    if [[ "$pid_rc" -eq 0 && -n "$pid" ]]; then
        if curl_health; then
            log_warn "VictoriaLogs 已在运行中且健康 (PID: ${pid}, Port: ${VLOGS_PORT})"
            return 0
        fi
        log_error "VictoriaLogs 进程存活 (PID: ${pid}) 但健康检查未通过 (${VLOGS_HEALTH_URL})；请排查日志或先执行 stop 再 start"
        return 1
    fi

    rotate_daemon_log
    local extra_args=()
    if [[ -n "$VLOGS_MAX_DISK" ]]; then
        extra_args+=("-retention.maxDiskSpaceUsageBytes=${VLOGS_MAX_DISK}")
    fi
    if [[ -n "$VLOGS_MEMORY_ALLOWED_PERCENT" ]]; then
        extra_args+=("-memory.allowedPercent=${VLOGS_MEMORY_ALLOWED_PERCENT}")
    fi
    if [[ -n "${VICTORIALOGS_AUTH_USER:-}" && -n "${VICTORIALOGS_AUTH_PASS:-}" ]]; then
        local auth_pass_file="${VLOGS_HOME}/.http_auth_pass"
        # VictoriaLogs 仅支持 -httpAuth.password 通过 file:// 读取；-httpAuth.username 不支持 file://
        rm -f "${VLOGS_HOME}/.http_auth_user"
        (
            tmp_pass=""
            trap '[[ -n "$tmp_pass" ]] && rm -f "$tmp_pass"' EXIT
            umask 077
            tmp_pass="$(mktemp "${VLOGS_HOME}/.http_auth_pass.XXXXXX")"
            printf '%s' "$VICTORIALOGS_AUTH_PASS" > "$tmp_pass"
            chmod 600 "$tmp_pass"
            mv -f "$tmp_pass" "$auth_pass_file"
            trap - EXIT
        )
        extra_args+=("-httpAuth.username=${VICTORIALOGS_AUTH_USER}" "-httpAuth.password=file://${auth_pass_file}")
    else
        rm -f "${VLOGS_HOME}/.http_auth_pass" "${VLOGS_HOME}/.http_auth_user"
    fi

    log_info "启动 VictoriaLogs (listen=${VLOGS_LISTEN}, retention=${VLOGS_RETENTION}, max_disk=${VLOGS_MAX_DISK:-unlimited}, mem_pct=${VLOGS_MEMORY_ALLOWED_PERCENT:-default}, data=${VLOGS_DATA})..."
    nohup "$VLOGS_BIN" \
        "-storageDataPath=${VLOGS_DATA}" \
        "-retentionPeriod=${VLOGS_RETENTION}" \
        "-httpListenAddr=${VLOGS_LISTEN}" \
        "-insert.maxLineSizeBytes=${VLOGS_MAX_LINE_SIZE_BYTES}" \
        "${extra_args[@]}" \
        >> "$VLOGS_LOG_FILE" 2>&1 < /dev/null 9>&- &
    pid=$!
    echo "$pid" > "$VLOGS_PID_FILE"

    local i=0
    while [[ "$i" -lt "$VLOGS_START_TIMEOUT_SEC" ]]; do
        if ! kill -0 "$pid" 2>/dev/null; then
            log_error "VictoriaLogs 启动失败，最近日志："
            tail -n 30 "$VLOGS_LOG_FILE" >&2 || true
            rm -f "$VLOGS_PID_FILE"
            return 1
        fi
        if curl_health; then
            log_info "VictoriaLogs 启动完成 (PID: ${pid}, Listen: ${VLOGS_LISTEN})"
            return 0
        fi
        sleep 1
        i=$((i + 1))
    done

    log_error "VictoriaLogs 健康检查超时 (${VLOGS_START_TIMEOUT_SEC}s, ${VLOGS_HEALTH_URL})；注意进程仍在后台运行 (PID: ${pid})，日志: ${VLOGS_LOG_FILE}，若数据恢复仍在进行请稍后检查 health 或先执行 stop 再 start"
    tail -n 20 "$VLOGS_LOG_FILE" >&2 || true
    return 1
}

do_stop() {
    local -a pids=()
    mapfile -t pids < <(list_vlogs_pids)
    if [[ ${#pids[@]} -eq 0 ]]; then
        rm -f "$VLOGS_PID_FILE"
        log_info "VictoriaLogs 未运行"
        return 0
    fi
    if [[ ${#pids[@]} -gt 1 ]]; then
        log_warn "检测到多个 VictoriaLogs 实例 (${pids[*]})，将逐一全部停止"
    fi

    local p
    for p in "${pids[@]}"; do
        log_info "停止 VictoriaLogs (PID: ${p})..."
        kill -TERM "$p" 2>/dev/null || true
    done

    local i=0
    local -a alive=()
    while [[ "$i" -lt 20 ]]; do
        alive=()
        for p in "${pids[@]}"; do
            if kill -0 "$p" 2>/dev/null; then
                alive+=("$p")
            fi
        done
        if [[ ${#alive[@]} -eq 0 ]]; then
            rm -f "$VLOGS_PID_FILE"
            log_info "VictoriaLogs 已停止"
            return 0
        fi
        sleep 1
        i=$((i + 1))
    done

    for p in "${alive[@]}"; do
        kill -KILL "$p" 2>/dev/null || true
    done
    local j=0
    while [[ "$j" -lt 5 ]]; do
        local -a still_alive=()
        for p in "${alive[@]}"; do
            if kill -0 "$p" 2>/dev/null; then
                still_alive+=("$p")
            fi
        done
        if [[ ${#still_alive[@]} -eq 0 ]]; then
            rm -f "$VLOGS_PID_FILE"
            log_warn "VictoriaLogs 超时后已强制停止"
            return 0
        fi
        alive=("${still_alive[@]}")
        sleep 1
        j=$((j + 1))
    done
    log_error "VictoriaLogs 强制停止失败，仍有进程存活 (PIDs: ${alive[*]})"
    return 1
}

do_status() {
    local pid=""
    local pid_rc=0
    pid="$(get_vlogs_pid)" || pid_rc=$?
    if [[ "$pid_rc" -eq 0 && -n "$pid" ]]; then
        log_info "VictoriaLogs RUNNING (PID: ${pid}, Listen: ${VLOGS_LISTEN}, Retention: ${VLOGS_RETENTION})"
        return 0
    fi
    if [[ "$pid_rc" -eq 2 ]]; then
        return 2
    fi
    log_info "VictoriaLogs STOPPED (Home: ${VLOGS_HOME})"
    return 1
}

do_health() {
    if curl_health; then
        log_info "VictoriaLogs HEALTHY (${VLOGS_HEALTH_URL})"
        return 0
    fi
    log_error "VictoriaLogs UNHEALTHY (${VLOGS_HEALTH_URL})"
    return 1
}

case "$ACTION" in
    start)
        acquire_service_lock "${LOCK_DIR}/victorialogs.lock" 30 || exit 1
        do_start
        ;;
    stop)
        acquire_service_lock "${LOCK_DIR}/victorialogs.lock" 30 || exit 1
        do_stop
        ;;
    restart)
        acquire_service_lock "${LOCK_DIR}/victorialogs.lock" 30 || exit 1
        do_stop && do_start
        ;;
    status)  do_status ;;
    health)  do_health ;;
    logs)
        if [[ -f "$VLOGS_LOG_FILE" ]]; then
            tail -n "$LINES" "$VLOGS_LOG_FILE"
        else
            log_warn "日志文件不存在: ${VLOGS_LOG_FILE}"
        fi
        ;;
    *)       usage; exit 1 ;;
esac
