#!/usr/bin/env python3
"""Opt-in release gate for a private DSH integration APK (read-only).

Proves, for one required ABI, that the final APK bytes really contain the
official DSH runtime payload and the compiled private driver:

* ``assets/runtime/manifest.json`` (schema 1 or schema 2) is well formed and
  bound to the required ABI;
* every referenced runtime archive/layer exists with the exact manifest byte
  count and SHA-256, and xz/gz/zst/tar runtime assets use uncompressed ZIP
  storage (the installer needs seekable ``openFd`` streams);
* every manifest ``jniLibs`` entry exists under ``lib/<abi>/`` with exact
  bytes/SHA-256, and the PRoot launcher libraries are present;
* runtime licenses (proot / talloc / android-shmem official layout, plus any
  license named by the manifest) are present;
* ``classes*.dex`` contains the compiled private driver, integration entry and
  upstream tar extractor descriptors, so a placeholder-only public build
  cannot pass.

This is a static bundle gate only. ``runtimeVerified`` is always false: no
claim is made that the runtime was installed, started or exercised on a
device. Nothing is written; the JSON result goes to stdout and a failing gate
never produces a success report.

Usage:
  python tool/verify_private_dsh_apk.py <apk> --abi arm64-v8a
  python tool/verify_private_dsh_apk.py <apk> --abi x86_64

Exit codes: 0 bundle gate passed, 1 gate violation, 2 usage error.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import re
import sys
import zipfile
from pathlib import Path

SUPPORTED_ABIS = ("arm64-v8a", "x86_64")
MANIFEST_ENTRY = "assets/runtime/manifest.json"
RUNTIME_ASSET_PREFIX = "assets/runtime/"
ARCHIVE_SUFFIXES = (".xz", ".gz", ".zst", ".tar")
REQUIRED_NATIVE_LIBS = (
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
HEX_64 = re.compile(r"^[0-9a-f]{64}$")
DEX_NAME = re.compile(r"^classes[0-9]*\.dex$")


def _sha256_stream(stream) -> str:
    digest = hashlib.sha256()
    for chunk in iter(lambda: stream.read(1024 * 1024), b""):
        digest.update(chunk)
    return digest.hexdigest()


def _is_int(value) -> bool:
    return isinstance(value, int) and not isinstance(value, bool)


def _valid_hash(value) -> bool:
    return isinstance(value, str) and HEX_64.fullmatch(value) is not None


def _safe_asset_name(value) -> bool:
    return (
        isinstance(value, str)
        and value not in ("", ".", "..")
        and "/" not in value
        and "\\" not in value
    )


def _archive_specs(manifest: dict, schema: int, abi: str, errors: list) -> list:
    """Return (asset, bytes, sha256) tuples for every referenced archive."""
    specs = []
    if schema == 1:
        asset = manifest.get("rootfs")
        expected_bytes = manifest.get("rootfsBytes")
        expected_sha = manifest.get("rootfsSha256")
        if not _safe_asset_name(asset):
            errors.append(f"manifest rootfs has an unsafe asset name: {asset!r}")
            return specs
        if not _is_int(expected_bytes) or expected_bytes <= 0:
            errors.append("manifest rootfsBytes must be a positive integer")
            expected_bytes = None
        if not _valid_hash(expected_sha):
            errors.append(
                "manifest rootfsSha256 is required and must be 64 lowercase hex"
            )
            expected_sha = None
        specs.append((asset, expected_bytes, expected_sha))
    elif schema == 2:
        layers = manifest.get("layers")
        if not isinstance(layers, dict):
            errors.append("schema 2 manifest requires a layers object")
            return specs
        for layer_name in ("base", "engine"):
            layer = layers.get(layer_name)
            if not isinstance(layer, dict):
                errors.append(f"schema 2 manifest is missing layer {layer_name}")
                continue
            asset = layer.get("asset")
            expected_bytes = layer.get("bytes")
            expected_sha = layer.get("sha256")
            allowed = (f"{layer_name}-{abi}.tar.xz", f"{layer_name}-{abi}.tar.gz")
            if not _safe_asset_name(asset) or asset not in allowed:
                errors.append(
                    f"layer {layer_name} has an unexpected asset name: {asset!r}"
                )
                continue
            if not _is_int(expected_bytes) or expected_bytes <= 0:
                errors.append(f"layer {layer_name} bytes must be a positive integer")
                expected_bytes = None
            if not _valid_hash(expected_sha):
                errors.append(
                    f"layer {layer_name} sha256 is required and must be "
                    "64 lowercase hex"
                )
                expected_sha = None
            specs.append((asset, expected_bytes, expected_sha))
    return specs


def _verify_manifest(archive: zipfile.ZipFile, names: set, abi: str, result: dict):
    errors = result["errors"]
    if MANIFEST_ENTRY not in names:
        errors.append(f"missing {MANIFEST_ENTRY}")
        return
    try:
        manifest = json.loads(archive.read(MANIFEST_ENTRY).decode("utf-8"))
    except (UnicodeDecodeError, json.JSONDecodeError) as error:
        errors.append(f"invalid runtime manifest JSON: {error}")
        return
    if not isinstance(manifest, dict):
        errors.append("runtime manifest must be a JSON object")
        return

    schema = manifest.get("schema", 1)
    result["schema"] = schema
    result["runtimeVersion"] = manifest.get("runtimeVersion")
    result["dshVersion"] = manifest.get("dshVersion")
    result["nodeVersion"] = manifest.get("nodeVersion")

    if not _is_int(schema) or schema not in (1, 2):
        errors.append(f"unsupported runtime manifest schema {schema!r}")
        return
    if schema == 1 and "layers" in manifest:
        errors.append("schema 1 manifest must not contain layers")
        return
    if schema == 2 and any(
        key in manifest for key in ("rootfs", "rootfsSha256", "rootfsFormat")
    ):
        errors.append("schema 2 manifest must not contain legacy rootfs fields")
        return

    if not isinstance(manifest.get("runtimeVersion"), str) or not manifest.get(
        "runtimeVersion"
    ):
        errors.append("manifest runtimeVersion is required")
    manifest_abi = manifest.get("abi")
    if manifest_abi != abi:
        errors.append(
            f"manifest abi {manifest_abi!r} does not match required ABI {abi}"
        )

    archives = _archive_specs(manifest, schema, abi, errors)
    records = []
    for asset, expected_bytes, expected_sha in archives:
        entry = RUNTIME_ASSET_PREFIX + asset
        if entry not in names:
            errors.append(f"missing runtime archive {entry}")
            continue
        info = archive.getinfo(entry)
        actual_sha = _sha256_stream(archive.open(entry))
        records.append(
            {"entry": entry, "bytes": info.file_size, "sha256": actual_sha}
        )
        if expected_bytes is not None and info.file_size != expected_bytes:
            errors.append(
                f"{entry} bytes {info.file_size} != manifest {expected_bytes}"
            )
        if expected_sha is not None and actual_sha != expected_sha:
            errors.append(f"{entry} sha256 mismatch")
    result["archives"] = records


def _verify_storage(infos: list, errors: list):
    for info in infos:
        name = info.filename
        if info.is_dir() or not name.startswith(RUNTIME_ASSET_PREFIX):
            continue
        if not name.endswith(ARCHIVE_SUFFIXES):
            continue
        if info.compress_type != zipfile.ZIP_STORED:
            errors.append(
                f"{name} must use uncompressed ZIP storage "
                "(the runtime installer needs seekable asset streams)"
            )


def _verify_native_libs(archive, manifest, names, abi, result):
    errors = result["errors"]
    jni_libs = manifest.get("jniLibs", {})
    records = []
    if not isinstance(jni_libs, dict):
        errors.append("manifest jniLibs must be an object")
        jni_libs = {}
    for lib, spec in sorted(jni_libs.items()):
        entry = f"lib/{abi}/{lib}"
        if not _safe_asset_name(lib) or not isinstance(spec, dict):
            errors.append(f"invalid manifest jniLibs entry: {lib!r}")
            continue
        if entry not in names:
            errors.append(f"missing native runtime library {entry}")
            continue
        info = archive.getinfo(entry)
        actual_sha = _sha256_stream(archive.open(entry))
        records.append(
            {"entry": entry, "bytes": info.file_size, "sha256": actual_sha}
        )
        expected_bytes = spec.get("bytes")
        expected_sha = spec.get("sha256")
        if not _is_int(expected_bytes) or expected_bytes <= 0:
            errors.append(f"jniLibs {lib} bytes must be a positive integer")
        elif info.file_size != expected_bytes:
            errors.append(
                f"{entry} bytes {info.file_size} != manifest {expected_bytes}"
            )
        if not _valid_hash(expected_sha):
            errors.append(f"jniLibs {lib} sha256 must be 64 lowercase hex")
        elif actual_sha != expected_sha:
            errors.append(f"{entry} sha256 mismatch")
    result["jniLibs"] = records
    for lib in REQUIRED_NATIVE_LIBS:
        entry = f"lib/{abi}/{lib}"
        if entry not in names:
            errors.append(f"missing required native runtime library {entry}")


def _verify_licenses(manifest, names, errors):
    required = [f"assets/runtime/licenses/{name}" for name in OFFICIAL_LICENSES]
    named = manifest.get("licenses", [])
    if isinstance(named, list):
        for item in named:
            if not isinstance(item, str) or ".." in item.split("/"):
                errors.append(f"invalid manifest license entry: {item!r}")
                continue
            if item.startswith("assets/"):
                required.append(item)
            else:
                required.append(RUNTIME_ASSET_PREFIX + item.lstrip("/"))
    elif named:
        errors.append("manifest licenses must be a list of asset paths")
    for entry in required:
        if entry not in names:
            errors.append(f"missing runtime license {entry}")


def _verify_driver_evidence(archive, names, errors, result):
    dex_names = sorted(name for name in names if DEX_NAME.fullmatch(name))
    evidence = {
        "classDescriptors": list(DRIVER_DESCRIPTORS),
        "unmappedClassIds": {},
    }
    result["driverEvidence"] = evidence
    if not dex_names:
        errors.append("missing classes*.dex for compiled private driver evidence")
        return
    dex_blobs = [archive.read(name) for name in dex_names]
    for descriptor in DRIVER_DESCRIPTORS:
        needle = descriptor.encode("ascii")
        if any(needle in blob for blob in dex_blobs):
            evidence["unmappedClassIds"][descriptor] = "classes.dex"
        else:
            errors.append(
                "missing compiled private driver evidence in classes*.dex: " + descriptor
            )


def inspect_apk(apk_path, abi: str) -> dict:
    """Return the gate result for one APK; never writes any file."""
    path = Path(apk_path)
    result = {
        "ok": False,
        # A static bundle gate can never prove the runtime actually ran.
        "runtimeVerified": False,
        "abi": abi,
        "apk": {"path": str(path)},
        "errors": [],
        "warnings": [],
    }
    errors = result["errors"]
    try:
        result["apk"]["bytes"] = path.stat().st_size
        with path.open("rb") as handle:
            result["apk"]["sha256"] = _sha256_stream(handle)
    except OSError as error:
        errors.append(f"cannot read APK {path}: {error}")
        return result

    try:
        with zipfile.ZipFile(path) as archive:
            infos = archive.infolist()
            names = {info.filename for info in infos}
            manifest = None
            if MANIFEST_ENTRY in names:
                try:
                    manifest = json.loads(
                        archive.read(MANIFEST_ENTRY).decode("utf-8")
                    )
                except (UnicodeDecodeError, json.JSONDecodeError):
                    manifest = None
            _verify_manifest(archive, names, abi, result)
            if isinstance(manifest, dict):
                _verify_native_libs(archive, manifest, names, abi, result)
                _verify_licenses(manifest, names, errors)
            _verify_storage(infos, errors)
            _verify_driver_evidence(archive, names, errors, result)
    except (zipfile.BadZipFile, OSError) as error:
        errors.append(f"cannot read APK zip {path}: {error}")
        return result
    result["ok"] = not errors
    return result


def main(argv=None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("apk", help="path to the final private integration APK")
    parser.add_argument(
        "--abi",
        required=True,
        choices=SUPPORTED_ABIS,
        help="single ABI this APK must carry the DSH runtime for",
    )
    args = parser.parse_args(argv)
    result = inspect_apk(args.apk, args.abi)
    print(json.dumps(result, ensure_ascii=False, indent=2))
    if not result["ok"]:
        for line in result["errors"]:
            print(f"verify_private_dsh_apk: FAIL {line}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
