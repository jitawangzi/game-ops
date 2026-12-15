#!/bin/bash

# 加载并初始化配置
source "/server/bin/load_config.sh" || exit 1

echo "准备重启"

RESTART_SCRIPT="${BIN_DIR}/restart.sh"
RESTART_LOG="${LOG_DIR}/gameserver_restart.log"
LOG_FILE="${LOG_DIR}/${SERVER_NAME}_restart.log"
LOCK_FILE="${LOG_DIR}/gameserver_restarting.lock"

log() {
echo "[$(date '+%Y-%m-%d %H:%M:%S')] $1" | tee -a "$LOG_FILE"
}


# 确保日志文件权限正确
touch "$LOG_FILE"
chown server:server "$LOG_FILE"

# 检查是否已经在重启
if [ -f "$LOCK_FILE" ]; then
    log "服务器正在重启中，请勿重复操作"
    exit 1
fi

# 创建锁文件
touch "$LOCK_FILE"
chown server:server "$LOCK_FILE"

# 后台执行重启脚本
(
    log "开始执行重启脚本..."
    if sudo "$RESTART_SCRIPT" >> "$LOG_FILE" 2>&1; then
        log "重启成功完成"
    else
        log "重启过程中出现错误，请查看日志文件"
    fi
    rm -f "$LOCK_FILE"
) &

# 立即返回成功消息
log "重启命令已发送，正在后台执行..."
log "可以通过以下命令查看重启进度："
echo "tail -f $LOG_FILE"

