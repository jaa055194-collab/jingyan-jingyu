#!/usr/bin/env bash
# Shared readiness gate for Android emulator integration workflows.
# Sourced (not executed) by android_nightly_integration.sh and
# android_http_smoke.sh.
#
# Why: `sys.boot_completed=1` (polled by android-emulator-runner) is not enough
# on TCG software emulation. On GitHub-hosted runners without KVM the Android
# framework can boot-flag and still lack a working package service ("cmd: Can't
# find service: package", "Failure calling service package: Broken pipe"), which
# otherwise surfaces as 0-case "loading <file>" failures and cannot be told apart
# from product test failures. Failing closed here labels the run as an
# environment failure and prevents attributing it to app code.

wait_for_android_framework() {
  local timeout_seconds="${JINGYU_FRAMEWORK_READY_TIMEOUT_SECONDS:-300}"
  local interval_seconds="${JINGYU_FRAMEWORK_POLL_SECONDS:-5}"
  local start now state
  start="$(date +%s)"
  while true; do
    # Redirect stdin from /dev/null: `adb shell` otherwise consumes stdin and can
    # hang or eat input when invoked from a non-interactive shell wrapper.
    state="$(adb shell getprop sys.boot_completed < /dev/null 2>/dev/null | tr -d '\r' || true)"
    if [ "$state" = "1" ] && adb shell pm path android < /dev/null >/dev/null 2>&1; then
      echo "android framework ready: sys.boot_completed=1 and package service responding"
      return 0
    fi
    now="$(date +%s)"
    if [ $((now - start)) -ge "$timeout_seconds" ]; then
      echo "::error::Android framework not ready after ${timeout_seconds}s (sys.boot_completed='${state}'); refusing to report app test cases (environment failure)" >&2
      return 1
    fi
    sleep "$interval_seconds"
  done
}
