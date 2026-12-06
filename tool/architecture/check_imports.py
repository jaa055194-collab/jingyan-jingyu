#!/usr/bin/env python3
"""Check for new cross-module imports inside apps/host/lib without dependencies."""

from __future__ import annotations

import argparse
import json
import posixpath
import re
import subprocess
import sys
import urllib.parse
from pathlib import Path


class PolicyError(Exception):
    pass


def _load_json(path: Path, label: str) -> dict:
    if not path.is_file():
        raise PolicyError(f"{label} is missing: {path}")
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as error:
        raise PolicyError(f"{label} is not valid UTF-8 JSON: {error}") from error
    if not isinstance(data, dict) or data.get("schemaVersion") != 1:
        raise PolicyError(f"{label} must be an object with schemaVersion=1")
    return data


def _normal(path: str) -> str:
    value = posixpath.normpath(path.replace("\\", "/"))
    if value == "." or value == ".." or value.startswith("../") or value.startswith("/"):
        raise PolicyError(f"unsafe repository-relative path: {path}")
    return value


def _load_policy(path: Path) -> tuple[str, list[str]]:
    data = _load_json(path, "policy")
    root = data.get("hostLibRoot")
    shared = data.get("sharedPaths")
    if not isinstance(root, str) or not isinstance(shared, list):
        raise PolicyError("policy requires hostLibRoot and sharedPaths")
    normalized_root = _normal(root).rstrip("/")
    if normalized_root != "apps/host/lib":
        raise PolicyError("hostLibRoot must be apps/host/lib")
    normalized_shared = [_normal(item).rstrip("/") for item in shared if isinstance(item, str)]
    if len(normalized_shared) != len(shared):
        raise PolicyError("sharedPaths entries must be repository-relative strings")
    return normalized_root, normalized_shared


def _module(path: str, lib_root: str) -> str | None:
    prefix = lib_root + "/src/"
    if not path.startswith(prefix):
        return None
    parts = path[len(prefix):].split("/")
    return parts[0] if len(parts) >= 2 else None


def _source_module(path: str, lib_root: str) -> str | None:
    # Composition-root files may construct domain services, but domain modules
    # must not depend back on composition. Targets keep the normal module rule.
    if path.startswith(lib_root + "/src/composition/"):
        return None
    return _module(path, lib_root)


def _shared(path: str, shared: list[str]) -> bool:
    return any(path == prefix or path.startswith(prefix + "/") for prefix in shared)


def _is_identifier_start(value: str) -> bool:
    return value == "_" or value == "$" or value.isalpha()


def _is_identifier_part(value: str) -> bool:
    return value in {"_", "$"} or value.isalnum()


def _skip_line_comment(text: str, index: int) -> int:
    newline = text.find("\n", index + 2)
    return len(text) if newline < 0 else newline + 1


def _skip_block_comment(text: str, index: int) -> int:
    depth = 1
    cursor = index + 2
    while cursor < len(text):
        if text.startswith("/*", cursor):
            depth += 1
            cursor += 2
        elif text.startswith("*/", cursor):
            depth -= 1
            cursor += 2
            if depth == 0:
                return cursor
        else:
            cursor += 1
    raise PolicyError(f"unterminated block comment at line {text.count(chr(10), 0, index) + 1}")


def _skip_interpolation(text: str, index: int) -> int:
    depth = 1
    cursor = index
    while cursor < len(text):
        if text.startswith("//", cursor):
            cursor = _skip_line_comment(text, cursor)
        elif text.startswith("/*", cursor):
            cursor = _skip_block_comment(text, cursor)
        elif text[cursor] in "rR" and cursor + 1 < len(text) and text[cursor + 1] in "'\"":
            cursor = _skip_string(text, cursor + 1, raw=True)
        elif text[cursor] in "'\"":
            cursor = _skip_string(text, cursor)
        elif text[cursor] == "{":
            depth += 1
            cursor += 1
        elif text[cursor] == "}":
            depth -= 1
            cursor += 1
            if depth == 0:
                return cursor
        else:
            cursor += 1
    raise PolicyError("unterminated string interpolation")


def _skip_string(text: str, index: int, *, raw: bool = False) -> int:
    quote = text[index]
    triple = text.startswith(quote * 3, index)
    delimiter = quote * 3 if triple else quote
    cursor = index + len(delimiter)
    while cursor < len(text):
        if text.startswith(delimiter, cursor):
            return cursor + len(delimiter)
        char = text[cursor]
        if not triple and char == "\n":
            raise PolicyError(f"unterminated string at line {text.count(chr(10), 0, index) + 1}")
        if not raw and char == "\\":
            cursor += 2
        elif not raw and char == "$" and cursor + 1 < len(text) and text[cursor + 1] == "{":
            cursor = _skip_interpolation(text, cursor + 2)
        elif not raw and char == "$" and cursor + 1 < len(text) and _is_identifier_start(text[cursor + 1]):
            cursor += 2
            while cursor < len(text) and _is_identifier_part(text[cursor]):
                cursor += 1
        else:
            cursor += 1
    raise PolicyError(f"unterminated string at line {text.count(chr(10), 0, index) + 1}")


def _read_string(text: str, index: int, *, raw: bool = False) -> tuple[str, int]:
    quote = text[index]
    triple = text.startswith(quote * 3, index)
    delimiter = quote * 3 if triple else quote
    cursor = index + len(delimiter)
    value: list[str] = []
    while cursor < len(text):
        if text.startswith(delimiter, cursor):
            return "".join(value), cursor + len(delimiter)
        char = text[cursor]
        if not triple and char == "\n":
            raise PolicyError(f"unterminated import string at line {text.count(chr(10), 0, index) + 1}")
        if not raw and char == "\\":
            raise PolicyError(
                f"escaped characters in import URIs are not supported; use literal paths (line {text.count(chr(10), 0, index) + 1})"
            )
        elif not raw and char == "$":
            raise PolicyError("interpolated strings are not valid import URIs")
        else:
            value.append(char)
            cursor += 1
    raise PolicyError(f"unterminated import string at line {text.count(chr(10), 0, index) + 1}")


def _decode_import_uri(uri: str) -> str:
    if re.search(r"%(?![0-9A-Fa-f]{2})", uri):
        raise PolicyError(f"invalid percent escape in import URI: {uri}")
    try:
        decoded = urllib.parse.unquote(uri, encoding="utf-8", errors="strict")
    except UnicodeDecodeError as error:
        raise PolicyError(f"invalid UTF-8 percent encoding in import URI: {uri}") from error
    if any(ord(character) < 0x20 for character in decoded) or any(
        character in "\\?#" for character in decoded
    ):
        raise PolicyError(f"unsupported character in import URI: {uri}")
    return decoded


def _import_uris(text: str) -> list[tuple[str, int]]:
    found: list[tuple[str, int]] = []
    cursor = 0
    while cursor < len(text):
        if text.startswith("//", cursor):
            cursor = _skip_line_comment(text, cursor)
        elif text.startswith("/*", cursor):
            cursor = _skip_block_comment(text, cursor)
        elif text[cursor] in "rR" and cursor + 1 < len(text) and text[cursor + 1] in "'\"":
            cursor = _skip_string(text, cursor + 1, raw=True)
        elif text[cursor] in "'\"":
            cursor = _skip_string(text, cursor)
        elif _is_identifier_start(text[cursor]):
            end = cursor + 1
            while end < len(text) and _is_identifier_part(text[end]):
                end += 1
            if text[cursor:end] != "import":
                cursor = end
                continue
            directive_cursor = end
            parts: list[str] = []
            part_line: int | None = None

            def flush_uri() -> None:
                nonlocal parts, part_line
                if parts and part_line is not None:
                    found.append(("".join(parts), part_line))
                parts = []
                part_line = None

            while directive_cursor < len(text):
                if text.startswith("//", directive_cursor):
                    directive_cursor = _skip_line_comment(text, directive_cursor)
                elif text.startswith("/*", directive_cursor):
                    directive_cursor = _skip_block_comment(text, directive_cursor)
                elif text[directive_cursor] in "rR" and directive_cursor + 1 < len(text) and text[directive_cursor + 1] in "'\"":
                    start = directive_cursor + 1
                    uri, directive_cursor = _read_string(text, start, raw=True)
                    if part_line is None:
                        part_line = text.count("\n", 0, start) + 1
                    parts.append(uri)
                elif text[directive_cursor] in "'\"":
                    start = directive_cursor
                    uri, directive_cursor = _read_string(text, start)
                    if part_line is None:
                        part_line = text.count("\n", 0, start) + 1
                    parts.append(uri)
                elif _is_identifier_start(text[directive_cursor]):
                    identifier_end = directive_cursor + 1
                    while identifier_end < len(text) and _is_identifier_part(text[identifier_end]):
                        identifier_end += 1
                    # Adjacent strings concatenate one Dart URI; a conditional
                    # `if (...)` starts a distinct target URI.
                    if text[directive_cursor:identifier_end] == "if":
                        flush_uri()
                    directive_cursor = identifier_end
                elif text[directive_cursor] == ";":
                    flush_uri()
                    cursor = directive_cursor + 1
                    break
                else:
                    directive_cursor += 1
            else:
                raise PolicyError(f"unterminated import directive at line {text.count(chr(10), 0, cursor) + 1}")
        else:
            cursor += 1
    return found


def scan_edges(repo_root: Path, lib_root: str, shared: list[str]) -> list[tuple[str, str, int]]:
    edges: set[tuple[str, str, int]] = set()
    lib = repo_root / lib_root
    if not lib.is_dir():
        raise PolicyError(f"host library directory is missing: {lib_root}")
    for source in sorted(lib.rglob("*.dart")):
        source_path = (lib_root + "/" + source.relative_to(lib).as_posix())
        source_module = _source_module(source_path, lib_root)
        if source_module is None:
            continue
        text = source.read_text(encoding="utf-8")
        for uri, line in _import_uris(text):
            uri = _decode_import_uri(uri)
            if uri.startswith("dart:") or uri.startswith("package:"):
                if not uri.startswith("package:jingyu_host/"):
                    continue
                target = posixpath.normpath(
                    lib_root + "/" + uri.removeprefix("package:jingyu_host/")
                )
            else:
                target = posixpath.normpath(posixpath.join(posixpath.dirname(source_path), uri))
            if not target.endswith(".dart") or _shared(target, shared):
                continue
            target_module = _module(target, lib_root)
            if target_module is None or target_module == source_module:
                continue
            edges.add((source_path, target, line))
    return sorted(edges)


def _edge_key(edge: tuple[str, str, int]) -> str:
    source, target, _ = edge
    return f"{source} -> {target}"


def _print_additions(new_edges: list[tuple[str, str, int]]) -> None:
    for source, target, line in new_edges:
        print(f"  {source}:{line} -> {target}")


def _baseline_data(args: argparse.Namespace, repo_root: Path) -> dict:
    if args.baseline_git_ref is None:
        return _load_json(args.baseline, "baseline")
    ref = args.baseline_git_ref
    if not all(character in "0123456789abcdefABCDEF" for character in ref) or len(ref) < 7:
        raise PolicyError("--baseline-git-ref must be a full or abbreviated commit SHA")
    try:
        relative = args.baseline.resolve().relative_to(repo_root).as_posix()
    except ValueError as error:
        raise PolicyError("baseline path must be inside repo-root") from error
    try:
        shown = subprocess.run(
            ["git", "-C", str(repo_root), "show", f"{ref}:{relative}"],
            text=True,
            encoding="utf-8",
            capture_output=True,
            check=False,
        )
    except OSError as error:
        raise PolicyError(f"cannot read protected baseline from git: {error}") from error
    if shown.returncode != 0:
        if args.allow_missing_baseline_ref:
            return _load_json(args.baseline, "bootstrap baseline")
        raise PolicyError(f"baseline {relative} is missing at protected ref {ref}")
    try:
        data = json.loads(shown.stdout)
    except json.JSONDecodeError as error:
        raise PolicyError(f"protected baseline at {ref} is not valid JSON: {error}") from error
    if not isinstance(data, dict) or data.get("schemaVersion") != 1:
        raise PolicyError("protected baseline must be an object with schemaVersion=1")
    return data


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--repo-root", default=".", type=Path)
    parser.add_argument("--policy", required=True, type=Path)
    parser.add_argument("--baseline", required=True, type=Path)
    parser.add_argument("--baseline-git-ref")
    parser.add_argument("--allow-missing-baseline-ref", action="store_true")
    parser.add_argument("--fail-on-new", action="store_true")
    parser.add_argument("--write-baseline", action="store_true")
    args = parser.parse_args(argv)
    if args.write_baseline and args.baseline_git_ref:
        parser.error("--write-baseline cannot be combined with --baseline-git-ref")
    try:
        repo_root = args.repo_root.resolve()
        lib_root, shared = _load_policy(args.policy)
        current = scan_edges(repo_root, lib_root, shared)
        current_keys = {_edge_key(edge) for edge in current}
        if args.write_baseline:
            payload = {"schemaVersion": 1, "edges": sorted(current_keys)}
            args.baseline.parent.mkdir(parents=True, exist_ok=True)
            with args.baseline.open("w", encoding="utf-8", newline="\n") as target:
                target.write(json.dumps(payload, ensure_ascii=False, indent=2) + "\n")
            print(f"wrote baseline with {len(current_keys)} edges to {args.baseline}")
            return 0

        baseline_data = _baseline_data(args, repo_root)
        raw_baseline = baseline_data.get("edges")
        if not isinstance(raw_baseline, list) or not all(isinstance(item, str) for item in raw_baseline):
            raise PolicyError("baseline edges must be a list of strings")
        baseline_keys = set(raw_baseline)
        added_keys = current_keys - baseline_keys
        removed_keys = baseline_keys - current_keys
        added = [edge for edge in current if _edge_key(edge) in added_keys]
        print(
            f"{len(added)} new cross-module edges; baseline {len(baseline_keys)}, current {len(current_keys)}"
        )
        if added:
            _print_additions(added)
        if removed_keys:
            suffix = "" if len(removed_keys) == 1 else "s"
            print(f"baseline still records {len(removed_keys)} removed edge{suffix}")
        return 1 if args.fail_on_new and added else 0
    except (PolicyError, OSError, UnicodeError) as error:
        print(f"error: {error}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    raise SystemExit(main())
