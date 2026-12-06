import hashlib
import json
import subprocess
import sys
import tempfile
import unittest
import zipfile
from pathlib import Path


SCRIPT = Path(__file__).with_name("apk_size.py")


def run_tool(apk: Path, output: Path):
    return subprocess.run(
        [sys.executable, str(SCRIPT), str(apk), "--out-dir", str(output)],
        text=True,
        capture_output=True,
        check=False,
    )


class ApkSizeTest(unittest.TestCase):
    def make_apk(self, root: Path):
        apk = root / "app-release.apk"
        entries = {
            "lib/arm64-v8a/libflutter.so": b"a" * 1000,
            "lib/arm64-v8a/libapp.so": b"b" * 500,
            "lib/armeabi-v7a/libflutter.so": b"c" * 700,
            "assets/flutter_assets/NOTICES.Z": b"licenses" * 20,
            "assets/flutter_assets/live2d/viewer/vrm/default.glb": b"d" * 300,
            "assets/flutter_assets/fonts/MaterialIcons.otf": b"e" * 200,
            "classes.dex": b"f" * 400,
            "classes2.dex": b"g" * 100,
            "resources.arsc": b"h" * 250,
            "res/xml/config.xml": b"<xml/>",
            "META-INF/MANIFEST.MF": b"Manifest-Version: 1.0\n",
        }
        with zipfile.ZipFile(apk, "w", zipfile.ZIP_DEFLATED) as archive:
            for name, data in entries.items():
                archive.writestr(name, data)
        return apk, entries

    def test_groups_apk_contents_and_writes_reproducible_reports(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            apk, entries = self.make_apk(root)
            output = root / "report"

            result = run_tool(apk, output)

            self.assertEqual(result.returncode, 0, result.stderr)
            data = json.loads((output / "result.json").read_text(encoding="utf-8"))
            self.assertEqual(data["schemaVersion"], 1)
            self.assertEqual(data["apk"], "app-release.apk")
            self.assertEqual(data["status"], "CHECK")
            self.assertIsNone(data["budget"])
            self.assertEqual(
                data["sha256"], hashlib.sha256(apk.read_bytes()).hexdigest()
            )
            self.assertEqual(
                data["total"]["uncompressedBytes"],
                sum(len(value) for value in entries.values()),
            )
            groups = {row["group"]: row for row in data["groups"]}
            self.assertEqual(groups["native/arm64-v8a"]["entries"], 2)
            self.assertEqual(groups["native/arm64-v8a"]["uncompressedBytes"], 1500)
            self.assertEqual(groups["native/armeabi-v7a"]["uncompressedBytes"], 700)
            self.assertEqual(groups["licenses"]["uncompressedBytes"], 160)
            self.assertEqual(groups["three-vrm"]["uncompressedBytes"], 300)
            self.assertEqual(groups["flutter-assets"]["uncompressedBytes"], 200)
            self.assertEqual(groups["dex"]["uncompressedBytes"], 500)
            self.assertEqual(groups["resources"]["uncompressedBytes"], 256)
            self.assertEqual(groups["other"]["uncompressedBytes"], 22)
            self.assertEqual(
                sum(row["compressedBytes"] for row in data["groups"]),
                data["total"]["compressedBytes"],
            )
            summary = (output / "summary.md").read_text(encoding="utf-8")
            self.assertIn("native/arm64-v8a", summary)
            self.assertIn("CHECK", summary)
            self.assertIn(data["sha256"], summary)

    def test_existing_report_is_never_overwritten(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            apk, _ = self.make_apk(root)
            output = root / "report"
            first = run_tool(apk, output)
            self.assertEqual(first.returncode, 0, first.stderr)
            old_json = (output / "result.json").read_bytes()
            old_summary = (output / "summary.md").read_bytes()
            (output / "result.json").write_text("original evidence", encoding="utf-8")
            original = (output / "result.json").read_bytes()

            result = run_tool(apk, output)

            self.assertNotEqual(result.returncode, 0)
            self.assertIn("refusing to overwrite", result.stderr)
            self.assertEqual((output / "result.json").read_bytes(), original)
            self.assertEqual((output / "summary.md").read_bytes(), old_summary)
            self.assertNotEqual((output / "result.json").read_bytes(), old_json)

    def test_invalid_apk_fails_without_report_files(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            apk = root / "broken.apk"
            apk.write_text("not a zip", encoding="utf-8")
            output = root / "report"

            result = run_tool(apk, output)

            self.assertNotEqual(result.returncode, 0)
            self.assertIn("valid ZIP/APK", result.stderr)
            self.assertFalse((output / "result.json").exists())
            self.assertFalse((output / "summary.md").exists())


if __name__ == "__main__":
    unittest.main()
