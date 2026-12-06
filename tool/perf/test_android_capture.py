import json
import os
import subprocess
import tempfile
import unittest
from pathlib import Path


SCRIPT = Path(__file__).with_name("android_capture.ps1")
FAKE_ADB_PAYLOAD = "adb-原始输出-测试"
FAKE_ADB = r"""@echo off
if "%~1"=="get-state" (
  echo device
  exit /b 0
)
echo Total frames rendered: 1
echo Janky frames: 0 (0.00%%)
echo 50th percentile: 8ms
echo 90th percentile: 9ms
echo 95th percentile: 10ms
echo 99th percentile: 11ms
echo TOTAL PSS: 123 TOTAL RSS: 456 TOTAL SWAP PSS: 0
exit /b 0
"""


@unittest.skipUnless(os.name == "nt", "uses the Windows PowerShell 5.1 capture host")
class AndroidCaptureTest(unittest.TestCase):
    def test_non_ascii_adb_output_survives_windows_codepage_decoding(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            fake_python = root / "fake-adb.py"
            fake_python.write_text(
                "import sys\n"
                "sys.stdout.reconfigure(encoding='utf-8')\n"
                "if len(sys.argv) > 1 and sys.argv[1] == 'get-state':\n"
                "    print('device')\n"
                "else:\n"
                f"    print({FAKE_ADB_PAYLOAD!r})\n",
                encoding="utf-8",
            )
            adb = root / "adb.cmd"
            adb.write_text(
                f'@echo off\npython "{fake_python}" %*\n',
                encoding="ascii",
            )
            output = root / "captures"
            wrapper = root / "run-cp1252.ps1"
            wrapper.write_text(
                "[Console]::OutputEncoding = [Text.Encoding]::GetEncoding(1252)\n"
                "& chcp.com 1252 | Out-Null\n"
                f"& '{SCRIPT}' -Scenario other -DurationSeconds 1 "
                f"-Commit {'a' * 40} -OutRoot '{output}' -Adb '{adb}'\n"
                "exit $LASTEXITCODE\n",
                encoding="ascii",
            )
            command = [
                "powershell.exe",
                "-NoLogo",
                "-NoProfile",
                "-ExecutionPolicy",
                "Bypass",
                "-File",
                str(wrapper),
            ]

            result = subprocess.run(command, text=True, capture_output=True, check=False, timeout=30)

            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            captures = list(output.iterdir())
            self.assertEqual(len(captures), 1)
            capture = captures[0]
            for name in ["device.txt", "webview.txt", "crash.txt"]:
                content = (capture / name).read_text(encoding="utf-8-sig")
                self.assertIn(FAKE_ADB_PAYLOAD, content, name)

    def test_fake_adb_capture_writes_raw_evidence_and_descriptive_report(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            adb = root / "adb.cmd"
            adb.write_text(FAKE_ADB, encoding="ascii")
            output = root / "captures"
            command = [
                "powershell.exe",
                "-NoLogo",
                "-NoProfile",
                "-ExecutionPolicy",
                "Bypass",
                "-File",
                str(SCRIPT),
                "-Scenario",
                "other",
                "-DurationSeconds",
                "1",
                "-Commit",
                "a" * 40,
                "-OutRoot",
                str(output),
                "-Adb",
                str(adb),
            ]

            result = subprocess.run(command, text=True, capture_output=True, check=False, timeout=30)

            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertTrue(output.is_dir(), "capture script did not create its output root")
            captures = list(output.iterdir())
            self.assertEqual(len(captures), 1)
            capture = captures[0]
            for name in [
                "device.txt",
                "webview.txt",
                "gfx-framestats.txt",
                "gfxinfo.txt",
                "meminfo.txt",
                "crash.txt",
                "capture.json",
                "result.json",
                "summary.md",
            ]:
                self.assertTrue((capture / name).is_file(), name)
            metadata = json.loads((capture / "capture.json").read_text(encoding="utf-8-sig"))
            self.assertEqual(metadata["commit"], "a" * 40)
            self.assertGreaterEqual(metadata["durationSeconds"], 1)
            self.assertIsNone(metadata["apkSha256"])
            data = json.loads((capture / "result.json").read_text(encoding="utf-8"))
            self.assertEqual(data["status"], "CHECK")
            self.assertEqual(data["flutter"]["totalFrames"], 1)
            self.assertEqual(data["memory"], {"totalPssKb": 123, "totalRssKb": 456})
            self.assertIsNone(data["web"])


if __name__ == "__main__":
    unittest.main()
