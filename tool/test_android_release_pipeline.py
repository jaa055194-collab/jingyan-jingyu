"""Contract tests for the protected Android release pipeline."""

from pathlib import Path
import unittest


ROOT = Path(__file__).resolve().parents[1]
GRADLE = ROOT / "apps/client_flutter/android/app/build.gradle.kts"
WORKFLOW = ROOT / ".github/workflows/android-release.yml"


class AndroidReleasePipelineTest(unittest.TestCase):
    def test_release_pipeline_builds_and_uploads_a_signed_aab(self):
        """Builds, verifies, checksums and uploads the Play-compatible bundle."""
        workflow = WORKFLOW.read_text(encoding="utf-8")
        self.assertIn("flutter build appbundle --release", workflow)
        self.assertIn(":app:verifyReleaseBundleProvenance", workflow)
        self.assertIn(
            "apps/client_flutter/build/app/outputs/bundle/release/app-release.aab",
            workflow,
        )
        self.assertIn("app-release.aab app-*-release.apk", workflow)
        self.assertIn("AAB-PROVENANCE.txt", workflow)
        self.assertIn("signer-certificate-sha256=", workflow)
        self.assertIn(
            "apps/client_flutter/build/app/outputs/flutter-apk/app-release.aab",
            workflow,
        )

    def test_bundle_provenance_uses_jar_signature_verification(self):
        """Checks the AAB JAR signature against the protected release key."""
        gradle = GRADLE.read_text(encoding="utf-8")
        self.assertIn('tasks.register("verifyReleaseBundleProvenance")', gradle)
        self.assertIn('"-verify", aab.path', gradle)
        self.assertIn('"-printcert", "-jarfile"', gradle)
        self.assertIn("if (bundleDigest != storeDigest)", gradle)


if __name__ == "__main__":
    unittest.main()
