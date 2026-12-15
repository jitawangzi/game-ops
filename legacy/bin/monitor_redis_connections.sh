#!/bin/bash
# 监控 Redis 连接状态

PASSWORD="<REDACTED_PASSWORD>"

while true; do
    echo "==================== $(date) ===================="
    
    for PORT in 7001 7002 7003 7004 7005 7006; do
        echo ""
        echo "=== Port $PORT ==="
        
        # 总连接数
        TOTAL=$(redis-cli -p $PORT -a $PASSWORD CLIENT LIST 2>/dev/null | wc -l)
        echo "Total connections: $TOTAL"
        
        # 空闲超过 5 分钟的连接
        IDLE_5MIN=$(redis-cli -p $PORT -a $PASSWORD CLIENT LIST 2>/dev/null | grep -E "idle=[3-9][0-9]{2,}|idle=[0-9]{4,}" | wc -l)
        echo "Idle > 5min: $IDLE_5MIN"
        
        # 空闲超过 1 小时的连接
        IDLE_1HOUR=$(redis-cli -p $PORT -a $PASSWORD CLIENT LIST 2>/dev/null | grep -E "idle=[0-9]{4,}" | wc -l)
        echo "Idle > 1hour: $IDLE_1HOUR"
        
        # 最长空闲时间
        MAX_IDLE=$(redis-cli -p $PORT -a $PASSWORD CLIENT LIST 2>/dev/null | grep -oE "idle=[0-9]+" | cut -d= -f2 | sort -rn | head -1)
        echo "Max idle time: ${MAX_IDLE}s ($(($MAX_IDLE / 60))min)"
    done
    
    echo ""
    sleep 300  # 每5分钟检查一次
done
