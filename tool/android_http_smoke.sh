#!/usr/bin/env bash
# Secret-gated Android HTTP smoke. Kept in one bash file so the emulator-runner
# cannot split a loop or `cd` into independent /bin/sh invocations.
set -euo pipefail
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
for name in JINGYU_SMOKE_HOST JINGYU_SMOKE_ACCOUNT JINGYU_SMOKE_PASSWORD; do
  if [ -z "${!name:-}" ]; then
    echo "::error::required repository secret is missing or empty: $name"
    exit 1
  fi
done

# shellcheck source=tool/android_emulator_readiness.sh
source "$ROOT_DIR/tool/android_emulator_readiness.sh"
wait_for_android_framework

cd "$ROOT_DIR/apps/client_flutter"
REPORT_DIR="$ROOT_DIR/.integration-reports/http-smoke"
mkdir -p "$REPORT_DIR"

# Clean persisted device state so the smoke starts from a fresh install:
# http_smoke_test.dart asserts runtime.allowInsecureHttp == false before opt-in and
# leaves it true at the end, so rerunning on a non-clean device fails line 72.
# `pm clear` also removes any leftover session from a previous attempt.
adb shell pm clear com.jingyu.client_flutter < /dev/null >/dev/null 2>&1 || true
flutter test integration_test/http_smoke_test.dart \
  --reporter=expanded \
  --file-reporter="json:$REPORT_DIR/http-smoke.json" \
  --timeout=180s \
  --dart-define="JINGYU_SMOKE_HOST=$JINGYU_SMOKE_HOST" \
  --dart-define="JINGYU_SMOKE_ACCOUNT=$JINGYU_SMOKE_ACCOUNT" \
  --dart-define="JINGYU_SMOKE_PASSWORD=$JINGYU_SMOKE_PASSWORD" \
  2>&1 | tee "$REPORT_DIR/http-smoke.log"
grep -Fq 'selfhost HTTP connects, refreshes and restores on Android' \
  "$REPORT_DIR/http-smoke.log"
grep -Fq 'All tests passed!' "$REPORT_DIR/http-smoke.log"
python3 "$ROOT_DIR/tool/summarize_flutter_test_json.py" \
  "$REPORT_DIR/http-smoke.json" | tee "$REPORT_DIR/http-smoke-summary.json"
