"""Offline behavioral/contract tests for Android emulator integration scripts.

Runs the real bash scripts against mocked `adb`/`flutter` executables so we can
verify without an emulator that:
  - a dead/unavailable Android framework fails fast as an environment error and
    never reports app test cases,
  - a failing core WebView batch does not prevent notify_s1 from running and
    being counted, and still fails the overall script (fail-closed),
  - HTTP smoke runs its non-zero test when the framework is ready.

Skipped only if no bash interpreter is available (both `ci.yml` and
`tool/check.ps1` run where bash exists).
"""
import json
import os
import shutil
import stat
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
TOOLS = ROOT / "tool"
BASH = shutil.which("bash")

READY = "android_emulator_readiness.sh"
NIGHTLY = "android_nightly_integration.sh"
SMOKE = "android_http_smoke.sh"
SUMMARIZER = "summarize_flutter_test_json.py"

FLUTTER_MOCK = r"""#!/usr/bin/env bash
echo "flutter $*" >> "$MOCK_LOG"
report=""
for arg in "$@"; do
  case "$arg" in
    --file-reporter=json:*) report="${arg#--file-reporter=json:}" ;;
  esac
done
if [ "${1:-}" = "test" ] && [[ "$*" == *offline_daily* ]]; then
  mode="$(cat "$MOCK_STATE/core_mode")"
  if [ "$mode" = "fail" ]; then
    if [ -n "$report" ]; then
      printf '%s\n' '{"type":"testStart","test":{"id":1,"name":"webview case"}}' \
        '{"type":"testDone","testID":1,"result":"error","skipped":false}' > "$report"
    fi
    echo "Some tests failed."
    exit 1
  fi
fi
if [ "${1:-}" = "test" ]; then
  if [ -n "$report" ]; then
    printf '%s\n' '{"type":"testStart","test":{"id":1,"name":"case"}}' \
      '{"type":"testDone","testID":1,"result":"success","skipped":false}' > "$report"
  fi
  echo "selfhost HTTP connects, refreshes and restores on Android"
  echo "S1 background notification appears and clears on open"
  echo "All tests passed!"
  exit 0
fi
exit 0
"""

ADB_MOCK = r"""#!/usr/bin/env bash
echo "adb $*" >> "$MOCK_LOG"
args="$*"
case "$args" in
  "shell getprop sys.boot_completed")
    cat "$MOCK_STATE/boot_completed"
    ;;
  "shell pm path android")
    if [ "$(cat "$MOCK_STATE/pm_ok")" = "1" ]; then
      echo "package:/system/framework/framework-res.apk"
    else
      echo "Can't find service: package" >&2
      exit 20
    fi
    ;;
  "shell pm grant"*)
    exit 0
    ;;
  "shell dumpsys package"*)
    echo "android.permission.POST_NOTIFICATIONS: granted=true"
    ;;
  install*)
    exit 0
    ;;
esac
exit 0
"""

PYTHON3_SHIM = '#!/usr/bin/env bash\nexec "$REAL_PYTHON" "$@"\n'


def _write_exec(path: Path, content: str) -> None:
    path.write_text(content, encoding="utf-8", newline="\n")
    path.chmod(path.stat().st_mode | stat.S_IEXEC | stat.S_IXGRP | stat.S_IXOTH)


@unittest.skipIf(BASH is None, "bash not available")
class AndroidIntegrationScriptsTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.dir = Path(self.tmp.name)
        self.tool_dir = self.dir / "tool"
        self.tool_dir.mkdir()
        for name in (READY, NIGHTLY, SMOKE, SUMMARIZER):
            shutil.copy2(TOOLS / name, self.tool_dir / name)
        (self.dir / "apps" / "client_flutter").mkdir(parents=True)
        self.shim = self.dir / "shim"
        self.shim.mkdir()
        _write_exec(self.shim / "flutter", FLUTTER_MOCK)
        _write_exec(self.shim / "adb", ADB_MOCK)
        _write_exec(self.shim / "python3", PYTHON3_SHIM)
        self.state = self.dir / "state"
        self.state.mkdir()
        (self.state / "core_mode").write_text("pass", encoding="utf-8")
        (self.state / "pm_ok").write_text("1", encoding="utf-8")
        (self.state / "boot_completed").write_text("1", encoding="utf-8")
        self.log = self.dir / "mock.log"
        self.log.write_text("", encoding="utf-8")

    def tearDown(self):
        self.tmp.cleanup()

    def _env(self, **extra):
        env = os.environ.copy()
        env.update(
            {
                "PATH": str(self.shim) + os.pathsep + env.get("PATH", ""),
                "MOCK_LOG": str(self.log).replace(os.sep, "/"),
                "MOCK_STATE": str(self.state).replace(os.sep, "/"),
                "REAL_PYTHON": Path(sys.executable).as_posix(),
                "JINGYU_FRAMEWORK_READY_TIMEOUT_SECONDS": "3",
                "JINGYU_FRAMEWORK_POLL_SECONDS": "1",
            }
        )
        env.update(extra)
        return env

    def _run_script(self, name, **extra_env):
        return subprocess.run(
            [BASH, str(self.tool_dir / name).replace(os.sep, "/")],
            cwd=str(self.dir),
            env=self._env(**extra_env),
            capture_output=True,
            text=True,
            encoding="utf-8",
            errors="replace",
            timeout=120,
        )

    def test_bash_syntax_valid(self):
        for name in (READY, NIGHTLY, SMOKE):
            proc = subprocess.run(
                [BASH, "-n", str(TOOLS / name).replace(os.sep, "/")],
                capture_output=True,
                text=True,
            )
            self.assertEqual(proc.returncode, 0, f"{name}: {proc.stderr}")

    def test_dead_framework_is_environment_failure_not_test_cases(self):
        (self.state / "boot_completed").write_text("0", encoding="utf-8")
        (self.state / "pm_ok").write_text("0", encoding="utf-8")
        result = self._run_script(NIGHTLY)
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        log_text = self.log.read_text(encoding="utf-8")
        self.assertNotIn("flutter test", log_text)
        self.assertIn("environment failure", result.stdout + result.stderr)
        summary = json.loads(
            (
                self.dir / ".integration-reports/nightly/nightly-summary.json"
            ).read_text(encoding="utf-8")
        )
        self.assertFalse(summary["frameworkReady"])
        self.assertFalse(summary["passed"])
        self.assertEqual(summary["core"]["executed"], 0)
        self.assertEqual(summary["notifyS1"]["executed"], 0)

    def test_failed_core_batch_still_runs_notify_and_fails_closed(self):
        (self.state / "core_mode").write_text("fail", encoding="utf-8")
        result = self._run_script(NIGHTLY)
        self.assertNotEqual(result.returncode, 0, result.stdout + result.stderr)
        report_dir = self.dir / ".integration-reports/nightly"
        summary = json.loads((report_dir / "nightly-summary.json").read_text(encoding="utf-8"))
        self.assertTrue(summary["frameworkReady"])
        self.assertFalse(summary["passed"])
        self.assertEqual(summary["core"]["executed"], 1)
        self.assertEqual(summary["core"]["failed"], 1)
        # notify_s1 must actually have run and passed with non-zero cases.
        self.assertEqual(summary["notifyS1"], {"executed": 1, "passed": 1, "skipped": 0, "failed": 0})
        self.assertEqual(summary["notifyS1ExitCode"], 0)
        self.assertTrue((report_dir / "notify-s1-summary.json").exists())

    def test_all_passing_batches_return_zero(self):
        result = self._run_script(NIGHTLY)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        summary = json.loads(
            (self.dir / ".integration-reports/nightly/nightly-summary.json").read_text(encoding="utf-8")
        )
        self.assertTrue(summary["passed"])

    def test_http_smoke_runs_nonzero_test_when_framework_ready(self):
        env = {
            "JINGYU_SMOKE_HOST": "http://127.0.0.1:8787",
            "JINGYU_SMOKE_ACCOUNT": "acct",
            "JINGYU_SMOKE_PASSWORD": "pw",
        }
        result = self._run_script(SMOKE, **env)
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        log_text = self.log.read_text(encoding="utf-8")
        self.assertIn("integration_test/http_smoke_test.dart", log_text)

    def test_http_smoke_fails_fast_on_missing_secrets_before_flutter(self):
        result = self._run_script(SMOKE)
        self.assertNotEqual(result.returncode, 0)
        self.assertNotIn("flutter test", self.log.read_text(encoding="utf-8"))

    def test_summarizer_summary_only_does_not_enforce_gate(self):
        report = self.dir / "failed.json"
        report.write_text(
            '{"type":"testStart","test":{"id":1,"name":"x"}}\n'
            '{"type":"testDone","testID":1,"result":"error","skipped":false}\n',
            encoding="utf-8",
        )
        normal = subprocess.run(
            [sys.executable, str(self.tool_dir / SUMMARIZER), str(report)],
            capture_output=True, text=True,
        )
        self.assertEqual(normal.returncode, 2)
        relaxed = subprocess.run(
            [sys.executable, str(self.tool_dir / SUMMARIZER), "--summary-only", str(report)],
            capture_output=True, text=True,
        )
        self.assertEqual(relaxed.returncode, 0)
        self.assertEqual(json.loads(relaxed.stdout)["failed"], 1)


if __name__ == "__main__":
    unittest.main()
