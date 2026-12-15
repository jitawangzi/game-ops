#!/bin/bash
# 服务器更新前，执行sql语句更新数据库

# 加载并初始化配置
source "/server/bin/load_config.sh" || exit 1

# 日志函数
log() {
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] $1"
}

# MySQL命令基础参数
#MYSQL_CONNECT_CMD="mysql"

# SQL格式化函数
format_sql() {
    local sql="$1"
    # 如果是单行SQL，只清理多余空格
    if [[ "$sql" != *$'\n'* ]]; then
        echo "$sql" | sed 's/[[:space:]]\+/ /g' | sed 's/^ *//' | sed 's/ *$//'
        return
    fi
    
    # 多行SQL的处理：合并行并清理空格
    echo "$sql" | sed ':a;N;$!ba;s/\n/ /g' | sed 's/[[:space:]]\+/ /g' | sed 's/^ *//' | sed 's/ *$//'
}

# 初始化SQL执行记录表
init_sql_record_table() {
    $MYSQL_CONNECT_CMD <<EOF
CREATE TABLE IF NOT EXISTS sql_updates (
    id INT AUTO_INCREMENT PRIMARY KEY,
    sql_hash VARCHAR(64) NOT NULL,
    sql_content TEXT NOT NULL,
    execute_time TIMESTAMP DEFAULT CURRENT_TIMESTAMP,
    UNIQUE KEY unique_sql (sql_hash)
) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4;
EOF
}

# 检查SQL语句是否已执行
check_sql_executed() {
    local sql_content="$1"
    # 使用格式化后的SQL内容计算哈希
    local formatted_sql=$(format_sql "$sql_content")
    local sql_hash=$(echo -n "$formatted_sql" | md5sum | awk '{print $1}')
    
    local result=$($MYSQL_CONNECT_CMD -N -e \
        "SELECT COUNT(*) FROM sql_updates WHERE sql_hash='$sql_hash'")
    
    [ "$result" -gt 0 ]
}

# 记录SQL执行
record_sql_execution() {
    local sql_content="$1"
    # 使用格式化后的SQL内容计算哈希
    local formatted_sql=$(format_sql "$sql_content")
    local sql_hash=$(echo -n "$formatted_sql" | md5sum | awk '{print $1}')
    
    $MYSQL_CONNECT_CMD -e \
        "INSERT INTO sql_updates (sql_hash, sql_content) VALUES ('$sql_hash', '$(echo "$formatted_sql" | sed "s/'/\\\'/g")')"
}

# 执行单条SQL语句
execute_sql() {
    local sql="$1"
    local formatted_sql=$(format_sql "$sql")
    
    if ! check_sql_executed "$formatted_sql"; then
        echo "$formatted_sql" > "$tmp_sql"
        if $MYSQL_CONNECT_CMD < "$tmp_sql"; then
            log "执行成功: $formatted_sql"
            record_sql_execution "$formatted_sql"
            return 0
        else
            log "执行失败: $formatted_sql"
            return 1
        fi
    else
        log "已跳过: $formatted_sql"
        return 0
    fi
}

# 主执行函数
main() {
    # 检查MySQL客户端
    if ! command -v ${MYSQL_BIN} >/dev/null 2>&1; then
        log "错误: MySQL客户端未安装或不在PATH中"
        exit 1
    fi

    # 检查SQL目录和文件
    if [ ! -d "$SQL_DIR" ] || [ ! -f "$SQL_DIR/$UPDATE_SQL_FILE" ]; then
        log "没有找到更新SQL文件，无需执行数据库更新"
        exit 0
    fi

    # 测试数据库连接
    if ! $MYSQL_CONNECT_CMD -e "SELECT 1" >/dev/null 2>&1; then
        log "错误: 无法连接到数据库"
        exit 1
    fi

    # 初始化记录表
    log "检查并初始化SQL更新记录表..."
    if ! init_sql_record_table; then
        log "错误: 无法创建SQL更新记录表"
        exit 1
    fi

    # 开始处理SQL更新
    log "开始处理数据库更新..."
    echo "SQL文件路径: $SQL_DIR/$UPDATE_SQL_FILE"

    # 检查文件权限
    if [ ! -r "$SQL_DIR/$UPDATE_SQL_FILE" ]; then
        log "错误: SQL文件不可读: $SQL_DIR/$UPDATE_SQL_FILE"
        exit 1
    fi

    # 创建临时文件
    tmp_sql=$(mktemp)
    trap 'rm -f "$tmp_sql"' EXIT

    # 显示原始SQL内容
   # echo "原始SQL文件内容:"
   # cat "$SQL_DIR/$UPDATE_SQL_FILE"
    echo

    # 逐条处理SQL语句
    current_sql=""
    while IFS= read -r line || [ -n "$line" ]; do
        # 跳过空行和注释
        if [[ -z "${line// }" || "$line" =~ ^--.*$ ]]; then
            continue
        fi

        # 累积SQL语句
        if [ -z "$current_sql" ] && [ -n "${line// }" ]; then
            current_sql="$line"
        else
            current_sql="$current_sql"$'\n'"$line"
        fi
        
        # 处理完整的SQL语句
        if [[ "$line" =~ .*\;.* ]]; then
            if ! execute_sql "$current_sql"; then
                log "SQL执行失败，退出程序"
                exit 1
            fi
            current_sql=""
        fi
    done < "$SQL_DIR/$UPDATE_SQL_FILE"

    log "数据库更新完成"
    
    # 备份SQL文件
    if [ -f "$SQL_DIR/$UPDATE_SQL_FILE" ]; then
        backup_name="$SQL_DIR/$(date +%Y%m%d_%H%M%S)_$UPDATE_SQL_FILE"
        mv "$SQL_DIR/$UPDATE_SQL_FILE" "$backup_name"
        log "已备份SQL文件到: $backup_name"
    fi
}

# 执行主函数
main
