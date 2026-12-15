#!/usr/bin/env python3
"""Close the Android release gate after the license report is generated.

The expected ABI artifacts are derived from the Flutter target platforms passed
to the release build. Every expected APK/AAB must be present and covered by the
per-file license report; stale or extra APK/AAB files fail the gate. Only a
complete, passing set gets a SHA256SUMS manifest. Signature verification stays
in the workflow (apksigner/keytool/jarsigner); its provenance files are inputs
to this manifest, not inferred from the resource report.

Usage:
  python tool/verify_android_release_artifacts.py <artifacts-dir> \
      --target-platforms android-arm,android-arm64,android-x64 \
      --license-report apk-licenses.json \
      --include APK-PROVENANCE.txt --include AAB-PROVENANCE.txt \
      --checksums SHA256SUMS

Exit codes: 0 ok, 1 gate violation, 2 usage error.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import sys
from pathlib import Path

TARGET_PLATFORM_ABIS = {
    "android-arm": "armeabi-v7a",
    "android-arm64": "arm64-v8a",
    "android-x64": "x86_64",
}
BUNDLE_NAME = "app-release.aab"
UNIVERSAL_NAME = "app-release.apk"
ARTIFACT_SUFFIXES = {".apk", ".aab"}


class GateError(Exception):
    """One or more release artifacts or records failed the gate."""


def _inside(root: Path, value: str, label: str) -> tuple[Path, str]:
    candidate = Path(value)
    if not candidate.is_absolute():
        candidate = root / candidate
    resolved = candidate.resolve()
    try:
        relative = resolved.relative_to(root)
    except ValueError as error:
        raise GateError(f"{label} must be inside {root}: {value}") from error
    return resolved, relative.as_posix()


def _sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        for chunk in iter(lambda: handle.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def parse_target_platforms(values: list[str]) -> list[str]:
    platforms: list[str] = []
    for value in values:
        for platform in value.split(","):
            platform = platform.strip()
            if not platform:
                continue
            if platform not in TARGET_PLATFORM_ABIS:
                known = ", ".join(sorted(TARGET_PLATFORM_ABIS))
                raise GateError(
                    f"unsupported Flutter Android target platform: {platform} "
                    f"(expected one of {known})"
                )
            if platform in platforms:
                raise GateError(
                    f"duplicate Flutter Android target platform: {platform}"
                )
            platforms.append(platform)
    if not platforms:
        raise GateError("at least one --target-platforms value is required")
    return platforms


def expected_artifacts(target_platforms: list[str]) -> list[str]:
    return [
        BUNDLE_NAME,
        UNIVERSAL_NAME,
        *[
            f"app-{TARGET_PLATFORM_ABIS[platform]}-release.apk"
            for platform in target_platforms
        ],
    ]


def verify_release(
    artifacts_dir: str,
    target_platforms: list[str],
    license_report: str,
    checksums: str,
    includes: list[str],
) -> dict:
    root = Path(artifacts_dir).resolve()
    if not root.is_dir():
        raise GateError(f"release artifact directory does not exist: {root}")

    expected = expected_artifacts(target_platforms)
    actual = {
        path.name
        for path in root.iterdir()
        if path.is_file() and path.suffix.lower() in ARTIFACT_SUFFIXES
    }
    errors: list[str] = []
    for name in sorted(set(expected) - actual):
        errors.append(f"missing expected release artifact: {name}")
    for name in sorted(actual - set(expected)):
        errors.append(f"unexpected release artifact: {name}")

    report_path, report_name = _inside(root, license_report, "license report")
    try:
        report = json.loads(report_path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as error:
        raise GateError(f"cannot read license report {report_path}: {error}") from error
    if not isinstance(report, dict):
        raise GateError("license report must be a JSON object")
    if report.get("status") != "ok":
        errors.append("license report status is not ok")
    reported_items = report.get("artifacts")
    if not isinstance(reported_items, list):
        raise GateError("license report has no artifacts list")
    reported: dict[str, dict] = {}
    for item in reported_items:
        if not isinstance(item, dict) or not isinstance(item.get("file"), str):
            raise GateError("license report contains an artifact without a file name")
        name = item["file"]
        if name in reported:
            errors.append(f"license report lists duplicate artifact: {name}")
        reported[name] = item
    for name in sorted(set(expected) - set(reported)):
        errors.append(f"license report does not cover required artifact: {name}")
    for name in sorted(set(reported) - set(expected)):
        errors.append(f"license report covers unexpected artifact: {name}")
    for name in sorted(set(expected) & set(reported)):
        item = reported[name]
        if not item.get("ok"):
            errors.append(f"license/resource gate failed for: {name}")
        expected_kind = "aab" if name.endswith(".aab") else "apk"
        if item.get("kind") != expected_kind:
            errors.append(
                f"license report has wrong kind for {name}: {item.get('kind')!r}"
            )

    manifest_files: dict[str, Path] = {report_name: report_path}
    for item_name in includes:
        include_path, include_name = _inside(root, item_name, "checksum input")
        if not include_path.is_file():
            errors.append(f"missing checksum input: {item_name}")
        else:
            manifest_files[include_name] = include_path
    for name in expected:
        artifact_path = root / name
        if not artifact_path.is_file():
            continue
        if artifact_path.stat().st_size == 0:
            errors.append(f"release artifact is empty: {name}")
        manifest_files[name] = artifact_path

    checksum_path, _ = _inside(root, checksums, "checksum manifest")
    if checksum_path in manifest_files.values():
        errors.append("checksum manifest cannot include itself")
    if errors:
        raise GateError("\n".join(errors))

    lines = [
        f"{_sha256(manifest_files[name])}  {name}"
        for name in sorted(manifest_files)
    ]
    checksum_path.write_text("\n".join(lines) + "\n", encoding="utf-8", newline="\n")
    abis = [TARGET_PLATFORM_ABIS[platform] for platform in target_platforms]
    return {
        "status": "ok",
        "artifacts": sorted(expected),
        "abis": abis,
        "checksums": sorted(manifest_files),
    }


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("artifacts", help="directory containing release artifacts")
    parser.add_argument(
        "--target-platforms",
        action="append",
        required=True,
        help="Flutter Android target platforms (comma-separated, repeatable)",
    )
    parser.add_argument(
        "--license-report",
        required=True,
        help="per-file report from check_release_apk_licenses.py",
    )
    parser.add_argument(
        "--include",
        action="append",
        default=[],
        help="additional file inside the artifact directory to cover in SHA256SUMS",
    )
    parser.add_argument(
        "--checksums",
        required=True,
        help="SHA256SUMS path inside the artifact directory",
    )
    args = parser.parse_args(argv)
    try:
        platforms = parse_target_platforms(args.target_platforms)
        result = verify_release(
            args.artifacts,
            platforms,
            args.license_report,
            args.checksums,
            args.include,
        )
    except GateError as error:
        for line in str(error).splitlines():
            print(f"verify_android_release_artifacts: FAIL {line}", file=sys.stderr)
        return 1
    print(json.dumps(result, ensure_ascii=False))
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
