"""Static build-integration contract tests for the opt-in private DSH build."""
from __future__ import annotations

import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
GRADLE = ROOT / "apps/client_flutter/android/app/build.gradle.kts"
MANIFEST = ROOT / "apps/client_flutter/android/app/src/main/AndroidManifest.xml"
MAIN_ACTIVITY = (
    ROOT / "apps/client_flutter/android/app/src/main/kotlin/com/jingyu/client_flutter/MainActivity.kt"
)
PUBLIC_INTEGRATION = (
    ROOT
    / "apps/client_flutter/android/app/src/publicRuntime/kotlin/com/jingyu/client_flutter/official/OfficialRuntimeIntegration.kt"
)


class PrivateDshBuildContractTest(unittest.TestCase):
    def test_gradle_private_path_is_opt_in_and_fails_closed_on_inputs(self):
        gradle = GRADLE.read_text(encoding="utf-8")
        self.assertIn('System.getenv("JINGYU_PRIVATE_DSH")', gradle)
        self.assertIn("privateDshRuntimeDir", gradle)
        self.assertIn("privateDshGoHome", gradle)
        self.assertIn("privateDshAbi", gradle)
        self.assertIn("require(", gradle)
        self.assertIn('"JINGYU_DSH_RUNTIME_DIR"', gradle)
        self.assertIn('"JINGYU_DSH_GO_HOME"', gradle)
        self.assertIn('"JINGYU_DSH_ABI"', gradle)

    def test_private_path_packages_runtime_and_enables_extraction(self):
        gradle = GRADLE.read_text(encoding="utf-8")
        for marker in (
            "useLegacyPackaging = true",
            "noCompress += listOf(",
            "stagePrivateDshRuntimeSources",
            "src/privateDsh/kotlin",
            "generated/privateDshRuntimeSources/app/android/app/src/main/kotlin/io/github",
            "private-dsh-rules.pro",
            "jniLibs.srcDir",
            "assets.srcDir",
        ):
            self.assertIn(marker, gradle)
        manifest = MANIFEST.read_text(encoding="utf-8")
        self.assertIn('android:extractNativeLibs="${extractNativeLibs}"', manifest)
        self.assertIn('manifestPlaceholders["extractNativeLibs"]', gradle)

    def test_public_default_has_no_private_driver_and_keeps_placeholder_honest(self):
        self.assertTrue(PUBLIC_INTEGRATION.is_file(), "public source set needs a no-op integration class")
        text = PUBLIC_INTEGRATION.read_text(encoding="utf-8")
        self.assertIn("object OfficialRuntimeIntegration", text)
        self.assertIn("fun install(context: Context)", text)
        self.assertNotIn("installDriver", text)
        self.assertNotIn("PrivateDshRuntimeDriver", text)
        gradle = GRADLE.read_text(encoding="utf-8")
        self.assertIn("if (privateDsh)", gradle)

    def test_activity_installs_integration_before_runtime_channel_is_created(self):
        activity = MAIN_ACTIVITY.read_text(encoding="utf-8")
        self.assertIn("import com.jingyu.client_flutter.official.OfficialRuntimeIntegration", activity)
        install_at = activity.index("OfficialRuntimeIntegration.install(applicationContext)")
        channel_at = activity.index("officialRuntimeChannel = OfficialRuntimeChannel(")
        self.assertLess(install_at, channel_at)


if __name__ == "__main__":
    unittest.main()
