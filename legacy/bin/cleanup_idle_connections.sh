#!/bin/bash
# cleanup_idle_connections.sh

PASSWORD="<REDACTED_PASSWORD>"

for PORT in 7001 7002 7003 7004 7005 7006; do
    echo "Cleaning idle connections on port $PORT..."
    
    # 杀掉空闲超过 10 分钟的连接
    redis-cli -p $PORT -a $PASSWORD CLIENT LIST | \
        grep -E "idle=[6-9][0-9]{2,}|idle=[0-9]{4,}" | \
        grep -oE "addr=[0-9.:]+:[0-9]+" | \
        cut -d= -f2 | \
        while read ADDR; do
            echo "Killing client: $ADDR"
            redis-cli -p $PORT -a $PASSWORD CLIENT KILL $ADDR
        done
done
