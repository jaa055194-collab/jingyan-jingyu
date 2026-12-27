#!/usr/bin/env python3
"""Collect and verify an UNSIGNED Android release artifact set (owner "no signing" rule).

Unsigned release artifacts are NON-DISTRIBUTABLE: Android will not install an
unsigned APK, and an AAB must be signed before Play/upload. This tool therefore:
  1. copies the expected AAB, universal APK and target-ABI APKs into canonical
     names in one clean output directory (rejecting missing or extra sets),
  2. PROVES nothing is signed or debug-signed:
       - every APK fails `apksigner verify` (exit != 0) and has no v1 signature
         entries under META-INF,
       - the AAB has no META-INF *.SF/*.RSA/*.DSA/*.EC signature entries,
  3. runs the existing license/resource gate and the existing ABI coverage +
     SHA256SUMS gate over artifacts, license report and provenance.

Usage:
  python tool/verify_unsigned_release.py \
      --apk-dir apps/client_flutter/build/app/outputs/flutter-apk \
      --bundle apps/client_flutter/build/app/outputs/bundle/release/app-release.aab \
      --output-dir unsigned-out \
      --target-platforms android-arm,android-arm64,android-x64 \
      --commit <sha> --run-id <id>

Exit codes: 0 ok, 1 gate violation, 2 usage error.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import shutil
import subprocess
import sys
import zipfile
from datetime import datetime, timezone
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "tool"))

from verify_android_release_artifacts import (  # noqa: E402
    TARGET_PLATFORM_ABIS,
    GateError,
    expected_artifacts,
    parse_target_platforms,
    verify_release,
)

PROVENANCE_NAME = "UNSIGNED-RELEASE-PROVENANCE.json"
PROVENANCE_TXT_NAME = "UNSIGNED-RELEASE-NOTICE.txt"
SIGNATURE_SUFFIXES = (".sf", ".rsa", ".dsa", ".ec")
NON_DISTRIBUTABLE_NOTICE = (
    "UNSIGNED RELEASE ARTIFACTS — DO NOT DISTRIBUTE OR INSTALL.\n"
    "These artifacts were built WITHOUT a signing key per the release owner's\n"
    "'no signing' directive. Android refuses to install unsigned APKs, and the\n"
    "AAB is unsigned for store upload. They exist to verify build integrity,\n"
    "ABI coverage, resource/licensing gates, version metadata and SHA-256\n"
    "checksums only. Any real release still requires signing with the protected\n"
    "release keystore (see android/RELEASE_SIGNING.md, audit A-05).\n"
)


def _is_signature_entry(name: str) -> bool:
    upper = name.upper()
    if not upper.startswith("META-INF/"):
        return False
    base = upper[len("META-INF/"):]
    if "/" in base or base == "MANIFEST.MF":
        return False
    if base.startswith("SIG-"):
        return True
    return base.lower().endswith(SIGNATURE_SUFFIXES)


def assert_zip_unsigned(path: Path, kind: str) -> None:
    try:
        with zipfile.ZipFile(path) as archive:
            bad = [n for n in archive.namelist() if _is_signature_entry(n)]
    except zipfile.BadZipFile as error:
        raise GateError(f"{kind} is not a valid zip archive: {path.name}") from error
    if bad:
        raise GateError(
            f"{kind} contains JAR signature entries ({', '.join(sorted(bad)[:5])}); "
            "refusing to call it unsigned"
        )


def _apk_has_v1_signature_entries(path: Path) -> list[str]:
    with zipfile.ZipFile(path) as archive:
        return [n for n in archive.namelist() if _is_signature_entry(n)]


def _apksigner_command(apksigner: str) -> list[str]:
    # Allow a Python script for cross-platform tests; real CI passes the
    # SDK's apksigner executable (or apksigner.bat on Windows).
    if apksigner.lower().endswith(".py"):
        return [sys.executable, apksigner]
    return [apksigner]


def assert_apk_unsigned(path: Path, apksigner: str) -> None:
    # apksigner verifies both v1 and v2/v3+ APK signatures. An unsigned APK
    # exits non-zero with no signer certificate; a signed APK exits 0 and is
    # rejected here because this pipeline must never emit signed artifacts.
    if _apk_has_v1_signature_entries(path):
        raise GateError(f"APK contains v1 JAR signature entries: {path.name}")
    proc = subprocess.run(
        [*_apksigner_command(apksigner), "verify", "--print-certs", str(path)],
        capture_output=True,
        text=True,
        encoding="utf-8",
        errors="replace",
    )
    combined = (proc.stdout or "") + (proc.stderr or "")
    if proc.returncode == 0:
        raise GateError(
            f"APK is signed (apksigner verify succeeded): {path.name}; "
            "unsigned pipeline forbids signed output"
        )
    if "Android Debug" in combined:
        raise GateError(f"APK carries an Android Debug signer: {path.name}")


def _sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        for chunk in iter(lambda: handle.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def find_split_apk(apk_dir: Path, abi: str) -> Path:
    candidates = sorted(
        p for p in apk_dir.glob(f"app-{abi}-release*.apk") if p.is_file()
    )
    if len(candidates) != 1:
        raise GateError(
            f"expected exactly one release APK for ABI {abi} under {apk_dir}, "
            f"found {len(candidates)}"
        )
    return candidates[0]


def collect_outputs(
    apk_dir: Path,
    bundle: Path,
    output_dir: Path,
    target_platforms: list[str],
) -> dict[str, Path]:
    if not apk_dir.is_dir():
        raise GateError(f"flutter-apk build output directory missing: {apk_dir}")
    if not bundle.is_file():
        raise GateError(f"release AAB not found: {bundle}")
    sources: dict[str, Path] = {"app-release.aab": bundle}
    universal_candidates = sorted(
        p for p in apk_dir.glob("app-release*.apk") if p.is_file()
    )
    if len(universal_candidates) != 1:
        raise GateError(
            "expected exactly one universal release APK (app-release*.apk), found "
            f"{len(universal_candidates)}"
        )
    sources["app-release.apk"] = universal_candidates[0]
    for platform in target_platforms:
        abi = TARGET_PLATFORM_ABIS[platform]
        sources[f"app-{abi}-release.apk"] = find_split_apk(apk_dir, abi)

    allowed_sources = {p.resolve() for p in sources.values()}
    unexpected = [
        p.name
        for p in sorted(apk_dir.glob("app-*-release*.apk"))
        if p.is_file() and p.resolve() not in allowed_sources
    ]
    if unexpected:
        raise GateError(
            f"unexpected release APKs in build output (not in target platforms): "
            f"{', '.join(unexpected)}"
        )

    expected = set(expected_artifacts(target_platforms))
    if set(sources) != expected:
        raise GateError("collected artifact set does not match expected ABI set")

    resolved_out = output_dir.resolve()
    resolved_apk_dir = apk_dir.resolve()
    if (
        resolved_out == resolved_apk_dir
        or resolved_out in resolved_apk_dir.parents
        or resolved_apk_dir in resolved_out.parents
    ):
        raise GateError(
            "output-dir must not be or contain the build apk-dir "
            f"(output={resolved_out}, apk-dir={resolved_apk_dir})"
        )
    if output_dir.exists():
        shutil.rmtree(output_dir)
    output_dir.mkdir(parents=True)
    for name in sorted(sources):
        shutil.copy2(sources[name], output_dir / name)
    # Reject any unexpected artifact files (e.g. stale outputs copied by caller).
    present = {
        p.name
        for p in output_dir.iterdir()
        if p.is_file() and p.suffix.lower() in {".apk", ".aab"}
    }
    if present != expected:
        raise GateError(f"output artifact set mismatch: {sorted(present)}")
    return {name: output_dir / name for name in sorted(sources)}


def verify_unsigned_set(
    *,
    apk_dir: str,
    bundle: str,
    output_dir: str,
    target_platforms_raw: list[str],
    apksigner: str,
    commit: str,
    run_id: str,
    python_exe: str = sys.executable,
) -> dict:
    platforms = parse_target_platforms(target_platforms_raw)
    out = Path(output_dir).resolve()
    artifacts = collect_outputs(
        Path(apk_dir).resolve(), Path(bundle).resolve(), out, platforms
    )
    for name, path in artifacts.items():
        if path.stat().st_size == 0:
            raise GateError(f"artifact is empty: {name}")
        if name.endswith(".apk"):
            assert_apk_unsigned(path, apksigner)
        else:
            assert_zip_unsigned(path, "AAB")

    license_script = ROOT / "tool" / "check_release_apk_licenses.py"
    license_report = out / "apk-licenses.json"
    proc = subprocess.run(
        [
            python_exe,
            str(license_script),
            str(out),
            "--report",
            str(license_report),
        ],
        cwd=str(ROOT),
        capture_output=True,
        text=True,
        encoding="utf-8",
    )
    if proc.returncode != 0:
        raise GateError(
            "license/resource gate failed for unsigned set: "
            + (proc.stderr or proc.stdout or "")[-2000:]
        )

    notice_path = out / PROVENANCE_TXT_NAME
    notice_path.write_text(NON_DISTRIBUTABLE_NOTICE, encoding="utf-8")

    provenance = {
        "mode": "unsigned-release",
        "distributable": False,
        "installable": False,
        "signingConfig": None,
        "commit": commit,
        "runId": run_id,
        "generatedAt": datetime.now(timezone.utc).isoformat(),
        "targetPlatforms": platforms,
        "artifacts": [
            {
                "file": name,
                "sha256": _sha256(path),
                "bytes": path.stat().st_size,
                "unsigned": True,
            }
            for name, path in artifacts.items()
        ],
    }
    provenance_path = out / PROVENANCE_NAME
    provenance_path.write_text(
        json.dumps(provenance, ensure_ascii=False, indent=2) + "\n",
        encoding="utf-8",
    )

    result = verify_release(
        str(out),
        platforms,
        license_report.name,
        "SHA256SUMS",
        [PROVENANCE_NAME, PROVENANCE_TXT_NAME],
    )
    result["unsigned"] = True
    result["distributable"] = False
    return result


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--apk-dir", required=True)
    parser.add_argument("--bundle", required=True)
    parser.add_argument("--output-dir", required=True)
    parser.add_argument("--target-platforms", action="append", required=True)
    parser.add_argument("--apksigner", required=True)
    parser.add_argument("--commit", default="")
    parser.add_argument("--run-id", default="")
    args = parser.parse_args(argv)
    try:
        result = verify_unsigned_set(
            apk_dir=args.apk_dir,
            bundle=args.bundle,
            output_dir=args.output_dir,
            target_platforms_raw=args.target_platforms,
            apksigner=args.apksigner,
            commit=args.commit,
            run_id=args.run_id,
        )
    except GateError as error:
        for line in str(error).splitlines():
            print(f"verify_unsigned_release: FAIL {line}", file=sys.stderr)
        return 1
    print(json.dumps(result, ensure_ascii=False))
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
