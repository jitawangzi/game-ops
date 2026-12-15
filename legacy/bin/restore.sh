#!/bin/bash

# 加载并初始化配置
source "/server/bin/load_config.sh" || exit 1

#自定义变量
TARGET_DIR="${GAME_DIR}"


# 日志函数
log() {
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] $1"
}

# 获取最新备份文件
get_latest_backup() {
    ls -t "${BACKUP_DIR}/${SERVER_NAME}"_*.tar.gz 2>/dev/null | head -n 1
}

# 主函数
main() {
    # 检查备份目录是否存在
    if [ ! -d "${BACKUP_DIR}" ]; then
        log "错误: 备份目录不存在: ${BACKUP_DIR}"
        exit 1
    fi

    # 获取最新备份文件
    LATEST_BACKUP=$(get_latest_backup)
    if [ -z "${LATEST_BACKUP}" ]; then
        log "错误: 未找到任何备份文件"
        exit 1
    fi

    # 显示将要恢复的备份文件
    log "将要恢复的备份文件: ${LATEST_BACKUP}"
    log "目标目录: ${TARGET_DIR}"
    
    # 确认是否继续
    read -p "是否继续恢复操作？(y/n): " confirm
    if [ "$confirm" != "y" ]; then
        log "操作已取消"
        exit 0
    fi

    # 检查目标目录
    if [ ! -d "${TARGET_DIR}" ]; then
        log "创建目标目录: ${TARGET_DIR}"
        mkdir -p "${TARGET_DIR}"
    else
        # 保存当前logs目录
        if [ -d "${TARGET_DIR}/logs" ]; then
            log "保存原有logs目录..."
            TEMP_LOGS="/tmp/game_logs_$(date +%Y%m%d_%H%M%S)"
            mv "${TARGET_DIR}/logs" "${TEMP_LOGS}"
        fi

        # 备份当前目录
        TEMP_BACKUP="${TARGET_DIR}_$(date +%Y%m%d_%H%M%S)_pre_restore"
        log "备份当前目录到: ${TEMP_BACKUP}"
        mv "${TARGET_DIR}" "${TEMP_BACKUP}"
        mkdir -p "${TARGET_DIR}"
    fi

    # 解压备份文件
    log "开始恢复备份..."
    if tar -xzf "${LATEST_BACKUP}" -C "${TARGET_DIR}"; then
        # 恢复原有logs目录
        if [ -d "${TEMP_LOGS}" ]; then
            log "恢复原有logs目录..."
            rm -rf "${TARGET_DIR}/logs" 2>/dev/null  # 删除可能存在的空logs目录
            mv "${TEMP_LOGS}" "${TARGET_DIR}/logs"
        else
            # 如果没有临时保存的logs目录，创建新的logs目录
            log "创建新的logs目录..."
            mkdir -p "${TARGET_DIR}/logs"
        fi

        log "恢复成功"
        
        # 如果恢复成功，询问是否删除临时备份
        if [ -d "${TEMP_BACKUP}" ]; then
            read -p "是否删除恢复前的备份？(y/n): " delete_backup
            if [ "$delete_backup" = "y" ]; then
                rm -rf "${TEMP_BACKUP}"
                log "已删除恢复前的备份: ${TEMP_BACKUP}"
            else
                log "保留恢复前的备份: ${TEMP_BACKUP}"
            fi
        fi
    else
        log "错误: 恢复失败"
        if [ -d "${TEMP_BACKUP}" ]; then
            log "正在回滚到原始状态..."
            rm -rf "${TARGET_DIR}"
            mv "${TEMP_BACKUP}" "${TARGET_DIR}"
            # 如果有临时保存的logs目录，也需要恢复
            if [ -d "${TEMP_LOGS}" ]; then
                rm -rf "${TARGET_DIR}/logs" 2>/dev/null
                mv "${TEMP_LOGS}" "${TARGET_DIR}/logs"
            fi
            log "已回滚到原始状态"
        fi
        exit 1
    fi
}

# 执行主函数
main
