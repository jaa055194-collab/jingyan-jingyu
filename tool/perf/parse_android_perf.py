#!/usr/bin/env python3
"""Parse one Android performance capture without inventing missing evidence."""

from __future__ import annotations

import argparse
import csv
import io
import json
import math
import re
import sys
from pathlib import Path


class CaptureError(Exception):
    pass


def _read_text(path: Path) -> str:
    if not path.is_file():
        raise CaptureError(f"required capture file is missing: {path.name}")
    raw = path.read_bytes()
    try:
        return raw.decode("utf-8-sig")
    except UnicodeDecodeError:
        try:
            return raw.decode("utf-16")
        except UnicodeDecodeError as error:
            raise CaptureError(f"cannot decode {path.name} as UTF-8/UTF-16") from error


def _integer(text: str, pattern: str) -> int | None:
    match = re.search(pattern, text, re.MULTILINE)
    return int(match.group(1)) if match else None


def _percentile(values: list[float], fraction: float) -> float:
    if not values:
        raise ValueError("percentile requires samples")
    ordered = sorted(values)
    index = max(0, min(len(ordered) - 1, math.ceil(fraction * len(ordered)) - 1))
    return ordered[index]


def _percentiles(values: list[float]) -> dict[str, float]:
    return {
        "p50": _percentile(values, 0.50),
        "p95": _percentile(values, 0.95),
        "p99": _percentile(values, 0.99),
    }


def _frame_intervals(path: Path) -> tuple[dict | None, list[str]]:
    if not path.is_file():
        return None, ["gfx-framestats.txt is absent; frame intervals are unknown"]
    sections: list[list[list[str]]] = []
    rows: list[list[str]] = []
    active = False
    for line in _read_text(path).splitlines():
        if line.strip() == "---PROFILEDATA---":
            if active and rows:
                sections.append(rows)
                rows = []
            active = True
            continue
        if active and line.strip():
            rows.append(next(csv.reader(io.StringIO(line))))
    if active and rows:
        sections.append(rows)
    if not sections:
        return None, ["framestats has no PROFILEDATA rows"]

    intervals: list[float] = []
    profile_sections = 0
    skipped = 0
    invalid = 0
    warnings = []
    for section_number, section in enumerate(sections, start=1):
        header = [cell.strip() for cell in section[0]]
        try:
            flags_index = header.index("Flags")
            completed_index = header.index("FrameCompleted")
        except ValueError:
            warnings.append(f"framestats section {section_number} lacks Flags or FrameCompleted columns")
            continue
        completed_values: list[int] = []
        for row in section[1:]:
            try:
                flags = int(row[flags_index])
                completed = int(row[completed_index])
            except (ValueError, IndexError):
                skipped += 1
                continue
            # Nonzero Flags identify exceptional/non-composable frames, not timing samples.
            if flags == 0 and completed > 0:
                completed_values.append(completed)
            else:
                skipped += 1
        section_intervals = [
            (current - previous) / 1_000_000
            for previous, current in zip(completed_values, completed_values[1:])
            if current > previous
        ]
        invalid += max(0, len(completed_values) - 1 - len(section_intervals))
        if section_intervals:
            intervals.extend(section_intervals)
            profile_sections += 1
        else:
            warnings.append(f"framestats section {section_number} has no ordered frame intervals")
    if not intervals:
        return None, warnings + ["framestats has fewer than two ordered completed frames per section"]
    data = {"samples": len(intervals), "profileSections": profile_sections} | {
        key: round(value, 3) for key, value in _percentiles(intervals).items()
    }
    if skipped or invalid:
        warnings.append(
            f"framestats excluded {skipped} invalid/exception rows and {invalid} non-increasing intervals"
        )
    return data, warnings


def _capture_metadata(path: Path) -> dict:
    try:
        data = json.loads(_read_text(path))
    except json.JSONDecodeError as error:
        raise CaptureError("capture.json is not valid JSON") from error
    if not isinstance(data, dict) or data.get("schemaVersion") != 1:
        raise CaptureError("capture.json must be an object with schemaVersion=1")
    commit = data.get("commit")
    if not isinstance(commit, str) or not re.fullmatch(r"[0-9a-fA-F]{40}", commit):
        raise CaptureError("capture.json requires a full 40-character commit")
    scenario = data.get("scenario")
    duration = data.get("durationSeconds")
    if not isinstance(scenario, str) or not scenario.strip():
        raise CaptureError("capture.json requires a scenario")
    if not isinstance(duration, (int, float)) or not math.isfinite(duration) or duration <= 0:
        raise CaptureError("capture.json requires positive durationSeconds")
    apk_sha = data.get("apkSha256")
    if apk_sha is not None and (
        not isinstance(apk_sha, str) or not re.fullmatch(r"[0-9a-fA-F]{64}", apk_sha)
    ):
        raise CaptureError("apkSha256 must be null or a full SHA-256")
    return {
        "commit": commit.lower(),
        "apkSha256": apk_sha.lower() if isinstance(apk_sha, str) else None,
        "scenario": scenario,
        "durationSeconds": duration,
        "device": data.get("device"),
        "webView": data.get("webView"),
        "coldStartSeconds": data.get("coldStartSeconds"),
    }


def _web_metrics(path: Path, capture_duration_seconds: float) -> dict | None:
    if not path.is_file():
        return None
    try:
        raw = json.loads(_read_text(path))
    except json.JSONDecodeError as error:
        raise CaptureError("web_stats.json is not valid JSON") from error
    samples = raw.get("samples") if isinstance(raw, dict) else None
    if samples is None and isinstance(raw, dict) and "fps" in raw:
        fps = raw["fps"]
        if not isinstance(fps, (int, float)) or not math.isfinite(fps):
            raise CaptureError("legacy top-level fps must be a finite number")
        return {"windows": 0, "legacyWindows": 1, "frames": None, "durationMs": None, "fps": None, "maxShown": None}
    if not isinstance(samples, list):
        raise CaptureError("web_stats.json requires a samples array")

    frames = 0
    duration_ms = 0.0
    windows = 0
    legacy_windows = 0
    shown = []
    for sample in samples:
        if not isinstance(sample, dict) or sample.get("mode") not in {"running", "moving"}:
            continue
        # Legacy fps-only samples cannot prove wall-clock FPS. Keep the report
        # descriptive instead of discarding otherwise valid native metrics.
        if "frames" not in sample or "durationMs" not in sample:
            legacy_windows += 1
            continue
        count = sample.get("frames")
        duration = sample.get("durationMs")
        if (
            not isinstance(count, int)
            or count < 0
            or not isinstance(duration, (int, float))
            or not math.isfinite(duration)
            or duration <= 0
        ):
            raise CaptureError("active WebView samples require nonnegative frames and positive durationMs")
        frames += count
        duration_ms += duration
        windows += 1
        if isinstance(sample.get("shown"), int) and sample["shown"] >= 0:
            shown.append(sample["shown"])
    if windows == 0:
        return {"windows": 0, "legacyWindows": legacy_windows, "frames": None, "durationMs": None, "fps": None, "maxShown": None}
    capture_duration_ms = capture_duration_seconds * 1000
    tolerance_ms = max(50.0, capture_duration_ms * 0.01)
    if duration_ms > capture_duration_ms + tolerance_ms:
        raise CaptureError(
            f"active WebView durationMs ({duration_ms}) exceeds capture wall duration "
            f"({capture_duration_ms} ms) beyond timer tolerance ({tolerance_ms} ms)"
        )
    fps = frames / (duration_ms / 1000)
    return {
        "windows": windows,
        "legacyWindows": legacy_windows,
        "frames": frames,
        "durationMs": duration_ms,
        "fps": fps,
        "maxShown": max(shown) if shown else None,
    }


def _cold_start_target(raw: object) -> dict:
    target = {"targetSeconds": 3, "requiredSamples": 30}
    if not isinstance(raw, list):
        return target | {"status": "CHECK", "samples": 0, "p50Seconds": None, "p95Seconds": None, "maxSeconds": None}
    values = []
    for value in raw:
        if not isinstance(value, (int, float)) or not math.isfinite(value) or value < 0:
            raise CaptureError("coldStartSeconds must contain nonnegative finite numbers")
        values.append(float(value))
    metrics = {
        "samples": len(values),
        "p50Seconds": _percentile(values, 0.50) if values else None,
        "p95Seconds": _percentile(values, 0.95) if values else None,
        "maxSeconds": max(values) if values else None,
    }
    if len(values) < 30:
        status = "CHECK"
    else:
        status = "PASS" if metrics["maxSeconds"] <= 3 else "FAIL"
    return target | metrics | {"status": status}


def _3d_target(web: dict | None) -> dict:
    target = {"targetFps": 30, "minimumActiveDurationMs": 60000}
    if web is None or web["fps"] is None or web["durationMs"] < 60000:
        return target | {"status": "CHECK", "observedFps": web["fps"] if web else None}
    return target | {
        "status": "PASS" if web["fps"] >= 30 else "FAIL",
        "observedFps": web["fps"],
    }


def parse_capture(directory: Path) -> dict:
    capture = _capture_metadata(directory / "capture.json")
    gfx = _read_text(directory / "gfxinfo.txt")
    memory_text = _read_text(directory / "meminfo.txt")
    frame_intervals, warnings = _frame_intervals(directory / "gfx-framestats.txt")
    web = _web_metrics(directory / "web_stats.json", capture["durationSeconds"])
    if web is not None and web["legacyWindows"] > 0:
        warnings.append(
            f"excluded {web['legacyWindows']} fps-only WebView samples; raw frame/duration evidence remains unknown"
        )

    flutter = {
        "totalFrames": _integer(gfx, r"^Total frames rendered:\s*(\d+)"),
        "jankyFrames": _integer(gfx, r"^Janky frames:\s*(\d+)"),
        "percentilesMs": {
            "p50": _integer(gfx, r"^50th percentile:\s*(\d+)ms"),
            "p90": _integer(gfx, r"^90th percentile:\s*(\d+)ms"),
            "p95": _integer(gfx, r"^95th percentile:\s*(\d+)ms"),
            "p99": _integer(gfx, r"^99th percentile:\s*(\d+)ms"),
        },
        "frameIntervalsMs": frame_intervals,
    }
    if flutter["totalFrames"] is None:
        warnings.append("gfxinfo total frame count is unknown")
    memory = {
        "totalPssKb": _integer(memory_text, r"TOTAL PSS:\s*(\d+)"),
        "totalRssKb": _integer(memory_text, r"TOTAL RSS:\s*(\d+)"),
    }
    if memory["totalPssKb"] is None or memory["totalRssKb"] is None:
        warnings.append("TOTAL PSS/RSS is unknown")

    targets = {}
    scenario = capture["scenario"]
    if scenario == "cold-start":
        targets["coldStart3s"] = _cold_start_target(capture["coldStartSeconds"])
    if scenario.startswith("street") or scenario.startswith("home") or scenario.startswith("3d"):
        targets["3d30fps"] = _3d_target(web)
    status = "FAIL" if any(row["status"] == "FAIL" for row in targets.values()) else "CHECK"
    return {
        "schemaVersion": 1,
        # CHECK means this single capture is not the full three-run/30-run gate.
        "status": status,
        "capture": {key: value for key, value in capture.items() if key != "coldStartSeconds"},
        "flutter": flutter,
        "memory": memory,
        "web": web,
        "targets": targets,
        "warnings": warnings,
        "limitations": [
            "PSS/RSS are process memory, not GPU VRAM.",
            "Flutter gfxinfo and WebView wall-clock FPS are reported separately.",
            "A single 60-second capture does not replace three scenario runs; cold start requires 30 runs.",
        ],
    }


def _number(value: object) -> str:
    return "unknown" if value is None else f"{value:.2f}" if isinstance(value, float) else str(value)


def summary_markdown(data: dict) -> str:
    capture = data["capture"]
    flutter = data["flutter"]
    lines = [
        "# Android performance capture",
        "",
        f"- Overall: **{data['status']}** (one capture is not the complete acceptance matrix)",
        f"- Commit: `{capture['commit']}`",
        f"- APK SHA-256: `{capture['apkSha256'] or 'unknown'}`",
        f"- Scenario: `{capture['scenario']}`; wall duration: {capture['durationSeconds']} s",
        f"- Device: {capture['device'] or 'unknown'}; WebView: {capture['webView'] or 'unknown'}",
        "",
        "## Flutter / native capture",
        "",
        f"- Total frames: {_number(flutter['totalFrames'])}; janky frames: {_number(flutter['jankyFrames'])}",
        f"- gfxinfo P50/P95/P99: {_number(flutter['percentilesMs']['p50'])}/{_number(flutter['percentilesMs']['p95'])}/{_number(flutter['percentilesMs']['p99'])} ms",
        f"- Frame interval samples: {_number((flutter['frameIntervalsMs'] or {}).get('samples'))}",
        f"- TOTAL PSS/RSS: {_number(data['memory']['totalPssKb'])}/{_number(data['memory']['totalRssKb'])} KiB (not GPU VRAM)",
        "",
        "## WebView wall-clock metrics",
        "",
    ]
    web = data["web"]
    if web is None:
        lines.append("- No WebView raw frame windows supplied; FPS is unknown.")
    else:
        lines.append(f"- Active windows: {web['windows']}; frames: {_number(web['frames'])}; duration: {_number(web['durationMs'])} ms")
        lines.append(f"- FPS from raw frames / wall time: **{_number(web['fps'])}**")
    lines.extend(["", "## Targets", ""])
    if not data["targets"]:
        lines.append("- No scenario target evaluated; result remains descriptive CHECK.")
    for name, target in data["targets"].items():
        observed = target.get("observedFps", target.get("maxSeconds"))
        lines.append(f"- `{name}`: **{target['status']}**; observed: {_number(observed)}")
    if data["warnings"]:
        lines.extend(["", "## Warnings", ""] + [f"- {warning}" for warning in data["warnings"]])
    lines.append("")
    return "\n".join(lines)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("capture_dir", type=Path)
    args = parser.parse_args(argv)
    try:
        data = parse_capture(args.capture_dir)
    except (CaptureError, OSError) as error:
        print(f"error: {error}", file=sys.stderr)
        return 2
    (args.capture_dir / "result.json").write_text(
        json.dumps(data, ensure_ascii=False, indent=2) + "\n", encoding="utf-8"
    )
    (args.capture_dir / "summary.md").write_text(summary_markdown(data), encoding="utf-8")
    print(json.dumps(data, ensure_ascii=False))
    return 1 if data["status"] == "FAIL" else 0


if __name__ == "__main__":
    raise SystemExit(main())
