"""Contract tests for the opt-in private DSH APK bundle gate.

Every fixture is a synthetic ZIP: no real rootfs, native binary, DEX or
credential is used. The gate must prove bundle integrity and compiled private
driver evidence, but must never claim the runtime itself was executed
(``runtimeVerified`` stays false) nor write a success report.
"""
import hashlib
import json
import subprocess
import sys
import tempfile
import unittest
import zipfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "tool" / "verify_private_dsh_apk.py"
MANIFEST = "assets/runtime/manifest.json"
ARM64 = "arm64-v8a"
X64 = "x86_64"

REQUIRED_LIBS = (
    "libproot.so",
    "libproot-loader.so",
    "libtalloc.so",
    "libandroid-shmem.so",
)
OFFICIAL_LICENSES = (
    "proot-COPYING.txt",
    "libtalloc-notice.txt",
    "libandroid-shmem-copyright.txt",
)
DRIVER_DESCRIPTORS = (
    "Lcom/jingyu/client_flutter/official/PrivateDshRuntimeDriver;",
    "Lcom/jingyu/client_flutter/official/OfficialRuntimeIntegration;",
    "Lio/github/ccch1mneyyy/dsh_app/runtime/TarExtractor;",
)


def sha256(data):
    return hashlib.sha256(data).hexdigest()


def dex_bytes(descriptors=DRIVER_DESCRIPTORS):
    return b"dex\n035\x00" + b"\x00".join(
        descriptor.encode("ascii") for descriptor in descriptors
    )


def base_entries(abi=ARM64, schema=1):
    """A complete, valid private bundle; tests mutate one thing at a time."""
    entries = {}
    jni_libs = {}
    for lib in REQUIRED_LIBS:
        data = ("synthetic native bytes for " + lib).encode("ascii")
        entries[f"lib/{abi}/{lib}"] = data
        jni_libs[lib] = {"bytes": len(data), "sha256": sha256(data)}
    for name in OFFICIAL_LICENSES:
        entries[f"assets/runtime/licenses/{name}"] = (
            "synthetic license for " + name
        ).encode("ascii")
    manifest = {
        "schema": schema,
        "runtimeVersion": "r17-test-runtime",
        "abi": abi,
        "dshVersion": "0.3.0-rc.2",
        "nodeVersion": "24.22.3",
        "jniLibs": jni_libs,
        "launch": {"argv": ["{NATIVE_LIB_DIR}/libproot.so"], "env": {}},
    }
    if schema == 1:
        rootfs = b"synthetic rootfs tar.xz bytes"
        manifest.update(
            {
                "rootfs": f"rootfs-{abi}.tar.xz",
                "rootfsFormat": "tar.xz",
                "rootfsBytes": len(rootfs),
                "rootfsSha256": sha256(rootfs),
                "uncompressedBytes": 4096,
            }
        )
        entries[f"assets/runtime/rootfs-{abi}.tar.xz"] = rootfs
    else:
        layers = {}
        for layer_name in ("base", "engine"):
            data = f"synthetic {layer_name} layer bytes".encode("ascii")
            asset = f"{layer_name}-{abi}.tar.xz"
            entries[f"assets/runtime/{asset}"] = data
            layers[layer_name] = {
                "asset": asset,
                "bytes": len(data),
                "sha256": sha256(data),
                "tarBytes": 123,
                "tarSha256": sha256(b"tar " + data),
                "uncompressedBytes": 4096,
            }
        manifest["layers"] = layers
    entries["classes.dex"] = dex_bytes()
    entries[MANIFEST] = json.dumps(manifest).encode("utf-8")
    return entries, manifest


def write_apk(path, entries, *, manifest=None, deflate=()):
    with zipfile.ZipFile(path, "w") as archive:
        for name, data in entries.items():
            if name == MANIFEST and manifest is not None:
                data = json.dumps(manifest).encode("utf-8")
            method = (
                zipfile.ZIP_DEFLATED if name in deflate else zipfile.ZIP_STORED
            )
            archive.writestr(name, data, compress_type=method)


class PrivateDshApkGateTest(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)
        self.apk = self.root / "private.apk"

    def tearDown(self):
        self.tmp.cleanup()

    def make(self, *, abi=ARM64, schema=1):
        entries, manifest = base_entries(abi=abi, schema=schema)
        write_apk(self.apk, entries)
        return entries, manifest

    def run_gate(self, apk=None, abi=ARM64):
        return subprocess.run(
            [
                sys.executable,
                str(SCRIPT),
                str(apk or self.apk),
                "--abi",
                abi,
            ],
            capture_output=True,
            text=True,
            encoding="utf-8",
            errors="replace",
            cwd=self.root,
        )

    def payload(self, result):
        return json.loads(result.stdout)

    def assert_pass(self, result):
        self.assertEqual(result.returncode, 0, result.stderr + result.stdout)
        payload = self.payload(result)
        self.assertTrue(payload["ok"])
        self.assertEqual(payload["errors"], [])
        return payload

    def assert_fail(self, result, *needles):
        self.assertEqual(result.returncode, 1, result.stderr + result.stdout)
        payload = self.payload(result)
        self.assertFalse(payload["ok"])
        self.assertFalse(payload["runtimeVerified"])
        joined = "\n".join(payload["errors"])
        for needle in needles:
            self.assertIn(needle, joined)
        return payload

    # -- passing shapes -----------------------------------------------------

    def test_schema1_bundle_passes_with_artifact_hash_but_no_runtime_claim(self):
        self.make()
        payload = self.assert_pass(self.run_gate())
        self.assertFalse(payload["runtimeVerified"])
        self.assertEqual(payload["abi"], ARM64)
        self.assertEqual(payload["schema"], 1)
        self.assertEqual(payload["runtimeVersion"], "r17-test-runtime")
        self.assertEqual(payload["apk"]["bytes"], self.apk.stat().st_size)
        self.assertEqual(payload["apk"]["sha256"], sha256(self.apk.read_bytes()))
        archive_entries = {item["entry"] for item in payload["archives"]}
        self.assertIn(f"assets/runtime/rootfs-{ARM64}.tar.xz", archive_entries)

    def test_schema2_layered_bundle_passes(self):
        self.make(schema=2)
        payload = self.assert_pass(self.run_gate())
        self.assertEqual(payload["schema"], 2)
        archive_entries = {item["entry"] for item in payload["archives"]}
        self.assertEqual(
            archive_entries,
            {
                f"assets/runtime/base-{ARM64}.tar.xz",
                f"assets/runtime/engine-{ARM64}.tar.xz",
            },
        )

    def test_x86_64_bundle_passes_for_required_x86_64_abi(self):
        self.make(abi=X64)
        payload = self.assert_pass(self.run_gate(abi=X64))
        self.assertEqual(payload["abi"], X64)

    def test_driver_descriptors_may_be_split_across_multidex(self):
        entries, manifest = base_entries()
        entries.pop("classes.dex")
        entries["classes.dex"] = dex_bytes(DRIVER_DESCRIPTORS[:1])
        entries["classes2.dex"] = dex_bytes(DRIVER_DESCRIPTORS[1:])
        write_apk(self.apk, entries)
        self.assert_pass(self.run_gate())

    # -- public / missing runtime fails closed ------------------------------

    def test_public_apk_without_dsh_runtime_fails_closed(self):
        with zipfile.ZipFile(self.apk, "w") as archive:
            archive.writestr("classes.dex", dex_bytes())
            archive.writestr("assets/flutter_assets/kernel_blob.bin", b"public")
        payload = self.assert_fail(self.run_gate(), MANIFEST)
        self.assertEqual(payload["apk"]["sha256"], sha256(self.apk.read_bytes()))
        self.assertEqual(payload["apk"]["bytes"], self.apk.stat().st_size)

    def test_missing_apk_file_fails_closed(self):
        missing = self.root / "missing.apk"
        result = self.run_gate(apk=missing)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("missing.apk", result.stderr + result.stdout)

    def test_unsupported_abi_is_a_usage_error(self):
        self.make()
        result = self.run_gate(abi="armeabi-v7a")
        self.assertEqual(result.returncode, 2, result.stdout)
        self.assertIn("abi", result.stderr)

    # -- manifest schema and ABI binding ------------------------------------

    def test_manifest_abi_mismatch_fails(self):
        self.make()
        result = self.run_gate(abi=X64)
        self.assert_fail(result, "abi")

    def test_unsupported_schema_fails(self):
        _, manifest = self.make()
        manifest["schema"] = 3
        entries, _ = base_entries()
        write_apk(self.apk, entries, manifest=manifest)
        self.assert_fail(self.run_gate(), "schema")

    def test_schema1_with_layers_fails(self):
        entries, manifest = base_entries()
        manifest["layers"] = {}
        write_apk(self.apk, entries, manifest=manifest)
        self.assert_fail(self.run_gate(), "layers")

    def test_schema2_with_legacy_rootfs_fields_fails(self):
        entries, manifest = base_entries(schema=2)
        manifest["rootfs"] = f"rootfs-{ARM64}.tar.xz"
        write_apk(self.apk, entries, manifest=manifest)
        self.assert_fail(self.run_gate(), "rootfs")

    def test_malformed_manifest_json_fails(self):
        entries, _ = base_entries()
        entries[MANIFEST] = b"{not json"
        write_apk(self.apk, entries)
        self.assert_fail(self.run_gate(), "manifest")

    def test_missing_runtime_version_fails(self):
        entries, manifest = base_entries()
        manifest["runtimeVersion"] = ""
        write_apk(self.apk, entries, manifest=manifest)
        self.assert_fail(self.run_gate(), "runtimeVersion")

    # -- archive existence, bytes, hash, storage ----------------------------

    def test_missing_rootfs_archive_fails(self):
        entries, _ = base_entries()
        entries.pop(f"assets/runtime/rootfs-{ARM64}.tar.xz")
        write_apk(self.apk, entries)
        self.assert_fail(self.run_gate(), f"rootfs-{ARM64}.tar.xz")

    def test_archive_byte_count_mismatch_fails(self):
        entries, manifest = base_entries()
        manifest["rootfsBytes"] += 1
        write_apk(self.apk, entries, manifest=manifest)
        self.assert_fail(self.run_gate(), "bytes")

    def test_archive_sha256_mismatch_fails(self):
        entries, manifest = base_entries()
        manifest["rootfsSha256"] = "0" * 64
        write_apk(self.apk, entries, manifest=manifest)
        self.assert_fail(self.run_gate(), "sha256")

    def test_missing_manifest_archive_hash_fails_closed(self):
        entries, manifest = base_entries()
        del manifest["rootfsSha256"]
        write_apk(self.apk, entries, manifest=manifest)
        self.assert_fail(self.run_gate(), "rootfsSha256")

    def test_deflated_rootfs_archive_fails(self):
        entries, _ = base_entries()
        write_apk(
            self.apk,
            entries,
            deflate=(f"assets/runtime/rootfs-{ARM64}.tar.xz",),
        )
        self.assert_fail(self.run_gate(), "uncompressed")

    def test_deflated_schema2_layer_fails(self):
        entries, _ = base_entries(schema=2)
        write_apk(
            self.apk,
            entries,
            deflate=(f"assets/runtime/engine-{ARM64}.tar.xz",),
        )
        self.assert_fail(self.run_gate(), "uncompressed")

    def test_deflated_auxiliary_runtime_tar_asset_fails(self):
        entries, _ = base_entries()
        entries["assets/runtime/cache.tar"] = b"cached"
        write_apk(self.apk, entries, deflate=("assets/runtime/cache.tar",))
        self.assert_fail(self.run_gate(), "uncompressed")

    def test_archive_path_traversal_is_rejected(self):
        entries, manifest = base_entries()
        manifest["rootfs"] = "../rootfs-evil.tar.xz"
        write_apk(self.apk, entries, manifest=manifest)
        self.assert_fail(self.run_gate(), "rootfs")

    # -- native libraries ----------------------------------------------------

    def test_missing_required_native_library_fails(self):
        entries, manifest = base_entries()
        entries.pop(f"lib/{ARM64}/libtalloc.so")
        manifest["jniLibs"].pop("libtalloc.so")
        write_apk(self.apk, entries, manifest=manifest)
        self.assert_fail(self.run_gate(), "libtalloc.so")

    def test_native_library_hash_mismatch_fails(self):
        entries, manifest = base_entries()
        manifest["jniLibs"]["libproot.so"]["sha256"] = "f" * 64
        write_apk(self.apk, entries, manifest=manifest)
        self.assert_fail(self.run_gate(), "libproot.so", "sha256")

    def test_native_library_byte_count_mismatch_fails(self):
        entries, manifest = base_entries()
        manifest["jniLibs"]["libproot-loader.so"]["bytes"] += 1
        write_apk(self.apk, entries, manifest=manifest)
        self.assert_fail(self.run_gate(), "libproot-loader.so", "bytes")

    def test_manifest_native_library_missing_from_apk_fails(self):
        entries, manifest = base_entries()
        manifest["jniLibs"]["libtawcroot.so"] = {
            "bytes": 3,
            "sha256": sha256(b"taw"),
        }
        write_apk(self.apk, entries, manifest=manifest)
        self.assert_fail(self.run_gate(), "libtawcroot.so")

    # -- licenses ------------------------------------------------------------

    def test_missing_official_layout_license_fails(self):
        entries, _ = base_entries()
        entries.pop("assets/runtime/licenses/libandroid-shmem-copyright.txt")
        write_apk(self.apk, entries)
        self.assert_fail(self.run_gate(), "libandroid-shmem-copyright.txt")

    def test_missing_proot_and_talloc_licenses_fail(self):
        entries, _ = base_entries()
        entries.pop("assets/runtime/licenses/proot-COPYING.txt")
        entries.pop("assets/runtime/licenses/libtalloc-notice.txt")
        write_apk(self.apk, entries)
        self.assert_fail(
            self.run_gate(), "proot-COPYING.txt", "libtalloc-notice.txt"
        )

    def test_manifest_named_license_must_exist(self):
        entries, manifest = base_entries()
        manifest["licenses"] = ["licenses/dsh-third-party.txt"]
        write_apk(self.apk, entries, manifest=manifest)
        self.assert_fail(self.run_gate(), "dsh-third-party.txt")

    def test_manifest_named_license_passes_when_present(self):
        entries, manifest = base_entries()
        entries["assets/runtime/licenses/dsh-third-party.txt"] = b"notice"
        manifest["licenses"] = ["licenses/dsh-third-party.txt"]
        write_apk(self.apk, entries, manifest=manifest)
        self.assert_pass(self.run_gate())

    # -- compiled private driver evidence -----------------------------------

    def test_each_missing_driver_descriptor_fails(self):
        for missing in DRIVER_DESCRIPTORS:
            with self.subTest(missing=missing):
                entries, _ = base_entries()
                entries["classes.dex"] = dex_bytes(
                    tuple(d for d in DRIVER_DESCRIPTORS if d != missing)
                )
                write_apk(self.apk, entries)
                self.assert_fail(self.run_gate(), missing)

    def test_placeholder_only_dex_without_real_driver_fails(self):
        entries, _ = base_entries()
        entries["classes.dex"] = (
            "runtime_unavailable 本机 DSH 运行时尚未接入".encode("utf-8")
        )
        write_apk(self.apk, entries)
        self.assert_fail(self.run_gate(), "PrivateDshRuntimeDriver")

    def test_r8_renamed_private_driver_evidence_fails_without_keep(self):
        # A sidecar mapping is not proof that the private classes are present.
        # R8-renamed classes without their original DEX descriptors must fail.
        entries, _ = base_entries()
        entries["classes.dex"] = b"dex\n035\x00"
        entries["mapping.txt"] = (
            "com.jingyu.client_flutter.official.PrivateDshRuntimeDriver -> a.a.a:\n"
            "com.jingyu.client_flutter.official.OfficialRuntimeIntegration -> a.a.b:\n"
            "io.github.ccch1mneyyy.dsh_app.runtime.TarExtractor -> a.a.c:\n"
        ).encode("ascii")
        write_apk(self.apk, entries)
        self.assert_fail(self.run_gate(), "PrivateDshRuntimeDriver")

    # -- fail closed, no report ----------------------------------------------

    def test_gate_never_writes_a_report_file(self):
        self.make()
        self.assert_pass(self.run_gate())
        entries, _ = base_entries()
        entries.pop(f"assets/runtime/rootfs-{ARM64}.tar.xz")
        write_apk(self.apk, entries)
        self.assert_fail(self.run_gate(), "rootfs")
        self.assertEqual(
            sorted(path.name for path in self.root.iterdir()), ["private.apk"]
        )


if __name__ == "__main__":
    unittest.main()
