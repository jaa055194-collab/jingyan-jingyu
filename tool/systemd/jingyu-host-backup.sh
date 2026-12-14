#!/usr/bin/env bash
# 宿主加密备份包装脚本：由 jingyu-host-backup.service / .timer 调用。
#
# 流程：
#   1. `dart run tool/host_migrate.dart export --online --include-logs` 生成带时间戳的加密迁移包；
#      宿主管家的 journald 日志由 service 的 `ExecStartPre=+…/jingyu-backup-logs` 先快照到
#      `<dataDir>/logs/`，随包一起导出；
#   2. `verify` 只读校验包完整性；
#   3. 保留策略：删除超过 KEEP_DAYS 天的旧包，再按数量只保留最新 KEEP_COUNT 份；
#      同时清理超过 2 小时的未完成 `.tmp-*`（只匹配 host-*.jyhostpkg 与其 .sha256 旁文件）。
#
# 环境变量（由 systemd unit 与 /etc/jingyu/host-backup.env 提供）：
#   JINGYU_DART                  dart 绝对路径（默认 PATH 中的 dart）
#   JINGYU_APP_DIR               apps/host 目录（默认 /opt/jingyu-host/apps/host）
#   JINGYU_DATA_DIR              数据目录（默认 /var/lib/jingyu-host）
#   JINGYU_BACKUP_DIR            输出目录（默认 /var/backups/jingyu，0700）
#   JINGYU_BACKUP_KEEP_DAYS      保留天数（默认 7；<=0 表示不按时间清理）
#   JINGYU_BACKUP_KEEP_COUNT     保留份数（默认 7；<=0 表示不按数量清理）
#   JINGYU_BACKUP_PASSPHRASE_FILE  可选，root-only 口令文件，作为 --passphrase-file 传入
#   JINGYU_MIGRATION_PASSPHRASE  可选，迁移包口令（root-only EnvironmentFile）
#
# 注意：不要把口令写进命令行参数（argv 对其他用户可见）；本脚本只从环境或文件读取。
set -euo pipefail

DART="${JINGYU_DART:-dart}"
APP_DIR="${JINGYU_APP_DIR:-/opt/jingyu-host/apps/host}"
DATA_DIR="${JINGYU_DATA_DIR:-/var/lib/jingyu-host}"
BACKUP_DIR="${JINGYU_BACKUP_DIR:-/var/backups/jingyu}"
KEEP_DAYS="${JINGYU_BACKUP_KEEP_DAYS:-7}"
KEEP_COUNT="${JINGYU_BACKUP_KEEP_COUNT:-7}"
PASSPHRASE_FILE="${JINGYU_BACKUP_PASSPHRASE_FILE:-}"

log() { printf '[jingyu-backup] %s\n' "$*"; }
fail() {
  printf '[jingyu-backup][FAIL] %s\n' "$*" >&2
  exit 1
}

command -v "$DART" >/dev/null 2>&1 || fail "找不到 dart（JINGYU_DART=$DART）"
[ -f "$APP_DIR/tool/host_migrate.dart" ] ||
  fail "未找到 $APP_DIR/tool/host_migrate.dart（迁移/备份工具尚未安装？）"
[ -d "$DATA_DIR" ] || fail "数据目录不存在：$DATA_DIR"
install -d -m 0700 "$BACKUP_DIR"

if [ -z "$PASSPHRASE_FILE" ] && [ -z "${JINGYU_MIGRATION_PASSPHRASE:-}" ]; then
  fail "未配置备份口令：请在 /etc/jingyu/host-backup.env 设置 JINGYU_MIGRATION_PASSPHRASE（0600 root-only），或设置 JINGYU_BACKUP_PASSPHRASE_FILE。"
fi
if [ -n "$PASSPHRASE_FILE" ] && [ ! -r "$PASSPHRASE_FILE" ]; then
  fail "口令文件不可读：$PASSPHRASE_FILE"
fi

common_args=()
if [ -n "$PASSPHRASE_FILE" ]; then
  common_args+=(--passphrase-file "$PASSPHRASE_FILE")
fi

stamp="$(date -u +%Y%m%dT%H%M%SZ)"
out="$BACKUP_DIR/host-$stamp.jyhostpkg"

log "导出加密备份：$out"
(
  cd "$APP_DIR"
  exec "$DART" run tool/host_migrate.dart export --online --include-logs \
    --data-dir "$DATA_DIR" --out "$out" \
    ${common_args[@]+"${common_args[@]}"}
)

log "校验备份包：$out"
(
  cd "$APP_DIR"
  exec "$DART" run tool/host_migrate.dart verify \
    --package "$out" ${common_args[@]+"${common_args[@]}"}
)

if [ "$KEEP_DAYS" -gt 0 ]; then
  log "清理 $BACKUP_DIR 下超过 ${KEEP_DAYS} 天的旧备份"
  find "$BACKUP_DIR" -maxdepth 1 -type f \
    \( -name 'host-*.jyhostpkg' -o -name 'host-*.jyhostpkg.sha256' \) \
    -mtime +"$KEEP_DAYS" -print -delete || true
fi

# 未完成导出留下的临时文件（超过 2 小时才清理，避免误删正在写入的包）
find "$BACKUP_DIR" -maxdepth 1 -type f -name 'host-*.jyhostpkg.tmp-*' \
  -mmin +120 -print -delete || true

if [ "$KEEP_COUNT" -gt 0 ]; then
  mapfile -t pkgs < <(ls -1t "$BACKUP_DIR"/host-*.jyhostpkg 2>/dev/null || true)
  n=${#pkgs[@]}
  if [ "$n" -gt "$KEEP_COUNT" ]; then
    for ((i = KEEP_COUNT; i < n; i++)); do
      log "删除超出保留份数的旧备份：$(basename "${pkgs[$i]}")"
      rm -f -- "${pkgs[$i]}" "${pkgs[$i]}.sha256"
    done
  fi
fi

log "备份完成：$out"
