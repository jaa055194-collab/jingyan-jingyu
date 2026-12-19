import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path


SCRIPT = Path(__file__).with_name("parse_android_perf.py")
COMMIT = "a" * 40
APK_SHA256 = "b" * 64

GFXINFO = """Applications Graphics Acceleration Info:
** Graphics info for pid 123 [com.jingyu.client_flutter] **
Total frames rendered: 120
Janky frames: 3 (2.50%)
50th percentile: 8ms
90th percentile: 16ms
95th percentile: 24ms
99th percentile: 40ms
"""
MEMINFO = """Applications Memory Usage (in Kilobytes):
TOTAL PSS: 341603 TOTAL RSS: 480420 TOTAL SWAP PSS: 224
"""


def write_capture(
    root: Path,
    *,
    scenario="street-8",
    encoding="utf-8",
    gfxinfo=GFXINFO,
    meminfo=MEMINFO,
    metadata=None,
):
    root.mkdir(parents=True, exist_ok=True)
    (root / "gfxinfo.txt").write_text(gfxinfo, encoding=encoding)
    (root / "meminfo.txt").write_text(meminfo, encoding=encoding)
    data = {
        "schemaVersion": 1,
        "commit": COMMIT,
        "apkSha256": APK_SHA256,
        "scenario": scenario,
        "durationSeconds": 60,
        "device": "test-device",
        "webView": "test-webview",
    }
    if metadata:
        data.update(metadata)
    (root / "capture.json").write_text(json.dumps(data), encoding="utf-8")


def run_parser(root: Path):
    return subprocess.run(
        [sys.executable, str(SCRIPT), str(root)],
        text=True,
        capture_output=True,
        check=False,
    )


def framestats(intervals):
    lines = ["---PROFILEDATA---", "Flags,IntendedVsync,FrameCompleted,"]
    completed = 1_000_000_000
    lines.append(f"0,900000000,{completed},")
    for interval in intervals:
        completed += interval
        lines.append(f"0,900000000,{completed},")
    lines.append("---PROFILEDATA---")
    return "\n".join(lines)


class ParseAndroidPerfTest(unittest.TestCase):
    def test_wall_clock_3d_metrics_and_reports(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            write_capture(root)
            (root / "gfx-framestats.txt").write_text(
                framestats([16_000_000] * 60), encoding="utf-8"
            )
            (root / "web_stats.json").write_text(
                json.dumps(
                    {
                        "samples": [
                            {
                                "frames": 1200,
                                "durationMs": 20000,
                                "mode": "running",
                                "shown": 8,
                                "culled": 0,
                            }
                        ]
                        * 3
                    }
                ),
                encoding="utf-8",
            )

            result = run_parser(root)

            self.assertEqual(result.returncode, 0, result.stderr)
            data = json.loads((root / "result.json").read_text(encoding="utf-8"))
            self.assertEqual(data["schemaVersion"], 1)
            self.assertEqual(data["capture"]["commit"], COMMIT)
            self.assertEqual(data["capture"]["apkSha256"], APK_SHA256)
            self.assertEqual(data["flutter"]["totalFrames"], 120)
            self.assertEqual(data["flutter"]["jankyFrames"], 3)
            self.assertEqual(data["flutter"]["percentilesMs"]["p95"], 24)
            self.assertEqual(data["flutter"]["frameIntervalsMs"]["samples"], 60)
            self.assertEqual(data["flutter"]["frameIntervalsMs"]["p50"], 16)
            self.assertEqual(data["memory"], {"totalPssKb": 341603, "totalRssKb": 480420})
            self.assertEqual(data["web"]["frames"], 3600)
            self.assertEqual(data["web"]["durationMs"], 60000)
            self.assertEqual(data["web"]["fps"], 60)
            self.assertEqual(data["targets"]["3d30fps"]["status"], "PASS")
            # One 60-second run is not the required three-run acceptance matrix.
            self.assertEqual(data["status"], "CHECK")
            summary = (root / "summary.md").read_text(encoding="utf-8")
            self.assertIn("60.00", summary)
            self.assertIn("PASS", summary)
            self.assertIn(COMMIT, summary)

    def test_idle_web_windows_are_excluded_and_missing_samples_are_unknown(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            write_capture(root)
            (root / "web_stats.json").write_text(
                json.dumps(
                    {"samples": [{"frames": 0, "durationMs": 60000, "mode": "idle"}]}
                ),
                encoding="utf-8",
            )

            result = run_parser(root)

            self.assertEqual(result.returncode, 0, result.stderr)
            data = json.loads((root / "result.json").read_text(encoding="utf-8"))
            self.assertIsNone(data["web"]["fps"])
            self.assertIsNone(data["flutter"]["frameIntervalsMs"])
            self.assertEqual(data["targets"]["3d30fps"]["status"], "CHECK")
            self.assertEqual(data["status"], "CHECK")

    def test_low_webview_fps_is_a_real_failure(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            write_capture(root)
            (root / "web_stats.json").write_text(
                json.dumps(
                    {
                        "samples": [
                            {"frames": 1500, "durationMs": 60000, "mode": "running"}
                        ]
                    }
                ),
                encoding="utf-8",
            )

            result = run_parser(root)

            self.assertEqual(result.returncode, 1, result.stderr)
            data = json.loads((root / "result.json").read_text(encoding="utf-8"))
            self.assertEqual(data["web"]["fps"], 25)
            self.assertEqual(data["targets"]["3d30fps"]["status"], "FAIL")
            self.assertEqual(data["status"], "FAIL")

    def test_w6_thirty_fps_boundary_uses_raw_frames_not_rounded_fps(self):
        # R3/W6 boundary fixture: 60,000 ms of active window with 1,799 frames is
        # 29.983 fps (FAIL) even though a one-decimal display would show 30.0;
        # 1,800 frames is exactly 30 fps (PASS).
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            write_capture(root)
            (root / "web_stats.json").write_text(
                json.dumps(
                    {
                        "samples": [
                            {"frames": 1799, "durationMs": 60000, "mode": "running"}
                        ]
                    }
                ),
                encoding="utf-8",
            )

            result = run_parser(root)

            self.assertEqual(result.returncode, 1, result.stderr)
            data = json.loads((root / "result.json").read_text(encoding="utf-8"))
            self.assertAlmostEqual(data["web"]["fps"], 1799 / 60, places=3)
            self.assertEqual(data["web"]["frames"], 1799)
            self.assertEqual(data["web"]["durationMs"], 60000)
            self.assertEqual(data["targets"]["3d30fps"]["status"], "FAIL")
            self.assertEqual(data["status"], "FAIL")

            (root / "web_stats.json").write_text(
                json.dumps(
                    {
                        "samples": [
                            {"frames": 1800, "durationMs": 60000, "mode": "running"}
                        ]
                    }
                ),
                encoding="utf-8",
            )

            result = run_parser(root)

            self.assertEqual(result.returncode, 0, result.stderr)
            data = json.loads((root / "result.json").read_text(encoding="utf-8"))
            self.assertEqual(data["web"]["fps"], 30)
            self.assertEqual(data["targets"]["3d30fps"]["status"], "PASS")
            self.assertEqual(data["status"], "CHECK")

    def test_utf16_logs_and_missing_optional_metrics_stay_descriptive(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            write_capture(root, scenario="other", encoding="utf-16")

            result = run_parser(root)

            self.assertEqual(result.returncode, 0, result.stderr)
            data = json.loads((root / "result.json").read_text(encoding="utf-8"))
            self.assertEqual(data["flutter"]["totalFrames"], 120)
            self.assertEqual(data["memory"]["totalPssKb"], 341603)
            self.assertIsNone(data["web"])
            self.assertEqual(data["status"], "CHECK")

    def test_cold_start_requires_thirty_samples_and_three_second_target(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            write_capture(
                root,
                scenario="cold-start",
                metadata={"coldStartSeconds": [2.0] * 29},
            )
            result = run_parser(root)
            self.assertEqual(result.returncode, 0, result.stderr)
            data = json.loads((root / "result.json").read_text(encoding="utf-8"))
            self.assertEqual(data["targets"]["coldStart3s"]["status"], "CHECK")

            metadata = json.loads((root / "capture.json").read_text(encoding="utf-8"))
            metadata["coldStartSeconds"] = [2.0] * 29 + [3.01]
            (root / "capture.json").write_text(json.dumps(metadata), encoding="utf-8")
            result = run_parser(root)
            self.assertEqual(result.returncode, 1, result.stderr)
            data = json.loads((root / "result.json").read_text(encoding="utf-8"))
            self.assertEqual(data["targets"]["coldStart3s"]["status"], "FAIL")
            self.assertEqual(data["targets"]["coldStart3s"]["samples"], 30)

    def test_active_web_duration_cannot_exceed_capture_wall_time(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            write_capture(root, metadata={"durationSeconds": 1})
            (root / "web_stats.json").write_text(
                json.dumps(
                    {
                        "samples": [
                            {"frames": 1800, "durationMs": 60000, "mode": "running"}
                        ]
                    }
                ),
                encoding="utf-8",
            )

            result = run_parser(root)

            self.assertEqual(result.returncode, 2)
            self.assertIn("exceeds capture wall duration", result.stderr)
            self.assertFalse((root / "result.json").exists())

    def test_framestats_aggregates_all_profile_sections_without_crossing_them(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            write_capture(root)
            first = framestats([16_000_000])
            second = framestats([33_000_000])
            (root / "gfx-framestats.txt").write_text(
                first + "\n" + second, encoding="utf-8"
            )

            result = run_parser(root)

            self.assertEqual(result.returncode, 0, result.stderr)
            data = json.loads((root / "result.json").read_text(encoding="utf-8"))
            intervals = data["flutter"]["frameIntervalsMs"]
            self.assertEqual(intervals["samples"], 2)
            self.assertEqual(intervals["profileSections"], 2)
            self.assertEqual(intervals["p50"], 16)
            self.assertEqual(intervals["p95"], 33)

    def test_legacy_fps_only_web_samples_stay_descriptive(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            write_capture(root)
            (root / "web_stats.json").write_text(
                json.dumps(
                    {
                        "samples": [
                            {"fps": 60.0, "mode": "running"},
                            {"fps": 10.0, "mode": "running"},
                        ]
                    }
                ),
                encoding="utf-8",
            )

            result = run_parser(root)

            self.assertEqual(result.returncode, 0, result.stderr)
            data = json.loads((root / "result.json").read_text(encoding="utf-8"))
            self.assertIsNone(data["web"]["fps"])
            self.assertEqual(data["web"]["legacyWindows"], 2)
            self.assertEqual(data["targets"]["3d30fps"]["status"], "CHECK")
            self.assertTrue(
                any("fps-only" in warning for warning in data["warnings"])
            )
            summary = (root / "summary.md").read_text(encoding="utf-8")
            self.assertIn("fps-only", summary)

    def test_top_level_legacy_fps_snapshot_stays_descriptive(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            write_capture(root)
            (root / "web_stats.json").write_text(
                json.dumps({"fps": 60.0, "mode": "running"}), encoding="utf-8"
            )

            result = run_parser(root)

            self.assertEqual(result.returncode, 0, result.stderr)
            data = json.loads((root / "result.json").read_text(encoding="utf-8"))
            self.assertIsNone(data["web"]["fps"])
            self.assertEqual(data["web"]["legacyWindows"], 1)
            self.assertEqual(data["targets"]["3d30fps"]["status"], "CHECK")
            self.assertTrue(
                any("fps-only" in warning for warning in data["warnings"])
            )

    def test_missing_required_log_fails_without_inventing_a_report(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            write_capture(root)
            (root / "meminfo.txt").unlink()

            result = run_parser(root)

            self.assertNotEqual(result.returncode, 0)
            self.assertIn("meminfo.txt", result.stderr)
            self.assertFalse((root / "result.json").exists())


if __name__ == "__main__":
    unittest.main()
