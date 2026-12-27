#!/usr/bin/env python3
"""Print and enforce a non-empty Flutter/Dart JSON test report.

Exit codes: 0 = at least one executed case and no failures;
2 = zero executed cases, failed cases, or unreadable input.
"""
from __future__ import annotations

import json
import sys
from pathlib import Path


def summarize(path: Path) -> dict[str, int]:
    done: set[int] = set()
    counts = {"executed": 0, "passed": 0, "skipped": 0, "failed": 0}
    with path.open("r", encoding="utf-8-sig", errors="replace") as handle:
        for line in handle:
            line = line.strip()
            if not line or not line.startswith("{"):
                continue
            try:
                event = json.loads(line)
            except json.JSONDecodeError:
                continue
            if event.get("type") != "testDone":
                continue
            test_id = event.get("testID")
            if test_id in done:
                continue
            done.add(test_id)
            if event.get("skipped"):
                counts["skipped"] += 1
                continue
            counts["executed"] += 1
            if event.get("result") == "success":
                counts["passed"] += 1
            else:
                counts["failed"] += 1
    return counts


def main(argv: list[str]) -> int:
    if len(argv) != 2:
        print(f"usage: {argv[0]} <flutter-test-report.json>", file=sys.stderr)
        return 2
    try:
        counts = summarize(Path(argv[1]))
    except OSError as error:
        print(f"cannot read report: {error}", file=sys.stderr)
        return 2
    print(json.dumps(counts, separators=(",", ":")))
    if counts["executed"] == 0:
        print("zero executed test cases is not a pass", file=sys.stderr)
        return 2
    if counts["failed"]:
        print(f"failed test cases: {counts['failed']}", file=sys.stderr)
        return 2
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
