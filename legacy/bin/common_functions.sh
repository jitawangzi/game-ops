#!/bin/bash

# 设置默认值
DEFAULT_LOG_DIR="/server/log"
DEFAULT_LOG_FILE="${DEFAULT_LOG_DIR}/common.log"

# 颜色定义
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m' # No Color

# 日志级别
LOG_LEVEL_DEBUG=0
LOG_LEVEL_INFO=1
LOG_LEVEL_WARN=2
LOG_LEVEL_ERROR=3
CURRENT_LOG_LEVEL=$LOG_LEVEL_INFO  # 默认日志级别

# 日志函数
log() {
    local level=$1
    local message=$2
    local timestamp=$(date '+%Y-%m-%d %H:%M:%S')
    local log_file=${3:-$DEFAULT_LOG_FILE}
    
    # 确保日志目录存在
    mkdir -p "$(dirname "$log_file")"
    
    case $level in
        "DEBUG")
            [[ $CURRENT_LOG_LEVEL -le $LOG_LEVEL_DEBUG ]] && echo -e "${BLUE}[DEBUG] ${timestamp} - ${message}${NC}" | tee -a "$log_file"
            ;;
        "INFO")
            [[ $CURRENT_LOG_LEVEL -le $LOG_LEVEL_INFO ]] && echo -e "${GREEN}[INFO] ${timestamp} - ${message}${NC}" | tee -a "$log_file"
            ;;
        "WARN")
            [[ $CURRENT_LOG_LEVEL -le $LOG_LEVEL_WARN ]] && echo -e "${YELLOW}[WARN] ${timestamp} - ${message}${NC}" | tee -a "$log_file"
            ;;
        "ERROR")
            [[ $CURRENT_LOG_LEVEL -le $LOG_LEVEL_ERROR ]] && echo -e "${RED}[ERROR] ${timestamp} - ${message}${NC}" | tee -a "$log_file"
            ;;
    esac
}

# 检查上一个命令的执行结果
check_result() {
    local result=$?
    local error_message=${1:-"Command failed"}
    
    if [ $result -ne 0 ]; then
        log "ERROR" "$error_message (Exit code: $result)"
        return 1
    fi
    return 0
}

# 检查必需的命令是否存在
check_command() {
    local cmd=$1
    if ! command -v "$cmd" >/dev/null 2>&1; then
        log "ERROR" "Required command not found: $cmd"
        return 1
    fi
    return 0
}

# 检查必需的文件是否存在
check_file() {
    local file=$1
    local create=${2:-false}
    
    if [ ! -f "$file" ]; then
        if [ "$create" = true ]; then
            touch "$file" 2>/dev/null
            if [ $? -ne 0 ]; then
                log "ERROR" "Cannot create file: $file"
                return 1
            fi
        else
            log "ERROR" "Required file not found: $file"
            return 1
        fi
    fi
    return 0
}

# 检查目录是否存在并创建
ensure_dir() {
    local dir=$1
    if [ ! -d "$dir" ]; then
        mkdir -p "$dir" 2>/dev/null
        if [ $? -ne 0 ]; then
            log "ERROR" "Cannot create directory: $dir"
            return 1
        fi
    fi
    return 0
}

# 检查进程是否运行
is_process_running() {
    local process_pattern=$1
    local additional_pattern=${2:-""}
    
    if [ -n "$additional_pattern" ]; then
        # 同时匹配两个模式
        if pgrep -f "$process_pattern" | xargs ps -fp | grep -q "$additional_pattern"; then
            return 0
        fi
    else
        # 只匹配单个模式
        if pgrep -f "$process_pattern" >/dev/null; then
            return 0
        fi
    fi
    return 1
}
# 获取所有匹配的进程ID，可能返回多个
get_process_pids() {
    local process_name="$1"
    local process_arg="$2"
    
    if [ -n "$process_arg" ]; then
        # 同时匹配进程名和参数
        pgrep -f ".*${process_name}.*${process_arg}"
    else
        # 只匹配进程名
        pgrep -f "${process_name}"
    fi
}

# 获取单个进程ID，如果找到多个则报错
get_process_pid() {
    local process_name="$1"
    local process_arg="$2"
    local pid
    
    # 使用pgrep替代ps，更可靠且输出更清晰
    if [ -n "$process_arg" ]; then
        pid=$(pgrep -f ".*${process_name}.*${process_arg}")
    else
        pid=$(pgrep -f "${process_name}")
    fi

    if [ -z "$pid" ]; then
        return 1
    fi

    # 检查是否有多个匹配的进程
    if [ $(echo "$pid" | wc -w) -gt 1 ]; then
        return 2
    fi

    echo "$pid"
    return 0
}

# 等待进程结束
wait_for_process() {
    local process_name=$1
    local timeout=${2:-60}  # 默认超时60秒
    
    local count=0
    while is_process_running "$process_name"; do
        sleep 1
        count=$((count + 1))
        if [ $count -ge $timeout ]; then
            log "ERROR" "Timeout waiting for process to end: $process_name"
            return 1
        fi
    done
    return 0
}

# 检查服务器启动成功标志
check_startup_complete() {
    local err_file="$GAME_DIR/$SERVER_NOHUP_ERR"
    if [ -f "$err_file" ]; then
        grep -q "Server startup complete" "$err_file"
        return $?
    fi
    return 1
}


# 检查端口是否可用
is_port_available() {
    local port=$1
    if netstat -tuln | grep -q ":$port "; then
        return 1
    fi
    return 0
}

# 获取配置文件中的值
get_config_value() {
    local config_file=$1
    local key=$2
    local default_value=${3:-""}
    
    if [ ! -f "$config_file" ]; then
        echo "$default_value"
        return
    fi
    
    local value=$(grep "^${key}=" "$config_file" | cut -d'=' -f2-)
    echo "${value:-$default_value}"
}

# 备份文件
backup_file() {
    local file=$1
    local backup_dir=${2:-"/server/backup"}
    local timestamp=$(date '+%Y%m%d_%H%M%S')
    
    ensure_dir "$backup_dir"
    if [ -f "$file" ]; then
        cp "$file" "${backup_dir}/$(basename "$file").${timestamp}.bak"
        check_result "Failed to backup file: $file"
    fi
}

# 检查磁盘空间
check_disk_space() {
    local path=${1:-"/"}
    local min_space=${2:-10}  # 最小空间（GB）
    
    local free_space=$(df -BG "$path" | awk 'NR==2 {print $4}' | sed 's/G//')
    if [ "$free_space" -lt "$min_space" ]; then
        log "ERROR" "Low disk space on $path: ${free_space}G available, minimum ${min_space}G required"
        return 1
    fi
    return 0
}

# 锁文件管理
acquire_lock() {
    local lock_file=$1
    local timeout=${2:-30}  # 默认超时30秒
    
    local count=0
    while [ -f "$lock_file" ]; do
        sleep 1
        count=$((count + 1))
        if [ $count -ge $timeout ]; then
            log "ERROR" "Timeout waiting for lock: $lock_file"
            return 1
        fi
    done
    
    touch "$lock_file"
    return 0
}

release_lock() {
    local lock_file=$1
    rm -f "$lock_file"
}


# 获取或选择服务器类型
get_server_type() {
    # 1. 优先使用传入的SERVER_TYPE参数
    if [ -n "$SERVER_TYPE" ]; then
        echo "$SERVER_TYPE"
        return 0
    fi

    # 2. 检查系统环境变量（可以放在/etc/profile.d/server_env.sh中）
    if [ -n "$SYSTEM_SERVER_TYPE" ]; then
        echo "$SYSTEM_SERVER_TYPE"
        return 0
    fi

    # 3. 如果都没有，则提供交互式选择
    echo "请选择服务器类型：" >&2
    echo "1) gameserver" >&2
    echo "2) loginserver" >&2
    read -p "输入选择 (1-2,默认1): " choice
    [ -z "$choice" ] && choice=1

    case $choice in
        1) echo "gameserver" ;;
        2) echo "loginserver" ;;
        *)
            echo "无效选择" >&2
            return 1
            ;;
    esac
}


# 使用示例：
# log "INFO" "Starting process"
# check_command "java"
# check_file "/path/to/config.ini"
# ensure_dir "/path/to/logs"
# if is_process_running "myapp"; then
#     log "INFO" "Process is running"
# fi
