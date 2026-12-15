import json
import tempfile
import unittest
import zipfile
from pathlib import Path

import check_release_apk_licenses as checker


FLUTTER_REQUIRED = [
    "assets/flutter_assets/assets/licenses/llama_runtime.txt",
    "assets/flutter_assets/assets/licenses/qwen2.5.txt",
]
VIEWER_REQUIRED = [
    "assets/live2d/viewer/vrm/vendor/LICENSE-three.txt",
    "assets/live2d/viewer/vrm/vendor/LICENSE-three-vrm.txt",
]
ALL_REQUIRED = FLUTTER_REQUIRED + VIEWER_REQUIRED


class ReleaseApkLicensesTest(unittest.TestCase):
    def check_entries(
        self, entries: list[str], name: str = "app-release.apk"
    ) -> dict:
        with tempfile.TemporaryDirectory() as tmp:
            apk = Path(tmp) / name
            with zipfile.ZipFile(apk, "w") as archive:
                for entry in entries:
                    archive.writestr(entry, "synthetic test fixture")
            return checker.check_apk(str(apk))

    def test_actual_required_license_paths_satisfy_release_gate(self):
        result = self.check_entries(ALL_REQUIRED)

        self.assertTrue(result["ok"], result)
        self.assertEqual(result["missingRequired"], [])

    def test_missing_flutter_packaged_license_still_fails(self):
        result = self.check_entries([FLUTTER_REQUIRED[0], *VIEWER_REQUIRED])

        self.assertFalse(result["ok"])
        self.assertEqual(
            result["missingRequired"],
            ["assets/licenses/qwen2.5.txt"],
        )

    def test_viewer_license_is_required_and_purism_license_is_reported(self):
        purism = "assets/live2d/viewer/runtime/purismcore/LICENSE"
        result = self.check_entries(
            [*FLUTTER_REQUIRED, VIEWER_REQUIRED[0], purism]
        )

        self.assertFalse(result["ok"])
        self.assertEqual(result["missingRequired"], [VIEWER_REQUIRED[1]])
        self.assertEqual(result["licensesFound"], [VIEWER_REQUIRED[0], purism])

    def test_unrelated_suffix_does_not_satisfy_required_entries(self):
        result = self.check_entries(
            [f"backup/{entry}" for entry in ALL_REQUIRED]
        )

        self.assertFalse(result["ok"])
        self.assertEqual(
            result["missingRequired"],
            [
                "assets/licenses/llama_runtime.txt",
                "assets/licenses/qwen2.5.txt",
                *VIEWER_REQUIRED,
            ],
        )

    def test_flutter_wrapper_does_not_mask_native_viewer_license_paths(self):
        result = self.check_entries(
            [
                *FLUTTER_REQUIRED,
                *[f"assets/flutter_assets/{entry}" for entry in VIEWER_REQUIRED],
                "assets/flutter_assets/assets/live2d/viewer/runtime/purismcore/LICENSE",
            ]
        )

        self.assertFalse(result["ok"])
        self.assertEqual(result["missingRequired"], VIEWER_REQUIRED)
        self.assertEqual(result["licensesFound"], [])

    def test_aab_applies_license_rules_under_base_module(self):
        result = self.check_entries(
            [f"base/{entry}" for entry in ALL_REQUIRED], "app-release.aab"
        )

        self.assertTrue(result["ok"], result)
        self.assertEqual(result["kind"], "aab")
        self.assertEqual(result["file"], "app-release.aab")
        self.assertEqual(result["missingRequired"], [])
        self.assertEqual(
            result["licensesFound"],
            [
                "assets/live2d/viewer/vrm/vendor/LICENSE-three.txt",
                "assets/live2d/viewer/vrm/vendor/LICENSE-three-vrm.txt",
            ],
        )

    def test_aab_resources_outside_base_do_not_satisfy_the_gate(self):
        result = self.check_entries(ALL_REQUIRED, "app-release.aab")

        self.assertFalse(result["ok"])
        self.assertEqual(
            result["missingRequired"],
            [
                "assets/licenses/llama_runtime.txt",
                "assets/licenses/qwen2.5.txt",
                *VIEWER_REQUIRED,
            ],
        )

    def test_aab_missing_resource_fails_independently_of_apks(self):
        aab_entries = [f"base/{entry}" for entry in ALL_REQUIRED[:-1]]
        result = self.check_entries(aab_entries, "app-release.aab")

        self.assertFalse(result["ok"])
        self.assertEqual(result["missingRequired"], [VIEWER_REQUIRED[-1]])

    def test_aab_forbidden_model_fails(self):
        forbidden = "base/assets/flutter_assets/assets/models/private.moc3"
        result = self.check_entries(
            [f"base/{entry}" for entry in ALL_REQUIRED] + [forbidden],
            "app-release.aab",
        )

        self.assertFalse(result["ok"])
        self.assertEqual(result["forbidden"], [forbidden])

    def test_directory_scan_reports_both_apk_and_aab(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            with zipfile.ZipFile(root / "app-release.apk", "w") as archive:
                for entry in ALL_REQUIRED:
                    archive.writestr(entry, "synthetic test fixture")
            with zipfile.ZipFile(root / "app-release.aab", "w") as archive:
                for entry in ALL_REQUIRED:
                    archive.writestr(f"base/{entry}", "synthetic test fixture")
            report = root / "apk-licenses.json"

            self.assertEqual(
                checker.main([str(root), "--report", str(report)]), 0
            )
            summary = json.loads(report.read_text(encoding="utf-8"))
            self.assertEqual(
                {item["file"] for item in summary["artifacts"]},
                {"app-release.apk", "app-release.aab"},
            )
            self.assertTrue(all(item["ok"] for item in summary["artifacts"]))

    def test_forbidden_model_in_flutter_assets_still_fails(self):
        forbidden = "assets/flutter_assets/assets/models/private.moc3"
        result = self.check_entries([*ALL_REQUIRED, forbidden])

        self.assertFalse(result["ok"])
        self.assertEqual(result["forbidden"], [forbidden])


if __name__ == "__main__":
    unittest.main()
