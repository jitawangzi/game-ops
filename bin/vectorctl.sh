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
if [[ -n "${VICTORIALOGS_AUTH_USER:-}" && -n "${VICTORIALOGS_AUTH_PASS:-}" && -n "${VICTORIALOGS_AUTH_TOKEN:-}" ]]; then
    log_warn "同时配置了 Basic Auth 与 VICTORIALOGS_AUTH_TOKEN：Vector 将优先使用 Basic Auth，VICTORIALOGS_AUTH_TOKEN 不会生效"
fi
assert_no_control_chars "VICTORIALOGS_AUTH_USER" "${VICTORIALOGS_AUTH_USER:-}"
assert_no_control_chars "VICTORIALOGS_AUTH_PASS" "${VICTORIALOGS_AUTH_PASS:-}"
assert_no_control_chars "VICTORIALOGS_AUTH_TOKEN" "${VICTORIALOGS_AUTH_TOKEN:-}"
if [[ "${VICTORIALOGS_AUTH_USER:-}" == *:* ]]; then
    die "VICTORIALOGS_AUTH_USER 不能包含冒号 ':'（RFC 7617 Basic Auth 限制）"
fi

VEC_HOME="${VECTOR_HOME:-/server/vector}"
while [[ "$VEC_HOME" != "/" && "$VEC_HOME" == */ ]]; do
    VEC_HOME="${VEC_HOME%/}"
done
if [[ "$VEC_HOME" != /* ]]; then
    die "VECTOR_HOME 必须为绝对路径，当前值: ${VEC_HOME}"
fi
VEC_BIN="${VEC_HOME}/bin/vector"
VEC_DATA="${VEC_HOME}/data"
VEC_CFG_DIR="${VEC_HOME}/config"
VEC_CFG="${VEC_CFG_DIR}/vector.yaml"
VEC_LOG_DIR="${VEC_HOME}/logs"
VEC_LOG_FILE="${VEC_LOG_DIR}/vector.log"
VEC_PID_FILE="${VEC_HOME}/vector.pid"
VEC_TMPL="${OPS_ROOT}/config/common/vector.yaml.tmpl"
VLOGS_URL="${VICTORIALOGS_URL:-http://127.0.0.1:9428}"
assert_no_control_chars "VICTORIALOGS_URL" "$VLOGS_URL"
while [[ "$VLOGS_URL" == */ ]]; do
    VLOGS_URL="${VLOGS_URL%/}"
done
if [[ ! "$VLOGS_URL" =~ ^https?://[^/?#:[:space:]] || "$VLOGS_URL" == *'?'* || "$VLOGS_URL" == *'#'* || "$VLOGS_URL" == *[[:space:]]* || "$VLOGS_URL" == *'"'* || "$VLOGS_URL" == *'\'* || "$VLOGS_URL" =~ ^https?://[^/]*@ ]]; then
    die "VICTORIALOGS_URL 格式非法（仅允许不含空白/引号/反斜杠/userinfo/query/fragment 的 http(s):// URL），当前值: ${VLOGS_URL}"
fi
GAME_LOG_GLOB="${VECTOR_APP_LOG_GLOB:-${APP_BASE_DIR}/*/logs/system/app.jsonl}"
GAME_ARCHIVE_LOG_GLOB="${VECTOR_APP_ARCHIVE_GLOB:-${APP_BASE_DIR}/*/logs/system/*/app.*.jsonl}"
APP_IGNORE_OLDER_SECS="${VECTOR_APP_IGNORE_OLDER_SECS:-259200}"
if [[ ! "$APP_IGNORE_OLDER_SECS" =~ ^[0-9]+$ ]]; then
    die "VECTOR_APP_IGNORE_OLDER_SECS 必须为非负整数秒，当前值: ${APP_IGNORE_OLDER_SECS}"
fi
APP_IGNORE_OLDER_SECS="$((10#$APP_IGNORE_OLDER_SECS))"
VEC_TZ_OFFSET="${VECTOR_TIMEZONE_OFFSET:-+08:00}"
if [[ ! "$VEC_TZ_OFFSET" =~ ^[+-]((0[0-9]|1[0-3]):[0-5][0-9]|14:00)$ ]]; then
    die "VECTOR_TIMEZONE_OFFSET 格式非法（期望如 +08:00 / -05:00 / +14:00），当前值: ${VEC_TZ_OFFSET}"
fi
BI_LOG_GLOB="${VECTOR_BI_LOG_GLOB:-${APP_BASE_DIR}/*/logs/cylog/*/*.log.*}"
VEC_BUFFER_TYPE="${VECTOR_BUFFER_TYPE:-$( [[ "${IS_PRODUCTION:-0}" == "1" ]] && echo disk || echo memory )}"
VEC_BUFFER_TYPE="${VEC_BUFFER_TYPE,,}"
if [[ "$VEC_BUFFER_TYPE" != "disk" && "$VEC_BUFFER_TYPE" != "memory" ]]; then
    die "VECTOR_BUFFER_TYPE 仅允许 disk 或 memory，当前值: ${VEC_BUFFER_TYPE}"
fi
VEC_BUFFER_WHEN_FULL="${VECTOR_BUFFER_WHEN_FULL:-drop_newest}"
VEC_BUFFER_WHEN_FULL="${VEC_BUFFER_WHEN_FULL,,}"
if [[ "$VEC_BUFFER_WHEN_FULL" != "drop_newest" && "$VEC_BUFFER_WHEN_FULL" != "block" ]]; then
    die "VECTOR_BUFFER_WHEN_FULL 仅允许 drop_newest 或 block，当前值: ${VEC_BUFFER_WHEN_FULL}"
fi
VEC_LOG_LEVEL="${VECTOR_LOG_LEVEL:-warn}"
VEC_LOG_LEVEL="${VEC_LOG_LEVEL,,}"
if [[ ! "$VEC_LOG_LEVEL" =~ ^(trace|debug|info|warn|error|off)$ ]]; then
    die "VECTOR_LOG_LEVEL 非法（允许: trace|debug|info|warn|error|off），当前值: ${VEC_LOG_LEVEL}"
fi
VEC_API_ENABLED="${VECTOR_API_ENABLED:-true}"
VEC_API_ENABLED="${VEC_API_ENABLED,,}"
if [[ "$VEC_API_ENABLED" != "true" && "$VEC_API_ENABLED" != "false" ]]; then
    die "VECTOR_API_ENABLED 仅允许 true 或 false，当前值: ${VEC_API_ENABLED}"
fi
VEC_API_ADDRESS="${VECTOR_API_ADDRESS:-127.0.0.1:8686}"
VEC_START_TIMEOUT_SEC="${VECTOR_START_TIMEOUT_SEC:-15}"
if [[ ! "$VEC_START_TIMEOUT_SEC" =~ ^[0-9]+$ ]] || (( 10#$VEC_START_TIMEOUT_SEC < 1 )); then
    die "VECTOR_START_TIMEOUT_SEC 必须为正整数秒，当前值: ${VEC_START_TIMEOUT_SEC}"
fi
VEC_START_TIMEOUT_SEC="$((10#$VEC_START_TIMEOUT_SEC))"
if [[ "$VEC_API_ADDRESS" == *[[:space:]]* ]]; then
    die "VECTOR_API_ADDRESS 格式非法（不允许包含空白字符），当前值: ${VEC_API_ADDRESS}"
fi
if [[ "$VEC_API_ADDRESS" =~ ^\[([^]]+)\]:([0-9]+)$ ]]; then
    VEC_API_HOST="[${BASH_REMATCH[1]}]"
    VEC_API_HEALTH_PORT="${BASH_REMATCH[2]}"
elif [[ "$VEC_API_ADDRESS" =~ ^\[([^]]+)\]$ ]]; then
    VEC_API_HOST="[${BASH_REMATCH[1]}]"
    VEC_API_HEALTH_PORT="8686"
elif [[ "$VEC_API_ADDRESS" != *[* && "$VEC_API_ADDRESS" != *]* && "$VEC_API_ADDRESS" =~ ^([^:]*):([0-9]+)$ ]]; then
    VEC_API_HOST="${BASH_REMATCH[1]}"
    VEC_API_HEALTH_PORT="${BASH_REMATCH[2]}"
elif [[ "$VEC_API_ADDRESS" =~ ^[0-9A-Fa-f:]+$ && "$VEC_API_ADDRESS" == *:* ]]; then
    VEC_API_HOST="[${VEC_API_ADDRESS}]"
    VEC_API_HEALTH_PORT="8686"
elif [[ -n "$VEC_API_ADDRESS" && "$VEC_API_ADDRESS" != *:* && "$VEC_API_ADDRESS" != *[* && "$VEC_API_ADDRESS" != *]* ]]; then
    VEC_API_HOST="$VEC_API_ADDRESS"
    VEC_API_HEALTH_PORT="8686"
else
    die "VECTOR_API_ADDRESS 格式非法（期望 host:port / [ipv6]:port / 合法地址），当前值: ${VEC_API_ADDRESS}"
fi
if [[ ! "$VEC_API_HEALTH_PORT" =~ ^[0-9]+$ ]] || (( 10#$VEC_API_HEALTH_PORT < 1 || 10#$VEC_API_HEALTH_PORT > 65535 )); then
    die "VECTOR_API_ADDRESS 端口非法（必须为 1..65535），当前值: ${VEC_API_ADDRESS}"
fi
VEC_API_HEALTH_PORT="$((10#$VEC_API_HEALTH_PORT))"
# 规范化回写带端口地址（兼顾裸 IPv4/域名/IPv6、:port 通配与去前导零），确保 Vector api.address 合法
if [[ -z "$VEC_API_HOST" ]]; then
    VEC_API_ADDRESS="0.0.0.0:${VEC_API_HEALTH_PORT}"
else
    VEC_API_ADDRESS="${VEC_API_HOST}:${VEC_API_HEALTH_PORT}"
fi
if [[ -z "$VEC_API_HOST" || "$VEC_API_HOST" == "0.0.0.0" ]]; then
    VEC_API_HEALTH_HOST="127.0.0.1"
elif [[ "$VEC_API_HOST" == "[::]" ]]; then
    VEC_API_HEALTH_HOST="[::1]"
else
    VEC_API_HEALTH_HOST="$VEC_API_HOST"
fi
if [[ "$VEC_API_HEALTH_HOST" == \[*%*\] && "$VEC_API_HEALTH_HOST" != *%25* ]]; then
    VEC_API_HEALTH_HOST="${VEC_API_HEALTH_HOST//%/%25}"
fi
VEC_API_HEALTH_URL="http://${VEC_API_HEALTH_HOST}:${VEC_API_HEALTH_PORT}/health"
if [[ "$VEC_BUFFER_TYPE" == "disk" ]]; then
    VEC_BUFFER_MAX_SIZE="${VECTOR_BUFFER_MAX_SIZE:-536870912}"
    if [[ ! "$VEC_BUFFER_MAX_SIZE" =~ ^[0-9]+$ ]]; then
        die "VECTOR_BUFFER_MAX_SIZE 必须为纯字节整数（如 536870912），当前值: ${VEC_BUFFER_MAX_SIZE}"
    fi
    VEC_BUFFER_MAX_SIZE="$((10#$VEC_BUFFER_MAX_SIZE))"
    if (( VEC_BUFFER_MAX_SIZE < 268435488 )); then
        log_warn "VECTOR_BUFFER_MAX_SIZE=${VEC_BUFFER_MAX_SIZE} 小于 Vector disk buffer 最小要求 268435488，已自动调整"
        VEC_BUFFER_MAX_SIZE=268435488
    fi
    VEC_BUFFER_LIMIT_LINE="max_size: ${VEC_BUFFER_MAX_SIZE}"
else
    VEC_BUFFER_MAX_EVENTS="${VECTOR_BUFFER_MAX_EVENTS:-10000}"
    if [[ ! "$VEC_BUFFER_MAX_EVENTS" =~ ^[0-9]+$ ]] || (( 10#$VEC_BUFFER_MAX_EVENTS < 1 )); then
        die "VECTOR_BUFFER_MAX_EVENTS 必须为正整数，当前值: ${VEC_BUFFER_MAX_EVENTS}"
    fi
    VEC_BUFFER_MAX_EVENTS="$((10#$VEC_BUFFER_MAX_EVENTS))"
    VEC_BUFFER_LIMIT_LINE="max_events: ${VEC_BUFFER_MAX_EVENTS}"
fi

rotate_daemon_log() {
    rotate_daemon_log_file "$VEC_LOG_FILE" "${1:-52428800}"
}

render_config() {
    local target_cfg="${1:-$VEC_CFG}"
    local target_dir
    target_dir="$(dirname "$target_cfg")"
    [[ -f "$VEC_TMPL" ]] || die "未找到 Vector 配置模板: ${VEC_TMPL}"
    assert_no_control_chars "VECTOR_DATA_DIR" "$VEC_DATA"
    assert_no_control_chars "VECTOR_API_ENABLED" "$VEC_API_ENABLED"
    assert_no_control_chars "VECTOR_API_ADDRESS" "$VEC_API_ADDRESS"
    assert_no_control_chars "VECTOR_APP_LOG_GLOB" "$GAME_LOG_GLOB"
    assert_no_control_chars "VECTOR_APP_ARCHIVE_GLOB" "$GAME_ARCHIVE_LOG_GLOB"
    assert_no_control_chars "VECTOR_APP_IGNORE_OLDER_SECS" "$APP_IGNORE_OLDER_SECS"
    assert_no_control_chars "VECTOR_TIMEZONE_OFFSET" "$VEC_TZ_OFFSET"
    assert_no_control_chars "VECTOR_BI_LOG_GLOB" "$BI_LOG_GLOB"
    assert_no_control_chars "OPS_ENV" "$OPS_ENV"
    assert_no_control_chars "VICTORIALOGS_URL" "$VLOGS_URL"
    assert_no_control_chars "VECTOR_BUFFER_TYPE" "$VEC_BUFFER_TYPE"
    assert_no_control_chars "VECTOR_BUFFER_LIMIT_LINE" "$VEC_BUFFER_LIMIT_LINE"
    assert_no_control_chars "VECTOR_BUFFER_WHEN_FULL" "$VEC_BUFFER_WHEN_FULL"
    mkdir -p "$VEC_DATA" "$target_dir" "$VEC_LOG_DIR"
    # 同目录 mktemp + umask 077 写入后原子 mv -f，先在子 Shell 注册 trap 再 mktemp 防止异常泄漏临时文件
    (
        tmp_stage=""
        tmp_out=""
        trap 'rm -f "${tmp_stage:-}" "${tmp_out:-}"' EXIT
        umask 077
        tmp_stage="$(mktemp "${target_dir}/.vector.stage.XXXXXX")"
        tmp_out="$(mktemp "${target_dir}/.vector.render.XXXXXX")"
        local py_bin
        py_bin="$(command -v python3 || command -v python || true)"
        [[ -n "$py_bin" ]] || die "未找到 python3（用于单遍无二次展开渲染 Vector 配置模板）"
        "$py_bin" -c 'import sys; sys.exit(0 if sys.version_info[0] >= 3 else 1)' >/dev/null 2>&1 \
            || die "需要 Python 3（当前 ${py_bin} 版本过低）"
        _VEC_R_DATA="$(vector_yaml_escape "$VEC_DATA")" \
        _VEC_R_API_ENABLED="$VEC_API_ENABLED" \
        _VEC_R_API_ADDR="$(vector_yaml_escape "$VEC_API_ADDRESS")" \
        _VEC_R_GAME_GLOB="$(vector_yaml_escape "$GAME_LOG_GLOB")" \
        _VEC_R_GAME_ARCH_GLOB="$(vector_yaml_escape "$GAME_ARCHIVE_LOG_GLOB")" \
        _VEC_R_IGNORE_OLDER="$APP_IGNORE_OLDER_SECS" \
        _VEC_R_TZ_OFFSET="$(vector_yaml_escape "$VEC_TZ_OFFSET")" \
        _VEC_R_BI_GLOB="$(vector_yaml_escape "$BI_LOG_GLOB")" \
        _VEC_R_OPS_ENV="$(vector_yaml_escape "$OPS_ENV")" \
        _VEC_R_VLOGS_URL="$(vector_yaml_escape "$VLOGS_URL")" \
        _VEC_R_BUF_TYPE="$VEC_BUFFER_TYPE" \
        _VEC_R_BUF_LIMIT="$VEC_BUFFER_LIMIT_LINE" \
        _VEC_R_BUF_FULL="$VEC_BUFFER_WHEN_FULL" \
        "$py_bin" - "$VEC_TMPL" "$tmp_stage" <<'PY'
import os, re, sys

tmpl_path, out_path = sys.argv[1], sys.argv[2]
mapping = {
    "__VECTOR_DATA_DIR__": os.environ["_VEC_R_DATA"],
    "__VECTOR_API_ENABLED__": os.environ["_VEC_R_API_ENABLED"],
    "__VECTOR_API_ADDRESS__": os.environ["_VEC_R_API_ADDR"],
    "__GAME_LOG_GLOB__": os.environ["_VEC_R_GAME_GLOB"],
    "__GAME_ARCHIVE_LOG_GLOB__": os.environ["_VEC_R_GAME_ARCH_GLOB"],
    "__VECTOR_APP_IGNORE_OLDER_SECS__": os.environ["_VEC_R_IGNORE_OLDER"],
    "__VECTOR_TIMEZONE_OFFSET__": os.environ["_VEC_R_TZ_OFFSET"],
    "__BI_LOG_GLOB__": os.environ["_VEC_R_BI_GLOB"],
    "__OPS_ENV__": os.environ["_VEC_R_OPS_ENV"],
    "__VICTORIALOGS_URL__": os.environ["_VEC_R_VLOGS_URL"],
    "__VECTOR_BUFFER_TYPE__": os.environ["_VEC_R_BUF_TYPE"],
    "__VECTOR_BUFFER_LIMIT_LINE__": os.environ["_VEC_R_BUF_LIMIT"],
    "__VECTOR_BUFFER_WHEN_FULL__": os.environ["_VEC_R_BUF_FULL"],
}
pat = re.compile("|".join(re.escape(k) for k in mapping))
with open(tmpl_path, "r", encoding="utf-8") as f:
    content = f.read()
rendered = pat.sub(lambda m: mapping[m.group(0)], content)
with open(out_path, "w", encoding="utf-8", newline="\n") as f:
    f.write(rendered)
PY

        # 在占位符 __VECTOR_SINK_AUTH_BLOCK__ 处原位展开鉴权块，解除与模板末尾位置的隐式耦合
        : > "$tmp_out"
        local line
        while IFS= read -r line || [[ -n "$line" ]]; do
            line="${line%$'\r'}"
            if [[ "$line" == "__VECTOR_SINK_AUTH_BLOCK__" ]]; then
                if [[ -n "${VICTORIALOGS_AUTH_USER:-}" && -n "${VICTORIALOGS_AUTH_PASS:-}" ]]; then
                    local esc_user esc_pass
                    esc_user="$(vector_yaml_escape "$VICTORIALOGS_AUTH_USER")"
                    esc_pass="$(vector_yaml_escape "$VICTORIALOGS_AUTH_PASS")"
                    {
                        printf '    auth:\n'
                        printf '      strategy: basic\n'
                        printf '      user: "%s"\n' "$esc_user"
                        printf '      password: "%s"\n' "$esc_pass"
                    } >> "$tmp_out"
                elif [[ -n "${VICTORIALOGS_AUTH_TOKEN:-}" ]]; then
                    local esc_token
                    esc_token="$(vector_yaml_escape "$VICTORIALOGS_AUTH_TOKEN")"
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

list_vector_pids() {
    local escaped_bin escaped_cfg
    escaped_bin="$(regex_escape "$VEC_BIN")"
    escaped_cfg="$(regex_escape "$VEC_CFG")"
    local -a pids=()
    mapfile -t pids < <(pgrep -f "^${escaped_bin} --config ${escaped_cfg}([[:space:]]|$)" 2>/dev/null || true)
    if [[ ${#pids[@]} -eq 0 && -f "$VEC_PID_FILE" ]]; then
        local pid
        pid="$(tr -dc '0-9' < "$VEC_PID_FILE" 2>/dev/null || true)"
        if [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null; then
            local cmd0="" cmdline=""
            IFS= read -r -d '' cmd0 < "/proc/${pid}/cmdline" 2>/dev/null || true
            cmdline="$(tr '\0' ' ' < "/proc/${pid}/cmdline" 2>/dev/null || true)"
            if [[ ( "$cmd0" == "$VEC_BIN" || "$(basename -- "$cmd0")" == "vector" ) && " ${cmdline} " == *" ${VEC_CFG} "* ]]; then
                pids=("$pid")
            fi
        fi
    fi
    if [[ ${#pids[@]} -gt 0 ]]; then
        printf '%s\n' "${pids[@]}"
    fi
}

get_vector_pid() {
    local -a pids=()
    mapfile -t pids < <(list_vector_pids)
    if [[ ${#pids[@]} -eq 1 ]]; then
        printf '%s\n' "${pids[0]}"
        return 0
    fi
    if [[ ${#pids[@]} -gt 1 ]]; then
        log_error "检测到多个 Vector 实例同时运行 (PIDs: ${pids[*]})，请先执行 stop 清理后再操作"
        return 2
    fi
    return 1
}

do_validate() {
    [[ -x "$VEC_BIN" ]] || die "未找到 Vector 可执行文件: ${VEC_BIN}"
    mkdir -p "$VEC_CFG_DIR"
    (
        tmp_cfg=""
        trap '[[ -n "$tmp_cfg" ]] && rm -f "$tmp_cfg"' EXIT
        tmp_cfg="$(mktemp "${VEC_CFG_DIR}/.vector.validate.XXXXXX.yaml")"
        render_config "$tmp_cfg"
        "$VEC_BIN" validate --no-environment "$tmp_cfg"
    )
}

start_vector_with_existing_config() {
    rotate_daemon_log
    log_info "启动 Vector (sink=${VLOGS_URL}, cfg=${VEC_CFG}, log_level=${VEC_LOG_LEVEL})..."
    VECTOR_LOG="${VEC_LOG_LEVEL}" nohup "$VEC_BIN" --config "$VEC_CFG" >> "$VEC_LOG_FILE" 2>&1 < /dev/null 9>&- &
    local pid=$!
    echo "$pid" > "$VEC_PID_FILE"

    if [[ "$VEC_API_ENABLED" == "true" ]]; then
        local i=0
        while [[ "$i" -lt "$VEC_START_TIMEOUT_SEC" ]]; do
            if ! kill -0 "$pid" 2>/dev/null; then
                log_error "Vector 启动失败，最近日志："
                tail -n 40 "$VEC_LOG_FILE" >&2 || true
                rm -f "$VEC_PID_FILE"
                return 1
            fi
            if curl -sf --noproxy '*' --connect-timeout 2 --max-time 5 "${VEC_API_HEALTH_URL}" >/dev/null 2>&1; then
                log_info "Vector 启动完成且 API 就绪 (PID: ${pid})"
                return 0
            fi
            sleep 1
            i=$((i + 1))
        done
        log_error "Vector 启动后 API 健康检查超时 (${VEC_START_TIMEOUT_SEC}s, ${VEC_API_HEALTH_URL})；进程仍在后台运行 (PID: ${pid})，日志: ${VEC_LOG_FILE}"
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

do_start() {
    [[ -x "$VEC_BIN" ]] || die "未找到 Vector 可执行文件: ${VEC_BIN}"

    local pid=""
    local pid_rc=0
    pid="$(get_vector_pid)" || pid_rc=$?
    if [[ "$pid_rc" -eq 2 ]]; then
        return 1
    fi
    if [[ "$pid_rc" -eq 0 && -n "$pid" ]]; then
        if [[ "$VEC_API_ENABLED" == "true" ]]; then
            if curl -sf --noproxy '*' --connect-timeout 2 --max-time 5 "${VEC_API_HEALTH_URL}" >/dev/null 2>&1; then
                log_warn "Vector 已在运行中且 API 健康 (PID: ${pid})"
                return 0
            fi
            log_error "Vector 进程存活 (PID: ${pid}) 但 API 健康检查未通过 (${VEC_API_HEALTH_URL})；请排查日志或先执行 stop 再 start"
            return 1
        fi
        log_warn "Vector 已在运行中 (PID: ${pid})"
        return 0
    fi

    # 先渲染至临时文件并校验通过后再原子覆盖正式 vector.yaml，防止损坏配置覆盖线上可用配置
    mkdir -p "$VEC_CFG_DIR"
    if ! (
        tmp_cfg=""
        trap '[[ -n "$tmp_cfg" ]] && rm -f "$tmp_cfg"' EXIT
        tmp_cfg="$(mktemp "${VEC_CFG_DIR}/.vector.start.XXXXXX.yaml")"
        render_config "$tmp_cfg"
        "$VEC_BIN" validate --no-environment "$tmp_cfg"
        chmod 600 "$tmp_cfg"
        mv -f "$tmp_cfg" "$VEC_CFG"
        trap - EXIT
    ); then
        log_error "Vector 配置校验失败，已中止启动并保留原配置: ${VEC_CFG}"
        return 1
    fi

    start_vector_with_existing_config
}

do_stop() {
    local -a pids=()
    mapfile -t pids < <(list_vector_pids)
    if [[ ${#pids[@]} -eq 0 ]]; then
        rm -f "$VEC_PID_FILE"
        log_info "Vector 未运行"
        return 0
    fi
    if [[ ${#pids[@]} -gt 1 ]]; then
        log_warn "检测到多个 Vector 实例 (${pids[*]})，将逐一全部停止"
    fi

    local p
    for p in "${pids[@]}"; do
        log_info "停止 Vector (PID: ${p})..."
        kill -TERM "$p" 2>/dev/null || true
    done

    local i=0
    local -a alive=()
    while [[ "$i" -lt 15 ]]; do
        alive=()
        for p in "${pids[@]}"; do
            if kill -0 "$p" 2>/dev/null; then
                alive+=("$p")
            fi
        done
        if [[ ${#alive[@]} -eq 0 ]]; then
            rm -f "$VEC_PID_FILE"
            log_info "Vector 已停止（不影响游戏服运行）"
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
            rm -f "$VEC_PID_FILE"
            log_warn "Vector 超时后已强制停止"
            return 0
        fi
        alive=("${still_alive[@]}")
        sleep 1
        j=$((j + 1))
    done
    log_error "Vector 强制停止失败，仍有进程存活 (PIDs: ${alive[*]})"
    return 1
}

_restore_vector_restart_traps() {
    if [[ "${_GAME_OPS_LOCK_TRAP_INSTALLED:-0}" == "1" ]]; then
        trap _cleanup_fallback_locks EXIT
        trap 'exit 130' INT
        trap 'exit 143' TERM
    else
        trap - EXIT INT TERM
    fi
}

_cleanup_vector_restart() {
    local rc=$?
    [[ -n "${_VEC_RESTART_BACKUP_CFG:-}" ]] && rm -f "$_VEC_RESTART_BACKUP_CFG"
    _VEC_RESTART_BACKUP_CFG=""
    if [[ "${_GAME_OPS_LOCK_TRAP_INSTALLED:-0}" == "1" ]]; then
        if [[ "$rc" -eq 0 ]]; then
            _cleanup_fallback_locks || true
        else
            (exit "$rc") || _cleanup_fallback_locks || true
        fi
    fi
    return "$rc"
}

do_restart() {
    do_validate || return 1
    local backup_cfg=""
    _VEC_RESTART_BACKUP_CFG=""
    trap '_cleanup_vector_restart' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM

    if [[ -f "$VEC_CFG" ]]; then
        mkdir -p "$VEC_CFG_DIR"
        backup_cfg="$(umask 077 && mktemp "${VEC_CFG_DIR}/.vector.backup.XXXXXX.yaml")"
        _VEC_RESTART_BACKUP_CFG="$backup_cfg"
        if ! (
            umask 077
            cat "$VEC_CFG" > "$backup_cfg"
            chmod 600 "$backup_cfg"
        ); then
            rm -f "$backup_cfg"
            _VEC_RESTART_BACKUP_CFG=""
            _restore_vector_restart_traps
            log_error "备份原 Vector 配置失败: ${VEC_CFG}"
            return 1
        fi
    fi

    if ! do_stop; then
        [[ -n "$backup_cfg" ]] && rm -f "$backup_cfg"
        _VEC_RESTART_BACKUP_CFG=""
        _restore_vector_restart_traps
        return 1
    fi

    if do_start; then
        [[ -n "$backup_cfg" ]] && rm -f "$backup_cfg"
        _VEC_RESTART_BACKUP_CFG=""
        _restore_vector_restart_traps
        return 0
    fi

    # 新配置启动失败且当前无存活进程时，自动恢复备份配置并尝试拉起旧配置
    if [[ -n "$backup_cfg" && -f "$backup_cfg" ]]; then
        local -a running_after_fail=()
        mapfile -t running_after_fail < <(list_vector_pids)
        if [[ ${#running_after_fail[@]} -eq 0 ]]; then
            log_warn "新配置启动失败，正在回滚至上一个可用配置并尝试恢复 Vector..."
            chmod 600 "$backup_cfg"
            mv -f "$backup_cfg" "$VEC_CFG"
            _VEC_RESTART_BACKUP_CFG=""
            if start_vector_with_existing_config; then
                log_warn "已回滚并恢复旧配置运行，但本次 restart 仍返回失败以提醒排查新配置"
            else
                log_error "回滚旧配置后启动仍失败，请检查 ${VEC_LOG_FILE}"
            fi
        else
            local saved_backup="${VEC_CFG}.rollback.$(date +%Y%m%d%H%M%S)"
            chmod 600 "$backup_cfg"
            mv -f "$backup_cfg" "$saved_backup"
            _VEC_RESTART_BACKUP_CFG=""
            log_warn "Vector 进程仍在后台运行 (PIDs: ${running_after_fail[*]})，已将旧配置备份保留至: ${saved_backup}"
        fi
    fi
    _restore_vector_restart_traps
    return 1
}

do_status() {
    local pid=""
    local pid_rc=0
    pid="$(get_vector_pid)" || pid_rc=$?
    if [[ "$pid_rc" -eq 0 && -n "$pid" ]]; then
        log_info "Vector RUNNING (PID: ${pid}, Sink: ${VLOGS_URL})"
        return 0
    fi
    if [[ "$pid_rc" -eq 2 ]]; then
        return 2
    fi
    log_info "Vector STOPPED (Home: ${VEC_HOME})"
    return 1
}

curl_sink_health() {
    if [[ -n "${VICTORIALOGS_AUTH_USER:-}" && -n "${VICTORIALOGS_AUTH_PASS:-}" ]]; then
        local esc_cred
        esc_cred="$(curl_config_escape "${VICTORIALOGS_AUTH_USER}:${VICTORIALOGS_AUTH_PASS}")"
        printf 'user = "%s"\n' "$esc_cred" | curl -sf --noproxy '*' --connect-timeout 2 --max-time 5 -K - "${VLOGS_URL}/health" >/dev/null 2>&1
    elif [[ -n "${VICTORIALOGS_AUTH_TOKEN:-}" ]]; then
        local esc_token
        esc_token="$(curl_config_escape "${VICTORIALOGS_AUTH_TOKEN}")"
        printf 'header = "Authorization: Bearer %s"\n' "$esc_token" | curl -sf --noproxy '*' --connect-timeout 2 --max-time 5 -K - "${VLOGS_URL}/health" >/dev/null 2>&1
    else
        curl -sf --noproxy '*' --connect-timeout 2 --max-time 5 "${VLOGS_URL}/health" >/dev/null 2>&1
    fi
}

do_health() {
    local rc=0
    if ! do_status; then
        rc=1
    fi
    if [[ "$VEC_API_ENABLED" == "true" ]]; then
        if curl -sf --noproxy '*' --connect-timeout 2 --max-time 5 "${VEC_API_HEALTH_URL}" >/dev/null 2>&1; then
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
    start)
        acquire_service_lock "${LOCK_DIR}/vector.lock" 30 || exit 1
        do_start
        ;;
    stop)
        acquire_service_lock "${LOCK_DIR}/vector.lock" 30 || exit 1
        do_stop
        ;;
    restart)
        acquire_service_lock "${LOCK_DIR}/vector.lock" 30 || exit 1
        do_restart
        ;;
    status)   do_status ;;
    health)   do_health ;;
    validate) do_validate ;;
    logs)
        if [[ -f "$VEC_LOG_FILE" ]]; then
            tail -n "$LINES" "$VEC_LOG_FILE"
        else
            log_warn "日志文件不存在: ${VEC_LOG_FILE}"
        fi
        ;;
    *)        usage; exit 1 ;;
esac
