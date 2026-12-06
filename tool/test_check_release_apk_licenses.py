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
    def check_entries(self, entries: list[str]) -> dict:
        with tempfile.TemporaryDirectory() as tmp:
            apk = Path(tmp) / "app-release.apk"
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

    def test_forbidden_model_in_flutter_assets_still_fails(self):
        forbidden = "assets/flutter_assets/assets/models/private.moc3"
        result = self.check_entries([*ALL_REQUIRED, forbidden])

        self.assertFalse(result["ok"])
        self.assertEqual(result["forbidden"], [forbidden])


if __name__ == "__main__":
    unittest.main()
