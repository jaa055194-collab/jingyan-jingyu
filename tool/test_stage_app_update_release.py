"""Offline fixtures and contract tests for P3-03 app-update release staging.

The fixtures build a minimal binary AndroidManifest.xml (AXML) by hand and
wrap it in a ZIP, so the staging tool is exercised without an Android SDK,
aapt, apkanalyzer or a real built APK.
"""

from __future__ import annotations

import hashlib
import json
import re
import struct
import subprocess
import sys
import tempfile
import unittest
import zipfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
TOOL = ROOT / "tool/stage_app_update_release.py"
WORKFLOW = ROOT / ".github/workflows/android-release.yml"
DOC = ROOT / "docs/app-update.md"
CI = ROOT / ".github/workflows/ci.yml"
CHECK_PS1 = ROOT / "tool/check.ps1"

import stage_app_update_release as staging  # noqa: E402


RES_XML_TYPE = 0x0003
RES_STRING_POOL_TYPE = 0x0001
RES_XML_RESOURCE_MAP_TYPE = 0x0180
RES_XML_START_ELEMENT_TYPE = 0x0102
RES_XML_END_ELEMENT_TYPE = 0x0103

NO_INDEX = 0xFFFFFFFF
TYPE_STRING = 0x03
TYPE_INT_DEC = 0x10
ANDROID_NS = "http://schemas.android.com/apk/res/android"
VERSION_CODE_RES_ID = 0x0101021B
VERSION_NAME_RES_ID = 0x0101021C

PACKAGE = "com.jingyu.client_flutter"


def _utf16_units(value: str) -> int:
    return len(value.encode("utf-16-le")) // 2


def _encode_utf8_length(value: int) -> bytes:
    if value > 0x7F:
        return bytes((0x80 | ((value >> 8) & 0x7F), value & 0xFF))
    return bytes((value,))


def _string_pool(strings: list[str], encoding: str) -> bytes:
    data = bytearray()
    offsets: list[int] = []
    utf8 = encoding == "utf-8"
    for value in strings:
        offsets.append(len(data))
        units = _utf16_units(value)
        if utf8:
            raw = value.encode("utf-8")
            data += _encode_utf8_length(units)
            data += _encode_utf8_length(len(raw))
            data += raw + b"\x00"
        else:
            raw = value.encode("utf-16-le")
            if units > 0x7FFF:
                data += struct.pack(
                    "<HH",
                    0x8000 | ((units >> 16) & 0x7FFF),
                    units & 0xFFFF,
                )
            else:
                data += struct.pack("<H", units)
            data += raw + b"\x00\x00"
    header_size = 28
    strings_start = header_size + 4 * len(strings)
    total = strings_start + len(data)
    flags = 0x100 if utf8 else 0
    header = struct.pack(
        "<HHIIIIII",
        RES_STRING_POOL_TYPE,
        header_size,
        total,
        len(strings),
        0,
        flags,
        strings_start,
        0,
    )
    return (
        header
        + struct.pack(f"<{len(strings)}I", *offsets)
        + bytes(data)
    )


def _resource_map(ids: list[int]) -> bytes:
    return struct.pack(
        "<HHI", RES_XML_RESOURCE_MAP_TYPE, 8, 8 + 4 * len(ids)
    ) + b"".join(struct.pack("<I", value) for value in ids)


def _start_element(
    name_index: int,
    attributes: list[tuple[int, int, int, int, int]],
) -> bytes:
    attr_ext = struct.pack(
        "<IIHHHHHH", NO_INDEX, name_index, 20, 20, len(attributes), 0, 0, 0
    )
    body = b"".join(
        struct.pack("<IIIHBBI", ns, name, raw, 8, 0, data_type, data)
        for ns, name, raw, data_type, data in attributes
    )
    size = 16 + 20 + len(body)
    return (
        struct.pack(
            "<HHIII", RES_XML_START_ELEMENT_TYPE, 36, size, 1, NO_INDEX
        )
        + attr_ext
        + body
    )


def _end_element(name_index: int) -> bytes:
    return struct.pack(
        "<HHIII", RES_XML_END_ELEMENT_TYPE, 16, 24, 1, NO_INDEX
    ) + struct.pack("<II", NO_INDEX, name_index)


def build_axml(
    version_name: str = "1.1.0",
    version_code: int = 8,
    package: str = PACKAGE,
    *,
    encoding: str = "utf-8",
    include_resource_map: bool = True,
    root_name: str = "manifest",
    code_type: int = TYPE_INT_DEC,
) -> bytes:
    """Build a minimal binary AXML document with one root element."""
    strings: list[str] = []
    index: dict[str, int] = {}

    def add(value: str) -> int:
        if value not in index:
            index[value] = len(strings)
            strings.append(value)
        return index[value]

    # Keep versionCode / versionName as the first two strings so the resource
    # map indexes line up with them, exactly like aapt output.
    add("versionCode")
    add("versionName")
    add("package")
    add(root_name)
    add(ANDROID_NS)
    add(package)
    add(version_name)

    attributes = [
        (
            NO_INDEX,
            add("package"),
            add(package),
            TYPE_STRING,
            add(package),
        ),
        (
            add(ANDROID_NS),
            add("versionCode"),
            NO_INDEX,
            code_type,
            version_code,
        ),
        (
            add(ANDROID_NS),
            add("versionName"),
            add(version_name),
            TYPE_STRING,
            add(version_name),
        ),
    ]

    chunks = [_string_pool(strings, encoding)]
    if include_resource_map:
        chunks.append(
            _resource_map([VERSION_CODE_RES_ID, VERSION_NAME_RES_ID])
        )
    chunks.append(_start_element(add(root_name), attributes))
    chunks.append(_end_element(add(root_name)))
    archive = b"".join(chunks)
    return struct.pack("<HHI", RES_XML_TYPE, 8, 8 + len(archive)) + archive


def _padding(seed: int, size: int = 4096) -> bytes:
    value = (seed * 7919 + 17) & 0x7FFFFFFF
    out = bytearray()
    for _ in range(size):
        value = (value * 1103515245 + 12345) & 0x7FFFFFFF
        out.append((value >> 16) & 0xFF)
    return bytes(out)


def write_apk(
    path: Path,
    *,
    version_name: str = "1.1.0",
    version_code: int = 8,
    package: str = PACKAGE,
    encoding: str = "utf-8",
    include_resource_map: bool = True,
    padding_size: int = 4096,
    seed: int = 0,
    include_manifest: bool = True,
) -> Path:
    path.parent.mkdir(parents=True, exist_ok=True)
    with zipfile.ZipFile(path, "w", zipfile.ZIP_DEFLATED) as archive:
        if include_manifest:
            archive.writestr(
                "AndroidManifest.xml",
                build_axml(
                    version_name,
                    version_code,
                    package,
                    encoding=encoding,
                    include_resource_map=include_resource_map,
                ),
            )
        archive.writestr("classes.dex", b"dex\n035\x00" + b"\x00" * 64)
        if padding_size:
            archive.writestr("res/raw/padding.bin", _padding(seed, padding_size))
    return path


def write_pubspec(path: Path, version: str = "1.1.0+8") -> Path:
    path.write_text(
        f"name: client_flutter\nversion: {version}\n",
        encoding="utf-8",
    )
    return path


def run_tool(*args: object) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        [sys.executable, str(TOOL), *map(str, args)],
        cwd=ROOT,
        capture_output=True,
        text=True,
        encoding="utf-8",
        errors="replace",
    )


class AxmlManifestTest(unittest.TestCase):
    def test_parses_utf8_string_pool(self):
        manifest = staging.parse_axml_manifest(
            build_axml("1.1.0", 8, encoding="utf-8")
        )
        self.assertEqual(
            manifest,
            {
                "packageName": PACKAGE,
                "versionName": "1.1.0",
                "versionCode": 8,
            },
        )

    def test_parses_utf16_string_pool(self):
        manifest = staging.parse_axml_manifest(
            build_axml("2.3.4-beta.1", 42, encoding="utf-16-le")
        )
        self.assertEqual(manifest["versionName"], "2.3.4-beta.1")
        self.assertEqual(manifest["versionCode"], 42)
        self.assertEqual(manifest["packageName"], PACKAGE)

    def test_attribute_name_fallback_without_resource_map(self):
        manifest = staging.parse_axml_manifest(
            build_axml(
                "1.1.0",
                8,
                encoding="utf-16-le",
                include_resource_map=False,
            )
        )
        self.assertEqual(manifest["versionCode"], 8)
        self.assertEqual(manifest["versionName"], "1.1.0")

    def test_hex_version_code_is_accepted(self):
        manifest = staging.parse_axml_manifest(
            build_axml("1.1.0", 16, code_type=0x11)
        )
        self.assertEqual(manifest["versionCode"], 16)

    def test_rejects_document_without_manifest_element(self):
        with self.assertRaises(staging.ReleaseStagingError):
            staging.parse_axml_manifest(
                build_axml("1.1.0", 8, root_name="application")
            )

    def test_rejects_truncated_document(self):
        with self.assertRaises(staging.ReleaseStagingError):
            staging.parse_axml_manifest(build_axml("1.1.0", 8)[:40])


class HostNameContractTest(unittest.TestCase):
    def test_matches_host_name_convention(self):
        self.assertEqual(
            staging.parse_release_file_name("jingyu-1.1.0+8.apk"),
            ("1.1.0", 8),
        )
        self.assertEqual(
            staging.parse_release_file_name("jingyu-1.1.0-cn+8.apk"),
            ("1.1.0-cn", 8),
        )
        for value in (
            "app-release.apk",
            "jingyu-1.1.0+8.apk.part",
            "jingyu-1.1.0.apk",
            "jingyu-1.1.0+0.apk",
            "../jingyu-1.1.0+8.apk",
        ):
            with self.subTest(value=value):
                self.assertIsNone(staging.parse_release_file_name(value))


class StageReleaseTest(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.tmp = Path(self._tmp.name)
        self.source_dir = self.tmp / "build"
        self.output_dir = self.tmp / "app-update"
        self.pubspec = write_pubspec(self.tmp / "pubspec.yaml", "1.1.0+8")

    def tearDown(self):
        self._tmp.cleanup()

    def _stage(
        self,
        apk: Path,
        *extra: object,
        pubspec: bool = True,
    ) -> subprocess.CompletedProcess[str]:
        args: list[object] = [
            apk,
            "--output-dir",
            self.output_dir,
            "--commit",
            "abc123",
            "--run-id",
            "77",
        ]
        if pubspec:
            args += ["--pubspec", self.pubspec]
        args += list(extra)
        return run_tool(*args)

    def test_correct_version_stages_versioned_copy_and_manifest(self):
        apk = write_apk(self.source_dir / "app-release.apk")

        result = self._stage(apk, "--source", "app-release.apk")

        self.assertEqual(result.returncode, 0, result.stderr)
        target = self.output_dir / "jingyu-1.1.0+8.apk"
        self.assertTrue(target.is_file())
        self.assertEqual(target.read_bytes(), apk.read_bytes())
        digest = hashlib.sha256(target.read_bytes()).hexdigest()
        manifest_path = self.output_dir / "app-update-manifest.json"
        manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
        self.assertEqual(manifest["schemaVersion"], 1)
        self.assertEqual(manifest["fileName"], "jingyu-1.1.0+8.apk")
        self.assertEqual(manifest["versionName"], "1.1.0")
        self.assertEqual(manifest["versionCode"], 8)
        self.assertEqual(manifest["packageName"], PACKAGE)
        self.assertEqual(manifest["sizeBytes"], target.stat().st_size)
        self.assertEqual(manifest["sha256"], digest)
        self.assertEqual(manifest["source"], "app-release.apk")
        self.assertEqual(manifest["commit"], "abc123")
        self.assertEqual(manifest["runId"], "77")
        self.assertIsNotNone(staging.parse_release_file_name(manifest["fileName"]))
        self.assertEqual(list(self.output_dir.glob("*.part")), [])
        summary = json.loads(result.stdout)
        self.assertEqual(summary["sha256"], digest)
        self.assertEqual(summary["versionCode"], 8)

    def test_expected_version_flag_is_used_instead_of_pubspec(self):
        apk = write_apk(self.source_dir / "app-release.apk")

        result = self._stage(
            apk,
            "--expected-version",
            "1.1.0+8",
            pubspec=False,
        )

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue((self.output_dir / "jingyu-1.1.0+8.apk").is_file())

    def test_version_mismatch_is_rejected_without_output(self):
        apk = write_apk(
            self.source_dir / "app-release.apk",
            version_name="1.0.2",
            version_code=3,
        )

        result = self._stage(apk)

        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertIn("does not match", result.stderr)
        self.assertIn("1.0.2+3", result.stderr)
        self.assertIn("1.1.0+8", result.stderr)
        self.assertFalse(self.output_dir.exists())

    def test_expected_package_mismatch_is_rejected(self):
        apk = write_apk(self.source_dir / "app-release.apk")

        rejected = self._stage(
            apk, "--expected-package", "com.jingyu.other"
        )
        self.assertEqual(rejected.returncode, 1, rejected.stdout)
        self.assertIn("package", rejected.stderr)
        self.assertFalse(self.output_dir.exists())

        accepted = self._stage(
            apk, "--expected-package", "com.jingyu.client_flutter"
        )
        self.assertEqual(accepted.returncode, 0, accepted.stderr)
        self.assertTrue((self.output_dir / "jingyu-1.1.0+8.apk").is_file())

    def test_expected_version_mismatch_is_rejected(self):
        apk = write_apk(self.source_dir / "app-release.apk")

        result = self._stage(
            apk, "--expected-version", "1.0.2+3", pubspec=False
        )

        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertIn("does not match", result.stderr)
        self.assertFalse(self.output_dir.exists())

    def test_incomplete_part_source_is_rejected(self):
        apk = write_apk(self.source_dir / "app-release.apk")
        part = self.source_dir / "app-release.apk.part"
        part.write_bytes(apk.read_bytes())

        result = self._stage(part)

        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertIn(".part", result.stderr)
        self.assertFalse(self.output_dir.exists())

    def test_truncated_zip_is_rejected(self):
        apk = write_apk(self.source_dir / "app-release.apk")
        truncated = self.source_dir / "truncated.apk"
        truncated.write_bytes(apk.read_bytes()[: apk.stat().st_size // 2])

        result = self._stage(truncated)

        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertIn("ZIP", result.stderr)
        self.assertFalse(self.output_dir.exists())

    def test_apk_without_manifest_is_rejected(self):
        apk = write_apk(
            self.source_dir / "app-release.apk", include_manifest=False
        )

        result = self._stage(apk)

        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertIn("AndroidManifest.xml", result.stderr)
        self.assertFalse(self.output_dir.exists())

    def test_tiny_apk_below_host_floor_is_rejected(self):
        apk = write_apk(
            self.source_dir / "app-release.apk", padding_size=16
        )
        self.assertLess(apk.stat().st_size, 1024)

        result = self._stage(apk)

        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertIn("1024", result.stderr)
        self.assertFalse(self.output_dir.exists())

    def test_wrongly_named_versioned_source_is_rejected(self):
        apk = write_apk(
            self.source_dir / "jingyu-1.0.2+3.apk",
            version_name="1.1.0",
            version_code=8,
        )

        result = self._stage(apk)

        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertIn("claims", result.stderr)
        self.assertIn("1.0.2+3", result.stderr)
        self.assertIn("1.1.0+8", result.stderr)
        self.assertFalse(self.output_dir.exists())

    def test_wrongly_named_same_version_code_source_is_rejected(self):
        apk = write_apk(
            self.source_dir / "jingyu-1.1.0+9.apk",
            version_name="1.1.0",
            version_code=8,
        )

        result = self._stage(apk)

        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertIn("claims", result.stderr)
        self.assertFalse(self.output_dir.exists())

    def test_matching_versioned_source_name_is_accepted(self):
        apk = write_apk(
            self.source_dir / "jingyu-1.1.0+8.apk",
            version_name="1.1.0",
            version_code=8,
        )

        result = self._stage(apk)

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue((self.output_dir / "jingyu-1.1.0+8.apk").is_file())

    def test_same_version_rerun_replaces_atomically_and_keeps_old_versions(self):
        old_version = self.output_dir / "jingyu-1.1.0+7.apk"
        old_version.parent.mkdir(parents=True, exist_ok=True)
        old_version.write_bytes(_padding(99))
        first = write_apk(self.source_dir / "app-release.apk", seed=1)
        self.assertEqual(self._stage(first).returncode, 0)
        first_digest = hashlib.sha256(first.read_bytes()).hexdigest()

        rebuilt = write_apk(
            self.source_dir / "rebuilt" / "app-release.apk", seed=2
        )
        second = self._stage(rebuilt)
        self.assertEqual(second.returncode, 0, second.stderr)

        target = self.output_dir / "jingyu-1.1.0+8.apk"
        second_digest = hashlib.sha256(rebuilt.read_bytes()).hexdigest()
        self.assertNotEqual(first_digest, second_digest)
        self.assertEqual(
            hashlib.sha256(target.read_bytes()).hexdigest(), second_digest
        )
        manifest = json.loads(
            (self.output_dir / "app-update-manifest.json").read_text(
                encoding="utf-8"
            )
        )
        self.assertEqual(manifest["sha256"], second_digest)
        self.assertTrue(old_version.is_file())
        self.assertEqual(list(self.output_dir.glob("*.part")), [])

    def test_missing_source_apk_is_rejected(self):
        result = self._stage(self.source_dir / "absent.apk")

        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertFalse(self.output_dir.exists())

    def test_staged_name_keeps_the_host_prefix(self):
        apk = write_apk(self.source_dir / "app-release.apk")

        result = self._stage(apk, "--prefix", "jingyu-beta")

        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue(
            (self.output_dir / "jingyu-beta-1.1.0+8.apk").is_file()
        )


class ReleasePipelineIntegrationTest(unittest.TestCase):
    def test_workflow_stages_after_existing_gates_and_uploads_delivery_files(self):
        workflow = WORKFLOW.read_text(encoding="utf-8")
        license_index = workflow.index("check_release_apk_licenses.py")
        verify_index = workflow.index("verify_android_release_artifacts.py")
        stage_index = workflow.index("tool/stage_app_update_release.py")
        upload_index = workflow.index("Upload Android artifacts only")
        self.assertLess(license_index, verify_index)
        self.assertLess(verify_index, stage_index)
        self.assertLess(stage_index, upload_index)
        for needle in (
            '--output-dir "$UPDATE_DIR"',
            "--pubspec apps/client_flutter/pubspec.yaml",
            '--commit "${{ github.sha }}"',
            '--run-id "${{ github.run_id }}"',
            "--expected-package com.jingyu.client_flutter",
            "app-update/jingyu-*.apk",
            "app-update/app-update-manifest.json",
            "--target-platforms \"$RELEASE_TARGET_PLATFORMS\"",
            "--include APK-PROVENANCE.txt",
            "--include AAB-PROVENANCE.txt",
            "./gradlew :app:verifyReleaseSigning",
            "./gradlew :app:verifyReleaseApkProvenance",
            "./gradlew :app:verifyReleaseBundleProvenance",
            "apps/client_flutter/build/app/outputs/flutter-apk/app-release.apk",
            "apps/client_flutter/build/app/outputs/flutter-apk/app-release.aab",
            "apps/client_flutter/build/app/outputs/flutter-apk/app-*-release.apk",
            "apps/client_flutter/build/app/outputs/flutter-apk/SHA256SUMS",
            "apps/client_flutter/build/app/outputs/flutter-apk/apk-licenses.json",
        ):
            with self.subTest(needle=needle):
                self.assertIn(needle, workflow)

    def test_doc_keeps_manual_deploy_and_documents_staging_tool(self):
        doc = DOC.read_text(encoding="utf-8")
        for needle in (
            "stage_app_update_release.py",
            "--output-dir",
            "--expected-version",
            "--pubspec",
            "app-update-manifest.json",
            "AndroidManifest.xml",
            "AXML",
            "scp app-release.apk",
            "mv /tmp/jingyu-1.1.0+8.apk.part",
            "<前缀>-<versionName>+<versionCode>.apk",
            "app-release.apk",
        ):
            with self.subTest(needle=needle):
                self.assertIn(needle, doc)

    def test_ci_and_check_script_run_new_contract_test(self):
        ci = CI.read_text(encoding="utf-8")
        check = CHECK_PS1.read_text(encoding="utf-8")
        self.assertIn("test_stage_app_update_release.py", ci)
        self.assertIn("test_stage_app_update_release.py", check)


if __name__ == "__main__":
    unittest.main()
