"""Contract tests for the unsigned Android release verification path.

Covers tool/verify_unsigned_release.py with synthetic APK/AAB fixtures and a fake
apksigner, plus static contract checks for the Gradle opt-in gate and the manual
workflow so the production A-05 path cannot be silently bypassed.
"""
import json
import hashlib
import subprocess
import sys
import tempfile
import unittest
import zipfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "tool"))

import verify_unsigned_release as vu  # noqa: E402

WORKFLOW = ROOT / ".github/workflows/android-release-unsigned.yml"
RELEASE_WORKFLOW = ROOT / ".github/workflows/android-release.yml"
GRADLE = ROOT / "apps/client_flutter/android/app/build.gradle.kts"
TARGET_PLATFORMS = ["android-arm,android-arm64,android-x64"]
ABIS = ("armeabi-v7a", "arm64-v8a", "x86_64")
APK_REQUIRED = (
    "assets/flutter_assets/assets/licenses/llama_runtime.txt",
    "assets/flutter_assets/assets/licenses/qwen2.5.txt",
    "assets/live2d/viewer/vrm/vendor/LICENSE-three.txt",
    "assets/live2d/viewer/vrm/vendor/LICENSE-three-vrm.txt",
)

FAKE_APKSIGNER = """
import pathlib
import sys
# Usage: fake_apksigner.py verify --print-certs <apk>
apk = pathlib.Path(sys.argv[-1])
data = apk.read_bytes()
if b"DEBUG_CERT" in data:
    print("Signer #1 certificate DN: CN=Android Debug,O=Google")
    sys.exit(1)
if b"SIGNED_CERT" in data:
    print("Signer #1 certificate DN: CN=Release,O=Example")
    print("Signer #1 certificate SHA-256 digest: " + "a" * 64)
    sys.exit(0)
print(apk.name + " does not verify: no signature")
sys.exit(1)
"""


class VerifyUnsignedReleaseTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)
        self.apk_dir = self.root / "flutter-apk"
        self.apk_dir.mkdir()
        self.fake_apksigner = self.root / "fake_apksigner.py"
        self.fake_apksigner.write_text(FAKE_APKSIGNER, encoding="utf-8")

    def tearDown(self):
        self.tmp.cleanup()

    def _write_zip(self, path: Path, entries, extra=b""):
        with zipfile.ZipFile(path, "w") as archive:
            for entry in entries:
                archive.writestr(entry, "synthetic license")
        if extra:
            with path.open("ab") as handle:
                handle.write(extra)

    def _make_outputs(self, *, omit_abi=None, extra_abi=None, corrupt_entry=None):
        apks = ["app-release.apk"] + [
            f"app-{abi}-release.apk" for abi in ABIS if abi != omit_abi
        ]
        if extra_abi:
            apks.append(f"app-{extra_abi}-release.apk")
        for name in apks:
            entries = list(APK_REQUIRED)
            if corrupt_entry and name == "app-release.apk":
                entries.append(corrupt_entry)
            self._write_zip(self.apk_dir / name, entries)
        aab = self.root / "app-release.aab"
        self._write_zip(aab, [f"base/{e}" for e in APK_REQUIRED])
        return aab

    def _run(self, aab, out_name="out", apksigner=None):
        out = self.root / out_name
        result = subprocess.run(
            [
                sys.executable,
                str(ROOT / "tool/verify_unsigned_release.py"),
                "--apk-dir",
                str(self.apk_dir),
                "--bundle",
                str(aab),
                "--output-dir",
                str(out),
                "--target-platforms",
                *TARGET_PLATFORMS,
                "--apksigner",
                str(apksigner or self.fake_apksigner),
                "--commit",
                "deadbeef",
                "--run-id",
                "12345",
            ],
            capture_output=True,
            text=True,
            encoding="utf-8",
        )
        return result, out

    def test_complete_unsigned_set_passes_with_hashes_and_non_distributable_mark(self):
        aab = self._make_outputs()
        result, out = self._run(aab)
        self.assertEqual(result.returncode, 0, result.stderr)
        payload = json.loads(result.stdout)
        self.assertTrue(payload["unsigned"])
        self.assertFalse(payload["distributable"])
        self.assertEqual(
            set(payload["artifacts"]),
            {
                "app-release.apk",
                "app-release.aab",
                *[f"app-{abi}-release.apk" for abi in ABIS],
            },
        )
        sums = {}
        for line in (out / "SHA256SUMS").read_text(encoding="utf-8").splitlines():
            digest, name = line.split("  ", 1)
            sums[name] = digest
        self.assertIn("UNSIGNED-RELEASE-PROVENANCE.json", sums)
        self.assertIn("UNSIGNED-RELEASE-NOTICE.txt", sums)
        self.assertIn("apk-licenses.json", sums)
        self.assertNotIn("SHA256SUMS", sums)
        for name in payload["artifacts"]:
            self.assertEqual(
                sums[name],
                hashlib.sha256((out / name).read_bytes()).hexdigest(),
            )
        provenance = json.loads(
            (out / "UNSIGNED-RELEASE-PROVENANCE.json").read_text(encoding="utf-8")
        )
        self.assertFalse(provenance["distributable"])
        self.assertFalse(provenance["installable"])
        self.assertIsNone(provenance["signingConfig"])
        self.assertTrue(all(item["unsigned"] for item in provenance["artifacts"]))
        notice = (out / "UNSIGNED-RELEASE-NOTICE.txt").read_text(encoding="utf-8")
        self.assertIn("DO NOT DISTRIBUTE OR INSTALL", notice)

    def test_missing_abi_blocks_unsigned_delivery(self):
        aab = self._make_outputs(omit_abi="x86_64")
        result, out = self._run(aab)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("x86_64", result.stderr)
        self.assertFalse((out / "SHA256SUMS").exists())

    def test_unexpected_extra_abi_blocks_unsigned_delivery(self):
        aab = self._make_outputs(extra_abi="riscv64")
        result, out = self._run(aab)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("riscv64", result.stderr)
        self.assertFalse((out / "SHA256SUMS").exists())

    def test_forbidden_model_bytes_fail_license_gate(self):
        aab = self._make_outputs(corrupt_entry="assets/flutter_assets/model.moc3")
        result, out = self._run(aab)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("license/resource gate failed", result.stderr)
        self.assertFalse((out / "SHA256SUMS").exists())

    def test_signed_apk_is_rejected(self):
        aab = self._make_outputs()
        # Fake apksigner treats trailing SIGNED_CERT bytes as a real v2 signature.
        with (self.apk_dir / "app-release.apk").open("ab") as handle:
            handle.write(b"SIGNED_CERT")
        result, out = self._run(aab)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("APK is signed", result.stderr)
        self.assertFalse((out / "SHA256SUMS").exists())

    def test_debug_signed_apk_is_rejected(self):
        aab = self._make_outputs()
        with (self.apk_dir / "app-release.apk").open("ab") as handle:
            handle.write(b"DEBUG_CERT")
        result, out = self._run(aab)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Android Debug", result.stderr)
        self.assertFalse((out / "SHA256SUMS").exists())

    def test_apk_with_v1_signature_entries_is_rejected(self):
        aab = self._make_outputs()
        with zipfile.ZipFile(self.apk_dir / "app-release.apk", "a") as archive:
            archive.writestr("META-INF/RELEASE.SF", "sig")
        result, out = self._run(aab)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("v1 JAR signature", result.stderr)
        self.assertFalse((out / "SHA256SUMS").exists())

    def test_aab_with_signature_entries_is_rejected(self):
        aab = self._make_outputs()
        with zipfile.ZipFile(aab, "a") as archive:
            archive.writestr("META-INF/RELEASE.RSA", "sig")
        result, out = self._run(aab)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("JAR signature entries", result.stderr)
        self.assertFalse((out / "SHA256SUMS").exists())

    def test_output_dir_may_not_be_build_apk_dir(self):
        aab = self._make_outputs()
        result, _ = self._run(aab, out_name="flutter-apk")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("must not be or contain", result.stderr)


class UnsignedPipelineContractTest(unittest.TestCase):
    def test_gradle_unsigned_mode_is_opt_in_and_never_binds_signing_config(self):
        gradle = GRADLE.read_text(encoding="utf-8")
        self.assertIn('System.getenv("JINGYU_UNSIGNED_RELEASE")', gradle)
        self.assertIn("if (unsignedReleaseMode) {\n                signingConfig = null", gradle)
        self.assertIn(
            'if (name == "preReleaseBuild" && !unsignedReleaseMode) {',
            gradle,
        )
        self.assertIn("dependsOn(verifyReleaseSigning)", gradle)
        self.assertIn('tasks.register("verifyUnsignedRelease")', gradle)
        # Default (env absent) must still be closed: the gate stays wired.
        default_gate = gradle[gradle.index("val unsignedReleaseMode"):]
        self.assertIn('== "true"', default_gate)

    def test_signed_release_workflow_still_requires_protected_keystore(self):
        workflow = RELEASE_WORKFLOW.read_text(encoding="utf-8")
        self.assertIn("environment: production", workflow)
        self.assertIn("./gradlew :app:verifyReleaseSigning", workflow)
        self.assertIn("Materialize protected keystore", workflow)

    def test_unsigned_workflow_is_manual_only_and_never_tag_or_sign(self):
        workflow = WORKFLOW.read_text(encoding="utf-8")
        self.assertIn("workflow_dispatch", workflow)
        self.assertNotIn("tags:", workflow)
        self.assertNotIn("environment: production", workflow)
        self.assertNotIn("secrets.JINGYU_RELEASE_", workflow)
        self.assertIn('JINGYU_UNSIGNED_RELEASE: "true"', workflow)
        self.assertIn("verifyUnsignedRelease", workflow)
        self.assertIn("verifyDebugSigning", workflow)
        self.assertIn("tool/verify_unsigned_release.py", workflow)
        self.assertNotIn(
            ":app:verifyReleaseSigning",
            workflow.replace(":app:verifyUnsignedRelease", ""),
        )
        self.assertNotIn("verifyReleaseApkProvenance", workflow)
        self.assertNotIn("verifyReleaseBundleProvenance", workflow)
        self.assertNotIn("stage_app_update_release.py", workflow)
        self.assertIn("apksigner", workflow)


if __name__ == "__main__":
    unittest.main()
