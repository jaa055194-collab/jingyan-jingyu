#!/usr/bin/env python3
"""Report APK size by release-relevant content groups using only the stdlib."""

from __future__ import annotations

import argparse
import hashlib
import json
import re
import sys
import zipfile
from pathlib import Path, PurePosixPath


def _group(name: str) -> str:
    parts = PurePosixPath(name).parts
    lower = name.lower()
    basename = parts[-1].lower() if parts else ""
    if len(parts) >= 3 and parts[0] == "lib":
        return f"native/{parts[1]}"
    if (
        "/notices" in lower
        or "/licenses/" in lower
        or basename.startswith("license")
        or basename.startswith("notice")
    ):
        return "licenses"
    if "/live2d/" in lower or "/vrm/" in lower or "/three" in lower:
        return "three-vrm"
    if lower.startswith("assets/flutter_assets/"):
        return "flutter-assets"
    if re.fullmatch(r"classes\d*\.dex", basename):
        return "dex"
    if basename == "resources.arsc" or lower.startswith("res/") or basename == "androidmanifest.xml":
        return "resources"
    return "other"


def _sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as source:
        for chunk in iter(lambda: source.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def analyze_apk(path: Path) -> dict:
    """Return descriptive metrics; no size budget is invented by this tool."""
    groups: dict[str, dict[str, int]] = {}
    with zipfile.ZipFile(path) as archive:
        entries = archive.infolist()
        for entry in entries:
            if entry.is_dir():
                continue
            name = _group(entry.filename)
            row = groups.setdefault(
                name, {"entries": 0, "compressedBytes": 0, "uncompressedBytes": 0}
            )
            row["entries"] += 1
            row["compressedBytes"] += entry.compress_size
            row["uncompressedBytes"] += entry.file_size

    ordered = [groups[key] | {"group": key} for key in sorted(groups)]
    total = {
        "entries": sum(row["entries"] for row in ordered),
        "compressedBytes": sum(row["compressedBytes"] for row in ordered),
        "uncompressedBytes": sum(row["uncompressedBytes"] for row in ordered),
    }
    return {
        "schemaVersion": 1,
        "apk": path.name,
        "sha256": _sha256(path),
        # A baseline is descriptive until the project approves a release budget.
        "status": "CHECK",
        "budget": None,
        "total": total,
        "groups": ordered,
    }


def _mib(value: int) -> str:
    return f"{value / (1024 * 1024):.3f}"


def summary_markdown(data: dict) -> str:
    total = data["total"]
    lines = [
        "# APK size report",
        "",
        f"- APK: `{data['apk']}`",
        f"- SHA-256: `{data['sha256']}`",
        f"- Status: **{data['status']}** (baseline only; no approved size budget)",
        f"- Entries: {total['entries']}",
        f"- Compressed bytes in ZIP entries: {total['compressedBytes']} ({_mib(total['compressedBytes'])} MiB)",
        f"- Uncompressed bytes: {total['uncompressedBytes']} ({_mib(total['uncompressedBytes'])} MiB)",
        "",
        "APK bytes, signing and provenance are separate checks; this report does not assert them.",
        "",
        "| Group | Entries | Compressed MiB | Uncompressed MiB |",
        "|---|---:|---:|---:|",
    ]
    for row in data["groups"]:
        lines.append(
            f"| {row['group']} | {row['entries']} | {_mib(row['compressedBytes'])} | {_mib(row['uncompressedBytes'])} |"
        )
    lines.append("")
    return "\n".join(lines)


class ReportExistsError(Exception):
    pass


def write_reports(data: dict, output: Path) -> None:
    if (output / "result.json").exists() or (output / "summary.md").exists():
        raise ReportExistsError("refusing to overwrite existing APK report files")
    output.mkdir(parents=True, exist_ok=True)
    (output / "result.json").write_text(
        json.dumps(data, ensure_ascii=False, indent=2) + "\n", encoding="utf-8"
    )
    (output / "summary.md").write_text(summary_markdown(data), encoding="utf-8")


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("apk", type=Path)
    parser.add_argument("--out-dir", required=True, type=Path)
    args = parser.parse_args(argv)
    try:
        data = analyze_apk(args.apk)
    except (OSError, zipfile.BadZipFile, zipfile.LargeZipFile) as error:
        print(f"error: input is not a readable, valid ZIP/APK: {error}", file=sys.stderr)
        return 2
    try:
        write_reports(data, args.out_dir)
    except (ReportExistsError, OSError) as error:
        print(f"error: {error}", file=sys.stderr)
        return 2
    print(json.dumps(data, ensure_ascii=False))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
