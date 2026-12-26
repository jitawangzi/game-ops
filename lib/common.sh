#!/usr/bin/env bash
# ==============================================================================
# game-ops 公共函数库
# @author shuyongqiang
# ==============================================================================

if [[ -n "${__GAME_OPS_COMMON_LOADED:-}" ]]; then
    return 0
fi
readonly __GAME_OPS_COMMON_LOADED=1

# 自动推导 game-ops 根目录（兼容 /server/ops 与软链 /server/bin）
resolve_ops_root() {
    local src="${BASH_SOURCE[0]}"
    while [[ -L "$src" ]]; do
        local dir
        dir="$(cd -P "$(dirname "$src")" && pwd)"
        src="$(readlink "$src")"
        [[ "$src" != /* ]] && src="$dir/$src"
    done
    cd -P "$(dirname "$src")/.." && pwd
}

OPS_ROOT="${OPS_ROOT:-$(resolve_ops_root)}"
export OPS_ROOT

# 终端颜色（仅在交互 TTY 启用，避免日志文件混入 ANSI 转义符）
if [[ -t 1 ]]; then
    readonly _CLR_RED='\033[0;31m'
    readonly _CLR_GREEN='\033[0;32m'
    readonly _CLR_YELLOW='\033[1;33m'
    readonly _CLR_BLUE='\033[0;34m'
    readonly _CLR_NC='\033[0m'
else
    readonly _CLR_RED=''
    readonly _CLR_GREEN=''
    readonly _CLR_YELLOW=''
    readonly _CLR_BLUE=''
    readonly _CLR_NC=''
fi

# 日志级别: 0=DEBUG 1=INFO 2=WARN 3=ERROR
OPS_LOG_LEVEL="${OPS_LOG_LEVEL:-1}"
OPS_LOG_FILE="${OPS_LOG_FILE:-}"

_log_emit() {
    local level_num="$1"
    local level_name="$2"
    local color="$3"
    shift 3
    local msg="$*"

    [[ "$level_num" -lt "$OPS_LOG_LEVEL" ]] && return 0

    local ts
    ts="$(date '+%Y-%m-%d %H:%M:%S')"
    local plain="[${ts}] [${level_name}] ${msg}"

    if [[ "$level_num" -ge 3 ]]; then
        printf '%b[%s] [%s] %s%b\n' "$color" "$ts" "$level_name" "$msg" "$_CLR_NC" >&2
    else
        printf '%b[%s] [%s] %s%b\n' "$color" "$ts" "$level_name" "$msg" "$_CLR_NC"
    fi

    if [[ -n "$OPS_LOG_FILE" ]]; then
        mkdir -p "$(dirname "$OPS_LOG_FILE")" 2>/dev/null || true
        printf '%s\n' "$plain" >> "$OPS_LOG_FILE" 2>/dev/null || true
    fi
}

log_debug() { _log_emit 0 "DEBUG" "$_CLR_BLUE"   "$@"; }
log_info()  { _log_emit 1 "INFO"  "$_CLR_GREEN"  "$@"; }
log_warn()  { _log_emit 2 "WARN"  "$_CLR_YELLOW" "$@"; }
log_error() { _log_emit 3 "ERROR" "$_CLR_RED"    "$@"; }

die() {
    log_error "$@"
    exit 1
}

has_cmd() {
    command -v "$1" >/dev/null 2>&1
}

require_cmd() {
    local cmd="$1"
    has_cmd "$cmd" || die "缺少必需命令: ${cmd}"
}

ensure_dir() {
    local dir="$1"
    if [[ ! -d "$dir" ]]; then
        mkdir -p "$dir" || die "无法创建目录: ${dir}"
    fi
}

# 检查磁盘剩余空间（单位 GB）
check_disk_space() {
    local path="${1:-/server}"
    local min_gb="${2:-2}"
    [[ -e "$path" ]] || path="/"

    local free_gb
    free_gb="$(df -BG --output=avail "$path" 2>/dev/null | tail -n 1 | tr -dc '0-9')"
    if [[ -z "$free_gb" ]]; then
        free_gb="$(df -Pk "$path" | awk 'NR==2 {print int($4/1024/1024)}')"
    fi

    if [[ -n "$free_gb" && "$free_gb" -lt "$min_gb" ]]; then
        log_error "磁盘空间不足: ${path} 可用 ${free_gb}G，最低要求 ${min_gb}G"
        return 1
    fi
    return 0
}

# 检查本地 TCP 端口是否处于监听状态（优先 ss，回退 netstat / python3）
is_port_listening() {
    local port="$1"
    parse_uint_bounded "$port" 1 65535 port || return 1

    if has_cmd ss; then
        ss -tlnH 2>/dev/null | awk -v p="$port" '$4 ~ ("(^|:)" p "$") { found=1 } END { exit !found }'
        return $?
    elif has_cmd netstat; then
        netstat -tln 2>/dev/null | awk -v p="$port" '$4 ~ ("(^|:)" p "$") { found=1 } END { exit !found }'
        return $?
    elif has_cmd python3; then
        python3 - "$port" <<'PY'
import socket, sys
port = int(sys.argv[1])
for host in ("127.0.0.1", "::1"):
    try:
        fam = socket.AF_INET6 if ":" in host else socket.AF_INET
        with socket.socket(fam, socket.SOCK_STREAM) as s:
            s.settimeout(0.5)
            if s.connect_ex((host, port)) == 0:
                sys.exit(0)
    except OSError:
        pass
sys.exit(1)
PY
        return $?
    fi
    log_warn "未找到 ss/netstat/python3，无法检测端口 ${port}"
    return 1
}

# 校验压缩包完整性
verify_archive() {
    local archive="$1"
    [[ -f "$archive" ]] || { log_error "归档文件不存在: ${archive}"; return 1; }
    [[ -s "$archive" ]] || { log_error "归档文件为空: ${archive}"; return 1; }

    case "$archive" in
        *.zip)
            if has_cmd unzip; then
                unzip -tq "$archive" >/dev/null 2>&1
            elif has_cmd python3; then
                python3 - "$archive" <<'PY'
import sys, zipfile
with zipfile.ZipFile(sys.argv[1], 'r') as zf:
    bad = zf.testzip()
    if bad is not None:
        sys.stderr.write(f"Corrupt entry: {bad}\n")
        sys.exit(1)
PY
            elif [[ -n "${JAVA_HOME:-}" && -x "${JAVA_HOME}/bin/jar" ]]; then
                "${JAVA_HOME}/bin/jar" tf "$archive" >/dev/null 2>&1
            else
                log_error "缺少 zip 校验工具 (unzip / python3 / jar)"
                return 1
            fi
            ;;
        *.tar.gz|*.tgz)
            tar -tzf "$archive" >/dev/null 2>&1
            ;;
        *)
            log_error "不支持的归档格式: ${archive}"
            return 1
            ;;
    esac
}

# 解压归档（支持 zip / tar.gz，且兼容无 unzip 的 Ubuntu/精简 Linux）
extract_archive() {
    local archive="$1"
    local target_dir="$2"

    ensure_dir "$target_dir"
    case "$archive" in
        *.zip)
            if has_cmd unzip; then
                unzip -oq "$archive" -d "$target_dir"
            elif has_cmd python3; then
                python3 - "$archive" "$target_dir" <<'PY'
import os, sys, zipfile
archive_path, target_dir = sys.argv[1], os.path.abspath(sys.argv[2])
with zipfile.ZipFile(archive_path, 'r') as zf:
    for member in zf.infolist():
        dest = os.path.abspath(os.path.join(target_dir, member.filename))
        if not (dest == target_dir or dest.startswith(target_dir + os.sep)):
            raise RuntimeError(f"ZipSlip blocked: {member.filename}")
    zf.extractall(target_dir)
PY
            elif [[ -n "${JAVA_HOME:-}" && -x "${JAVA_HOME}/bin/jar" ]]; then
                (cd "$target_dir" && "${JAVA_HOME}/bin/jar" xf "$archive")
            else
                log_error "缺少 zip 解压工具 (unzip / python3 / jar)"
                return 1
            fi
            ;;
        *.tar.gz|*.tgz)
            tar -xzf "$archive" -C "$target_dir"
            ;;
        *)
            log_error "不支持的归档格式: ${archive}"
            return 1
            ;;
    esac
}

# 检查指定 PID 是否存活且命令行匹配模式与可选节点 ID（防止 PID 复用或同机多节点误判）
is_pid_matching() {
    local pid="$1"
    local pattern="${2:-}"
    local app_arg="${3:-}"
    [[ "$pid" =~ ^[0-9]+$ ]] || return 1
    kill -0 "$pid" 2>/dev/null || return 1

    if [[ -n "$pattern" || -n "$app_arg" ]]; then
        local cmdline=""
        if [[ -r "/proc/${pid}/cmdline" ]]; then
            cmdline="$(tr '\0' ' ' < "/proc/${pid}/cmdline" 2>/dev/null || true)"
        elif command -v ps >/dev/null 2>&1; then
            cmdline="$(ps -ww -p "$pid" -o args= 2>/dev/null || true)"
        fi
        if [[ -z "$cmdline" ]]; then
            return 1
        fi
        if [[ -n "$pattern" && "$cmdline" != *"${pattern}"* ]]; then
            return 1
        fi
        if [[ -n "$app_arg" && " ${cmdline} " != *" ${app_arg} "* ]]; then
            return 1
        fi
    fi
    return 0
}

# 按主类与可选节点 ID 查找 Java 进程 PID（精确过滤 /proc/*/cmdline，校验 argv[0] 为 java）
find_java_pids() {
    local main_class="$1"
    local app_arg="${2:-}"
    local pid exe cmdline
    for proc_dir in /proc/[0-9]*; do
        pid="${proc_dir#/proc/}"
        [[ "$pid" == "$$" ]] && continue
        [[ -r "${proc_dir}/cmdline" ]] || continue
        exe=""
        IFS= read -r -d '' exe < "${proc_dir}/cmdline" 2>/dev/null || true
        [[ "${exe##*/}" == "java" ]] || continue
        cmdline="$(tr '\0' ' ' < "${proc_dir}/cmdline" 2>/dev/null || true)"
        [[ "$cmdline" == *"${main_class}"* ]] || continue
        if [[ -n "$app_arg" ]]; then
            # 边界匹配 serverId（避免 game_1 误匹配 game_10）
            [[ " ${cmdline} " == *" ${app_arg} "* ]] || continue
        fi
        printf '%s\n' "$pid"
    done
}

# 禁止配置值/凭据包含控制字符（防 YAML/curl/logrotate 配置注入）
assert_no_control_chars() {
    local name="$1"
    local val="$2"
    if [[ "$val" == *[[:cntrl:]]* ]]; then
        die "${name} 包含非法控制字符，已中止操作以防配置注入"
    fi
}

# 转义 ERE 正则元字符（供 pgrep -f 精确锚定使用）
regex_escape() {
    printf '%s' "$1" | sed 's/[][\.^$*+?(){}|]/\\&/g'
}

# YAML / curl -K 双引号字符串转义（反斜杠与双引号）
yaml_escape() {
    local val="$1"
    val="${val//\\/\\\\}"
    val="${val//\"/\\\"}"
    printf '%s' "$val"
}

# Vector YAML 双引号字符串转义（额外将 $ 转义为 $$，避免运行时环境变量展开导致 401/凭据泄露）
vector_yaml_escape() {
    local val
    val="$(yaml_escape "$1")"
    val="${val//\$/\$\$}"
    printf '%s' "$val"
}

curl_config_escape() {
    yaml_escape "$1"
}

# 轻量兜底守护进程日志轮转（若系统已安装 logrotate 则交由 logrotate 接管）
rotate_daemon_log_file() {
    local log_file="$1"
    local max_bytes="${2:-52428800}"
    if [[ -f "/etc/logrotate.d/game-ops-logging" ]] && has_cmd logrotate && grep -Fq -- "$log_file" /etc/logrotate.d/game-ops-logging 2>/dev/null; then
        return 0
    fi
    if [[ -f "$log_file" ]]; then
        local size
        size="$(stat -c%s "$log_file" 2>/dev/null || wc -c < "$log_file" 2>/dev/null || echo 0)"
        if [[ "$size" -gt "$max_bytes" ]]; then
            [[ -f "${log_file}.2" ]] && mv -f "${log_file}.2" "${log_file}.3"
            [[ -f "${log_file}.1" ]] && mv -f "${log_file}.1" "${log_file}.2"
            mv -f "$log_file" "${log_file}.1"
        fi
    fi
}

_GAME_OPS_FALLBACK_LOCK_DIRS=()
_GAME_OPS_PREV_EXIT_TRAP=""
_GAME_OPS_LOCK_TRAP_INSTALLED="0"

_cleanup_fallback_locks() {
    local rc="${1:-$?}"
    local -a dirs=()
    if [[ ${#_GAME_OPS_FALLBACK_LOCK_DIRS[@]} -gt 0 ]]; then
        dirs=("${_GAME_OPS_FALLBACK_LOCK_DIRS[@]}")
    fi
    _GAME_OPS_FALLBACK_LOCK_DIRS=()
    if [[ ${#dirs[@]} -gt 0 ]]; then
        local d
        for d in "${dirs[@]}"; do
            if [[ -n "$d" ]]; then
                rm -f "${d}/pid" 2>/dev/null || true
                rmdir "$d" 2>/dev/null || true
            fi
        done
    fi
    local prev="${_GAME_OPS_PREV_EXIT_TRAP:-}"
    _GAME_OPS_PREV_EXIT_TRAP=""
    if [[ -n "$prev" ]]; then
        if [[ "$rc" -eq 0 ]]; then
            eval "$prev" || true
        else
            (exit "$rc") || eval "$prev" || true
        fi
    fi
    return "$rc"
}

# 获取文件锁（使用 flock，退出自动释放）
# 用法: acquire_service_lock "/server/log/locks/gameserver.lock" 30
acquire_service_lock() {
    local lock_file="$1"
    local timeout="${2:-30}"
    ensure_dir "$(dirname "$lock_file")"

    if has_cmd flock; then
        exec 9>>"$lock_file"
        if ! flock -w "$timeout" 9; then
            exec 9>&-
            log_error "获取锁超时 (${timeout}s): ${lock_file}（可能有另一个发布/启停任务正在执行）"
            return 1
        fi
        if has_cmd truncate; then
            truncate -s 0 /dev/fd/9 2>/dev/null || true
        fi
        printf '%s\n' "$$" >&9
        return 0
    fi

    # 回退到基于目录原子创建的锁（带 PID 陈旧锁检测与全局 trap 串联）
    local lock_dir="${lock_file}.d"
    local waited=0
    while ! mkdir "$lock_dir" 2>/dev/null; do
        if [[ -f "${lock_dir}/pid" ]]; then
            local holder_pid=""
            holder_pid="$(tr -dc '0-9' < "${lock_dir}/pid" 2>/dev/null || true)"
            if [[ -n "$holder_pid" && "$holder_pid" != "$$" ]]; then
                local is_dead=0
                if [[ -d "/proc" ]]; then
                    [[ ! -e "/proc/${holder_pid}" ]] && is_dead=1
                elif ! kill -0 "$holder_pid" 2>/dev/null; then
                    is_dead=1
                fi
                if [[ "$is_dead" -eq 1 ]]; then
                    local stale_dir="${lock_dir}.stale.$$"
                    if mv "$lock_dir" "$stale_dir" 2>/dev/null; then
                        log_warn "检测到陈旧回退锁 ${lock_dir} (holder PID=${holder_pid} 已退出)，正在原子清理..."
                        rm -rf -- "$stale_dir" 2>/dev/null || true
                    fi
                    continue
                fi
            fi
        elif [[ -d "$lock_dir" ]]; then
            local dir_mtime now_ts
            dir_mtime="$(stat -c %Y "$lock_dir" 2>/dev/null || echo 0)"
            now_ts="$(date +%s)"
            if [[ "$dir_mtime" =~ ^[0-9]+$ && "$dir_mtime" -gt 0 && $((now_ts - dir_mtime)) -ge 10 ]]; then
                local stale_dir="${lock_dir}.stale.$$"
                if mv "$lock_dir" "$stale_dir" 2>/dev/null; then
                    log_warn "检测到无 PID 的孤儿回退锁 ${lock_dir}（超 10s），正在原子清理..."
                    rm -rf -- "$stale_dir" 2>/dev/null || true
                fi
                continue
            fi
        fi
        waited=$((waited + 1))
        if [[ "$waited" -ge "$timeout" ]]; then
            log_error "获取锁超时 (${timeout}s): ${lock_dir}"
            return 1
        fi
        sleep 1
    done
    if ! printf '%s\n' "$$" > "${lock_dir}/pid" 2>/dev/null; then
        rmdir "$lock_dir" 2>/dev/null || true
        log_error "写入回退锁 PID 文件失败: ${lock_dir}/pid"
        return 1
    fi
    _GAME_OPS_FALLBACK_LOCK_DIRS+=("$lock_dir")
    if [[ "$_GAME_OPS_LOCK_TRAP_INSTALLED" != "1" ]]; then
        local existing_trap="" trap_decl=""
        trap_decl="$(trap -p EXIT || true)"
        if [[ -n "$trap_decl" ]]; then
            eval "set -- $trap_decl"
            existing_trap="${3:-}"
        fi
        if [[ -n "$existing_trap" && "$existing_trap" != "_cleanup_fallback_locks" ]]; then
            _GAME_OPS_PREV_EXIT_TRAP="$existing_trap"
        fi
        trap _cleanup_fallback_locks EXIT
        if [[ -z "$(trap -p INT || true)" ]]; then
            trap 'exit 130' INT
        fi
        if [[ -z "$(trap -p TERM || true)" ]]; then
            trap 'exit 143' TERM
        fi
        _GAME_OPS_LOCK_TRAP_INSTALLED="1"
    fi
    return 0
}

# 确保 Java 环境已就绪
ensure_java() {
    if [[ -n "${JAVA_ENV_SCRIPT:-}" && -f "${JAVA_ENV_SCRIPT}" ]]; then
        # shellcheck disable=SC1090
        source "${JAVA_ENV_SCRIPT}"
    fi

    if [[ -n "${JAVA_HOME:-}" && -x "${JAVA_HOME}/bin/java" ]]; then
        case ":${PATH}:" in
            *":${JAVA_HOME}/bin:"*) ;;
            *) export PATH="${JAVA_HOME}/bin:${PATH}" ;;
        esac
        return 0
    fi

    if has_cmd java; then
        local java_bin
        java_bin="$(readlink -f "$(command -v java)" 2>/dev/null || command -v java)"
        JAVA_HOME="$(dirname "$(dirname "$java_bin")")"
        export JAVA_HOME
        return 0
    fi

    log_error "未找到可用的 Java 环境（JAVA_HOME=${JAVA_HOME:-<unset>}）"
    return 1
}

# 转义 sed 替换串中的特殊字符（\、&、|），配合 s|...|...|g 使用
sed_escape() {
    local val="$1"
    val="${val//\\/\\\\}"
    val="${val//&/\\&}"
    val="${val//|/\\|}"
    printf '%s' "$val"
}

# 规范化绝对目录路径（去除多余尾斜杠并校验以 / 开头）
normalize_abs_dir() {
    local label="$1"
    local dir="$2"
    assert_no_control_chars "$label" "$dir"
    while [[ "$dir" != "/" && "$dir" == */ ]]; do
        dir="${dir%/}"
    done
    if [[ "$dir" != /* ]]; then
        die "${label} 必须为绝对路径，当前值: ${dir}"
    fi
    printf '%s' "$dir"
}

# 统一判定当前是否处于生产环境（去首尾空白 + 布尔/大小写归一化）
is_production_env() {
    local _is_prod="${IS_PRODUCTION:-0}"
    local _ops_env="${OPS_ENV:-}"
    local _run_mode="${SERVER_RUN_MODE:-}"
    _is_prod="${_is_prod#"${_is_prod%%[![:space:]]*}"}"
    _is_prod="${_is_prod%"${_is_prod##*[![:space:]]}"}"
    _ops_env="${_ops_env#"${_ops_env%%[![:space:]]*}"}"
    _ops_env="${_ops_env%"${_ops_env##*[![:space:]]}"}"
    _run_mode="${_run_mode#"${_run_mode%%[![:space:]]*}"}"
    _run_mode="${_run_mode%"${_run_mode##*[![:space:]]}"}"
    case "${_is_prod,,}" in
        1|true|yes) return 0 ;;
    esac
    if [[ "${_ops_env,,}" == prod* || "${_run_mode^^}" == "PRODUCTION" ]]; then
        return 0
    fi
    return 1
}

# 严格校验非负十进制整数并防止 Bash 64 位整数回绕与前导零八进制误解析
# 用法: parse_uint_bounded "$raw" "$min" "$max" [out_var]
parse_uint_bounded() {
    local _pub_raw="$1"
    local _pub_min="$2"
    local _pub_max="$3"
    local _pub_out="${4:-}"
    [[ "$_pub_raw" =~ ^[0-9]+$ ]] || return 1
    local _pub_stripped="${_pub_raw#"${_pub_raw%%[!0]*}"}"
    [[ -n "$_pub_stripped" ]] || _pub_stripped="0"
    local _pub_max_len="${#_pub_max}"
    if (( _pub_max_len > 18 )); then
        _pub_max_len=18
    fi
    if (( ${#_pub_stripped} > _pub_max_len )); then
        return 1
    fi
    if (( _pub_stripped < _pub_min || _pub_stripped > _pub_max )); then
        return 1
    fi
    if [[ -n "$_pub_out" ]]; then
        printf -v "$_pub_out" '%s' "$_pub_stripped"
    fi
    return 0
}

# 校验 IPv6 字面量（不含方括号，可带 %zone）
_is_valid_ipv6_literal() {
    local _v6_addr="$1"
    # 剥离可选 %zone
    if [[ "$_v6_addr" == *"%"* ]]; then
        local _v6_zone="${_v6_addr#*%}"
        _v6_addr="${_v6_addr%%\%*}"
        [[ "$_v6_zone" =~ ^[A-Za-z0-9._-]+$ ]] || return 1
    fi
    [[ "$_v6_addr" == *":"* ]] || return 1
    [[ "$_v6_addr" != *":::"* ]] || return 1
    # 最多允许一个 "::"
    local _v6_has_dc=0
    local _v6_left="" _v6_right=""
    if [[ "$_v6_addr" == *"::"* ]]; then
        _v6_has_dc=1
        _v6_left="${_v6_addr%%::*}"
        _v6_right="${_v6_addr#*::}"
        [[ "$_v6_right" != *"::"* ]] || return 1
    else
        _v6_left="$_v6_addr"
    fi
    # 禁止单冒号首尾（非 "::" 处）
    [[ "$_v6_left" != :* && "$_v6_left" != *: ]] || return 1
    [[ "$_v6_right" != :* && "$_v6_right" != *: ]] || return 1

    local -a _v6_parts=()
    local _v6_part="" _v6_groups=0 _v6_idx=0 _v6_last_idx=0
    if [[ -n "$_v6_left" ]]; then
        IFS=':' read -r -a _v6_parts <<< "$_v6_left"
        _v6_last_idx=$(( ${#_v6_parts[@]} - 1 ))
        for _v6_idx in "${!_v6_parts[@]}"; do
            _v6_part="${_v6_parts[$_v6_idx]}"
            if (( _v6_has_dc == 0 && _v6_idx == _v6_last_idx )) && [[ "$_v6_part" == *"."* ]]; then
                [[ "$_v6_part" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]] || return 1
                local _v6_o
                for _v6_o in "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}" "${BASH_REMATCH[3]}" "${BASH_REMATCH[4]}"; do
                    parse_uint_bounded "$_v6_o" 0 255 || return 1
                done
                (( _v6_groups += 2 ))
            elif [[ "$_v6_part" =~ ^[0-9A-Fa-f]{1,4}$ ]]; then
                (( _v6_groups += 1 ))
            else
                return 1
            fi
        done
    fi
    if [[ -n "$_v6_right" ]]; then
        IFS=':' read -r -a _v6_parts <<< "$_v6_right"
        _v6_last_idx=$(( ${#_v6_parts[@]} - 1 ))
        for _v6_idx in "${!_v6_parts[@]}"; do
            _v6_part="${_v6_parts[$_v6_idx]}"
            if (( _v6_idx == _v6_last_idx )) && [[ "$_v6_part" == *"."* ]]; then
                [[ "$_v6_part" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]] || return 1
                local _v6_o
                for _v6_o in "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}" "${BASH_REMATCH[3]}" "${BASH_REMATCH[4]}"; do
                    parse_uint_bounded "$_v6_o" 0 255 || return 1
                done
                (( _v6_groups += 2 ))
            elif [[ "$_v6_part" =~ ^[0-9A-Fa-f]{1,4}$ ]]; then
                (( _v6_groups += 1 ))
            else
                return 1
            fi
        done
    fi
    if (( _v6_has_dc == 1 )); then
        (( _v6_groups < 8 )) || return 1
    else
        (( _v6_groups == 8 )) || return 1
    fi
    return 0
}

# 严格解析 host:port 或 [ipv6]:port（校验端口为 1..65535，防 64 位回绕与局部名遮蔽）
# 用法: parse_host_port "$ep" out_host out_port
parse_host_port() {
    local _php_ep="$1"
    local _php_host_var="$2"
    local _php_port_var="$3"
    local _php_host="" _php_port=""
    if [[ "$_php_ep" == "["* ]]; then
        if [[ "$_php_ep" =~ ^\[([0-9A-Fa-f:.]+(%[A-Za-z0-9._-]+)?)\]:([0-9]+)$ ]]; then
            _php_host="${BASH_REMATCH[1]}"
            _php_port="${BASH_REMATCH[3]}"
            _is_valid_ipv6_literal "$_php_host" || return 1
        else
            return 1
        fi
    elif [[ "$_php_ep" =~ ^([A-Za-z0-9][A-Za-z0-9._-]*):([0-9]+)$ ]]; then
        _php_host="${BASH_REMATCH[1]}"
        _php_port="${BASH_REMATCH[2]}"
    else
        return 1
    fi
    if ! parse_uint_bounded "$_php_port" 1 65535 _php_port; then
        return 1
    fi
    printf -v "$_php_host_var" '%s' "$_php_host"
    printf -v "$_php_port_var" '%s' "$_php_port"
    return 0
}
