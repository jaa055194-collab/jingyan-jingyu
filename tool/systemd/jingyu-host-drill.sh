#!/usr/bin/env bash
# 鲸言鲸语宿主月度恢复演练：由 jingyu-host-drill.service/.timer 以 jingyu 用户调用。
#
# 只读取备份目录中的最新 host-*.jyhostpkg，把包解到独立的 UTC 目录，并用 sqlite3
# 对解出的数据库执行 PRAGMA integrity_check。绝不传入生产数据目录，也不修改正式数据。
# 口令由 systemd EnvironmentFile 提供；不接受 --passphrase 等 argv 参数。
set -euo pipefail

DART="${JINGYU_DART:-dart}"
APP_DIR="${JINGYU_APP_DIR:-/opt/jingyu-host/apps/host}"
BACKUP_DIR="${JINGYU_BACKUP_DIR:-/var/backups/jingyu}"
DRILL_ROOT="${JINGYU_DRILL_ROOT:-/var/lib/jingyu-host-drill}"
SQLITE3="${JINGYU_SQLITE3:-sqlite3}"

log() { printf '[jingyu-drill] %s\n' "$*"; }
fail() {
  printf '[jingyu-drill][FAIL] %s\n' "$*" >&2
  exit 1
}

command -v "$DART" >/dev/null 2>&1 || fail "找不到 dart（JINGYU_DART=$DART）"
[ -f "$APP_DIR/tool/host_migrate.dart" ] ||
  fail "未找到 $APP_DIR/tool/host_migrate.dart"
[ -d "$BACKUP_DIR" ] || fail "备份目录不存在：$BACKUP_DIR"
command -v "$SQLITE3" >/dev/null 2>&1 ||
  fail "找不到 sqlite3（请安装 sqlite3 CLI 后重试）"

pass_args=()
if [ -n "${JINGYU_BACKUP_PASSPHRASE_FILE:-}" ]; then
  [ -r "$JINGYU_BACKUP_PASSPHRASE_FILE" ] ||
    fail "口令文件不可读：$JINGYU_BACKUP_PASSPHRASE_FILE"
  # 只传文件路径，绝不把口令本身放进 argv。
  pass_args=(--passphrase-file "$JINGYU_BACKUP_PASSPHRASE_FILE")
elif [ -z "${JINGYU_MIGRATION_PASSPHRASE:-}" ]; then
  fail "未配置恢复口令：请在 /etc/jingyu/host-backup.env（0600）设置 JINGYU_MIGRATION_PASSPHRASE 或 JINGYU_BACKUP_PASSPHRASE_FILE"
fi

latest_line="$(find "$BACKUP_DIR" -maxdepth 1 -type f -name 'host-*.jyhostpkg' \
  -printf '%T@ %p\n' 2>/dev/null | sort -nr | head -1 || true)"
[ -n "$latest_line" ] || fail "备份目录中没有 host-*.jyhostpkg：$BACKUP_DIR"
latest_package="${latest_line#* }"
[ -f "$latest_package" ] || fail "最新备份包不可读：$latest_package"

case "$DRILL_ROOT" in
/*) ;;
*) fail "演练根目录必须是绝对路径：$DRILL_ROOT" ;;
esac
if [ -L "$DRILL_ROOT" ]; then
  fail "演练根目录不能是符号链接：$DRILL_ROOT"
fi
if [ ! -d "$DRILL_ROOT" ]; then
  mkdir -p "$DRILL_ROOT" || fail "无法创建演练根目录：$DRILL_ROOT"
  chmod 0700 "$DRILL_ROOT" || fail "无法设置演练根目录权限：$DRILL_ROOT"
fi

stamp="$(date -u +%Y%m%dT%H%M%SZ)"
work_dir="$DRILL_ROOT/$stamp"
suffix=1
while [ -e "$work_dir" ]; do
  work_dir="$DRILL_ROOT/$stamp-$suffix"
  suffix=$((suffix + 1))
done
mkdir -m 0700 "$work_dir" || fail "无法创建演练目录：$work_dir"

log "演练包：$(basename "$latest_package")"
log "演练目录：$work_dir"
(
  cd "$APP_DIR"
  exec "$DART" run tool/host_migrate.dart drill \
    --package "$latest_package" \
    --work-dir "$work_dir" \
    ${pass_args[@]+"${pass_args[@]}"}
) || fail "host_migrate.dart drill 失败（保留 $work_dir 供检查；生产数据未被修改）"

integrity="$("$SQLITE3" "$work_dir/host.sqlite" 'PRAGMA integrity_check;' 2>&1)" ||
  fail "sqlite3 PRAGMA integrity_check 执行失败（保留 $work_dir 供检查）"
first_line="$(printf '%s\n' "$integrity" | head -1)"
[ "$first_line" = "ok" ] ||
  fail "sqlite3 PRAGMA integrity_check 非 ok（保留 $work_dir 供检查）"

log "drill: ok; sqlite3 PRAGMA integrity_check=ok; work_dir=$work_dir"
