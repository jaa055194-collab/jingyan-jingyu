#!/usr/bin/env bash
# Linux 宿主冒烟测试（无人值守；用于 GitHub Actions ubuntu-latest 或阿里云 Linux 主机）。
#
# 验证内容：
#   1. 用 mktemp 数据目录 + 随机高位端口启动真实宿主 `dart run bin/server.dart`，
#      /api/v1/health 在超时内返回 {"status":"ok"}；
#   2. 首次启动生成 <data>/host.sqlite 与 <data>/host.sqlite.kek，
#      且 KEK 权限必须是 600（POSIX 文件保护 KEK 的契约）；
#   3. key_store 恰好 1 行 primary、wrapped_dek 形如 v1:...，PRAGMA integrity_check=ok；
#   4. SIGINT 优雅停机（退出码 0），端口释放；用同一数据目录再次启动成功，
#      key_store 行数与 wrapped_dek 不变（证明 KEK 持久化、未重建库）；
#   5. SIGTERM（systemd stop / docker stop 的默认信号）同样优雅停机：
#      退出码 0、端口释放，重启后数据库与 KEK 仍一致。
#
# 用法：
#   bash tool/linux_host_smoke.sh [--keep]
#   DART=/path/to/dart bash tool/linux_host_smoke.sh
#
# 环境变量：
#   DART                         dart 可执行文件（默认 PATH 中的 dart）
#   JINGYU_SMOKE_KEEP=1          失败/成功都保留临时数据目录与日志
#   JINGYU_SMOKE_START_TIMEOUT   启动健康检查超时秒数（默认 180）
#   JINGYU_SMOKE_STOP_TIMEOUT    优雅停机超时秒数（默认 30）
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_DIR="$ROOT_DIR/apps/host"
DART="${DART:-dart}"
HEALTH_PATH="/api/v1/health"
START_TIMEOUT="${JINGYU_SMOKE_START_TIMEOUT:-180}"
STOP_TIMEOUT="${JINGYU_SMOKE_STOP_TIMEOUT:-30}"
KEEP="${JINGYU_SMOKE_KEEP:-0}"
HOST_PID=""
DATA_DIR=""
LOG_FILE=""
DB_PATH=""
KEK_PATH=""
PORT=""
WRAPPED_DEK=""
STOP_ESCALATED=0
LAST_EXIT_CODE=""

log() { printf '[smoke] %s\n' "$*"; }
fail() {
  printf '[smoke][FAIL] %s\n' "$*" >&2
  exit 1
}

if [ "${1:-}" = "--keep" ]; then
  KEEP=1
elif [ "$#" -gt 0 ]; then
  fail "未知参数：$1（用法：bash tool/linux_host_smoke.sh [--keep]）"
fi

require_file() {
  [ -f "$1" ] || fail "缺少文件：$1"
}

# 判断进程是否仍在运行。注意：已退出但未被 wait 回收的子进程是僵尸，`kill -0` 对僵尸
# 仍返回成功；必须用 ps 的 stat（Linux 上僵尸为 Z）判定，否则健康轮询/停机等待会等到超时。
process_running() {
  local pid="$1" stat
  if stat="$(ps -o stat= -p "$pid" 2>/dev/null)"; then
    stat="${stat//[[:space:]]/}"
    case "$stat" in
    Z*) return 1 ;;
    esac
    [ -n "$stat" ] && return 0
  fi
  # ps 不可用或输出异常时退回 kill -0：可能把僵尸误判为运行中，但不会误杀。
  kill -0 "$pid" 2>/dev/null
}

port_open() {
  local port="$1"
  # Linux 优先用 iproute2 的 ss（无噪声、无需连接）；缺失时退回 bash /dev/tcp。
  if command -v ss >/dev/null 2>&1; then
    ss -ltn 2>/dev/null |
      awk -v p="$port" 'NR > 1 { n = split($4, a, ":"); if (a[n] == p) found = 1 } END { exit !found }'
    return $?
  fi
  (exec 3<>"/dev/tcp/127.0.0.1/$port") >/dev/null 2>&1
}

pick_port() {
  local attempt port
  for attempt in $(seq 1 50); do
    if command -v shuf >/dev/null 2>&1; then
      port="$(shuf -i 30000-60000 -n 1)"
    else
      port=$(((RANDOM % 30001) + 30000))
    fi
    if ! port_open "$port"; then
      printf '%s' "$port"
      return 0
    fi
  done
  return 1
}

fetch_health() {
  if command -v curl >/dev/null 2>&1; then
    curl -fsS --max-time 2 "http://127.0.0.1:${PORT}${HEALTH_PATH}" 2>/dev/null
  else
    python3 - "$PORT" "$HEALTH_PATH" <<'PY'
import sys
import urllib.request

port, path = sys.argv[1], sys.argv[2]
with urllib.request.urlopen(
    f"http://127.0.0.1:{port}{path}", timeout=2
) as response:
    sys.stdout.write(response.read().decode("utf-8", "replace"))
PY
  fi
}

wait_for_health() {
  local deadline body
  deadline=$(($(date +%s) + START_TIMEOUT))
  while [ "$(date +%s)" -lt "$deadline" ]; do
    if ! process_running "$HOST_PID"; then
      return 1
    fi
    if body="$(fetch_health)" &&
      printf '%s' "$body" | grep -Eq '"status"[[:space:]]*:[[:space:]]*"ok"'; then
      return 0
    fi
    sleep 1
  done
  return 1
}

start_host() {
  : >"$LOG_FILE"
  (
    cd "$APP_DIR"
    exec env \
      JINGYU_DATA_DIR="$DATA_DIR" \
      JINGYU_BIND=127.0.0.1 \
      JINGYU_PORT="$PORT" \
      "$DART" run bin/server.dart
  ) >>"$LOG_FILE" 2>&1 &
  HOST_PID=$!
}

# 停止宿主：默认 SIGINT（Ctrl+C / kill -INT），可传 TERM 模拟 systemd stop。
# 结果写入 LAST_EXIT_CODE（优雅停机为 0）与 STOP_ESCALATED（是否触发 SIGKILL 兜底），
# 供「优雅停机」断言使用。
stop_host() {
  local signal="${1:-INT}"
  local pid="${HOST_PID:-}"
  HOST_PID=""
  STOP_ESCALATED=0
  LAST_EXIT_CODE=""
  [ -n "$pid" ] || return 0
  kill -"$signal" "$pid" 2>/dev/null || true
  local deadline
  deadline=$(($(date +%s) + STOP_TIMEOUT))
  while process_running "$pid" && [ "$(date +%s)" -lt "$deadline" ]; do
    sleep 0.2
  done
  if process_running "$pid"; then
    STOP_ESCALATED=1
    log "SIG${signal} 后 ${STOP_TIMEOUT}s 仍未退出，发送 SIGKILL（pid $pid）"
    kill -KILL "$pid" 2>/dev/null || true
  fi
  # 进程是本 shell 的子进程；回收并记录退出码（优雅停机 exit(0) 为 0，被信号杀死为 128+信号）。
  local status=0
  if wait "$pid" 2>/dev/null; then
    status=0
  else
    status=$?
  fi
  LAST_EXIT_CODE="$status"
  return 0
}

wait_for_port_closed() {
  local deadline
  deadline=$(($(date +%s) + 15))
  while [ "$(date +%s)" -lt "$deadline" ]; do
    if ! port_open "$PORT"; then
      return 0
    fi
    sleep 0.2
  done
  return 1
}

start_and_wait() {
  local attempt
  for attempt in 1 2 3; do
    PORT="$(pick_port)" || fail "在 30000-60000 范围内找不到空闲端口"
    DB_PATH="$DATA_DIR/host.sqlite"
    KEK_PATH="$DATA_DIR/host.sqlite.kek"
    log "启动宿主（第 $attempt 次尝试，端口 $PORT，数据目录 $DATA_DIR）"
    start_host
    if wait_for_health; then
      log "健康检查通过：http://127.0.0.1:${PORT}${HEALTH_PATH}"
      return 0
    fi
    if process_running "$HOST_PID"; then
      fail "宿主进程存活，但 ${START_TIMEOUT}s 内 /api/v1/health 未返回 status=ok"
    fi
    log "第 $attempt 次启动提前退出，日志尾部："
    tail -n 40 "$LOG_FILE" >&2 || true
    wait "$HOST_PID" 2>/dev/null || true
    HOST_PID=""
    [ "$attempt" -lt 3 ] || fail "宿主连续 3 次启动失败"
  done
}

# 依赖 sqlite3 CLI 或 python3 的 sqlite3 模块读取数据库；两者都没有时明确失败。
sqlite_query() {
  local db="$1" sql="$2"
  if command -v sqlite3 >/dev/null 2>&1; then
    sqlite3 "$db" "$sql"
    return 0
  fi
  if command -v python3 >/dev/null 2>&1; then
    python3 - "$db" "$sql" <<'PY'
import pathlib
import sqlite3
import sys

db, sql = sys.argv[1], sys.argv[2]
uri = pathlib.Path(db).resolve().as_uri() + "?mode=rw"
connection = sqlite3.connect(uri, uri=True)
try:
    row = connection.execute(sql).fetchone()
    if row is None:
        raise SystemExit(3)
    print("" if row[0] is None else row[0])
finally:
    connection.close()
PY
    return 0
  fi
  fail "需要 sqlite3 或 python3 校验数据库（请安装 sqlite3/py3-sqlite3）"
}

assert_kek_permissions() {
  local mode
  mode="$(stat -c '%a' "$KEK_PATH")" ||
    fail "无法读取 KEK 权限：$KEK_PATH"
  if [ "$mode" != "600" ]; then
    fail "KEK 权限应为 600，实际为 $mode：$KEK_PATH"
  fi
  log "KEK 权限 600 通过：$KEK_PATH"
}

assert_database() {
  # 参数：<阶段名> <期望 wrapped_dek（空表示不比对）>
  # 结果通过全局 WRAPPED_DEK 返回，避免日志与返回值混在 stdout。
  local stage="$1" expected_dek="${2:-}"
  local count schema integrity wrapped_dek
  require_file "$DB_PATH"

  count="$(sqlite_query "$DB_PATH" \
    "SELECT count(*) FROM key_store WHERE id = 'primary';")"
  if [ "$count" != "1" ]; then
    fail "[$stage] key_store 应恰好 1 行 primary，实际为 '$count'"
  fi
  log "[$stage] key_store primary = 1 行"

  schema="$(sqlite_query "$DB_PATH" 'SELECT count(*) FROM schema_migrations;')"
  case "$schema" in
  '' | *[!0-9]*) fail "[$stage] 无法读取 schema_migrations 计数：'$schema'" ;;
  esac
  if [ "$schema" -lt 1 ]; then
    fail "[$stage] schema_migrations 为空，数据库迁移未执行"
  fi
  log "[$stage] schema_migrations = $schema 行"

  integrity="$(sqlite_query "$DB_PATH" 'PRAGMA integrity_check;')"
  if [ "$integrity" != "ok" ]; then
    fail "[$stage] PRAGMA integrity_check = '$integrity'（期望 ok）"
  fi
  log "[$stage] PRAGMA integrity_check = ok"

  wrapped_dek="$(sqlite_query "$DB_PATH" \
    "SELECT wrapped_dek FROM key_store WHERE id = 'primary';")"
  case "$wrapped_dek" in
  v1:*) ;;
  *) fail "[$stage] wrapped_dek 不是 v1: 封装格式：'${wrapped_dek:0:32}...'" ;;
  esac
  if [ -n "$expected_dek" ] && [ "$wrapped_dek" != "$expected_dek" ]; then
    fail "[$stage] 重启后 wrapped_dek 与首次启动不一致（KEK 可能被重建）"
  fi
  WRAPPED_DEK="$wrapped_dek"
}

on_exit() {
  local status=$?
  trap - EXIT
  stop_host >/dev/null 2>&1 || true
  if [ "$status" -ne 0 ]; then
    printf '\n[smoke][FAIL] 宿主日志（%s）：\n' "$LOG_FILE" >&2
    if [ -n "$LOG_FILE" ] && [ -f "$LOG_FILE" ]; then
      tail -n 200 "$LOG_FILE" >&2 || true
    fi
  fi
  if [ "$KEEP" = "1" ] && [ -n "$DATA_DIR" ]; then
    log "保留临时数据目录：$DATA_DIR（JINGYU_SMOKE_KEEP=1）"
  elif [ -n "$DATA_DIR" ] && [ -d "$DATA_DIR" ]; then
    rm -rf -- "$DATA_DIR"
  fi
  exit "$status"
}
trap on_exit EXIT

if [ "$(uname -s)" != "Linux" ]; then
  fail "本脚本只支持 Linux（Windows 请用 tool/check.ps1）"
fi
command -v "$DART" >/dev/null 2>&1 ||
  fail "找不到 dart（请安装 Dart SDK，或用 DART=/path/to/dart 指定）"
if ! command -v curl >/dev/null 2>&1 &&
  ! command -v python3 >/dev/null 2>&1; then
  fail "需要 curl 或 python3 做健康检查"
fi
require_file "$APP_DIR/bin/server.dart"
if [ ! -f "$APP_DIR/.dart_tool/package_config.json" ]; then
  log "apps/host 尚未解析依赖，先执行 dart pub get"
  (cd "$APP_DIR" && "$DART" pub get)
fi

DATA_DIR="$(mktemp -d "${TMPDIR:-/tmp}/jingyu-linux-smoke-XXXXXX")"
LOG_FILE="$DATA_DIR/host-smoke.log"
log "临时数据目录：$DATA_DIR"

# ---- 第一次启动：初始化 ----
start_and_wait
require_file "$DB_PATH"
require_file "$KEK_PATH"
assert_kek_permissions
first_inode="$(stat -c '%i' "$DB_PATH")" || fail "无法读取数据库 inode"
assert_database 'first boot'
first_dek="$WRAPPED_DEK"
log "首次启动数据库：$DB_PATH（inode $first_inode）"

# ---- SIGINT 优雅停机（Ctrl+C 路径）----
stop_host INT
wait_for_port_closed || fail "宿主停止后端口 $PORT 仍被占用（可能有残留进程）"
[ "${STOP_ESCALATED}" -eq 0 ] ||
  fail "SIGINT 后宿主未在 ${STOP_TIMEOUT}s 内退出（触发了 SIGKILL 兜底）"
[ "${LAST_EXIT_CODE}" = "0" ] ||
  fail "SIGINT 后退出码为 ${LAST_EXIT_CODE}（期望 0：应走 host.shutdown() 优雅停机）"
log "SIGINT 优雅停机通过（退出码 0，端口 $PORT 已释放）"

# ---- 第二次启动：同一数据目录必须一致 ----
start_and_wait
require_file "$KEK_PATH"
assert_kek_permissions
second_inode="$(stat -c '%i' "$DB_PATH")" || fail "无法读取数据库 inode"
[ "$second_inode" = "$first_inode" ] ||
  fail "重启后数据库 inode 变化（$first_inode -> $second_inode），疑似重建了数据库"
assert_database 'restart' "$first_dek"
if [ "$WRAPPED_DEK" != "$first_dek" ]; then
  fail "重启后 wrapped_dek 不一致"
fi
log "第二次启动与首次启动数据一致（同一数据库与 KEK）"

stop_host INT
wait_for_port_closed || fail "第二次停止后端口 $PORT 仍被占用"
log "SIGINT 路径结束，端口 $PORT 已释放"

# ---- 第三次启动：SIGTERM（systemd stop / docker stop 的默认信号）----
log "验证 SIGTERM 优雅停机（systemd stop / docker stop 的默认信号）"
start_and_wait
require_file "$KEK_PATH"
assert_kek_permissions
third_inode="$(stat -c '%i' "$DB_PATH")" || fail "无法读取数据库 inode"
[ "$third_inode" = "$first_inode" ] ||
  fail "SIGTERM 前重启导致数据库 inode 变化（$first_inode -> $third_inode）"
assert_database 'before sigterm' "$first_dek"

stop_host TERM
wait_for_port_closed ||
  fail "SIGTERM 停止后端口 $PORT 仍被占用（systemd stop 会等待超时并降级 SIGKILL）"
[ "${STOP_ESCALATED}" -eq 0 ] ||
  fail "宿主未在 ${STOP_TIMEOUT}s 内响应 SIGTERM（被 SIGKILL 兜底）；确认 bin/server.dart 已注册 POSIX SIGTERM 优雅停机"
if [ "${LAST_EXIT_CODE}" != "0" ]; then
  fail "SIGTERM 后退出码为 ${LAST_EXIT_CODE}（期望 0）：说明是被默认信号终止，未执行 host.shutdown() 优雅停机"
fi
log "SIGTERM 优雅停机通过（退出码 0，端口 $PORT 已释放）"

# ---- 第四次启动：SIGTERM 停机后数据仍一致 ----
start_and_wait
require_file "$KEK_PATH"
assert_kek_permissions
fourth_inode="$(stat -c '%i' "$DB_PATH")" || fail "无法读取数据库 inode"
[ "$fourth_inode" = "$first_inode" ] ||
  fail "SIGTERM 后重启导致数据库 inode 变化（$first_inode -> $fourth_inode）"
assert_database 'after sigterm restart' "$first_dek"
if [ "$WRAPPED_DEK" != "$first_dek" ]; then
  fail "SIGTERM 停机并重启后 wrapped_dek 不一致"
fi
log "SIGTERM 停机后数据与首次启动一致（同一数据库与 KEK）"

stop_host INT
wait_for_port_closed || fail "最终停止后端口 $PORT 仍被占用"
log "Linux host smoke PASSED"
