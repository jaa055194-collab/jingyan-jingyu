"""End-to-end contract tests for the opt-in private DSH build wrapper."""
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
SCRIPT = ROOT / "tool" / "build_private_dsh_apk.py"
DRIVER_DESCRIPTORS = (
    b"Lcom/jingyu/client_flutter/official/PrivateDshRuntimeDriver;",
    b"Lcom/jingyu/client_flutter/official/OfficialRuntimeIntegration;",
    b"Lio/github/ccch1mneyyy/dsh_app/runtime/TarExtractor;",
)
FLUTTER_REQUIRED = (
    "assets/licenses/llama_runtime.txt",
    "assets/licenses/qwen2.5.txt",
    "assets/live2d/viewer/vrm/vendor/LICENSE-three.txt",
    "assets/live2d/viewer/vrm/vendor/LICENSE-three-vrm.txt",
)


def sha(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


class BuildPrivateDshApkTest(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)
        self.runtime = self.root / "runtime"
        self.dshgo = self.root / "dshgo"
        self.client = self.root / "client"
        self.client.mkdir()
        (self.client / "pubspec.yaml").write_text("name: fixture\n", encoding="utf-8")
        self.out = self.root / "out"
        self.flutter = self.root / "fake_flutter.py"
        self.boot = b"synthetic-rootfs"
        self.libs = {
            "libproot.so": b"proot",
            "libproot-loader.so": b"loader",
            "libtalloc.so": b"talloc",
            "libandroid-shmem.so": b"shmem",
        }
        self.make_runtime()
        self.write_fake_flutter()

    def tearDown(self) -> None:
        self.tmp.cleanup()

    def make_runtime(self) -> None:
        files = {
            "assets/runtime/manifest.json": json.dumps(
                {
                    "schema": 1,
                    "runtimeVersion": "synthetic-r1",
                    "abi": "arm64-v8a",
                    "rootfs": "rootfs-arm64-v8a.tar.xz",
                    "rootfsBytes": len(self.boot),
                    "rootfsSha256": sha(self.boot),
                    "uncompressedBytes": len(self.boot) * 2,
                    "dshVersion": "0.3.0-rc.2",
                    "nodeVersion": "24.22.3",
                    "jniLibs": {
                        name: {"bytes": len(data), "sha256": sha(data)}
                        for name, data in self.libs.items()
                    },
                }
            ).encode(),
            "assets/runtime/rootfs-arm64-v8a.tar.xz": self.boot,
            "assets/runtime/licenses/proot-COPYING.txt": b"GPL",
            "assets/runtime/licenses/libtalloc-notice.txt": b"LGPL",
            "assets/runtime/licenses/libandroid-shmem-copyright.txt": b"c",
        }
        for name, data in self.libs.items():
            files[f"jniLibs/arm64-v8a/{name}"] = data
        (self.runtime / "private-runtime-lock.json").parent.mkdir(parents=True)
        (self.runtime / "private-runtime-lock.json").write_text(
            json.dumps({"runtimeVerified": False}), encoding="utf-8"
        )
        for name, data in files.items():
            target = self.runtime / name
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_bytes(data)
        for name in ("TarExtractor.kt", "ParallelXZInputStream.kt", "AssetSeekableInputStream.kt"):
            target = self.dshgo / "app/android/app/src/main/kotlin/io/github/x/dsh_app/runtime" / name
            target.parent.mkdir(parents=True, exist_ok=True)
            target.write_text("package synthetic\n", encoding="utf-8")

    def write_fake_flutter(self, *, omit_driver: bool = False) -> None:
        driver = b"" if omit_driver else b" ".join(DRIVER_DESCRIPTORS)
        self.flutter.write_text(
            f"""
import pathlib, sys, zipfile
if "build" not in sys.argv:
    sys.exit(0)
out = pathlib.Path("build/app/outputs/flutter-apk/app-release.apk")
out.parent.mkdir(parents=True, exist_ok=True)
root = pathlib.Path({str(self.runtime)!r})
with zipfile.ZipFile(out, "w") as z:
    for name in {[str(p.relative_to(self.runtime)).replace(chr(92), "/") for p in self.runtime.rglob("*") if p.is_file() and "private-runtime-lock" not in p.name]!r}:
        data = (root / name).read_bytes()
        target = name.replace("jniLibs/", "lib/")
        z.writestr(target, data, compress_type=zipfile.ZIP_STORED)
    for name in {list(FLUTTER_REQUIRED)!r}:
        z.writestr(name, b"license")
    z.writestr("classes.dex", b"dex " + {driver!r})
""",
            encoding="utf-8",
        )

    def run_build(self, *extra: str) -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            [
                sys.executable,
                str(SCRIPT),
                "--abi",
                "arm64-v8a",
                "--runtime-dir",
                str(self.runtime),
                "--dsh-go-home",
                str(self.dshgo),
                "--client-dir",
                str(self.client),
                "--output-dir",
                str(self.out),
                "--flutter",
                str(self.flutter),
                "--commit",
                "abc123",
                "--unsigned",
                "--skip-pub-get",
                *extra,
            ],
            cwd=self.root,
            capture_output=True,
            text=True,
            encoding="utf-8",
        )

    def test_verified_build_emits_bound_provenance_and_never_claims_runtime_verified(self):
        result = self.run_build()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        payload = json.loads(result.stdout)
        self.assertTrue(payload["ok"])
        provenance = self.out / "PRIVATE-DSH-PROVENANCE.json"
        self.assertTrue(provenance.is_file())
        record = json.loads(provenance.read_text(encoding="utf-8"))
        self.assertEqual(record["schemaVersion"], 2)
        self.assertEqual(record["mode"], "private-dsh")
        self.assertEqual(record["abi"], "arm64-v8a")
        self.assertEqual(record["commit"], "abc123")
        self.assertFalse(record["runtimeVerified"])
        self.assertTrue(record["privateDistributionOnly"])
        self.assertTrue(record["signing"]["unsigned"])
        artifact = self.out / record["artifact"]["file"]
        self.assertEqual(record["artifact"]["bytes"], artifact.stat().st_size)
        self.assertEqual(
            record["artifact"]["sha256"],
            sha(artifact.read_bytes()),
        )
        self.assertEqual(record["upstream"]["dshGoPin"], "ee03be9f5a72750c77372148007f22fa22af1e63")
        self.assertEqual(record["gate"]["ok"], True)
        self.assertEqual(len(record["upstream"]["stagedSources"]), 3)

    def test_driver_omission_fails_closed_without_provenance(self):
        self.write_fake_flutter(omit_driver=True)
        result = self.run_build()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("driver", (result.stdout + result.stderr).lower())
        self.assertFalse((self.out / "PRIVATE-DSH-PROVENANCE.json").exists())

    def test_existing_out_dir_is_not_overwritten(self):
        self.out.mkdir()
        (self.out / "keep.txt").write_text("keep", encoding="utf-8")
        result = self.run_build()
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("output", result.stderr.lower())
        self.assertTrue((self.out / "keep.txt").is_file())


if __name__ == "__main__":
    unittest.main()
