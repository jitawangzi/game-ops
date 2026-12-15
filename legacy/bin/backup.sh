#!/bin/bash

#备份工程目录
# 加载并初始化配置
source "/server/bin/load_config.sh" || exit 1

#本脚本的变量
FILENAME="${SERVER_NAME}_$(date +%Y%m%d_%H%M%S).tar.gz"


# 创建backup目录(如果不存在)
mkdir -p ${BACKUP_DIR}

# 打包文件(排除logs目录)
tar -czf "${BACKUP_DIR}/${FILENAME}" \
    --exclude="logs" \
    -C "${GAME_DIR}" .


# 输出结果
if [ $? -eq 0 ]; then
    echo "备份成功：${BACKUP_DIR}/${FILENAME}"
else
    echo "备份失败！"
fi
