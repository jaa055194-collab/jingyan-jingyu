#!/usr/bin/env python3
"""Check for new cross-module imports inside apps/host/lib without dependencies."""

from __future__ import annotations

import argparse
import json
import posixpath
import re
import sys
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


def _shared(path: str, shared: list[str]) -> bool:
    return any(path == prefix or path.startswith(prefix + "/") for prefix in shared)


def scan_edges(repo_root: Path, lib_root: str, shared: list[str]) -> list[tuple[str, str, int]]:
    edges: set[tuple[str, str, int]] = set()
    lib = repo_root / lib_root
    if not lib.is_dir():
        raise PolicyError(f"host library directory is missing: {lib_root}")
    pattern = re.compile(r"^\s*import\s+['\"]([^'\"]+)['\"]", re.MULTILINE)
    for source in sorted(lib.rglob("*.dart")):
        source_path = (lib_root + "/" + source.relative_to(lib).as_posix())
        source_module = _module(source_path, lib_root)
        if source_module is None:
            continue
        text = source.read_text(encoding="utf-8")
        for match in pattern.finditer(text):
            uri = match.group(1)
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
            line = text.count("\n", 0, match.start()) + 1
            edges.add((source_path, target, line))
    return sorted(edges)


def _edge_key(edge: tuple[str, str, int]) -> str:
    source, target, _ = edge
    return f"{source} -> {target}"


def _print_additions(new_edges: list[tuple[str, str, int]]) -> None:
    for source, target, line in new_edges:
        print(f"  {source}:{line} -> {target}")


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--repo-root", default=".", type=Path)
    parser.add_argument("--policy", required=True, type=Path)
    parser.add_argument("--baseline", required=True, type=Path)
    parser.add_argument("--fail-on-new", action="store_true")
    parser.add_argument("--write-baseline", action="store_true")
    args = parser.parse_args(argv)
    try:
        lib_root, shared = _load_policy(args.policy)
        current = scan_edges(args.repo_root.resolve(), lib_root, shared)
        current_keys = {_edge_key(edge) for edge in current}
        if args.write_baseline:
            payload = {"schemaVersion": 1, "edges": sorted(current_keys)}
            args.baseline.parent.mkdir(parents=True, exist_ok=True)
            with args.baseline.open("w", encoding="utf-8", newline="\n") as target:
                target.write(json.dumps(payload, ensure_ascii=False, indent=2) + "\n")
            print(f"wrote baseline with {len(current_keys)} edges to {args.baseline}")
            return 0

        baseline_data = _load_json(args.baseline, "baseline")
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
