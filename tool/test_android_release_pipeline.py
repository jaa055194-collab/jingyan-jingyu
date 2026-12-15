"""Contract tests for the protected Android release pipeline."""

import hashlib
import json
import subprocess
import sys
import tempfile
import unittest
import zipfile
from pathlib import Path


ROOT = Path(__file__).resolve().parents[1]
GRADLE = ROOT / "apps/client_flutter/android/app/build.gradle.kts"
WORKFLOW = ROOT / ".github/workflows/android-release.yml"
CHECK_LICENSE = ROOT / "tool/check_release_apk_licenses.py"
VERIFY_ARTIFACTS = ROOT / "tool/verify_android_release_artifacts.py"
TARGET_PLATFORMS = "android-arm,android-arm64,android-x64"
SPLIT_ABIS = ("armeabi-v7a", "arm64-v8a", "x86_64")
APK_REQUIRED = (
    "assets/flutter_assets/assets/licenses/llama_runtime.txt",
    "assets/flutter_assets/assets/licenses/qwen2.5.txt",
    "assets/live2d/viewer/vrm/vendor/LICENSE-three.txt",
    "assets/live2d/viewer/vrm/vendor/LICENSE-three-vrm.txt",
)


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
        self.assertIn("tool/verify_android_release_artifacts.py", workflow)
        self.assertIn("AAB-PROVENANCE.txt", workflow)
        self.assertIn("signer-certificate-sha256=", workflow)
        self.assertIn(
            "apps/client_flutter/build/app/outputs/flutter-apk/app-release.aab",
            workflow,
        )
        self.assertIn(
            "RELEASE_TARGET_PLATFORMS: android-arm,android-arm64,android-x64",
            workflow,
        )
        self.assertIn(
            'flutter build appbundle --release --target-platform '
            '"$RELEASE_TARGET_PLATFORMS"',
            workflow,
        )
        self.assertIn(
            'flutter build apk --release --target-platform '
            '"$RELEASE_TARGET_PLATFORMS"',
            workflow,
        )
        self.assertIn(
            'flutter build apk --release --split-per-abi --target-platform '
            '"$RELEASE_TARGET_PLATFORMS"',
            workflow,
        )
        self.assertIn(
            '--target-platforms "$RELEASE_TARGET_PLATFORMS"', workflow
        )
        self.assertIn("./gradlew :app:verifyReleaseSigning", workflow)
        self.assertIn("./gradlew :app:verifyReleaseApkProvenance", workflow)
        self.assertIn('"$APKSIGNER" verify --print-certs "$APK"', workflow)
        self.assertIn("--include APK-PROVENANCE.txt", workflow)
        self.assertIn("--include AAB-PROVENANCE.txt", workflow)
        self.assertNotIn('test "$FOUND" -ge 1', workflow)

    def test_bundle_provenance_uses_jar_signature_verification(self):
        """Checks the AAB JAR signature against the protected release key."""
        gradle = GRADLE.read_text(encoding="utf-8")
        self.assertIn('tasks.register("verifyReleaseBundleProvenance")', gradle)
        self.assertIn('"-verify", aab.path', gradle)
        self.assertIn('"-printcert", "-jarfile"', gradle)
        self.assertIn("if (bundleDigest != storeDigest)", gradle)
        self.assertIn("CN=Android Debug", gradle)

    def test_bundle_gate_rejects_unsigned_entries_and_additional_signers(self):
        """Requires every signable entry and exactly one AAB signer."""
        gradle = GRADLE.read_text(encoding="utf-8")
        self.assertIn("JarFile(aab, true)", gradle)
        self.assertIn("if (signatureFiles.size != 1)", gradle)
        self.assertIn("entry.certificates.isNullOrEmpty()", gradle)
        self.assertIn("read(buffer)", gradle)


class AndroidReleaseOfflineGateTest(unittest.TestCase):
    def _write_zip(self, path: Path, entries: list[str]) -> None:
        with zipfile.ZipFile(path, "w") as archive:
            for entry in entries:
                archive.writestr(entry, "synthetic release fixture")

    def _make_release(
        self,
        root: Path,
        *,
        omit_abi: str | None = None,
        omit_aab_entry: str | None = None,
    ) -> None:
        for name in ["app-release.apk"] + [
            f"app-{abi}-release.apk" for abi in SPLIT_ABIS
        ]:
            if name == f"app-{omit_abi}-release.apk":
                continue
            self._write_zip(root / name, list(APK_REQUIRED))
        aab_entries = [f"base/{entry}" for entry in APK_REQUIRED]
        if omit_aab_entry is not None:
            aab_entries.remove(f"base/{omit_aab_entry}")
        self._write_zip(root / "app-release.aab", aab_entries)
        (root / "APK-PROVENANCE.txt").write_text(
            "synthetic apk signer verification record\n", encoding="utf-8"
        )
        (root / "AAB-PROVENANCE.txt").write_text(
            "synthetic aab signer verification record\n", encoding="utf-8"
        )

    def _run_gate(
        self, root: Path
    ) -> tuple[
        subprocess.CompletedProcess[str],
        subprocess.CompletedProcess[str] | None,
    ]:
        report = root / "apk-licenses.json"
        license_run = subprocess.run(
            [
                sys.executable,
                str(CHECK_LICENSE),
                str(root),
                "--report",
                str(report),
            ],
            cwd=ROOT,
            capture_output=True,
            text=True,
            encoding="utf-8",
        )
        if license_run.returncode != 0:
            return license_run, None
        verify_run = subprocess.run(
            [
                sys.executable,
                str(VERIFY_ARTIFACTS),
                str(root),
                "--target-platforms",
                TARGET_PLATFORMS,
                "--license-report",
                str(report),
                "--include",
                "APK-PROVENANCE.txt",
                "--include",
                "AAB-PROVENANCE.txt",
                "--checksums",
                str(root / "SHA256SUMS"),
            ],
            cwd=ROOT,
            capture_output=True,
            text=True,
            encoding="utf-8",
        )
        return license_run, verify_run

    def test_missing_target_abi_blocks_delivery(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            self._make_release(root, omit_abi="x86_64")

            license_run, verify_run = self._run_gate(root)

            self.assertEqual(license_run.returncode, 0, license_run.stderr)
            self.assertIsNotNone(verify_run)
            self.assertEqual(verify_run.returncode, 1, verify_run.stderr)
            self.assertIn("app-x86_64-release.apk", verify_run.stderr)
            self.assertFalse((root / "SHA256SUMS").exists())

    def test_aab_missing_resource_blocks_delivery(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            missing = "assets/live2d/viewer/vrm/vendor/LICENSE-three-vrm.txt"
            self._make_release(root, omit_aab_entry=missing)

            license_run, verify_run = self._run_gate(root)

            self.assertEqual(license_run.returncode, 1)
            self.assertIsNone(verify_run)
            report = json.loads(
                (root / "apk-licenses.json").read_text(encoding="utf-8")
            )
            self.assertEqual(report["status"], "fail")
            aab = next(
                item
                for item in report["artifacts"]
                if item["file"] == "app-release.aab"
            )
            self.assertEqual(aab["kind"], "aab")
            self.assertEqual(aab["missingRequired"], [missing])
            self.assertFalse((root / "SHA256SUMS").exists())

    def test_complete_release_set_enters_report_and_checksum_manifest(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            self._make_release(root)

            license_run, verify_run = self._run_gate(root)

            self.assertEqual(license_run.returncode, 0, license_run.stderr)
            self.assertIsNotNone(verify_run)
            self.assertEqual(verify_run.returncode, 0, verify_run.stderr)
            expected_artifacts = {
                "app-release.apk",
                "app-release.aab",
                *[f"app-{abi}-release.apk" for abi in SPLIT_ABIS],
            }
            report = json.loads(
                (root / "apk-licenses.json").read_text(encoding="utf-8")
            )
            self.assertEqual(report["status"], "ok")
            self.assertEqual(
                {item["file"] for item in report["artifacts"]},
                expected_artifacts,
            )
            self.assertTrue(all(item["ok"] for item in report["artifacts"]))
            self.assertTrue(
                any(item["kind"] == "aab" for item in report["artifacts"])
            )
            sums = {}
            for line in (root / "SHA256SUMS").read_text(encoding="utf-8").splitlines():
                digest, name = line.split("  ", 1)
                sums[name] = digest
            self.assertEqual(
                set(sums),
                expected_artifacts
                | {
                    "apk-licenses.json",
                    "APK-PROVENANCE.txt",
                    "AAB-PROVENANCE.txt",
                },
            )
            self.assertNotIn("SHA256SUMS", sums)
            for name in expected_artifacts:
                with self.subTest(name=name):
                    self.assertEqual(
                        sums[name],
                        hashlib.sha256((root / name).read_bytes()).hexdigest(),
                    )

    def test_extra_release_abi_blocks_delivery(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            self._make_release(root)
            self._write_zip(
                root / "app-riscv64-release.apk", list(APK_REQUIRED)
            )

            license_run, verify_run = self._run_gate(root)

            self.assertEqual(license_run.returncode, 0, license_run.stderr)
            self.assertIsNotNone(verify_run)
            self.assertEqual(verify_run.returncode, 1, verify_run.stderr)
            self.assertIn("app-riscv64-release.apk", verify_run.stderr)
            self.assertFalse((root / "SHA256SUMS").exists())


if __name__ == "__main__":
    unittest.main()
