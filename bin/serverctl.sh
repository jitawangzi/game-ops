#!/usr/bin/env bash
# ==============================================================================
# game-ops 统一游戏服生命周期管理脚本
# 替代旧版 game.sh / login.sh / common_server.sh / runWithServer.sh，补齐 CrossServer
#
# 用法:
#   serverctl.sh <gameserver|crossserver|loginserver|all> <start|startf|stop|restart|status|health|logs> [options]
#
# 选项:
#   -e, --env <env>       指定环境（默认读取 config/current_env 或 test）
#   -f, --force           stop 超时后强制 SIGKILL
#   -n, --lines <N>       logs 子命令查看行数（默认 100）
#   --follow              logs 子命令持续跟踪 (tail -f)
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
  serverctl.sh <service> <action> [options]

参数:
  service   gameserver(game) | crossserver(cross) | loginserver(login) | all
  action    start | startf | stop | restart | status | health | logs

选项:
  -e, --env <env>     指定环境名（默认读取 config/current_env 或 test）
  -f, --force         stop 优雅停服超时后发送 SIGKILL 强杀
  -n, --lines <N>     logs 默认输出行数（默认 100）
  --follow            logs 持续跟踪输出
  -h, --help          显示帮助

示例:
  serverctl.sh gameserver start
  serverctl.sh cross start --env test
  serverctl.sh all status
  serverctl.sh game logs -n 200 --follow
EOF
}

# 获取当前服务的唯一 PID（优先校验 PID 文件，回退扫描 /proc）
get_service_pid() {
    if [[ -f "$PID_FILE" ]]; then
        local file_pid
        file_pid="$(tr -dc '0-9' < "$PID_FILE" 2>/dev/null || true)"
        if [[ -n "$file_pid" ]] && is_pid_matching "$file_pid" "$MAIN_CLASS" "$APP_SERVER_ID"; then
            printf '%s\n' "$file_pid"
            return 0
        fi
    fi

    local pids=()
    mapfile -t pids < <(find_java_pids "$MAIN_CLASS" "$APP_SERVER_ID")
    if [[ ${#pids[@]} -eq 0 ]]; then
        return 1
    elif [[ ${#pids[@]} -gt 1 ]]; then
        log_error "${PROCESS_NAME} (${APP_SERVER_ID}) 发现多个运行实例: ${pids[*]}"
        return 2
    fi

    printf '%s\n' "${pids[0]}"
    return 0
}

# 组装 Java 启动命令数组（存入全局变量 JAVA_CMD_ARR）
build_java_cmd() {
    ensure_java || return 1

    JAVA_CMD_ARR=("${JAVA_HOME}/bin/java")

    # 堆与直接内存
    JAVA_CMD_ARR+=(
        "-Xms${JVM_XMS}"
        "-Xmx${JVM_XMX}"
        "-Xss${JVM_XSS}"
        "-XX:MaxDirectMemorySize=${JVM_MAX_DIRECT_MEM}"
        "-XX:HeapDumpPath=${SERVICE_LOG_DIR}/oom.hprof"
        "-Xlog:gc*,safepoint:${SERVICE_LOG_DIR}/gc/gc.log:time,uptime:filecount=20,filesize=50M"
    )

    # 共享基础参数（局部禁 glob，防止参数中的 * / ? 被当前目录文件展开）
    local opt
    local was_noglob=0
    [[ "$-" == *f* ]] && was_noglob=1
    set -f
    # shellcheck disable=SC2206
    local base_opts=(${JVM_BASE_OPTS})
    if [[ "$was_noglob" -eq 0 ]]; then set +f; fi
    for opt in "${base_opts[@]}"; do
        JAVA_CMD_ARR+=("$opt")
    done

    local _sc_run_mode="${SERVER_RUN_MODE:-}"
    local _sc_ops_env="${OPS_ENV:-}"
    local _sc_is_prod=0
    if [[ "${_sc_run_mode^^}" == "PRODUCTION" || "${IS_PRODUCTION:-0}" == "1" || "${_sc_ops_env,,}" == prod* ]]; then
        _sc_is_prod=1
    fi

    # 可选：远程调试 JDWP（生产默认拦截；默认仅监听本机回环）
    if [[ "${ENABLE_JDWP:-0}" == "1" && -n "${JDWP_PORT:-}" ]]; then
        if [[ "$_sc_is_prod" -eq 1 && "${ALLOW_PROD_DEBUG:-0}" != "1" ]]; then
            die "安全拦截：生产环境禁止开启 ENABLE_JDWP=1（如确需应急排查请显式设置 ALLOW_PROD_DEBUG=1 并限内网）"
        fi
        local _jdwp_host="${JDWP_BIND_HOST:-127.0.0.1}"
        JAVA_CMD_ARR+=("-agentlib:jdwp=transport=dt_socket,address=${_jdwp_host}:${JDWP_PORT},server=y,suspend=n")
    fi

    # 可选：JMX（生产默认拦截无鉴权/无SSL JMX）
    if [[ "${ENABLE_JMX:-0}" == "1" && -n "${JMX_PORT:-}" ]]; then
        if [[ "$_sc_is_prod" -eq 1 && "${ALLOW_PROD_DEBUG:-0}" != "1" ]]; then
            die "安全拦截：生产环境禁止开启无鉴权 JMX (ENABLE_JMX=1)"
        fi
        JAVA_CMD_ARR+=(
            "-Dcom.sun.management.jmxremote"
            "-Dcom.sun.management.jmxremote.port=${JMX_PORT}"
            "-Dcom.sun.management.jmxremote.rmi.port=${JMX_PORT}"
            "-Dcom.sun.management.jmxremote.authenticate=false"
            "-Dcom.sun.management.jmxremote.ssl=false"
        )
        if [[ -n "${JMX_HOSTNAME:-}" ]]; then
            JAVA_CMD_ARR+=("-Djava.rmi.server.hostname=${JMX_HOSTNAME}")
        fi
    fi

    # 可选：JProfiler（生产默认拦截；默认仅监听本机回环）
    if [[ "${ENABLE_JPROFILER:-0}" == "1" ]]; then
        if [[ "$_sc_is_prod" -eq 1 && "${ALLOW_PROD_DEBUG:-0}" != "1" ]]; then
            die "安全拦截：生产环境禁止开启 ENABLE_JPROFILER=1（如确需应急排查请显式设置 ALLOW_PROD_DEBUG=1 并限内网）"
        fi
        if [[ -f "${JPROFILER_SO:-}" ]]; then
            local _jprofiler_host="${JPROFILER_BIND_HOST:-127.0.0.1}"
            JAVA_CMD_ARR+=("-agentpath:${JPROFILER_SO}=port=${JPROFILER_PORT:-8013},nowait,address=${_jprofiler_host}")
        else
            log_warn "ENABLE_JPROFILER=1 但未找到 ${JPROFILER_SO:-<unset>}，已跳过"
        fi
    fi

    # 可选：热更新 Agent（绝不放入 lib/）
    if [[ "${ENABLE_HOTUPDATE_AGENT:-0}" == "1" ]]; then
        if [[ -f "${HOTUPDATE_AGENT_JAR:-}" ]]; then
            JAVA_CMD_ARR+=("-javaagent:${HOTUPDATE_AGENT_JAR}")
        else
            log_warn "ENABLE_HOTUPDATE_AGENT=1 但未找到 ${HOTUPDATE_AGENT_JAR:-<unset>}，已跳过"
        fi
    fi

    # 运行模式与网络绑定
    JAVA_CMD_ARR+=("-Dserver.run.mode=${SERVER_RUN_MODE}")
    JAVA_CMD_ARR+=("-DSEVER_PATH=.")
    JAVA_CMD_ARR+=("-DSEVER_PATH_CYLOG=./logs/cylog/${APP_SERVER_ID}")
    JAVA_CMD_ARR+=("-DLOG_NODE_ID=${APP_SERVER_ID}")
    JAVA_CMD_ARR+=("-DLOG_SERVICE=${SERVER_NAME}")
    JAVA_CMD_ARR+=("-DLOG_ENV=${OPS_ENV}")
    JAVA_CMD_ARR+=("-DSTRUCTURED_LOG_LEVEL=${STRUCTURED_LOG_LEVEL:-INFO}")
    if [[ -n "${DEFAULT_NETWORK_IP:-}" ]]; then
        JAVA_CMD_ARR+=("-DdefaultNetworkIp=${DEFAULT_NETWORK_IP}")
    fi

    # Apollo 配置
    JAVA_CMD_ARR+=(
        "-Dapp.id=${APOLLO_APP_ID}"
        "-Denv=${APOLLO_ENV}"
        "-Dapollo.cluster=${APOLLO_CLUSTER}"
        "-Dapollo.meta=${APOLLO_META}"
        "-Dapollo.configService=${APOLLO_META}"
    )
    if [[ "${APOLLO_ENV}" == "dev" ]]; then
        JAVA_CMD_ARR+=("-Ddev_meta=${APOLLO_META}")
    fi

    # GM 控制台鉴权（如有配置，通过环境变量传递给 Java 进程，避免在 ps / /proc/<pid>/cmdline 暴露明文 Token；
    # GmSecurityPolicy.getOpsToken() 原生优先读 gm.http.opsToken 并回退 GM_HTTP_OPS_TOKEN 环境变量）
    if [[ -n "${GM_HTTP_OPS_TOKEN:-}" ]]; then
        export GM_HTTP_OPS_TOKEN
    fi

    # 额外自定义参数（局部禁 glob，防止参数中的 * / ? 展开）
    if [[ -n "${EXTRA_JAVA_OPTS:-}" ]]; then
        local extra_noglob=0
        [[ "$-" == *f* ]] && extra_noglob=1
        set -f
        # shellcheck disable=SC2206
        local extra_opts=(${EXTRA_JAVA_OPTS})
        if [[ "$extra_noglob" -eq 0 ]]; then set +f; fi
        JAVA_CMD_ARR+=("${extra_opts[@]}")
    fi
    if [[ -n "${SERVICE_JAVA_OPTS:-}" ]]; then
        local srv_noglob=0
        [[ "$-" == *f* ]] && srv_noglob=1
        set -f
        # shellcheck disable=SC2206
        local srv_opts=(${SERVICE_JAVA_OPTS})
        if [[ "$srv_noglob" -eq 0 ]]; then set +f; fi
        JAVA_CMD_ARR+=("${srv_opts[@]}")
    fi

    # Classpath、主类、节点 ID
    JAVA_CMD_ARR+=("-cp" "${APP_CLASSPATH}" "${MAIN_CLASS}" "${APP_SERVER_ID}")
}

wait_for_service_ready() {
    local pid="$1"
    local log_start_line="$2"
    local timeout="${STARTUP_TIMEOUT_SEC:-60}"
    local elapsed=0

    while [[ "$elapsed" -lt "$timeout" ]]; do
        # 1. 快速检测进程是否提前退出（首秒仅校验 PID 存活，避免 nohup 尚未完成 execve 时的 cmdline 竞态）
        if [[ "$elapsed" -lt 2 ]]; then
            if ! kill -0 "$pid" 2>/dev/null; then
                log_error "${PROCESS_NAME} (PID: ${pid}) 启动过程中意外退出！最近日志："
                [[ -f "$STDOUT_LOG" ]] && tail -n 40 "$STDOUT_LOG" >&2 || true
                rm -f "$PID_FILE"
                return 1
            fi
        elif ! is_pid_matching "$pid" "$MAIN_CLASS" "$APP_SERVER_ID"; then
            log_error "${PROCESS_NAME} (PID: ${pid}) 启动过程中意外退出！最近日志："
            if [[ -f "$STDOUT_LOG" ]]; then
                tail -n 40 "$STDOUT_LOG" >&2 || true
            fi
            rm -f "$PID_FILE"
            return 1
        fi

        # 2. 检查启动日志关键字（只检查本次启动后新增内容；不带 -q 避免 pipefail 下 tail 触发 SIGPIPE 误判）
        local marker_hit=0
        if [[ -n "${STARTUP_LOG_MARKER:-}" && -f "$STDOUT_LOG" ]]; then
            if tail -n +"$((log_start_line + 1))" "$STDOUT_LOG" 2>/dev/null | grep -F -- "$STARTUP_LOG_MARKER" >/dev/null; then
                marker_hit=1
            fi
        fi

        # 3. 检查监听端口
        local port_ready=0
        if [[ -z "${SERVER_PORT:-}" ]]; then
            port_ready=1
        elif is_port_listening "$SERVER_PORT"; then
            port_ready=1
        fi

        # 判定就绪
        if [[ "$marker_hit" -eq 1 && "$port_ready" -eq 1 ]]; then
            log_info "${PROCESS_NAME} 启动完成 (PID: ${pid}${SERVER_PORT:+, Port: ${SERVER_PORT}})"
            return 0
        fi

        # 若端口已监听但 log4j2 将启动标记写到了独立日志文件而非 stdout，稳定 3 秒后也视作就绪
        if [[ -n "${SERVER_PORT:-}" && "$port_ready" -eq 1 && "$elapsed" -ge 3 ]]; then
            sleep 2
            if is_pid_matching "$pid" "$MAIN_CLASS" "$APP_SERVER_ID" && is_port_listening "$SERVER_PORT"; then
                log_info "${PROCESS_NAME} 端口 ${SERVER_PORT} 已监听且进程稳定 (PID: ${pid})"
                return 0
            fi
        fi

        # 无外部端口服务（如 CrossServer）：若 12 秒内稳定运行且无 FATAL/Exception 退出，给出提示并返回
        if [[ -z "${SERVER_PORT:-}" && "$elapsed" -ge 12 ]]; then
            log_info "${PROCESS_NAME} 进程已稳定运行 ${elapsed}s (PID: ${pid}，无对外端口，请结合 ZK/日志核验集群注册)"
            return 0
        fi

        sleep 1
        elapsed=$((elapsed + 1))
    done

    log_error "${PROCESS_NAME} 启动超时 (${timeout}s)，PID: ${pid}。请检查日志: ${STDOUT_LOG}"
    return 1
}

format_redacted_java_cmd() {
    local redacted=()
    local arg
    local was_nocasematch=0
    shopt -q nocasematch && was_nocasematch=1
    shopt -s nocasematch
    for arg in "${JAVA_CMD_ARR[@]}"; do
        if [[ "$arg" =~ ^(-D[^=]*(token|password|passwd|pwd|passphrase|secret|api[-_]?key|access[-_]?key|credential)=).+ ]]; then
            redacted+=("${BASH_REMATCH[1]}***")
        else
            redacted+=("$arg")
        fi
    done
    if [[ "$was_nocasematch" -eq 0 ]]; then
        shopt -u nocasematch
    fi
    printf '%s' "${redacted[*]}"
}

do_start() {
    local mode="${1:-background}"

    [[ -d "$GAME_DIR" ]] || die "服务目录不存在: ${GAME_DIR}（请先执行 deploy 或 init-host.sh）"
    check_disk_space "$GAME_DIR" "${MIN_FREE_DISK_GB:-2}" || return 1

    local existing_pid="" rc=0
    existing_pid="$(get_service_pid)" || rc=$?
    if [[ "$rc" -eq 0 ]]; then
        log_warn "${PROCESS_NAME} (${APP_SERVER_ID}) 已在运行中 (PID: ${existing_pid})"
        return 0
    elif [[ "$rc" -eq 2 ]]; then
        return 1
    fi

    # 检查端口是否被其他进程占用
    if [[ -n "${SERVER_PORT:-}" ]] && is_port_listening "$SERVER_PORT"; then
        die "端口 ${SERVER_PORT} 已被其他进程占用，无法启动 ${PROCESS_NAME}"
    fi

    ensure_dir "${SERVICE_LOG_DIR}"
    ensure_dir "${SERVICE_LOG_DIR}/gc"

    build_java_cmd || return 1

    cd "$GAME_DIR" || die "无法进入目录: ${GAME_DIR}"

    if [[ "$mode" == "foreground" ]]; then
        log_info "前台启动 ${PROCESS_NAME} (${APP_SERVER_ID})，按 Ctrl+C 停止..."
        log_debug "执行命令: $(format_redacted_java_cmd)"
        exec "${JAVA_CMD_ARR[@]}" 9>&-
    fi

    local log_start_line=0
    if [[ -f "$STDOUT_LOG" ]]; then
        log_start_line="$(wc -l < "$STDOUT_LOG" 2>/dev/null || echo 0)"
    fi

    log_info "后台启动 ${PROCESS_NAME} (${APP_SERVER_ID}, env=${OPS_ENV}, mode=${SERVER_RUN_MODE})..."
    log_debug "执行命令: $(format_redacted_java_cmd)"

    nohup "${JAVA_CMD_ARR[@]}" >> "$STDOUT_LOG" 2>&1 < /dev/null 9>&- &
    local pid=$!
    printf '%s\n' "$pid" > "$PID_FILE"

    wait_for_service_ready "$pid" "$log_start_line"
}

do_stop() {
    local force="${1:-0}"

    local pid="" rc=0
    pid="$(get_service_pid)" || rc=$?
    if [[ "$rc" -eq 1 ]]; then
        log_info "${PROCESS_NAME} (${APP_SERVER_ID}) 未运行"
        rm -f "$PID_FILE"
        return 0
    elif [[ "$rc" -ne 0 ]]; then
        return 1
    fi

    log_info "正在优雅停止 ${PROCESS_NAME} (PID: ${pid})..."
    kill -TERM "$pid" 2>/dev/null || true

    local timeout="${SHUTDOWN_TIMEOUT_SEC:-60}"
    local elapsed=0
    while [[ "$elapsed" -lt "$timeout" ]]; do
        if ! is_pid_matching "$pid" "$MAIN_CLASS" "$APP_SERVER_ID"; then
            log_info "${PROCESS_NAME} 已停止 (耗时 ${elapsed}s)"
            rm -f "$PID_FILE"
            return 0
        fi
        sleep 1
        elapsed=$((elapsed + 1))
    done

    if [[ "$force" == "1" ]]; then
        log_warn "${PROCESS_NAME} (PID: ${pid}) 优雅停服超时 (${timeout}s)，执行 SIGKILL 强杀..."
        kill -KILL "$pid" 2>/dev/null || true
        sleep 2
        if ! is_pid_matching "$pid" "$MAIN_CLASS" "$APP_SERVER_ID"; then
            rm -f "$PID_FILE"
            log_warn "${PROCESS_NAME} 已被强制终止"
            return 0
        fi
    fi

    log_error "${PROCESS_NAME} (PID: ${pid}) 在 ${timeout}s 内未能停止，请手动排查线程/存库状态（或使用 --force）"
    return 1
}

do_status() {
    local pid="" rc=0
    pid="$(get_service_pid)" || rc=$?
    if [[ "$rc" -eq 0 ]]; then
        local port_info="N/A"
        if [[ -n "${SERVER_PORT:-}" ]]; then
            if is_port_listening "$SERVER_PORT"; then
                port_info="${SERVER_PORT}(LISTEN)"
            else
                port_info="${SERVER_PORT}(NOT_LISTENING)"
            fi
        fi
        log_info "${PROCESS_NAME} (${APP_SERVER_ID}) RUNNING | PID=${pid} | Port=${port_info} | Dir=${GAME_DIR}"
        ps -p "$pid" -o pid,ppid,user,%cpu,%mem,rss,stat,lstart,etime --no-headers 2>/dev/null || true
        return 0
    elif [[ "$rc" -eq 1 ]]; then
        log_info "${PROCESS_NAME} (${APP_SERVER_ID}) STOPPED | Dir=${GAME_DIR}"
        return 3
    else
        return 1
    fi
}

do_health() {
    local pid="" rc=0
    pid="$(get_service_pid)" || rc=$?
    if [[ "$rc" -eq 2 ]]; then
        log_error "${PROCESS_NAME} 健康检查失败: 检测到多个运行实例"
        return 1
    elif [[ "$rc" -ne 0 ]]; then
        log_error "${PROCESS_NAME} 健康检查失败: 进程未运行"
        return 1
    fi

    if [[ -n "${SERVER_PORT:-}" ]] && ! is_port_listening "$SERVER_PORT"; then
        log_error "${PROCESS_NAME} 健康检查失败: 进程存活 (PID: ${pid}) 但端口 ${SERVER_PORT} 未监听"
        return 1
    fi

    local _gm_run_mode="${SERVER_RUN_MODE:-}"
    local _gm_ops_env="${OPS_ENV:-}"
    if [[ "${SERVER_NAME}" == "gameserver" && -n "${GM_HTTP_PORT:-}" && "${_gm_run_mode^^}" != "PRODUCTION" && "${IS_PRODUCTION:-0}" != "1" && "${_gm_ops_env,,}" != prod* ]]; then
        if is_port_listening "$GM_HTTP_PORT"; then
            log_info "${PROCESS_NAME} GM 控制台端口 ${GM_HTTP_PORT} 正常监听"
        else
            log_warn "${PROCESS_NAME} GM 控制台端口 ${GM_HTTP_PORT} 未监听（若已关闭可忽略）"
        fi
    fi

    log_info "${PROCESS_NAME} (${APP_SERVER_ID}) 健康检查通过 (PID: ${pid}${SERVER_PORT:+, Port: ${SERVER_PORT}})"
    return 0
}

do_logs() {
    local lines="${1:-100}"
    local follow="${2:-0}"

    [[ -f "$STDOUT_LOG" ]] || die "日志文件不存在: ${STDOUT_LOG}"
    if [[ "$follow" == "1" ]]; then
        tail -n "$lines" -f "$STDOUT_LOG"
    else
        tail -n "$lines" "$STDOUT_LOG"
    fi
}

run_single_service() {
    local svc="$1"
    local action="$2"
    local env_name="$3"
    local force="$4"
    local lines="$5"
    local follow="$6"

    # 重置服务级变量，支持 all 连续执行
    unset SERVER_NAME PROCESS_NAME MAIN_CLASS APOLLO_APP_ID APP_SERVER_ID \
          SERVER_PORT GM_HTTP_PORT JDWP_PORT JMX_PORT PACKAGE_NAME CLEAN_DIRS \
          GAME_DIR BACKUP_DIR PACKAGE_DIR SQL_DIR SERVICE_LOG_DIR PID_FILE STDOUT_LOG LOCK_FILE \
          SERVICE_JAVA_OPTS SERVICE_DB_NAME SERVICE_DB_HOST SERVICE_DB_PORT \
          STARTUP_LOG_MARKER SERVER_STDOUT_LOG APP_CLASSPATH STARTUP_TIMEOUT_SEC SHUTDOWN_TIMEOUT_SEC \
          GM_HTTP_OPS_TOKEN STRUCTURED_LOG_LEVEL

    load_ops_config "$svc" "$env_name"

    case "$action" in
        start|startf|stop|restart)
            (
                if [[ "${GAME_OPS_LOCK_HELD:-0}" != "1" ]]; then
                    acquire_service_lock "$LOCK_FILE" 30 || exit 1
                fi
                case "$action" in
                    start)   do_start "background" ;;
                    startf)  do_start "foreground" ;;
                    stop)    do_stop "$force" ;;
                    restart) do_stop "$force" && do_start "background" ;;
                esac
            )
            ;;
        status)  do_status ;;
        health)  do_health ;;
        logs)    do_logs "$lines" "$follow" ;;
        *)       die "不支持的操作: ${action}（允许: start|startf|stop|restart|status|health|logs）" ;;
    esac
}

main() {
    if [[ $# -lt 2 ]]; then
        usage
        exit 1
    fi

    local raw_service="$1"
    local action="$2"
    shift 2

    local env_name=""
    local force="0"
    local lines="100"
    local follow="0"

    while [[ $# -gt 0 ]]; do
        case "$1" in
            -e|--env)    [[ $# -ge 2 ]] || die "选项 $1 缺少参数值"; env_name="$2"; shift 2 ;;
            -f|--force)  force="1"; shift ;;
            -n|--lines)
                [[ $# -ge 2 ]] || die "选项 $1 缺少参数值"
                [[ "$2" =~ ^[0-9]+$ ]] && (( 10#$2 >= 1 )) || die "选项 $1 需要正整数参数，收到: $2"
                lines="$((10#$2))"
                shift 2
                ;;
            --follow)    follow="1"; shift ;;
            -h|--help)   usage; exit 0 ;;
            *)           die "未知选项: $1" ;;
        esac
    done

    local service
    service="$(normalize_service_name "$raw_service")"

    if [[ "$service" == "all" ]]; then
        [[ "$action" == "startf" || "$action" == "logs" ]] && die "all 不支持 ${action} 操作，请指定具体服务"
        local order=()
        if [[ "$action" == "stop" ]]; then
            # 停服顺序: 先停玩家接入 Game -> 再停跨服 Cross -> 最后停登录 Login
            order=(gameserver crossserver loginserver)
        else
            # 启动顺序: 先启 Login -> 再启 Cross -> 最后启 Game
            order=(loginserver crossserver gameserver)
        fi

        local failed=0
        local svc
        for svc in "${order[@]}"; do
            if ! ( run_single_service "$svc" "$action" "$env_name" "$force" "$lines" "$follow" ); then
                if [[ "$action" != "status" ]]; then
                    failed=1
                fi
            fi
        done
        return "$failed"
    fi

    run_single_service "$service" "$action" "$env_name" "$force" "$lines" "$follow"
}

main "$@"
