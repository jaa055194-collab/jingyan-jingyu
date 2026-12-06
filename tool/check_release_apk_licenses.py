#!/usr/bin/env python3
"""Release APK licence/model boundary check (Runbook W-10).

Fails when a release APK contains a Live2D model file or the official Cubism
Core, or when the third-party licence texts that must ship with the app are
missing. PurismCore (the compatible runtime) is allowed and expected to carry
its own LICENSE; project LICENSE travels with the source archive, not the APK.

Usage:
  python tool/check_release_apk_licenses.py <apk-or-directory> [...] \
      [--report reports/apk-licenses.json]

Exit codes: 0 ok, 1 violation, 2 usage/IO error.
"""
from __future__ import annotations

import argparse
import glob
import json
import os
import sys
import zipfile

# Model bytes and the official Live2D Cubism Core must never be redistributed.
FORBIDDEN_NAME_PARTS = (
    ".moc3",
    "live2dcubismcore",
)
# Licence texts that are packaged into the Android app today.
FLUTTER_ASSET_ENTRIES = (
    "assets/licenses/llama_runtime.txt",
    "assets/licenses/qwen2.5.txt",
)
REQUIRED_ENTRIES = (
    *FLUTTER_ASSET_ENTRIES,
    "assets/live2d/viewer/vrm/vendor/LICENSE-three.txt",
    "assets/live2d/viewer/vrm/vendor/LICENSE-three-vrm.txt",
)
REPORT_ENTRIES = (
    "LICENSE",
    "assets/live2d/viewer/vrm/vendor/LICENSE-three.txt",
    "assets/live2d/viewer/vrm/vendor/LICENSE-three-vrm.txt",
    "assets/live2d/viewer/runtime/purismcore/LICENSE",
)
FLUTTER_ASSET_PREFIX = "assets/flutter_assets/"


def apk_paths(args: list[str]) -> list[str]:
    paths: list[str] = []
    for arg in args:
        if os.path.isdir(arg):
            paths.extend(sorted(glob.glob(os.path.join(arg, "*.apk"))))
        else:
            paths.append(arg)
    return paths


def check_apk(path: str) -> dict:
    result = {
        "apk": os.path.basename(path),
        "ok": True,
        "forbidden": [],
        "missingRequired": [],
        "licensesFound": [],
        "entryCount": 0,
    }
    try:
        with zipfile.ZipFile(path) as apk:
            names = apk.namelist()
    except (OSError, zipfile.BadZipFile) as error:
        result["ok"] = False
        result["error"] = f"cannot read APK: {error.__class__.__name__}"
        return result
    result["entryCount"] = len(names)
    lowered = {name.lower() for name in names}
    for name in names:
        low = name.lower()
        if any(part in low for part in FORBIDDEN_NAME_PARTS):
            result["forbidden"].append(name)
    for required in REQUIRED_ENTRIES:
        accepted = {required.lower()}
        if required in FLUTTER_ASSET_ENTRIES:
            accepted.add(FLUTTER_ASSET_PREFIX + required.lower())
        if lowered.isdisjoint(accepted):
            result["missingRequired"].append(required)
    for entry in REPORT_ENTRIES:
        if entry.lower() in lowered:
            result["licensesFound"].append(entry)
    result["ok"] = not result["forbidden"] and not result["missingRequired"]
    return result


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("paths", nargs="+", help="APK files or directories")
    parser.add_argument("--report", help="write a JSON report to this path")
    args = parser.parse_args(argv)

    paths = apk_paths(args.paths)
    if not paths:
        print("check_release_apk_licenses: no APK found", file=sys.stderr)
        return 2
    results = [check_apk(path) for path in paths]
    failed = [item for item in results if not item["ok"]]
    summary = {
        "status": "ok" if not failed else "fail",
        "checked": len(results),
        "failed": len(failed),
        "apks": results,
    }
    if args.report:
        report_dir = os.path.dirname(os.path.abspath(args.report))
        os.makedirs(report_dir, exist_ok=True)
        with open(args.report, "w", encoding="utf-8") as handle:
            json.dump(summary, handle, ensure_ascii=False, indent=2)
    print(json.dumps(summary, ensure_ascii=False))
    if failed:
        for item in failed:
            print(
                "check_release_apk_licenses: FAIL "
                f"{item['apk']} forbidden={item['forbidden']} "
                f"missing={item['missingRequired']}",
                file=sys.stderr,
            )
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
