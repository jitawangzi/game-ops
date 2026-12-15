#!/usr/bin/env bash
set -Eeuo pipefail

# ========================= 可配置参数 =========================
# 建议优先 SSH（更可能支持 upload-archive）。如 SSH 不在 3800，请改为 22/2222 等实际端口。
REPO_URL="${REPO_URL:-ssh://git@10.1.10.103:22/Project-Party/src.git}"
SUBPATH="${SUBPATH:-src/First_party/program/tools/Server/output/xml/data}"
BRANCH="${BRANCH:-Branch_West}"

DST_DIRS=(
  "/server/game/gameserver/xml"
  "/server/game/2gameserver/xml"
)

STATE_FILE="${STATE_FILE:-/var/lib/updategit/archive.last}"

NICE="${NICE:-nice -n 10}"
IONICE="${IONICE:-ionice -c2 -n7}"
TIMEOUT_ARCHIVE="${TIMEOUT_ARCHIVE:-10m}"

LOG_FILE_DEFAULT="/var/log/updategit_archive.log"
LOCK_FILE_DEFAULT="/run/lock/updategit_archive.lock"

RSYNC_OPTS="${RSYNC_OPTS:--a --delete --inplace --no-perms}"

LOAD_ETC_PROFILE="${LOAD_ETC_PROFILE:-false}"
LOAD_USER_PROFILE="${LOAD_USER_PROFILE:-false}"
DEBUG="${DEBUG:-0}"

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

safe_source_profiles() {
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

check_upload_archive() {
  timeout 30s git_cmd archive --remote="$REPO_URL" --list >/dev/null 2>&1
}

get_remote_head_sha() {
  if [[ -z "${BRANCH:-}" ]]; then
    BRANCH="$(detect_default_branch)"
    log "Detected default branch: $BRANCH"
  fi
  git_cmd ls-remote "$REPO_URL" "refs/heads/$BRANCH" | awk '{print $1}' | head -n1
}

sync_snapshot() {
  local tmp="$1"
  local src="$tmp/$SUBPATH"

  if ! $NICE $IONICE timeout -k 2m "$TIMEOUT_ARCHIVE" \
    git_cmd archive --remote="$REPO_URL" "refs/heads/$BRANCH" "$SUBPATH" | tar -x -C "$tmp"; then
    log "ERROR: git archive failed. For HTTP(S), GitLab often disables 'upload-archive'. Prefer SSH or enable it server-side."
    exit 2
  fi

  if [[ ! -d "$src" ]]; then
    log "ERROR: Extracted source '$src' not found. Check SUBPATH correctness."
    exit 1
  fi

  for d in "${DST_DIRS[@]}"; do
    mkdir -p "$d"
    $NICE $IONICE rsync $RSYNC_OPTS "$src/" "$d/"
  done
  log "Synced snapshot of '$SUBPATH' to: ${DST_DIRS[*]}"
}

main() {
  need_cmd "$GIT_BIN"; need_cmd rsync; need_cmd tar; need_cmd flock; need_cmd timeout
  safe_source_profiles

  exec 9>"$LOCK_FILE"
  if ! flock -n 9; then
    log "Another run in progress. Exit."
    exit 0
  fi

  log "===== Remote archive update start ====="

  # 可达性与分支
  if ! git_cmd ls-remote --exit-code "$REPO_URL" HEAD >/dev/null 2>&1; then
    log "ERROR: Cannot reach repository: $REPO_URL"
    log "Hint: If using SSH, confirm the SSH service and port (ssh -p <port> git@host -T). For HTTP private repos, configure credentials."
    exit 1
  fi
  if [[ -z "${BRANCH:-}" ]]; then
    BRANCH="$(detect_default_branch)"
    log "Detected default branch: $BRANCH"
  fi
  if ! branch_exists; then
    log "ERROR: Branch '$BRANCH' does not exist on remote."
    exit 1
  fi

  # upload-archive 能力
  if ! check_upload_archive; then
    log "ERROR: Remote does not support 'git upload-archive' for URL: $REPO_URL"
    log "Tips: Use SSH URL or enable upload-archive on GitLab for HTTP."
    exit 2
  fi

  local new_sha old_sha tmp
  new_sha="$(get_remote_head_sha)"
  if [[ -z "$new_sha" ]]; then
    log "ERROR: Failed to resolve remote HEAD SHA."
    exit 1
  fi

  mkdir -p "$(dirname "$STATE_FILE")" 2>/dev/null || true
  if [[ -f "$STATE_FILE" ]]; then
    old_sha="$(cat "$STATE_FILE" 2>/dev/null || true)"
  else
    old_sha=""
  fi

  if [[ -n "$old_sha" && "$old_sha" == "$new_sha" ]]; then
    log "No commit change on $BRANCH. Skip."
    log "===== Remote archive update done (no change) ====="
    exit 0
  fi

  tmp="$(mktemp -d)"
  trap 'rm -rf "$tmp"' EXIT

  sync_snapshot "$tmp"

  echo "$new_sha" > "$STATE_FILE"
  log "Updated state to $new_sha"
  log "===== Remote archive update done ====="
}

main "$@"
