#!/usr/bin/env bash
# Linux 宿主检查入口（GitHub Actions ubuntu-latest 或任意 Linux 开发机）。
#
# 对宿主相关的 Dart 包依次执行 `dart pub get`、`dart analyze --fatal-infos`、
# `dart test`；全部通过后再运行 tool/linux_host_smoke.sh（临时数据目录启动真实宿主）。
# 任一包失败仍会继续跑其余包，最后汇总并以非 0 退出。
#
# 用法（在仓库根目录执行）：
#   bash tool/check_linux.sh
#
# 环境变量：
#   DART                   dart 可执行文件（默认 PATH 中的 dart）
#   JINGYU_SKIP_LINUX_SMOKE=1  只跑包检查，跳过启动宿主的冒烟测试
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DART="${DART:-dart}"
LOG_PREFIX="[check_linux]"

log() { printf '%s %s\n' "$LOG_PREFIX" "$*"; }
fail() {
  printf '%s [FAIL] %s\n' "$LOG_PREFIX" "$*" >&2
  exit 1
}

command -v "$DART" >/dev/null 2>&1 ||
  fail "找不到 dart（请安装 Dart SDK，或用 DART=/path/to/dart 指定）"
"$DART" --version || fail "dart --version 失败"

PACKAGES=(
  packages/jingyu_core
  packages/jingyu_protocol
  packages/jingyu_host_kit
  packages/jingyu_net_guard
  apps/host
)

FAILED=()
for package in "${PACKAGES[@]}"; do
  package_dir="$ROOT_DIR/$package"
  if [ ! -f "$package_dir/pubspec.yaml" ]; then
    FAILED+=("$package (missing pubspec.yaml)")
    continue
  fi
  log "=== $package ==="
  if (
    cd "$package_dir"
    if [ -f pubspec.lock ]; then
      "$DART" pub get --enforce-lockfile
    else
      "$DART" pub get
    fi
    "$DART" analyze --fatal-infos
    "$DART" test
  ); then
    log "$package OK"
  else
    log "$package FAILED"
    FAILED+=("$package")
  fi
done

if [ "${#FAILED[@]}" -gt 0 ]; then
  printf '%s FAILED: %s\n' "$LOG_PREFIX" "${FAILED[*]}" >&2
  exit 1
fi

if [ "${JINGYU_SKIP_LINUX_SMOKE:-0}" = "1" ]; then
  log "跳过宿主冒烟测试（JINGYU_SKIP_LINUX_SMOKE=1）"
else
  log "=== Linux host smoke（tool/linux_host_smoke.sh） ==="
  DART="$DART" bash "$ROOT_DIR/tool/linux_host_smoke.sh"
fi

log "ALL LINUX CHECKS PASSED"