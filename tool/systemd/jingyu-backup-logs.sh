#!/usr/bin/env bash
# 备份前把宿主管家的 journald 日志快照到 <dataDir>/logs/，供
# `host_migrate.dart export --online --include-logs` 打包进加密备份。
#
# 由 jingyu-host-backup.service 的 `ExecStartPre=+…/jingyu-backup-logs` 以 root 执行
# （运行用户 jingyu 没有 journal 读取权限）。固定文件名、每次覆盖：包内只保留最近
# 一个窗口（默认 7 天）的日志，备份包体积不随历史增长。
#
# 环境变量：JINGYU_DATA_DIR（默认 /var/lib/jingyu-host）、
#           JINGYU_BACKUP_LOG_SINCE（默认 `-7 days`，传给 journalctl --since）。
set -euo pipefail

DATA_DIR="${JINGYU_DATA_DIR:-/var/lib/jingyu-host}"
LOGS_DIR="$DATA_DIR/logs"
SINCE="${JINGYU_BACKUP_LOG_SINCE:--7 days}"

log() { printf '[jingyu-backup-logs] %s\n' "$*"; }

command -v journalctl >/dev/null 2>&1 || {
  log "未找到 journalctl，跳过日志快照"
  exit 0
}
[ -d "$DATA_DIR" ] || {
  log "数据目录不存在：$DATA_DIR，跳过日志快照"
  exit 0
}

OWNER="$(stat -c '%U:%G' "$DATA_DIR" 2>/dev/null || printf 'jingyu:jingyu')"
install -d -m 0750 -o "${OWNER%%:*}" -g "${OWNER##*:}" "$LOGS_DIR"

snap() {
  local out="$1"
  shift
  local tmp="$LOGS_DIR/.$(basename "$out").tmp"
  journalctl "$@" --since "$SINCE" --no-pager -o short-iso 2>/dev/null | gzip -6 >"$tmp" || true
  chown "$OWNER" "$tmp"
  chmod 0640 "$tmp"
  mv -f "$tmp" "$out"
  log "$(basename "$out") $(stat -c %s "$out") bytes"
}

snap "$LOGS_DIR/jingyu-host.log.gz" -u jingyu-host
snap "$LOGS_DIR/jingyu-ops.log.gz" \
  -u jingyu-host-backup -u jingyu-host-health -u jingyu-host-alert -u jingyu-host-drill
