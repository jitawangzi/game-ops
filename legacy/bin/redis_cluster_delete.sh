#!/bin/bash

# Redis集群批量删除脚本（支持多key模式）
# 使用方法: ./redis_cluster_delete.sh [pattern1] [pattern2] ...
# 例如: ./redis_cluster_delete.sh "user:*" "cache:*"
#      ./redis_cluster_delete.sh  (使用默认patterns)

# 配置信息 - 请根据实际情况修改
REDIS_HOST="10.12.0.221"
REDIS_PASSWORD="<REDACTED_PASSWORD>"
DEFAULT_PORT="7003"

# 默认要删除的key模式数组 - 如果不提供参数则使用这些默认值
DEFAULT_PATTERNS=(
    "ZONG_MEN_SERVER_ID*"
    "TEMP_CACHE*"
)

# 危险模式列表 - 这些模式需要额外确认
DANGEROUS_PATTERNS=(
    "*"
    "**"
    "?*"
    "*?"
)

# 颜色输出
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m'

# 打印帮助信息
print_help() {
    echo "用法: $0 [pattern1] [pattern2] ..."
    echo "示例: $0 \"user:*\" \"cache:*\"      # 删除多个模式的key"
    echo "      $0 \"session:*\"              # 删除单个模式的key"
    echo "      $0                            # 使用默认模式"
    echo ""
    echo "默认删除模式:"
    for pattern in "${DEFAULT_PATTERNS[@]}"; do
        echo "  - $pattern"
    done
    echo ""
    echo -e "${RED}警告: 使用 '*' 等通配符会删除大量数据，请谨慎操作！${NC}"
}

# 检查是否为危险模式
is_dangerous_pattern() {
    local pattern="$1"
    for dangerous in "${DANGEROUS_PATTERNS[@]}"; do
        if [ "$pattern" = "$dangerous" ]; then
            return 0
        fi
    done
    return 1
}

# 确认危险操作
confirm_dangerous_operation() {
    local pattern="$1"
    echo ""
    echo -e "${RED}⚠️  危险警告 ⚠️${NC}"
    echo -e "${RED}模式 '$pattern' 可能会删除大量或全部数据！${NC}"
    echo -e "${RED}这可能导致数据库被清空！${NC}"
    echo ""
    read -p "你确定要继续这个危险操作吗？请输入 'YES' 来确认: " dangerous_confirm
    
    if [ "$dangerous_confirm" != "YES" ]; then
        echo "危险操作已取消"
        return 1
    fi
    
    echo ""
    read -p "最后确认：真的要删除模式 '$pattern' 的所有数据？输入 'DELETE' 确认: " final_confirm
    
    if [ "$final_confirm" != "DELETE" ]; then
        echo "操作已取消"
        return 1
    fi
    
    return 0
}

# 处理参数
if [ "$1" = "--help" ] || [ "$1" = "-h" ]; then
    print_help
    exit 0
fi

# 确定要处理的模式
PATTERNS=()
if [ $# -eq 0 ]; then
    # 使用默认模式
    PATTERNS=("${DEFAULT_PATTERNS[@]}")
    echo -e "${BLUE}使用默认模式:${NC}"
    for pattern in "${PATTERNS[@]}"; do
        echo "  - $pattern"
    done
else
    # 使用用户提供的模式
    PATTERNS=("$@")
    echo -e "${BLUE}使用用户指定的模式:${NC}"
    for pattern in "${PATTERNS[@]}"; do
        echo "  - $pattern"
    done
fi

echo -e "${YELLOW}Redis集群批量删除工具${NC}"
echo "目标集群: ${REDIS_HOST}"
echo "要处理的模式数量: ${#PATTERNS[@]}"
echo "----------------------------------------"

# 检查危险模式
for pattern in "${PATTERNS[@]}"; do
    if is_dangerous_pattern "$pattern"; then
        if ! confirm_dangerous_operation "$pattern"; then
            exit 1
        fi
    fi
done

# 测试初始连接
echo "正在测试Redis连接..."
if ! redis-cli -c -h "$REDIS_HOST" -p "$DEFAULT_PORT" -a "$REDIS_PASSWORD" ping > /dev/null 2>&1; then
    echo -e "${RED}错误: 无法连接到Redis服务器 ${REDIS_HOST}:${DEFAULT_PORT}${NC}"
    exit 1
fi

echo -e "${GREEN}✓ 连接成功${NC}"

# 获取集群节点
echo "正在获取集群节点信息..."
master_nodes=$(redis-cli -c -h "$REDIS_HOST" -p "$DEFAULT_PORT" -a "$REDIS_PASSWORD" cluster nodes 2>/dev/null | grep "master" | awk '{print $2}' | cut -d: -f2 | cut -d@ -f1)

if [ -z "$master_nodes" ]; then
    echo "使用单节点模式..."
    master_nodes="$DEFAULT_PORT"
fi

echo -e "${GREEN}✓ 发现主节点:${NC}"
for port in $master_nodes; do
    echo "  - ${REDIS_HOST}:${port}"
done

# 最终确认
echo ""
echo -e "${YELLOW}警告: 即将删除以下模式匹配的所有key:${NC}"
for pattern in "${PATTERNS[@]}"; do
    echo "  - '$pattern'"
done
echo ""
read -p "确认继续? (y/N): " confirm

if [[ ! "$confirm" =~ ^[Yy]$ ]]; then
    echo "操作已取消"
    exit 0
fi

echo ""
echo "开始扫描和删除..."

total_deleted=0
total_patterns=${#PATTERNS[@]}
current_pattern=0

# 遍历所有模式
for pattern in "${PATTERNS[@]}"; do
    current_pattern=$((current_pattern + 1))
    echo ""
    echo "========================================"
    echo -e "${BLUE}处理模式 $current_pattern/$total_patterns: '$pattern'${NC}"
    echo "========================================"
    
    pattern_deleted=0
    
    # 遍历所有主节点
    for port in $master_nodes; do
        echo "----------------------------------------"
        echo "正在处理节点: ${REDIS_HOST}:${port}"
        
        if ! redis-cli -c -h "$REDIS_HOST" -p "$port" -a "$REDIS_PASSWORD" ping > /dev/null 2>&1; then
            echo -e "${RED}✗ 无法连接到节点，跳过${NC}"
            continue
        fi
        
        node_deleted=0
        cursor="0"
        
        while true; do
            echo "  正在扫描，cursor: $cursor"
            result=$(redis-cli -c -h "$REDIS_HOST" -p "$port" -a "$REDIS_PASSWORD" --raw scan "$cursor" match "$pattern" count 1000 2>/dev/null)
            
            if [ $? -ne 0 ]; then
                echo -e "${RED}✗ 扫描节点失败${NC}"
                break
            fi
            
            lines=($result)
            new_cursor="${lines[0]}"
            
            keys=()
            for ((i=1; i<${#lines[@]}; i++)); do
                if [ -n "${lines[i]}" ]; then
                    keys+=("${lines[i]}")
                fi
            done
            
            if [ ${#keys[@]} -gt 0 ]; then
                echo "  发现 ${#keys[@]} 个匹配的key，正在逐个删除..."
                
                local_deleted=0
                for key in "${keys[@]}"; do
                    delete_result=$(redis-cli -c -h "$REDIS_HOST" -p "$port" -a "$REDIS_PASSWORD" del "$key" 2>/dev/null)
                    if [ "$delete_result" = "1" ]; then
                        local_deleted=$((local_deleted + 1))
                        echo "    ✓ 删除: $key"
                    else
                        echo "    ✗ 删除失败: $key"
                    fi
                done
                
                node_deleted=$((node_deleted + local_deleted))
                echo -e "  ${GREEN}✓ 本轮删除了 $local_deleted 个key${NC}"
            fi
            
            if [ "$new_cursor" = "0" ]; then
                break
            fi
            cursor="$new_cursor"
        done
        
        echo "节点完成，删除了 $node_deleted 个key"
        pattern_deleted=$((pattern_deleted + node_deleted))
    done
    
    echo -e "${GREEN}模式 '$pattern' 处理完成，总计删除 $pattern_deleted 个key${NC}"
    total_deleted=$((total_deleted + pattern_deleted))
done

echo ""
echo "========================================"
echo -e "${GREEN}所有模式处理完成!${NC}"
echo "处理的模式数量: $total_patterns"
echo "总计删除key数量: $total_deleted"
echo "========================================"
