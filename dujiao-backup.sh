#!/usr/bin/env bash
set -Eeuo pipefail
umask 077

readonly PROGRAM_NAME="Server Backup Manager"
readonly VERSION="1.5.0"
readonly REPOSITORY_URL="https://github.com/a06342637/ali-oss"
readonly RAW_SCRIPT_URL="https://raw.githubusercontent.com/a06342637/ali-oss/main/dujiao-backup.sh"
readonly INSTALL_DIR="/opt/dujiao-backup"
readonly INSTALLED_SCRIPT="$INSTALL_DIR/dujiao-backup.sh"
readonly CONFIG_FILE="$INSTALL_DIR/config.conf"
readonly LOG_DIR="$INSTALL_DIR/logs"
readonly LOG_FILE="$LOG_DIR/dujiao-backup.log"
readonly BACKUP_DIR="$INSTALL_DIR/backups"
readonly KEY_DIR="$INSTALL_DIR/keys"
readonly STATE_DIR="$INSTALL_DIR/state"
readonly HISTORY_FILE="$STATE_DIR/backup-history.tsv"
readonly TMP_DIR="$INSTALL_DIR/tmp"
readonly LOCK_FILE="/run/lock/dujiao-backup.lock"
readonly COMMAND_LINK="/usr/local/bin/dujiao-backup"
readonly SERVICE_FILE="/etc/systemd/system/dujiao-backup.service"
readonly TIMER_FILE="/etc/systemd/system/dujiao-backup.timer"
readonly OSSUTIL_VERSION="2.3.0"
readonly LOG_MAX_BYTES="10485760"
readonly LOG_ROTATIONS="5"

SELF_PATH="$(readlink -f "${BASH_SOURCE[0]}")"
CURRENT_STEP="启动程序"
LOG_CAPTURED=0
LOG_CAPTURE_PID=""
ERROR_HANDLED=0
ACTIVE_PARTIAL=""
CREATED_ARCHIVE=""
PENDING_ARCHIVE=""
ACTIVE_BACKUP_RUN=0
ACTIVE_RUN_ID=""
ACTIVE_RUN_STARTED=""
declare -a TEMP_PATHS=()

CONFIG_VERSION="1"
BACKUP_TYPE="dujiao"
APP_DIR="/opt/dujiao-next"
DEPLOY_MODE=""
COMPOSE_FILE=""
DB_FILE=""
PG_CONTAINER="dujiaonext-postgres"
DUJIAO_CONTAINER=""
DUJIAO_CONFIG_FILE=""
DUJIAO_UPLOAD_DIR=""
KOMARI_CONTAINER="komari"
KOMARI_DATA_DIR="/komari/data"
KOMARI_DB_FILE="/komari/data/komari.db"
KOMARI_MODE="docker"
NEZHA_MODE="docker"
NEZHA_DASHBOARD_DIR="/opt/nezha/dashboard"
NEZHA_DATA_DIR="/opt/nezha/dashboard/data"
NEZHA_CONTAINER="nezha-dashboard"
NEZHA_SERVICE="nezha-dashboard"
CUSTOM_DIR_NAME="自定义目录"
CUSTOM_DIR="/var/www"
MYSQL_TASK_NAME="MySQL 数据库"
MYSQL_MODE="host"
MYSQL_CONNECTION="tcp"
MYSQL_HOST="127.0.0.1"
MYSQL_PORT="3306"
MYSQL_SOCKET="/run/mysqld/mysqld.sock"
MYSQL_CONTAINER=""
MYSQL_USER="root"
MYSQL_PASSWORD=""
MYSQL_DATABASE_MODE="selected"
MYSQL_DATABASES=""
MAX_BACKUPS="100"
OSS_ENABLED="0"
OSS_ACCESS_KEY_ID=""
OSS_ACCESS_KEY_SECRET=""
OSS_REGION=""
OSS_ENDPOINT=""
OSS_BUCKET=""
OSS_PREFIX=""
OSS_VERSIONING_ENABLED="0"
OSS_DELETE_ALL_VERSIONS="0"
SFTP_ENABLED="0"
SFTP_HOST=""
SFTP_PORT="22"
SFTP_USER="root"
SFTP_REMOTE_DIR="/root/server-backups"
SFTP_KEY_FILE="$KEY_DIR/sftp_ed25519"
SFTP_KNOWN_HOSTS="$KEY_DIR/known_hosts"
TIMER_ENABLED="0"
TIMER_DAYS="0"
TIMER_HOURS="6"
TIMER_MINUTES="0"

now() { date --iso-8601=seconds; }

write_log_only() {
  local line="$1"
  if [[ "$LOG_CAPTURED" -eq 0 && -d "$LOG_DIR" && ! -L "$LOG_DIR" \
    && -f "$LOG_FILE" && ! -L "$LOG_FILE" ]]; then
    printf '%s\n' "$line" >> "$LOG_FILE" 2>/dev/null || true
  fi
}

log_message() {
  local level="$1"
  local line
  shift
  line="[$(now)] [$level] $*"
  printf '%s\n' "$line"
  write_log_only "$line"
}

info() { log_message "INFO" "$*"; }

warn() { log_message "WARN" "$*"; }

success() { log_message "SUCCESS" "$*"; }

error() { log_message "ERROR" "$*" >&2; }

heading() {
  printf '\n============================================================\n'
  printf '%s\n' "$*"
  printf '============================================================\n'
}

die() {
  ERROR_HANDLED=1
  error "失败原因：$*"
  exit 1
}

on_error() {
  local rc="$1"
  local line_no="$2"
  local failed_command="$3"
  set +e
  if [[ "$ERROR_HANDLED" -eq 0 ]]; then
    ERROR_HANDLED=1
    error "失败原因：$CURRENT_STEP"
    error "详细信息：退出码 $rc，第 $line_no 行，命令：$failed_command"
  fi
  exit "$rc"
}

finish_log_capture() {
  local capture_pid="${LOG_CAPTURE_PID:-}"
  [[ "$LOG_CAPTURED" -eq 1 ]] || return 0
  # 先恢复并关闭写入日志管道的描述符，再等待 tee 排空全部内容。
  # 这样子命令返回主菜单前，最后一条日志一定已经显示并写入磁盘。
  exec 1>&6 2>&7
  exec 6>&- 7>&-
  LOG_CAPTURED=0
  LOG_CAPTURE_PID=""
  if [[ -n "$capture_pid" ]]; then
    wait "$capture_pid" 2>/dev/null || true
  fi
}

cleanup() {
  local path
  set +e
  if [[ "$ACTIVE_BACKUP_RUN" -eq 1 ]]; then
    finish_backup_history "failed" "$CREATED_ARCHIVE" "$CURRENT_STEP"
  fi
  if [[ -n "$ACTIVE_PARTIAL" && "$ACTIVE_PARTIAL" == "$BACKUP_DIR"/.*.partial ]]; then
    rm -f -- "$ACTIVE_PARTIAL"
  fi
  if [[ -n "$PENDING_ARCHIVE" && "$PENDING_ARCHIVE" == "$BACKUP_DIR/"* ]] \
    && valid_supported_archive_name "${PENDING_ARCHIVE##*/}" \
    && [[ "$PENDING_ARCHIVE" == "$BACKUP_DIR/${PENDING_ARCHIVE##*/}" ]]; then
    rm -f -- "$PENDING_ARCHIVE"
  fi
  for path in "${TEMP_PATHS[@]:-}"; do
    case "$path" in
      "$TMP_DIR"/*|/tmp/dujiao-backup-*) rm -rf -- "$path" ;;
    esac
  done
  finish_log_capture
}

trap 'on_error "$?" "$LINENO" "$BASH_COMMAND"' ERR
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

register_temp() { TEMP_PATHS+=("$1"); }

sanitize_history_field() {
  local value="$1"
  value="${value//$'\t'/ }"
  value="${value//$'\r'/ }"
  value="${value//$'\n'/ }"
  printf '%s' "$value"
}

backup_task_name() {
  case "$BACKUP_TYPE" in
    dujiao) printf 'Dujiao-Next 发卡完整备份' ;;
    komari) printf 'Komari 探针完整备份' ;;
    nezha) printf '哪吒 Dashboard 在线备份（不含 TSDB）' ;;
    directory) printf '%s' "$CUSTOM_DIR_NAME" ;;
    mysql) printf '%s' "$MYSQL_TASK_NAME" ;;
    *) printf '未知任务' ;;
  esac
}
backup_targets_label() {
  local value="本地"
  [[ "$OSS_ENABLED" -eq 0 ]] || value="$value + OSS"
  [[ "$SFTP_ENABLED" -eq 0 ]] || value="$value + SFTP"
  printf '%s' "$value"
}

record_backup_history() {
  local status="$1"
  local archive="$2"
  local details="$3"
  local archive_name="-" archive_size="0" temporary line_count
  [[ -d "$STATE_DIR" && ! -L "$STATE_DIR" && ! -L "$HISTORY_FILE" ]] || return 0
  if [[ -n "$archive" && -f "$archive" ]]; then
    archive_name="$(basename "$archive")"
    archive_size="$(stat -c %s "$archive" 2>/dev/null || printf '0')"
  fi
  touch "$HISTORY_FILE" 2>/dev/null || return 0
  chmod 0600 "$HISTORY_FILE" 2>/dev/null || true
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
    "$(sanitize_history_field "$ACTIVE_RUN_ID")" \
    "$(sanitize_history_field "$ACTIVE_RUN_STARTED")" \
    "$(now)" \
    "$(sanitize_history_field "$BACKUP_TYPE")" \
    "$(sanitize_history_field "$status")" \
    "$(sanitize_history_field "$archive_name")" \
    "$archive_size" \
    "$(sanitize_history_field "$(backup_targets_label)")" \
    "$(sanitize_history_field "$details")" \
    "$(sanitize_history_field "$(backup_task_name)")" >> "$HISTORY_FILE" || return 0
  line_count="$(wc -l < "$HISTORY_FILE" 2>/dev/null || printf '0')"
  if [[ "$line_count" -gt 2000 ]]; then
    temporary="$HISTORY_FILE.new.$$"
    tail -n 1000 "$HISTORY_FILE" > "$temporary" 2>/dev/null \
      && chmod 0600 "$temporary" \
      && mv -f -- "$temporary" "$HISTORY_FILE"
    rm -f -- "$temporary" 2>/dev/null || true
  fi
}

begin_backup_history() {
  ACTIVE_RUN_ID="$(date +%Y%m%d%H%M%S)-$$"
  ACTIVE_RUN_STARTED="$(now)"
  ACTIVE_BACKUP_RUN=1
  CREATED_ARCHIVE=""
}

finish_backup_history() {
  local status="$1"
  local archive="$2"
  local details="$3"
  [[ "$ACTIVE_BACKUP_RUN" -eq 1 ]] || return 0
  ACTIVE_BACKUP_RUN=0
  record_backup_history "$status" "$archive" "$details"
}

require_root() {
  [[ "$(id -u)" -eq 0 ]] || die "请使用 root 用户运行。"
}

require_tty() {
  [[ -r /dev/tty ]] || die "此操作需要交互式终端，请直接在 SSH 或宝塔终端中运行。"
}

ensure_runtime_dirs() {
  local path
  for path in "$INSTALL_DIR" "$LOG_DIR" "$BACKUP_DIR" "$KEY_DIR" "$STATE_DIR" "$TMP_DIR"; do
    [[ ! -L "$path" ]] || die "运行目录不能是符号链接：$path"
  done
  install -d -o root -g root -m 0700 \
    "$INSTALL_DIR" "$LOG_DIR" "$BACKUP_DIR" "$KEY_DIR" "$STATE_DIR" "$TMP_DIR"
  [[ ! -L "$LOG_FILE" ]] || die "日志文件不能是符号链接：$LOG_FILE"
  [[ ! -L "$HISTORY_FILE" ]] || die "历史记录文件不能是符号链接：$HISTORY_FILE"
  touch "$LOG_FILE" "$HISTORY_FILE"
  chown root:root "$LOG_FILE" "$HISTORY_FILE"
  chmod 0600 "$LOG_FILE" "$HISTORY_FILE"
}

rotate_logs_if_needed() {
  local size index
  [[ -f "$LOG_FILE" ]] || return 0
  size="$(stat -c %s "$LOG_FILE")"
  [[ "$size" -ge "$LOG_MAX_BYTES" ]] || return 0
  rm -f -- "$LOG_FILE.$LOG_ROTATIONS"
  for ((index = LOG_ROTATIONS - 1; index >= 1; index--)); do
    if [[ -f "$LOG_FILE.$index" ]]; then
      mv -f -- "$LOG_FILE.$index" "$LOG_FILE.$((index + 1))"
    fi
  done
  mv -f -- "$LOG_FILE" "$LOG_FILE.1"
  touch "$LOG_FILE"
  chown root:root "$LOG_FILE"
  chmod 0600 "$LOG_FILE"
}

start_log_capture() {
  local mode="${1:-full}"
  ensure_runtime_dirs
  [[ "$LOG_CAPTURED" -eq 0 ]] || return 0
  rotate_logs_if_needed
  if [[ "$mode" == "interactive" ]]; then
    # 交互提示必须与标题、状态信息走同一个同步终端通道。
    # 日志消息仍由 write_log_only() 逐行写入日志，避免后台 tee
    # 延迟输出后插入下一条提示，造成菜单缺行、错位或内容粘连。
    exec > /dev/tty 2>&1
    return 0
  fi
  [[ "$mode" == "full" ]] || die "未知日志捕获模式：$mode"
  exec 6>&1 7>&2
  exec > >(tee -a "$LOG_FILE") 2>&1
  LOG_CAPTURE_PID="$!"
  LOG_CAPTURED=1
  [[ "$LOG_CAPTURE_PID" =~ ^[0-9]+$ ]] || die "无法启动日志同步进程。"
}

pause_for_enter() {
  if [[ -r /dev/tty ]]; then
    printf '\n按回车键继续...'
    IFS= read -r _ < /dev/tty || true
  fi
}

trim_outer_whitespace() {
  local value="$1"
  value="${value#"${value%%[![:space:]]*}"}"
  value="${value%"${value##*[![:space:]]}"}"
  printf '%s' "$value"
}

is_blank_input() {
  [[ "$1" =~ ^[[:space:]]*$ ]]
}

prompt_text() {
  local prompt_text_variable_name="$1"
  local prompt_text_message="$2"
  local prompt_text_default="$3"
  local prompt_text_required="$4"
  local prompt_text_input
  require_tty
  while true; do
    if [[ "$prompt_text_required" -eq 1 && -n "$prompt_text_default" ]]; then
      printf '%s（参考值：%s，必须输入）: ' "$prompt_text_message" "$prompt_text_default"
    elif [[ "$prompt_text_required" -eq 1 ]]; then
      printf '%s（必须输入）: ' "$prompt_text_message"
    elif [[ -n "$prompt_text_default" ]]; then
      printf '%s [%s，直接回车使用]: ' "$prompt_text_message" "$prompt_text_default"
    else
      printf '%s: ' "$prompt_text_message"
    fi
    IFS= read -r prompt_text_input < /dev/tty
    prompt_text_input="$(trim_outer_whitespace "$prompt_text_input")"
    if [[ "$prompt_text_required" -eq 1 ]] && is_blank_input "$prompt_text_input"; then
      printf '此项必须输入有效内容，空值或纯空格无效，请重新输入。\n'
      continue
    fi
    if [[ "$prompt_text_required" -eq 0 ]] && is_blank_input "$prompt_text_input"; then
      prompt_text_input="$prompt_text_default"
    fi
    printf -v "$prompt_text_variable_name" '%s' "$prompt_text_input"
    return 0
  done
}

prompt_secret() {
  local prompt_secret_variable_name="$1"
  local prompt_secret_message="$2"
  local prompt_secret_existing="$3"
  local prompt_secret_input
  require_tty
  while true; do
    if [[ -n "$prompt_secret_existing" ]]; then
      printf '%s（已有保存值，本次仍必须重新输入）: ' "$prompt_secret_message"
    else
      printf '%s（必须输入）: ' "$prompt_secret_message"
    fi
    IFS= read -r -s prompt_secret_input < /dev/tty
    printf '\n'
    if is_blank_input "$prompt_secret_input"; then
      printf '此项必须输入有效内容，空值或纯空格无效，请重新输入。\n'
      continue
    fi
    printf -v "$prompt_secret_variable_name" '%s' "$prompt_secret_input"
    return 0
  done
}

prompt_yes_no() {
  local prompt_yes_no_variable_name="$1"
  local prompt_yes_no_message="$2"
  local prompt_yes_no_default="$3"
  local prompt_yes_no_suffix prompt_yes_no_answer
  require_tty
  [[ "$prompt_yes_no_default" == "1" ]] \
    && prompt_yes_no_suffix="y/n，建议 y，必须输入" \
    || prompt_yes_no_suffix="y/n，建议 n，必须输入"
  while true; do
    printf '%s [%s]: ' "$prompt_yes_no_message" "$prompt_yes_no_suffix"
    IFS= read -r prompt_yes_no_answer < /dev/tty
    prompt_yes_no_answer="$(trim_outer_whitespace "$prompt_yes_no_answer")"
    prompt_yes_no_answer="${prompt_yes_no_answer,,}"
    case "$prompt_yes_no_answer" in
      y|yes|1|是)
        printf -v "$prompt_yes_no_variable_name" '%s' "1"
        return 0
        ;;
      n|no|0|否)
        printf -v "$prompt_yes_no_variable_name" '%s' "0"
        return 0
        ;;
      *) printf '必须明确输入 y 或 n，空值或纯空格无效。\n' ;;
    esac
  done
}

prompt_choice() {
  local prompt_choice_variable_name="$1"
  local prompt_choice_message="$2"
  local prompt_choice_minimum="$3"
  local prompt_choice_maximum="$4"
  local prompt_choice_default="$5"
  local prompt_choice_use_default="${6:-0}"
  local prompt_choice_input
  require_tty
  while true; do
    if [[ "$prompt_choice_use_default" -eq 1 ]]; then
      printf '%s [%s，直接回车使用]: ' "$prompt_choice_message" "$prompt_choice_default"
    else
      printf '%s（参考值：%s，必须输入）: ' "$prompt_choice_message" "$prompt_choice_default"
    fi
    IFS= read -r prompt_choice_input < /dev/tty
    prompt_choice_input="$(trim_outer_whitespace "$prompt_choice_input")"
    if [[ -z "$prompt_choice_input" && "$prompt_choice_use_default" -eq 1 ]]; then
      prompt_choice_input="$prompt_choice_default"
    fi
    if validate_uint_between "$prompt_choice_input" "$prompt_choice_minimum" "$prompt_choice_maximum"; then
      printf -v "$prompt_choice_variable_name" '%s' "$prompt_choice_input"
      return 0
    fi
    printf '必须输入 %s 到 %s 之间的数字，空值或纯空格无效。\n' \
      "$prompt_choice_minimum" "$prompt_choice_maximum"
  done
}

prompt_uint_range() {
  local prompt_uint_variable_name="$1"
  local prompt_uint_message="$2"
  local prompt_uint_default="$3"
  local prompt_uint_maximum="$4"
  local prompt_uint_input
  require_tty
  while true; do
    printf '%s（参考值：%s，必须输入）: ' "$prompt_uint_message" "$prompt_uint_default"
    IFS= read -r prompt_uint_input < /dev/tty
    prompt_uint_input="$(trim_outer_whitespace "$prompt_uint_input")"
    if validate_uint_between "$prompt_uint_input" 0 "$prompt_uint_maximum"; then
      printf -v "$prompt_uint_variable_name" '%s' "$prompt_uint_input"
      return 0
    fi
    printf '必须输入 0 到 %s 之间的整数，空值或纯空格无效。\n' \
      "$prompt_uint_maximum"
  done
}

set_config_defaults() {
  CONFIG_VERSION="1"
  BACKUP_TYPE="dujiao"
  APP_DIR="/opt/dujiao-next"
  DEPLOY_MODE=""
  COMPOSE_FILE=""
  DB_FILE=""
  PG_CONTAINER="dujiaonext-postgres"
  DUJIAO_CONTAINER=""
  DUJIAO_CONFIG_FILE=""
  DUJIAO_UPLOAD_DIR=""
  KOMARI_CONTAINER="komari"
  KOMARI_DATA_DIR="/komari/data"
  KOMARI_DB_FILE="/komari/data/komari.db"
  KOMARI_MODE="docker"
  NEZHA_MODE="docker"
  NEZHA_DASHBOARD_DIR="/opt/nezha/dashboard"
  NEZHA_DATA_DIR="/opt/nezha/dashboard/data"
  NEZHA_CONTAINER="nezha-dashboard"
  NEZHA_SERVICE="nezha-dashboard"
  CUSTOM_DIR_NAME="自定义目录"
  CUSTOM_DIR="/var/www"
  MYSQL_TASK_NAME="MySQL 数据库"
  MYSQL_MODE="host"
  MYSQL_CONNECTION="tcp"
  MYSQL_HOST="127.0.0.1"
  MYSQL_PORT="3306"
  MYSQL_SOCKET="/run/mysqld/mysqld.sock"
  MYSQL_CONTAINER=""
  MYSQL_USER="root"
  MYSQL_PASSWORD=""
  MYSQL_DATABASE_MODE="selected"
  MYSQL_DATABASES=""
  MAX_BACKUPS="100"
  OSS_ENABLED="0"
  OSS_ACCESS_KEY_ID=""
  OSS_ACCESS_KEY_SECRET=""
  OSS_REGION=""
  OSS_ENDPOINT=""
  OSS_BUCKET=""
  OSS_PREFIX=""
  OSS_VERSIONING_ENABLED="0"
  OSS_DELETE_ALL_VERSIONS="0"
  SFTP_ENABLED="0"
  SFTP_HOST=""
  SFTP_PORT="22"
  SFTP_USER="root"
  SFTP_REMOTE_DIR="/root/server-backups"
  SFTP_KEY_FILE="$KEY_DIR/sftp_ed25519"
  SFTP_KNOWN_HOSTS="$KEY_DIR/known_hosts"
  TIMER_ENABLED="0"
  TIMER_DAYS="0"
  TIMER_HOURS="6"
  TIMER_MINUTES="0"
}

load_config() {
  set_config_defaults
  [[ -f "$CONFIG_FILE" && ! -L "$CONFIG_FILE" && -r "$CONFIG_FILE" ]] || return 1
  if [[ "$(id -u)" -eq 0 ]]; then
    chown root:root "$CONFIG_FILE"
    chmod 0600 "$CONFIG_FILE"
  fi
  # shellcheck disable=SC1090
  if ! source "$CONFIG_FILE"; then
    return 1
  fi
  APP_DIR="$(normalize_absolute_path "$APP_DIR")"
  KOMARI_DATA_DIR="$(normalize_absolute_path "$KOMARI_DATA_DIR")"
  NEZHA_DASHBOARD_DIR="$(normalize_absolute_path "$NEZHA_DASHBOARD_DIR")"
  NEZHA_DATA_DIR="$(normalize_absolute_path "$NEZHA_DATA_DIR")"
  CUSTOM_DIR="$(normalize_absolute_path "$CUSTOM_DIR")"
  [[ -z "$MYSQL_SOCKET" ]] || MYSQL_SOCKET="$(normalize_absolute_path "$MYSQL_SOCKET")"
  SFTP_REMOTE_DIR="$(normalize_absolute_path "$SFTP_REMOTE_DIR")"
  [[ "$OSS_DELETE_ALL_VERSIONS" == "1" ]] && OSS_VERSIONING_ENABLED="1"
  # 密钥文件属于管理器内部状态，不接受配置文件改写到任意系统路径。
  SFTP_KEY_FILE="$KEY_DIR/sftp_ed25519"
  SFTP_KNOWN_HOSTS="$KEY_DIR/known_hosts"
  validate_loaded_config
  case "$BACKUP_TYPE" in
    dujiao) set_deployment_paths ;;
    komari) set_komari_paths ;;
    directory|mysql|nezha) ;;
  esac
}

write_config_value() {
  local name="$1"
  printf '%s=%q\n' "$name" "${!name}"
}

save_config() {
  ensure_runtime_dirs
  local temporary="$CONFIG_FILE.new.$$"
  CURRENT_STEP="写入配置文件"
  {
    printf '# Server Backup Manager v%s\n' "$VERSION"
    printf '# 本文件含 OSS 与数据库密钥，只允许 root 读取。请优先通过管理菜单修改。\n'
    printf '# SFTP 登录密码不会保存；这里只保存专用 SSH 私钥路径。\n\n'
    printf 'CONFIG_VERSION=%q\n' "$CONFIG_VERSION"
    write_config_value BACKUP_TYPE
    write_config_value APP_DIR
    write_config_value DEPLOY_MODE
    write_config_value COMPOSE_FILE
    write_config_value DB_FILE
    write_config_value PG_CONTAINER
    write_config_value DUJIAO_CONTAINER
    write_config_value DUJIAO_CONFIG_FILE
    write_config_value DUJIAO_UPLOAD_DIR
    write_config_value KOMARI_CONTAINER
    write_config_value KOMARI_DATA_DIR
    write_config_value KOMARI_MODE
    write_config_value NEZHA_MODE
    write_config_value NEZHA_DASHBOARD_DIR
    write_config_value NEZHA_DATA_DIR
    write_config_value NEZHA_CONTAINER
    write_config_value NEZHA_SERVICE
    write_config_value CUSTOM_DIR_NAME
    write_config_value CUSTOM_DIR
    write_config_value MYSQL_TASK_NAME
    write_config_value MYSQL_MODE
    write_config_value MYSQL_CONNECTION
    write_config_value MYSQL_HOST
    write_config_value MYSQL_PORT
    write_config_value MYSQL_SOCKET
    write_config_value MYSQL_CONTAINER
    write_config_value MYSQL_USER
    write_config_value MYSQL_PASSWORD
    write_config_value MYSQL_DATABASE_MODE
    write_config_value MYSQL_DATABASES
    write_config_value MAX_BACKUPS
    write_config_value OSS_ENABLED
    write_config_value OSS_ACCESS_KEY_ID
    write_config_value OSS_ACCESS_KEY_SECRET
    write_config_value OSS_REGION
    write_config_value OSS_ENDPOINT
    write_config_value OSS_BUCKET
    write_config_value OSS_PREFIX
    write_config_value OSS_VERSIONING_ENABLED
    write_config_value OSS_DELETE_ALL_VERSIONS
    write_config_value SFTP_ENABLED
    write_config_value SFTP_HOST
    write_config_value SFTP_PORT
    write_config_value SFTP_USER
    write_config_value SFTP_REMOTE_DIR
    write_config_value SFTP_KEY_FILE
    write_config_value SFTP_KNOWN_HOSTS
    write_config_value TIMER_ENABLED
    write_config_value TIMER_DAYS
    write_config_value TIMER_HOURS
    write_config_value TIMER_MINUTES
  } > "$temporary"
  chmod 0600 "$temporary"
  chown root:root "$temporary"
  mv -f -- "$temporary" "$CONFIG_FILE"
}

is_safe_absolute_path() {
  local path="$1"
  [[ "$path" == /* ]] || return 1
  [[ "$path" =~ ^/[A-Za-z0-9._/-]+$ ]] || return 1
  [[ "$path" != "/" && "$path" != *"/../"* && "$path" != *"/.." \
    && "$path" != *"/./"* && "$path" != *"/." && "$path" != *"//"* ]]
}

validate_uint_between() {
  local value="$1"
  local minimum="$2"
  local maximum="$3"
  [[ "$value" =~ ^(0|[1-9][0-9]*)$ && "${#value}" -le 10 ]] || return 1
  (( value >= minimum && value <= maximum ))
}

is_safe_local_absolute_path() {
  local path="$1"
  [[ "$path" == /* && "$path" != "/" ]] || return 1
  [[ "$path" != *$'\n'* && "$path" != *$'\r'* && "$path" != *$'\t'* ]] || return 1
  [[ "$path" != *"//"* && "$path" != "/.." && "$path" != ../* \
    && "$path" != *"/../"* && "$path" != *"/.." \
    && "$path" != "/." && "$path" != ./* \
    && "$path" != *"/./"* && "$path" != *"/." ]]
}

is_safe_display_name() {
  local value="$1"
  [[ -n "$value" && "${#value}" -le 80 && "$value" != *[[:cntrl:]]* ]] || return 1
  ! is_blank_input "$value"
}

valid_mysql_database_selection() {
  local value="$1" item seen=","
  local -a items
  [[ -n "$value" ]] || return 1
  [[ "$value" != ,* && "$value" != *, && "$value" != *,,* ]] || return 1
  IFS=',' read -r -a items <<< "$value"
  [[ "${#items[@]}" -gt 0 ]] || return 1
  for item in "${items[@]}"; do
    [[ "$item" =~ ^[A-Za-z0-9_.\$][A-Za-z0-9_.\$-]*$ ]] || return 1
    [[ "$item" != "information_schema" && "$item" != "performance_schema" ]] || return 1
    [[ "$seen" != *",$item,"* ]] || return 1
    seen="${seen}${item},"
  done
}

validate_loaded_config() {
  [[ "$CONFIG_VERSION" == "1" ]] || die "CONFIG_VERSION 配置无效。"
  case "$BACKUP_TYPE" in
    dujiao|komari|directory|mysql|nezha) ;;
    *) die "BACKUP_TYPE 配置必须是 dujiao、komari、directory、mysql 或 nezha。" ;;
  esac
  is_safe_absolute_path "$APP_DIR" || die "APP_DIR 必须是安全的绝对路径。"
  [[ "$PG_CONTAINER" =~ ^[A-Za-z0-9_.-]+$ ]] || die "PG_CONTAINER 配置无效。"
  [[ "$KOMARI_CONTAINER" =~ ^[A-Za-z0-9_.-]+$ ]] || die "KOMARI_CONTAINER 配置无效。"
  is_safe_absolute_path "$KOMARI_DATA_DIR" || die "KOMARI_DATA_DIR 必须是安全的绝对路径。"
  if ! validate_uint_between "$MAX_BACKUPS" 1 10000; then
    die "MAX_BACKUPS 必须是 1 到 10000。"
  fi
  [[ "$OSS_ENABLED" == "0" || "$OSS_ENABLED" == "1" ]] || die "OSS_ENABLED 配置无效。"
  [[ "$SFTP_ENABLED" == "0" || "$SFTP_ENABLED" == "1" ]] || die "SFTP_ENABLED 配置无效。"
  [[ "$OSS_VERSIONING_ENABLED" == "0" || "$OSS_VERSIONING_ENABLED" == "1" ]] || die "OSS_VERSIONING_ENABLED 配置无效。"
  [[ "$OSS_DELETE_ALL_VERSIONS" == "0" || "$OSS_DELETE_ALL_VERSIONS" == "1" ]] || die "OSS_DELETE_ALL_VERSIONS 配置无效。"
  [[ "$OSS_DELETE_ALL_VERSIONS" -eq 0 || "$OSS_VERSIONING_ENABLED" -eq 1 ]] || die "永久删除历史版本要求先启用 OSS 版本控制标记。"
  [[ "$TIMER_ENABLED" == "0" || "$TIMER_ENABLED" == "1" ]] || die "TIMER_ENABLED 配置无效。"
  validate_uint_between "$TIMER_DAYS" 0 3650 || die "TIMER_DAYS 配置无效。"
  validate_uint_between "$TIMER_HOURS" 0 23 || die "TIMER_HOURS 配置无效。"
  validate_uint_between "$TIMER_MINUTES" 0 59 || die "TIMER_MINUTES 配置无效。"
  validate_uint_between "$SFTP_PORT" 1 65535 || die "SFTP_PORT 配置无效。"
  case "$BACKUP_TYPE" in
    komari)
      [[ "$KOMARI_MODE" == docker || "$KOMARI_MODE" == binary ]] || die "KOMARI_MODE 必须是 docker 或 binary。"
      ;;
    nezha)
      [[ "$NEZHA_MODE" == docker || "$NEZHA_MODE" == systemd || "$NEZHA_MODE" == openrc ]] || die "NEZHA_MODE 必须是 docker、systemd 或 openrc。"
      is_safe_local_absolute_path "$NEZHA_DASHBOARD_DIR" || die "哪吒面板目录无效。"
      is_safe_local_absolute_path "$NEZHA_DATA_DIR" || die "哪吒数据目录无效。"
      [[ "$NEZHA_CONTAINER" =~ ^[A-Za-z0-9_.-]+$ && "$NEZHA_SERVICE" =~ ^[A-Za-z0-9_.@-]+$ ]] || die "哪吒容器或服务名无效。"
      ;;
    dujiao)
      case "$DEPLOY_MODE" in
        sqlite|postgres) ;;
        *) die "Dujiao DEPLOY_MODE 配置必须是 sqlite 或 postgres。" ;;
      esac
      ;;
    directory)
      is_safe_display_name "$CUSTOM_DIR_NAME" || die "CUSTOM_DIR_NAME 必须是 1 到 80 个可见字符。"
      is_safe_local_absolute_path "$CUSTOM_DIR" || die "CUSTOM_DIR 必须是安全的绝对路径。"
      ;;
    mysql)
      is_safe_display_name "$MYSQL_TASK_NAME" || die "MYSQL_TASK_NAME 必须是 1 到 80 个可见字符。"
      [[ "$MYSQL_MODE" == "host" || "$MYSQL_MODE" == "docker" ]] || die "MYSQL_MODE 必须是 host 或 docker。"
      [[ "$MYSQL_CONNECTION" == "tcp" || "$MYSQL_CONNECTION" == "socket" ]] || die "MYSQL_CONNECTION 必须是 tcp 或 socket。"
      [[ "$MYSQL_HOST" =~ ^[A-Za-z0-9._:-]+$ ]] || die "MYSQL_HOST 格式无效。"
      validate_uint_between "$MYSQL_PORT" 1 65535 || die "MYSQL_PORT 必须是 1 到 65535。"
      [[ "$MYSQL_USER" =~ ^[A-Za-z0-9_.@-]+$ ]] || die "MYSQL_USER 格式无效。"
      [[ "$MYSQL_PASSWORD" != *$'\n'* && "$MYSQL_PASSWORD" != *$'\r'* ]] || die "MYSQL_PASSWORD 不能包含换行符。"
      [[ "$MYSQL_DATABASE_MODE" == "selected" || "$MYSQL_DATABASE_MODE" == "business" || "$MYSQL_DATABASE_MODE" == "all" ]] \
        || die "MYSQL_DATABASE_MODE 必须是 selected、business 或 all。"
      if [[ "$MYSQL_DATABASE_MODE" != "selected" && -n "$MYSQL_DATABASES" ]]; then
        die "MYSQL_DATABASES 只有在指定数据库模式下才能填写。"
      fi
      if [[ "$MYSQL_DATABASE_MODE" == "selected" ]]; then
        valid_mysql_database_selection "$MYSQL_DATABASES" || die "MYSQL_DATABASES 必须是逗号分隔的有效数据库名称。"
      fi
      if [[ "$MYSQL_MODE" == "docker" ]]; then
        [[ "$MYSQL_CONNECTION" == "socket" ]] || die "Docker MySQL 备份必须使用容器内本地 Socket。"
        [[ "$MYSQL_CONTAINER" =~ ^[A-Za-z0-9_.-]+$ ]] || die "MYSQL_CONTAINER 配置无效。"
      elif [[ "$MYSQL_CONNECTION" == "socket" ]]; then
        is_safe_absolute_path "$MYSQL_SOCKET" || die "MYSQL_SOCKET 必须是安全的绝对路径。"
      fi
      ;;
  esac
  if [[ "$TIMER_ENABLED" -eq 1 ]]; then
    [[ "$((TIMER_DAYS * 86400 + TIMER_HOURS * 3600 + TIMER_MINUTES * 60))" -ge 60 ]] || die "启用定时时，间隔不能全部为 0。"
  fi
}

normalize_oss_prefix() {
  local prefix="$1"
  while [[ "$prefix" == /* ]]; do prefix="${prefix#/}"; done
  while [[ "$prefix" == */ ]]; do prefix="${prefix%/}"; done
  printf '%s' "$prefix"
}

normalize_absolute_path() {
  local path="$1"
  while [[ "$path" != "/" && "$path" == */ ]]; do path="${path%/}"; done
  printf '%s' "$path"
}

validate_oss_settings() {
  [[ -n "$OSS_ACCESS_KEY_ID" ]] || die "OSS AccessKey ID 不能为空。"
  [[ -n "$OSS_ACCESS_KEY_SECRET" ]] || die "OSS AccessKey Secret 不能为空。"
  valid_oss_region "$OSS_REGION" || die "OSS Region ID 无效：$OSS_REGION；例如 cn-hongkong，不能带 oss- 前缀或填写 Endpoint。"
  valid_oss_endpoint "$OSS_ENDPOINT" "$OSS_REGION" || die "OSS Endpoint 格式不正确或与 Region ID 不匹配，请核对 Bucket 地域。"
  [[ "$OSS_BUCKET" =~ ^[a-z0-9][a-z0-9-]{1,61}[a-z0-9]$ ]] || die "OSS Bucket 名称格式不正确。"
  OSS_PREFIX="$(normalize_oss_prefix "$OSS_PREFIX")"
  [[ -n "$OSS_PREFIX" ]] || die "OSS 保存目录不能为空。"
  [[ "$OSS_PREFIX" != *".."* && "$OSS_PREFIX" != *"//"* ]] || die "OSS 保存目录不能含有 .. 或连续斜杠。"
  [[ "$OSS_PREFIX" != *[[:cntrl:]]* ]] || die "OSS 保存目录含有不可见控制字符。"
  [[ "$OSS_VERSIONING_ENABLED" == "0" || "$OSS_VERSIONING_ENABLED" == "1" ]] || die "OSS 版本控制设置无效。"
  [[ "$OSS_DELETE_ALL_VERSIONS" == "0" || "$OSS_DELETE_ALL_VERSIONS" == "1" ]] || die "OSS 版本删除设置无效。"
  [[ "$OSS_DELETE_ALL_VERSIONS" -eq 0 || "$OSS_VERSIONING_ENABLED" -eq 1 ]] || die "永久删除历史版本要求 Bucket 开启版本控制。"
}

validate_sftp_settings() {
  [[ "$SFTP_HOST" =~ ^[A-Za-z0-9._-]+$ ]] || die "SFTP 主机只能填写 IPv4 地址或普通域名。"
  validate_uint_between "$SFTP_PORT" 1 65535 || die "SFTP 端口必须为 1 到 65535。"
  [[ "$SFTP_USER" =~ ^[A-Za-z_][A-Za-z0-9._-]*$ ]] || die "SFTP 用户名格式不正确。"
  is_safe_absolute_path "$SFTP_REMOTE_DIR" || die "SFTP 远端目录必须是安全的绝对路径，不能含空格或 ..。"
  [[ "$SFTP_REMOTE_DIR" != "/root" && "$SFTP_REMOTE_DIR" != "/home" ]] || die "SFTP 远端目录范围过大，请填写专用子目录。"
  is_safe_absolute_path "$SFTP_KEY_FILE" || die "SFTP 私钥路径无效。"
  is_safe_absolute_path "$SFTP_KNOWN_HOSTS" || die "SFTP known_hosts 路径无效。"
}

set_deployment_paths() {
  local detected dsn compose_status
  [[ -n "$DUJIAO_CONFIG_FILE" ]] || DUJIAO_CONFIG_FILE="$(dujiao_config_file "$APP_DIR" || true)"
  [[ -n "$DUJIAO_CONFIG_FILE" ]] || DUJIAO_CONFIG_FILE="$APP_DIR/config/config.yml"
  if [[ -z "$DUJIAO_UPLOAD_DIR" ]]; then
    if [[ -d "$APP_DIR/data/uploads" ]]; then
      DUJIAO_UPLOAD_DIR="$APP_DIR/data/uploads"
    else
      DUJIAO_UPLOAD_DIR="$APP_DIR/uploads"
    fi
  fi
  if [[ -z "$COMPOSE_FILE" ]]; then
    if detected="$(detect_dujiao_compose_file "$APP_DIR" "$DEPLOY_MODE")"; then
      COMPOSE_FILE="$detected"
    else
      compose_status="$?"
      [[ "$compose_status" -ne 2 ]] || die "Compose 使用多个文件，无法完整备份该编排；请先合并配置。"
      if [[ ! -f "$DUJIAO_CONFIG_FILE" && "$DUJIAO_CONFIG_FILE" == "$APP_DIR/config/config.yml" ]]; then
        COMPOSE_FILE="$APP_DIR/docker-compose.$DEPLOY_MODE.yml"
      fi
    fi
  fi
  case "$DEPLOY_MODE" in
    sqlite)
      if [[ -z "$DB_FILE" ]]; then
        dsn="$(dujiao_database_value "$DUJIAO_CONFIG_FILE" dsn)"
        dsn="${dsn%%\?*}"
        if [[ "$dsn" == /app/db/* ]]; then
          DB_FILE="$APP_DIR/data/db/${dsn#/app/db/}"
        elif [[ "$dsn" == /* ]]; then
          DB_FILE="${dsn%%\?*}"
        elif [[ -n "$dsn" ]]; then
          DB_FILE="$APP_DIR/${dsn#./}"
          DB_FILE="${DB_FILE%%\?*}"
        elif [[ "$DUJIAO_CONFIG_FILE" == "$APP_DIR/config/config.yml" ]]; then
          DB_FILE="$APP_DIR/data/db/dujiao.db"
        else
          DB_FILE="$APP_DIR/db/dujiao.db"
        fi
      fi
      ;;
    postgres)
      DB_FILE=""
      ;;
    *) die "部署模式必须是 sqlite 或 postgres。" ;;
  esac
}

# Read only literal scalars in the database block; never execute config/.env.
dujiao_database_value() {
  local file="$1" key="$2" value
  [[ -f "$file" ]] || return 0
  value="$(awk -v key="$key" '
    /^database:[[:space:]]*(#.*)?$/ { block=1; next }
    block && /^[^[:space:]#]/ { exit }
    block && $0 ~ "^[[:space:]]+" key ":[[:space:]]*" {
      sub("^[[:space:]]+" key ":[[:space:]]*", "")
      sub(/[[:space:]]+#.*$/, ""); print; exit
    }
  ' "$file")"
  value="$(trim_outer_whitespace "$value")"
  if [[ "$value" == \"*\" || "$value" == \'*\' ]]; then
    value="${value:1:${#value}-2}"
  fi
  printf '%s' "$value"
}

# Parse libpq key/value strings without evaluating passwords or quoted values.
dujiao_libpq_value() {
  local dsn="$1" wanted="$2" key value char quoted result="" i=0 length="${#1}"
  while [[ "$i" -lt "$length" ]]; do
    while [[ "$i" -lt "$length" && "${dsn:i:1}" == [[:space:]] ]]; do i=$((i + 1)); done
    [[ "$i" -lt "$length" ]] || break
    key=""
    while [[ "$i" -lt "$length" && "${dsn:i:1}" != '=' && "${dsn:i:1}" != [[:space:]] ]]; do
      key+="${dsn:i:1}"; i=$((i + 1))
    done
    [[ "$key" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || return 1
    while [[ "$i" -lt "$length" && "${dsn:i:1}" == [[:space:]] ]]; do i=$((i + 1)); done
    [[ "${dsn:i:1}" == '=' ]] || return 1
    i=$((i + 1))
    while [[ "$i" -lt "$length" && "${dsn:i:1}" == [[:space:]] ]]; do i=$((i + 1)); done
    value=""; quoted=0
    if [[ "${dsn:i:1}" == "'" ]]; then quoted=1; i=$((i + 1)); fi
    while [[ "$i" -lt "$length" ]]; do
      char="${dsn:i:1}"; i=$((i + 1))
      if [[ "$char" == '\' ]]; then
        [[ "$i" -lt "$length" ]] || return 1
        value+="${dsn:i:1}"; i=$((i + 1))
      elif [[ "$quoted" -eq 1 && "$char" == "'" ]]; then
        quoted=0
        [[ "$i" -eq "$length" || "${dsn:i:1}" == [[:space:]] ]] || return 1
        break
      elif [[ "$quoted" -eq 0 && "$char" == [[:space:]] ]]; then
        break
      else
        value+="$char"
      fi
    done
    [[ "$quoted" -eq 0 ]] || return 1
    [[ "$key" != "$wanted" ]] || result="$value"
  done
  printf '%s' "$result"
}

dujiao_postgres_database_name() {
  local dsn name authority hex char query pair decoded=""
  dsn="$(dujiao_database_value "$DUJIAO_CONFIG_FILE" dsn)"
  [[ -n "$dsn" ]] || return 0
  case "$dsn" in
    postgres://*|postgresql://*)
      dsn="${dsn#*://}"
      authority="${dsn%%/*}"
      authority="${authority%%\?*}"
      if [[ "$dsn" == */* ]]; then name="${dsn#*/}"; name="${name%%\?*}"; else name=""; fi
      if [[ -z "$name" && "$authority" == *@* ]]; then
        name="${authority%%@*}"; name="${name%%:*}"
      fi
      if [[ "$dsn" == *\?* ]]; then
        query="${dsn#*\?}"
        while [[ -n "$query" ]]; do
          pair="${query%%&*}"
          [[ "$pair" != dbname=* ]] || name="${pair#dbname=}"
          [[ "$query" == *'&'* ]] || break
          query="${query#*&}"
        done
      fi
      while [[ -n "$name" ]]; do
        if [[ "$name" == %* ]]; then
          hex="${name:1:2}"
          [[ "$hex" =~ ^[0-9A-Fa-f]{2}$ && "$hex" != 00 ]] || return 1
          printf -v char '%b' "\\x$hex"
          decoded+="$char"; name="${name:3}"
        else
          decoded+="${name:0:1}"; name="${name:1}"
        fi
      done
      name="$decoded"
      ;;
    *)
      name="$(dujiao_libpq_value "$dsn" dbname)" || return 1
      if [[ -z "$name" ]]; then name="$(dujiao_libpq_value "$dsn" user)" || return 1; fi
      ;;
  esac
  [[ -n "$name" && "$name" != *[[:cntrl:]]* && "$name" != *'='* && "$name" != *'://'* ]] || return 1
  printf '%s' "$name"
}

dujiao_config_file() {
  local dir="$1"
  if [[ -f "$dir/config/config.yml" ]]; then
    printf '%s' "$dir/config/config.yml"
  elif [[ -f "$dir/config.yml" ]]; then
    printf '%s' "$dir/config.yml"
  else
    return 1
  fi
}

is_dujiao_directory() {
  local dir="$1" config
  is_safe_absolute_path "$dir" || return 1
  config="$(dujiao_config_file "$dir")" || return 1
  [[ -n "$(dujiao_database_value "$config" driver)" ]] || return 1
  [[ -d "$dir/data/uploads" || -d "$dir/uploads" || -f "$dir/dujiao-next" ]]
}

dujiao_container_ids() {
  command -v docker >/dev/null 2>&1 || return 0
  docker ps -aq 2>/dev/null || true
}

dujiao_container_is_app() {
  local image
  image="$(docker inspect -f '{{.Config.Image}}' "$1" 2>/dev/null)" || return 1
  case "$image" in
    dujiaonext/dujiao-next:*|*/dujiaonext/dujiao-next:*|dujiaonext/dujiao-next@*) return 0 ;;
    *) return 1 ;;
  esac
}

dujiao_container_workdir() {
  docker inspect -f '{{index .Config.Labels "com.docker.compose.project.working_dir"}}' "$1" 2>/dev/null || true
}

dujiao_mount_source() {
  local container="$1" target="$2"
  docker inspect -f "{{range .Mounts}}{{if eq .Destination \"$target\"}}{{println .Source}}{{end}}{{end}}" "$container" 2>/dev/null || true
}

dujiao_container_path_source() {
  local container="$1" target="$2" source destination best="" best_length=0
  while IFS=$'\t' read -r source destination; do
    [[ -n "$destination" ]] || continue
    if [[ "$target" == "$destination" || "$target" == "$destination/"* ]] \
      && [[ "${#destination}" -gt "$best_length" ]]; then
      best="$source${target#"$destination"}"
      best_length="${#destination}"
    fi
  done < <(docker inspect -f '{{range .Mounts}}{{printf "%s\t%s\n" .Source .Destination}}{{end}}' "$container" 2>/dev/null || true)
  [[ -n "$best" ]] || return 1
  printf '%s' "$best"
}

dujiao_container_database_source() {
  local container="$1" config="$2" dsn workdir
  dsn="$(dujiao_database_value "$config" dsn)"
  dsn="${dsn:-./db/dujiao.db}"
  dsn="${dsn%%\?*}"
  if [[ "$dsn" != /* ]]; then
    workdir="$(docker inspect -f '{{.Config.WorkingDir}}' "$container" 2>/dev/null || true)"
    workdir="${workdir:-/app}"
    dsn="$workdir/${dsn#./}"
  fi
  dujiao_container_path_source "$container" "$dsn"
}

dujiao_directory_candidates() {
  local id dir source root config
  {
    if is_dujiao_directory "$APP_DIR"; then printf '%s\n' "$APP_DIR"; fi
    for dir in /opt/dujiao-next /opt/dujiao; do
      if is_dujiao_directory "$dir"; then printf '%s\n' "$dir"; fi
    done
    while IFS= read -r id; do
      [[ -n "$id" ]] || continue
      dujiao_container_is_app "$id" || continue
      dir="$(dujiao_container_workdir "$id")"
      if is_dujiao_directory "$dir"; then printf '%s\n' "$dir"; fi
      source="$(dujiao_mount_source "$id" /app/config.yml)"
      case "$source" in
        */config/config.yml) dir="${source%/config/config.yml}" ;;
        */config.yml) dir="${source%/config.yml}" ;;
        *) continue ;;
      esac
      if is_dujiao_directory "$dir"; then printf '%s\n' "$dir"; fi
    done < <(dujiao_container_ids)
    if command -v systemctl >/dev/null 2>&1; then
      for id in dujiao-next.service dujiao.service; do
        dir="$(systemctl show "$id" -p WorkingDirectory --value 2>/dev/null || true)"
        if is_dujiao_directory "$dir"; then printf '%s\n' "$dir"; fi
      done
    fi
    # Bounded scan also covers renamed and panel-managed installations.
    for root in /opt /srv /var/www /www/wwwroot /home /root; do
      [[ -d "$root" ]] || continue
      while IFS= read -r config; do
        case "$config" in
          */config/config.yml) dir="${config%/config/config.yml}" ;;
          *) dir="${config%/config.yml}" ;;
        esac
        if is_dujiao_directory "$dir"; then printf '%s\n' "$dir"; fi
      done < <(find "$root" -maxdepth 5 \
        \( -name backups -o -name node_modules -o -name .git -o -path "$INSTALL_DIR" \) -prune -o \
        -type f -name config.yml -print 2>/dev/null || true)
    done
  } | sort -u
}

detect_dujiao_app_container() {
  local dir="$1" id workdir source
  while IFS= read -r id; do
    [[ -n "$id" ]] || continue
    workdir="$(dujiao_container_workdir "$id")"
    source="$(dujiao_mount_source "$id" /app/config.yml)"
    if [[ "$source" == "$dir/config/config.yml" || "$source" == "$dir/config.yml" ]] \
      || { [[ "$workdir" == "$dir" ]] && dujiao_container_is_app "$id"; }; then
      docker inspect -f '{{.Name}}' "$id" 2>/dev/null | sed 's,^/,,'
    fi
  done < <(dujiao_container_ids)
}

detect_dujiao_postgres_container() {
  local dir="$1" app="$2" project="" id image candidate_project workdir mount
  if [[ -n "$app" ]]; then
    project="$(docker inspect -f '{{index .Config.Labels "com.docker.compose.project"}}' "$app" 2>/dev/null || true)"
    [[ "$project" != '<no value>' ]] || project=""
  fi
  while IFS= read -r id; do
    [[ -n "$id" ]] || continue
    image="$(docker inspect -f '{{.Config.Image}}' "$id" 2>/dev/null || true)"
    case "$image" in postgres:*|*/postgres:*|postgres@*) ;; *) continue ;; esac
    candidate_project="$(docker inspect -f '{{index .Config.Labels "com.docker.compose.project"}}' "$id" 2>/dev/null || true)"
    workdir="$(dujiao_container_workdir "$id")"
    mount="$(dujiao_mount_source "$id" /var/lib/postgresql/data)"
    if [[ "$workdir" == "$dir" || "$mount" == "$dir/data/postgres" ]] \
      || [[ -n "$project" && "$candidate_project" == "$project" ]]; then
      docker inspect -f '{{.Name}}' "$id" 2>/dev/null | sed 's,^/,,'
    fi
  done < <(dujiao_container_ids)
}

detect_dujiao_compose_file() {
  local dir="$1" mode="$2" file labeled
  local -a files=()
  if [[ -n "$DUJIAO_CONTAINER" ]]; then
    labeled="$(docker inspect -f '{{index .Config.Labels "com.docker.compose.project.config_files"}}' "$DUJIAO_CONTAINER" 2>/dev/null || true)"
    if [[ "$labeled" == "$dir/"* && "$labeled" != *,* && -f "$labeled" ]]; then
      printf '%s' "$labeled"
      return 0
    fi
    [[ "$labeled" != *,* ]] || return 2
  fi
  for file in "$dir/docker-compose.$mode.yml" "$dir/docker-compose.$mode.yaml"; do
    if [[ -f "$file" ]]; then printf '%s' "$file"; return 0; fi
  done
  for file in "$dir/compose.yml" "$dir/compose.yaml" "$dir/docker-compose.yml" "$dir/docker-compose.yaml"; do
    if [[ -f "$file" ]]; then files+=("$file"); fi
  done
  [[ "${#files[@]}" -le 1 ]] || return 2
  [[ "${#files[@]}" -eq 1 ]] || return 1
  printf '%s' "${files[0]}"
}

set_komari_paths() {
  KOMARI_DB_FILE="$KOMARI_DATA_DIR/komari.db"
}

backup_type_label() {
  case "$BACKUP_TYPE" in
    dujiao) printf '发卡备份（Dujiao-Next）' ;;
    komari) printf '探针备份（Komari）' ;;
    nezha) printf '探针备份（哪吒）' ;;
    directory) printf '自定义目录备份（%s）' "$CUSTOM_DIR_NAME" ;;
    mysql) printf 'MySQL 数据库备份（%s）' "$MYSQL_TASK_NAME" ;;
    *) printf '未知备份类型' ;;
  esac
}

backup_type_code_label() {
  case "$1" in
    dujiao) printf 'Dujiao-Next' ;;
    komari) printf 'Komari' ;;
    nezha) printf '哪吒' ;;
    directory) printf '自定义目录' ;;
    mysql) printf 'MySQL' ;;
    *) printf '未知' ;;
  esac
}

archive_type_label() {
  case "$1" in
    dujiao-next-*) printf 'Dujiao-Next' ;;
    komari-*) printf 'Komari' ;;
    nezha-*) printf '哪吒' ;;
    directory-*) printf '自定义目录' ;;
    mysql-*) printf 'MySQL' ;;
    *) printf '未知' ;;
  esac
}

archive_prefix() {
  case "$BACKUP_TYPE" in
    dujiao) printf 'dujiao-next' ;;
    komari) printf 'komari' ;;
    nezha) printf 'nezha' ;;
    directory) printf 'directory' ;;
    mysql) printf 'mysql' ;;
    *) return 1 ;;
  esac
}

current_archive_pattern() {
  printf '%s-????????-??????.tar' "$(archive_prefix)"
}

detect_deployment_mode() {
  local app_dir="$1"
  local config_yml driver
  local has_sqlite=0
  local has_postgres=0
  [[ -f "$app_dir/docker-compose.sqlite.yml" ]] && has_sqlite=1
  [[ -f "$app_dir/docker-compose.postgres.yml" ]] && has_postgres=1

  config_yml="$(dujiao_config_file "$app_dir" || true)"
  driver="$(dujiao_database_value "$config_yml" driver)"
  case "$driver" in
    sqlite|postgres) printf '%s' "$driver"; return 0 ;;
    '') ;;
    *) return 1 ;;
  esac
  if [[ "$has_postgres" -eq 1 && "$has_sqlite" -eq 0 ]]; then
    printf 'postgres'
    return 0
  fi
  if [[ "$has_sqlite" -eq 1 && "$has_postgres" -eq 0 ]]; then
    printf 'sqlite'
    return 0
  fi
  if [[ "$has_postgres" -eq 0 ]] && [[ -f "$app_dir/data/db/dujiao.db" || -f "$app_dir/db/dujiao.db" ]]; then
    printf 'sqlite'
    return 0
  fi
  return 1
}

validate_deployment() {
  local actual_source driver
  is_safe_absolute_path "$APP_DIR" || die "Dujiao-Next 目录必须是安全的绝对路径，不能含空格或 ..。"
  [[ -d "$APP_DIR" ]] || die "没有找到 Dujiao-Next 目录：$APP_DIR"
  is_safe_absolute_path "$DUJIAO_CONFIG_FILE" || die "应用配置文件路径无效。"
  is_safe_absolute_path "$DUJIAO_UPLOAD_DIR" || die "上传目录路径无效。"
  [[ -f "$DUJIAO_CONFIG_FILE" ]] || die "没有找到配置文件：$DUJIAO_CONFIG_FILE"
  driver="$(dujiao_database_value "$DUJIAO_CONFIG_FILE" driver)"
  if [[ "$driver" == sqlite || "$driver" == postgres ]]; then
    [[ "$driver" == "$DEPLOY_MODE" ]] || die "保存的数据库模式与应用 config.yml 不一致，请重新识别部署。"
  fi
  [[ -d "$DUJIAO_UPLOAD_DIR" ]] || die "没有找到上传目录：$DUJIAO_UPLOAD_DIR"
  if [[ -n "$DUJIAO_CONTAINER" ]]; then
    [[ "$DUJIAO_CONTAINER" =~ ^[A-Za-z0-9_.-]+$ ]] || die "应用容器名无效。"
    actual_source="$(dujiao_mount_source "$DUJIAO_CONTAINER" /app/config.yml)"
    [[ "$actual_source" == "$DUJIAO_CONFIG_FILE" ]] || die "应用配置挂载已变化，请重新识别部署。"
    actual_source="$(dujiao_mount_source "$DUJIAO_CONTAINER" /app/uploads)"
    [[ "$actual_source" == "$DUJIAO_UPLOAD_DIR" ]] || die "上传目录挂载已变化，请重新识别部署。"
    if [[ "$DEPLOY_MODE" == "sqlite" ]]; then
      actual_source="$(dujiao_container_database_source "$DUJIAO_CONTAINER" "$DUJIAO_CONFIG_FILE")" \
        || die "SQLite 数据库没有可读取的宿主机挂载。"
      [[ "$actual_source" == "$DB_FILE" ]] || die "SQLite 数据库挂载或配置已变化，请重新识别部署。"
    fi
  fi
  if [[ -n "$COMPOSE_FILE" ]]; then
    is_safe_absolute_path "$COMPOSE_FILE" || die "Compose 文件路径无效。"
    [[ "$COMPOSE_FILE" == "$APP_DIR/"* && -f "$COMPOSE_FILE" ]] || die "没有找到应用目录内的 Compose 文件：$COMPOSE_FILE"
    [[ "${COMPOSE_FILE##*/}" =~ ^[A-Za-z0-9_.-]+\.(yml|yaml)$ && "${COMPOSE_FILE##*/}" != config.yml ]] \
      || die "Compose 文件必须使用独立的 .yml/.yaml 文件名。"
  fi
  case "$DEPLOY_MODE" in
    sqlite)
      command -v sqlite3 >/dev/null 2>&1 || die "sqlite3 尚未安装。"
      is_safe_absolute_path "$DB_FILE" || die "SQLite 数据库路径无效。"
      [[ -f "$DB_FILE" ]] || die "没有找到 SQLite 数据库：$DB_FILE"
      ;;
    postgres)
      dujiao_postgres_database_name >/dev/null || die "无法解析应用的 PostgreSQL 数据库名称，已拒绝导出其他数据库。"
      command -v docker >/dev/null 2>&1 || die "PostgreSQL 备份需要 Docker 数据库容器；当前未安装 Docker。"
      docker inspect "$PG_CONTAINER" >/dev/null 2>&1 || die "没有找到 PostgreSQL 容器：$PG_CONTAINER"
      [[ "$(docker inspect -f '{{.State.Running}}' "$PG_CONTAINER")" == "true" ]] || die "PostgreSQL 容器没有运行：$PG_CONTAINER"
      ;;
    *) die "未知部署模式：$DEPLOY_MODE" ;;
  esac
}

choose_deployment_interactive() {
  local input_dir detected choice container_name dir default_dir="" app source
  local -a candidates containers
  heading "识别 Dujiao-Next 部署方式"
  mapfile -t candidates < <(dujiao_directory_candidates)
  if [[ "${#candidates[@]}" -eq 1 ]]; then
    default_dir="${candidates[0]}"
    info "已自动识别安装目录：$default_dir"
  elif [[ "${#candidates[@]}" -gt 1 ]]; then
    warn "发现多个 Dujiao-Next 安装，请选择要备份的实例。"
    for dir in "${!candidates[@]}"; do
      printf '  %s) %s\n' "$((dir + 1))" "${candidates[dir]}"
    done
    prompt_choice choice "请选择安装实例" 1 "${#candidates[@]}" 1
    default_dir="${candidates[choice - 1]}"
  else
    warn "没有找到可确认的安装目录，请输入实际路径。"
  fi
  if [[ -n "$default_dir" ]]; then
    prompt_text input_dir "Dujiao-Next 安装目录（可输入其他路径）" "$default_dir" 0
  else
    prompt_text input_dir "Dujiao-Next 安装目录" "" 1
  fi
  input_dir="$(normalize_absolute_path "$input_dir")"
  is_safe_absolute_path "$input_dir" || die "安装目录只能使用不含空格和 .. 的绝对路径。"
  APP_DIR="$input_dir"
  DEPLOY_MODE=""
  COMPOSE_FILE=""
  DB_FILE=""
  DUJIAO_CONTAINER=""
  DUJIAO_CONFIG_FILE="$(dujiao_config_file "$APP_DIR" || true)"
  DUJIAO_UPLOAD_DIR=""
  mapfile -t containers < <(detect_dujiao_app_container "$APP_DIR" | sort -u)
  if [[ "${#containers[@]}" -eq 1 ]]; then
    DUJIAO_CONTAINER="${containers[0]}"
  elif [[ "${#containers[@]}" -gt 1 ]]; then
    warn "目录关联多个应用容器，请选择实际运行的实例。"
    for dir in "${!containers[@]}"; do printf '  %s) %s\n' "$((dir + 1))" "${containers[dir]}"; done
    prompt_choice choice "请选择应用容器" 1 "${#containers[@]}" 1
    DUJIAO_CONTAINER="${containers[choice - 1]}"
  fi
  if detected="$(detect_deployment_mode "$APP_DIR")"; then
    DEPLOY_MODE="$detected"
    if [[ "$DEPLOY_MODE" == "postgres" ]]; then
      info "已自动识别：方案 B（PostgreSQL + Redis）"
    else
      info "已自动识别：方案 A（SQLite + Redis）"
    fi
  else
    warn "无法可靠自动识别，请手动选择。"
  fi
  printf '  1) SQLite\n  2) PostgreSQL\n'
  choice=2
  [[ "$DEPLOY_MODE" != "sqlite" ]] || choice=1
  if [[ -n "$DEPLOY_MODE" ]]; then
    prompt_choice choice "确认部署模式（可修改）" 1 2 "$choice" 1
  else
    prompt_choice choice "请选择部署模式" 1 2 "$choice"
  fi
  [[ "$choice" -eq 1 ]] && DEPLOY_MODE="sqlite" || DEPLOY_MODE="postgres"
  if [[ -n "$DUJIAO_CONTAINER" ]]; then
    app="$DUJIAO_CONTAINER"
    source="$(dujiao_mount_source "$app" /app/config.yml)"
    [[ -n "$source" ]] || die "应用配置没有挂载到宿主机，无法创建完整备份。"
    DUJIAO_CONFIG_FILE="$source"
    DUJIAO_UPLOAD_DIR="$(dujiao_mount_source "$app" /app/uploads)"
    [[ -n "$DUJIAO_UPLOAD_DIR" ]] || die "上传目录没有挂载到宿主机，无法创建完整备份。"
    if [[ "$DEPLOY_MODE" == "sqlite" ]]; then
      DB_FILE="$(dujiao_container_database_source "$app" "$DUJIAO_CONFIG_FILE")" \
        || die "SQLite 数据库没有可读取的宿主机挂载。"
    fi
  fi
  set_deployment_paths
  if [[ "$DEPLOY_MODE" == "postgres" ]]; then
    mapfile -t containers < <(detect_dujiao_postgres_container "$APP_DIR" "$DUJIAO_CONTAINER" | sort -u)
    if [[ "${#containers[@]}" -eq 1 ]]; then
      info "已自动识别 PostgreSQL 容器：${containers[0]}"
      prompt_text container_name "PostgreSQL 容器名（可修改）" "${containers[0]}" 0
    elif [[ "${#containers[@]}" -gt 1 ]]; then
      warn "发现多个关联 PostgreSQL 容器，请选择。"
      for dir in "${!containers[@]}"; do printf '  %s) %s\n' "$((dir + 1))" "${containers[dir]}"; done
      prompt_choice choice "请选择数据库容器" 1 "${#containers[@]}" 1
      prompt_text container_name "PostgreSQL 容器名（可修改）" "${containers[choice - 1]}" 0
    else
      warn "没有找到关联的 PostgreSQL 容器，请输入实际容器名。"
      prompt_text container_name "PostgreSQL 容器名" "" 1
    fi
    [[ "$container_name" =~ ^[A-Za-z0-9_.-]+$ ]] || die "PostgreSQL 容器名格式不正确。"
    PG_CONTAINER="$container_name"
  fi
  printf '应用配置：%s\n上传目录：%s\n' "$DUJIAO_CONFIG_FILE" "$DUJIAO_UPLOAD_DIR"
  [[ "$DEPLOY_MODE" != "sqlite" ]] || printf 'SQLite 数据库：%s\n' "$DB_FILE"
  CURRENT_STEP="检查 Dujiao-Next 部署"
  validate_deployment
  success "Dujiao-Next 部署检查通过。"
}

komari_mount_source() {
  local container="$1"
  local output line_count
  output="$(docker inspect --format '{{range .Mounts}}{{if eq .Destination "/app/data"}}{{println .Source}}{{end}}{{end}}' \
    "$container" 2>/dev/null | sed '/^[[:space:]]*$/d')"
  [[ -n "$output" ]] || return 1
  line_count="$(printf '%s\n' "$output" | wc -l | tr -d ' ')"
  [[ "$line_count" -eq 1 ]] || return 1
  printf '%s' "$output"
}

detect_komari_container() {
  local id name image source found="" count=0
  if docker inspect "$KOMARI_CONTAINER" >/dev/null 2>&1 \
    && source="$(komari_mount_source "$KOMARI_CONTAINER")"; then
    printf '%s' "$KOMARI_CONTAINER"
    return 0
  fi
  while IFS= read -r id; do
    [[ -n "$id" ]] || continue
    image="$(docker inspect --format '{{.Config.Image}}' "$id" 2>/dev/null || true)"
    case "$image" in
      *komari-monitor/komari*) ;;
      *) continue ;;
    esac
    source="$(komari_mount_source "$id" 2>/dev/null || true)"
    [[ -n "$source" ]] || continue
    name="$(docker inspect --format '{{.Name}}' "$id" 2>/dev/null | sed 's#^/##')"
    [[ -n "$name" ]] || continue
    found="$name"
    count="$((count + 1))"
  done < <(docker ps -aq)
  [[ "$count" -eq 1 ]] || return 1
  printf '%s' "$found"
}

validate_komari_deployment() {
  local actual_source
  command -v sqlite3 >/dev/null 2>&1 || die "sqlite3 尚未安装。"
  if [[ "$KOMARI_MODE" == docker ]]; then
  command -v docker >/dev/null 2>&1 || die "没有找到 Docker；请重新识别 Komari 部署方式。"
  [[ "$KOMARI_CONTAINER" =~ ^[A-Za-z0-9_.-]+$ ]] || die "Komari 容器名格式不正确。"
  docker inspect "$KOMARI_CONTAINER" >/dev/null 2>&1 || die "没有找到 Komari 容器：$KOMARI_CONTAINER"
  actual_source="$(komari_mount_source "$KOMARI_CONTAINER")" \
    || die "容器 $KOMARI_CONTAINER 没有唯一挂载到 /app/data 的数据目录。"
  actual_source="$(normalize_absolute_path "$actual_source")"
  [[ "$actual_source" == "$KOMARI_DATA_DIR" ]] \
    || die "Komari 数据挂载已变化：配置为 $KOMARI_DATA_DIR，容器实际为 $actual_source；请在菜单重新识别。"
  fi
  is_safe_local_absolute_path "$KOMARI_DATA_DIR" || die "Komari 数据目录必须是安全的绝对路径。"
  (CUSTOM_DIR="$KOMARI_DATA_DIR"; validate_custom_directory)
  [[ -d "$KOMARI_DATA_DIR" && ! -L "$KOMARI_DATA_DIR" ]] || die "Komari 数据目录不存在或是符号链接：$KOMARI_DATA_DIR"
  set_komari_paths
  [[ -f "$KOMARI_DB_FILE" && ! -L "$KOMARI_DB_FILE" ]] || die "没有找到 Komari SQLite 数据库：$KOMARI_DB_FILE"
  sqlite3 "$KOMARI_DB_FILE" 'PRAGMA schema_version;' >/dev/null \
    || die "无法读取 Komari SQLite 数据库：$KOMARI_DB_FILE"
}

choose_komari_docker_interactive() {
  local detected container_name data_dir image running confirmed required=1
  heading "识别 Komari 探针面板 Docker 部署"
  command -v docker >/dev/null 2>&1 || die "没有找到 Docker；请先完成 Komari Docker 部署。"
  detected="$(detect_komari_container 2>/dev/null || true)"
  if [[ -n "$detected" ]]; then
    info "已自动识别 Komari 容器：$detected"
    required=0
  else
    warn "未能唯一自动识别 Komari 容器，请手工确认容器名。"
    detected="$KOMARI_CONTAINER"
  fi
  prompt_text container_name "Komari 容器名" "$detected" "$required"
  [[ "$container_name" =~ ^[A-Za-z0-9_.-]+$ ]] || die "Komari 容器名格式不正确。"
  docker inspect "$container_name" >/dev/null 2>&1 || die "没有找到容器：$container_name"
  data_dir="$(komari_mount_source "$container_name")" \
    || die "容器 $container_name 没有唯一挂载到 /app/data 的数据目录。请检查 Docker Compose volumes。"
  data_dir="$(normalize_absolute_path "$data_dir")"
  is_safe_absolute_path "$data_dir" || die "检测到的数据目录不是安全的绝对路径：$data_dir"
  image="$(docker inspect --format '{{.Config.Image}}' "$container_name" 2>/dev/null || printf 'unknown')"
  running="$(docker inspect --format '{{.State.Running}}' "$container_name" 2>/dev/null || printf 'false')"
  printf '\n容器镜像       : %s\n' "$image"
  printf '容器内数据目录 : /app/data\n'
  printf '宿主机数据目录 : %s\n' "$data_dir"
  printf 'SQLite 数据库  : %s/komari.db\n' "$data_dir"
  [[ "$image" == *komari-monitor/komari* ]] \
    || warn "镜像名称不是官方 komari-monitor/komari，请确认这是兼容的自定义镜像。"
  [[ "$running" == "true" ]] || warn "Komari 容器当前未运行；仍可备份现有落盘数据。"
  prompt_yes_no confirmed "确认使用以上 Komari 数据目录" 1
  [[ "$confirmed" -eq 1 ]] || die "用户没有确认 Komari 数据目录。"
  KOMARI_CONTAINER="$container_name"
  KOMARI_MODE="docker"
  KOMARI_DATA_DIR="$data_dir"
  set_komari_paths
  CURRENT_STEP="检查 Komari Docker 部署"
  validate_komari_deployment
  success "Komari 数据目录检查通过：$KOMARI_DATA_DIR"
}

panel_deployment_candidates() {
  local panel="$1" id image data directory service mode="" unit
  local -a mounted=() directories=()
  if command -v docker >/dev/null 2>&1; then
    while IFS= read -r id; do
      [[ -n "$id" ]] || continue
      image="$(docker inspect --format '{{.Config.Image}}' "$id" 2>/dev/null || true)"
      case "$panel:$image" in
        komari:*komari-monitor/komari*) data="$(komari_mount_source "$id" 2>/dev/null || true)" ;;
        nezha:*nezhahq/nezha*|nezha:*naiba/nezha-dashboard*|nezha:*naibahq/nezha-dashboard*) data="$(nezha_mount_source "$id" 2>/dev/null || true)" ;;
        *) continue ;;
      esac
      [[ -n "$data" && -d "$data" ]] || continue
      mounted+=("$data")
      directory="$(docker inspect --format '{{index .Config.Labels "com.docker.compose.project.working_dir"}}' "$id" 2>/dev/null || true)"
      [[ -d "$directory" ]] || directory="${data%/*}"
      directory="$(normalize_absolute_path "$directory")"
      data="$(normalize_absolute_path "$data")"
      id="$(docker inspect --format '{{.Name}}' "$id" 2>/dev/null | sed 's#^/##' || true)"
      [[ -n "$id" ]] || continue
      printf 'docker\t%s\t%s\t%s\n' "$id" "$directory" "$data"
    done < <(docker ps -aq 2>/dev/null || true)
  fi
  if command -v systemctl >/dev/null 2>&1; then
    while read -r unit _; do
      case "$panel:$unit" in
        komari:*komari*.service|nezha:*nezha*dashboard*.service) ;;
        *) continue ;;
      esac
      [[ "$(systemctl show "$unit" -p LoadState --value 2>/dev/null)" == loaded ]] || continue
      directory="$(systemctl show "$unit" -p WorkingDirectory --value 2>/dev/null || true)"
      directory="$(normalize_absolute_path "$directory")"
      [[ -d "$directory/data" ]] || continue
      data="$directory/data"
      archive_array_contains "$data" "${mounted[@]}" && continue
      if [[ "$panel" == komari ]]; then
        [[ -f "$data/komari.db" ]] || continue
        mode=binary
      else
        [[ -f "$data/config.yaml" && -f "$data/sqlite.db" ]] || continue
        mode=systemd
      fi
      directories+=("$data")
      printf '%s\t%s\t%s\t%s\n' "$mode" "${unit%.service}" "$directory" "$data"
    done < <(systemctl list-unit-files --type=service --no-legend --no-pager 2>/dev/null || true)
  fi
  if [[ "$panel" == nezha ]] && command -v rc-service >/dev/null 2>&1 \
    && [[ -f /etc/init.d/nezha-dashboard && -f /opt/nezha/dashboard/data/sqlite.db ]]; then
    printf 'openrc\tnezha-dashboard\t/opt/nezha/dashboard\t/opt/nezha/dashboard/data\n'
  fi
  if [[ "$panel" == komari ]]; then
    for directory in /opt/komari /komari; do
      data="$directory/data"
      [[ -f "$data/komari.db" ]] || continue
      archive_array_contains "$data" "${mounted[@]}" && continue
      archive_array_contains "$data" "${directories[@]}" && continue
      printf 'binary\tkomari\t%s\t%s\n' "$directory" "$data"
    done
  fi
}

select_panel_deployment() {
  local output_name="$1" panel="$2" choice=1 index=0 candidate
  local -a candidates=()
  mapfile -t candidates < <(panel_deployment_candidates "$panel" | sort -u)
  if [[ "${#candidates[@]}" -eq 0 ]]; then
    printf -v "$output_name" '%s' ""
    warn "未能自动识别 $panel 面板，请手动选择部署方式和目录。"
    return 0
  fi
  info "检测到以下 $panel 部署（方式 / 容器或服务 / 面板目录 / 数据目录）："
  for candidate in "${candidates[@]}"; do
    index="$((index + 1))"
    printf '  %d) %s\n' "$index" "$candidate"
  done
  if [[ "${#candidates[@]}" -gt 1 ]]; then
    prompt_choice choice "选择要备份的实例" 1 "${#candidates[@]}" 1 1
  fi
  printf -v "$output_name" '%s' "${candidates[choice - 1]}"
}

choose_komari_interactive() {
  local detected mode target directory data choice confirmed
  heading "识别 Komari 探针部署方式和数据目录"
  select_panel_deployment detected komari
  if [[ -n "$detected" ]]; then
    IFS=$'\t' read -r mode target directory data <<< "$detected"
    KOMARI_MODE="$mode"
    KOMARI_CONTAINER="$target"
    KOMARI_DATA_DIR="$data"
  fi
  choice=1
  [[ "$KOMARI_MODE" != binary ]] || choice=2
  printf '  1) Docker\n  2) 二进制 / systemd（不需要 Docker）\n'
  prompt_choice choice "Komari 部署方式" 1 2 "$choice" 1
  if [[ "$choice" -eq 1 ]]; then
    choose_komari_docker_interactive
    return
  fi
  KOMARI_MODE=binary
  if [[ -z "$detected" || "${mode:-}" != binary ]]; then
    KOMARI_DATA_DIR=/opt/komari/data
  fi
  prompt_text data "Komari data 目录（包含 komari.db）" "$KOMARI_DATA_DIR" 0
  KOMARI_DATA_DIR="$(normalize_absolute_path "$data")"
  validate_komari_deployment
  printf '部署方式：二进制 / systemd\n数据目录：%s\n数据库：%s\n' "$KOMARI_DATA_DIR" "$KOMARI_DB_FILE"
  prompt_yes_no confirmed "确认使用以上 Komari 数据目录" 1
  [[ "$confirmed" -eq 1 ]] || die "用户取消了 Komari 数据目录配置。"
  success "Komari 二进制数据目录检查通过。"
}

nezha_mount_source() {
  local output
  output="$(docker inspect --format '{{range .Mounts}}{{if eq .Destination "/dashboard/data"}}{{println .Source}}{{end}}{{end}}' "$1" 2>/dev/null | sed '/^[[:space:]]*$/d')" || return 1
  [[ -n "$output" && "$output" != *$'\n'* ]] || return 1
  printf '%s' "$output"
}

validate_nezha_directory_root() {
  local directory="$1"
  is_safe_local_absolute_path "$directory" || die "哪吒目录必须是安全的绝对路径：$directory"
  [[ -d "$directory" && ! -L "$directory" ]] || die "哪吒目录不存在或是符号链接：$directory"
  [[ "$(readlink -f -- "$directory")" == "$directory" ]] || die "哪吒目录必须使用真实路径：$directory"
  case "$directory/" in "$BACKUP_DIR/"*) die "不能使用备份输出目录作为哪吒数据源。";; esac
}

validate_nezha_deployment() {
  local actual runtime_args="" file
  command -v sqlite3 >/dev/null 2>&1 || die "sqlite3 尚未安装。"
  [[ "$NEZHA_MODE" == docker || "$NEZHA_MODE" == systemd || "$NEZHA_MODE" == openrc ]] || die "哪吒部署方式无效。"
  [[ "$NEZHA_CONTAINER" =~ ^[A-Za-z0-9_.-]+$ && "$NEZHA_SERVICE" =~ ^[A-Za-z0-9_.@-]+$ ]] || die "哪吒容器或服务名无效。"
  validate_nezha_directory_root "$NEZHA_DASHBOARD_DIR"
  validate_nezha_directory_root "$NEZHA_DATA_DIR"
  [[ -f "$NEZHA_DATA_DIR/config.yaml" && -f "$NEZHA_DATA_DIR/sqlite.db" ]] \
    || die "哪吒 data 目录必须包含 config.yaml 和 sqlite.db：$NEZHA_DATA_DIR"
  for file in "$NEZHA_DATA_DIR/config.yaml" "$NEZHA_DATA_DIR/sqlite.db" "$NEZHA_DATA_DIR/backup.yaml"; do
    [[ -e "$file" || -L "$file" ]] || continue
    [[ -f "$file" && ! -L "$file" && -r "$file" ]] || die "哪吒备份文件必须是可读普通文件：$file"
  done
  case "$NEZHA_MODE" in
    docker)
      command -v docker >/dev/null 2>&1 || die "没有找到 Docker。"
      actual="$(nezha_mount_source "$NEZHA_CONTAINER")" || die "哪吒容器必须唯一挂载 /dashboard/data。"
      [[ "$(normalize_absolute_path "$actual")" == "$NEZHA_DATA_DIR" ]] || die "哪吒容器的数据挂载已变化，请重新识别。"
      # TSDB and external certificates are not read. A mount overriding a core
      # file could hide a different live database behind an old host file.
      actual="$(docker inspect --format '{{range .Mounts}}{{if ne .Destination "/dashboard/data"}}{{println .Destination}}{{end}}{{end}}' "$NEZHA_CONTAINER")"
      while IFS= read -r file; do
        case "$file" in
          /dashboard/data/config.yaml|/dashboard/data/sqlite.db|/dashboard/data/sqlite.db-*|/dashboard/data/backup.yaml)
            die "哪吒核心文件存在单独挂载，请核对实际数据源：$file" ;;
        esac
      done <<< "$actual"
      runtime_args="$(docker inspect --format '{{range .Config.Entrypoint}}{{println .}}{{end}}{{range .Config.Cmd}}{{println .}}{{end}}' "$NEZHA_CONTAINER")"
      ;;
    systemd)
      command -v systemctl >/dev/null 2>&1 || die "没有找到 systemctl。"
      [[ "$(systemctl show "$NEZHA_SERVICE" -p LoadState --value)" == loaded ]] || die "没有找到哪吒 systemd 服务：$NEZHA_SERVICE"
      actual="$(systemctl show "$NEZHA_SERVICE" -p WorkingDirectory --value)"
      [[ "$(normalize_absolute_path "$actual")" == "$NEZHA_DASHBOARD_DIR" ]] || die "哪吒服务 WorkingDirectory 与面板目录不同，请重新识别。"
      runtime_args="$(systemctl show "$NEZHA_SERVICE" -p ExecStart --value)"
      ;;
    openrc)
      command -v rc-service >/dev/null 2>&1 || die "没有找到 rc-service。"
      [[ -f "/etc/init.d/$NEZHA_SERVICE" ]] || die "没有找到哪吒 OpenRC 服务。"
      actual="$(sed -nE 's/^directory=["\x27]?([^"\x27]+)["\x27]?$/\1/p' "/etc/init.d/$NEZHA_SERVICE")"
      [[ -z "$actual" || "$(normalize_absolute_path "$actual")" == "$NEZHA_DASHBOARD_DIR" ]] || die "哪吒 OpenRC 工作目录与面板目录不同，请重新识别。"
      runtime_args="$(sed -nE 's/^command_args=(.*)/\1/p' "/etc/init.d/$NEZHA_SERVICE" | tr -d '\"\047')"
      ;;
  esac
  # Custom -c / -db flags may point to a different live database even when old
  # default files still exist. Refuse rather than back up those stale defaults.
  if [[ "$runtime_args" =~ (^|[[:space:]])--?(c|db)(=|[[:space:]]) ]]; then
    die "哪吒使用自定义 -c/-db 启动参数，请先将配置和数据库统一到标准 data 目录并去掉参数，或另行备份实际路径。"
  fi
  sqlite3 "$NEZHA_DATA_DIR/sqlite.db" '.timeout 30000' 'PRAGMA schema_version;' >/dev/null \
    || die "无法读取哪吒 SQLite 数据库。"
}

choose_nezha_interactive() {
  local detected mode target directory data choice=1 confirmed
  heading "识别哪吒 Dashboard 部署方式和备份目录"
  select_panel_deployment detected nezha
  if [[ -n "$detected" ]]; then
    IFS=$'\t' read -r mode target directory data <<< "$detected"
    NEZHA_MODE="$mode"
    NEZHA_DASHBOARD_DIR="$directory"
    NEZHA_DATA_DIR="$data"
    if [[ "$mode" == docker ]]; then NEZHA_CONTAINER="$target"; else NEZHA_SERVICE="$target"; fi
  fi
  case "$NEZHA_MODE" in systemd) choice=2;; openrc) choice=3;; esac
  printf '  1) Docker\n  2) 独立安装 / systemd\n  3) 独立安装 / OpenRC\n'
  prompt_choice choice "哪吒部署方式" 1 3 "$choice" 1
  case "$choice" in
    1)
      NEZHA_MODE=docker
      prompt_text target "哪吒 Dashboard 容器名" "$NEZHA_CONTAINER" 0
      NEZHA_CONTAINER="$target"
      data="$(nezha_mount_source "$target")" || die "无法识别哪吒容器的 /dashboard/data 挂载。"
      NEZHA_DATA_DIR="$(normalize_absolute_path "$data")"
      ;;
    2) NEZHA_MODE=systemd ;;
    3) NEZHA_MODE=openrc ;;
  esac
  if [[ "$NEZHA_MODE" != docker ]]; then
    prompt_text target "哪吒 Dashboard 服务名" "$NEZHA_SERVICE" 0
    NEZHA_SERVICE="$target"
    if [[ "$NEZHA_MODE" == systemd ]]; then
      directory="$(systemctl show "$target" -p WorkingDirectory --value 2>/dev/null || true)"
      [[ ! -d "$directory" ]] || NEZHA_DASHBOARD_DIR="$directory"
    fi
  fi
  prompt_text directory "哪吒面板目录（包含 data、Compose 或 app）" "$NEZHA_DASHBOARD_DIR" 0
  NEZHA_DASHBOARD_DIR="$(normalize_absolute_path "$directory")"
  if [[ "$NEZHA_MODE" != docker ]]; then
    prompt_text data "哪吒 data 目录" "$NEZHA_DASHBOARD_DIR/data" 0
    NEZHA_DATA_DIR="$(normalize_absolute_path "$data")"
  fi
  validate_nezha_deployment
  printf '\n部署方式：%s\n面板目录：%s\n实际数据：%s\n' "$NEZHA_MODE" "$NEZHA_DASHBOARD_DIR" "$NEZHA_DATA_DIR"
  info "使用 SQLite 在线快照；备份数据库、面板配置与部署配置，跳过 TSDB 历史数据。Dashboard 和 Agent 保持运行。"
  prompt_yes_no confirmed "确认使用哪吒不停机备份（不含 TSDB 历史数据）" 1
  [[ "$confirmed" -eq 1 ]] || die "用户取消了哪吒备份配置。"
  success "哪吒备份源检查通过。"
}

validate_custom_directory() {
  local resolved unexpected path
  is_safe_local_absolute_path "$CUSTOM_DIR" \
    || die "自定义目录必须是安全的绝对路径，不能是根目录或包含 ..。"
  [[ -d "$CUSTOM_DIR" && ! -L "$CUSTOM_DIR" ]] \
    || die "自定义目录不存在或本身是符号链接：$CUSTOM_DIR"
  resolved="$(readlink -f -- "$CUSTOM_DIR")"
  [[ "$resolved" == "$CUSTOM_DIR" ]] \
    || die "自定义目录必须使用规范化真实路径，当前真实路径为：$resolved"
  while IFS= read -r -d '' path; do
    [[ "$path" != *[[:cntrl:]]* ]] \
      || die "自定义目录内的文件名不能包含换行、Tab 或其他控制字符：$path"
  done < <(find -P "$CUSTOM_DIR" -mindepth 1 -print0)
  case "$CUSTOM_DIR/" in
    "$BACKUP_DIR/"*) die "不能备份管理器的备份输出目录或其子目录。" ;;
  esac
  case "$BACKUP_DIR/" in
    "$CUSTOM_DIR/"*) die "自定义目录包含备份输出目录，会造成递归备份，已拒绝。" ;;
  esac
  unexpected="$(find -P "$CUSTOM_DIR" ! -type d ! -type f -print -quit)"
  [[ -z "$unexpected" ]] \
    || die "自定义目录包含符号链接或特殊文件；为保证可验证恢复，已拒绝：$unexpected"
  unexpected="$(find -P "$CUSTOM_DIR" -type f ! -readable -print -quit)"
  [[ -z "$unexpected" ]] || die "自定义目录中存在不可读文件：$unexpected"
}

choose_custom_directory_interactive() {
  local input_name input_dir resolved confirmed file_count source_size
  heading "配置自定义目录备份"
  prompt_text input_name "任务名称" "$CUSTOM_DIR_NAME" 1
  is_safe_display_name "$input_name" || die "任务名称必须是 1 到 80 个可见字符。"
  prompt_text input_dir "需要完整备份的目录绝对路径" "$CUSTOM_DIR" 1
  input_dir="$(normalize_absolute_path "$input_dir")"
  is_safe_local_absolute_path "$input_dir" \
    || die "目录必须使用安全的绝对路径，不能是 /、包含控制字符或 ..。"
  [[ -d "$input_dir" ]] || die "目录不存在：$input_dir"
  resolved="$(readlink -f -- "$input_dir")"
  [[ -n "$resolved" ]] || die "无法解析目录真实路径：$input_dir"
  CUSTOM_DIR_NAME="$input_name"
  CUSTOM_DIR="$resolved"
  validate_custom_directory
  file_count="$(find -P "$CUSTOM_DIR" -type f | wc -l | tr -d ' ')"
  source_size="$(du -sh -- "$CUSTOM_DIR" 2>/dev/null | awk '{print $1}')"
  printf '\n任务名称 : %s\n' "$CUSTOM_DIR_NAME"
  printf '源目录   : %s\n' "$CUSTOM_DIR"
  printf '普通文件 : %s 个\n' "$file_count"
  printf '当前大小 : %s\n' "${source_size:-未知}"
  printf '安全策略 : 拒绝符号链接、设备、Socket 和其他特殊文件\n'
  warn "目录归档是文件级快照；高频写入业务建议先暂停写入或使用文件系统快照。"
  prompt_yes_no confirmed "确认保存此自定义目录任务" 1
  [[ "$confirmed" -eq 1 ]] || die "用户取消了自定义目录配置。"
  success "自定义目录检查通过：$CUSTOM_DIR"
}

mysql_host_client_binary() {
  if command -v mariadb >/dev/null 2>&1; then
    command -v mariadb
  elif command -v mysql >/dev/null 2>&1; then
    command -v mysql
  else
    return 1
  fi
}

mysql_host_dump_binary() {
  if command -v mariadb-dump >/dev/null 2>&1; then
    command -v mariadb-dump
  elif command -v mysqldump >/dev/null 2>&1; then
    command -v mysqldump
  else
    return 1
  fi
}

detect_mysql_docker_containers() {
  local name image lower
  command -v docker >/dev/null 2>&1 || return 0
  while IFS='|' read -r name image; do
    [[ -n "$name" ]] || continue
    lower="${image,,}"
    case "$lower" in
      *mysql*|*mariadb*|*percona*) printf '%s|%s\n' "$name" "$image" ;;
    esac
  done < <(docker ps --format '{{.Names}}|{{.Image}}' 2>/dev/null || true)
}

detect_single_mysql_container() {
  local name image found="" count=0
  while IFS='|' read -r name image; do
    [[ -n "$name" ]] || continue
    found="$name"
    count="$((count + 1))"
  done < <(detect_mysql_docker_containers)
  [[ "$count" -eq 1 ]] || return 1
  printf '%s' "$found"
}

scan_mysql_environment() {
  local client="未发现" dump="未发现" server="未发现" service found=0 package_rows containers
  client="$(mysql_host_client_binary 2>/dev/null || printf '未发现')"
  dump="$(mysql_host_dump_binary 2>/dev/null || printf '未发现')"
  server="$(command -v mariadbd 2>/dev/null || command -v mysqld 2>/dev/null || printf '未发现')"
  printf '\n[宿主机程序]\n'
  printf '  查询客户端 : %s\n' "$client"
  printf '  导出工具   : %s\n' "$dump"
  printf '  服务端程序 : %s\n' "$server"
  printf '\n[本机服务]\n'
  if command -v systemctl >/dev/null 2>&1; then
    for service in mysql mariadb mysqld; do
      if systemctl is-active --quiet "$service" 2>/dev/null; then
        printf '  %-12s : 运行中\n' "$service"
        found=1
      fi
    done
  fi
  if [[ "$found" -eq 0 ]]; then
    printf '  未发现运行中的 mysql/mariadb systemd 服务（仍可连接远程数据库）。\n'
  fi
  if command -v dpkg-query >/dev/null 2>&1; then
    package_rows="$(dpkg-query -W -f='${binary:Package}\t${db:Status-Abbrev}\n' 2>/dev/null \
      | awk '$2 ~ /^ii/ && tolower($1) ~ /(mysql|mariadb|percona)/ && count < 12 {print "  " $1; count++}')"
    printf '\n[已安装软件包]\n%s\n' "${package_rows:-  未发现 MySQL/MariaDB 相关软件包}"
  fi
  printf '\n[Docker 数据库容器]\n'
  containers="$(detect_mysql_docker_containers)"
  if [[ -n "$containers" ]]; then
    while IFS='|' read -r service package_rows; do
      printf '  %-24s %s\n' "$service" "$package_rows"
    done <<< "$containers"
  else
    printf '  未发现运行中的 MySQL/MariaDB/Percona 容器。\n'
  fi
}

install_mysql_client_interactive() {
  CURRENT_STEP="安装 MySQL/MariaDB 客户端"
  command -v apt-get >/dev/null 2>&1 || die "没有 apt-get，无法自动安装数据库客户端。"
  info "正在安装 Debian/Ubuntu 默认 MySQL 客户端..."
  apt-get update
  if ! DEBIAN_FRONTEND=noninteractive apt-get install -y default-mysql-client; then
    warn "default-mysql-client 安装失败，尝试安装 mariadb-client。"
    DEBIAN_FRONTEND=noninteractive apt-get install -y mariadb-client
  fi
  mysql_host_client_binary >/dev/null 2>&1 || die "数据库查询客户端安装后仍不可用。"
  mysql_host_dump_binary >/dev/null 2>&1 || die "数据库导出工具安装后仍不可用。"
  success "MySQL/MariaDB 客户端工具安装完成。"
}

mysql_sql_quote() {
  local value="$1"
  value="${value//\\/\\\\}"
  value="${value//\'/\'\'}"
  printf "'%s'" "$value"
}

mysql_option_escape() {
  local value="$1"
  value="${value//\\/\\\\}"
  value="${value//\"/\\\"}"
  value="${value//$'\t'/\\t}"
  printf '%s' "$value"
}

write_mysql_defaults_file() {
  local file="$1"
  {
    printf '[client]\n'
    printf 'user="%s"\n' "$(mysql_option_escape "$MYSQL_USER")"
    printf 'password="%s"\n' "$(mysql_option_escape "$MYSQL_PASSWORD")"
    printf 'default-character-set=utf8mb4\n'
    if [[ "$MYSQL_MODE" == "host" ]]; then
      if [[ "$MYSQL_CONNECTION" == "socket" ]]; then
        printf 'protocol=socket\n'
        printf 'socket="%s"\n' "$(mysql_option_escape "$MYSQL_SOCKET")"
      else
        printf 'protocol=tcp\n'
        printf 'host="%s"\n' "$(mysql_option_escape "$MYSQL_HOST")"
        printf 'port=%s\n' "$MYSQL_PORT"
      fi
    fi
  } > "$file"
  chmod 0600 "$file"
}

run_mysql_tool() {
  local kind="$1"
  local defaults binary rc
  shift
  defaults="$(mktemp "$TMP_DIR/mysql-client.XXXXXX")"
  register_temp "$defaults"
  write_mysql_defaults_file "$defaults"
  if [[ "$MYSQL_MODE" == "host" ]]; then
    if [[ "$kind" == "client" ]]; then
      binary="$(mysql_host_client_binary 2>/dev/null || true)"
    else
      binary="$(mysql_host_dump_binary 2>/dev/null || true)"
    fi
    if [[ -z "$binary" ]]; then
      rm -f -- "$defaults"
      return 127
    fi
    if "$binary" --defaults-extra-file="$defaults" "$@"; then rc=0; else rc="$?"; fi
  else
    if docker exec -i "$MYSQL_CONTAINER" sh -eu -c '
      kind="$1"
      shift
      defaults="/tmp/server-backup-mysql.$$"
      trap '\''rm -f -- "$defaults"'\'' EXIT HUP INT TERM
      umask 077
      cat > "$defaults"
      if [ "$kind" = client ]; then
        binary="$(command -v mariadb 2>/dev/null || command -v mysql 2>/dev/null || true)"
      else
        binary="$(command -v mariadb-dump 2>/dev/null || command -v mysqldump 2>/dev/null || true)"
      fi
      [ -n "$binary" ] || exit 127
      "$binary" --defaults-extra-file="$defaults" "$@"
    ' sh "$kind" "$@" < "$defaults"; then rc=0; else rc="$?"; fi
  fi
  rm -f -- "$defaults"
  return "$rc"
}

mysql_dump_supports_option() {
  local option="$1" help
  help="$(run_mysql_tool dump --help 2>/dev/null || true)"
  grep -Fq -- "$option" <<< "$help"
}

mysql_query() {
  run_mysql_tool client --connect-timeout=10 --batch --raw --skip-column-names --execute "$1"
}

mysql_list_databases() {
  mysql_query 'SHOW DATABASES;'
}

mysql_business_databases() {
  mysql_list_databases | while IFS= read -r database; do
    case "$database" in
      information_schema|performance_schema|mysql|sys|'') ;;
      *) printf '%s\n' "$database" ;;
    esac
  done
}

mysql_database_mode_label() {
  case "$MYSQL_DATABASE_MODE" in
    selected) printf '指定数据库：%s' "$MYSQL_DATABASES" ;;
    business) printf '全部业务数据库（自动排除 4 个系统库）' ;;
    all) printf '全实例（包含 mysql/sys 与账户权限；虚拟库按服务端生成）' ;;
  esac
}

mysql_database_names_for_backup() {
  local item
  local -a selected
  case "$MYSQL_DATABASE_MODE" in
    selected)
      IFS=',' read -r -a selected <<< "$MYSQL_DATABASES"
      for item in "${selected[@]}"; do printf '%s\n' "$item"; done
      ;;
    business) mysql_business_databases ;;
    all) mysql_list_databases | grep -Ev '^(information_schema|performance_schema)$' ;;
  esac
}

validate_mysql_source() {
  local version database available
  local -a configured
  if [[ "$MYSQL_MODE" == "host" ]]; then
    if [[ "$MYSQL_CONNECTION" == "tcp" ]]; then
      [[ "$MYSQL_HOST" != *[[:space:]]* ]] || die "MYSQL_HOST 不能包含空白字符。"
    fi
    mysql_host_client_binary >/dev/null 2>&1 \
      || die "未找到 mysql/mariadb 查询客户端，请在配置菜单自动安装。"
    mysql_host_dump_binary >/dev/null 2>&1 \
      || die "未找到 mysqldump/mariadb-dump，请在配置菜单自动安装。"
    if [[ "$MYSQL_CONNECTION" == "socket" ]]; then
      [[ -S "$MYSQL_SOCKET" ]] || die "MySQL Unix Socket 不存在：$MYSQL_SOCKET"
    fi
  else
    command -v docker >/dev/null 2>&1 || die "未找到 Docker。"
    docker inspect "$MYSQL_CONTAINER" >/dev/null 2>&1 || die "未找到 MySQL 容器：$MYSQL_CONTAINER"
    [[ "$(docker inspect -f '{{.State.Running}}' "$MYSQL_CONTAINER" 2>/dev/null)" == "true" ]] \
      || die "MySQL 容器没有运行：$MYSQL_CONTAINER"
    docker exec "$MYSQL_CONTAINER" sh -c \
      'command -v mariadb >/dev/null 2>&1 || command -v mysql >/dev/null 2>&1' \
      || die "容器内没有 mysql/mariadb 查询客户端：$MYSQL_CONTAINER"
    docker exec "$MYSQL_CONTAINER" sh -c \
      'command -v mariadb-dump >/dev/null 2>&1 || command -v mysqldump >/dev/null 2>&1' \
      || die "容器内没有 mysqldump/mariadb-dump：$MYSQL_CONTAINER"
  fi
  if [[ "$MYSQL_MODE" == "host" ]]; then
    info "使用宿主机客户端：$(mysql_host_dump_binary)"
  else
    info "使用 Docker 容器内客户端：$MYSQL_CONTAINER"
  fi
  version="$(mysql_query 'SELECT VERSION();')" || die "无法连接 MySQL，请核对连接地址、账户、密码和权限。"
  [[ -n "$version" ]] || die "MySQL 返回了空版本信息。"
  available="$(mysql_list_databases)" || die "账户无权读取数据库列表。"
  if [[ "$MYSQL_DATABASE_MODE" == "selected" ]]; then
    IFS=',' read -r -a configured <<< "$MYSQL_DATABASES"
    for database in "${configured[@]}"; do
      grep -Fqx -- "$database" <<< "$available" \
        || die "MySQL 中没有找到指定数据库，或账户无权查看：$database"
    done
  elif [[ "$MYSQL_DATABASE_MODE" == "all" ]]; then
    [[ -n "$(mysql_query "SELECT 1 FROM mysql.user LIMIT 1;" 2>/dev/null)" ]] \
      || die "全实例备份需要读取 mysql 系统库；当前账户权限不足，请改用授权账号或选择业务库模式。"
  elif [[ "$MYSQL_DATABASE_MODE" == "business" ]]; then
    [[ -n "$(printf '%s\n' "$available" | grep -Ev '^(information_schema|performance_schema|mysql|sys)$')" ]] \
      || die "没有发现可备份的业务数据库。"
  fi
}

choose_mysql_interactive() {
  local choice default_choice connection_choice detected input_value has_password install_client
  local version available database index selection_default
  heading "扫描并配置 MySQL 数据库备份"
  scan_mysql_environment
  printf '\n连接来源：\n'
  printf '  1) 宿主机客户端（本机 TCP / Unix Socket / 远程 MySQL）\n'
  printf '  2) Docker 容器内客户端（容器内本地 Socket）\n'
  default_choice=1
  [[ "$MYSQL_MODE" == "docker" ]] && default_choice=2
  prompt_choice choice "请选择连接来源" 1 2 "$default_choice"
  if [[ "$choice" -eq 1 ]]; then
    MYSQL_MODE="host"
    if ! mysql_host_client_binary >/dev/null 2>&1 || ! mysql_host_dump_binary >/dev/null 2>&1; then
      warn "宿主机缺少完整的 MySQL/MariaDB 客户端工具。"
      prompt_yes_no install_client "是否现在自动安装 default-mysql-client" 1
      [[ "$install_client" -eq 1 ]] || die "没有客户端工具，无法配置宿主机/远程 MySQL 备份。"
      install_mysql_client_interactive
    fi
    printf '\n  1) TCP（可用于本机或远程数据库）\n'
    printf '  2) Unix Socket（适合本机数据库）\n'
    connection_choice=1
    [[ "$MYSQL_CONNECTION" == "socket" ]] && connection_choice=2
    prompt_choice choice "请选择连接协议" 1 2 "$connection_choice"
    if [[ "$choice" -eq 1 ]]; then
      MYSQL_CONNECTION="tcp"
      prompt_text input_value "MySQL 主机名或 IP" "$MYSQL_HOST" 1
      [[ "$input_value" =~ ^[A-Za-z0-9._:-]+$ ]] || die "MySQL 主机名或 IP 格式无效。"
      MYSQL_HOST="$input_value"
      prompt_uint_range MYSQL_PORT "MySQL TCP 端口" "$MYSQL_PORT" 65535
      [[ "$MYSQL_PORT" -ge 1 ]] || die "MySQL 端口不能为 0。"
    else
      MYSQL_CONNECTION="socket"
      if [[ ! -S "$MYSQL_SOCKET" ]]; then
        for input_value in /run/mysqld/mysqld.sock /var/run/mysqld/mysqld.sock /tmp/mysql.sock; do
          if [[ -S "$input_value" ]]; then MYSQL_SOCKET="$input_value"; break; fi
        done
      fi
      prompt_text input_value "MySQL Unix Socket 路径" "$MYSQL_SOCKET" 1
      input_value="$(normalize_absolute_path "$input_value")"
      is_safe_absolute_path "$input_value" || die "Socket 必须是不含空格和 .. 的绝对路径。"
      [[ -S "$input_value" ]] || die "没有找到 Unix Socket：$input_value"
      MYSQL_SOCKET="$input_value"
    fi
  else
    MYSQL_MODE="docker"
    MYSQL_CONNECTION="socket"
    command -v docker >/dev/null 2>&1 || die "未找到 Docker。"
    detected="$(detect_single_mysql_container 2>/dev/null || true)"
    [[ -n "$detected" ]] || detected="${MYSQL_CONTAINER:-mysql}"
    prompt_text input_value "MySQL/MariaDB Docker 容器名" "$detected" 1
    [[ "$input_value" =~ ^[A-Za-z0-9_.-]+$ ]] || die "Docker 容器名格式无效。"
    docker inspect "$input_value" >/dev/null 2>&1 || die "没有找到容器：$input_value"
    MYSQL_CONTAINER="$input_value"
  fi
  prompt_text input_value "数据库备份任务名称" "$MYSQL_TASK_NAME" 1
  is_safe_display_name "$input_value" || die "任务名称必须是 1 到 80 个可见字符。"
  MYSQL_TASK_NAME="$input_value"
  prompt_text input_value "MySQL 用户名" "$MYSQL_USER" 1
  [[ "$input_value" =~ ^[A-Za-z0-9_.@-]+$ ]] || die "MySQL 用户名格式无效。"
  MYSQL_USER="$input_value"
  has_password=1
  [[ -z "$MYSQL_PASSWORD" ]] && has_password=0
  prompt_yes_no has_password "该 MySQL 账户是否使用密码" "$has_password"
  if [[ "$has_password" -eq 1 ]]; then
    prompt_secret MYSQL_PASSWORD "MySQL 密码" "$MYSQL_PASSWORD"
  else
    MYSQL_PASSWORD=""
  fi
  CURRENT_STEP="测试 MySQL 连接"
  version="$(mysql_query 'SELECT VERSION();')" || die "无法连接 MySQL，请核对连接信息。"
  success "MySQL 连接成功，服务端版本：$version"
  available="$(mysql_list_databases)" || die "连接成功，但当前账户无权读取数据库列表。"
  printf '\n当前账户可见数据库：\n'
  index=0
  while IFS= read -r database; do
    [[ -n "$database" ]] || continue
    index="$((index + 1))"
    printf '  %2d) %s\n' "$index" "$database"
  done <<< "$available"
  printf '\n备份范围：\n'
  printf '  1) 指定一个或多个数据库\n'
  printf '  2) 全部业务数据库（自动排除 information_schema、performance_schema、mysql、sys）\n'
  printf '  3) 全实例（包含系统库与账户权限数据，需要较高权限）\n'
  case "$MYSQL_DATABASE_MODE" in selected) selection_default=1;; business) selection_default=2;; all) selection_default=3;; esac
  prompt_choice choice "请选择备份范围" 1 3 "$selection_default"
  case "$choice" in
    1)
      prompt_text input_value "数据库名，多个请用英文逗号分隔" "$MYSQL_DATABASES" 1
      input_value="${input_value//[[:space:]]/}"
      valid_mysql_database_selection "$input_value" \
        || die "数据库名仅支持常用字母、数字、下划线、点、美元符和连字符，并用英文逗号分隔；虚拟库 information_schema/performance_schema 不能导出。"
      MYSQL_DATABASE_MODE="selected"
      MYSQL_DATABASES="$input_value"
      ;;
    2) MYSQL_DATABASE_MODE="business"; MYSQL_DATABASES="" ;;
    3) MYSQL_DATABASE_MODE="all"; MYSQL_DATABASES="" ;;
  esac
  CURRENT_STEP="检查 MySQL 备份源"
  validate_mysql_source
  success "MySQL 备份源检查通过：$(mysql_database_mode_label)"
}

choose_backup_type_interactive() {
  local choice default_choice=1
  case "$BACKUP_TYPE" in
    komari) default_choice=2 ;;
    directory) default_choice=3 ;;
    mysql) default_choice=4 ;;
    nezha) default_choice=5 ;;
  esac
  heading "选择要备份的任务类型"
  printf '  1) 发卡备份：Dujiao-Next（数据库、上传文件和配置）\n'
  printf '  2) 探针备份：Komari（识别 Docker/二进制，SQLite 一致性快照）\n'
  printf '  3) 自定义目录：备份任意指定目录的全部普通文件\n'
  printf '  4) MySQL 数据库：自动扫描本机/容器并执行一致性逻辑备份\n'
  printf '  5) 探针备份：哪吒（识别 Docker/systemd/OpenRC，不停机备份，不含 TSDB）\n'
  prompt_choice choice "请选择" 1 5 "$default_choice" 1
  case "$choice" in
    1) BACKUP_TYPE="dujiao"; choose_deployment_interactive ;;
    2) BACKUP_TYPE="komari"; choose_komari_interactive ;;
    3) BACKUP_TYPE="directory"; choose_custom_directory_interactive ;;
    4) BACKUP_TYPE="mysql"; choose_mysql_interactive ;;
    5) BACKUP_TYPE="nezha"; choose_nezha_interactive ;;
  esac
}

configure_current_backup_source_interactive() {
  case "$BACKUP_TYPE" in
    dujiao) choose_deployment_interactive ;;
    komari) choose_komari_interactive ;;
    nezha) choose_nezha_interactive ;;
    directory) choose_custom_directory_interactive ;;
    mysql) choose_mysql_interactive ;;
    *) die "未知备份类型：$BACKUP_TYPE" ;;
  esac
}

validate_backup_source() {
  case "$BACKUP_TYPE" in
    dujiao) validate_deployment ;;
    komari) validate_komari_deployment ;;
    nezha) validate_nezha_deployment ;;
    directory) validate_custom_directory ;;
    mysql) validate_mysql_source ;;
    *) die "未知备份类型：$BACKUP_TYPE" ;;
  esac
}

install_base_dependencies() {
  CURRENT_STEP="安装 Debian 基础依赖"
  command -v apt-get >/dev/null 2>&1 || die "当前系统不支持 apt-get；本脚本面向 Debian/Ubuntu。"
  info "正在更新软件索引并安装所需组件..."
  apt-get update
  DEBIAN_FRONTEND=noninteractive apt-get install -y \
    ca-certificates curl unzip tar gzip coreutils findutils util-linux \
    sqlite3 openssh-client sshpass
  success "基础依赖安装完成。"
}

ossutil_arch_details() {
  case "$(uname -m)" in
    x86_64|amd64)
      printf '%s %s\n' "amd64" "3ae4d9fc85a7a6e9f5654d1599766f1a3a42a3692870887b5ae9338d582ef65a"
      ;;
    aarch64|arm64)
      printf '%s %s\n' "arm64" "f6c95ba0c2d2ef30290af686ce4d706c701f4734ce8090bee4288a77e3f1d764"
      ;;
    *) return 1 ;;
  esac
}

install_ossutil() {
  local details arch expected_hash url work binary
  if command -v ossutil >/dev/null 2>&1 && ossutil version 2>/dev/null | grep -q "$OSSUTIL_VERSION"; then
    info "ossutil $OSSUTIL_VERSION 已安装。"
    return 0
  fi
  CURRENT_STEP="下载并校验阿里云 ossutil"
  details="$(ossutil_arch_details)" || die "ossutil 不支持当前 CPU 架构：$(uname -m)"
  read -r arch expected_hash <<< "$details"
  url="https://gosspublic.alicdn.com/ossutil/v2/$OSSUTIL_VERSION/ossutil-$OSSUTIL_VERSION-linux-$arch.zip"
  work="$(mktemp -d /tmp/dujiao-backup-ossutil.XXXXXX)"
  register_temp "$work"
  info "正在下载 ossutil $OSSUTIL_VERSION（$arch）..."
  curl -fL --retry 3 --connect-timeout 15 "$url" -o "$work/ossutil.zip"
  printf '%s  %s\n' "$expected_hash" "$work/ossutil.zip" | sha256sum -c -
  unzip -q "$work/ossutil.zip" -d "$work/unpacked"
  binary="$(find "$work/unpacked" -type f -name ossutil -print -quit)"
  [[ -n "$binary" ]] || die "下载包内没有找到 ossutil。"
  install -o root -g root -m 0755 "$binary" /usr/local/bin/ossutil
  ossutil version | grep -q "$OSSUTIL_VERSION" || die "ossutil 版本校验失败。"
  success "ossutil $OSSUTIL_VERSION 安装完成。"
}

prompt_oss_access_key_id() {
  local value
  prompt_text value "AccessKey ID" "$OSS_ACCESS_KEY_ID" 1
  OSS_ACCESS_KEY_ID="$value"
}

prompt_oss_access_key_secret() {
  local value
  prompt_secret value "AccessKey Secret（输入时不会显示）" "$OSS_ACCESS_KEY_SECRET"
  OSS_ACCESS_KEY_SECRET="$value"
}

valid_oss_region() {
  # https://help.aliyun.com/zh/oss/user-guide/regions-and-endpoints
  # Keep explicit region IDs so a plausible typo cannot reach the next prompt.
  case "$1" in
    cn-hangzhou|cn-shanghai|cn-qingdao|cn-beijing|cn-zhangjiakou|cn-huhehaote|cn-wulanchabu|cn-shenzhen|cn-heyuan|cn-guangzhou|cn-chengdu|cn-hongkong|cn-wuhan-lr|cn-zhongwei|cn-north-2-gov-1|cn-hzfinance|cn-hzjbp-a|cn-hzjbp-b|cn-szfinance|cn-shenzhen-finance-1|cn-shanghai-finance-1|cn-beijing-finance-1|us-west-1|us-east-1|ap-southeast-1|ap-southeast-3|ap-southeast-5|ap-southeast-6|ap-southeast-7|ap-southeast-8|ap-northeast-1|ap-northeast-2|eu-central-1|eu-west-1|eu-west-2|me-east-1|sa-east-1|na-south-1) return 0 ;;
    *) return 1 ;;
  esac
}

valid_oss_endpoint() {
  local endpoint="$1" region="$2" endpoint_region
  [[ "$endpoint" =~ ^[A-Za-z0-9.-]+$ ]] || return 1
  if [[ "$endpoint" =~ ^oss-(.+)[.]aliyuncs[.]com$ ]]; then
    endpoint_region="${BASH_REMATCH[1]}"
    endpoint_region="${endpoint_region%-internal}"
    endpoint_region="${endpoint_region%-pub}"
    [[ "$endpoint_region" == "$region" ]] || return 1
  fi
}

prompt_oss_region() {
  local value
  while true; do
    prompt_text value "Region ID，例如 cn-hangzhou" "$OSS_REGION" 1
    if valid_oss_region "$value"; then
      if [[ "$OSS_ENDPOINT" == "oss-$OSS_REGION.aliyuncs.com" ]]; then
        OSS_ENDPOINT="oss-$value.aliyuncs.com"
      fi
      OSS_REGION="$value"
      break
    fi
    warn "Region ID 不在阿里云 OSS 官方地域列表中。请填写 cn-hongkong 等地域 ID，不能带 oss- 前缀、域名或 URL。"
  done
}

prompt_oss_endpoint() {
  local value
  [[ -n "$OSS_ENDPOINT" ]] || OSS_ENDPOINT="oss-$OSS_REGION.aliyuncs.com"
  while true; do
    prompt_text value "公网 Endpoint（不要写 https://）" "$OSS_ENDPOINT" 1
    value="${value#https://}"
    value="${value#http://}"
    if valid_oss_endpoint "$value" "$OSS_REGION"; then
      OSS_ENDPOINT="$value"
      break
    fi
    warn "Endpoint 格式不正确或与 Region ID 不匹配；当前地域应使用 oss-$OSS_REGION.aliyuncs.com。"
  done
}

prompt_oss_bucket() {
  local value
  while true; do
    prompt_text value "Bucket 名称" "$OSS_BUCKET" 1
    if [[ "$value" =~ ^[a-z0-9][a-z0-9-]{1,61}[a-z0-9]$ ]]; then
      OSS_BUCKET="$value"
      break
    fi
    warn "Bucket 名称格式不正确。"
  done
}

prompt_oss_prefix() {
  local value default_prefix
  default_prefix="${OSS_PREFIX:-server-backups/$(hostname -s)}"
  while true; do
    prompt_text value "OSS 内保存目录（可自定义）" "$default_prefix" 1
    value="$(normalize_oss_prefix "$value")"
    if [[ -n "$value" && "$value" != *".."* && "$value" != *"//"* && "$value" != *[[:cntrl:]]* ]]; then
      OSS_PREFIX="$value"
      break
    fi
    warn "OSS 目录不能为空，也不能含有 ..、连续斜杠或控制字符。"
  done
}

configure_oss_versioning_interactive() {
  local versioning
  prompt_yes_no versioning "这个 Bucket 是否开启了版本控制" "$OSS_VERSIONING_ENABLED"
  OSS_VERSIONING_ENABLED="$versioning"
  if [[ "$versioning" -eq 1 ]]; then
    printf '普通删除只会生成 DeleteMarker，历史版本仍占用空间。\n'
    printf '如果不永久删除，请在 OSS 控制台配置“历史版本生命周期”。\n'
    prompt_yes_no OSS_DELETE_ALL_VERSIONS "超过保留数时，是否永久删除该备份的所有历史版本" "$OSS_DELETE_ALL_VERSIONS"
  else
    OSS_DELETE_ALL_VERSIONS="0"
  fi
}

configure_oss_interactive() {
  heading "配置阿里云 OSS"
  printf 'Region ID 可在阿里云 OSS 控制台 -> Bucket 概览/基本信息中查看。\n'
  printf '示例：华东1（杭州）为 cn-hangzhou，Endpoint 为 oss-cn-hangzhou.aliyuncs.com。\n\n'
  prompt_oss_access_key_id
  prompt_oss_access_key_secret
  prompt_oss_region
  prompt_oss_endpoint
  prompt_oss_bucket
  prompt_oss_prefix
  configure_oss_versioning_interactive
  validate_oss_settings
}

ensure_sftp_key() {
  install -d -o root -g root -m 0700 "$KEY_DIR"
  if [[ ! -f "$SFTP_KEY_FILE" ]]; then
    CURRENT_STEP="生成 SFTP 专用 SSH 密钥"
    rm -f -- "$SFTP_KEY_FILE.pub"
    ssh-keygen -q -t ed25519 -N '' -C "backup-manager@$(hostname -s)" -f "$SFTP_KEY_FILE"
    success "已生成 SFTP 专用密钥：$SFTP_KEY_FILE"
  elif [[ ! -f "$SFTP_KEY_FILE.pub" ]]; then
    CURRENT_STEP="从 SFTP 私钥恢复公钥"
    ssh-keygen -y -f "$SFTP_KEY_FILE" > "$SFTP_KEY_FILE.pub"
    success "SFTP 公钥缺失，已从现有私钥安全恢复。"
  fi
  chown root:root "$SFTP_KEY_FILE" "$SFTP_KEY_FILE.pub"
  chmod 0600 "$SFTP_KEY_FILE"
  chmod 0644 "$SFTP_KEY_FILE.pub"
  touch "$SFTP_KNOWN_HOSTS"
  chown root:root "$SFTP_KNOWN_HOSTS"
  chmod 0600 "$SFTP_KNOWN_HOSTS"
}

pin_sftp_host_key() {
  local scan fingerprint accepted lookup
  CURRENT_STEP="获取并确认 SFTP 服务器指纹"
  scan="$(mktemp "$TMP_DIR/host-key.XXXXXX")"
  register_temp "$scan"
  ssh-keyscan -T 10 -p "$SFTP_PORT" "$SFTP_HOST" > "$scan" 2>/dev/null
  [[ -s "$scan" ]] || die "无法获取 SFTP 主机密钥，请检查 IP、端口和防火墙。"
  fingerprint="$(ssh-keygen -lf "$scan")"
  printf '\n请核对远端服务器 SSH 主机指纹：\n%s\n' "$fingerprint"
  prompt_yes_no accepted "确认信任以上主机指纹" 0
  [[ "$accepted" -eq 1 ]] || die "用户没有确认 SFTP 主机指纹。"
  lookup="$SFTP_HOST"
  [[ "$SFTP_PORT" -eq 22 ]] || lookup="[$SFTP_HOST]:$SFTP_PORT"
  ssh-keygen -R "$lookup" -f "$SFTP_KNOWN_HOSTS" >/dev/null 2>&1 || true
  rm -f -- "$SFTP_KNOWN_HOSTS.old"
  cat "$scan" >> "$SFTP_KNOWN_HOSTS"
  chmod 0600 "$SFTP_KNOWN_HOSTS"
}

sftp_ssh() {
  ssh -n \
    -i "$SFTP_KEY_FILE" \
    -p "$SFTP_PORT" \
    -o BatchMode=yes \
    -o IdentitiesOnly=yes \
    -o StrictHostKeyChecking=yes \
    -o UserKnownHostsFile="$SFTP_KNOWN_HOSTS" \
    -o ConnectTimeout=15 \
    "$SFTP_USER@$SFTP_HOST" "$@"
}

setup_sftp_authentication() {
  local password
  ensure_sftp_key
  install -d -o root -g root -m 0700 /root/.ssh
  pin_sftp_host_key
  if sftp_ssh "true" >/dev/null 2>&1; then
    info "现有专用密钥已可登录 SFTP 服务器。"
  else
    prompt_secret password "请输入 $SFTP_USER@$SFTP_HOST 的 SSH 登录密码（仅本次使用，不保存）" ""
    CURRENT_STEP="向 SFTP 服务器部署专用公钥"
    export SSHPASS="$password"
    sshpass -e ssh-copy-id \
      -i "$SFTP_KEY_FILE.pub" \
      -p "$SFTP_PORT" \
      -o IdentitiesOnly=yes \
      -o StrictHostKeyChecking=yes \
      -o UserKnownHostsFile="$SFTP_KNOWN_HOSTS" \
      "$SFTP_USER@$SFTP_HOST"
    unset SSHPASS
    password=""
  fi
  CURRENT_STEP="创建 SFTP 远端备份目录"
  sftp_ssh "umask 077; mkdir -p -- '$SFTP_REMOTE_DIR'; chmod 700 -- '$SFTP_REMOTE_DIR'"
  sftp_ssh "true"
  success "SFTP 密钥登录与远端目录配置完成；登录密码未保存。"
}

prompt_sftp_host() {
  local value
  while true; do
    prompt_text value "远端服务器 IP 或域名" "$SFTP_HOST" 1
    if [[ "$value" =~ ^[A-Za-z0-9._-]+$ ]]; then SFTP_HOST="$value"; break; fi
    warn "主机格式不正确。"
  done
}

prompt_sftp_port() {
  local value
  while true; do
    prompt_text value "SSH/SFTP 端口" "$SFTP_PORT" 1
    if validate_uint_between "$value" 1 65535; then SFTP_PORT="$value"; break; fi
    warn "端口必须为 1 到 65535。"
  done
}

prompt_sftp_user() {
  local value
  while true; do
    prompt_text value "SSH 用户名" "$SFTP_USER" 1
    if [[ "$value" =~ ^[A-Za-z_][A-Za-z0-9._-]*$ ]]; then SFTP_USER="$value"; break; fi
    warn "用户名格式不正确。"
  done
}

prompt_sftp_remote_dir() {
  local value
  while true; do
    prompt_text value "远端保存目录（可自定义）" "$SFTP_REMOTE_DIR" 1
    value="$(normalize_absolute_path "$value")"
    if is_safe_absolute_path "$value" && [[ "$value" != "/root" && "$value" != "/home" ]]; then
      SFTP_REMOTE_DIR="$value"
      break
    fi
    warn "请填写专用绝对路径，例如 /root/server-backups，不能含空格或 ..。"
  done
}

configure_sftp_interactive() {
  heading "配置 SFTP/SSH 异地备份"
  printf '首次配置需要远端 SSH 密码；脚本会下发专用密钥，之后不保存密码。\n'
  prompt_sftp_host
  prompt_sftp_port
  prompt_sftp_user
  prompt_sftp_remote_dir
  validate_sftp_settings
  setup_sftp_authentication
}

configure_targets_interactive() {
  local choice
  heading "选择备份目标"
  printf '  1) 阿里云 OSS\n'
  printf '  2) SFTP/SSH 远程服务器\n'
  printf '  3) OSS + SFTP 双目标\n'
  printf '  4) 仅本地（以后可在管理菜单开启远端）\n'
  prompt_choice choice "请选择" 1 4 1
  case "$choice" in
    1)
      OSS_ENABLED="1"; SFTP_ENABLED="0"
      install_ossutil
      configure_oss_interactive
      ;;
    2)
      OSS_ENABLED="0"; SFTP_ENABLED="1"
      configure_sftp_interactive
      ;;
    3)
      OSS_ENABLED="1"; SFTP_ENABLED="1"
      install_ossutil
      configure_oss_interactive
      configure_sftp_interactive
      ;;
    4)
      OSS_ENABLED="0"; SFTP_ENABLED="0"
      warn "当前只保存在本机；服务器磁盘损坏时本地备份也会丢失。"
      ;;
  esac
}

configure_retention_interactive() {
  local value
  heading "设置备份保留数量"
  while true; do
    prompt_text value "本地及已启用远端最多保留多少个完整备份" "$MAX_BACKUPS" 1
    if validate_uint_between "$value" 1 10000; then
      MAX_BACKUPS="$value"
      break
    fi
    warn "请输入 1 到 10000 之间的整数。"
  done
}

timer_total_seconds() {
  printf '%s' "$((TIMER_DAYS * 86400 + TIMER_HOURS * 3600 + TIMER_MINUTES * 60))"
}

format_interval() {
  printf '%s天 %s小时 %s分钟' "$TIMER_DAYS" "$TIMER_HOURS" "$TIMER_MINUTES"
}

systemd_available() {
  command -v systemctl >/dev/null 2>&1 && [[ -d /run/systemd/system ]]
}

write_systemd_units() {
  local seconds
  seconds="$(timer_total_seconds)"
  [[ "$seconds" -ge 60 ]] || die "定时间隔必须至少为 1 分钟。"
  CURRENT_STEP="写入 systemd 定时任务"
  cat > "$SERVICE_FILE" <<SERVICE
[Unit]
Description=Server Backup Manager task
After=docker.service network-online.target
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=$INSTALLED_SCRIPT backup --scheduled
User=root
Group=root
UMask=0077
Nice=10
IOSchedulingClass=best-effort
IOSchedulingPriority=7
TimeoutStartSec=infinity
SERVICE
  cat > "$TIMER_FILE" <<TIMER
[Unit]
Description=Run Server Backup Manager every $(format_interval)

[Timer]
OnActiveSec=${seconds}s
OnUnitInactiveSec=${seconds}s
AccuracySec=1s
RandomizedDelaySec=0
Unit=dujiao-backup.service

[Install]
WantedBy=timers.target
TIMER
  chmod 0644 "$SERVICE_FILE" "$TIMER_FILE"
}

activate_timer() {
  systemd_available || die "当前系统没有运行 systemd；可改用宝塔计划任务。"
  write_systemd_units
  systemctl daemon-reload
  systemctl enable dujiao-backup.timer
  systemctl restart dujiao-backup.timer
  success "定时备份已启用：每 $(format_interval) 执行一次（上一轮结束后重新计时）。"
}

disable_timer() {
  if systemd_available; then
    systemctl disable --now dujiao-backup.timer >/dev/null 2>&1 || true
    systemctl daemon-reload
  fi
  TIMER_ENABLED="0"
  save_config
  success "脚本内置的 systemd 定时备份已停用。"
}

prompt_timer_interval_interactive() {
  local days hours minutes seconds
  heading "修改定时备份间隔"
  printf '三个数表示“间隔”，不是固定钟点；0 表示该项不参与。\n'
  printf '例如：0天 0小时 2分钟 = 每2分钟；1天 2小时 30分钟 = 每26小时30分钟。\n'
  printf '小时限定 0-23，分钟限定 0-59；三个数不能全部为 0。\n\n'
  while true; do
    prompt_uint_range days "天数" "$TIMER_DAYS" 3650
    prompt_uint_range hours "小时" "$TIMER_HOURS" 23
    prompt_uint_range minutes "分钟" "$TIMER_MINUTES" 59
    TIMER_DAYS="$days"
    TIMER_HOURS="$hours"
    TIMER_MINUTES="$minutes"
    seconds="$(timer_total_seconds)"
    [[ "$seconds" -ge 60 ]] && break
    warn "三个数不能全部为 0，最短间隔为 1 分钟，请重新输入。"
  done
}

enable_timer_interactive() {
  if [[ "$(timer_total_seconds)" -lt 60 ]]; then
    warn "当前保存的间隔无效，请先重新设置。"
    prompt_timer_interval_interactive
  fi
  TIMER_ENABLED="1"
  activate_timer
  save_config
}

edit_timer_interval_interactive() {
  local was_enabled="$TIMER_ENABLED"
  prompt_timer_interval_interactive
  if [[ "$was_enabled" -eq 1 ]]; then
    TIMER_ENABLED="1"
    activate_timer
    save_config
    success "定时间隔已修改并立即生效。"
  else
    TIMER_ENABLED="0"
    save_config
    success "定时间隔已保存；当前仍为停用状态。"
  fi
}

set_timer_interactive() {
  prompt_timer_interval_interactive
  enable_timer_interactive
}

configure_timer_during_install() {
  local enabled
  heading "配置自动备份"
  prompt_yes_no enabled "是否启用脚本内置的 systemd 定时备份" 1
  if [[ "$enabled" -eq 1 ]]; then
    set_timer_interactive
  else
    TIMER_ENABLED="0"
    save_config
    info "未启用内置定时；之后可运行 dujiao-backup 打开管理菜单。"
  fi
}

oss_export_environment() {
  export OSS_ACCESS_KEY_ID OSS_ACCESS_KEY_SECRET OSS_REGION OSS_ENDPOINT
}

oss_destination_id() {
  printf 'oss://%s/%s' "$OSS_BUCKET" "$OSS_PREFIX"
}

oss_archive_uri() {
  printf '%s/%s' "$(oss_destination_id)" "$1"
}

sftp_destination_id() {
  printf 'sftp://%s@%s:%s%s' "$SFTP_USER" "$SFTP_HOST" "$SFTP_PORT" "$SFTP_REMOTE_DIR"
}

json_string_field() {
  local field="$1"
  awk -F'"' -v key="$field" '$2 == key {print $4; exit}'
}

oss_upload_and_verify() {
  local local_file="$1"
  local uri="$2"
  local local_size local_sha stat_json remote_size remote_sha
  local_size="$(stat -c %s "$local_file")"
  local_sha="$(sha256sum "$local_file" | awk '{print $1}')"
  # 不使用 ossutil --checksum：该选项会跳过同内容对象，无法为旧对象补写校验元数据。
  ossutil cp "$local_file" "$uri" -f --no-progress \
    --metadata "dujiao-sha256=$local_sha"
  stat_json="$(ossutil stat "$uri" --output-format json)"
  remote_size="$(printf '%s\n' "$stat_json" | json_string_field 'Content-Length')"
  remote_sha="$(printf '%s\n' "$stat_json" | json_string_field 'X-Oss-Meta-Dujiao-Sha256')"
  [[ "$remote_size" == "$local_size" ]] || die "OSS 上传后大小不一致：本地 $local_size，远端 ${remote_size:-未知}。"
  [[ "$remote_sha" == "$local_sha" ]] || die "OSS 上传后 SHA256 元数据校验失败。"
}

test_oss_connection() {
  local probe name uri
  validate_oss_settings
  install_ossutil
  oss_export_environment
  probe="$(mktemp "$TMP_DIR/oss-test.XXXXXX")"
  register_temp "$probe"
  printf 'Backup manager connection test: %s\n' "$(now)" > "$probe"
  name=".dujiao-backup-connection-test"
  uri="$(oss_destination_id)/$name"
  CURRENT_STEP="测试 OSS 上传"
  oss_upload_and_verify "$probe" "$uri"
  if [[ "$OSS_DELETE_ALL_VERSIONS" -eq 1 ]]; then
    ossutil rm "$uri" -f --all-versions
  else
    ossutil rm "$uri" -f
  fi
  success "OSS 连接、上传、校验和删除测试通过：$(oss_destination_id)/"
}

sftp_upload_file() {
  local local_file="$1"
  local remote_name="$2"
  local remote_final remote_partial expected batch
  [[ "$remote_name" =~ ^[A-Za-z0-9._-]+$ ]] || die "拒绝上传不安全的远端文件名。"
  remote_final="$SFTP_REMOTE_DIR/$remote_name"
  remote_partial="$remote_final.partial"
  expected="$(sha256sum "$local_file" | awk '{print $1}')"
  batch="$(mktemp "$TMP_DIR/sftp-batch.XXXXXX")"
  register_temp "$batch"
  printf 'put "%s" "%s"\n' "$local_file" "$remote_partial" > "$batch"
  sftp \
    -q \
    -b "$batch" \
    -P "$SFTP_PORT" \
    -i "$SFTP_KEY_FILE" \
    -o BatchMode=yes \
    -o IdentitiesOnly=yes \
    -o StrictHostKeyChecking=yes \
    -o UserKnownHostsFile="$SFTP_KNOWN_HOSTS" \
    -o ConnectTimeout=15 \
    "$SFTP_USER@$SFTP_HOST"
  sftp_ssh "set -eu; actual=\$(sha256sum '$remote_partial'); actual=\${actual%% *}; test \"\$actual\" = '$expected'; mv -f -- '$remote_partial' '$remote_final'"
}

test_sftp_connection() {
  local probe name
  validate_sftp_settings
  [[ -f "$SFTP_KEY_FILE" ]] || die "SFTP 专用私钥不存在，请重新配置 SFTP。"
  [[ -f "$SFTP_KNOWN_HOSTS" ]] || die "SFTP 主机指纹文件不存在，请重新配置 SFTP。"
  probe="$(mktemp "$TMP_DIR/sftp-test.XXXXXX")"
  register_temp "$probe"
  printf 'Backup manager connection test: %s\n' "$(now)" > "$probe"
  name=".dujiao-backup-test-$(hostname -s)-$$"
  CURRENT_STEP="测试 SFTP 上传"
  sftp_upload_file "$probe" "$name"
  sftp_ssh "rm -f -- '$SFTP_REMOTE_DIR/$name' '$SFTP_REMOTE_DIR/$name.partial'"
  success "SFTP 密钥登录、上传、校验、原子改名和删除测试通过。"
}

test_targets_command() {
  require_root
  ensure_runtime_dirs
  load_config || die "尚未安装或配置。"
  validate_backup_source
  [[ "$OSS_ENABLED" -eq 0 ]] || test_oss_connection
  [[ "$SFTP_ENABLED" -eq 0 ]] || test_sftp_connection
  if [[ "$OSS_ENABLED" -eq 0 && "$SFTP_ENABLED" -eq 0 ]]; then
    warn "当前仅本地备份，没有需要测试的远端目标。"
  fi
}

valid_archive_name() {
  local regex
  regex="^$(archive_prefix)-[0-9]{8}-[0-9]{6}[.]tar$"
  [[ "$1" =~ $regex ]]
}

valid_supported_archive_name() {
  [[ "$1" =~ ^(dujiao-next|komari|directory|mysql|nezha)-[0-9]{8}-[0-9]{6}[.]tar$ ]]
}

archive_marker() {
  printf '%s/%s.%s.ok' "$STATE_DIR" "$1" "$2"
}

marker_matches() {
  local marker="$1"
  local destination="$2"
  [[ -f "$marker" ]] || return 1
  [[ "$(< "$marker")" == "$destination" ]]
}

write_marker() {
  local marker="$1"
  local destination="$2"
  local temporary="$marker.new.$$"
  printf '%s\n' "$destination" > "$temporary"
  chmod 0600 "$temporary"
  mv -f -- "$temporary" "$marker"
}

create_dujiao_archive() {
  local stamp archive_name archive_path work database_name
  local app_image upload_files database_size partial config_stage config_member postgres_database
  local -a config_items
  CURRENT_STEP="创建本地一致性备份"
  stamp="$(date +%Y%m%d-%H%M%S)"
  archive_name="dujiao-next-$stamp.tar"
  archive_path="$BACKUP_DIR/$archive_name"
  while [[ -e "$archive_path" ]]; do
    sleep 1
    stamp="$(date +%Y%m%d-%H%M%S)"
    archive_name="dujiao-next-$stamp.tar"
    archive_path="$BACKUP_DIR/$archive_name"
  done
  work="$(mktemp -d "$TMP_DIR/backup-$stamp.XXXXXX")"
  register_temp "$work"
  partial="$BACKUP_DIR/.$archive_name.partial"
  ACTIVE_PARTIAL="$partial"
  info "开始创建完整备份：$archive_name"

  if [[ "$DEPLOY_MODE" == "postgres" ]]; then
    database_name="database.dump"
    postgres_database="$(dujiao_postgres_database_name)" || die "无法解析应用的 PostgreSQL 数据库名称。"
    CURRENT_STEP="执行 PostgreSQL pg_dump"
    docker exec "$PG_CONTAINER" sh -eu -c \
      'database="$1"; database="${database:-${POSTGRES_DB:-${POSTGRES_USER:-postgres}}}"; exec pg_dump --username="${POSTGRES_USER:-postgres}" --dbname="$database" --format=custom --compress=6' \
      sh "$postgres_database" \
      > "$work/$database_name"
    [[ -s "$work/$database_name" ]] || die "PostgreSQL 导出文件为空。"
    CURRENT_STEP="校验 PostgreSQL dump"
    docker exec -i "$PG_CONTAINER" pg_restore --list < "$work/$database_name" >/dev/null
  else
    database_name="database.sqlite"
    CURRENT_STEP="创建 SQLite 在线一致性快照"
    sqlite3 "$DB_FILE" ".timeout 30000" ".backup '$work/$database_name'"
    [[ -s "$work/$database_name" ]] || die "SQLite 快照为空。"
    [[ "$(sqlite3 "$work/$database_name" 'PRAGMA quick_check;')" == "ok" ]] || die "SQLite 快照完整性校验失败。"
  fi

  CURRENT_STEP="打包上传图片"
  tar -C "$DUJIAO_UPLOAD_DIR" -czf "$work/uploads.tar.gz" --transform 's,^\.,uploads,' -- .
  tar -tzf "$work/uploads.tar.gz" >/dev/null
  CURRENT_STEP="打包配置文件"
  config_stage="$work/config-staging"
  mkdir -p "$config_stage/config"
  config_member="config.yml"
  [[ "$DUJIAO_CONFIG_FILE" != "$APP_DIR/config/config.yml" ]] || config_member="config/config.yml"
  cp -- "$DUJIAO_CONFIG_FILE" "$config_stage/$config_member"
  config_items=("$config_member")
  if [[ -f "$APP_DIR/.env" ]]; then
    cp -- "$APP_DIR/.env" "$config_stage/.env"
    config_items+=(".env")
  fi
  if [[ -n "$COMPOSE_FILE" ]]; then
    cp -- "$COMPOSE_FILE" "$config_stage/$(basename "$COMPOSE_FILE")"
    config_items+=("$(basename "$COMPOSE_FILE")")
  fi
  tar -C "$config_stage" -czf "$work/config.tar.gz" -- "${config_items[@]}"
  tar -tzf "$work/config.tar.gz" >/dev/null

  app_image="$(docker inspect --format '{{.Config.Image}}' "${DUJIAO_CONTAINER:-dujiao-next}" 2>/dev/null || printf 'unknown')"
  upload_files="$(find "$DUJIAO_UPLOAD_DIR" -type f | wc -l | tr -d ' ')"
  database_size="$(stat -c %s "$work/$database_name")"
  {
    printf 'backup_manager_version=%s\n' "$VERSION"
    printf 'created_at=%s\n' "$(now)"
    printf 'hostname=%s\n' "$(hostname)"
    printf 'application=dujiao-next\n'
    printf 'deploy_mode=%s\n' "$DEPLOY_MODE"
    printf 'database_file=%s\n' "$database_name"
    printf 'database_size=%s\n' "$database_size"
    printf 'app_image=%s\n' "$app_image"
    printf 'upload_files=%s\n' "$upload_files"
    printf 'compose_file=%s\n' "${COMPOSE_FILE##*/}"
    printf 'source_config=%s\n' "$DUJIAO_CONFIG_FILE"
    printf 'source_uploads=%s\n' "$DUJIAO_UPLOAD_DIR"
    [[ "$DEPLOY_MODE" != postgres ]] || printf 'source_database=%s\n' "$postgres_database"
  } > "$work/manifest.txt"

  CURRENT_STEP="生成并核对备份校验和"
  (
    cd "$work"
    sha256sum "$database_name" uploads.tar.gz config.tar.gz manifest.txt > SHA256SUMS
    sha256sum -c SHA256SUMS >/dev/null
  )
  CURRENT_STEP="生成最终 TAR 备份包"
  tar -C "$work" -cf "$partial" \
    "$database_name" uploads.tar.gz config.tar.gz manifest.txt SHA256SUMS
  tar -tf "$partial" >/dev/null
  chmod 0600 "$partial"
  mv -f -- "$partial" "$archive_path"
  ACTIVE_PARTIAL=""
  CREATED_ARCHIVE="$archive_path"
  success "本地完整备份已生成：$archive_path（$(stat -c %s "$archive_path") 字节）"
}

create_komari_archive() {
  local stamp archive_name archive_path work partial unexpected
  local app_image database_size data_files
  CURRENT_STEP="创建 Komari 本地一致性备份"
  stamp="$(date +%Y%m%d-%H%M%S)"
  archive_name="komari-$stamp.tar"
  archive_path="$BACKUP_DIR/$archive_name"
  while [[ -e "$archive_path" ]]; do
    sleep 1
    stamp="$(date +%Y%m%d-%H%M%S)"
    archive_name="komari-$stamp.tar"
    archive_path="$BACKUP_DIR/$archive_name"
  done
  work="$(mktemp -d "$TMP_DIR/backup-$stamp.XXXXXX")"
  register_temp "$work"
  install -d -m 0700 "$work/data"
  partial="$BACKUP_DIR/.$archive_name.partial"
  ACTIVE_PARTIAL="$partial"
  info "开始创建 Komari 完整备份：$archive_name"

  unexpected="$(find -P "$KOMARI_DATA_DIR" -xdev ! -type d ! -type f -print -quit)"
  [[ -z "$unexpected" ]] || die "Komari data 中发现链接或特殊文件，已拒绝打包：$unexpected"

  CURRENT_STEP="复制 Komari data 非数据库文件"
  tar -C "$KOMARI_DATA_DIR" \
    --exclude='./komari.db' \
    --exclude='./komari.db-*' \
    -cf - -- . | tar -C "$work/data" -xf -

  CURRENT_STEP="创建 Komari SQLite 在线一致性快照"
  sqlite3 "$KOMARI_DB_FILE" ".timeout 30000" ".backup '$work/data/komari.db'"
  [[ -s "$work/data/komari.db" ]] || die "Komari SQLite 快照为空。"
  [[ "$(sqlite3 "$work/data/komari.db" 'PRAGMA quick_check;')" == "ok" ]] \
    || die "Komari SQLite 快照完整性校验失败。"

  CURRENT_STEP="打包 Komari data 文件夹"
  tar -C "$work" -czf "$work/data.tar.gz" -- data
  tar -tzf "$work/data.tar.gz" >/dev/null
  database_size="$(stat -c %s "$work/data/komari.db")"
  data_files="$(find "$work/data" -xdev -type f | wc -l | tr -d ' ')"
  app_image=binary
  if [[ "$KOMARI_MODE" == docker ]]; then
    app_image="$(docker inspect --format '{{.Config.Image}}' "$KOMARI_CONTAINER" 2>/dev/null || printf 'unknown')"
  fi
  {
    printf 'backup_manager_version=%s\n' "$VERSION"
    printf 'backup_format=1\n'
    printf 'created_at=%s\n' "$(now)"
    printf 'hostname=%s\n' "$(hostname)"
    printf 'application=komari\n'
    printf 'deployment_mode=%s\n' "$KOMARI_MODE"
    printf 'container_name=%s\n' "$KOMARI_CONTAINER"
    printf 'container_data_path=/app/data\n'
    printf 'host_data_path=%s\n' "$KOMARI_DATA_DIR"
    printf 'database_file=data/komari.db\n'
    printf 'database_size=%s\n' "$database_size"
    printf 'data_files=%s\n' "$data_files"
    printf 'app_image=%s\n' "$app_image"
  } > "$work/manifest.txt"

  CURRENT_STEP="生成并核对 Komari 备份校验和"
  (
    cd "$work"
    sha256sum data.tar.gz manifest.txt > SHA256SUMS
    sha256sum -c SHA256SUMS >/dev/null
  )
  CURRENT_STEP="生成最终 Komari TAR 备份包"
  tar -C "$work" -cf "$partial" data.tar.gz manifest.txt SHA256SUMS
  tar -tf "$partial" >/dev/null
  chmod 0600 "$partial"
  mv -f -- "$partial" "$archive_path"
  ACTIVE_PARTIAL=""
  CREATED_ARCHIVE="$archive_path"
  success "Komari 本地完整备份已生成：$archive_path（$(stat -c %s "$archive_path") 字节）"
}

copy_nezha_deployment_file() {
  local source="$1" destination="$2"
  [[ -f "$source" && ! -L "$source" && -r "$source" ]] || die "哪吒部署配置必须是可读普通文件：$source"
  cp -p -- "$source" "$destination"
  cmp -s -- "$source" "$destination" || die "哪吒部署配置在备份期间发生变化，请重试：$source"
}

create_nezha_archive() {
  local stamp archive_name archive_path work partial service_file="" app_image="binary"
  local attempt stable=0 file
  CURRENT_STEP="创建哪吒不停机备份（不含 TSDB）"
  stamp="$(date +%Y%m%d-%H%M%S)"
  archive_name="nezha-$stamp.tar"
  archive_path="$BACKUP_DIR/$archive_name"
  while [[ -e "$archive_path" ]]; do
    sleep 1
    stamp="$(date +%Y%m%d-%H%M%S)"
    archive_name="nezha-$stamp.tar"
    archive_path="$BACKUP_DIR/$archive_name"
  done
  work="$(mktemp -d "$TMP_DIR/backup-nezha-$stamp.XXXXXX")"
  register_temp "$work"
  install -d -m 0700 "$work/dashboard/data"
  partial="$BACKUP_DIR/.$archive_name.partial"
  ACTIVE_PARTIAL="$partial"
  if [[ "$NEZHA_MODE" == docker ]]; then
    app_image="$(docker inspect --format '{{.Config.Image}}' "$NEZHA_CONTAINER")"
  elif [[ "$NEZHA_MODE" == systemd ]]; then
    service_file="$(systemctl show "$NEZHA_SERVICE" -p FragmentPath --value)"
  else
    service_file="/etc/init.d/$NEZHA_SERVICE"
  fi
  info "开始创建哪吒在线备份：$archive_name；Dashboard 保持运行，TSDB 不进入归档。"
  # Capture configuration around the online database snapshot. If settings are
  # being rewritten, retry instead of publishing a database with a torn config.
  for attempt in 1 2 3; do
    CURRENT_STEP="读取哪吒在线备份源（第 $attempt 次）"
    validate_nezha_deployment
    for file in config.yaml backup.yaml; do
      if [[ -e "$NEZHA_DATA_DIR/$file" || -L "$NEZHA_DATA_DIR/$file" ]]; then
        cp -p -- "$NEZHA_DATA_DIR/$file" "$work/dashboard/data/$file"
      else
        rm -f -- "$work/dashboard/data/$file"
      fi
    done
    CURRENT_STEP="创建哪吒 SQLite 在线快照（包含已提交的 WAL 数据）"
    rm -f -- "$work/dashboard/data/sqlite.db" "$work/dashboard/data/sqlite.db-wal" "$work/dashboard/data/sqlite.db-shm" "$work/dashboard/data/sqlite.db-journal"
    sqlite3 "$NEZHA_DATA_DIR/sqlite.db" '.timeout 30000' ".backup '$work/dashboard/data/sqlite.db'"
    [[ -s "$work/dashboard/data/sqlite.db" ]] || die "哪吒 SQLite 在线快照为空。"
    stable=1
    for file in config.yaml backup.yaml; do
      if [[ -f "$work/dashboard/data/$file" ]]; then
        if [[ -L "$NEZHA_DATA_DIR/$file" ]] || ! cmp -s -- "$NEZHA_DATA_DIR/$file" "$work/dashboard/data/$file"; then stable=0; fi
      elif [[ -e "$NEZHA_DATA_DIR/$file" || -L "$NEZHA_DATA_DIR/$file" ]]; then
        stable=0
      fi
    done
    [[ "$stable" -eq 0 ]] || break
    warn "哪吒配置在数据库快照期间发生变化，正在重试。"
  done
  [[ "$stable" -eq 1 ]] || die "哪吒配置持续变化，未发布备份，请稍后重试。"
  CURRENT_STEP="校验哪吒 SQLite 在线快照"
  # Only the temporary snapshot changes journal mode; the live database is untouched.
  sqlite3 "$work/dashboard/data/sqlite.db" 'PRAGMA journal_mode=DELETE;' >/dev/null
  [[ "$(sqlite3 "$work/dashboard/data/sqlite.db" 'PRAGMA quick_check;')" == ok ]] || die "哪吒 SQLite 在线快照完整性校验失败。"
  CURRENT_STEP="保存哪吒部署配置"
  for file in .env docker-compose.yaml docker-compose.yml compose.yaml compose.yml; do
    [[ -e "$NEZHA_DASHBOARD_DIR/$file" || -L "$NEZHA_DASHBOARD_DIR/$file" ]] || continue
    copy_nezha_deployment_file "$NEZHA_DASHBOARD_DIR/$file" "$work/dashboard/$file"
  done
  if [[ -n "$service_file" ]]; then
    [[ -f "$service_file" && -r "$service_file" ]] || die "无法读取哪吒服务定义：$service_file"
    cp -L -- "$service_file" "$work/dashboard/backup-service.txt"
    cmp -s -- "$service_file" "$work/dashboard/backup-service.txt" || die "哪吒服务定义在备份期间发生变化，请重试。"
  fi
  chmod --reference="$NEZHA_DASHBOARD_DIR" "$work/dashboard"
  chown --reference="$NEZHA_DASHBOARD_DIR" "$work/dashboard"
  chmod --reference="$NEZHA_DATA_DIR" "$work/dashboard/data"
  chown --reference="$NEZHA_DATA_DIR" "$work/dashboard/data"
  chown --reference="$NEZHA_DATA_DIR/sqlite.db" "$work/dashboard/data/sqlite.db"
  chmod --reference="$NEZHA_DATA_DIR/sqlite.db" "$work/dashboard/data/sqlite.db"
  CURRENT_STEP="打包哪吒数据库快照和配置"
  tar -C "$work" -czf "$work/dashboard.tar.gz" -- dashboard
  {
    printf 'backup_manager_version=%s\nbackup_format=2\napplication=nezha\n' "$VERSION"
    printf 'created_at=%s\nhostname=%s\n' "$(now)" "$(hostname)"
    printf 'deployment_mode=%s\nsource_directory=%s\nhost_data_path=%s\n' "$NEZHA_MODE" "$NEZHA_DASHBOARD_DIR" "$NEZHA_DATA_DIR"
    printf 'container_name=%s\nservice_name=%s\napp_image=%s\n' "$NEZHA_CONTAINER" "$NEZHA_SERVICE" "$app_image"
    printf 'payload=dashboard.tar.gz\nconsistency=sqlite-online-backup\ntsdb=excluded\n'
    printf 'external_dependencies=reverse-proxy-and-certificates-require-separate-backup\n'
  } > "$work/manifest.txt"
  (cd "$work"; sha256sum dashboard.tar.gz manifest.txt > SHA256SUMS; sha256sum -c SHA256SUMS >/dev/null)
  tar -C "$work" -cf "$partial" dashboard.tar.gz manifest.txt SHA256SUMS
  chmod 0600 "$partial"
  mv -f -- "$partial" "$archive_path"
  ACTIVE_PARTIAL=""
  CREATED_ARCHIVE="$archive_path"
  success "哪吒不停机备份已生成：$archive_path（不含 TSDB）"
}

create_directory_archive() {
  local stamp archive_name archive_path work partial unexpected
  local file_count source_bytes
  CURRENT_STEP="创建自定义目录本地归档"
  stamp="$(date +%Y%m%d-%H%M%S)"
  archive_name="directory-$stamp.tar"
  archive_path="$BACKUP_DIR/$archive_name"
  while [[ -e "$archive_path" ]]; do
    sleep 1
    stamp="$(date +%Y%m%d-%H%M%S)"
    archive_name="directory-$stamp.tar"
    archive_path="$BACKUP_DIR/$archive_name"
  done
  work="$(mktemp -d "$TMP_DIR/backup-directory-$stamp.XXXXXX")"
  register_temp "$work"
  partial="$BACKUP_DIR/.$archive_name.partial"
  ACTIVE_PARTIAL="$partial"
  info "开始创建自定义目录备份：$archive_name"
  unexpected="$(find -P "$CUSTOM_DIR" ! -type d ! -type f -print -quit)"
  [[ -z "$unexpected" ]] || die "归档前发现符号链接或特殊文件：$unexpected"
  while IFS= read -r -d '' unexpected; do
    [[ "$unexpected" != *[[:cntrl:]]* ]] \
      || die "归档前发现包含控制字符的文件名：$unexpected"
  done < <(find -P "$CUSTOM_DIR" -mindepth 1 -print0)
  file_count="$(find -P "$CUSTOM_DIR" -type f | wc -l | tr -d ' ')"
  source_bytes="$(du -sb -- "$CUSTOM_DIR" | awk '{print $1}')"
  CURRENT_STEP="打包自定义目录 $CUSTOM_DIR"
  if tar -C "$CUSTOM_DIR" -czf "$work/directory.tar.gz" -- .; then
    :
  else
    local tar_rc="$?"
    if [[ "$tar_rc" -eq 1 ]]; then
      die "源目录在打包期间发生变化，未生成有效备份。若目录属于哪吒，请在配置中心选择 5) 哪吒备份；其他业务请暂停写入后重试。"
    fi
    die "打包自定义目录失败（tar 退出码 $tar_rc）：$CUSTOM_DIR"
  fi
  tar -tzf "$work/directory.tar.gz" >/dev/null
  validate_tar_member_types "$work/directory.tar.gz" gzip "-d" \
    || die "自定义目录归档中出现符号链接或特殊文件。"
  validate_inner_tar_paths "$work/directory.tar.gz" directory \
    || die "自定义目录归档中出现不安全路径。"
  {
    printf 'backup_manager_version=%s\n' "$VERSION"
    printf 'backup_format=1\n'
    printf 'created_at=%s\n' "$(now)"
    printf 'hostname=%s\n' "$(hostname)"
    printf 'application=custom-directory\n'
    printf 'task_name=%s\n' "$CUSTOM_DIR_NAME"
    printf 'source_directory=%s\n' "$CUSTOM_DIR"
    printf 'payload=directory.tar.gz\n'
    printf 'file_count=%s\n' "$file_count"
    printf 'source_bytes=%s\n' "$source_bytes"
    printf 'symlink_policy=reject\n'
  } > "$work/manifest.txt"
  CURRENT_STEP="生成并核对自定义目录备份校验和"
  (
    cd "$work"
    sha256sum directory.tar.gz manifest.txt > SHA256SUMS
    sha256sum -c SHA256SUMS >/dev/null
  )
  CURRENT_STEP="生成最终自定义目录 TAR 备份包"
  tar -C "$work" -cf "$partial" directory.tar.gz manifest.txt SHA256SUMS
  tar -tf "$partial" >/dev/null
  chmod 0600 "$partial"
  mv -f -- "$partial" "$archive_path"
  ACTIVE_PARTIAL=""
  CREATED_ARCHIVE="$archive_path"
  success "自定义目录备份已生成：$archive_path（$(stat -c %s "$archive_path") 字节）"
}

create_mysql_archive() {
  local stamp archive_name archive_path work partial database_list server_version
  local dump_bytes list_file
  local -a databases dump_args
  CURRENT_STEP="创建 MySQL 一致性逻辑备份"
  stamp="$(date +%Y%m%d-%H%M%S)"
  archive_name="mysql-$stamp.tar"
  archive_path="$BACKUP_DIR/$archive_name"
  while [[ -e "$archive_path" ]]; do
    sleep 1
    stamp="$(date +%Y%m%d-%H%M%S)"
    archive_name="mysql-$stamp.tar"
    archive_path="$BACKUP_DIR/$archive_name"
  done
  work="$(mktemp -d "$TMP_DIR/backup-mysql-$stamp.XXXXXX")"
  register_temp "$work"
  partial="$BACKUP_DIR/.$archive_name.partial"
  ACTIVE_PARTIAL="$partial"
  list_file="$work/databases.list"
  mysql_database_names_for_backup > "$list_file"
  if [[ -n "$(sort "$list_file" | uniq -d)" ]]; then
    die "MySQL 数据库选择中存在重复名称，请修改任务配置。"
  fi
  mapfile -t databases < "$list_file"
  [[ "${#databases[@]}" -gt 0 ]] || die "没有可备份的 MySQL 数据库。"
  if [[ "$MYSQL_DATABASE_MODE" != "all" ]]; then
    for database_list in "${databases[@]}"; do
      valid_mysql_database_selection "$database_list" \
        || die "数据库名称无法安全传给导出工具：$database_list；请改为指定数据库模式并使用常规名称。"
    done
  fi
  server_version="$(mysql_query 'SELECT VERSION();')"
  for database_list in "${databases[@]}"; do
    [[ -n "$(mysql_query "SELECT 1 FROM information_schema.tables WHERE table_schema=$(mysql_sql_quote "$database_list") AND engine NOT IN ('InnoDB','MEMORY') LIMIT 1;" 2>/dev/null)" ]] \
      && warn "数据库 $database_list 含非 InnoDB/MEMORY 表；--single-transaction 无法保证这些表的并发写入一致性。"
  done
  database_list="$(IFS=,; printf '%s' "${databases[*]}")"
  dump_args=(
    --single-transaction
    --quick
    --routines
    --events
    --triggers
    --hex-blob
    --default-character-set=utf8mb4
  )
  mysql_dump_supports_option 'column-statistics' && dump_args+=(--column-statistics=0)
  mysql_dump_supports_option 'no-tablespaces' && dump_args+=(--no-tablespaces)
  if [[ "$MYSQL_DATABASE_MODE" == "all" ]]; then
    dump_args+=(--all-databases)
  else
    dump_args+=(--databases "${databases[@]}")
  fi
  info "开始导出 MySQL：$(mysql_database_mode_label)"
  CURRENT_STEP="执行 MySQL 一致性逻辑导出"
  run_mysql_tool dump "${dump_args[@]}" | gzip -6 > "$work/database.sql.gz"
  [[ -s "$work/database.sql.gz" ]] || die "MySQL 导出文件为空。"
  gzip -t "$work/database.sql.gz" || die "MySQL 压缩 SQL 文件校验失败。"
  dump_bytes="$(gzip -cd "$work/database.sql.gz" | wc -c | tr -d ' ')"
  [[ "$dump_bytes" -gt 0 ]] || die "MySQL SQL 导出内容为空。"
  {
    printf 'backup_manager_version=%s\n' "$VERSION"
    printf 'backup_format=1\n'
    printf 'created_at=%s\n' "$(now)"
    printf 'hostname=%s\n' "$(hostname)"
    printf 'application=mysql\n'
    printf 'task_name=%s\n' "$MYSQL_TASK_NAME"
    printf 'server_version=%s\n' "$server_version"
    printf 'connection_mode=%s\n' "$MYSQL_MODE"
    printf 'database_mode=%s\n' "$MYSQL_DATABASE_MODE"
    printf 'databases=%s\n' "$database_list"
    printf 'dump_file=database.sql.gz\n'
    printf 'dump_uncompressed_bytes=%s\n' "$dump_bytes"
    printf 'consistency=single-transaction\n'
    printf 'includes=routines,events,triggers\n'
  } > "$work/manifest.txt"
  CURRENT_STEP="生成并核对 MySQL 备份校验和"
  (
    cd "$work"
    sha256sum database.sql.gz manifest.txt > SHA256SUMS
    sha256sum -c SHA256SUMS >/dev/null
  )
  CURRENT_STEP="生成最终 MySQL TAR 备份包"
  tar -C "$work" -cf "$partial" database.sql.gz manifest.txt SHA256SUMS
  tar -tf "$partial" >/dev/null
  chmod 0600 "$partial"
  mv -f -- "$partial" "$archive_path"
  ACTIVE_PARTIAL=""
  CREATED_ARCHIVE="$archive_path"
  success "MySQL 数据库备份已生成：$archive_path（$(stat -c %s "$archive_path") 字节）"
}

create_archive() {
  case "$BACKUP_TYPE" in
    dujiao) create_dujiao_archive ;;
    komari) create_komari_archive ;;
    nezha) create_nezha_archive ;;
    directory) create_directory_archive ;;
    mysql) create_mysql_archive ;;
    *) die "未知备份类型：$BACKUP_TYPE" ;;
  esac
}

sync_archive_to_oss() {
  local archive="$1"
  local name marker destination uri
  name="$(basename "$archive")"
  marker="$(archive_marker "$name" oss)"
  destination="$(oss_destination_id)"
  if marker_matches "$marker" "$destination"; then
    info "OSS 已同步，跳过：$name"
    return 0
  fi
  CURRENT_STEP="上传 $name 到阿里云 OSS"
  uri="$(oss_archive_uri "$name")"
  info "正在上传到 OSS：$uri"
  oss_upload_and_verify "$archive" "$uri"
  write_marker "$marker" "$destination"
  success "OSS 上传并校验成功：$uri"
}

sync_archive_to_sftp() {
  local archive="$1"
  local name marker destination
  name="$(basename "$archive")"
  marker="$(archive_marker "$name" sftp)"
  destination="$(sftp_destination_id)"
  if marker_matches "$marker" "$destination"; then
    info "SFTP 已同步，跳过：$name"
    return 0
  fi
  CURRENT_STEP="上传 $name 到 SFTP"
  info "正在上传到 SFTP：$destination/$name"
  sftp_upload_file "$archive" "$name"
  write_marker "$marker" "$destination"
  success "SFTP 上传、SHA256 校验和原子改名成功：$name"
}

sync_all_archives() {
  local archive name needs_upload
  local -a archives
  mapfile -d '' archives < <(
    find "$BACKUP_DIR" -mindepth 1 -maxdepth 1 -type f \
      -name "$(current_archive_pattern)" -print0 | sort -z
  )
  info "本地共有 ${#archives[@]} 个完整备份，开始检查远端同步状态。"
  if [[ "$OSS_ENABLED" -eq 1 ]]; then
    validate_oss_settings
    command -v ossutil >/dev/null 2>&1 || die "ossutil 未安装，请运行安装脚本修复依赖。"
    oss_export_environment
  fi
  if [[ "$SFTP_ENABLED" -eq 1 ]]; then
    validate_sftp_settings
    [[ -f "$SFTP_KEY_FILE" && -f "$SFTP_KNOWN_HOSTS" ]] || die "SFTP 密钥或主机指纹文件缺失，请重新配置。"
    chown root:root "$SFTP_KEY_FILE" "$SFTP_KNOWN_HOSTS"
    chmod 0600 "$SFTP_KEY_FILE" "$SFTP_KNOWN_HOSTS"
  fi
  for archive in "${archives[@]}"; do
    name="$(basename "$archive")"
    valid_archive_name "$name" || die "发现异常备份文件名：$name"
    needs_upload=0
    if [[ "$OSS_ENABLED" -eq 1 ]] && ! marker_matches "$(archive_marker "$name" oss)" "$(oss_destination_id)"; then
      needs_upload=1
    fi
    if [[ "$SFTP_ENABLED" -eq 1 ]] && ! marker_matches "$(archive_marker "$name" sftp)" "$(sftp_destination_id)"; then
      needs_upload=1
    fi
    if [[ "$needs_upload" -eq 1 && "$archive" != "$CREATED_ARCHIVE" ]]; then
      CURRENT_STEP="校验待补传的历史备份 $name"
      verify_archive_file "$archive"
    fi
    [[ "$OSS_ENABLED" -eq 0 ]] || sync_archive_to_oss "$archive"
    [[ "$SFTP_ENABLED" -eq 0 ]] || sync_archive_to_sftp "$archive"
  done
}

delete_oss_archive() {
  local name="$1"
  local uri
  uri="$(oss_archive_uri "$name")"
  CURRENT_STEP="删除最旧 OSS 备份 $name"
  if [[ "$OSS_DELETE_ALL_VERSIONS" -eq 1 ]]; then
    ossutil rm "$uri" -f --all-versions
  else
    ossutil rm "$uri" -f
  fi
  info "已删除 OSS 最旧备份：$uri"
}

delete_sftp_archive() {
  local name="$1"
  CURRENT_STEP="删除最旧 SFTP 备份 $name"
  sftp_ssh "rm -f -- '$SFTP_REMOTE_DIR/$name' '$SFTP_REMOTE_DIR/$name.partial'"
  info "已删除 SFTP 最旧备份：$name"
}

parse_archive_names() {
  grep -oE "$(archive_prefix)-[0-9]{8}-[0-9]{6}[.]tar$" | sort -u || true
}

archive_array_contains() {
  local needle="$1"
  local item
  shift
  for item in "$@"; do
    [[ "$item" == "$needle" ]] && return 0
  done
  return 1
}

list_oss_archive_names() {
  local output
  CURRENT_STEP="清点 OSS 远端备份"
  output="$(ossutil ls "$(oss_destination_id)/" --short-format --output-format raw)"
  printf '%s\n' "$output" | parse_archive_names
}

list_sftp_archive_names() {
  local output pattern
  CURRENT_STEP="清点 SFTP 远端备份"
  pattern="$(current_archive_pattern)"
  output="$(sftp_ssh "for f in '$SFTP_REMOTE_DIR'/$pattern; do if test -f \"\$f\"; then basename -- \"\$f\"; fi; done; exit 0")"
  printf '%s\n' "$output" | parse_archive_names
}

prune_remote_extras() {
  local oldest listing_file archive name marker item
  local -a local_archives local_names remote_archives extras filtered
  mapfile -d '' local_archives < <(
    find "$BACKUP_DIR" -mindepth 1 -maxdepth 1 -type f \
      -name "$(current_archive_pattern)" -print0 | sort -z
  )
  for archive in "${local_archives[@]}"; do
    local_names+=("$(basename "$archive")")
  done

  if [[ "$OSS_ENABLED" -eq 1 ]]; then
    listing_file="$(mktemp "$TMP_DIR/oss-list.XXXXXX")"
    register_temp "$listing_file"
    list_oss_archive_names > "$listing_file"
    mapfile -t remote_archives < "$listing_file"
    for archive in "${local_archives[@]}"; do
      name="$(basename "$archive")"
      if ! archive_array_contains "$name" "${remote_archives[@]}"; then
        warn "OSS 中缺少本地保留备份，正在自动补传：$name"
        marker="$(archive_marker "$name" oss)"
        rm -f -- "$marker"
        [[ "$archive" == "$CREATED_ARCHIVE" ]] || verify_archive_file "$archive"
        sync_archive_to_oss "$archive"
        remote_archives+=("$name")
      fi
    done
    printf '%s\n' "${remote_archives[@]}" | sort -u > "$listing_file"
    mapfile -t remote_archives < "$listing_file"
    extras=()
    for item in "${remote_archives[@]}"; do
      archive_array_contains "$item" "${local_names[@]}" || extras+=("$item")
    done
    while [[ "${#remote_archives[@]}" -gt "$MAX_BACKUPS" ]]; do
      [[ "${#extras[@]}" -gt 0 ]] || die "OSS 数量超过上限，但没有可安全清理的远端额外备份。"
      oldest="${extras[0]}"
      valid_archive_name "$oldest" || die "拒绝删除异常 OSS 文件名：$oldest"
      delete_oss_archive "$oldest"
      rm -f -- "$(archive_marker "$oldest" oss)"
      filtered=()
      for item in "${remote_archives[@]}"; do
        [[ "$item" == "$oldest" ]] || filtered+=("$item")
      done
      remote_archives=("${filtered[@]}")
      extras=("${extras[@]:1}")
    done
    info "OSS 当前保留 ${#remote_archives[@]} 份标准备份。"
  fi

  if [[ "$SFTP_ENABLED" -eq 1 ]]; then
    listing_file="$(mktemp "$TMP_DIR/sftp-list.XXXXXX")"
    register_temp "$listing_file"
    list_sftp_archive_names > "$listing_file"
    mapfile -t remote_archives < "$listing_file"
    for archive in "${local_archives[@]}"; do
      name="$(basename "$archive")"
      if ! archive_array_contains "$name" "${remote_archives[@]}"; then
        warn "SFTP 中缺少本地保留备份，正在自动补传：$name"
        marker="$(archive_marker "$name" sftp)"
        rm -f -- "$marker"
        [[ "$archive" == "$CREATED_ARCHIVE" ]] || verify_archive_file "$archive"
        sync_archive_to_sftp "$archive"
        remote_archives+=("$name")
      fi
    done
    printf '%s\n' "${remote_archives[@]}" | sort -u > "$listing_file"
    mapfile -t remote_archives < "$listing_file"
    extras=()
    for item in "${remote_archives[@]}"; do
      archive_array_contains "$item" "${local_names[@]}" || extras+=("$item")
    done
    while [[ "${#remote_archives[@]}" -gt "$MAX_BACKUPS" ]]; do
      [[ "${#extras[@]}" -gt 0 ]] || die "SFTP 数量超过上限，但没有可安全清理的远端额外备份。"
      oldest="${extras[0]}"
      valid_archive_name "$oldest" || die "拒绝删除异常 SFTP 文件名：$oldest"
      delete_sftp_archive "$oldest"
      rm -f -- "$(archive_marker "$oldest" sftp)"
      filtered=()
      for item in "${remote_archives[@]}"; do
        [[ "$item" == "$oldest" ]] || filtered+=("$item")
      done
      remote_archives=("${filtered[@]}")
      extras=("${extras[@]:1}")
    done
    info "SFTP 当前保留 ${#remote_archives[@]} 份标准备份。"
  fi
}

apply_retention() {
  local oldest name oss_marker sftp_marker
  local oss_destination sftp_destination
  local -a archives
  mapfile -d '' archives < <(
    find "$BACKUP_DIR" -mindepth 1 -maxdepth 1 -type f \
      -name "$(current_archive_pattern)" -print0 | sort -z
  )
  oss_destination="$(oss_destination_id)"
  sftp_destination="$(sftp_destination_id)"
  while [[ "${#archives[@]}" -gt "$MAX_BACKUPS" ]]; do
    oldest="${archives[0]}"
    name="$(basename "$oldest")"
    valid_archive_name "$name" || die "拒绝删除异常文件名：$name"
    oss_marker="$(archive_marker "$name" oss)"
    sftp_marker="$(archive_marker "$name" sftp)"
    if [[ "$OSS_ENABLED" -eq 1 ]]; then
      marker_matches "$oss_marker" "$oss_destination" || die "最旧备份尚未同步到当前 OSS 目标，暂不清理：$name"
      delete_oss_archive "$name"
    fi
    if [[ "$SFTP_ENABLED" -eq 1 ]]; then
      marker_matches "$sftp_marker" "$sftp_destination" || die "最旧备份尚未同步到当前 SFTP 目标，暂不清理：$name"
      delete_sftp_archive "$name"
    fi
    CURRENT_STEP="删除最旧本地备份 $name"
    rm -f -- "$oldest" "$oss_marker" "$sftp_marker"
    info "已删除最旧本地备份：$oldest"
    archives=("${archives[@]:1}")
  done
  prune_remote_extras
  success "保留策略完成：当前 ${#archives[@]} 份，最大 $MAX_BACKUPS 份。"
}

backup_command() {
  require_root
  ensure_runtime_dirs
  exec 9> "$LOCK_FILE"
  if ! flock -n 9; then
    warn "已有备份任务正在运行，本次安全跳过。"
    exit 0
  fi
  start_log_capture full
  load_config || die "尚未安装或没有有效配置文件：$CONFIG_FILE"
  begin_backup_history
  heading "$(backup_type_label)完整备份开始"
  info "管理器版本：$VERSION"
  info "备份任务：$(backup_type_label)；最多保留：$MAX_BACKUPS"
  case "$BACKUP_TYPE" in
    dujiao) info "Dujiao 部署模式：$DEPLOY_MODE" ;;
    directory) info "自定义源目录：$CUSTOM_DIR" ;;
    nezha) info "哪吒部署：$NEZHA_MODE；数据目录：$NEZHA_DATA_DIR" ;;
    mysql) info "MySQL 范围：$(mysql_database_mode_label)" ;;
  esac
  CURRENT_STEP="检查备份前环境"
  validate_backup_source
  create_archive
  PENDING_ARCHIVE="$CREATED_ARCHIVE"
  CURRENT_STEP="完整校验新备份，确认可以上传及执行保留策略"
  verify_archive_file "$CREATED_ARCHIVE"
  PENDING_ARCHIVE=""
  sync_all_archives
  apply_retention
  success "本次完整备份全部成功。"
  finish_backup_history "success" "$CREATED_ARCHIVE" "本地归档、远端同步和保留策略全部完成"
}

validate_tar_member_types() {
  local archive="$1"
  local compression="$2"
  local allowed_types="$3"
  {
    if [[ "$compression" == "gzip" ]]; then
      tar -tvzf "$archive"
    else
      tar -tvf "$archive"
    fi
  } | awk -v allowed="$allowed_types" '
    BEGIN { count = 0 }
    {
      count++
      if (index(allowed, substr($1, 1, 1)) == 0) exit 1
    }
    END { if (count == 0) exit 1 }
  '
}

validate_inner_tar_paths() {
  local archive="$1"
  local kind="$2"
  local listing normalized_listing member count=0
  local env_count=0 config_count=0 compose_count=0 komari_db_count=0
  listing="$(mktemp "$TMP_DIR/tar-list.XXXXXX")"
  normalized_listing="$(mktemp "$TMP_DIR/tar-normalized.XXXXXX")"
  register_temp "$listing"
  register_temp "$normalized_listing"
  tar -tzf "$archive" > "$listing"
  if [[ -n "$(sort "$listing" | uniq -d)" ]]; then
    return 1
  fi
  while IFS= read -r member; do
    count="$((count + 1))"
    if [[ "$kind" == "directory" ]]; then
      case "$member" in
        .|./) continue ;;
        ./*) member="${member#./}" ;;
      esac
    fi
    [[ -n "$member" && "$member" != /* && "$member" != "." && "$member" != ./* \
      && "$member" != ".." && "$member" != ../* && "$member" != *"//"* \
      && "$member" != *"/./"* && "$member" != *"/." \
      && "$member" != *"/../"* && "$member" != *"/.." ]] || return 1
    case "$kind" in
      uploads)
        [[ "$member" == "uploads" || "$member" == "uploads/" || "$member" == uploads/* ]] || return 1
        ;;
      config)
        case "$member" in
          .env) env_count="$((env_count + 1))" ;;
          config/config.yml|config.yml) config_count="$((config_count + 1))" ;;
          *.yml|*.yaml)
            [[ "$member" != */* && "$member" =~ ^[A-Za-z0-9_.-]+$ ]] || return 1
            compose_count="$((compose_count + 1))"
            ;;
          *) return 1 ;;
        esac
        ;;
      directory)
        printf '%s\n' "$member" >> "$normalized_listing"
        ;;
      nezha-dashboard|nezha-online)
        [[ "$member" == dashboard || "$member" == dashboard/ || "$member" == dashboard/* ]] || return 1
        if [[ "$kind" == nezha-online ]]; then
          case "$member" in
            dashboard|dashboard/|dashboard/data|dashboard/data/|dashboard/data/sqlite.db|dashboard/data/config.yaml|dashboard/data/backup.yaml|dashboard/.env|dashboard/docker-compose.yaml|dashboard/docker-compose.yml|dashboard/compose.yaml|dashboard/compose.yml|dashboard/backup-service.txt) ;;
            *) return 1 ;;
          esac
        fi
        case "$member" in
          dashboard/data/sqlite.db) komari_db_count="$((komari_db_count + 1))" ;;
          dashboard/data/config.yaml) config_count="$((config_count + 1))" ;;
        esac
        ;;
      komari-data)
        [[ "$member" == "data" || "$member" == "data/" || "$member" == data/* ]] || return 1
        case "$member" in
          data/komari.db) komari_db_count="$((komari_db_count + 1))" ;;
          data/komari.db-wal|data/komari.db-shm|data/komari.db-journal) return 1 ;;
        esac
        ;;
      *) return 1 ;;
    esac
  done < "$listing"
  if [[ "$kind" == "directory" && -n "$(sort "$normalized_listing" | uniq -d)" ]]; then
    return 1
  fi
  if [[ "$kind" == "config" ]]; then
    [[ "$config_count" -eq 1 && "$env_count" -le 1 && "$compose_count" -le 1 \
      && "$count" -eq "$((config_count + env_count + compose_count))" ]]
  elif [[ "$kind" == "komari-data" ]]; then
    [[ "$count" -gt 1 && "$komari_db_count" -eq 1 ]]
  elif [[ "$kind" == nezha-dashboard || "$kind" == nezha-online ]]; then
    [[ "$komari_db_count" -eq 1 && "$config_count" -eq 1 ]]
  else
    [[ "$count" -gt 0 ]]
  fi
}

verify_dujiao_archive_file() {
  local archive="$1"
  local work member database_found=0 database_file=""
  local uploads_found=0 config_found=0 manifest_found=0 checksums_found=0
  local expected checksum_name
  local -a members checksum_files expected_checksum_files
  [[ -f "$archive" ]] || die "备份文件不存在：$archive"
  work="$(mktemp -d "$TMP_DIR/verify.XXXXXX")"
  register_temp "$work"
  CURRENT_STEP="检查 TAR 目录结构"
  validate_tar_member_types "$archive" plain "-" || die "外层 TAR 含有非普通文件条目。"
  mapfile -t members < <(tar -tf "$archive")
  [[ "${#members[@]}" -eq 5 ]] || die "备份包应包含 5 个文件，实际为 ${#members[@]} 个。"
  for member in "${members[@]}"; do
    case "$member" in
      database.dump|database.sqlite)
        database_found="$((database_found + 1))"
        database_file="$member"
        ;;
      uploads.tar.gz) uploads_found="$((uploads_found + 1))" ;;
      config.tar.gz) config_found="$((config_found + 1))" ;;
      manifest.txt) manifest_found="$((manifest_found + 1))" ;;
      SHA256SUMS) checksums_found="$((checksums_found + 1))" ;;
      *) die "备份包含异常路径或文件：$member" ;;
    esac
  done
  [[ "$database_found" -eq 1 ]] || die "备份包必须且只能包含一个数据库文件。"
  [[ "$uploads_found" -eq 1 && "$config_found" -eq 1 && "$manifest_found" -eq 1 && "$checksums_found" -eq 1 ]] \
    || die "备份包内的固定文件必须各出现一次。"
  tar --no-same-owner --no-same-permissions -xf "$archive" -C "$work"
  expected_checksum_files=("$database_file" uploads.tar.gz config.tar.gz manifest.txt)
  if grep -Eqv '^[0-9a-fA-F]{64} [ *][A-Za-z0-9._-]+$' "$work/SHA256SUMS"; then
    die "SHA256SUMS 格式不安全或不受支持。"
  fi
  mapfile -t checksum_files < <(awk '{name=$2; sub(/^\*/, "", name); print name}' "$work/SHA256SUMS")
  [[ "${#checksum_files[@]}" -eq 4 ]] || die "SHA256SUMS 必须正好包含 4 条记录。"
  for expected in "${expected_checksum_files[@]}"; do
    archive_array_contains "$expected" "${checksum_files[@]}" || die "SHA256SUMS 缺少文件：$expected"
  done
  for checksum_name in "${checksum_files[@]}"; do
    archive_array_contains "$checksum_name" "${expected_checksum_files[@]}" || die "SHA256SUMS 含有异常文件：$checksum_name"
  done
  CURRENT_STEP="核对备份 SHA256"
  (
    cd "$work"
    sha256sum -c SHA256SUMS
  )
  validate_tar_member_types "$work/uploads.tar.gz" gzip "-d" || die "uploads.tar.gz 含有链接或特殊文件。"
  validate_tar_member_types "$work/config.tar.gz" gzip "-" || die "config.tar.gz 含有链接或特殊文件。"
  validate_inner_tar_paths "$work/uploads.tar.gz" uploads || die "uploads.tar.gz 含有不安全路径。"
  validate_inner_tar_paths "$work/config.tar.gz" config || die "config.tar.gz 含有异常文件或路径。"
  if [[ -f "$work/database.sqlite" ]]; then
    [[ "$(sqlite3 "$work/database.sqlite" 'PRAGMA quick_check;')" == "ok" ]] || die "SQLite 数据库完整性校验失败。"
    success "SQLite 数据库 quick_check 通过。"
  elif [[ "$DEPLOY_MODE" == "postgres" ]] && command -v docker >/dev/null 2>&1 \
    && docker inspect "$PG_CONTAINER" >/dev/null 2>&1; then
    docker exec -i "$PG_CONTAINER" pg_restore --list < "$work/database.dump" >/dev/null
    success "PostgreSQL custom dump 目录校验通过。"
  else
    warn "当前没有可用的 PostgreSQL pg_restore，仅完成了 dump 的 SHA256 校验。"
  fi
  success "备份包完整性校验通过：$archive"
}

verify_komari_archive_file() {
  local archive="$1"
  local work extract_dir member
  local data_found=0 manifest_found=0 checksums_found=0
  local expected checksum_name
  local -a members checksum_files expected_checksum_files
  [[ -f "$archive" ]] || die "备份文件不存在：$archive"
  work="$(mktemp -d "$TMP_DIR/verify-komari.XXXXXX")"
  register_temp "$work"
  CURRENT_STEP="检查 Komari TAR 目录结构"
  validate_tar_member_types "$archive" plain "-" || die "Komari 外层 TAR 含有非普通文件条目。"
  mapfile -t members < <(tar -tf "$archive")
  [[ "${#members[@]}" -eq 3 ]] || die "Komari 备份包应包含 3 个文件，实际为 ${#members[@]} 个。"
  for member in "${members[@]}"; do
    case "$member" in
      data.tar.gz) data_found="$((data_found + 1))" ;;
      manifest.txt) manifest_found="$((manifest_found + 1))" ;;
      SHA256SUMS) checksums_found="$((checksums_found + 1))" ;;
      *) die "Komari 备份包含异常路径或文件：$member" ;;
    esac
  done
  [[ "$data_found" -eq 1 && "$manifest_found" -eq 1 && "$checksums_found" -eq 1 ]] \
    || die "Komari 备份包内的固定文件必须各出现一次。"
  tar --no-same-owner --no-same-permissions -xf "$archive" -C "$work"
  expected_checksum_files=(data.tar.gz manifest.txt)
  if grep -Eqv '^[0-9a-fA-F]{64} [ *][A-Za-z0-9._-]+$' "$work/SHA256SUMS"; then
    die "Komari SHA256SUMS 格式不安全或不受支持。"
  fi
  mapfile -t checksum_files < <(awk '{name=$2; sub(/^\*/, "", name); print name}' "$work/SHA256SUMS")
  [[ "${#checksum_files[@]}" -eq 2 ]] || die "Komari SHA256SUMS 必须正好包含 2 条记录。"
  for expected in "${expected_checksum_files[@]}"; do
    archive_array_contains "$expected" "${checksum_files[@]}" || die "Komari SHA256SUMS 缺少文件：$expected"
  done
  for checksum_name in "${checksum_files[@]}"; do
    archive_array_contains "$checksum_name" "${expected_checksum_files[@]}" || die "Komari SHA256SUMS 含有异常文件：$checksum_name"
  done
  CURRENT_STEP="核对 Komari 备份 SHA256"
  (
    cd "$work"
    sha256sum -c SHA256SUMS
  )
  grep -qx 'application=komari' "$work/manifest.txt" || die "Komari manifest 缺少正确的 application 标记。"
  grep -qx 'backup_format=1' "$work/manifest.txt" || die "Komari manifest 版本不受支持。"
  validate_tar_member_types "$work/data.tar.gz" gzip "-d" || die "Komari data.tar.gz 含有链接或特殊文件。"
  validate_inner_tar_paths "$work/data.tar.gz" komari-data || die "Komari data.tar.gz 含有不安全路径或数据库旁路文件。"
  extract_dir="$work/extracted"
  install -d -m 0700 "$extract_dir"
  tar --no-same-owner --no-same-permissions -xzf "$work/data.tar.gz" -C "$extract_dir" data/komari.db
  [[ "$(sqlite3 "$extract_dir/data/komari.db" 'PRAGMA quick_check;')" == "ok" ]] \
    || die "Komari SQLite 数据库完整性校验失败。"
  success "Komari SQLite 数据库 quick_check 通过。"
  success "Komari 备份包完整性校验通过：$archive"
}

verify_directory_archive_file() {
  local archive="$1"
  local application="${2:-custom-directory}" payload="${3:-directory.tar.gz}" kind="${4:-directory}"
  local work member payload_found=0 manifest_found=0 checksums_found=0
  local expected checksum_name
  local -a members checksum_files expected_checksum_files
  [[ -f "$archive" ]] || die "备份文件不存在：$archive"
  work="$(mktemp -d "$TMP_DIR/verify-directory.XXXXXX")"
  register_temp "$work"
  CURRENT_STEP="检查 $application 备份外层结构"
  validate_tar_member_types "$archive" plain "-" || die "备份外层 TAR 含有非普通文件条目。"
  mapfile -t members < <(tar -tf "$archive")
  [[ "${#members[@]}" -eq 3 ]] || die "备份应包含 3 个文件，实际为 ${#members[@]} 个。"
  for member in "${members[@]}"; do
    case "$member" in
      "$payload") payload_found="$((payload_found + 1))" ;;
      manifest.txt) manifest_found="$((manifest_found + 1))" ;;
      SHA256SUMS) checksums_found="$((checksums_found + 1))" ;;
      *) die "备份包含异常文件：$member" ;;
    esac
  done
  [[ "$payload_found" -eq 1 && "$manifest_found" -eq 1 && "$checksums_found" -eq 1 ]] \
    || die "备份内的固定文件必须各出现一次。"
  tar --no-same-owner --no-same-permissions -xf "$archive" -C "$work"
  expected_checksum_files=("$payload" manifest.txt)
  if grep -Eqv '^[0-9a-fA-F]{64} [ *][A-Za-z0-9._-]+$' "$work/SHA256SUMS"; then
    die "SHA256SUMS 格式不安全或不受支持。"
  fi
  mapfile -t checksum_files < <(awk '{name=$2; sub(/^\*/, "", name); print name}' "$work/SHA256SUMS")
  [[ "${#checksum_files[@]}" -eq 2 ]] || die "自定义目录 SHA256SUMS 必须正好包含 2 条记录。"
  for expected in "${expected_checksum_files[@]}"; do
    archive_array_contains "$expected" "${checksum_files[@]}" || die "SHA256SUMS 缺少文件：$expected"
  done
  for checksum_name in "${checksum_files[@]}"; do
    archive_array_contains "$checksum_name" "${expected_checksum_files[@]}" || die "SHA256SUMS 含有异常文件：$checksum_name"
  done
  (cd "$work" && sha256sum -c SHA256SUMS)
  grep -qx "application=$application" "$work/manifest.txt" || die "manifest 缺少正确的备份类型标记。"
  if [[ "$application" == nezha ]] && grep -qx 'backup_format=2' "$work/manifest.txt"; then
    kind=nezha-online
    grep -qx 'consistency=sqlite-online-backup' "$work/manifest.txt" || die "哪吒在线备份缺少一致性标记。"
    grep -qx 'tsdb=excluded' "$work/manifest.txt" || die "哪吒在线备份缺少 TSDB 排除标记。"
  else
    grep -qx 'backup_format=1' "$work/manifest.txt" || die "备份格式不受支持。"
  fi
  validate_tar_member_types "$work/$payload" gzip "-d" \
    || die "$payload 含有符号链接或特殊文件。"
  validate_inner_tar_paths "$work/$payload" "$kind" \
    || die "$payload 含有不安全路径或缺少必要数据文件。"
  if [[ "$application" == nezha ]]; then
    install -d -m 0700 "$work/extracted"
    tar --no-same-owner --no-same-permissions -xzf "$work/$payload" -C "$work/extracted"
    [[ "$(sqlite3 "$work/extracted/dashboard/data/sqlite.db" 'PRAGMA quick_check;')" == ok ]] || die "哪吒 SQLite 数据库完整性校验失败。"
  fi
  success "备份包完整性校验通过：$archive"
}

verify_mysql_archive_file() {
  local archive="$1"
  local work member dump_found=0 manifest_found=0 checksums_found=0
  local expected checksum_name dump_bytes
  local -a members checksum_files expected_checksum_files
  [[ -f "$archive" ]] || die "备份文件不存在：$archive"
  work="$(mktemp -d "$TMP_DIR/verify-mysql.XXXXXX")"
  register_temp "$work"
  CURRENT_STEP="检查 MySQL 备份外层结构"
  validate_tar_member_types "$archive" plain "-" || die "MySQL 外层 TAR 含有非普通文件条目。"
  mapfile -t members < <(tar -tf "$archive")
  [[ "${#members[@]}" -eq 3 ]] || die "MySQL 备份应包含 3 个文件，实际为 ${#members[@]} 个。"
  for member in "${members[@]}"; do
    case "$member" in
      database.sql.gz) dump_found="$((dump_found + 1))" ;;
      manifest.txt) manifest_found="$((manifest_found + 1))" ;;
      SHA256SUMS) checksums_found="$((checksums_found + 1))" ;;
      *) die "MySQL 备份包含异常文件：$member" ;;
    esac
  done
  [[ "$dump_found" -eq 1 && "$manifest_found" -eq 1 && "$checksums_found" -eq 1 ]] \
    || die "MySQL 备份内的固定文件必须各出现一次。"
  tar --no-same-owner --no-same-permissions -xf "$archive" -C "$work"
  expected_checksum_files=(database.sql.gz manifest.txt)
  if grep -Eqv '^[0-9a-fA-F]{64} [ *][A-Za-z0-9._-]+$' "$work/SHA256SUMS"; then
    die "MySQL SHA256SUMS 格式不安全或不受支持。"
  fi
  mapfile -t checksum_files < <(awk '{name=$2; sub(/^\*/, "", name); print name}' "$work/SHA256SUMS")
  [[ "${#checksum_files[@]}" -eq 2 ]] || die "MySQL SHA256SUMS 必须正好包含 2 条记录。"
  for expected in "${expected_checksum_files[@]}"; do
    archive_array_contains "$expected" "${checksum_files[@]}" || die "SHA256SUMS 缺少文件：$expected"
  done
  for checksum_name in "${checksum_files[@]}"; do
    archive_array_contains "$checksum_name" "${expected_checksum_files[@]}" || die "SHA256SUMS 含有异常文件：$checksum_name"
  done
  (cd "$work" && sha256sum -c SHA256SUMS)
  grep -qx 'application=mysql' "$work/manifest.txt" || die "manifest 缺少 MySQL 类型标记。"
  grep -qx 'backup_format=1' "$work/manifest.txt" || die "MySQL 备份格式不受支持。"
  gzip -t "$work/database.sql.gz" || die "MySQL SQL 压缩流校验失败。"
  dump_bytes="$(gzip -cd "$work/database.sql.gz" | wc -c | tr -d ' ')"
  [[ "$dump_bytes" -gt 0 ]] || die "MySQL SQL 逻辑导出为空。"
  success "MySQL SQL 压缩流和 SHA256 校验通过。"
  success "MySQL 备份包完整性校验通过：$archive"
}

verify_archive_file() {
  local archive="$1"
  local name
  [[ -f "$archive" ]] || die "备份文件不存在：$archive"
  name="$(basename "$archive")"
  case "$name" in
    dujiao-next-*) verify_dujiao_archive_file "$archive" ;;
    komari-*) verify_komari_archive_file "$archive" ;;
    nezha-*) verify_directory_archive_file "$archive" nezha dashboard.tar.gz nezha-dashboard ;;
    directory-*) verify_directory_archive_file "$archive" ;;
    mysql-*) verify_mysql_archive_file "$archive" ;;
    *)
      if tar -tf "$archive" | grep -qx 'dashboard.tar.gz'; then
        verify_directory_archive_file "$archive" nezha dashboard.tar.gz nezha-dashboard
      elif tar -tf "$archive" | grep -qx 'data.tar.gz'; then
        verify_komari_archive_file "$archive"
      elif tar -tf "$archive" | grep -Eqx 'database[.](sqlite|dump)'; then
        verify_dujiao_archive_file "$archive"
      elif tar -tf "$archive" | grep -qx 'directory.tar.gz'; then
        verify_directory_archive_file "$archive"
      elif tar -tf "$archive" | grep -qx 'database.sql.gz'; then
        verify_mysql_archive_file "$archive"
      else
        die "无法根据文件名或包结构识别备份类型：$name"
      fi
      ;;
  esac
}

verify_command() {
  local archive="${1:-}"
  require_root
  ensure_runtime_dirs
  load_config || die "尚未安装。"
  if [[ -z "$archive" ]]; then
    archive="$(find "$BACKUP_DIR" -mindepth 1 -maxdepth 1 -type f -name "$(current_archive_pattern)" -print | sort | tail -n 1)"
  fi
  [[ -n "$archive" ]] || die "本地没有可校验的备份。"
  verify_archive_file "$archive"
}

format_bytes() {
  local bytes="$1"
  if command -v numfmt >/dev/null 2>&1; then
    numfmt --to=iec-i --suffix=B "$bytes" 2>/dev/null || printf '%s B' "$bytes"
  else
    printf '%s B' "$bytes"
  fi
}

archive_sync_status() {
  local name="$1" target="$2" marker destination enabled
  marker="$(archive_marker "$name" "$target")"
  case "$target" in
    oss) enabled="$OSS_ENABLED"; destination="$(oss_destination_id)" ;;
    sftp) enabled="$SFTP_ENABLED"; destination="$(sftp_destination_id)" ;;
  esac
  if [[ -f "$marker" ]] && marker_matches "$marker" "$destination"; then
    printf '已同步'
  elif [[ -f "$marker" ]]; then
    printf '历史目标'
  elif [[ "$enabled" -eq 1 ]]; then
    printf '未记录'
  else
    printf '未启用'
  fi
}

format_history_duration() {
  local started="$1" finished="$2" start_epoch finish_epoch seconds
  start_epoch="$(date -d "$started" +%s 2>/dev/null || true)"
  finish_epoch="$(date -d "$finished" +%s 2>/dev/null || true)"
  if [[ "$start_epoch" =~ ^[0-9]+$ && "$finish_epoch" =~ ^[0-9]+$ \
    && "$finish_epoch" -ge "$start_epoch" ]]; then
    seconds="$((finish_epoch - start_epoch))"
    printf '%02d:%02d:%02d' "$((seconds / 3600))" "$(((seconds % 3600) / 60))" "$((seconds % 60))"
  else
    printf '未知'
  fi
}

show_execution_history() {
  local run_id started finished type status archive size targets details task_name index=0 status_text duration
  heading "最近备份执行记录"
  if [[ ! -s "$HISTORY_FILE" ]]; then
    printf '暂无结构化执行记录；升级前生成的归档仍会显示在本地归档历史中。\n'
    return 0
  fi
  while IFS=$'\t' read -r run_id started finished type status archive size targets details task_name; do
    [[ -n "$run_id" ]] || continue
    index="$((index + 1))"
    case "$status" in success) status_text="成功";; failed) status_text="失败";; *) status_text="$status";; esac
    duration="$(format_history_duration "$started" "$finished")"
    [[ -n "$task_name" ]] || task_name="$(backup_type_code_label "$type")"
    printf '%2d) [%s] %s  %s（%s）\n' \
      "$index" "$status_text" "$started" "$(backup_type_code_label "$type")" "$task_name"
    printf '    完成：%s  耗时：%s  目标：%s\n' "$finished" "$duration" "$targets"
    if [[ "$archive" != "-" ]]; then
      printf '    归档：%s（%s）\n' "$archive" "$(format_bytes "$size")"
    fi
    printf '    说明：%s\n' "$details"
  done < <(tail -n 30 "$HISTORY_FILE" | tac)
}

show_archive_history() {
  local listing count total _epoch modified size name index=0 current oss_status sftp_status
  ensure_runtime_dirs
  listing="$(mktemp "$TMP_DIR/archive-history.XXXXXX")"
  register_temp "$listing"
  find "$BACKUP_DIR" -mindepth 1 -maxdepth 1 -type f \
    \( -name 'dujiao-next-????????-??????.tar' \
      -o -name 'komari-????????-??????.tar' \
      -o -name 'nezha-????????-??????.tar' \
      -o -name 'directory-????????-??????.tar' \
      -o -name 'mysql-????????-??????.tar' \) \
    -printf '%T@\t%TY-%Tm-%Td %TH:%TM:%TS\t%s\t%f\n' | sort -nr > "$listing"
  count="$(wc -l < "$listing" | tr -d ' ')"
  total="$(du -sh "$BACKUP_DIR" 2>/dev/null | awk '{print $1}')"
  heading "本地归档历史（共 $count 份，目录占用 ${total:-0}）"
  if [[ "$count" -eq 0 ]]; then
    printf '暂无本地备份归档。\n'
    return 0
  fi
  printf '标记说明：* 为当前任务类型；OSS/SFTP 状态来自上传成功后的校验标记。\n\n'
  while IFS=$'\t' read -r _epoch modified size name; do
    [[ -n "$name" ]] || continue
    index="$((index + 1))"
    current=" "
    valid_archive_name "$name" && current="*"
    oss_status="$(archive_sync_status "$name" oss)"
    sftp_status="$(archive_sync_status "$name" sftp)"
    modified="${modified%%.*}"
    printf '%s%2d) %-12s  %s  %9s\n' "$current" "$index" "$(archive_type_label "$name")" "$modified" "$(format_bytes "$size")"
    printf '     文件：%s\n' "$name"
    printf '     OSS：%-8s  SFTP：%s\n' "$oss_status" "$sftp_status"
    [[ "$index" -lt 50 ]] || { printf '\n仅显示最新 50 份；完整目录：%s\n' "$BACKUP_DIR"; break; }
  done < "$listing"
}

show_backup_history() {
  require_root
  ensure_runtime_dirs
  load_config || die "尚未安装。"
  show_execution_history
  show_archive_history
}

list_local_backups() {
  require_root
  ensure_runtime_dirs
  load_config || die "尚未安装。"
  show_archive_history
}

list_remote_backups() {
  require_root
  ensure_runtime_dirs
  load_config || die "尚未安装。"
  if [[ "$OSS_ENABLED" -eq 1 ]]; then
    heading "阿里云 OSS 归档历史：$(oss_destination_id)/"
    validate_oss_settings
    oss_export_environment
    ossutil ls "$(oss_destination_id)/"
  fi
  if [[ "$SFTP_ENABLED" -eq 1 ]]; then
    heading "SFTP 归档历史：$(sftp_destination_id)"
    validate_sftp_settings
    sftp_ssh "for p in dujiao-next komari directory mysql nezha; do for f in '$SFTP_REMOTE_DIR'/\$p-????????-??????.tar; do if test -f \"\$f\"; then stat -c '%y  %s  %n' \"\$f\" || exit; fi; done; done; exit 0" \
      | sort -r
  fi
  if [[ "$OSS_ENABLED" -eq 0 && "$SFTP_ENABLED" -eq 0 ]]; then
    warn "当前没有启用远端备份。请在统一配置中心启用 OSS、SFTP 或两者。"
  fi
}

mask_access_key() {
  local value="$1"
  if [[ -z "$value" ]]; then
    printf '未设置'
  elif [[ "${#value}" -le 8 ]]; then
    printf '****'
  else
    printf '%s****%s' "${value:0:4}" "${value: -4}"
  fi
}

timer_status_text() {
  if [[ "$TIMER_ENABLED" -eq 1 ]]; then
    printf '已启用，每 %s' "$(format_interval)"
  else
    printf '未启用'
  fi
}

print_backup_source_details() {
  case "$BACKUP_TYPE" in
    dujiao)
      printf '任务名称       : Dujiao-Next 发卡完整备份\n'
      printf '应用目录       : %s\n' "$APP_DIR"
      printf '部署模式       : %s\n' "$DEPLOY_MODE"
      printf '应用配置       : %s\n' "$DUJIAO_CONFIG_FILE"
      printf '上传目录       : %s\n' "$DUJIAO_UPLOAD_DIR"
      if [[ "$DEPLOY_MODE" == "postgres" ]]; then
        printf '数据库容器     : %s\n' "$PG_CONTAINER"
      else
        printf 'SQLite 数据库  : %s\n' "$DB_FILE"
      fi
      ;;
    komari)
      printf '任务名称       : Komari 探针完整备份\n'
      printf '部署方式       : %s\n' "$KOMARI_MODE"
      [[ "$KOMARI_MODE" != docker ]] || printf 'Docker 容器    : %s\n' "$KOMARI_CONTAINER"
      printf '宿主机数据     : %s\n' "$KOMARI_DATA_DIR"
      printf '容器内挂载     : /app/data\n'
      printf 'SQLite 数据库  : %s\n' "$KOMARI_DB_FILE"
      ;;
    nezha)
      printf '任务名称       : 哪吒 Dashboard 在线备份\n'
      printf '部署方式       : %s\n' "$NEZHA_MODE"
      printf '面板目录       : %s\n' "$NEZHA_DASHBOARD_DIR"
      printf '实际 data 目录 : %s\n' "$NEZHA_DATA_DIR"
      if [[ "$NEZHA_MODE" == docker ]]; then
        printf 'Docker 容器    : %s\n' "$NEZHA_CONTAINER"
      else
        printf '面板服务       : %s\n' "$NEZHA_SERVICE"
      fi
      printf '一致性策略     : SQLite 在线快照，Dashboard 保持运行\n'
      printf '备份范围       : 数据库、面板配置和部署配置；TSDB 历史文件不包含\n'
      ;;
    directory)
      printf '任务名称       : %s\n' "$CUSTOM_DIR_NAME"
      printf '数据源类型     : 自定义目录\n'
      printf '源目录         : %s\n' "$CUSTOM_DIR"
      printf '文件安全策略   : 仅普通文件/目录，拒绝符号链接与特殊文件\n'
      ;;
    mysql)
      printf '任务名称       : %s\n' "$MYSQL_TASK_NAME"
      printf '数据源类型     : MySQL/MariaDB 逻辑备份\n'
      if [[ "$MYSQL_MODE" == "docker" ]]; then
        printf '连接方式       : Docker 容器内本地连接\n'
        printf '数据库容器     : %s\n' "$MYSQL_CONTAINER"
      elif [[ "$MYSQL_CONNECTION" == "socket" ]]; then
        printf '连接方式       : 宿主机 Unix Socket\n'
        printf 'Socket         : %s\n' "$MYSQL_SOCKET"
      else
        printf '连接方式       : TCP\n'
        printf '数据库地址     : %s:%s\n' "$MYSQL_HOST" "$MYSQL_PORT"
      fi
      [[ "$MYSQL_MODE" == "host" ]] && printf '数据库协议     : %s\n' "$MYSQL_CONNECTION"
      printf '数据库用户     : %s\n' "$MYSQL_USER"
      printf '密码状态       : %s\n' "$([[ -n "$MYSQL_PASSWORD" ]] && printf '已安全保存（不显示）' || printf '无密码')"
      printf '备份范围       : %s\n' "$(mysql_database_mode_label)"
      printf '一致性策略     : single-transaction + routines/events/triggers\n'
      ;;
  esac
}

status_command() {
  local count total latest targets last_record
  local run_id started finished type status archive size run_targets details task_name status_text duration
  require_root
  ensure_runtime_dirs
  load_config || die "尚未安装。"
  count="$(find "$BACKUP_DIR" -mindepth 1 -maxdepth 1 -type f -name "$(current_archive_pattern)" | wc -l | tr -d ' ')"
  total="$(du -sh "$BACKUP_DIR" 2>/dev/null | awk '{print $1}')"
  latest="$(find "$BACKUP_DIR" -mindepth 1 -maxdepth 1 -type f -name "$(current_archive_pattern)" -printf '%f\n' | sort | tail -n 1)"
  targets="$(backup_targets_label)"
  heading "当前备份任务"
  printf '任务状态       : 已配置（每次运行前自动检查数据源）\n'
  printf '任务类型       : %s\n' "$(backup_type_label)"
  printf '归档文件规则   : %s\n' "$(current_archive_pattern)"
  print_backup_source_details
  heading "存储目标与保留策略"
  printf '本地存储       : 已启用 -> %s\n' "$BACKUP_DIR"
  if [[ "$OSS_ENABLED" -eq 1 ]]; then
    printf '阿里云 OSS     : 已启用 -> %s/\n' "$(oss_destination_id)"
  else
    printf '阿里云 OSS     : 未启用\n'
  fi
  if [[ "$SFTP_ENABLED" -eq 1 ]]; then
    printf 'SFTP/SSH       : 已启用 -> %s\n' "$(sftp_destination_id)"
  else
    printf 'SFTP/SSH       : 未启用\n'
  fi
  printf '实际写入目标   : %s\n' "$targets"
  printf '保留数量       : 当前任务类型最多 %s 份\n' "$MAX_BACKUPS"
  printf '自动备份       : %s\n' "$(timer_status_text)"
  heading "当前任务概览"
  printf '本地归档       : %s 份（整个归档目录占用 %s）\n' "$count" "${total:-0}"
  printf '最新归档       : %s\n' "${latest:-无}"
  last_record="$(awk -F '\t' -v wanted="$BACKUP_TYPE" '$4 == wanted {line=$0} END {print line}' "$HISTORY_FILE" 2>/dev/null || true)"
  if [[ -n "$last_record" ]]; then
    IFS=$'\t' read -r run_id started finished type status archive size run_targets details task_name <<< "$last_record"
    [[ "$status" == "success" ]] && status_text="成功" || status_text="失败"
    duration="$(format_history_duration "$started" "$finished")"
    printf '最近执行       : [%s] %s -> %s（耗时 %s）\n' \
      "$status_text" "$started" "$finished" "$duration"
    printf '最近任务       : %s\n' "${task_name:-$(backup_task_name)}"
    printf '最近目标       : %s\n' "$run_targets"
    printf '最近说明       : %s\n' "$details"
  else
    printf '最近执行       : 暂无结构化记录\n'
  fi
  if systemd_available && [[ "$TIMER_ENABLED" -eq 1 ]]; then
    printf '\nsystemd 下一次运行：\n'
    systemctl list-timers dujiao-backup.timer --no-pager || true
  fi
}

show_logs() {
  ensure_runtime_dirs
  if load_config >/dev/null 2>&1; then
    heading "$(backup_type_label)最近 100 行日志：$LOG_FILE"
  else
    heading "最近 100 行日志：$LOG_FILE"
  fi
  tail -n 100 "$LOG_FILE"
}

show_baota_command() {
  heading "宝塔计划任务"
  printf '任务类型：Shell 脚本\n'
  printf '执行用户：root\n'
  printf '脚本内容：\n\n'
  printf '%s\n' "$COMMAND_LINK backup --scheduled"
  printf '\n运行周期请在宝塔中设置。脚本自身带互斥锁，重复触发不会并发执行。\n'
  printf '如果改用宝塔，请先在管理菜单停用内置 systemd 定时，避免两套定时重复触发。\n'
  printf '日志位置：%s\n' "$LOG_FILE"
}

extract_script_version() {
  awk -F'"' '/^readonly VERSION=/{print $2; exit}' "$1"
}

version_is_newer() {
  local remote="$1"
  local current="$2"
  [[ "$remote" != "$current" && "$(printf '%s\n%s\n' "$current" "$remote" | sort -V | tail -n 1)" == "$remote" ]]
}

install_script_atomically() {
  local source_file="$1" staged rc
  staged="$(mktemp "$INSTALL_DIR/.script-update.XXXXXX")"
  if install -o root -g root -m 0700 "$source_file" "$staged" \
    && bash -n "$staged" && mv -f -- "$staged" "$INSTALLED_SCRIPT"; then
    return 0
  else
    rc="$?"
    rm -f -- "$staged"
    return "$rc"
  fi
}

update_command() {
  local temporary remote_version proceed
  require_root
  require_tty
  ensure_runtime_dirs
  CURRENT_STEP="从 GitHub 下载升级脚本"
  temporary="$(mktemp "$TMP_DIR/update.XXXXXX")"
  register_temp "$temporary"
  curl -fL --retry 3 --connect-timeout 15 "$RAW_SCRIPT_URL" -o "$temporary"
  bash -n "$temporary"
  remote_version="$(extract_script_version "$temporary")"
  [[ "$remote_version" =~ ^[0-9]+[.][0-9]+[.][0-9]+$ ]] || die "无法识别远端脚本版本，已拒绝替换。"
  info "当前版本：$VERSION；GitHub 版本：$remote_version"
  if ! version_is_newer "$remote_version" "$VERSION"; then
    success "当前已是最新版本，无需升级。"
    return 0
  fi
  prompt_yes_no proceed "确认升级到 v$remote_version" 1
  if [[ "$proceed" -eq 0 ]]; then
    info "已取消升级。"
    return 0
  fi
  CURRENT_STEP="安装升级脚本"
  install_script_atomically "$temporary"
  bash -n "$INSTALLED_SCRIPT"
  success "升级完成：v$VERSION -> v$remote_version"
}

run_child_command() {
  local rc
  if "$INSTALLED_SCRIPT" "$@"; then
    return 0
  else
    rc="$?"
  fi
  printf '\n操作失败，退出码：%s。请查看上方原因或日志：%s\n' "$rc" "$LOG_FILE"
  return 0
}

enabled_status_text() {
  [[ "$1" == "1" ]] && printf '已启用' || printf '已停用'
}

secret_status_text() {
  [[ -n "$1" ]] && printf '已保存（不显示）' || printf '未设置'
}

show_configuration_summary() {
  local config_mode="未知"
  [[ -f "$CONFIG_FILE" ]] && config_mode="$(stat -c '%U:%G %a' "$CONFIG_FILE" 2>/dev/null || printf '未知')"
  heading "当前配置摘要（敏感信息已脱敏）"
  printf '配置文件           : %s（%s）\n' "$CONFIG_FILE" "$config_mode"
  printf '备份类型           : %s\n' "$(backup_type_label)"
  print_backup_source_details
  printf '最多保留           : %s 份（按当前任务类型独立计算）\n' "$MAX_BACKUPS"
  printf '\nOSS 状态           : %s\n' "$(enabled_status_text "$OSS_ENABLED")"
  printf 'OSS AccessKey ID   : %s\n' "$(mask_access_key "$OSS_ACCESS_KEY_ID")"
  printf 'OSS AccessKey 密钥 : %s\n' "$(secret_status_text "$OSS_ACCESS_KEY_SECRET")"
  printf 'OSS Region         : %s\n' "${OSS_REGION:-未设置}"
  printf 'OSS Endpoint       : %s\n' "${OSS_ENDPOINT:-未设置}"
  printf 'OSS Bucket         : %s\n' "${OSS_BUCKET:-未设置}"
  printf 'OSS 保存目录       : %s\n' "${OSS_PREFIX:-未设置}"
  printf 'OSS 版本控制       : %s\n' "$(enabled_status_text "$OSS_VERSIONING_ENABLED")"
  printf '删除全部历史版本   : %s\n' "$(enabled_status_text "$OSS_DELETE_ALL_VERSIONS")"
  printf '\nSFTP 状态          : %s\n' "$(enabled_status_text "$SFTP_ENABLED")"
  printf 'SFTP 主机          : %s\n' "${SFTP_HOST:-未设置}"
  printf 'SFTP 端口          : %s\n' "$SFTP_PORT"
  printf 'SFTP 用户          : %s\n' "$SFTP_USER"
  printf 'SFTP 保存目录      : %s\n' "$SFTP_REMOTE_DIR"
  printf 'SFTP 专用私钥      : %s\n' "$SFTP_KEY_FILE"
  printf 'SFTP 公钥状态      : %s\n' "$([[ -f "$SFTP_KEY_FILE.pub" ]] && printf '已生成' || printf '未生成')"
  printf '\n内置定时           : %s\n' "$(timer_status_text)"
  printf '宝塔计划任务命令   : %s backup --scheduled\n' "$COMMAND_LINK"
}

oss_configuration_is_complete() {
  (validate_oss_settings >/dev/null 2>&1)
}

persist_oss_parameter_change() {
  local label="$1"
  if [[ "$OSS_ENABLED" -eq 1 ]]; then
    validate_oss_settings
    install_ossutil
    test_oss_connection
  fi
  save_config
  if [[ "$OSS_ENABLED" -eq 1 ]]; then
    success "$label 已保存，OSS 连接测试通过。"
  else
    success "$label 已保存；OSS 当前停用，启用时会进行完整连接测试。"
  fi
}

enable_oss_target() {
  if ! oss_configuration_is_complete; then
    warn "OSS 参数尚不完整，请先完成一次完整配置。"
    configure_oss_interactive
  fi
  validate_oss_settings
  install_ossutil
  test_oss_connection
  OSS_ENABLED="1"
  save_config
  success "阿里云 OSS 备份已启用。"
}

disable_oss_target() {
  local confirmed
  if [[ "$OSS_ENABLED" -eq 0 ]]; then
    info "OSS 已经处于停用状态。"
    return 0
  fi
  warn "停用后不会删除 OSS 中已有备份，但新备份不再上传到 OSS。"
  prompt_yes_no confirmed "确认停用 OSS 备份" 0
  [[ "$confirmed" -eq 1 ]] || { info "已取消。"; return 0; }
  OSS_ENABLED="0"
  save_config
  success "阿里云 OSS 备份已停用。"
}

configure_all_oss_parameters() {
  local enable_now="$OSS_ENABLED"
  configure_oss_interactive
  install_ossutil
  test_oss_connection
  if [[ "$OSS_ENABLED" -eq 0 ]]; then
    prompt_yes_no enable_now "OSS 配置测试通过，是否立即启用" 1
  fi
  OSS_ENABLED="$enable_now"
  save_config
  success "OSS 全部参数已保存。"
}

oss_configuration_menu() {
  local choice
  while true; do
    load_config || die "尚未安装。"
    heading "阿里云 OSS 配置"
    printf '当前状态：%s\n' "$(enabled_status_text "$OSS_ENABLED")"
    printf '当前位置：oss://%s/%s\n\n' "${OSS_BUCKET:-未设置}" "${OSS_PREFIX:-未设置}"
    printf '  1) 启用 OSS 备份\n'
    printf '  2) 停用 OSS 备份\n'
    printf '  3) 修改 AccessKey ID\n'
    printf '  4) 修改 AccessKey Secret\n'
    printf '  5) 修改 Region ID\n'
    printf '  6) 修改 Endpoint\n'
    printf '  7) 修改 Bucket 名称\n'
    printf '  8) 修改 OSS 保存目录\n'
    printf '  9) 修改版本控制/历史版本删除策略\n'
    printf ' 10) 重新配置全部 OSS 参数\n'
    printf ' 11) 测试 OSS 连接\n'
    printf '  0) 返回统一配置中心\n'
    prompt_choice choice "请选择" 0 11 0
    case "$choice" in
      1) enable_oss_target ;;
      2) disable_oss_target ;;
      3) prompt_oss_access_key_id; persist_oss_parameter_change "AccessKey ID" ;;
      4) prompt_oss_access_key_secret; persist_oss_parameter_change "AccessKey Secret" ;;
      5) prompt_oss_region; persist_oss_parameter_change "Region ID" ;;
      6) prompt_oss_endpoint; persist_oss_parameter_change "Endpoint" ;;
      7)
        prompt_oss_bucket
        persist_oss_parameter_change "Bucket"
        warn "Bucket 改变后，下次备份会把本地保留备份同步到新目标。"
        ;;
      8)
        prompt_oss_prefix
        persist_oss_parameter_change "OSS 保存目录"
        warn "保存目录改变后，下次备份会把本地保留备份同步到新目录。"
        ;;
      9) configure_oss_versioning_interactive; persist_oss_parameter_change "OSS 版本策略" ;;
      10) configure_all_oss_parameters ;;
      11)
        validate_oss_settings
        install_ossutil
        test_oss_connection
        ;;
      0) return 0 ;;
    esac
    pause_for_enter
  done
}

sftp_configuration_is_complete() {
  (validate_sftp_settings >/dev/null 2>&1)
}

prepare_sftp_target() {
  validate_sftp_settings
  ensure_sftp_key
  if sftp_ssh "true" >/dev/null 2>&1; then
    CURRENT_STEP="创建 SFTP 远端备份目录"
    sftp_ssh "umask 077; mkdir -p -- '$SFTP_REMOTE_DIR'; chmod 700 -- '$SFTP_REMOTE_DIR'"
  else
    setup_sftp_authentication
  fi
}

persist_sftp_parameter_change() {
  local label="$1"
  if [[ "$SFTP_ENABLED" -eq 1 ]]; then
    prepare_sftp_target
    test_sftp_connection
  fi
  save_config
  if [[ "$SFTP_ENABLED" -eq 1 ]]; then
    success "$label 已保存，SFTP 登录和上传测试通过。"
  else
    success "$label 已保存；SFTP 当前停用，启用时会完成认证和测试。"
  fi
}

enable_sftp_target() {
  if ! sftp_configuration_is_complete; then
    warn "SFTP 参数尚不完整，请先完成一次完整配置。"
    configure_sftp_interactive
  else
    prepare_sftp_target
  fi
  test_sftp_connection
  SFTP_ENABLED="1"
  save_config
  success "SFTP 异地备份已启用。"
}

disable_sftp_target() {
  local confirmed
  if [[ "$SFTP_ENABLED" -eq 0 ]]; then
    info "SFTP 已经处于停用状态。"
    return 0
  fi
  warn "停用后不会删除远端已有备份，但新备份不再上传到 SFTP。"
  prompt_yes_no confirmed "确认停用 SFTP 备份" 0
  [[ "$confirmed" -eq 1 ]] || { info "已取消。"; return 0; }
  SFTP_ENABLED="0"
  save_config
  success "SFTP 异地备份已停用。"
}

configure_all_sftp_parameters() {
  local enable_now="$SFTP_ENABLED"
  configure_sftp_interactive
  test_sftp_connection
  if [[ "$SFTP_ENABLED" -eq 0 ]]; then
    prompt_yes_no enable_now "SFTP 配置测试通过，是否立即启用" 1
  fi
  SFTP_ENABLED="$enable_now"
  save_config
  success "SFTP 全部参数已保存。"
}

show_sftp_public_key() {
  ensure_sftp_key
  heading "SFTP 专用公钥（可手工加入远端 authorized_keys）"
  cat "$SFTP_KEY_FILE.pub"
}

sftp_configuration_menu() {
  local choice
  while true; do
    load_config || die "尚未安装。"
    heading "SFTP/SSH 异地备份配置"
    printf '当前状态：%s\n' "$(enabled_status_text "$SFTP_ENABLED")"
    printf '当前目标：%s@%s:%s%s\n\n' "$SFTP_USER" "${SFTP_HOST:-未设置}" "$SFTP_PORT" "$SFTP_REMOTE_DIR"
    printf '  1) 启用 SFTP 备份\n'
    printf '  2) 停用 SFTP 备份\n'
    printf '  3) 修改服务器 IP/域名\n'
    printf '  4) 修改 SSH 端口\n'
    printf '  5) 修改 SSH 用户名\n'
    printf '  6) 修改远端保存目录\n'
    printf '  7) 重新建立密钥认证/更新主机指纹\n'
    printf '  8) 重新配置全部 SFTP 参数\n'
    printf '  9) 测试 SFTP 连接与上传\n'
    printf ' 10) 显示 SFTP 专用公钥\n'
    printf '  0) 返回统一配置中心\n'
    prompt_choice choice "请选择" 0 10 0
    case "$choice" in
      1) enable_sftp_target ;;
      2) disable_sftp_target ;;
      3) prompt_sftp_host; persist_sftp_parameter_change "SFTP 主机" ;;
      4) prompt_sftp_port; persist_sftp_parameter_change "SFTP 端口" ;;
      5) prompt_sftp_user; persist_sftp_parameter_change "SFTP 用户名" ;;
      6)
        prompt_sftp_remote_dir
        persist_sftp_parameter_change "SFTP 保存目录"
        warn "保存目录改变后，下次备份会把本地保留备份同步到新目录。"
        ;;
      7)
        validate_sftp_settings
        setup_sftp_authentication
        test_sftp_connection
        save_config
        success "SFTP 密钥认证和主机指纹已更新。"
        ;;
      8) configure_all_sftp_parameters ;;
      9)
        validate_sftp_settings
        test_sftp_connection
        ;;
      10) show_sftp_public_key ;;
      0) return 0 ;;
    esac
    pause_for_enter
  done
}

backup_source_configuration_menu() {
  local choice previous_type
  while true; do
    load_config || die "尚未安装。"
    heading "备份任务类型与数据源"
    printf '当前类型：%s\n\n' "$(backup_type_label)"
    print_backup_source_details
    printf '\n  1) 修改当前任务的数据源设置\n'
    printf '  2) 选择/切换任务类型（发卡、探针、自定义目录、MySQL）\n'
    printf '  3) 立即检查当前数据源可用性\n'
    printf '  4) 查看完整配置摘要（脱敏）\n'
    printf '  0) 返回统一配置中心\n'
    prompt_choice choice "请选择" 0 4 0
    case "$choice" in
      1)
        configure_current_backup_source_interactive
        save_config
        success "$(backup_type_label)数据源设置已保存。"
        ;;
      2)
        previous_type="$BACKUP_TYPE"
        choose_backup_type_interactive
        save_config
        success "备份任务类型已保存为：$(backup_type_label)"
        if [[ "$previous_type" != "$BACKUP_TYPE" ]]; then
          warn "原任务的本地和远端归档会保留；保留策略只管理当前任务类型。"
        fi
        ;;
      3)
        [[ "$BACKUP_TYPE" != "mysql" ]] || scan_mysql_environment
        validate_backup_source
        success "$(backup_type_label)数据源检查通过。"
        ;;
      4) show_configuration_summary ;;
      0) return 0 ;;
    esac
    pause_for_enter
  done
}

complete_configuration_wizard() {
  local change_timer timer_enabled
  configure_targets_interactive
  choose_backup_type_interactive
  configure_retention_interactive
  save_config
  test_targets_command
  prompt_yes_no change_timer "是否同时修改内置定时任务" 1
  if [[ "$change_timer" -eq 1 ]]; then
    prompt_yes_no timer_enabled "是否启用内置 systemd 定时备份" "$TIMER_ENABLED"
    if [[ "$timer_enabled" -eq 1 ]]; then
      set_timer_interactive
    else
      disable_timer
    fi
  fi
  success "完整配置向导已完成。"
}

remove_manager_cron_entries() {
  local previous updated removed diagnostics latest count rc
  command -v crontab >/dev/null 2>&1 || return 0
  previous="$(mktemp "$TMP_DIR/reset-cron-old.XXXXXX")"
  updated="$(mktemp "$TMP_DIR/reset-cron-new.XXXXXX")"
  removed="$(mktemp "$TMP_DIR/reset-cron-removed.XXXXXX")"
  diagnostics="$(mktemp "$TMP_DIR/reset-cron-error.XXXXXX")"
  latest="$(mktemp "$TMP_DIR/reset-cron-latest.XXXXXX")"
  register_temp "$previous"; register_temp "$updated"; register_temp "$removed"
  register_temp "$diagnostics"; register_temp "$latest"
  CURRENT_STEP="读取 root 的备份计划任务"
  if LC_ALL=C crontab -u root -l > "$previous" 2> "$diagnostics"; then
    :
  else
    rc="$?"
    if [[ "$rc" -eq 1 ]] && grep -Eq '^no crontab for root[[:space:]]*$' "$diagnostics"; then return 0; fi
    die "无法读取 root crontab，未继续清除配置（退出码 $rc）。"
  fi
  # Match a direct invocation, not a comment, echo or an unrelated shell job.
  awk -v script="$INSTALLED_SCRIPT" -v link="$COMMAND_LINK" -v removed="$removed" '
    function unquote(value, q) {
      q = substr(value, 1, 1)
      if ((q == "\"" || q == sprintf("%c", 39)) && substr(value, length(value), 1) == q)
        return substr(value, 2, length(value) - 2)
      return value
    }
    /^[[:space:]]*(#|$)/ { print; next }
    {
      start = ($1 ~ /^@/) ? 2 : 6
      if (NF < start + 1) { print; next }
      command = unquote($start)
      if (command == "bash" || command == "/bin/bash" || command == "/usr/bin/bash") start++
      command = unquote($start)
      if ((command == "dujiao-backup" || command == script || command == link) && unquote($(start + 1)) == "backup")
        print > removed
      else print
    }
  ' "$previous" > "$updated"
  count="$(wc -l < "$removed" | tr -d ' ')"
  [[ "$count" -gt 0 ]] || return 0
  CURRENT_STEP="删除 root 中直接调用本管理器的计划任务"
  LC_ALL=C crontab -u root -l > "$latest" || die "清理前无法复核 root crontab，未写入修改。"
  cmp -s -- "$previous" "$latest" || die "root crontab 在清理期间发生变化，已停止，请重试。"
  crontab -u root "$updated"
  success "已删除 $count 条直接调用本管理器的 root cron 计划。"
}

remove_manager_unit_overrides() {
  local directory="$1.d"
  if [[ -L "$directory" ]]; then
    rm -f -- "$directory"
  elif [[ -d "$directory" ]]; then
    find -P "$directory" -mindepth 1 -maxdepth 1 \( -type f -o -type l \) -name '*.conf' -delete
    rmdir -- "$directory" 2>/dev/null || warn "已清除 $directory 的 .conf 覆盖配置，其余自定义文件请自行核对。"
  fi
}

remove_manager_schedules() {
  local state
  CURRENT_STEP="删除本管理器的 systemd 计划任务"
  if systemd_available; then
    state="$(systemctl show dujiao-backup.timer -p LoadState --value 2>/dev/null || true)"
    if [[ "$state" == loaded || -e "$TIMER_FILE" || -L "$TIMER_FILE" ]]; then
      systemctl disable --now dujiao-backup.timer
    fi
    state="$(systemctl show dujiao-backup.service -p LoadState --value 2>/dev/null || true)"
    if [[ "$state" == loaded ]]; then systemctl stop dujiao-backup.service; fi
  fi
  rm -f -- "$SERVICE_FILE" "$TIMER_FILE" "${TIMER_FILE%/*}/timers.target.wants/${TIMER_FILE##*/}"
  remove_manager_unit_overrides "$SERVICE_FILE"
  remove_manager_unit_overrides "$TIMER_FILE"
  if systemd_available; then systemctl daemon-reload; fi
  remove_manager_cron_entries
}

reset_command() {
  local mode="${1:-}" choice confirmation expected
  require_root
  require_tty
  ensure_runtime_dirs
  heading "清除旧配置和备份计划任务"
  case "$mode" in
    schedules) choice=1 ;;
    all) choice=2 ;;
    "")
      printf '  1) 仅删除本管理器的计划任务\n'
      printf '  2) 删除当前配置和本管理器的计划任务（保留备份）\n'
      printf '  0) 取消\n'
      prompt_choice choice "请选择" 0 2 0
      ;;
    *) die "清理模式必须是 schedules 或 all，也可不填进入选择菜单。" ;;
  esac
  [[ "$choice" -ne 0 ]] || return 0
  printf '\n计划范围：dujiao-backup.timer/service，以及 root crontab 中直接调用本管理器的备份命令。\n'
  if [[ "$choice" -eq 2 ]]; then
    printf '配置文件：%s\n' "$CONFIG_FILE"
    printf '删除后可运行 dujiao-backup install 重新配置。\n'
    expected=DELETE-CONFIG
  else
    expected=DELETE-SCHEDULES
  fi
  printf '已有备份、运行历史、日志和 SSH 密钥会保留。\n'
  prompt_text confirmation "确认清理，请输入 $expected" "" 1
  if [[ "$confirmation" != "$expected" ]]; then
    warn "确认文字不匹配，已取消清理。"
    return 0
  fi
  exec 9> "$LOCK_FILE"
  flock -n 9 || die "已有备份正在运行，请等待完成后再清除配置或计划任务。"
  remove_manager_schedules
  if [[ "$choice" -eq 2 ]]; then
    CURRENT_STEP="删除旧配置文件"
    rm -f -- "$CONFIG_FILE" "$CONFIG_FILE".new.*
    set_config_defaults
    success "旧配置和本管理器计划任务已删除，可重新运行安装向导。"
  else
    if [[ -f "$CONFIG_FILE" ]]; then
      if (load_config >/dev/null 2>&1); then
        load_config
        TIMER_ENABLED=0
        save_config
      else
        warn "现有配置无效，已清除计划任务；可使用清除配置选项重新配置。"
      fi
    fi
    success "本管理器的计划任务已删除。"
  fi
  flock -u 9
  exec 9>&-
}

configuration_menu() {
  local choice
  while true; do
    load_config || die "尚未安装。"
    heading "统一配置中心"
    printf '任务：%s  |  保留：%s份  |  OSS：%s  |  SFTP：%s  |  定时：%s\n\n' \
      "$(backup_type_label)" "$MAX_BACKUPS" "$(enabled_status_text "$OSS_ENABLED")" \
      "$(enabled_status_text "$SFTP_ENABLED")" "$(timer_status_text)"
    printf '  1) 查看全部配置摘要（脱敏）\n'
    printf '  2) 管理备份任务类型和数据源（含目录/MySQL）\n'
    printf '  3) 修改备份保留数量\n'
    printf '  4) 管理阿里云 OSS 全部参数\n'
    printf '  5) 管理 SFTP/SSH 全部参数\n'
    printf '  6) 管理定时任务全部参数\n'
    printf '  7) 重新运行完整配置向导\n'
    printf '  8) 测试当前已启用的远端目标\n'
    printf '  9) 删除旧配置和备份计划任务\n'
    printf '  0) 返回主菜单\n'
    prompt_choice choice "请选择" 0 9 0
    case "$choice" in
      1) show_configuration_summary ;;
      2) backup_source_configuration_menu; continue ;;
      3)
        configure_retention_interactive
        save_config
        success "保留数量已保存。"
        ;;
      4) oss_configuration_menu; continue ;;
      5) sftp_configuration_menu; continue ;;
      6) timer_menu; continue ;;
      7) complete_configuration_wizard ;;
      8) test_targets_command ;;
      9) reset_command; [[ -f "$CONFIG_FILE" ]] || return 0 ;;
      0) return 0 ;;
    esac
    pause_for_enter
  done
}

timer_menu() {
  local choice
  while true; do
    load_config || die "尚未安装。"
    heading "定时任务管理"
    printf '当前状态：%s\n' "$(timer_status_text)"
    printf '已保存间隔：%s\n\n' "$(format_interval)"
    printf '  1) 使用当前间隔启用/重新启动定时\n'
    printf '  2) 修改天、小时、分钟间隔\n'
    printf '  3) 停用内置 systemd 定时\n'
    printf '  4) 查看 systemd 定时器状态\n'
    printf '  5) 显示宝塔计划任务命令\n'
    printf '  6) 删除本管理器的计划任务\n'
    printf '  0) 返回\n'
    prompt_choice choice "请选择" 0 6 0
    case "$choice" in
      1) enable_timer_interactive ;;
      2) edit_timer_interval_interactive ;;
      3) disable_timer ;;
      4)
        if systemd_available; then
          systemctl status dujiao-backup.timer --no-pager || true
          systemctl list-timers dujiao-backup.timer --no-pager || true
        else
          warn "当前系统没有运行 systemd。"
        fi
        ;;
      5) show_baota_command ;;
      6) reset_command schedules ;;
      0) return 0 ;;
    esac
    pause_for_enter
  done
}

uninstall_command() {
  local confirmation delete_data
  require_root
  require_tty
  heading "卸载 $PROGRAM_NAME"
  printf '卸载会停用 systemd 定时并删除命令和程序文件。\n'
  printf '默认保留配置、日志、密钥和所有备份。\n'
  prompt_text confirmation "如确认卸载，请输入 UNINSTALL" "" 1
  [[ "$confirmation" == "UNINSTALL" ]] || die "确认文字不匹配，已取消卸载。"
  if systemd_available; then
    systemctl disable --now dujiao-backup.timer >/dev/null 2>&1 || true
  fi
  rm -f -- "$SERVICE_FILE" "$TIMER_FILE"
  if [[ -L "$COMMAND_LINK" && "$(readlink -f "$COMMAND_LINK")" == "$INSTALLED_SCRIPT" ]]; then
    rm -f -- "$COMMAND_LINK"
  fi
  systemd_available && systemctl daemon-reload
  prompt_yes_no delete_data "是否同时永久删除 $INSTALL_DIR 内的配置、密钥、日志和全部备份" 0
  if [[ "$delete_data" -eq 1 ]]; then
    prompt_text confirmation "此操作不可恢复，请输入 DELETE-ALL" "" 1
    if [[ "$confirmation" == "DELETE-ALL" && "$INSTALL_DIR" == "/opt/dujiao-backup" ]]; then
      rm -rf -- "$INSTALL_DIR"
      printf '卸载完成，所有本地数据已永久删除。\n'
    else
      die "二次确认不匹配；程序入口已卸载，但本地数据仍保留。"
    fi
  else
    rm -f -- "$INSTALLED_SCRIPT"
    printf '卸载完成；本地数据保留在 %s，可重新安装后继续使用。\n' "$INSTALL_DIR"
  fi
}

menu() {
  local choice archive
  require_root
  require_tty
  load_config || die "尚未完成安装，请先运行：bash dujiao-backup.sh install"
  while true; do
    load_config || die "配置文件读取失败：$CONFIG_FILE"
    heading "$PROGRAM_NAME v$VERSION"
    printf '当前任务：%s\n' "$(backup_type_label)"
    printf '备份目标：%s  |  保留：%s份  |  定时：%s\n\n' \
      "$(backup_targets_label)" "$MAX_BACKUPS" "$(timer_status_text)"
    printf '  1) 立即执行当前备份任务\n'
    printf '  2) 查看当前备份任务（数据源/目标/计划/最近结果）\n'
    printf '  3) 统一配置中心（任务类型/目录/MySQL/OSS/SFTP/定时）\n'
    printf '  4) 定时任务快捷管理\n'
    printf '  5) 查看备份历史（执行记录 + 全部本地归档）\n'
    printf '  6) 查看远端归档历史（OSS/SFTP）\n'
    printf '  7) 校验备份包\n'
    printf '  8) 测试远端连接\n'
    printf '  9) 查看最近 100 行运行日志\n'
    printf ' 10) 检查并执行在线升级\n'
    printf ' 11) 显示宝塔计划任务命令\n'
    printf ' 12) 卸载管理器\n'
    printf ' 13) 删除旧配置和备份计划任务\n'
    printf '  0) 退出\n'
    prompt_choice choice "请选择" 0 13 0
    case "$choice" in
      1) run_child_command backup ;;
      2) run_child_command status ;;
      3) run_child_command configure ;;
      4) run_child_command timer-menu ;;
      5) run_child_command history ;;
      6) run_child_command list-remote ;;
      7)
        prompt_text archive "备份文件完整路径（直接回车校验当前任务最新一份）" "" 0
        if [[ -n "$archive" ]]; then
          run_child_command verify "$archive"
        else
          run_child_command verify
        fi
        ;;
      8) run_child_command test ;;
      9) show_logs ;;
      10) run_child_command update ;;
      11) show_baota_command ;;
      12)
        "$INSTALLED_SCRIPT" uninstall
        return 0
        ;;
      13) run_child_command reset ;;
      0)
        printf '已退出。\n'
        return 0
        ;;
    esac
    [[ -f "$CONFIG_FILE" ]] || return 0
    pause_for_enter
  done
}

install_program_files() {
  CURRENT_STEP="安装备份管理器文件"
  ensure_runtime_dirs
  if [[ "$SELF_PATH" != "$INSTALLED_SCRIPT" ]]; then
    install_script_atomically "$SELF_PATH"
  else
    chmod 0700 "$INSTALLED_SCRIPT"
    chown root:root "$INSTALLED_SCRIPT"
  fi
  bash -n "$INSTALLED_SCRIPT"
  if [[ -e "$COMMAND_LINK" && ! -L "$COMMAND_LINK" ]]; then
    die "$COMMAND_LINK 已存在且不是符号链接，请先人工确认该文件。"
  fi
  ln -sfn "$INSTALLED_SCRIPT" "$COMMAND_LINK"
}

restore_timer_after_install() {
  if [[ "$TIMER_ENABLED" -eq 1 ]]; then
    if systemd_available; then
      activate_timer
    else
      warn "配置要求启用定时，但当前没有运行 systemd；请使用宝塔计划任务。"
    fi
  fi
}

install_command() {
  local keep_existing run_now
  require_root
  require_tty
  start_log_capture interactive
  heading "安装 $PROGRAM_NAME v$VERSION"
  info "程序、配置、日志、密钥与备份将统一放在：$INSTALL_DIR"
  install_base_dependencies
  install_program_files
  if [[ -f "$CONFIG_FILE" ]]; then
    if (load_config >/dev/null 2>&1); then
      load_config
      prompt_yes_no keep_existing "检测到现有配置，是否保留并继续使用" 1
    else
      warn "现有配置无法安全读取，将进入重新配置向导；旧文件会在成功保存时替换。"
      keep_existing="0"
    fi
  else
    keep_existing="0"
  fi
  if [[ "$keep_existing" -eq 0 ]]; then
    set_config_defaults
    configure_targets_interactive
    choose_backup_type_interactive
    configure_retention_interactive
    save_config
    configure_timer_during_install
  else
    validate_backup_source
    [[ "$OSS_ENABLED" -eq 0 ]] || install_ossutil
    restore_timer_after_install
  fi
  CURRENT_STEP="测试已启用的远端目标"
  test_targets_command
  prompt_yes_no run_now "是否现在立即生成第一份完整备份" 1
  if [[ "$run_now" -eq 1 ]]; then
    CURRENT_STEP="生成安装后的第一份完整备份"
    if ! "$INSTALLED_SCRIPT" backup; then
      warn "管理器和配置已安装，但首次备份失败；请按上面的具体原因修正数据源后执行 dujiao-backup backup。"
      return 1
    fi
  fi
  heading "安装成功"
  success "$PROGRAM_NAME v$VERSION 已安装并检查完成。"
  printf '管理菜单：%s\n' "$COMMAND_LINK"
  printf '立即备份：%s backup\n' "$COMMAND_LINK"
  printf '配置文件：%s\n' "$CONFIG_FILE"
  printf '日志文件：%s\n' "$LOG_FILE"
  printf '本地备份：%s\n' "$BACKUP_DIR"
  printf '\n宝塔 Shell 计划任务命令：\n%s backup --scheduled\n' "$COMMAND_LINK"
}

configure_command() {
  require_root
  require_tty
  ensure_runtime_dirs
  load_config || die "尚未安装。"
  configuration_menu
}

self_test() {
  local result
  set_config_defaults
  valid_oss_region cn-hongkong
  ! valid_oss_region oss-cn-hongkong
  ! valid_oss_region cn-honkgong
  valid_oss_endpoint oss-cn-hongkong.aliyuncs.com cn-hongkong
  ! valid_oss_endpoint oss-cn-hangzhou.aliyuncs.com cn-hongkong
  valid_supported_archive_name nezha-20261203-123456.tar
  BACKUP_TYPE="dujiao"
  DEPLOY_MODE="sqlite"
  APP_DIR="/__dujiao_backup_self_test__"
  set_deployment_paths
  [[ "$COMPOSE_FILE" == "$APP_DIR/docker-compose.sqlite.yml" ]]
  [[ "$DB_FILE" == "$APP_DIR/data/db/dujiao.db" ]]
  DEPLOY_MODE="postgres"
  COMPOSE_FILE=""
  set_deployment_paths
  [[ "$COMPOSE_FILE" == "$APP_DIR/docker-compose.postgres.yml" ]]
  OSS_PREFIX="/dujiao-next/test/"
  result="$(normalize_oss_prefix "$OSS_PREFIX")"
  [[ "$result" == "dujiao-next/test" ]]
  result="$(normalize_oss_prefix '///dujiao-next/test///')"
  [[ "$result" == "dujiao-next/test" ]]
  [[ "$(backup_type_label)" == "发卡备份（Dujiao-Next）" ]]
  [[ "$(current_archive_pattern)" == "dujiao-next-????????-??????.tar" ]]
  valid_archive_name "dujiao-next-20260815-123456.tar"
  if valid_archive_name "dujiao-next-20260815-123456.tar.bad"; then return 1; fi
  valid_supported_archive_name "komari-20260815-123456.tar"
  BACKUP_TYPE="komari"
  KOMARI_DATA_DIR="/komari/data"
  set_komari_paths
  [[ "$KOMARI_DB_FILE" == "/komari/data/komari.db" ]]
  [[ "$(backup_type_label)" == "探针备份（Komari）" ]]
  [[ "$(current_archive_pattern)" == "komari-????????-??????.tar" ]]
  valid_archive_name "komari-20260815-123456.tar"
  if valid_archive_name "dujiao-next-20260815-123456.tar"; then return 1; fi
  BACKUP_TYPE="directory"
  CUSTOM_DIR_NAME="站点文件"
  [[ "$(backup_type_label)" == "自定义目录备份（站点文件）" ]]
  [[ "$(current_archive_pattern)" == "directory-????????-??????.tar" ]]
  valid_archive_name "directory-20260815-123456.tar"
  valid_supported_archive_name "directory-20260815-123456.tar"
  BACKUP_TYPE="mysql"
  MYSQL_TASK_NAME="业务主库"
  MYSQL_DATABASE_MODE="selected"
  MYSQL_DATABASES="app,analytics"
  [[ "$(backup_type_label)" == "MySQL 数据库备份（业务主库）" ]]
  [[ "$(current_archive_pattern)" == "mysql-????????-??????.tar" ]]
  [[ "$(mysql_database_mode_label)" == "指定数据库：app,analytics" ]]
  valid_archive_name "mysql-20260815-123456.tar"
  valid_supported_archive_name "mysql-20260815-123456.tar"
  valid_mysql_database_selection "app,analytics-db"
  if valid_mysql_database_selection "app,bad name"; then return 1; fi
  if valid_mysql_database_selection "--all-databases"; then return 1; fi
  if valid_mysql_database_selection "app,app"; then return 1; fi
  is_safe_display_name "业务备份"
  if is_safe_display_name "   "; then return 1; fi
  is_safe_local_absolute_path "/srv/My Site/data"
  if is_safe_local_absolute_path "/srv/../etc"; then return 1; fi
  BACKUP_TYPE="komari"
  TIMER_DAYS=0
  TIMER_HOURS=0
  TIMER_MINUTES=2
  [[ "$(timer_total_seconds)" -eq 120 ]]
  is_safe_absolute_path "/root/dujiao-backups"
  if is_safe_absolute_path "/root/../etc"; then return 1; fi
  if is_safe_absolute_path "/root/."; then return 1; fi
  validate_uint_between "8" 0 23
  if validate_uint_between "08" 0 23; then return 1; fi
  is_blank_input ""
  is_blank_input "   "
  is_blank_input $' \t '
  if is_blank_input " value "; then return 1; fi
  [[ "$(trim_outer_whitespace $' \tvalue \t')" == "value" ]]
  result="$(printf '%s\n' \
    'oss://bucket/prefix/komari-20260815-123457.tar' \
    'summary line' \
    'oss://bucket/prefix/komari-20260815-123456.tar' | parse_archive_names)"
  [[ "$result" == $'komari-20260815-123456.tar\nkomari-20260815-123457.tar' ]]
  archive_array_contains "b" "a" "b" "c"
  if archive_array_contains "x" "a" "b" "c"; then return 1; fi
  result="$(printf '%s\n' '{' '  "Content-Length": "123",' '  "X-Oss-Meta-Dujiao-Sha256": "abc"' '}' | json_string_field 'Content-Length')"
  [[ "$result" == "123" ]]
  printf 'self-test: OK (v%s)\n' "$VERSION"
}

show_help() {
  cat <<HELP
$PROGRAM_NAME v$VERSION

支持 Dujiao-Next、Komari、哪吒、自定义目录与 MySQL/MariaDB 数据库备份，
可写入本地、阿里云 OSS、SFTP/SSH 或双远端。

用法：
  bash dujiao-backup.sh install    交互式安装
  dujiao-backup                    打开专业管理菜单
  dujiao-backup backup             立即执行当前备份任务
  dujiao-backup status             查看当前任务、目标、计划和最近结果
  dujiao-backup history            查看执行记录和全部本地归档历史
  dujiao-backup configure          打开统一配置中心
  dujiao-backup reset              清除旧配置或备份计划任务（保留备份）
  dujiao-backup test               测试已启用的远端目标
  dujiao-backup list-local         查看全部本地归档
  dujiao-backup list-remote        查看 OSS/SFTP 远端归档
  dujiao-backup verify [文件]      校验备份包（留空校验当前任务最新一份）
  dujiao-backup update             在线升级
  dujiao-backup version            显示版本

项目：$REPOSITORY_URL
HELP
}

main() {
  local command="${1:-menu}"
  case "$command" in
    install) install_command ;;
    menu) menu ;;
    backup) backup_command ;;
    status) status_command ;;
    history) show_backup_history ;;
    configure) configure_command ;;
    reset) reset_command "${2:-}" ;;
    timer-menu)
      require_root
      require_tty
      timer_menu
      ;;
    test) test_targets_command ;;
    list-local) list_local_backups ;;
    list-remote) list_remote_backups ;;
    verify) verify_command "${2:-}" ;;
    logs) show_logs ;;
    update) update_command ;;
    baota) show_baota_command ;;
    uninstall) uninstall_command ;;
    version|--version|-v) printf '%s\n' "$VERSION" ;;
    self-test) self_test ;;
    help|--help|-h) show_help ;;
    *)
      show_help
      die "未知命令：$command"
      ;;
  esac
}

main "$@"
