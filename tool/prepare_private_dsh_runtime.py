#!/usr/bin/env python3
"""Extract a verified official DSH runtime payload for a private integration build.

The source is an official per-ABI DSH APK, never a public shell APK. Only
assets/runtime/* and the selected ABI's runtime native libraries/licences are
staged, so no class, dex, Flutter UI, credential or second APK is copied.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import shutil
import sys
import tempfile
import zipfile
from pathlib import Path

REQUIRED_LIBS = (
    "libproot.so",
    "libproot-loader.so",
    "libtalloc.so",
    "libandroid-shmem.so",
)


class RuntimePreparationError(Exception):
    pass


def sha256_bytes(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        for chunk in iter(lambda: handle.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def _safe_relative(name: str) -> Path:
    candidate = Path(name)
    if candidate.is_absolute() or ".." in candidate.parts or "\\" in name:
        raise RuntimePreparationError(f"unsafe APK entry path: {name}")
    return candidate


def prepare(apk: Path, abi: str, output_dir: Path, expected_apk_sha256: str | None = None) -> dict:
    if abi not in {"arm64-v8a", "x86_64"}:
        raise RuntimePreparationError(f"unsupported ABI: {abi}")
    output_dir = output_dir.resolve()
    if output_dir.exists():
        raise RuntimePreparationError(f"output directory already exists: {output_dir}")
    if expected_apk_sha256 and sha256_file(apk).lower() != expected_apk_sha256.lower():
        raise RuntimePreparationError("official APK SHA-256 does not match expected value")

    try:
        archive = zipfile.ZipFile(apk)
    except (OSError, zipfile.BadZipFile) as error:
        raise RuntimePreparationError(f"cannot read official APK: {error}") from error

    with archive:
        bad = archive.testzip()
        if bad:
            raise RuntimePreparationError(f"corrupt ZIP entry: {bad}")
        names = set(archive.namelist())
        manifest_entry = "assets/runtime/manifest.json"
        if manifest_entry not in names:
            raise RuntimePreparationError("missing assets/runtime/manifest.json")
        try:
            manifest = json.loads(archive.read(manifest_entry))
        except (ValueError, UnicodeDecodeError) as error:
            raise RuntimePreparationError(f"invalid runtime manifest: {error}") from error
        if not isinstance(manifest, dict) or manifest.get("schema", 1) != 1:
            raise RuntimePreparationError("staging supports only schema 1 runtime manifests")
        if manifest.get("abi") != abi:
            raise RuntimePreparationError(
                f"manifest ABI {manifest.get('abi')!r} does not match requested ABI {abi}"
            )

        rootfs = manifest.get("rootfs")
        if not isinstance(rootfs, str) or not rootfs.endswith((".tar.xz", ".tar.gz", ".tar")):
            raise RuntimePreparationError("invalid rootfs archive name in manifest")
        rootfs_rel = _safe_relative(rootfs)
        rootfs_entry = f"assets/runtime/{rootfs_rel.as_posix()}"
        if rootfs_entry not in names:
            raise RuntimePreparationError(f"missing rootfs entry: {rootfs_entry}")
        rootfs_data = archive.read(rootfs_entry)
        expected_rootfs_hash = manifest.get("rootfsSha256")
        expected_rootfs_bytes = manifest.get("rootfsBytes")
        if not expected_rootfs_hash or sha256_bytes(rootfs_data) != expected_rootfs_hash.lower():
            raise RuntimePreparationError(f"rootfs SHA-256 mismatch for {rootfs_entry}")
        if expected_rootfs_bytes is not None and len(rootfs_data) != expected_rootfs_bytes:
            raise RuntimePreparationError(f"rootfs byte count mismatch for {rootfs_entry}")

        jni_manifest = manifest.get("jniLibs") or {}
        selected_libs: list[tuple[str, bytes]] = []
        lib_names = list(dict.fromkeys([*jni_manifest.keys(), *REQUIRED_LIBS]))
        for lib_name in lib_names:
            entry = f"lib/{abi}/{lib_name}"
            if entry not in names:
                raise RuntimePreparationError(f"missing runtime native library: {entry}")
            data = archive.read(entry)
            spec = jni_manifest.get(lib_name, {})
            if "sha256" in spec and sha256_bytes(data) != str(spec["sha256"]).lower():
                raise RuntimePreparationError(f"native library SHA-256 mismatch: {entry}")
            if "bytes" in spec and len(data) != spec["bytes"]:
                raise RuntimePreparationError(f"native library byte count mismatch: {entry}")
            selected_libs.append((entry, data))

        license_entries = sorted(
            name
            for name in names
            if name.startswith("assets/runtime/licenses/") and not name.endswith("/")
        )
        if not any("proot" in name for name in license_entries):
            raise RuntimePreparationError("missing runtime proot licence")

        with tempfile.TemporaryDirectory(dir=output_dir.parent, prefix=".dsh-runtime-stage-") as tmp:
            temp_root = Path(tmp) / "payload"
            for entry in (manifest_entry, rootfs_entry, *license_entries):
                target = temp_root / _safe_relative(entry)
                target.parent.mkdir(parents=True, exist_ok=True)
                target.write_bytes(archive.read(entry))
            for entry, data in selected_libs:
                target = temp_root / "jniLibs" / abi / Path(entry).name
                target.parent.mkdir(parents=True, exist_ok=True)
                target.write_bytes(data)
            lock = {
                "schemaVersion": 1,
                "abi": abi,
                "runtimeVersion": manifest.get("runtimeVersion"),
                "dshVersion": manifest.get("dshVersion"),
                "nodeVersion": manifest.get("nodeVersion"),
                "officialApkFile": apk.name,
                "officialApkSha256": sha256_file(apk),
                "officialApkBytes": apk.stat().st_size,
                "rootfs": {
                    "path": f"assets/runtime/{rootfs_rel.as_posix()}",
                    "bytes": len(rootfs_data),
                    "sha256": sha256_bytes(rootfs_data),
                },
                "nativeLibraries": {
                    entry.replace(f"lib/{abi}/", ""): {
                        "bytes": len(data),
                        "sha256": sha256_bytes(data),
                    }
                    for entry, data in selected_libs
                },
                "runtimeVerified": False,
            }
            (temp_root / "private-runtime-lock.json").write_text(
                json.dumps(lock, ensure_ascii=False, indent=2) + "\n", encoding="utf-8"
            )
            shutil.copytree(temp_root, output_dir)
    return lock


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--apk", required=True, type=Path, help="official per-ABI DSH APK")
    parser.add_argument("--abi", required=True, choices=("arm64-v8a", "x86_64"))
    parser.add_argument("--output-dir", required=True, type=Path)
    parser.add_argument("--expected-apk-sha256")
    args = parser.parse_args(argv)
    try:
        args.output_dir.resolve().parent.mkdir(parents=True, exist_ok=True)
        result = prepare(args.apk, args.abi, args.output_dir, args.expected_apk_sha256)
    except (OSError, RuntimePreparationError) as error:
        print(f"prepare_private_dsh_runtime: FAIL {error}", file=sys.stderr)
        return 1
    print(json.dumps(result, ensure_ascii=False))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
