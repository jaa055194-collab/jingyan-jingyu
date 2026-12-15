#!/usr/bin/env python3
"""Stage the built Android APK for the host's app-update directory (P3-03).

The host serves app updates from files named
``<prefix>-<versionName>+<versionCode>.apk`` and ignores everything else,
including ``app-release.apk`` and unfinished ``.part`` files.  This tool derives
that name from the *actual* built APK instead of a manual rename:

1. read ``versionCode`` / ``versionName`` / ``package`` from the binary
   ``AndroidManifest.xml`` inside the APK (pure Python standard library; no
   Android SDK, aapt or apkanalyzer);
2. cross-check the version against ``apps/client_flutter/pubspec.yaml`` (or an
   explicit ``--expected-version``) and refuse version mismatches, incomplete
   ``.part``/corrupt/too-small APKs, and versioned source names that disagree
   with the manifest;
3. write the host-conformant copy atomically (``.part`` -> rename) and a
   machine-readable delivery manifest (also atomic).

The manifest is a delivery/audit record; the host only reads APK file names.

Usage:
  python tool/stage_app_update_release.py <apk> --output-dir <dir> \\
      [--pubspec apps/client_flutter/pubspec.yaml | --expected-version 1.1.0+8] \\
      [--prefix jingyu] [--manifest <path>] [--source <label>] \\
      [--commit <sha>] [--run-id <id>] [--expected-package <name>]

Exit codes: 0 staged, 1 validation/staging failure, 2 usage error.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import struct
import sys
import zipfile
import zlib
from datetime import datetime, timezone
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[1]
DEFAULT_PUBSPEC = REPO_ROOT / "apps/client_flutter/pubspec.yaml"
DEFAULT_PREFIX = "jingyu"
MANIFEST_NAME = "app-update-manifest.json"
MAX_MANIFEST_BYTES = 16 * 1024 * 1024
# DirectoryAppReleaseStore ignores files smaller than this as placeholders.
MIN_HOST_APK_BYTES = 1024

# Mirrors parseAppReleaseFileName() in apps/host/lib/src/app_update/app_release.dart.
HOST_NAME_PATTERN = re.compile(
    r"^.+-(\d+(?:\.\d+){1,3}(?:[-_][0-9A-Za-z][0-9A-Za-z.-]*)?)\+(\d+)\.apk$"
)
VERSION_NAME_PATTERN = re.compile(
    r"^\d+(?:\.\d+){1,3}(?:[-_][0-9A-Za-z][0-9A-Za-z.-]*)?$"
)
PREFIX_PATTERN = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]*$")

RES_XML_TYPE = 0x0003
RES_STRING_POOL_TYPE = 0x0001
RES_XML_RESOURCE_MAP_TYPE = 0x0180
RES_XML_START_ELEMENT_TYPE = 0x0102
NO_INDEX = 0xFFFFFFFF
TYPE_STRING = 0x03
TYPE_INT_DEC = 0x10
TYPE_INT_HEX = 0x11
VERSION_CODE_RES_ID = 0x0101021B
VERSION_NAME_RES_ID = 0x0101021C
UTF8_FLAG = 0x100


class ReleaseStagingError(Exception):
    """A source APK cannot be staged under the host release contract."""


def parse_release_file_name(file_name: str) -> tuple[str, int] | None:
    """Parse the host's ``<prefix>-<versionName>+<versionCode>.apk`` name.

    The rules mirror ``apps/host/lib/src/app_update/app_release.dart`` so the
    tool can reject a source file whose versioned name disagrees with its
    embedded manifest.
    """
    if (
        not file_name
        or len(file_name) > 128
        or "/" in file_name
        or "\\" in file_name
        or "\x00" in file_name
        or file_name.startswith(".")
        or ".." in file_name
    ):
        return None
    match = HOST_NAME_PATTERN.fullmatch(file_name)
    if match is None:
        return None
    version_name = match.group(1)
    version_code = int(match.group(2))
    if version_code < 1:
        return None
    return version_name, version_code


def parse_version_spec(value: str, label: str) -> tuple[str, int]:
    raw = value.strip()
    if len(raw) >= 2 and raw[0] == raw[-1] and raw[0] in {"'", '"'}:
        raw = raw[1:-1]
    match = re.fullmatch(r"(.+)\+(\d+)", raw)
    if match is None:
        raise ReleaseStagingError(
            f"{label} must look like <versionName>+<versionCode>: {value!r}"
        )
    version_name = match.group(1)
    version_code = int(match.group(2))
    if version_code < 1 or VERSION_NAME_PATTERN.fullmatch(version_name) is None:
        raise ReleaseStagingError(
            f"{label} is not a valid host version name/version code: {value!r}"
        )
    return version_name, version_code


def read_pubspec_version(path: Path) -> tuple[str, int]:
    try:
        text = path.read_text(encoding="utf-8")
    except OSError as error:
        raise ReleaseStagingError(
            f"cannot read pubspec.yaml: {path}: {error}"
        ) from error
    for raw_line in text.splitlines():
        line = raw_line.strip()
        if not line or line.startswith("#"):
            continue
        match = re.match(r"^version:\s*(\S+)", line)
        if match is not None:
            return parse_version_spec(
                match.group(1), f"pubspec.yaml version ({path})"
            )
    raise ReleaseStagingError(f"no version: line found in {path}")


def _need(data: bytes, offset: int, size: int) -> None:
    if offset < 0 or size < 0 or offset + size > len(data):
        raise ReleaseStagingError("truncated AndroidManifest.xml")


def _read_utf8_length(data: bytes, position: int, end: int) -> tuple[int, int]:
    if position >= end:
        raise ReleaseStagingError("truncated UTF-8 string length")
    first = data[position]
    position += 1
    if first & 0x80:
        if position >= end:
            raise ReleaseStagingError("truncated UTF-8 string length")
        value = ((first & 0x7F) << 8) | data[position]
        position += 1
    else:
        value = first
    return value, position


def _read_utf16_length(data: bytes, position: int, end: int) -> tuple[int, int]:
    if position + 2 > end:
        raise ReleaseStagingError("truncated UTF-16 string length")
    first = struct.unpack_from("<H", data, position)[0]
    position += 2
    if first & 0x8000:
        if position + 2 > end:
            raise ReleaseStagingError("truncated UTF-16 string length")
        second = struct.unpack_from("<H", data, position)[0]
        position += 2
        value = ((first & 0x7FFF) << 16) | second
    else:
        value = first
    return value, position


def _decode_string_pool(
    data: bytes, chunk_offset: int, header_size: int, chunk_size: int
) -> list[str]:
    end = chunk_offset + chunk_size
    if header_size < 28 or chunk_offset + 28 > end:
        raise ReleaseStagingError("truncated AXML string pool")
    (
        string_count,
        style_count,
        flags,
        strings_start,
        _styles_start,
    ) = struct.unpack_from("<IIIII", data, chunk_offset + 8)
    offsets_size = 4 * (string_count + style_count)
    if chunk_offset + header_size + offsets_size > end:
        raise ReleaseStagingError("truncated AXML string pool offsets")
    if strings_start < header_size + offsets_size:
        raise ReleaseStagingError("invalid AXML string pool offsets")
    data_start = chunk_offset + strings_start
    if data_start > end:
        raise ReleaseStagingError("invalid AXML string pool data start")
    offsets = struct.unpack_from(
        f"<{string_count}I", data, chunk_offset + header_size
    )
    utf8 = bool(flags & UTF8_FLAG)
    strings: list[str] = []
    for offset in offsets:
        position = data_start + offset
        if position >= end:
            raise ReleaseStagingError("AXML string offset out of range")
        if utf8:
            _units, position = _read_utf8_length(data, position, end)
            byte_length, position = _read_utf8_length(data, position, end)
            _need(data, position, byte_length)
            try:
                value = data[position : position + byte_length].decode("utf-8")
            except UnicodeDecodeError as error:
                raise ReleaseStagingError(
                    "invalid UTF-8 string in AXML string pool"
                ) from error
        else:
            units, position = _read_utf16_length(data, position, end)
            byte_length = units * 2
            _need(data, position, byte_length)
            try:
                value = data[position : position + byte_length].decode(
                    "utf-16-le"
                )
            except UnicodeDecodeError as error:
                raise ReleaseStagingError(
                    "invalid UTF-16 string in AXML string pool"
                ) from error
        strings.append(value)
    return strings


def _typed_value(
    strings: list[str],
    raw_value_index: int,
    data_type: int,
    typed_data: int,
    key: str,
) -> object:
    if data_type == TYPE_STRING:
        if typed_data >= len(strings):
            raise ReleaseStagingError(f"{key} string index out of range")
        return strings[typed_data]
    if data_type in (TYPE_INT_DEC, TYPE_INT_HEX):
        return int(typed_data)
    if raw_value_index != NO_INDEX and raw_value_index < len(strings):
        return strings[raw_value_index]
    raise ReleaseStagingError(
        f"unsupported AndroidManifest.xml attribute type for {key}: 0x{data_type:02x}"
    )


def _parse_start_element(
    data: bytes,
    chunk_offset: int,
    chunk_size: int,
    strings: list[str],
    resource_ids: list[int],
) -> tuple[str, dict[str, object]]:
    end = chunk_offset + chunk_size
    if chunk_offset + 36 > end:
        raise ReleaseStagingError("truncated AXML start element")
    name_index = struct.unpack_from("<I", data, chunk_offset + 20)[0]
    attribute_start = struct.unpack_from("<H", data, chunk_offset + 24)[0]
    attribute_size = struct.unpack_from("<H", data, chunk_offset + 26)[0]
    attribute_count = struct.unpack_from("<H", data, chunk_offset + 28)[0]
    if attribute_size < 20:
        raise ReleaseStagingError("invalid AXML attribute size")
    attributes_base = chunk_offset + 16 + attribute_start
    if attributes_base + attribute_count * attribute_size > end:
        raise ReleaseStagingError("truncated AXML attributes")
    element_name = (
        strings[name_index] if name_index < len(strings) else ""
    )
    attributes: dict[str, object] = {}
    for position in range(attribute_count):
        base = attributes_base + position * attribute_size
        attribute_name_index = struct.unpack_from("<I", data, base + 4)[0]
        raw_value_index = struct.unpack_from("<I", data, base + 8)[0]
        data_type = data[base + 15]
        typed_data = struct.unpack_from("<I", data, base + 16)[0]
        resource_id = (
            resource_ids[attribute_name_index]
            if attribute_name_index < len(resource_ids)
            else 0
        )
        attribute_name = (
            strings[attribute_name_index]
            if attribute_name_index < len(strings)
            else ""
        )
        if resource_id == VERSION_CODE_RES_ID or attribute_name == "versionCode":
            key = "versionCode"
        elif resource_id == VERSION_NAME_RES_ID or attribute_name == "versionName":
            key = "versionName"
        elif attribute_name == "package":
            key = "package"
        else:
            continue
        attributes[key] = _typed_value(
            strings,
            raw_value_index,
            data_type,
            typed_data,
            key,
        )
    return element_name, attributes


def parse_axml_manifest(data: bytes) -> dict[str, object]:
    """Extract packageName/versionName/versionCode from binary AXML bytes."""
    if len(data) < 8:
        raise ReleaseStagingError("AndroidManifest.xml is too short")
    chunk_type, header_size, file_size = struct.unpack_from("<HHI", data, 0)
    if chunk_type != RES_XML_TYPE:
        raise ReleaseStagingError(
            "AndroidManifest.xml is not a binary AXML document"
        )
    if header_size < 8 or header_size > file_size or file_size > len(data):
        raise ReleaseStagingError(
            "AndroidManifest.xml is truncated or has an invalid header"
        )
    limit = file_size
    offset = header_size
    strings: list[str] | None = None
    resource_ids: list[int] = []
    manifest_attributes: dict[str, object] | None = None
    while offset + 8 <= limit:
        kind, chunk_header_size, chunk_size = struct.unpack_from(
            "<HHI", data, offset
        )
        if (
            chunk_header_size < 8
            or chunk_size < chunk_header_size
            or offset + chunk_size > limit
        ):
            raise ReleaseStagingError("AndroidManifest.xml has a truncated chunk")
        if kind == RES_STRING_POOL_TYPE and strings is None:
            strings = _decode_string_pool(
                data, offset, chunk_header_size, chunk_size
            )
        elif kind == RES_XML_RESOURCE_MAP_TYPE:
            count = (chunk_size - chunk_header_size) // 4
            if count > 0:
                resource_ids = list(
                    struct.unpack_from(
                        f"<{count}I", data, offset + chunk_header_size
                    )
                )
        elif kind == RES_XML_START_ELEMENT_TYPE:
            if strings is None:
                raise ReleaseStagingError(
                    "AndroidManifest.xml has a start element before its string pool"
                )
            element_name, attributes = _parse_start_element(
                data, offset, chunk_size, strings, resource_ids
            )
            if element_name == "manifest":
                manifest_attributes = attributes
                break
        offset += chunk_size
    if strings is None:
        raise ReleaseStagingError("AndroidManifest.xml has no string pool")
    if manifest_attributes is None:
        raise ReleaseStagingError("AndroidManifest.xml has no <manifest> element")
    return _normalise_manifest(manifest_attributes)


def _normalise_manifest(attributes: dict[str, object]) -> dict[str, object]:
    if "versionCode" not in attributes or "versionName" not in attributes:
        raise ReleaseStagingError(
            "AndroidManifest.xml <manifest> lacks android:versionCode or android:versionName"
        )
    raw_code = attributes["versionCode"]
    if isinstance(raw_code, str):
        if re.fullmatch(r"\d+", raw_code) is None:
            raise ReleaseStagingError(f"invalid android:versionCode: {raw_code!r}")
        version_code = int(raw_code)
    else:
        version_code = int(raw_code)  # type: ignore[arg-type]
    if version_code < 1:
        raise ReleaseStagingError("android:versionCode must be >= 1")
    raw_name = attributes["versionName"]
    if not isinstance(raw_name, str) or VERSION_NAME_PATTERN.fullmatch(raw_name) is None:
        raise ReleaseStagingError(
            f"android:versionName is not accepted by the host release name convention: {raw_name!r}"
        )
    raw_package = attributes.get("package")
    if raw_package is not None and not isinstance(raw_package, str):
        raise ReleaseStagingError("AndroidManifest.xml package attribute must be a string")
    return {
        "packageName": raw_package,
        "versionName": raw_name,
        "versionCode": version_code,
    }


def read_apk_version(apk_path: Path) -> dict[str, object]:
    """Read versionName/versionCode/package from an APK's AndroidManifest.xml."""
    try:
        archive = zipfile.ZipFile(apk_path)
    except (OSError, zipfile.BadZipFile) as error:
        raise ReleaseStagingError(
            "source APK is not a complete/valid ZIP archive (unfinished or corrupt): "
            f"{apk_path.name}: {error}"
        ) from error
    with archive:
        try:
            info = archive.getinfo("AndroidManifest.xml")
        except KeyError as error:
            raise ReleaseStagingError(
                f"APK has no AndroidManifest.xml: {apk_path.name}"
            ) from error
        if info.file_size > MAX_MANIFEST_BYTES:
            raise ReleaseStagingError(
                f"AndroidManifest.xml is unreasonably large ({info.file_size} bytes)"
            )
        try:
            manifest_bytes = archive.read(info)
        except (OSError, zipfile.BadZipFile, zlib.error, RuntimeError) as error:
            raise ReleaseStagingError(
                f"cannot read AndroidManifest.xml from APK: {apk_path.name}: {error}"
            ) from error
    try:
        return parse_axml_manifest(manifest_bytes)
    except ReleaseStagingError as error:
        raise ReleaseStagingError(
            f"cannot parse AndroidManifest.xml in {apk_path.name}: {error}"
        ) from error


def _sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        for chunk in iter(lambda: handle.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def stage_release(
    apk: Path,
    output_dir: Path,
    *,
    expected_version: str | None = None,
    pubspec: Path | None = None,
    prefix: str = DEFAULT_PREFIX,
    manifest_path: Path | None = None,
    source: str | None = None,
    commit: str | None = None,
    run_id: str | None = None,
    expected_package: str | None = None,
) -> dict[str, object]:
    """Validate the APK and atomically stage the versioned copy + manifest."""
    apk = Path(apk)
    output_dir = Path(output_dir)
    if not apk.exists():
        raise ReleaseStagingError(f"source APK does not exist: {apk}")
    if not apk.is_file():
        raise ReleaseStagingError(f"source APK is not a regular file: {apk}")
    if apk.name.lower().endswith(".part"):
        raise ReleaseStagingError(
            f"source APK is an unfinished .part file: {apk.name}"
        )
    if not apk.name.lower().endswith(".apk"):
        raise ReleaseStagingError(
            f"source APK must end with .apk: {apk.name}"
        )
    source_size = apk.stat().st_size
    if source_size < MIN_HOST_APK_BYTES:
        raise ReleaseStagingError(
            f"source APK is smaller than {MIN_HOST_APK_BYTES} bytes; the host ignores it: {source_size} bytes"
        )
    if (
        PREFIX_PATTERN.fullmatch(prefix) is None
        or ".." in prefix
        or len(prefix) > 64
    ):
        raise ReleaseStagingError(f"invalid release prefix: {prefix!r}")

    if expected_version is not None:
        want_name, want_code = parse_version_spec(
            expected_version, "--expected-version"
        )
        expected_label = "expected version"
    else:
        pubspec_path = Path(pubspec) if pubspec is not None else DEFAULT_PUBSPEC
        want_name, want_code = read_pubspec_version(pubspec_path)
        expected_label = f"pubspec.yaml version ({pubspec_path})"

    actual = read_apk_version(apk)
    actual_name = actual["versionName"]
    actual_code = actual["versionCode"]
    actual_label = f"{actual_name}+{actual_code}"
    if expected_package is not None and actual.get("packageName") != expected_package:
        raise ReleaseStagingError(
            f"APK package {actual.get('packageName')!r} does not match expected package {expected_package!r}"
        )
    if actual_name != want_name or actual_code != want_code:
        raise ReleaseStagingError(
            f"APK AndroidManifest.xml version {actual_label} does not match expected version "
            f"{want_name}+{want_code} ({expected_label})"
        )
    claimed = parse_release_file_name(apk.name)
    if claimed is not None and claimed != (actual_name, actual_code):
        raise ReleaseStagingError(
            f"source file name {apk.name!r} claims {claimed[0]}+{claimed[1]} "
            f"but AndroidManifest.xml says {actual_label}"
        )

    target_name = f"{prefix}-{actual_name}+{actual_code}.apk"
    if parse_release_file_name(target_name) != (actual_name, actual_code):
        raise ReleaseStagingError(
            f"cannot derive a host-conformant release name: {target_name!r}"
        )
    manifest_path = (
        Path(manifest_path)
        if manifest_path is not None
        else output_dir / MANIFEST_NAME
    )
    if manifest_path.name.lower().endswith(".apk"):
        raise ReleaseStagingError(
            "delivery manifest path must not be an .apk file"
        )
    target = output_dir / target_name
    if manifest_path.resolve() == target.resolve():
        raise ReleaseStagingError(
            "delivery manifest path collides with the versioned APK"
        )

    output_dir.mkdir(parents=True, exist_ok=True)
    manifest_path.parent.mkdir(parents=True, exist_ok=True)
    apk_part = output_dir / (target_name + ".part")
    manifest_part = manifest_path.with_name(manifest_path.name + ".part")
    digest = hashlib.sha256()
    copied = 0
    try:
        with apk.open("rb") as reader, apk_part.open("wb") as writer:
            while True:
                chunk = reader.read(1024 * 1024)
                if not chunk:
                    break
                writer.write(chunk)
                digest.update(chunk)
                copied += len(chunk)
            writer.flush()
            os.fsync(writer.fileno())
        # Re-read the copied byte stream's manifest so the staged name and
        # manifest can never describe bytes that differ from the validated APK.
        staged_actual = read_apk_version(apk_part)
        if copied != source_size or staged_actual != actual:
            raise ReleaseStagingError(
                "source APK changed while staging; retry with a stable build artifact"
            )
        record: dict[str, object] = {
            "schemaVersion": 1,
            "fileName": target_name,
            "versionName": actual_name,
            "versionCode": actual_code,
            "packageName": actual.get("packageName"),
            "sizeBytes": copied,
            "sha256": digest.hexdigest(),
            "source": source if source is not None else apk.name,
            "commit": commit,
            "runId": run_id,
            "prefix": prefix,
            "generatedAt": datetime.now(timezone.utc)
            .replace(microsecond=0)
            .isoformat()
            .replace("+00:00", "Z"),
        }
        manifest_text = (
            json.dumps(record, ensure_ascii=False, indent=2, sort_keys=True) + "\n"
        )
        with manifest_part.open("w", encoding="utf-8", newline="\n") as writer:
            writer.write(manifest_text)
            writer.flush()
            os.fsync(writer.fileno())
        os.replace(apk_part, target)
        os.replace(manifest_part, manifest_path)
    except Exception:
        for leftover in (apk_part, manifest_part):
            try:
                if leftover.exists():
                    leftover.unlink()
            except OSError:
                pass
        raise
    result = dict(record)
    result["path"] = str(target.resolve())
    result["manifestPath"] = str(manifest_path.resolve())
    return result


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(
        description=__doc__,
        formatter_class=argparse.RawDescriptionHelpFormatter,
    )
    parser.add_argument("apk", help="built universal APK, e.g. app-release.apk")
    parser.add_argument(
        "--output-dir",
        required=True,
        help="directory that receives the versioned copy and delivery manifest",
    )
    version = parser.add_mutually_exclusive_group()
    version.add_argument(
        "--expected-version",
        help="explicit <versionName>+<versionCode>, e.g. 1.1.0+8",
    )
    version.add_argument(
        "--pubspec",
        help=f"pubspec.yaml whose version: line is the expected version (default: {DEFAULT_PUBSPEC})",
    )
    parser.add_argument(
        "--prefix",
        default=DEFAULT_PREFIX,
        help=f"file-name prefix for the staged copy (default: {DEFAULT_PREFIX})",
    )
    parser.add_argument(
        "--manifest",
        help=f"delivery manifest path (default: <output-dir>/{MANIFEST_NAME})",
    )
    parser.add_argument(
        "--source",
        help="source label recorded in the manifest (default: input APK basename)",
    )
    parser.add_argument("--commit", help="source commit SHA recorded in the manifest")
    parser.add_argument(
        "--run-id",
        dest="run_id",
        help="CI run id recorded in the manifest",
    )
    parser.add_argument(
        "--expected-package",
        dest="expected_package",
        help="optional package-name cross-check against AndroidManifest.xml",
    )
    args = parser.parse_args(argv)
    try:
        summary = stage_release(
            Path(args.apk),
            Path(args.output_dir),
            expected_version=args.expected_version,
            pubspec=Path(args.pubspec) if args.pubspec else None,
            prefix=args.prefix,
            manifest_path=Path(args.manifest) if args.manifest else None,
            source=args.source,
            commit=args.commit,
            run_id=args.run_id,
            expected_package=args.expected_package,
        )
    except ReleaseStagingError as error:
        print(f"stage_app_update_release: FAIL {error}", file=sys.stderr)
        return 1
    except OSError as error:
        print(f"stage_app_update_release: FAIL {error}", file=sys.stderr)
        return 1
    print(json.dumps(summary, ensure_ascii=True, sort_keys=True))
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
