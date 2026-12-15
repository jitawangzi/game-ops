#!/usr/bin/env bash
set -Eeuo pipefail

# ========================= 可配置参数 =========================
REPO_URL="${REPO_URL:-http://10.1.10.103:3800/Project-Party/src.git}"
REPO_DIR="${REPO_DIR:-/server/game/git_sparse}"   # 本地仓库目录
SUBPATH="${SUBPATH:-src/First_party/program/tools/Server/output/xml/data}"
BRANCH="${BRANCH:-Branch_West}"

DST_DIRS=(
  "/server/game/gameserver/xml"
  "/server/game/2gameserver/xml"
)

# 资源与限速
NICE="${NICE:-nice -n 10}"
IONICE="${IONICE:-ionice -c2 -n7}"
TIMEOUT_FETCH="${TIMEOUT_FETCH:-10m}"
FETCH_DEPTH="${FETCH_DEPTH:-50}"

# 日志与锁
LOG_FILE_DEFAULT="/var/log/updategit_sparse.log"
LOCK_FILE_DEFAULT="/run/lock/updategit_sparse.lock"

# rsync 选项（兼容老版 rsync）
RSYNC_OPTS="${RSYNC_OPTS:--a --delete --inplace --no-perms}"

# 是否加载 /etc/profile 与 ~/.bash_profile（可能含有问题的脚本，默认禁用）
LOAD_ETC_PROFILE="${LOAD_ETC_PROFILE:-false}"
LOAD_USER_PROFILE="${LOAD_USER_PROFILE:-false}"

# DEBUG=1 时打印到终端且开启 set -x
DEBUG="${DEBUG:-0}"

# 可指定更高版本 Git 的路径（如 RHSCL 的 rh-git227）
GIT_BIN="${GIT_BIN:-git}"
# ============================================================

umask 022

# -------- logging & lock setup --------
LOG_FILE="$LOG_FILE_DEFAULT"
mkdir -p "$(dirname "$LOG_FILE")" 2>/dev/null || true
if ! touch "$LOG_FILE" 2>/dev/null; then
  LOG_FILE="/tmp/$(basename "$LOG_FILE_DEFAULT")"
  mkdir -p "$(dirname "$LOG_FILE")"; touch "$LOG_FILE"
fi

LOCK_FILE="$LOCK_FILE_DEFAULT"
mkdir -p "$(dirname "$LOCK_FILE")" 2>/dev/null || true
if ! : >"$LOCK_FILE" 2>/dev/null; then
  LOCK_FILE="/tmp/$(basename "$LOCK_FILE_DEFAULT")"
  : >"$LOCK_FILE"
fi

if [[ "$DEBUG" == "1" || -t 1 ]]; then
  set -x
  exec > >(tee -a "$LOG_FILE") 2>&1
else
  exec >>"$LOG_FILE" 2>&1
fi

log() { printf '[%s] %s\n' "$(date '+%F %T')" "$*"; }

need_cmd() { command -v "$1" >/dev/null 2>&1 || { echo "FATAL: missing command: $1" >&2; exit 127; }; }

git_cmd() { "$GIT_BIN" "$@"; }

git_version_ge() { # usage: git_version_ge 2.25.0
  local gv v1 v2 IFS=.
  gv="$(git_cmd version | awk '{print $3}' | sed 's/^v//')"
  read -r -a v1 <<<"$gv"; read -r -a v2 <<<"$1"
  for i in 0 1 2; do
    local a=${v1[i]:-0} b=${v2[i]:-0}
    ((a>b)) && return 0
    ((a<b)) && return 1
  done
  return 0
}

safe_source_profiles() {
  # 暂时关闭 -u，避免 profile 内未定义变量导致脚本退出
  set +u
  $LOAD_ETC_PROFILE && [[ -f /etc/profile ]] && . /etc/profile || true
  $LOAD_USER_PROFILE && [[ -f ~/.bash_profile ]] && . ~/.bash_profile || true
  set -u
}

detect_default_branch() {
  local out ref
  if out=$(git_cmd ls-remote --symref "$REPO_URL" HEAD 2>/dev/null) && ref=$(echo "$out" | awk '/^ref:/ {print $2}' | sed 's#refs/heads/##'); then
    echo "$ref"
  else
    if git_cmd ls-remote --exit-code "$REPO_URL" refs/heads/main >/dev/null 2>&1; then
      echo "main"; else echo "master"; fi
  fi
}

branch_exists() {
  git_cmd ls-remote --exit-code "$REPO_URL" "refs/heads/$BRANCH" >/dev/null 2>&1
}

clone_repo_new_sparse() {
  log "Cloning (new sparse) into $REPO_DIR ..."
  rm -rf "$REPO_DIR"
  mkdir -p "$(dirname "$REPO_DIR")"
  export GIT_TERMINAL_PROMPT=0

  # 先尝试 partial clone（若服务端不支持，会失败，转普通浅克隆）
  if ! $NICE $IONICE git_cmd clone --sparse --single-branch -b "$BRANCH" --depth=1 --filter=blob:none "$REPO_URL" "$REPO_DIR"; then
    log "Partial clone unsupported. Falling back to shallow single-branch clone."
    $NICE $IONICE git_cmd clone --sparse --single-branch -b "$BRANCH" --depth=1 "$REPO_URL" "$REPO_DIR"
  fi

  git_cmd -C "$REPO_DIR" config fetch.prune true || true
  git_cmd -C "$REPO_DIR" config pull.ff only || true
  git_cmd -C "$REPO_DIR" config gc.auto 0 || true

  git_cmd -C "$REPO_DIR" sparse-checkout init --cone
  git_cmd -C "$REPO_DIR" sparse-checkout set --cone "$SUBPATH"
}

clone_repo_legacy_sparse() {
  log "Cloning (legacy sparse) into $REPO_DIR ..."
  rm -rf "$REPO_DIR"
  mkdir -p "$(dirname "$REPO_DIR")"
  export GIT_TERMINAL_PROMPT=0

  $NICE $IONICE git_cmd clone --single-branch -b "$BRANCH" --depth=1 "$REPO_URL" "$REPO_DIR"

  # 旧式稀疏检出
  git_cmd -C "$REPO_DIR" config core.sparseCheckout true
  mkdir -p "$REPO_DIR/.git/info"
  printf "%s/\n" "$SUBPATH" > "$REPO_DIR/.git/info/sparse-checkout"
  git_cmd -C "$REPO_DIR" read-tree -mu HEAD || true

  git_cmd -C "$REPO_DIR" config fetch.prune true || true
  git_cmd -C "$REPO_DIR" config pull.ff only || true
  git_cmd -C "$REPO_DIR" config gc.auto 0 || true
}

ensure_repo_ready() {
  if [[ -z "${BRANCH:-}" ]]; then
    BRANCH="$(detect_default_branch)"
    log "Detected default branch: $BRANCH"
  fi
  if ! branch_exists; then
    log "ERROR: Branch '$BRANCH' does not exist on remote $REPO_URL"
    exit 1
  fi

  if [[ ! -d "$REPO_DIR/.git" ]]; then
    if git_version_ge 2.25.0; then
      clone_repo_new_sparse
    else
      log "Git too old for 'git sparse-checkout'. Using legacy sparse mode."
      clone_repo_legacy_sparse
    fi
  else
    git_cmd -C "$REPO_DIR" remote set-url origin "$REPO_URL" || true
    git_cmd -C "$REPO_DIR" config fetch.prune true || true
    git_cmd -C "$REPO_DIR" config pull.ff only || true
    git_cmd -C "$REPO_DIR" config gc.auto 0 || true
    if git_version_ge 2.25.0; then
      git_cmd -C "$REPO_DIR" sparse-checkout init --cone >/dev/null 2>&1 || true
      git_cmd -C "$REPO_DIR" sparse-checkout set --cone "$SUBPATH"
    else
      git_cmd -C "$REPO_DIR" config core.sparseCheckout true || true
      mkdir -p "$REPO_DIR/.git/info"
      printf "%s/\n" "$SUBPATH" > "$REPO_DIR/.git/info/sparse-checkout"
      git_cmd -C "$REPO_DIR" read-tree -mu HEAD || true
    fi
    # 切到目标分支
    if ! git_cmd -C "$REPO_DIR" rev-parse --abbrev-ref HEAD | grep -qx "$BRANCH"; then
      git_cmd -C "$REPO_DIR" fetch origin "$BRANCH" --depth="$FETCH_DEPTH" || true
      git_cmd -C "$REPO_DIR" checkout -f -B "$BRANCH" "origin/$BRANCH" || git_cmd -C "$REPO_DIR" checkout -f "$BRANCH" || true
    fi
  fi

  # SUBPATH 存在性提示
  if ! git_cmd -C "$REPO_DIR" ls-tree -d --name-only HEAD -- "$SUBPATH" >/dev/null 2>&1; then
    log "Warning: '$SUBPATH' not present at current HEAD. Will proceed; may sync nothing."
  fi
}

sync_if_changed() {
  local old new
  old="$(git_cmd -C "$REPO_DIR" rev-parse HEAD 2>/dev/null || echo "")"

  export GIT_TERMINAL_PROMPT=0
  if ! $NICE $IONICE timeout -k 2m "$TIMEOUT_FETCH" git_cmd -C "$REPO_DIR" fetch origin "$BRANCH" --depth="$FETCH_DEPTH"; then
    log "ERROR: git fetch failed."
    exit 1
  fi

  git_cmd -C "$REPO_DIR" reset --hard "origin/$BRANCH"

  new="$(git_cmd -C "$REPO_DIR" rev-parse HEAD 2>/dev/null || echo "")"
  if [[ -n "$old" && "$old" == "$new" ]]; then
    log "No commit change. Skip."
    return 0
  fi

  local need_sync=1
  if [[ -n "$old" ]]; then
    if git_cmd -C "$REPO_DIR" diff --name-only "$old" "$new" -- "$SUBPATH/" 2>/dev/null | grep -q .; then
      need_sync=1
    else
      need_sync=0
    fi
  fi

  if (( need_sync == 0 )); then
    log "No changes under '$SUBPATH'. Skip rsync."
    return 0
  fi

  for d in "${DST_DIRS[@]}"; do
    mkdir -p "$d"
    $NICE $IONICE rsync $RSYNC_OPTS "$REPO_DIR/$SUBPATH/" "$d/"
  done
  log "Synced '$SUBPATH' to: ${DST_DIRS[*]}"
}

main() {
  need_cmd "$GIT_BIN"; need_cmd rsync; need_cmd flock; need_cmd timeout
  safe_source_profiles

  exec 9>"$LOCK_FILE"
  if ! flock -n 9; then
    log "Another run in progress. Exit."
    exit 0
  fi

  log "===== Sparse update start ====="

  # 远端可达检查（HTTP 或 SSH）
  if ! git_cmd ls-remote --exit-code "$REPO_URL" HEAD >/dev/null 2>&1; then
    log "ERROR: Cannot reach repository: $REPO_URL"
    log "Hint: If using SSH, confirm the SSH port (ssh -p <port> git@host -T). For HTTP private repos, configure credentials."
    exit 1
  fi

  ensure_repo_ready
  sync_if_changed
  log "===== Sparse update done ====="
}

main "$@"
