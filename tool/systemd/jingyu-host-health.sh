#!/usr/bin/env bash
# 鲸言鲸语宿主巡检脚本：由 jingyu-host-health.service 每 5 分钟执行。
#
# 检查项：
#   1. jingyu-host.service 处于 active；
#   2. 本机 /api/v1/health 返回 {"status":"ok"}；
#   3. /var/backups/jingyu 最新 host-*.jyhostpkg 不超过 26 小时；
#   4. 数据目录所在文件系统使用率低于 90%。
#
# 只输出固定字段的 JSON 摘要；不打印数据库内容、口令、备份包内容或 URL 凭据。
# 任一问题以非零退出，systemd OnFailure 会触发 jingyu-host-alert.service。
set -uo pipefail

HOST_UNIT="${JINGYU_HOST_UNIT:-jingyu-host.service}"
HEALTH_URL="${JINGYU_HEALTH_URL:-http://127.0.0.1:${JINGYU_PORT:-8787}/api/v1/health}"
BACKUP_DIR="${JINGYU_BACKUP_DIR:-/var/backups/jingyu}"
DATA_DIR="${JINGYU_DATA_DIR:-/var/lib/jingyu-host}"
MAX_BACKUP_AGE_SEC="${JINGYU_BACKUP_MAX_AGE_SEC:-93600}" # 26h
MAX_DISK_PERCENT="${JINGYU_DISK_MAX_PERCENT:-90}"
HOST_NAME="$(hostname -f 2>/dev/null || hostname 2>/dev/null || printf 'unknown')"
NOW_EPOCH="$(date +%s)"
NOW_UTC="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
problems=()
backup_age=-1
disk_used=""

case "$MAX_BACKUP_AGE_SEC" in
'' | *[!0-9]*) MAX_BACKUP_AGE_SEC=93600 ;;
esac
case "$MAX_DISK_PERCENT" in
'' | *[!0-9]*) MAX_DISK_PERCENT=90 ;;
esac

if ! systemctl is-active --quiet "$HOST_UNIT"; then
  problems+=(host_inactive)
fi

if ! curl -fsS --max-time 5 "$HEALTH_URL" 2>/dev/null |
  grep -Eq '"status"[[:space:]]*:[[:space:]]*"ok"'; then
  problems+=(health_failed)
fi

if [ ! -d "$BACKUP_DIR" ]; then
  problems+=(backup_missing)
else
  latest="$(find "$BACKUP_DIR" -maxdepth 1 -type f -name 'host-*.jyhostpkg' \
    -printf '%T@ %p\n' 2>/dev/null | sort -nr | head -1 || true)"
  if [ -z "$latest" ]; then
    problems+=(backup_missing)
  else
    stamp="${latest%% *}"
    case "$stamp" in
    '' | *[!0-9.]*)
      problems+=(backup_missing)
      ;;
    *)
      backup_age=$((NOW_EPOCH - ${stamp%.*}))
      [ "$backup_age" -ge 0 ] || backup_age=0
      if [ "$backup_age" -gt "$MAX_BACKUP_AGE_SEC" ]; then
        problems+=(backup_stale)
      fi
      ;;
    esac
  fi
fi

if [ -d "$DATA_DIR" ]; then
  # POSIX df 在 GNU/BSD/busybox 上都可用；只解析 Use% 列。
  disk_used="$(df -P "$DATA_DIR" 2>/dev/null |
    awk 'NR == 2 { gsub(/%/, "", $5); print $5 }' || true)"
fi
if [ -z "$disk_used" ]; then
  disk_used=100
  problems+=(disk_unavailable)
elif [ "$disk_used" -ge "$MAX_DISK_PERCENT" ]; then
  problems+=(disk_pressure)
fi

if [ "${#problems[@]}" -gt 0 ]; then
  reasons="$(IFS=,; printf '%s' "${problems[*]}")"
  printf '{"status":"fail","host":"%s","time":"%s","reasons":"%s","backupAgeSeconds":%s,"diskUsedPercent":%s}\n' \
    "$HOST_NAME" "$NOW_UTC" "$reasons" "$backup_age" "$disk_used" >&2
  exit 1
fi

printf '{"status":"ok","host":"%s","time":"%s","backupAgeSeconds":%s,"diskUsedPercent":%s}\n' \
  "$HOST_NAME" "$NOW_UTC" "$backup_age" "$disk_used"
