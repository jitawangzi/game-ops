#!/bin/bash
set -euo pipefail

# 定义一个函数来专门处理配置加载和切换
reload_server_config() {
    local type="$1"
    
    log_info "正在切换配置环境为: ${type} ..."
    
    # 1. 清除防止重复加载的标记
    unset CONFIG_LOADED
    
    # 2. 设置服务器类型
    export SERVER_TYPE="${type}"
    
    # 3. 显式告诉 load_config.sh 尊重调用者的 SERVER_TYPE 设置
    export RESPECT_CALLER_SERVER_TYPE=1
    
    # 4. 重新加载配置
    source "/server/bin/load_config.sh" || exit 1
    
    log_info "配置切换完成。当前数据库: ${MYSQL_DB} (Host: ${MYSQL_HOST})"
}

log_info() { echo "$(date +'%Y-%m-%d %H:%M:%S') - $1"; }
check_status() { if [ $? -ne 0 ]; then log_info "错误：$1失败"; exit 1; fi; }

# --- 第一阶段：加载 GameServer 配置 ---
export SERVER_TYPE="gameserver"
source "/server/bin/load_config.sh" || exit 1

# 定义清理白名单
LOGIN_DB_SKIP="t_ip_whitelist,t_notice,sql_updates,data_fix_log"
GAME_DB_SKIP="sql_updates,data_fix_log"

# --- 修改点 1: mysql_exec 增加 dbname 参数 ---
# 用法: mysql_exec <host> <dbname> <sql>
mysql_exec() {
  local host="$1"
  local dbname="$2"
  local sql="$3"
  
  # 加上 -D "$dbname" 强制指定数据库，覆盖 ~/.my.cnf 中的 default-database 设置
  "${MYSQL_BIN}" -h "$host" -D "$dbname" -u"${MYSQL_USER}" -p"${MYSQL_PASS}" -N -e "$sql"
}

truncate_all_tables() {
  local host="$1"
  local dbname="$2"
  local skip_csv="$3"
  local only_csv="${4:-}"

  log_info "开始清空数据库 ${dbname} （主机：${host}）..."

  local sql_list_tables="
    SELECT TABLE_NAME
    FROM information_schema.tables
    WHERE TABLE_SCHEMA='${dbname}'
      AND TABLE_TYPE='BASE TABLE'
    ORDER BY TABLE_NAME;
  "

  # --- 修改点 2: 调用 mysql_exec 时传入 dbname ---
  mapfile -t tables < <(mysql_exec "${host}" "${dbname}" "${sql_list_tables}")

  if [ ${#tables[@]} -eq 0 ]; then
    log_info "数据库 ${dbname} 无可清理的表"
    return 0
  fi

  csv_to_regex() {
    local csv="$1"
    if [ -z "${csv}" ]; then echo ""; return; fi
    local cleaned
    cleaned=$(echo "${csv}" | tr -d ' ' | sed 's/[.[\*^$()+?{}|]/\\&/g' | sed 's/,/|/g')
    echo "^(${cleaned})$"
  }

  local skip_re only_re
  skip_re=$(csv_to_regex "${skip_csv}")
  only_re=$(csv_to_regex "${only_csv}")

  local pre_sql="SET FOREIGN_KEY_CHECKS=0;"
  local post_sql="SET FOREIGN_KEY_CHECKS=1;"

  # --- 修改点 3: 传入 dbname ---
  # 注意：虽然 -D 指定了库，但保留 USE 语句也没坏处，双重保险
  mysql_exec "${host}" "${dbname}" "USE \`${dbname}\`; ${pre_sql}"
  
  for t in "${tables[@]}"; do
    if [ -n "${only_re}" ] && [[ ! "${t}" =~ ${only_re} ]]; then continue; fi
    if [ -n "${skip_re}" ] && [[ "${t}" =~ ${skip_re} ]]; then
      log_info "跳过表：${dbname}.${t}"
      continue
    fi
    log_info "TRUNCATE 表：${dbname}.${t}"
    # --- 修改点 4: 传入 dbname ---
    mysql_exec "${host}" "${dbname}" "TRUNCATE TABLE \`${dbname}\`.\`${t}\`;"
  done

  # --- 修改点 5: 传入 dbname ---
  mysql_exec "${host}" "${dbname}" "USE \`${dbname}\`; ${post_sql}"
  check_status "清理 ${dbname}"
}

# --- 执行 Gameserver 清理 ---
log_info "开始清空Redis..."
if [ -n "${REDIS_HOST1:-}" ]; then
    ${REDIS_BIN} -c -h ${REDIS_HOST1} -a ${REDIS_PASSWORD} -p ${REDIS_PORT1} FLUSHALL
fi
check_status "Redis清理"

# 清空 Game DB
truncate_all_tables "${MYSQL_HOST}" "${MYSQL_DB}" "${GAME_DB_SKIP}"


# --- 第二阶段：切换并执行 LoginServer 清理 ---

reload_server_config "loginserver"

# 清空 Login DB
truncate_all_tables "${MYSQL_HOST}" "${MYSQL_DB}" "${LOGIN_DB_SKIP}"

log_info "所有数据清理完成!"
