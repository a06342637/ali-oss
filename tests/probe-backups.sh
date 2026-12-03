#!/usr/bin/env bash
set -Eeuo pipefail

repo_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
fixture="$(mktemp -d /tmp/dujiao-backup-probes.XXXXXX)"
wal_pid=""
cleanup_test() {
  if [[ -n "$wal_pid" ]]; then kill "$wal_pid" 2>/dev/null || true; wait "$wal_pid" 2>/dev/null || true; fi
  rm -rf -- "$fixture"
}
trap cleanup_test EXIT
export TEST_ROOT="$fixture" TEST_SUBJECT="$fixture/subject.sh"
sed -e '$d' \
  -e "s|readonly INSTALL_DIR=.*|readonly INSTALL_DIR=\"$fixture/runtime\"|" \
  -e "s|readonly LOCK_FILE=.*|readonly LOCK_FILE=\"$fixture/backup.lock\"|" \
  -e "s|/etc/init.d/|$fixture/init.d/|g" \
  -e 's|< /dev/tty|<\&8|g' \
  "$repo_dir/dujiao-backup.sh" > "$TEST_SUBJECT"
mkdir -p "$fixture/nezha/data/tsdb" "$fixture/komari/data/themes" "$fixture/init.d"
printf 'listen: ":8008"\n' > "$fixture/nezha/data/config.yaml"
printf 'historical-metrics\n' > "$fixture/nezha/data/tsdb/block"
printf 'services: {dashboard: {}}\n' > "$fixture/nezha/docker-compose.yaml"
printf 'dashboard-binary\n' > "$fixture/nezha/app"
printf 'service-definition\n' > "$fixture/init.d/nezha-dashboard"
printf 'theme-content\n' > "$fixture/komari/data/themes/custom.css"
sqlite3 "$fixture/nezha/data/sqlite.db" 'CREATE TABLE servers(id INTEGER); INSERT INTO servers VALUES(1);'
sqlite3 "$fixture/komari/data/komari.db" 'CREATE TABLE clients(id INTEGER); INSERT INTO clients VALUES(7);'
printf 'true\n' > "$fixture/running"

cat > "$fixture/helpers.sh" <<'HELPERS'
# shellcheck disable=SC1090
source "$TEST_SUBJECT"
require_root() { :; }
require_tty() { :; }
chown() { :; }
start_log_capture() { :; }
flock() { return 0; }
ensure_runtime_dirs() {
  mkdir -p "$INSTALL_DIR" "$LOG_DIR" "$BACKUP_DIR" "$KEY_DIR" "$STATE_DIR" "$TMP_DIR"
  touch "$LOG_FILE" "$HISTORY_FILE"
}
docker() {
  local format="${3:-}" id="${4:-}"
  case "$1" in
    ps) printf 'nezha-id\nkomari-id\n'; return ;;
    stop)
      printf 'stop\n' >> "$TEST_ROOT/actions"
      printf 'false\n' > "$TEST_ROOT/running"
      [[ ! -f "$TEST_ROOT/fail-stop" ]]
      return ;;
    start)
      printf 'start\n' >> "$TEST_ROOT/actions"
      [[ ! -f "$TEST_ROOT/fail-start" ]] || return 23
      printf 'true\n' > "$TEST_ROOT/running"
      return ;;
    inspect) ;;
    *) return 1 ;;
  esac
  [[ "${2:-}" == --format ]] || return 0
  case "$format" in
    *Config.Image*)
      if [[ "$id" == komari* ]]; then printf 'ghcr.io/komari-monitor/komari:latest\n'; else printf 'ghcr.io/nezhahq/nezha:v2.8.0\n'; fi ;;
    *project.working_dir*)
      if [[ "$id" == komari* ]]; then printf '%s/komari\n' "$TEST_ROOT"; else printf '%s/nezha\n' "$TEST_ROOT"; fi ;;
    *'ne .Destination'*) : ;;
    *Config.Entrypoint*|*Config.Env*) : ;;
    *Mounts*)
      if [[ "$format" == *'/app/data'* && "$id" == komari* ]]; then
        printf '%s/komari/data\n' "$TEST_ROOT"
      elif [[ "$format" == *'/dashboard/data'* && "$id" != komari* ]]; then
        if [[ -f "$TEST_ROOT/changed-mount" ]]; then printf '/wrong/data\n'; else printf '%s/nezha/data\n' "$TEST_ROOT"; fi
      fi ;;
    *State.Paused*) printf 'false\n' ;;
    *State.Running*) cat "$TEST_ROOT/running" ;;
    *'.Id'*) printf 'nezha-id\n' ;;
    *'.Name'*) printf '/%s\n' "$id" ;;
    *) return 1 ;;
  esac
}
systemctl() {
  case "$1" in
    list-unit-files) printf 'nezha-dashboard.service enabled\nkomari.service enabled\n' ;;
    show)
      case "$4" in
        LoadState) printf 'loaded\n' ;;
        WorkingDirectory)
          if [[ "$2" == komari* ]]; then printf '%s/komari\n' "$TEST_ROOT"; else printf '%s/nezha\n' "$TEST_ROOT"; fi ;;
        FragmentPath) printf '%s/init.d/nezha-dashboard\n' "$TEST_ROOT" ;;
        ExecStart|Environment) : ;;
        ActiveState) if [[ "$(cat "$TEST_ROOT/running")" == true ]]; then printf 'active\n'; else printf 'inactive\n'; fi ;;
        *) return 1 ;;
      esac ;;
    stop) docker stop ;;
    start) docker start ;;
    is-active) [[ "$(cat "$TEST_ROOT/running")" == true ]] ;;
    *) return 1 ;;
  esac
}
rc-service() {
  case "$2" in
    stop) docker stop ;;
    start) docker start ;;
    status) [[ "$(cat "$TEST_ROOT/running")" == true ]] || return 3 ;;
    *) return 1 ;;
  esac
}
tar() {
  if [[ "$*" == *"-C $TEST_ROOT/nezha/data -cf"* ]]; then
    if [[ -f "$TEST_ROOT/interrupt-copy" ]]; then kill -TERM "$$"; return 1; fi
    [[ ! -f "$TEST_ROOT/fail-copy" ]] || return 1
  fi
  if [[ -f "$TEST_ROOT/directory-changing" && "$*" == *directory.tar.gz* && "$*" == *-czf* ]]; then return 1; fi
  command tar "$@"
}
ensure_runtime_dirs
HELPERS

run() { bash -c 'source "$TEST_ROOT/helpers.sh"; eval "$1"' -- "$1"; }
expect_failure() {
  local label="$1" code="$2"
  if run "$code" > "$fixture/$label.log" 2>&1; then
    printf '%s unexpectedly succeeded\n' "$label" >&2
    exit 1
  fi
}

# Real prompts must reject both the reported prefix mistake and plausible typos.
run 'exec 8< <(printf "%b\n" "oss-cn-hongkong\ncn-honkgong\nhttps://oss-cn-hongkong.aliyuncs.com\ncn-hongkong"); prompt_oss_region; [[ "$OSS_REGION" == cn-hongkong ]]' > "$fixture/region.log"
[[ "$(grep -c 'Region ID 不在' "$fixture/region.log")" -eq 3 ]]
expect_failure invalid-saved-region 'OSS_ACCESS_KEY_ID=test; OSS_ACCESS_KEY_SECRET=test; OSS_REGION=oss-cn-hongkong; validate_oss_settings'
run 'exec 8< <(printf "%b\n" "oss-cn-hangzhou.aliyuncs.com\noss-cn-hongkong.aliyuncs.com"); OSS_REGION=cn-hongkong; prompt_oss_endpoint; [[ "$OSS_ENDPOINT" == oss-cn-hongkong.aliyuncs.com ]]' > "$fixture/endpoint.log"
grep -q '与 Region ID 不匹配' "$fixture/endpoint.log"

# Identify Docker mounts and systemd working directories, without choosing agents.
run 'panel_deployment_candidates nezha' > "$fixture/nezha-candidates"
run 'panel_deployment_candidates komari' > "$fixture/komari-candidates"
grep -q '^docker' "$fixture/nezha-candidates"
grep -q '^docker' "$fixture/komari-candidates"
run 'docker() { [[ "$1" != ps ]] || return 0; return 1; }; panel_deployment_candidates nezha; panel_deployment_candidates komari' > "$fixture/binary-candidates"
grep -q '^systemd' "$fixture/binary-candidates"
grep -q '^binary' "$fixture/binary-candidates"

for mode in docker systemd openrc; do
  export TEST_MODE="$mode"
  run 'BACKUP_TYPE=nezha; NEZHA_MODE="$TEST_MODE"; NEZHA_DASHBOARD_DIR="$TEST_ROOT/nezha"; NEZHA_DATA_DIR="$TEST_ROOT/nezha/data"; NEZHA_CONTAINER=nezha-id; MAX_BACKUPS=1; save_config'
  : > "$fixture/actions"
  run 'backup_command' > "$fixture/$mode.log"
  [[ "$(cat "$fixture/running")" == true ]]
  [[ "$(cat "$fixture/actions")" == $'stop\nstart' ]]
  archive="$(find "$fixture/runtime/backups" -name 'nezha-*.tar' -print -quit)"
  mkdir -p "$fixture/restore-$mode"
  tar -xf "$archive" -C "$fixture/restore-$mode"
  tar -xzf "$fixture/restore-$mode/dashboard.tar.gz" -C "$fixture/restore-$mode"
  cmp "$fixture/nezha/data/config.yaml" "$fixture/restore-$mode/dashboard/data/config.yaml"
  cmp "$fixture/nezha/data/tsdb/block" "$fixture/restore-$mode/dashboard/data/tsdb/block"
  [[ "$(sqlite3 "$fixture/restore-$mode/dashboard/data/sqlite.db" 'SELECT count(*) FROM servers;')" == 1 ]]
  [[ "$(find "$fixture/runtime/backups" -name 'nezha-*.tar' | wc -l)" -eq 1 ]]
  run 'verify_archive_file "$(find "$BACKUP_DIR" -name "nezha-*.tar" -print -quit)"; status_command; show_archive_history' >> "$fixture/$mode.log"
  if [[ "$mode" != docker ]]; then
    cmp "$fixture/init.d/nezha-dashboard" "$fixture/restore-$mode/dashboard/backup-service.txt"
  fi
done

# A pre-stopped service stays stopped; failures/signals must restart a running one.
printf 'false\n' > "$fixture/running"
: > "$fixture/actions"
run 'backup_command' > "$fixture/stopped.log"
[[ "$(cat "$fixture/running")" == false && ! -s "$fixture/actions" ]]
printf 'true\n' > "$fixture/running"
for failure in fail-copy fail-stop interrupt-copy; do
  touch "$fixture/$failure"
  expect_failure "$failure" 'backup_command'
  [[ "$(cat "$fixture/running")" == true ]]
  [[ "$(tail -n 1 "$fixture/runtime/state/backup-history.tsv" | cut -f5)" == failed ]]
  [[ "$(find "$fixture/runtime/backups" -name '*.partial' | wc -l)" -eq 0 ]]
  rm -f -- "$fixture/$failure"
done
touch "$fixture/fail-start"
expect_failure fail-start 'backup_command'
[[ "$(cat "$fixture/running")" == false ]]
rm -f -- "$fixture/fail-start"
printf 'true\n' > "$fixture/running"
run 'load_config; NEZHA_MODE=docker; save_config'
touch "$fixture/changed-mount"
expect_failure changed-mount 'backup_command'
rm -f -- "$fixture/changed-mount"
ln -s /etc/passwd "$fixture/nezha/data/escape"
expect_failure unsafe-file 'backup_command'
rm -f -- "$fixture/nezha/data/escape"

# Komari's binary mode uses the same consistent SQLite archive and no Docker.
cat > "$fixture/wal.py" <<'PYTHON'
import pathlib
import sqlite3
import sys
import time

root = pathlib.Path(sys.argv[1])
connection = sqlite3.connect(root / "komari/data/komari.db")
connection.execute("PRAGMA journal_mode=WAL")
connection.execute("PRAGMA wal_autocheckpoint=0")
connection.execute("INSERT INTO clients VALUES(8)")
connection.commit()
(root / "wal-ready").touch()
while True:
    time.sleep(1)
PYTHON
python_cmd="$(command -v python3 || command -v python)"
"$python_cmd" "$fixture/wal.py" "$fixture" &
wal_pid=$!
for _ in {1..100}; do [[ ! -f "$fixture/wal-ready" ]] || break; sleep 0.1; done
[[ -f "$fixture/wal-ready" && -s "$fixture/komari/data/komari.db-wal" ]]
run 'BACKUP_TYPE=komari; KOMARI_MODE=binary; KOMARI_DATA_DIR="$TEST_ROOT/komari/data"; MAX_BACKUPS=1; save_config; docker() { return 99; }; backup_command' > "$fixture/komari.log"
archive="$(find "$fixture/runtime/backups" -name 'komari-*.tar' -print -quit)"
mkdir -p "$fixture/restore-komari"
tar -xf "$archive" -C "$fixture/restore-komari"
tar -xzf "$fixture/restore-komari/data.tar.gz" -C "$fixture/restore-komari"
[[ "$(sqlite3 "$fixture/restore-komari/data/komari.db" 'SELECT id FROM clients ORDER BY id;')" == $'7\n8' ]]
[[ ! -e "$fixture/restore-komari/data/komari.db-wal" ]]
cmp "$fixture/komari/data/themes/custom.css" "$fixture/restore-komari/data/themes/custom.css"

# Active directory writes remain a clear failure, without uploading a bad snapshot.
run 'BACKUP_TYPE=directory; CUSTOM_DIR="$TEST_ROOT/nezha"; save_config'
touch "$fixture/directory-changing"
expect_failure directory-changing 'backup_command'
grep -q '源目录在打包期间发生变化' "$fixture/directory-changing.log"
printf 'probe-backups: OK\n'
