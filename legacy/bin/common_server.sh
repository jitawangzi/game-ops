#!/bin/bash

# 检查Java环境
check_java() {
    if [ -z "$JAVA_HOME" ]; then
        log "ERROR" "JAVA_HOME is not set"
        return 1
    fi
    
    if ! check_command "java"; then
        log "ERROR" "Java command not found"
        return 1
    fi
    return 0
}

# 等待服务器启动完成
wait_for_startup() {
    local timeout=60  # 设置超时时间为60秒
    local count=0
    
    while [ $count -lt $timeout ]; do
        if check_startup_complete; then
            log "INFO" "Server startup completed successfully"
            return 0
        fi
        count=$((count + 1))
        sleep 1
    done
    
    log "ERROR" "Server startup timeout after ${timeout} seconds"
    return 1
}

# 执行启动前的检查
pre_start_check() {
    log "INFO" "Beginning to start ${ServerName} server..."

    # 检查Java环境
    check_java || return 1

    # 检查服务器是否已经运行
    if check_server_status; then
        log "WARN" "${ServerName} is already running with PID: $(cat $PID_FILE)"
        return 1
    fi

    # 确保日志目录存在
    ensure_dir "./logs"
    ensure_dir "./logs/gc"

    # 检查磁盘空间
    check_disk_space "." 10 || return 1

    return 0
}

# 构建Java命令
build_java_command() {
    echo "${JAVA_HOME}/bin/java ${DEBUG} ${JVM_ARGS} ${RUN_MODULE} \
        ${PROPERTY} ${APOLLO_ARGS} ${APP_CLASSPATH} ${JPROFILER} ${OTHER_ARGS} \
        ${MAIN_CLASS} ${APP_ARGS}"
}

# 统一的启动函数
start() {
    local mode=${1:-background}  # 默认后台启动
    
    # 执行启动前检查
    pre_start_check || return 1

    # 根据启动模式执行不同的启动命令
    case "$mode" in
        background)
            log "INFO" "Starting server in background mode"
            nohup $(build_java_command) > /dev/null 2> "$LOG_FILE" &
            
            local pid=$!
            echo $pid > "$PID_FILE"

            # 等待服务器启动完成
            if wait_for_startup; then
                log "INFO" "${ServerName} started successfully with PID: $pid"
                return 0
            else
                log "ERROR" "${ServerName} failed to start properly"
                return 1
            fi
            ;;
            
        foreground)
            log "INFO" "Starting server in foreground mode. Press Ctrl+C to stop."
            log "INFO" "Command output will be displayed directly in console."
            echo "----------------------------------------"
            $(build_java_command)
            ;;
            
        *)
            log "ERROR" "Invalid start mode: $mode"
            return 1
            ;;
    esac
}



# 停止服务器
stop() {
    log "INFO" "Stopping ${ServerName} server..."
    
    local pid
    if ! pid=$(get_server_pid); then
        case $? in
            1)
                log "INFO" "Server is not running"
                rm -f "$PID_FILE"
                return 0
                ;;
            2)
                log "ERROR" "Multiple server instances found"
                return 1
                ;;
        esac
    fi
    
    log "INFO" "Sending SIGTERM to PID: $pid"
    kill -15 "$pid"
    
    # 等待进程结束
    local timeout=60
    local count=0
    while [ $count -lt $timeout ]; do
        if ! check_server_status; then
            log "INFO" "${ServerName} stopped successfully"
            rm -f "$PID_FILE"
            return 0
        fi
        count=$((count + 1))
        sleep 1
    done
    
    # 如果进程仍然存在，警告并退出
    log "WARN" "${ServerName} did not stop gracefully after ${timeout} seconds"
    log "WARN" "Process is still running with PID: $pid"
    log "WARN" "Please check the process manually"
    return 1
}

# 重启服务器
restart() {
    log "INFO" "Restarting ${ServerName}..."
    
    # 先停止服务器
    if ! stop; then
        log "ERROR" "Failed to stop server, restart aborted"
        return 1
    fi
    
    # 检查服务器是否确实停止
    if check_server_status; then
        log "ERROR" "Server is still running, restart aborted"
        return 1
    fi
    
    # 启动服务器
    start
}


# 查看状态
status() {
    local pid
    if pid=$(get_server_pid); then
        log "INFO" "${ServerName} is running with PID: $pid"
        
        # 使用更可靠的方式显示进程信息
        if kill -0 $pid 2>/dev/null; then
            # 显示进程的详细信息
            ps -p "$pid" -o pid,ppid,user,%cpu,%mem,vsz,rss,stat,start,time,command
        fi
    else
        case $? in
            1)
                log "INFO" "${ServerName} is not running"
                ;;
            2)
                log "ERROR" "Multiple server instances found"
                ;;
        esac
    fi
}


# 帮助信息
help() {
    echo "Usage: $0 {start|stop|restart|status|help}"
    echo
    echo "Commands:"
    echo "  start   - Start the ${ServerName}"
    echo "  stop    - Stop the ${ServerName}"
    echo "  restart - Restart the ${ServerName}"
    echo "  status  - Show the current status of ${ServerName}"
    echo "  help    - Show this help message"
}

# 主程序入口
case "$1" in
    start)
        start "background"
        ;;
    startf)
        start "foreground"
        ;;
    stop)
        stop
        ;;
    restart)
        restart
        ;;
    status)
        status
        ;;
    help|*)
        echo "Usage: $0 {start|startf|stop|restart|status|help}"
        echo
        echo "Commands:"
        echo "  start   - Start the ${ServerName} in background"
        echo "  startf  - Start the ${ServerName} in foreground"
        echo "  stop    - Stop the ${ServerName}"
        echo "  restart - Restart the ${ServerName}"
        echo "  status  - Show the current status of ${ServerName}"
        echo "  help    - Show this help message"
        ;;
esac

exit $?
