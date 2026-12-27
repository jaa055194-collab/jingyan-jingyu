#!/usr/bin/env python3
"""Print and enforce a non-empty Flutter/Dart JSON test report.

Counts every real testDone event, without treating the synthetic
``loading <file>`` entries as test cases and without collapsing reused test IDs.
Exit codes: 0 = at least one executed case and no failures;
2 = zero executed cases, failed cases, or unreadable input.
"""
from __future__ import annotations

import json
import sys
from collections import defaultdict, deque
from pathlib import Path


def summarize(path: Path) -> dict[str, int]:
    # test IDs may be reused across suites. Queue testStart metadata per ID and
    # consume one entry per testDone, rather than deduplicating by test ID.
    pending: dict[int, deque[tuple[str, object]]] = defaultdict(deque)
    last_seen: dict[int, tuple[str, object]] = {}
    seen_events: set[tuple[object, str, object, object, object]] = set()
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
            event_type = event.get("type")
            if event_type == "testStart":
                test = event.get("test", {})
                info = (str(test.get("name", "")), test.get("suiteID"))
                pending[test.get("id")].append(info)
                last_seen[test.get("id")] = info
                continue
            if event_type != "testDone":
                continue
            test_id = event.get("testID")
            queue = pending.get(test_id)
            name, suite_id = queue.popleft() if queue else last_seen.get(test_id, ("", None))
            # Dart's runner emits a synthetic "loading <file>" test entry.
            # It is not a user test case and must never make a zero-case run pass.
            if name.startswith("loading "):
                continue
            signature = (
                test_id,
                name,
                suite_id,
                event.get("result"),
                bool(event.get("skipped")),
            )
            if signature in seen_events:
                continue
            seen_events.add(signature)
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
    args = list(argv[1:])
    # --summary-only emits counts without enforcing the non-empty/zero-failure
    # gate, so a caller can aggregate a failed batch and report its own status.
    summary_only = "--summary-only" in args
    args = [arg for arg in args if arg != "--summary-only"]
    if len(args) != 1:
        print(f"usage: {argv[0]} [--summary-only] <flutter-test-report.json>", file=sys.stderr)
        return 2
    try:
        counts = summarize(Path(args[0]))
    except OSError as error:
        print(f"cannot read report: {error}", file=sys.stderr)
        return 2
    print(json.dumps(counts, separators=(",", ":")))
    if summary_only:
        return 0
    if counts["executed"] == 0:
        print("zero executed test cases is not a pass", file=sys.stderr)
        return 2
    if counts["failed"]:
        print(f"failed test cases: {counts['failed']}", file=sys.stderr)
        return 2
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
