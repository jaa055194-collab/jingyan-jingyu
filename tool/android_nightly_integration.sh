#!/usr/bin/env bash
# Credential-free Android integration. Run from the emulator-runner's single
# script command; keeping the multiline logic in a file avoids /bin/sh line-wise
# execution and preserves the working directory, shell options and loop bodies.
#
# Deliberately does NOT use `set -e`: core (WebView/keystore) and notify_s1 are
# two independent batches, and a failure in one must not hide the other as
# "0 executed". Every failure still fails the script (exit 1), and every batch
# writes its own JSON report + count summary.
set -uo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CLIENT_DIR="$ROOT_DIR/apps/client_flutter"
REPORT_DIR="$ROOT_DIR/.integration-reports/nightly"
SUMMARIZER="$ROOT_DIR/tool/summarize_flutter_test_json.py"
mkdir -p "$REPORT_DIR"

# shellcheck source=tool/android_emulator_readiness.sh
source "$ROOT_DIR/tool/android_emulator_readiness.sh"

write_counts() {
  # Usage: write_counts <json-report> <out-summary>; always writes a summary
  # JSON file when possible, returns 0 only when executed>0 and failed==0.
  python3 "$SUMMARIZER" "$1" | tee "$2" >/dev/null
  return "${PIPESTATUS[0]}"
}

# Read back the already-written count summary for the aggregate report.
read_counts() {
  if [ -f "$1" ]; then
    cat "$1"
  else
    echo '{"executed":0,"passed":0,"skipped":0,"failed":0}'
  fi
}

framework_ok=1
if ! wait_for_android_framework; then
  framework_ok=0
  printf '{"executed":0,"passed":0,"skipped":0,"failed":0}\n' > "$REPORT_DIR/core-summary.json"
  printf '{"executed":0,"passed":0,"skipped":0,"failed":0}\n' > "$REPORT_DIR/notify-s1-summary.json"
  printf '{"frameworkReady":false}\n' > "$REPORT_DIR/framework-status.json"
fi

core_rc=0
if [ "$framework_ok" -eq 1 ]; then
  cd "$CLIENT_DIR"
  flutter test \
    integration_test/offline_daily_native_test.dart \
    integration_test/plugin_b2_android_test.dart \
    integration_test/plugin_page_android_test.dart \
    --timeout=180s \
    --reporter=expanded \
    --file-reporter="json:$REPORT_DIR/core.json" \
    2>&1 | tee "$REPORT_DIR/core.log"
  core_test_rc="${PIPESTATUS[0]}"
  if [ "$core_test_rc" -ne 0 ]; then core_rc="$core_test_rc"; fi
  if [ -f "$REPORT_DIR/core.json" ]; then
    write_counts "$REPORT_DIR/core.json" "$REPORT_DIR/core-summary.json" || core_rc=1
  else
    echo "::error::core batch produced no JSON report (cannot count cases)" >&2
    core_rc=1
  fi
  [ -f "$REPORT_DIR/core-summary.json" ] || printf '{"executed":0,"passed":0,"skipped":0,"failed":0}\n' > "$REPORT_DIR/core-summary.json"
fi

# Notification batch runs even when the core batch failed (unless the
# framework itself is unusable, in which case it would only add adb noise).
notify_rc=0
if [ "$framework_ok" -eq 1 ]; then
  cd "$CLIENT_DIR"
  # Install the notification entrypoint once so the runtime permission can be
  # granted before flutter test update-installs the same package.
  flutter build apk --debug --target=integration_test/notify_s1_smoke_test.dart \
    2>&1 | tee "$REPORT_DIR/notify-build.log"
  notify_build_rc="${PIPESTATUS[0]}"
  if [ "$notify_build_rc" -ne 0 ]; then
    notify_rc="$notify_build_rc"
  else
    adb install -r build/app/outputs/flutter-apk/app-debug.apk \
      2>&1 | tee -a "$REPORT_DIR/notify-build.log"
    [ "${PIPESTATUS[0]}" -eq 0 ] || notify_rc=1
  fi
  if [ "$notify_rc" -eq 0 ]; then
    adb shell pm grant com.jingyu.client_flutter android.permission.POST_NOTIFICATIONS || notify_rc=1
    granted=$(adb shell dumpsys package com.jingyu.client_flutter \
      | grep -F 'android.permission.POST_NOTIFICATIONS: granted=true' || true)
    if [ -z "$granted" ]; then
      echo "::error::POST_NOTIFICATIONS is not granted to com.jingyu.client_flutter"
      notify_rc=1
    fi
  fi
  if [ "$notify_rc" -eq 0 ]; then
    flutter test integration_test/notify_s1_smoke_test.dart \
      --reporter=expanded \
      --file-reporter="json:$REPORT_DIR/notify-s1.json" \
      --timeout=180s 2>&1 | tee "$REPORT_DIR/notify-s1.log"
    notify_test_rc="${PIPESTATUS[0]}"
    if [ "$notify_test_rc" -ne 0 ]; then notify_rc="$notify_test_rc"; fi
    if [ -f "$REPORT_DIR/notify-s1.json" ]; then
      write_counts "$REPORT_DIR/notify-s1.json" "$REPORT_DIR/notify-s1-summary.json" || notify_rc=1
    else
      echo "::error::notify_s1 batch produced no JSON report" >&2
      notify_rc=1
    fi
  fi
  if [ ! -f "$REPORT_DIR/notify-s1-summary.json" ]; then
    printf '{"executed":0,"passed":0,"skipped":0,"failed":0}\n' > "$REPORT_DIR/notify-s1-summary.json"
  fi
fi

# Aggregate counts (informational; exit code is decided below and stays fail-closed).
CORE_COUNTS="$(read_counts "$REPORT_DIR/core-summary.json")"
NOTIFY_COUNTS="$(read_counts "$REPORT_DIR/notify-s1-summary.json")"
CORE_COUNTS="$CORE_COUNTS" NOTIFY_COUNTS="$NOTIFY_COUNTS" CORE_RC="$core_rc" NOTIFY_RC="$notify_rc" \
  FRAMEWORK_OK="$framework_ok" python3 - "$REPORT_DIR/nightly-summary.json" <<'PY'
import json, os, sys
def parse(raw):
    try:
        v = json.loads(raw)
        return {k: int(v.get(k, 0)) for k in ("executed", "passed", "skipped", "failed")}
    except Exception:
        return {"executed": 0, "passed": 0, "skipped": 0, "failed": 0}
payload = {
    "frameworkReady": os.environ["FRAMEWORK_OK"] == "1",
    "core": parse(os.environ["CORE_COUNTS"]),
    "notifyS1": parse(os.environ["NOTIFY_COUNTS"]),
    "coreExitCode": int(os.environ["CORE_RC"]),
    "notifyS1ExitCode": int(os.environ["NOTIFY_RC"]),
}
core = payload["core"]
notify = payload["notifyS1"]
payload["passed"] = payload["coreExitCode"] == 0 and payload["notifyS1ExitCode"] == 0 and (
    core["executed"] > 0 and core["failed"] == 0 and notify["executed"] > 0 and notify["failed"] == 0
)
with open(sys.argv[1], "w", encoding="utf-8") as handle:
    json.dump(payload, handle, indent=2)
    handle.write("\n")
print(json.dumps(payload))
PY

if [ "$framework_ok" -ne 1 ] || [ "$core_rc" -ne 0 ] || [ "$notify_rc" -ne 0 ]; then
  exit 1
fi
exit 0
