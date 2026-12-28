"""Contract tests for the opt-in private DSH runtime staging tool."""
from __future__ import annotations

import hashlib
import json
import subprocess
import sys
import tempfile
import unittest
import zipfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SCRIPT = ROOT / "tool" / "prepare_private_dsh_runtime.py"
ABI = "arm64-v8a"
ROOTFS = b"synthetic-rootfs-not-a-real-runtime"
LIBS = {
    "libproot.so": b"synthetic-proot",
    "libproot-loader.so": b"synthetic-loader",
    "libtalloc.so": b"synthetic-talloc",
    "libandroid-shmem.so": b"synthetic-shmem",
}
LICENSES = {
    "assets/runtime/licenses/proot-COPYING.txt": b"GPL-2.0",
    "assets/runtime/licenses/libtalloc-notice.txt": b"LGPL",
    "assets/runtime/licenses/libandroid-shmem-copyright.txt": b"copyright",
}


def digest(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def manifest(*, abi: str = ABI, rootfs: bytes = ROOTFS, libs: dict[str, bytes] | None = None) -> dict:
    libs = LIBS if libs is None else libs
    return {
        "schema": 1,
        "runtimeVersion": "synthetic-runtime-r1",
        "abi": abi,
        "rootfs": f"rootfs-{abi}.tar.xz",
        "rootfsBytes": len(rootfs),
        "rootfsSha256": digest(rootfs),
        "uncompressedBytes": len(rootfs) * 4,
        "dshVersion": "0.3.0-rc.2",
        "nodeVersion": "24.22.3",
        "launch": {"argv": ["{NATIVE_LIB_DIR}/libproot.so"], "env": {}},
        "jniLibs": {
            name: {"bytes": len(data), "sha256": digest(data)}
            for name, data in libs.items()
        },
    }


class PreparePrivateDshRuntimeTest(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)
        self.apk = self.root / "official.apk"
        self.out = self.root / "staged"

    def tearDown(self) -> None:
        self.tmp.cleanup()

    def make_apk(
        self,
        *,
        manifest_data: dict | None = None,
        rootfs: bytes = ROOTFS,
        omit_lib: str | None = None,
        extra_entries: dict[str, bytes] | None = None,
    ) -> dict:
        data = manifest() if manifest_data is None else manifest_data
        entries: dict[str, bytes] = {
            "assets/runtime/manifest.json": json.dumps(data).encode(),
            f"assets/runtime/{data['rootfs']}": rootfs,
            **LICENSES,
        }
        for name, lib in LIBS.items():
            if name != omit_lib:
                entries[f"lib/{ABI}/{name}"] = lib
        entries.update(extra_entries or {})
        with zipfile.ZipFile(self.apk, "w") as archive:
            for name, payload in entries.items():
                archive.writestr(name, payload, compress_type=zipfile.ZIP_STORED)
        return data

    def run_tool(self, *extra: str, out: Path | None = None) -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            [
                sys.executable,
                str(SCRIPT),
                "--apk",
                str(self.apk),
                "--abi",
                ABI,
                "--output-dir",
                str(out or self.out),
                *extra,
            ],
            capture_output=True,
            text=True,
            encoding="utf-8",
        )

    def test_locked_official_payload_stages_with_component_provenance(self):
        expected = self.make_apk()
        result = self.run_tool("--expected-apk-sha256", digest(self.apk.read_bytes()))
        self.assertEqual(result.returncode, 0, result.stderr)
        for name in LICENSES:
            self.assertEqual((self.out / name).read_bytes(), LICENSES[name])
        self.assertEqual(
            (self.out / "assets/runtime" / expected["rootfs"]).read_bytes(), ROOTFS
        )
        for name, payload in LIBS.items():
            self.assertEqual((self.out / "jniLibs" / ABI / name).read_bytes(), payload)
        lock = json.loads((self.out / "private-runtime-lock.json").read_text(encoding="utf-8"))
        self.assertEqual(lock["runtimeVersion"], "synthetic-runtime-r1")
        self.assertEqual(lock["abi"], ABI)
        self.assertEqual(lock["officialApkSha256"], digest(self.apk.read_bytes()))
        self.assertFalse(lock["runtimeVerified"])

    def test_rootfs_hash_mismatch_fails_without_staging(self):
        data = self.make_apk(rootfs=b"tampered")
        data["rootfsSha256"] = digest(ROOTFS)
        self.make_apk(manifest_data=data, rootfs=b"tampered")
        result = self.run_tool()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("rootfs", result.stderr.lower())
        self.assertFalse(self.out.exists())

    def test_wrong_abi_fails_closed(self):
        data = manifest(abi="x86_64")
        data["rootfs"] = "rootfs-x86_64.tar.xz"
        self.make_apk(manifest_data=data)
        result = self.run_tool()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("abi", result.stderr.lower())
        self.assertFalse(self.out.exists())

    def test_missing_required_native_executor_fails_closed(self):
        self.make_apk(omit_lib="libproot.so")
        result = self.run_tool()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("libproot.so", result.stderr)
        self.assertFalse(self.out.exists())

    def test_apk_without_runtime_is_rejected(self):
        with zipfile.ZipFile(self.apk, "w") as archive:
            archive.writestr("classes.dex", b"public shell")
        result = self.run_tool()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("manifest.json", result.stderr)
        self.assertFalse(self.out.exists())

    def test_unrelated_apk_entries_are_not_staged(self):
        self.make_apk(extra_entries={"../../escape": b"bad", "classes.dex": b"app"})
        result = self.run_tool()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse((self.root / "escape").exists())
        self.assertFalse((self.out / "classes.dex").exists())


if __name__ == "__main__":
    unittest.main()
