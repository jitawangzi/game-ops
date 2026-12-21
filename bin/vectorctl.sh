#!/usr/bin/env bash
# ==============================================================================
# game-ops Vector 日志采集器独立启停脚本（与 GameServer 完全解耦，无需 root）
# 用法:
#   vectorctl.sh <start|stop|restart|status|health|validate|logs> [-e|--env <env>] [-n|--lines <N>]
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
  vectorctl.sh <start|stop|restart|status|health|validate|logs> [-e|--env <env>] [-n|--lines <N>]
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

assert_no_control_chars() {
    local name="$1"
    local val="$2"
    if [[ "$val" == *$'\n'* || "$val" == *$'\r'* ]]; then
        die "${name} 包含非法换行或回车控制字符，已中止操作以防 YAML/curl 配置注入"
    fi
}

regex_escape() {
    printf '%s' "$1" | sed 's/[][\.^$*+?(){}|]/\\&/g'
}

if [[ ( -n "${VICTORIALOGS_AUTH_USER:-}" && -z "${VICTORIALOGS_AUTH_PASS:-}" ) || ( -z "${VICTORIALOGS_AUTH_USER:-}" && -n "${VICTORIALOGS_AUTH_PASS:-}" ) ]]; then
    die "Basic Auth 配置不完整：VICTORIALOGS_AUTH_USER 与 VICTORIALOGS_AUTH_PASS 必须同时配置，禁止单边配置导致静默无鉴权"
fi
assert_no_control_chars "VICTORIALOGS_AUTH_USER" "${VICTORIALOGS_AUTH_USER:-}"
assert_no_control_chars "VICTORIALOGS_AUTH_PASS" "${VICTORIALOGS_AUTH_PASS:-}"
assert_no_control_chars "VICTORIALOGS_AUTH_TOKEN" "${VICTORIALOGS_AUTH_TOKEN:-}"

VEC_HOME="${VECTOR_HOME:-/server/vector}"
VEC_BIN="${VEC_HOME}/bin/vector"
VEC_DATA="${VEC_HOME}/data"
VEC_CFG_DIR="${VEC_HOME}/config"
VEC_CFG="${VEC_CFG_DIR}/vector.yaml"
VEC_LOG_DIR="${VEC_HOME}/logs"
VEC_LOG_FILE="${VEC_LOG_DIR}/vector.log"
VEC_PID_FILE="${VEC_HOME}/vector.pid"
VEC_TMPL="${OPS_ROOT}/config/common/vector.yaml.tmpl"
VLOGS_URL="${VICTORIALOGS_URL:-http://127.0.0.1:9428}"
while [[ "$VLOGS_URL" == */ ]]; do
    VLOGS_URL="${VLOGS_URL%/}"
done
GAME_LOG_GLOB="${VECTOR_APP_LOG_GLOB:-${APP_BASE_DIR}/*/logs/system/app.jsonl}"
GAME_ARCHIVE_LOG_GLOB="${VECTOR_APP_ARCHIVE_GLOB:-${APP_BASE_DIR}/*/logs/system/*/app.*.jsonl}"
APP_IGNORE_OLDER_SECS="${VECTOR_APP_IGNORE_OLDER_SECS:-86400}"
VEC_TZ_OFFSET="${VECTOR_TIMEZONE_OFFSET:-+08:00}"
BI_LOG_GLOB="${VECTOR_BI_LOG_GLOB:-${APP_BASE_DIR}/*/logs/cylog/*/*.log.*}"
VEC_BUFFER_TYPE="${VECTOR_BUFFER_TYPE:-$( [[ "${IS_PRODUCTION:-0}" == "1" ]] && echo disk || echo memory )}"
VEC_BUFFER_WHEN_FULL="${VECTOR_BUFFER_WHEN_FULL:-drop_newest}"
VEC_LOG_LEVEL="${VECTOR_LOG_LEVEL:-warn}"
VEC_API_ENABLED="${VECTOR_API_ENABLED:-true}"
VEC_API_ADDRESS="${VECTOR_API_ADDRESS:-127.0.0.1:8686}"
VEC_API_HOST="${VEC_API_ADDRESS%:*}"
if [[ -z "$VEC_API_HOST" || "$VEC_API_HOST" == "0.0.0.0" || "$VEC_API_HOST" == "[::]" ]]; then
    VEC_API_HEALTH_HOST="127.0.0.1"
else
    VEC_API_HEALTH_HOST="$VEC_API_HOST"
fi
if [[ "$VEC_API_ADDRESS" == *:* ]]; then
    VEC_API_HEALTH_PORT="${VEC_API_ADDRESS##*:}"
else
    VEC_API_HEALTH_PORT="8686"
fi
VEC_API_HEALTH_URL="http://${VEC_API_HEALTH_HOST}:${VEC_API_HEALTH_PORT}/health"
if [[ "$VEC_BUFFER_TYPE" == "disk" ]]; then
    VEC_BUFFER_MAX_SIZE="${VECTOR_BUFFER_MAX_SIZE:-536870912}"
    if [[ ! "$VEC_BUFFER_MAX_SIZE" =~ ^[0-9]+$ ]]; then
        die "VECTOR_BUFFER_MAX_SIZE 必须为纯字节整数（如 536870912），当前值: ${VEC_BUFFER_MAX_SIZE}"
    fi
    if [[ "$VEC_BUFFER_MAX_SIZE" -lt 268435488 ]]; then
        log_warn "VECTOR_BUFFER_MAX_SIZE=${VEC_BUFFER_MAX_SIZE} 小于 Vector disk buffer 最小要求 268435488，已自动调整"
        VEC_BUFFER_MAX_SIZE=268435488
    fi
    VEC_BUFFER_LIMIT_LINE="max_size: ${VEC_BUFFER_MAX_SIZE}"
else
    VEC_BUFFER_LIMIT_LINE="max_events: ${VECTOR_BUFFER_MAX_EVENTS:-10000}"
fi

yaml_escape() {
    local val="$1"
    val="${val//\\/\\\\}"
    val="${val//\"/\\\"}"
    printf '%s' "$val"
}

rotate_daemon_log() {
    if [[ -f "/etc/logrotate.d/game-ops-logging" ]]; then
        return 0
    fi
    local max_bytes="${1:-52428800}"
    if [[ -f "$VEC_LOG_FILE" ]]; then
        local size
        size="$(stat -c%s "$VEC_LOG_FILE" 2>/dev/null || wc -c < "$VEC_LOG_FILE" 2>/dev/null || echo 0)"
        if [[ "$size" -gt "$max_bytes" ]]; then
            [[ -f "${VEC_LOG_FILE}.2" ]] && mv -f "${VEC_LOG_FILE}.2" "${VEC_LOG_FILE}.3"
            [[ -f "${VEC_LOG_FILE}.1" ]] && mv -f "${VEC_LOG_FILE}.1" "${VEC_LOG_FILE}.2"
            mv -f "$VEC_LOG_FILE" "${VEC_LOG_FILE}.1"
        fi
    fi
}

render_config() {
    local target_cfg="${1:-$VEC_CFG}"
    local target_dir
    target_dir="$(dirname "$target_cfg")"
    [[ -f "$VEC_TMPL" ]] || die "未找到 Vector 配置模板: ${VEC_TMPL}"
    mkdir -p "$VEC_DATA" "$target_dir" "$VEC_LOG_DIR"
    # 同目录 mktemp + umask 077 写入后原子 mv -f，防止覆盖既有 0644 文件时保留宽松权限或留下半截配置
    local tmp_stage tmp_out
    tmp_stage="$(mktemp "${target_dir}/.vector.stage.XXXXXX")"
    tmp_out="$(mktemp "${target_dir}/.vector.render.XXXXXX")"
    (
        trap 'rm -f "$tmp_stage" "$tmp_out"' EXIT
        umask 077
        sed \
            -e "s|__VECTOR_DATA_DIR__|$(sed_escape "$VEC_DATA")|g" \
            -e "s|__VECTOR_API_ENABLED__|$(sed_escape "$VEC_API_ENABLED")|g" \
            -e "s|__VECTOR_API_ADDRESS__|$(sed_escape "$VEC_API_ADDRESS")|g" \
            -e "s|__GAME_LOG_GLOB__|$(sed_escape "$GAME_LOG_GLOB")|g" \
            -e "s|__GAME_ARCHIVE_LOG_GLOB__|$(sed_escape "$GAME_ARCHIVE_LOG_GLOB")|g" \
            -e "s|__VECTOR_APP_IGNORE_OLDER_SECS__|$(sed_escape "$APP_IGNORE_OLDER_SECS")|g" \
            -e "s|__VECTOR_TIMEZONE_OFFSET__|$(sed_escape "$VEC_TZ_OFFSET")|g" \
            -e "s|__BI_LOG_GLOB__|$(sed_escape "$BI_LOG_GLOB")|g" \
            -e "s|__OPS_ENV__|$(sed_escape "$OPS_ENV")|g" \
            -e "s|__VICTORIALOGS_URL__|$(sed_escape "$VLOGS_URL")|g" \
            -e "s|__VECTOR_BUFFER_TYPE__|$(sed_escape "$VEC_BUFFER_TYPE")|g" \
            -e "s|__VECTOR_BUFFER_LIMIT_LINE__|$(sed_escape "$VEC_BUFFER_LIMIT_LINE")|g" \
            -e "s|__VECTOR_BUFFER_WHEN_FULL__|$(sed_escape "$VEC_BUFFER_WHEN_FULL")|g" \
            "$VEC_TMPL" > "$tmp_stage"

        # 在占位符 __VECTOR_SINK_AUTH_BLOCK__ 处原位展开鉴权块，解除与模板末尾位置的隐式耦合
        : > "$tmp_out"
        local line
        while IFS= read -r line || [[ -n "$line" ]]; do
            if [[ "$line" == "__VECTOR_SINK_AUTH_BLOCK__" ]]; then
                if [[ -n "${VICTORIALOGS_AUTH_USER:-}" && -n "${VICTORIALOGS_AUTH_PASS:-}" ]]; then
                    local esc_user esc_pass
                    esc_user="$(yaml_escape "$VICTORIALOGS_AUTH_USER")"
                    esc_pass="$(yaml_escape "$VICTORIALOGS_AUTH_PASS")"
                    {
                        printf '    auth:\n'
                        printf '      strategy: basic\n'
                        printf '      user: "%s"\n' "$esc_user"
                        printf '      password: "%s"\n' "$esc_pass"
                    } >> "$tmp_out"
                elif [[ -n "${VICTORIALOGS_AUTH_TOKEN:-}" ]]; then
                    local esc_token
                    esc_token="$(yaml_escape "$VICTORIALOGS_AUTH_TOKEN")"
                    {
                        printf '    auth:\n'
                        printf '      strategy: bearer\n'
                        printf '      token: "%s"\n' "$esc_token"
                    } >> "$tmp_out"
                fi
            else
                printf '%s\n' "$line" >> "$tmp_out"
            fi
        done < "$tmp_stage"

        rm -f "$tmp_stage"
        chmod 600 "$tmp_out"
        mv -f "$tmp_out" "$target_cfg"
        trap - EXIT
    )
}

get_vector_pid() {
    if [[ -f "$VEC_PID_FILE" ]]; then
        local pid
        pid="$(tr -dc '0-9' < "$VEC_PID_FILE" 2>/dev/null || true)"
        if [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null; then
            if tr '\0' ' ' < "/proc/${pid}/cmdline" 2>/dev/null | grep -q "vector"; then
                printf '%s\n' "$pid"
                return 0
            fi
        fi
    fi
    local escaped_bin
    escaped_bin="$(regex_escape "$VEC_BIN")"
    pgrep -o -f "^${escaped_bin} --config" || return 1
}

do_validate() {
    [[ -x "$VEC_BIN" ]] || die "未找到 Vector 可执行文件: ${VEC_BIN}"
    mkdir -p "$VEC_CFG_DIR"
    local tmp_cfg
    tmp_cfg="$(mktemp "${VEC_CFG_DIR}/.vector.validate.XXXXXX.yaml")"
    (
        trap 'rm -f "$tmp_cfg"' EXIT
        render_config "$tmp_cfg"
        "$VEC_BIN" validate --no-environment "$tmp_cfg"
    )
}

do_start() {
    [[ -x "$VEC_BIN" ]] || die "未找到 Vector 可执行文件: ${VEC_BIN}"

    local pid=""
    if pid="$(get_vector_pid)"; then
        log_warn "Vector 已在运行中 (PID: ${pid})"
        return 0
    fi

    # 先渲染至临时文件并校验通过后再原子覆盖正式 vector.yaml，防止损坏配置覆盖线上可用配置
    mkdir -p "$VEC_CFG_DIR"
    local tmp_cfg
    tmp_cfg="$(mktemp "${VEC_CFG_DIR}/.vector.start.XXXXXX.yaml")"
    if ! (
        trap 'rm -f "$tmp_cfg"' EXIT
        render_config "$tmp_cfg"
        "$VEC_BIN" validate --no-environment "$tmp_cfg"
        chmod 600 "$tmp_cfg"
        mv -f "$tmp_cfg" "$VEC_CFG"
        trap - EXIT
    ); then
        log_error "Vector 配置校验失败，已中止启动并保留原配置: ${VEC_CFG}"
        return 1
    fi

    rotate_daemon_log
    log_info "启动 Vector (sink=${VLOGS_URL}, cfg=${VEC_CFG}, log_level=${VEC_LOG_LEVEL})..."
    VECTOR_LOG="${VEC_LOG_LEVEL}" nohup "$VEC_BIN" --config "$VEC_CFG" >> "$VEC_LOG_FILE" 2>&1 < /dev/null &
    pid=$!
    echo "$pid" > "$VEC_PID_FILE"

    if [[ "$VEC_API_ENABLED" == "true" ]]; then
        local i=0
        while [[ "$i" -lt 10 ]]; do
            if ! kill -0 "$pid" 2>/dev/null; then
                log_error "Vector 启动失败，最近日志："
                tail -n 40 "$VEC_LOG_FILE" >&2 || true
                rm -f "$VEC_PID_FILE"
                return 1
            fi
            if curl -sf --connect-timeout 2 --max-time 5 "${VEC_API_HEALTH_URL}" >/dev/null 2>&1; then
                log_info "Vector 启动完成且 API 就绪 (PID: ${pid})"
                return 0
            fi
            sleep 1
            i=$((i + 1))
        done
        log_error "Vector 启动后 API 健康检查超时 (${VEC_API_HEALTH_URL})；进程仍在后台运行 (PID: ${pid})，日志: ${VEC_LOG_FILE}"
        tail -n 20 "$VEC_LOG_FILE" >&2 || true
        return 1
    else
        sleep 2
        if ! kill -0 "$pid" 2>/dev/null; then
            log_error "Vector 启动失败，最近日志："
            tail -n 40 "$VEC_LOG_FILE" >&2 || true
            rm -f "$VEC_PID_FILE"
            return 1
        fi
        log_info "Vector 启动完成 (PID: ${pid})"
    fi
}

do_stop() {
    local pid=""
    if ! pid="$(get_vector_pid)"; then
        rm -f "$VEC_PID_FILE"
        log_info "Vector 未运行"
        return 0
    fi

    log_info "停止 Vector (PID: ${pid})..."
    kill -TERM "$pid" 2>/dev/null || true
    local i=0
    while [[ "$i" -lt 15 ]]; do
        if ! kill -0 "$pid" 2>/dev/null; then
            rm -f "$VEC_PID_FILE"
            log_info "Vector 已停止（不影响游戏服运行）"
            return 0
        fi
        sleep 1
        i=$((i + 1))
    done

    kill -KILL "$pid" 2>/dev/null || true
    local j=0
    while [[ "$j" -lt 5 ]]; do
        if ! kill -0 "$pid" 2>/dev/null; then
            rm -f "$VEC_PID_FILE"
            log_warn "Vector 超时后已强制停止"
            return 0
        fi
        sleep 1
        j=$((j + 1))
    done
    log_error "Vector 强制停止失败，进程仍存活 (PID: ${pid})"
    return 1
}

do_status() {
    local pid=""
    if pid="$(get_vector_pid)"; then
        log_info "Vector RUNNING (PID: ${pid}, Sink: ${VLOGS_URL})"
        return 0
    fi
    log_info "Vector STOPPED (Home: ${VEC_HOME})"
    return 1
}

curl_sink_health() {
    if [[ -n "${VICTORIALOGS_AUTH_USER:-}" && -n "${VICTORIALOGS_AUTH_PASS:-}" ]]; then
        local esc_cred
        esc_cred="$(yaml_escape "${VICTORIALOGS_AUTH_USER}:${VICTORIALOGS_AUTH_PASS}")"
        printf 'user = "%s"\n' "$esc_cred" | curl -sf --connect-timeout 2 --max-time 5 -K - "${VLOGS_URL}/health" >/dev/null 2>&1
    elif [[ -n "${VICTORIALOGS_AUTH_TOKEN:-}" ]]; then
        local esc_token
        esc_token="$(yaml_escape "${VICTORIALOGS_AUTH_TOKEN}")"
        printf 'header = "Authorization: Bearer %s"\n' "$esc_token" | curl -sf --connect-timeout 2 --max-time 5 -K - "${VLOGS_URL}/health" >/dev/null 2>&1
    else
        curl -sf --connect-timeout 2 --max-time 5 "${VLOGS_URL}/health" >/dev/null 2>&1
    fi
}

do_health() {
    local rc=0
    if ! do_status; then
        rc=1
    fi
    if [[ "$VEC_API_ENABLED" == "true" ]]; then
        if curl -sf --connect-timeout 2 --max-time 5 "${VEC_API_HEALTH_URL}" >/dev/null 2>&1; then
            log_info "Vector API HEALTHY (${VEC_API_HEALTH_URL})"
        else
            log_error "Vector API UNHEALTHY (${VEC_API_HEALTH_URL})"
            rc=1
        fi
    fi
    if curl_sink_health; then
        log_info "VictoriaLogs Sink REACHABLE (${VLOGS_URL}/health)"
    else
        log_error "VictoriaLogs Sink UNREACHABLE (${VLOGS_URL}/health)"
        rc=1
    fi
    return "$rc"
}

case "$ACTION" in
    start)    do_start ;;
    stop)     do_stop ;;
    restart)  do_validate && do_stop && do_start ;;
    status)   do_status ;;
    health)   do_health ;;
    validate) do_validate ;;
    logs)     [[ -f "$VEC_LOG_FILE" ]] && tail -n "$LINES" "$VEC_LOG_FILE" || log_warn "日志文件不存在: ${VEC_LOG_FILE}" ;;
    *)        usage; exit 1 ;;
esac
