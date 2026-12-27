#!/usr/bin/env bash
# Credential-free Android integration. Run from the emulator-runner's single
# script command; keeping the multiline logic in a file avoids /bin/sh line-wise
# execution and preserves the working directory, shell options and loop bodies.
set -euo pipefail
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR/apps/client_flutter"
REPORT_DIR="$ROOT_DIR/.integration-reports/nightly"
mkdir -p "$REPORT_DIR"

flutter test \
  integration_test/offline_daily_native_test.dart \
  integration_test/plugin_b2_android_test.dart \
  integration_test/plugin_page_android_test.dart \
  --timeout=180s \
  --reporter=expanded \
  --file-reporter="json:$REPORT_DIR/core.json" \
  2>&1 | tee "$REPORT_DIR/core.log"
python3 "$ROOT_DIR/tool/summarize_flutter_test_json.py" \
  "$REPORT_DIR/core.json" | tee "$REPORT_DIR/core-summary.json"

# Install the notification entrypoint once so the runtime permission can be
# granted before flutter test update-installs the same package.
flutter build apk --debug --target=integration_test/notify_s1_smoke_test.dart
adb install -r build/app/outputs/flutter-apk/app-debug.apk
adb shell pm grant com.jingyu.client_flutter android.permission.POST_NOTIFICATIONS
granted=$(adb shell dumpsys package com.jingyu.client_flutter \
  | grep -F 'android.permission.POST_NOTIFICATIONS: granted=true' || true)
if [ -z "$granted" ]; then
  echo "::error::POST_NOTIFICATIONS is not granted to com.jingyu.client_flutter"
  exit 1
fi
flutter test integration_test/notify_s1_smoke_test.dart \
  --reporter=expanded \
  --file-reporter="json:$REPORT_DIR/notify-s1.json" \
  --timeout=180s 2>&1 | tee "$REPORT_DIR/notify-s1.log"
grep -Fq 'S1 background notification appears and clears on open' \
  "$REPORT_DIR/notify-s1.log"
grep -Fq 'All tests passed!' "$REPORT_DIR/notify-s1.log"
python3 "$ROOT_DIR/tool/summarize_flutter_test_json.py" \
  "$REPORT_DIR/notify-s1.json" | tee "$REPORT_DIR/notify-s1-summary.json"
