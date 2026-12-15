#!/usr/bin/env bash
set -eo pipefail

info()  { echo "[INFO] $*"; }
warn()  { echo "[WARN] $*" >&2; }
error() { echo "[ERROR] $*" >&2; }

disable_nounset() { set +u 2>/dev/null || true; }
enable_nounset()  { set -u 2>/dev/null || true; }

# 全局环境文件
PROFILED_DIR="/etc/profile.d"
PROFILED_FILE="${PROFILED_DIR}/server_env.sh"

# --- 加载 /server/bin/load_config.sh ---
if [[ -z "${BASE_DIR:-}" ]]; then
  if [[ -r "/server/bin/load_config.sh" ]]; then
    info "尝试自动加载 /server/bin/load_config.sh ..."
    disable_nounset
    # shellcheck disable=SC1091
    source "/server/bin/load_config.sh" || {
      error "无法加载 /server/bin/load_config.sh，请先执行: source /server/bin/load_config.sh"; exit 1;
    }
    disable_nounset
  else
    error "BASE_DIR 未定义且找不到 /server/bin/load_config.sh。请先 source /server/bin/load_config.sh"; exit 1
  fi
fi
enable_nounset

SERVER_TYPE="${SERVER_TYPE:-}"
if [[ -z "${SERVER_TYPE}" ]]; then
  warn "未设置 SERVER_TYPE，仍尝试使用已加载的合并配置继续。"
fi

# --- /etc/profile.d/server_env.sh 写入工具（幂等） ---
ensure_prof_file_writable() {
  if [[ ! -d "${PROFILED_DIR}" ]]; then
    if [[ -w "/etc" ]]; then
      mkdir -p "${PROFILED_DIR}"
    elif command -v sudo >/dev/null 2>&1; then
      sudo mkdir -p "${PROFILED_DIR}"
    else
      error "无法创建 ${PROFILED_DIR}（缺少权限且无 sudo）。"; exit 1
    fi
  fi
  if [[ ! -e "${PROFILED_FILE}" ]]; then
    local hdr="# Managed by automation. Global environment for all users."
    if [[ -w "${PROFILED_DIR}" ]]; then
      printf "%s\n\n" "${hdr}" > "${PROFILED_FILE}"
    elif command -v sudo >/dev/null 2>&1; then
      printf "%s\n\n" "${hdr}" | sudo tee "${PROFILED_FILE}" >/dev/null
    else
      error "无法创建 ${PROFILED_FILE}（缺少权限且无 sudo）。"; exit 1
    fi
  fi
}

prof_read() {
  if [[ -r "${PROFILED_FILE}" ]]; then
    cat "${PROFILED_FILE}"
  else
    sudo cat "${PROFILED_FILE}"
  fi
}

prof_write_over() {
  if [[ -w "${PROFILED_FILE}" ]]; then
    cat > "${PROFILED_FILE}"
  else
    sudo tee "${PROFILED_FILE}" >/dev/null
  fi
}

prof_append_line() {
  local line="$1"
  if [[ -w "${PROFILED_FILE}" ]]; then
    printf "%s\n" "${line}" >> "${PROFILED_FILE}"
  else
    printf "%s\n" "${line}" | sudo tee -a "${PROFILED_FILE}" >/dev/null
  fi
}

ensure_env_kv_in_profiled() {
  local key="$1" val="$2"
  ensure_prof_file_writable
  local line="export ${key}='${val}'"
  local tmp; tmp="$(mktemp)"
  if [[ -w "${PROFILED_FILE}" ]]; then
    if grep -Eq "^[[:space:]]*export[[:space:]]+${key}=" "${PROFILED_FILE}"; then
      sed -E "s|^[[:space:]]*export[[:space:]]+${key}=.*$|${line}|g" "${PROFILED_FILE}" > "${tmp}"
      mv "${tmp}" "${PROFILED_FILE}"
    else
      printf "%s\n" "${line}" >> "${PROFILED_FILE}"
    fi
  else
    sudo awk -v k="${key}" -v l="${line}" '
      BEGIN{replaced=0}
      { if($0 ~ "^[[:space:]]*export[[:space:]]+" k "="){ print l; replaced=1 } else print }
      END{ if(replaced==0) print l }
    ' "${PROFILED_FILE}" > "${tmp}"
    sudo mv "${tmp}" "${PROFILED_FILE}"
  fi
  info "设置环境变量到 ${PROFILED_FILE}: ${key}"
}

ensure_path_dir_in_profiled() {
  local d="$1"
  [[ -z "${d}" ]] && return 0
  if [[ -f "${d}" ]]; then d="$(dirname "${d}")"; fi
  [[ -d "${d}" ]] || return 0
  ensure_prof_file_writable

  # 将目录前置加入 PATH，幂等
  local guard="case \":\$PATH:\" in *\":${d}:\"*) ;; *) export PATH=\"${d}:\$PATH\" ;; esac"
  if (command -v sudo >/dev/null 2>&1 && ! [[ -w "${PROFILED_FILE}" ]]); then
    if sudo grep -Fq "${d}" "${PROFILED_FILE}"; then
      info "PATH 已包含目录逻辑（${d}），跳过。"; return 0
    fi
    printf "%s\n" "${guard}" | sudo tee -a "${PROFILED_FILE}" >/dev/null
  else
    if grep -Fq "${d}" "${PROFILED_FILE}"; then
      info "PATH 已包含目录逻辑（${d}），跳过。"; return 0
    fi
    printf "%s\n" "${guard}" >> "${PROFILED_FILE}"
  fi
  info "PATH 添加目录（幂等）：${d}"
}

ensure_alias_in_profiled() {
  # 幂等设置 alias name='value' 到 /etc/profile.d/server_env.sh
  local name="$1" value="$2"
  [[ -z "${name}" || -z "${value}" ]] && return 0
  ensure_prof_file_writable
  local tmp; tmp="$(mktemp)"
  local line="alias ${name}='${value}'"

  if [[ -w "${PROFILED_FILE}" ]]; then
    # 删除旧定义，再保证追加（避免重复）
    sed -E "/^[[:space:]]*alias[[:space:]]+${name}=.*/d" "${PROFILED_FILE}" > "${tmp}"
    mv "${tmp}" "${PROFILED_FILE}"
    # 若不存在完全一致行则追加
    grep -Fqx "${line}" "${PROFILED_FILE}" || printf "%s\n" "${line}" >> "${PROFILED_FILE}"
  else
    sudo sed -E "/^[[:space:]]*alias[[:space:]]+${name}=.*/d" "${PROFILED_FILE}" > "${tmp}"
    sudo mv "${tmp}" "${PROFILED_FILE}"
    if ! sudo grep -Fqx "${line}" "${PROFILED_FILE}"; then
      printf "%s\n" "${line}" | sudo tee -a "${PROFILED_FILE}" >/dev/null
    fi
  fi
  info "设置 alias 到 ${PROFILED_FILE}: ${name}"
}

# --- hosts 处理 ---
HOSTS_SYSTEM_FILE="/etc/hosts"
HOSTS_LOCAL_DIR="${BASE_DIR}/etc"
HOSTS_LOCAL_FILE="${HOSTS_LOCAL_DIR}/hosts"
USE_SYSTEM_HOSTS=0

can_write_system_hosts=0
if [[ -w "${HOSTS_SYSTEM_FILE}" ]]; then
  can_write_system_hosts=1
elif command -v sudo >/dev/null 2>&1 && sudo -n true 2>/dev/null; then
  can_write_system_hosts=1
fi

if [[ "${can_write_system_hosts}" -eq 1 ]]; then
  USE_SYSTEM_HOSTS=1
  TARGET_HOSTS_FILE="${HOSTS_SYSTEM_FILE}"
  info "将写入系统 hosts: ${TARGET_HOSTS_FILE}"
else
  mkdir -p "${HOSTS_LOCAL_DIR}"
  : > "${HOSTS_LOCAL_FILE}"
  TARGET_HOSTS_FILE="${HOSTS_LOCAL_FILE}"
  info "无权限写入 /etc/hosts，改为写入本地 hosts: ${TARGET_HOSTS_FILE}"
fi

ensure_host_mapping() {
  local ip="${1:-}" alias="${2:-}"
  [[ -z "${ip}" || -z "${alias}" ]] && return 0
  if [[ "${ip}" =~ ^[0-9]+$ ]]; then
    warn "检测到 ${alias} 的值为数字 '${ip}'，跳过 hosts 映射。"; return 0
  fi

  local tmpfile; tmpfile="$(mktemp)"
  if grep -E -q "^[#]*[[:space:]]*[0-9a-fA-F\.:]+[[:space:]].*\\b${alias}\\b" "${TARGET_HOSTS_FILE}"; then
    awk -v a="${alias}" -v newip="${ip}" '
      { n=split($0, arr, /[ \t]+/); found=0;
        for(i=2;i<=n;i++){ if(arr[i]==a){ found=1; break } }
        if(found){
          delete m; for(i=2;i<=n;i++){ m[arr[i]]=1 }
          printf "%s", newip;
          for(i=2;i<=n;i++){ if(m[arr[i]]==1){ printf " %s", arr[i]; m[arr[i]]=2 } }
          printf "\n"
        } else print
      }' "${TARGET_HOSTS_FILE}" > "${tmpfile}"
    if ! diff -q "${tmpfile}" "${TARGET_HOSTS_FILE}" >/dev/null 2>&1; then
      if [[ "${TARGET_HOSTS_FILE}" == "${HOSTS_SYSTEM_FILE}" && ! -w "${TARGET_HOSTS_FILE}" ]]; then
        sudo tee "${TARGET_HOSTS_FILE}" >/dev/null < "${tmpfile}"
      else
        cat "${tmpfile}" > "${TARGET_HOSTS_FILE}"
      fi
      info "更新 hosts: ${alias} -> ${ip}"
    fi
  else
    local newline="${ip} ${alias}"
    if [[ "${TARGET_HOSTS_FILE}" == "${HOSTS_SYSTEM_FILE}" && ! -w "${TARGET_HOSTS_FILE}" ]]; then
      echo "${newline}" | sudo tee -a "${TARGET_HOSTS_FILE}" >/dev/null
    else
      echo "${newline}" >> "${TARGET_HOSTS_FILE}"
    fi
    info "添加 hosts: ${alias} -> ${ip}"
  fi
  rm -f "${tmpfile}"
}

[[ -n "${REDIS_HOST1:-}" ]] && ensure_host_mapping "${REDIS_HOST1}" "redishost1"
[[ -n "${REDIS_HOST2:-}" ]] && ensure_host_mapping "${REDIS_HOST2}" "redishost2"
[[ -n "${REDIS_HOST3:-}" ]] && ensure_host_mapping "${REDIS_HOST3}" "redishost3"
[[ -n "${REDIS_HOST:-}"  ]] && ensure_host_mapping "${REDIS_HOST}"  "redishost"
[[ -n "${MYSQL_HOST:-}"  ]] && ensure_host_mapping "${MYSQL_HOST}"  "jdbchost"
[[ -n "${ZK_HOST1:-}"    ]] && ensure_host_mapping "${ZK_HOST1}"    "zkhost1"
[[ -n "${ZK_HOST2:-}"    ]] && ensure_host_mapping "${ZK_HOST2}"    "zkhost2"
[[ -n "${ZK_HOST3:-}"    ]] && ensure_host_mapping "${ZK_HOST3}"    "zkhost3"

# --- HOSTALIASES（若不能写系统 hosts） ---
if [[ "${USE_SYSTEM_HOSTS}" -eq 0 ]]; then
  HOSTALIASES_FILE="${HOSTS_LOCAL_DIR}/hostaliases"
  : > "${HOSTALIASES_FILE}"
  gen_alias_line() { local a="${1:-}" i="${2:-}"; [[ -n "${i}" && -n "${a}" && ! "${i}" =~ ^[0-9]+$ ]] || return 0; printf "%s %s\n" "${a}" "${i}"; }
  gen_alias_line "redishost1" "${REDIS_HOST1:-}" >> "${HOSTALIASES_FILE}"
  gen_alias_line "redishost2" "${REDIS_HOST2:-}" >> "${HOSTALIASES_FILE}"
  gen_alias_line "redishost3" "${REDIS_HOST3:-}" >> "${HOSTALIASES_FILE}"
  gen_alias_line "redishost"  "${REDIS_HOST:-}"  >> "${HOSTALIASES_FILE}"
  gen_alias_line "jdbchost"   "${MYSQL_HOST:-}"  >> "${HOSTALIASES_FILE}"
  gen_alias_line "zkhost1"    "${ZK_HOST1:-}"    >> "${HOSTALIASES_FILE}"
  gen_alias_line "zkhost2"    "${ZK_HOST2:-}"    >> "${HOSTALIASES_FILE}"
  gen_alias_line "zkhost3"    "${ZK_HOST3:-}"    >> "${HOSTALIASES_FILE}"

  ensure_env_kv_in_profiled "HOSTALIASES" "${HOSTALIASES_FILE}"
  info "已生成 HOSTALIASES: ${HOSTALIASES_FILE}，并注入到 ${PROFILED_FILE}。"
fi

# --- 用户级 ~/.my.cnf（保留） ---
MYCNF_PATH="${HOME}/.my.cnf"
mkdir -p "${HOME}"
MYCNF_TMP="$(mktemp)"
cat > "${MYCNF_TMP}" <<EOF
[client]
user = ${MYSQL_USER:-app_party}
password = ${MYSQL_PASS:-}
host = jdbchost
port = ${MYSQL_PORT:-3306}

[mysql]
database = ${MYSQL_DB:-game}
default-character-set = utf8mb4
EOF

if [[ -f "${MYCNF_PATH}" ]] && diff -q "${MYCNF_TMP}" "${MYCNF_PATH}" >/dev/null 2>&1; then
  rm -f "${MYCNF_TMP}"
  info "~/.my.cnf 已是最新。"
else
  mv -f "${MYCNF_TMP}" "${MYCNF_PATH}"
  chmod 600 "${MYCNF_PATH}"
  info "已写入 ${MYCNF_PATH}（权限 600）。"
fi

# --- 全局 JAVA_HOME / CLASSPATH / PATH ---
JAVA_HOME_CONF="${JAVA_HOME:-/server/java/jdk-21.0.2}"
ensure_env_kv_in_profiled "JAVA_HOME" "${JAVA_HOME_CONF}"
ensure_env_kv_in_profiled "CLASSPATH" ".:${BASE_DIR}/lib/*"
ensure_path_dir_in_profiled "${JAVA_HOME_CONF}/bin"

declare -A PATH_DIRS_SEEN=()
add_unique_path() {
  local d="${1:-}"; [[ -z "${d}" ]] && return 0
  if [[ -f "${d}" ]]; then d="$(dirname "${d}")"; fi
  [[ -d "${d}" ]] || return 0
  if [[ -z "${PATH_DIRS_SEEN[${d}]:-}" ]]; then
    PATH_DIRS_SEEN["${d}"]=1
    ensure_path_dir_in_profiled "${d}"
  fi
}
add_unique_path "${MYSQL_BASE_BIN:-}"
add_unique_path "${MYSQL_BIN:-}"
add_unique_path "${REDIS_BIN:-}"

# --- 解析 alias.conf，别名与 export 统一写入 /etc/profile.d/server_env.sh ---
ALIAS_CONF="${BASE_DIR}/config/common/alias.conf"
if [[ -f "${ALIAS_CONF}" ]]; then
  info "读取别名配置：${ALIAS_CONF}"
  while IFS= read -r raw; do
    line="$(printf "%s" "${raw}" | sed -E 's/^[[:space:]]+|[[:space:]]+$//g')"
    [[ -z "${line}" ]] && continue
    [[ "${line}" =~ ^# ]] && continue

    # echo 'export KEY=VAL' >> ...
    if printf "%s" "${line}" | grep -qE "^echo[[:space:]]*'export[[:space:]]+[A-Za-z_][A-Za-z0-9_]*="; then
      exp="$(printf "%s" "${line}" | sed -E "s/^echo[[:space:]]*'([^']+)'.*$/\1/")"
      key="$(printf "%s" "${exp}" | awk -F'=' '{print $1}' | awk '{print $2}')"
      val="$(printf "%s" "${exp}" | sed -E 's/^[^=]+=//')"
      ensure_env_kv_in_profiled "${key}" "${val}"
      continue
    fi

    # echo "alias name='value'" >> ...
    if printf "%s" "${line}" | grep -qE '^echo[[:space:]]*\"alias[[:space:]]+[A-Za-z0-9_:-]+='; then
      inner="$(printf "%s" "${line}" | sed -E 's/^echo[[:space:]]*"([^"]+)".*$/\1/')"
      name="$(printf "%s" "${inner}" | sed -E "s/^alias[[:space:]]+([A-Za-z0-9_:-]+)=.*/\1/")"
      value="$(printf "%s" "${inner}" | sed -E "s/^alias[[:space:]]+[A-Za-z0-9_:-]+=[\"''](.*)[\"'']/\1/")"
      ensure_alias_in_profiled "${name}" "${value}"
      continue
    fi

    # 直接 alias 定义
    if printf "%s" "${line}" | grep -qE '^alias[[:space:]]+[A-Za-z0-9_:-]+='; then
      name="$(printf "%s" "${line}" | sed -E "s/^alias[[:space:]]+([A-Za-z0-9_:-]+)=.*/\1/")"
      value="$(printf "%s" "${line}" | sed -E "s/^alias[[:space:]]+[A-Za-z0-9_:-]+=[\"''](.*)[\"'']/\1/")"
      ensure_alias_in_profiled "${name}" "${value}"
      continue
    fi

    # 其他行忽略
  done < "${ALIAS_CONF}"

  # LESS_TERMCAP 也写入全局（如你希望所有用户生效）
  ensure_env_kv_in_profiled "LESS_TERMCAP_so" $'\E[30;43m'
  ensure_env_kv_in_profiled "LESS_TERMCAP_se" $'\E[0m'
else
  warn "未找到别名配置文件：${ALIAS_CONF}，跳过别名处理。"
  ensure_env_kv_in_profiled "LESS_TERMCAP_so" $'\E[30;43m'
  ensure_env_kv_in_profiled "LESS_TERMCAP_se" $'\E[0m'
fi

# --- 注入 APOLLO_* 到 /etc/profile.d/server_env.sh ---
inject_prefix_env_vars_to_profiled() {
  local prefix="${1:-}" name
  while IFS= read -r name; do
    [[ "${name}" == ${prefix}* ]] || continue
    local val="${!name-}"
    ensure_env_kv_in_profiled "${name}" "${val}"
  done < <(compgen -v)
}
inject_prefix_env_vars_to_profiled "APOLLO_"

# --- 权限修复 ---
fix_exec_perms_dir() {
  local d="${1:-}"
  [[ -z "${d}" ]] && return 0
  if [[ -f "${d}" ]]; then d="$(dirname "${d}")"; fi
  [[ -d "${d}" ]] || return 0
  case "${d}" in /server* ) ;; * ) return 0 ;; esac

  local cur="${d}"
  while [[ "${cur}" != "/" && "${cur}" == /server* ]]; do
    chmod 755 "${cur}" 2>/dev/null || true
    cur="$(dirname "${cur}")"
  done
  find "${d}" -type d -exec chmod 755 {} + 2>/dev/null || true
  if [[ "$(basename "${d}")" == "bin" ]]; then
    find "${d}" -maxdepth 1 -type f -exec chmod a+x {} + 2>/dev/null || true
  fi
  find "${d}" -type d -name bin -exec sh -c '
    chmod 755 "$1" 2>/dev/null || true
    find "$1" -maxdepth 1 -type f -exec chmod a+x {} + 2>/dev/null || true
  ' _ {} \; 2>/dev/null || true
}

fix_exec_perms_dir "${JAVA_HOME_CONF}/bin"
[[ -n "${MYSQL_BASE_BIN:-}" ]] && fix_exec_perms_dir "${MYSQL_BASE_BIN}"
[[ -n "${MYSQL_BIN:-}"      ]] && fix_exec_perms_dir "${MYSQL_BIN}"
[[ -n "${REDIS_BIN:-}"      ]] && fix_exec_perms_dir "${REDIS_BIN}"
if [[ -d "/server/redis" ]]; then
  find /server/redis -type d -name bin -exec sh -c '
    chmod 755 "$1" 2>/dev/null || true
    find "$1" -maxdepth 1 -type f -exec chmod a+x {} + 2>/dev/null || true
  ' _ {} \; 2>/dev/null || true
fi

info "处理完成。请重新登录或执行: source ${PROFILED_FILE} 使全局 alias/环境变量生效。"
if [[ "${USE_SYSTEM_HOSTS}" -eq 0 ]]; then
  info "当前使用本地 hosts 文件：${TARGET_HOSTS_FILE}。如需系统全局解析，请以 root/sudo 运行本脚本以写入 /etc/hosts。"
fi

set +u 2>/dev/null || true
exit 0