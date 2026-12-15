#!/bin/bash
# capture_error_state.sh

TIMESTAMP=$(date +%Y%m%d_%H%M%S)
OUTPUT_DIR="error_capture_${TIMESTAMP}"
mkdir -p $OUTPUT_DIR

# 1. 抓取所有端口的连接列表
for PORT in 7001 7002 7003 7004 7005 7006; do
    redis-cli -p $PORT -a <REDACTED_PASSWORD> CLIENT LIST > $OUTPUT_DIR/client_list_$PORT.txt 2>&1
done

# 2. 抓取 netstat 信息
netstat -an | grep "700[1-6]" | grep ESTABLISHED > $OUTPUT_DIR/netstat.txt

# 3. 抓取应用最近 1000 行日志
tail -1000 /server/game/crossserver/logs/stdout.log > $OUTPUT_DIR/app_log.txt

# 4. 抓取线程堆栈
jstack `cat /server/game/crossserver/CrossServer.pid` > $OUTPUT_DIR/thread_dump.txt
# 5. 连接池

grep -i "connection.*idle" /server/game/crossserver/logs/stdout.log >> $OUTPUT_DIR/connection.txt
grep -i "connection.*timeout" /server/game/crossserver/logs/stdout.log >> $OUTPUT_DIR/connection.txt
grep -i "connection.*pool" /server/game/crossserver/logs/stdout.log >> $OUTPUT_DIR/connection.txt

echo "Error state captured to $OUTPUT_DIR/"
