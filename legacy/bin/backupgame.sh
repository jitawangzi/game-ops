#!/bin/bash

file_path="/game/game/game.zip"  # 替换成你需要重命名的文件路径
file_new_path="/game/game/codebackup/"

# 获取文件修改时间，格式化为YYYY-MM-DD_HH:MM:SS
time=$(stat -c %y $file_path | awk '{print $1"_"$2}' | cut -d '.' -f 1)

# 执行重命名操作
mv $file_path ${file_new_path}${time}-game.zip

