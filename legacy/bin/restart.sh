#!/bin/bash

# 加载并初始化配置
source "/server/bin/load_config.sh" || exit 1

BACKUP_SCRIPT="${BIN_DIR}/backup.sh"
DB_SQL_SH="/${BIN_DIR}/execute_sql.sh"  # 
# 输出日志函数
log() {
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] $1"
}

# 检查Java进程函数
check_server_process() {
    is_process_running "$ServerName" "$APP_ARGS"
    return $?
}

# 检查端口是否在监听
check_port_listening() {
    if [ -n "$SERVER_PORT" ]; then
        netstat -tln | grep -q ":${SERVER_PORT}"
        return $?
    fi
    return 0  # 如果没有配置端口，直接返回成功
}

# 等待进程启动的函数
wait_for_startup() {
    local timeout=30      # 总超时时间（秒）
    local interval=2      # 检查间隔（秒）
    local elapsed=0       # 已经等待的时间

    while [ $elapsed -lt $timeout ]; do
        if check_server_process; then
            # 如果配置了端口，检查端口
            if ! check_port_listening; then
                log "等待端口 ${SERVER_PORT} 监听..."
                sleep $interval
                elapsed=$((elapsed + interval))
                continue
            fi
            
            # 检查启动成功标志
            if check_startup_complete; then
                log "服务器已成功启动"
                return 0
            fi
        else
            log "等待服务器进程启动..."
            sleep $interval
            elapsed=$((elapsed + interval))
            continue
        fi
        
        sleep $interval
        elapsed=$((elapsed + interval))
        log "等待服务器初始化完成... ($elapsed 秒)"
    done

    log "错误: 服务器启动超时（${timeout}秒）"
    return 1
}

# 等待进程关闭的函数
wait_for_shutdown() {
    local timeout=60  # 最大等待时间（秒）
    local interval=2  # 检查间隔（秒）
    local elapsed=0   # 已经等待的时间

    while [ $elapsed -lt $timeout ]; do
        if ! check_server_process; then
            log "服务器已成功关闭"
            return 0
        fi
        sleep $interval
        elapsed=$((elapsed + interval))
        log "等待服务器关闭... ($elapsed 秒)"
    done

    log "错误: 服务器关闭超时（${timeout}秒）"
    return 1
}


# 1. 执行备份脚本
log "开始执行备份..."
if [ -f "$BACKUP_SCRIPT" ]; then
    sh "$BACKUP_SCRIPT"
else
    log "警告: 备份脚本不存在: $BACKUP_SCRIPT"
    exit 1
fi

# 2. 检查game.zip修改时间
if [ -f "$GAME_DIR/$GAME_PACKAGE" ]; then
    file_time=$(stat -c %Y "$GAME_DIR/$GAME_PACKAGE")
    current_time=$(date +%s)
    time_diff=$((current_time - file_time))
    
    if [ $time_diff -gt 3600 ]; then
        log "警告: $GAME_PACKAGE 文件已超过1小时未更新，确认是否是最新的包！！！！！！！！！！！！！！！！！！！"
    fi
else
    log "错误: $GAME_PACKAGE 文件不存在"
    exit 1
fi

# 3. 进入程序运行目录
cd "$GAME_DIR" || {
    log "错误: 无法进入目录 $GAME_DIR"
    exit 1
}

# 4. 关闭服务器
log "开始关闭服务器..."
echo "$STOP_CMD"
$STOP_CMD

# 5. 等待服务器关闭
if ! wait_for_shutdown; then
    log "错误: 服务器未能在规定时间内关闭"
    exit 1
fi

# 6. 更新代码
log "开始更新代码..."
log "删除旧的程序目录..."
rm -rf $DELETE_DIRS

log "开始解压新代码..."
unzip -oq "$GAME_PACKAGE"
if [ $? -ne 0 ]; then
    log "错误: 解压失败"
    exit 1
fi

# 7. 执行数据库更新
log "检查并执行数据库更新..."
if ! sh "$DB_SQL_SH"; then
    log "错误: 数据库更新失败，终止重启"
    exit 1
fi

# 8. 启动服务器
log "开始启动服务器..."
$START_CMD

# 9. 等待并检查服务器启动
if ! wait_for_startup; then
    log "错误: 服务器启动失败"
    exit 1
fi

log "重启流程完成"
exit 0
