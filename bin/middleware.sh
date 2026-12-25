#!/usr/bin/env bash
# ==============================================================================
# game-ops Linux 中间件统一管理脚本
# 支持组件: mysql | redis | zookeeper(zk) | apollo | zkui | all
# 支持动作: start | stop | restart | status | doctor
#
# 用法:
#   middleware.sh <component> <action> [-e|--env <env>]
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
  middleware.sh <component> <action> [-e|--env <env>]

组件 (component):
  mysql | redis | zookeeper(zk) | apollo | zkui | all

操作 (action):
  start | stop | restart | status | doctor

示例:
  middleware.sh all status
  middleware.sh all start --env test
  middleware.sh redis restart
  middleware.sh all doctor
EOF
}

# ------------------------------ MySQL -----------------------------------------
mysql_action() {
    local action="$1"
    local script="${MYSQL_HOME}/${action}.sh"
    case "$action" in
        start|stop|status)
            [[ -x "$script" ]] || die "MySQL 控制脚本不存在或无执行权限: ${script}"
            "$script"
            ;;
        restart)
            mysql_action stop
            mysql_action start
            ;;
        doctor)
            log_info "[MySQL] 目录=${MYSQL_HOME}, 端口=${MYSQL_PORT}"
            [[ -x "${MYSQL_HOME}/bin/mysqld" ]] && log_info "  mysqld: OK" || log_warn "  mysqld 缺失或无执行权限"
            [[ -x "${MYSQL_HOME}/start.sh" ]] && log_info "  start.sh: OK" || log_warn "  start.sh 缺失或无执行权限"
            is_port_listening "${MYSQL_PORT}" && log_info "  端口 ${MYSQL_PORT}: LISTEN" || log_info "  端口 ${MYSQL_PORT}: 未监听"
            ;;
    esac
}

# ------------------------------ Redis -----------------------------------------
redis_pid_file() {
    printf '%s' "${REDIS_HOME}/run/redis_${REDIS_PORT}.pid"
}

redis_action() {
    local action="$1"
    local pid_file
    pid_file="$(redis_pid_file)"
    local conf="${REDIS_CONF:-${REDIS_HOME}/etc/redis.conf}"

    case "$action" in
        start)
            [[ -x "${REDIS_SERVER_BIN}" ]] || die "redis-server 缺失或无执行权限: ${REDIS_SERVER_BIN}（请先运行 init-host.sh）"
            [[ -f "$conf" ]] || die "Redis 配置文件不存在: ${conf}"
            ensure_dir "${REDIS_HOME}/run"
            ensure_dir "${REDIS_HOME}/data"
            ensure_dir "${LOG_BASE_DIR}/redis"

            if is_port_listening "${REDIS_PORT}"; then
                log_info "Redis 已在运行 (Port: ${REDIS_PORT})"
                return 0
            fi

            log_info "启动 Redis (${conf}, Port: ${REDIS_PORT})..."
            "${REDIS_SERVER_BIN}" "$conf" || die "Redis 进程启动失败，请检查二进制依赖与配置: ${conf}"

            local i
            for i in $(seq 1 20); do
                if is_port_listening "${REDIS_PORT}"; then
                    log_info "Redis 启动成功 (Port: ${REDIS_PORT})"
                    return 0
                fi
                sleep 0.5
            done
            die "Redis 启动超时，请查看日志: ${LOG_BASE_DIR}/redis/redis_${REDIS_PORT}.log"
            ;;
        stop)
            if ! is_port_listening "${REDIS_PORT}"; then
                log_info "Redis 未运行 (Port: ${REDIS_PORT})"
                rm -f "$pid_file"
                return 0
            fi

            log_info "正在停止 Redis (Port: ${REDIS_PORT})..."
            if [[ -x "${REDIS_BIN}" ]]; then
                if [[ -n "${REDIS_PASSWORD:-}" ]]; then
                    REDISCLI_AUTH="${REDIS_PASSWORD}" "${REDIS_BIN}" -h 127.0.0.1 -p "${REDIS_PORT}" SHUTDOWN NOSAVE >/dev/null 2>&1 || true
                else
                    "${REDIS_BIN}" -h 127.0.0.1 -p "${REDIS_PORT}" SHUTDOWN NOSAVE >/dev/null 2>&1 || true
                fi
            fi

            if [[ -f "$pid_file" ]]; then
                local pid
                pid="$(tr -dc '0-9' < "$pid_file" 2>/dev/null || true)"
                if [[ -n "$pid" ]] && is_pid_matching "$pid" "redis-server"; then
                    kill -TERM "$pid" 2>/dev/null || true
                elif [[ -n "$pid" ]]; then
                    log_warn "忽略不匹配的陈旧 Redis PID (${pid})，避免误杀无关进程"
                fi
            fi

            local i
            for i in $(seq 1 20); do
                if ! is_port_listening "${REDIS_PORT}"; then
                    rm -f "$pid_file"
                    log_info "Redis 已停止"
                    return 0
                fi
                sleep 0.5
            done
            log_warn "Redis 未在预期时间内退出，请手动检查端口 ${REDIS_PORT}"
            return 1
            ;;
        restart)
            redis_action stop
            redis_action start
            ;;
        status)
            if is_port_listening "${REDIS_PORT}"; then
                local pid="?"
                [[ -f "$pid_file" ]] && pid="$(tr -dc '0-9' < "$pid_file" 2>/dev/null || echo '?')"
                log_info "Redis RUNNING | PID=${pid} | Port=${REDIS_PORT}"
            else
                log_info "Redis STOPPED | Port=${REDIS_PORT}"
                return 3
            fi
            ;;
        doctor)
            log_info "[Redis] 目录=${REDIS_HOME}, 配置=${conf}, 端口=${REDIS_PORT}"
            [[ -x "${REDIS_SERVER_BIN}" ]] && log_info "  redis-server: OK" || log_warn "  redis-server 缺少执行权限 (+x)，请运行 init-host.sh"
            [[ -x "${REDIS_BIN}" ]] && log_info "  redis-cli: OK" || log_warn "  redis-cli 缺少执行权限 (+x)，请运行 init-host.sh"
            [[ -f "$conf" ]] && log_info "  配置文件: OK (${conf})" || log_warn "  配置文件不存在: ${conf}"
            is_port_listening "${REDIS_PORT}" && log_info "  端口 ${REDIS_PORT}: LISTEN" || log_info "  端口 ${REDIS_PORT}: 未监听"
            ;;
    esac
}

# ---------------------------- ZooKeeper ---------------------------------------
zk_action() {
    local action="$1"
    ensure_java || return 1

    local zk_port="${ZK_PORT:-2181}"
    local nodes="${ZK_NODES:-zookeeper1}"
    local node

    case "$action" in
        start)
            for node in $nodes; do
                local node_dir="${ZK_HOME}/${node}"
                local zk_sh="${node_dir}/bin/zkServer.sh"
                local cfg="${ZK_CONF:-${node_dir}/conf/zoo.cfg}"
                [[ -x "$zk_sh" ]] || die "zkServer.sh 缺失或无执行权限: ${zk_sh}（请运行 init-host.sh）"
                [[ -f "$cfg" ]] || die "ZooKeeper 配置文件不存在: ${cfg}"

                ensure_dir "${node_dir}/data"
                ensure_dir "${node_dir}/logs"
                ensure_dir "${LOG_BASE_DIR}/zookeeper"

                log_info "启动 ZooKeeper (${node}, cfg=${cfg})..."
                ZOO_LOG_DIR="${LOG_BASE_DIR}/zookeeper" "$zk_sh" start "$cfg"
            done
            ;;
        stop)
            for node in $nodes; do
                local node_dir="${ZK_HOME}/${node}"
                local zk_sh="${node_dir}/bin/zkServer.sh"
                local cfg="${ZK_CONF:-${node_dir}/conf/zoo.cfg}"
                [[ -x "$zk_sh" ]] || continue
                log_info "停止 ZooKeeper (${node})..."
                ZOO_LOG_DIR="${LOG_BASE_DIR}/zookeeper" "$zk_sh" stop "$cfg" || true
            done
            ;;
        restart)
            zk_action stop
            sleep 1
            zk_action start
            ;;
        status)
            local any_stopped=0
            for node in $nodes; do
                local node_dir="${ZK_HOME}/${node}"
                local zk_sh="${node_dir}/bin/zkServer.sh"
                local cfg="${ZK_CONF:-${node_dir}/conf/zoo.cfg}"
                if [[ -x "$zk_sh" ]]; then
                    if ZOO_LOG_DIR="${LOG_BASE_DIR}/zookeeper" "$zk_sh" status "$cfg" >/dev/null 2>&1; then
                        log_info "ZooKeeper (${node}) RUNNING | Port=${zk_port}"
                    else
                        log_info "ZooKeeper (${node}) STOPPED"
                        any_stopped=1
                    fi
                else
                    log_warn "ZooKeeper (${node}) 脚本无执行权限: ${zk_sh}"
                    any_stopped=1
                fi
            done
            return "$any_stopped"
            ;;
        doctor)
            log_info "[ZooKeeper] 模式=${ZK_MODE:-single}, 节点=${nodes}, 端口=${zk_port}"
            for node in $nodes; do
                local zk_sh="${ZK_HOME}/${node}/bin/zkServer.sh"
                local cfg="${ZK_CONF:-${ZK_HOME}/${node}/conf/zoo.cfg}"
                [[ -x "$zk_sh" ]] && log_info "  ${node}/bin/zkServer.sh: OK" || log_warn "  ${node}/bin/zkServer.sh 缺少执行权限"
                [[ -f "$cfg" ]] && log_info "  配置: OK (${cfg})" || log_warn "  配置不存在: ${cfg}"
            done
            is_port_listening "${zk_port}" && log_info "  端口 ${zk_port}: LISTEN" || log_info "  端口 ${zk_port}: 未监听"
            ;;
    esac
}

# ------------------------------ Apollo ----------------------------------------
apollo_service_meta() {
    case "$1" in
        configservice) printf '%s|%s|%s' "apollo-configservice.jar" "${APOLLO_CONFIG_PORT:-9888}" "apollo-configservice" ;;
        adminservice)  printf '%s|%s|%s' "apollo-adminservice.jar"  "${APOLLO_ADMIN_PORT:-9889}"  "apollo-adminservice" ;;
        portalservice) printf '%s|%s|%s' "apollo-portal.jar"        "${APOLLO_PORTAL_PORT:-8070}" "apollo-portal" ;;
        *) die "未知 Apollo 子服务: $1" ;;
    esac
}

apollo_start_one() {
    local sub="$1"
    local meta jar port name
    meta="$(apollo_service_meta "$sub")"
    IFS='|' read -r jar port name <<< "$meta"

    local svc_dir="${APOLLO_HOME}/${sub}"
    local log_dir="${LOG_BASE_DIR}/apollo"
    local pid_file="${log_dir}/${name}.pid"
    local out_log="${log_dir}/${name}.out.log"

    [[ -f "${svc_dir}/${jar}" ]] || die "未找到 Apollo JAR: ${svc_dir}/${jar}"
    ensure_dir "$log_dir"

    if is_port_listening "$port"; then
        local existing_pid
        existing_pid="$(find_java_pids "$jar" | head -n 1 || true)"
        if [[ -n "$existing_pid" ]]; then
            log_info "Apollo ${sub} 已在运行 (PID: ${existing_pid}, Port: ${port})"
            return 0
        fi
        log_error "Apollo ${sub} 启动失败: 端口 ${port} 已被无关进程占用 (PORT_CONFLICT)"
        return 1
    fi

    local java_opts=(
        "-Xms256m"
        "-Xmx512m"
        "-Dfile.encoding=UTF-8"
        "-Duser.timezone=Asia/Shanghai"
        "-Djava.security.egd=file:/dev/./urandom"
        "--add-opens=java.base/java.lang=ALL-UNNAMED"
        "--add-opens=java.base/java.util=ALL-UNNAMED"
        "-Dserver.port=${port}"
        "-Dspring.profiles.active=github"
        "-Dlogging.file.name=${log_dir}/${name}.log"
    )

    log_info "启动 Apollo ${sub} (Port: ${port})..."
    (
        cd "$svc_dir"
        nohup "${JAVA_HOME}/bin/java" "${java_opts[@]}" -jar "${jar}" >> "$out_log" 2>&1 < /dev/null &
        printf '%s\n' "$!" > "$pid_file"
    )

    local pid
    pid="$(cat "$pid_file")"
    local i
    for i in $(seq 1 90); do
        if ! kill -0 "$pid" 2>/dev/null; then
            log_error "Apollo ${sub} 启动失败，最近日志:"
            tail -n 30 "$out_log" >&2 || true
            rm -f "$pid_file"
            return 1
        fi
        if is_port_listening "$port"; then
            log_info "Apollo ${sub} 启动成功 (PID: ${pid}, Port: ${port})"
            return 0
        fi
        sleep 1
    done
    log_warn "Apollo ${sub} 等待端口 ${port} 超时 (PID: ${pid})，请检查 ${out_log}"
    return 1
}

apollo_stop_one() {
    local sub="$1"
    local meta jar port name
    meta="$(apollo_service_meta "$sub")"
    IFS='|' read -r jar port name <<< "$meta"

    local pid_file="${LOG_BASE_DIR}/apollo/${name}.pid"
    local pid=""
    if [[ -f "$pid_file" ]]; then
        pid="$(tr -dc '0-9' < "$pid_file" 2>/dev/null || true)"
    fi
    if [[ -z "$pid" ]] || ! is_pid_matching "$pid" "$jar"; then
        pid="$(find_java_pids "$jar" | head -n 1 || true)"
    fi

    if [[ -z "$pid" ]]; then
        log_info "Apollo ${sub} 未运行"
        rm -f "$pid_file"
        return 0
    fi

    log_info "停止 Apollo ${sub} (PID: ${pid})..."
    kill -TERM "$pid" 2>/dev/null || true
    local i
    for i in $(seq 1 30); do
        if ! kill -0 "$pid" 2>/dev/null; then
            rm -f "$pid_file"
            log_info "Apollo ${sub} 已停止"
            return 0
        fi
        sleep 1
    done
    log_warn "Apollo ${sub} (PID: ${pid}) 未在 30s 内停止"
    return 1
}

apollo_action() {
    local action="$1"
    ensure_java || return 1
    local services="${APOLLO_SERVICES:-configservice adminservice portalservice}"
    local sub

    case "$action" in
        start)
            for sub in $services; do
                apollo_start_one "$sub"
            done
            ;;
        stop)
            # 逆序停止
            local rev=""
            for sub in $services; do rev="${sub} ${rev}"; done
            for sub in $rev; do
                apollo_stop_one "$sub"
            done
            ;;
        restart)
            apollo_action stop
            apollo_action start
            ;;
        status)
            local any_stopped=0
            for sub in $services; do
                local meta jar port name
                meta="$(apollo_service_meta "$sub")"
                IFS='|' read -r jar port name <<< "$meta"
                if is_port_listening "$port"; then
                    local pid
                    pid="$(find_java_pids "$jar" | head -n 1 || true)"
                    if [[ -n "$pid" ]]; then
                        log_info "Apollo ${sub} RUNNING | PID=${pid} | Port=${port}"
                    else
                        log_error "Apollo ${sub} PORT_CONFLICT | Port=${port} 已被非 Apollo 进程占用"
                        any_stopped=1
                    fi
                else
                    log_info "Apollo ${sub} STOPPED | Port=${port}"
                    any_stopped=1
                fi
            done
            return "$any_stopped"
            ;;
        doctor)
            log_info "[Apollo] 目录=${APOLLO_HOME}, 子服务=${services}"
            for sub in $services; do
                local meta jar port name
                meta="$(apollo_service_meta "$sub")"
                IFS='|' read -r jar port name <<< "$meta"
                [[ -f "${APOLLO_HOME}/${sub}/${jar}" ]] && log_info "  ${sub}/${jar}: OK" || log_warn "  缺少 ${sub}/${jar}"
                is_port_listening "$port" && log_info "  端口 ${port}: LISTEN" || log_info "  端口 ${port}: 未监听"
            done
            ;;
    esac
}

# ------------------------------- ZKUI -----------------------------------------
zkui_action() {
    local action="$1"
    ensure_java || return 1

    local jar="zkui-2.0-SNAPSHOT-jar-with-dependencies.jar"
    local port="${ZKUI_PORT:-9990}"
    local log_dir="${LOG_BASE_DIR}/zkui"
    local pid_file="${log_dir}/zkui.pid"
    local out_log="${log_dir}/zkui.log"

    case "$action" in
        start)
            [[ -f "${ZKUI_HOME}/${jar}" ]] || die "未找到 ZKUI JAR: ${ZKUI_HOME}/${jar}"
            ensure_dir "$log_dir"
            if is_port_listening "$port"; then
                local existing_pid
                existing_pid="$(find_java_pids "$jar" | head -n 1 || true)"
                if [[ -n "$existing_pid" ]]; then
                    log_info "ZKUI 已在运行 (PID: ${existing_pid}, Port: ${port})"
                    return 0
                fi
                log_error "ZKUI 启动失败: 端口 ${port} 已被无关进程占用 (PORT_CONFLICT)"
                return 1
            fi
            log_info "启动 ZKUI (Port: ${port})..."
            (
                cd "$ZKUI_HOME"
                nohup "${JAVA_HOME}/bin/java" -Xms128m -Xmx256m -Djute.maxbuffer=16777216 -jar "$jar" >> "$out_log" 2>&1 < /dev/null &
                printf '%s\n' "$!" > "$pid_file"
            )
            local i
            local zpid
            zpid="$(cat "$pid_file" 2>/dev/null || true)"
            for i in $(seq 1 20); do
                if [[ -n "$zpid" ]] && ! kill -0 "$zpid" 2>/dev/null; then
                    rm -f "$pid_file"
                    log_error "ZKUI 启动失败（进程已退出），请查看日志: ${out_log}"
                    return 1
                fi
                if is_port_listening "$port"; then
                    log_info "ZKUI 启动成功 (PID: ${zpid}, Port: ${port})"
                    return 0
                fi
                sleep 1
            done
            log_warn "ZKUI 启动超时，请查看日志: ${out_log}"
            return 1
            ;;
        stop)
            local pid=""
            [[ -f "$pid_file" ]] && pid="$(tr -dc '0-9' < "$pid_file" 2>/dev/null || true)"
            if [[ -z "$pid" ]] || ! is_pid_matching "$pid" "$jar"; then
                pid="$(find_java_pids "$jar" | head -n 1 || true)"
            fi
            if [[ -z "$pid" ]]; then
                log_info "ZKUI 未运行"
                rm -f "$pid_file"
                return 0
            fi
            log_info "停止 ZKUI (PID: ${pid})..."
            kill -TERM "$pid" 2>/dev/null || true
            local wait_i=0
            while [[ "$wait_i" -lt 10 ]]; do
                if ! kill -0 "$pid" 2>/dev/null; then
                    break
                fi
                sleep 1
                wait_i=$((wait_i + 1))
            done
            if kill -0 "$pid" 2>/dev/null; then
                log_error "ZKUI (PID: ${pid}) 在 10s 内未退出，保留 PID 文件 ${pid_file}"
                return 1
            fi
            rm -f "$pid_file"
            log_info "ZKUI 已停止"
            ;;
        restart)
            zkui_action stop
            zkui_action start
            ;;
        status)
            if is_port_listening "$port"; then
                local pid
                pid="$(find_java_pids "$jar" | head -n 1 || true)"
                if [[ -n "$pid" ]]; then
                    log_info "ZKUI RUNNING | PID=${pid} | Port=${port}"
                else
                    log_error "ZKUI PORT_CONFLICT | Port=${port} 已被非 ZKUI 进程占用"
                    return 1
                fi
            else
                log_info "ZKUI STOPPED | Port=${port}"
                return 3
            fi
            ;;
        doctor)
            log_info "[ZKUI] 目录=${ZKUI_HOME}, 端口=${port}"
            [[ -f "${ZKUI_HOME}/${jar}" ]] && log_info "  JAR: OK" || log_warn "  缺少 ${jar}"
            is_port_listening "$port" && log_info "  端口 ${port}: LISTEN" || log_info "  端口 ${port}: 未监听"
            ;;
    esac
}

run_component() {
    local comp="$1"
    local action="$2"
    case "$comp" in
        mysql)        mysql_action "$action" ;;
        redis)        redis_action "$action" ;;
        zk|zookeeper) zk_action "$action" ;;
        apollo)       apollo_action "$action" ;;
        zkui)         zkui_action "$action" ;;
        *)            die "不支持的中间件组件: ${comp}" ;;
    esac
}

main() {
    if [[ $# -lt 2 ]]; then
        usage
        exit 1
    fi

    local component="$1"
    local action="$2"
    shift 2

    local env_name=""
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -e|--env)  [[ $# -ge 2 ]] || die "选项 $1 缺少参数值"; env_name="$2"; shift 2 ;;
            -h|--help) usage; exit 0 ;;
            *)         die "未知选项: $1" ;;
        esac
    done

    case "$action" in
        start|stop|restart|status|doctor) ;;
        *) die "不支持的动作: ${action}（允许: start|stop|restart|status|doctor）" ;;
    esac

    load_ops_config "" "$env_name"

    if [[ "$component" == "all" ]]; then
        local order=()
        if [[ "$action" == "stop" ]]; then
            order=(zkui apollo zookeeper redis mysql)
        else
            order=(mysql redis zookeeper apollo zkui)
        fi

        local failed=0
        local c
        for c in "${order[@]}"; do
            if ! run_component "$c" "$action"; then
                if [[ "$action" != "status" && "$action" != "doctor" ]]; then
                    failed=1
                fi
            fi
        done
        return "$failed"
    fi

    run_component "$component" "$action"
}

main "$@"
