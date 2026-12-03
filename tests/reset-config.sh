#!/usr/bin/env bash
set -Eeuo pipefail

repo_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
fixture="$(mktemp -d /tmp/dujiao-backup-reset.XXXXXX)"
trap 'rm -rf -- "$fixture"' EXIT
export TEST_ROOT="$fixture" TEST_SUBJECT="$fixture/subject.sh"
sed -e '$d' \
  -e "s|readonly INSTALL_DIR=.*|readonly INSTALL_DIR=\"$fixture/runtime\"|" \
  -e "s|readonly LOCK_FILE=.*|readonly LOCK_FILE=\"$fixture/backup.lock\"|" \
  -e "s|readonly SERVICE_FILE=.*|readonly SERVICE_FILE=\"$fixture/systemd/dujiao-backup.service\"|" \
  -e "s|readonly TIMER_FILE=.*|readonly TIMER_FILE=\"$fixture/systemd/dujiao-backup.timer\"|" \
  -e "s|readonly COMMAND_LINK=.*|readonly COMMAND_LINK=\"$fixture/dujiao-backup\"|" \
  -e 's|< /dev/tty|<\&8|g' \
  "$repo_dir/dujiao-backup.sh" > "$TEST_SUBJECT"
mkdir -p "$fixture/source" "$fixture/systemd/timers.target.wants"
printf 'application-data\n' > "$fixture/source/content"
cat > "$fixture/helpers.sh" <<'HELPERS'
# shellcheck disable=SC1090
source "$TEST_SUBJECT"
require_root() { :; }
require_tty() { :; }
chown() { :; }
start_log_capture() { :; }
ensure_runtime_dirs() {
  mkdir -p "$INSTALL_DIR" "$LOG_DIR" "$BACKUP_DIR" "$KEY_DIR" "$STATE_DIR" "$TMP_DIR"
  touch "$LOG_FILE" "$HISTORY_FILE"
}
flock() { [[ "${1:-}" == -u || "${TEST_BUSY:-0}" == 0 ]]; }
systemd_available() { [[ "${TEST_OFFLINE:-0}" == 0 ]]; }
systemctl() {
  printf '%s\n' "$*" >> "$TEST_ROOT/systemctl.log"
  case "$1" in
    show)
      if [[ -f "$TEST_ROOT/systemd/$2" ]]; then printf 'loaded\n'; else printf 'not-found\n'; fi ;;
    disable)
      [[ "${TEST_SYSTEMD_FAIL:-0}" != 1 ]] || return 23
      [[ "$*" == *dujiao-backup.timer* ]] ;;
    stop) [[ "$2" == dujiao-backup.service ]] ;;
    daemon-reload) : ;;
    *) return 99 ;;
  esac
}
crontab() {
  [[ "$1" == -u && "$2" == root ]] || return 99
  if [[ "$3" == -l ]]; then
    [[ "${TEST_CRON_FAIL:-0}" != 1 ]] || { printf 'permission denied\n' >&2; return 2; }
    if [[ -f "$TEST_ROOT/root-crontab" ]]; then
      cat "$TEST_ROOT/root-crontab"
    else
      printf 'no crontab for root\n' >&2
      return 1
    fi
  else
    cp -- "$3" "$TEST_ROOT/root-crontab"
  fi
}
ensure_runtime_dirs
exec 8< <(printf '%b\n' "${TEST_INPUT:-}")
HELPERS

run() { bash -c 'source "$TEST_ROOT/helpers.sh"; eval "$1"' -- "$1"; }
expect_failure() {
  local label="$1" code="$2"
  if run "$code" > "$fixture/$label.log" 2>&1; then
    printf '%s unexpectedly succeeded\n' "$label" >&2
    exit 1
  fi
}
prepare() {
  run 'BACKUP_TYPE=directory; CUSTOM_DIR="$TEST_ROOT/source"; CUSTOM_DIR_NAME="业务文件"; TIMER_ENABLED=1; save_config'
  printf 'backup-service\n' > "$fixture/systemd/dujiao-backup.service"
  printf 'backup-timer\n' > "$fixture/systemd/dujiao-backup.timer"
  mkdir -p "$fixture/systemd/dujiao-backup.timer.d" "$fixture/systemd/dujiao-backup.service.d"
  printf '[Timer]\nOnCalendar=daily\n' > "$fixture/systemd/dujiao-backup.timer.d/old.conf"
  printf '[Service]\nEnvironment=OLD=1\n' > "$fixture/systemd/dujiao-backup.service.d/old.conf"
  printf 'existing-backup\n' > "$fixture/runtime/backups/directory-20261203-010000.tar"
  printf 'execution-history\n' > "$fixture/runtime/state/backup-history.tsv"
  printf 'existing-ssh-key\n' > "$fixture/runtime/keys/sftp_ed25519"
  {
    printf '# Keep this comment mentioning dujiao-backup backup\n'
    printf 'MAILTO=admin@example.com\n'
    printf '0 0 * * * /usr/local/bin/other-backup backup\n'
    printf '0 1 * * * echo dujiao-backup backup\n'
    printf '0 2 * * * dujiao-backup backup --scheduled\n'
    printf '@hourly /bin/bash "%s/runtime/dujiao-backup.sh" backup\n' "$fixture"
    printf '0 3 * * * "%s/dujiao-backup" backup --scheduled\n' "$fixture"
  } > "$fixture/root-crontab"
  cp "$fixture/root-crontab" "$fixture/cron-before"
}
assert_preserved() {
  [[ "$(cat "$fixture/runtime/backups/directory-20261203-010000.tar")" == existing-backup ]]
  [[ "$(cat "$fixture/runtime/state/backup-history.tsv")" == execution-history ]]
  [[ "$(cat "$fixture/runtime/keys/sftp_ed25519")" == existing-ssh-key ]]
  [[ "$(cat "$fixture/source/content")" == application-data ]]
}

prepare
export TEST_INPUT='DELETE-SCHEDULES'
run 'reset_command schedules; load_config; [[ "$TIMER_ENABLED" == 0 && "$CUSTOM_DIR_NAME" == "业务文件" ]]' > "$fixture/schedules.log"
[[ -f "$fixture/runtime/config.conf" && ! -f "$fixture/systemd/dujiao-backup.timer" && ! -f "$fixture/systemd/dujiao-backup.service" ]]
[[ ! -e "$fixture/systemd/dujiao-backup.timer.d" && ! -e "$fixture/systemd/dujiao-backup.service.d" ]]
grep -q 'echo dujiao-backup backup' "$fixture/root-crontab"
grep -q 'other-backup backup' "$fixture/root-crontab"
[[ "$(wc -l < "$fixture/root-crontab")" -eq 4 ]]
assert_preserved

prepare
export TEST_INPUT='2\nCANCEL'
run 'reset_command' > "$fixture/cancel.log"
[[ -f "$fixture/runtime/config.conf" && -f "$fixture/systemd/dujiao-backup.timer" ]]
cmp "$fixture/cron-before" "$fixture/root-crontab"
export TEST_INPUT='DELETE-CONFIG'
expect_failure busy 'TEST_BUSY=1; reset_command all'
[[ -f "$fixture/runtime/config.conf" && -f "$fixture/systemd/dujiao-backup.timer" ]]
cmp "$fixture/cron-before" "$fixture/root-crontab"

expect_failure systemd-failure 'TEST_SYSTEMD_FAIL=1; reset_command all'
[[ -f "$fixture/runtime/config.conf" ]]
expect_failure cron-failure 'TEST_CRON_FAIL=1; reset_command all'
[[ -f "$fixture/runtime/config.conf" ]]
assert_preserved

# A malformed old configuration can be removed without executing or reloading it.
printf 'broken old configuration\n' > "$fixture/runtime/config.conf"
printf 'partial old secret\n' > "$fixture/runtime/config.conf.new.123"
export TEST_INPUT='2\nDELETE-CONFIG'
run 'reset_command' > "$fixture/all.log"
[[ ! -e "$fixture/runtime/config.conf" && ! -e "$fixture/runtime/config.conf.new.123" ]]
assert_preserved

# Repeated cleanup succeeds even with no configuration, unit or root crontab.
rm -f -- "$fixture/root-crontab"
export TEST_INPUT='DELETE-CONFIG'
run 'reset_command all' > "$fixture/repeated.log"
assert_preserved

# Delete via the configuration menu and return cleanly to allow a fresh install.
prepare
export TEST_INPUT='9\n2\nDELETE-CONFIG'
run 'configuration_menu; [[ ! -e "$CONFIG_FILE" ]]; BACKUP_TYPE=directory; CUSTOM_DIR="$TEST_ROOT/source"; save_config; load_config' > "$fixture/menu.log"
[[ -f "$fixture/runtime/config.conf" ]]
assert_preserved
printf 'reset-config: OK\n'
