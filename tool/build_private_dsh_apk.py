#!/usr/bin/env python3
"""Build one opt-in private DSH-integrated APK and verify its final bytes.

This is intentionally not the public release entry point. It accepts an
explicit staged runtime (from prepare_private_dsh_runtime.py), the matching
 dsh-Go checkout and a single ABI. No runtime is downloaded or committed by this
script. The public app and its two existing release workflows stay unchanged.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import shutil
import subprocess
import sys
import tempfile
import zipfile
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))
import check_release_apk_licenses  # noqa: E402
import verify_private_dsh_apk  # noqa: E402

ABIS = {"arm64-v8a": "android-arm64", "x86_64": "android-x64"}
DSH_GO_PIN = "ee03be9f5a72750c77372148007f22fa22af1e63"
UPSTREAM_FILES = ("TarExtractor.kt", "ParallelXZInputStream.kt", "AssetSeekableInputStream.kt")


class BuildError(Exception):
    pass


def sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        for block in iter(lambda: handle.read(1024 * 1024), b""):
            digest.update(block)
    return digest.hexdigest()


def flutter_command(path: str, *args: str) -> list[str]:
    if path.endswith(".py"):
        return [sys.executable, path, *args]
    if path.lower().endswith((".bat", ".cmd")):
        return ["cmd", "/c", path, *args]
    return [path, *args]


def find_apk(client: Path) -> Path:
    candidates = (
        client / "build/app/outputs/flutter-apk/app-release.apk",
        client / "build/app/outputs/flutter-apk/app-release-unsigned.apk",
        client / "build/app/outputs/apk/release/app-release.apk",
        client / "build/app/outputs/apk/release/app-release-unsigned.apk",
    )
    for path in candidates:
        if path.is_file():
            return path
    raise BuildError("Flutter did not produce a release APK under build/app/outputs")


def run_build(args: argparse.Namespace) -> dict:
    abi = args.abi
    client = args.client_dir.resolve()
    runtime = args.runtime_dir.resolve()
    dshgo = args.dsh_go_home.resolve()
    out = args.output_dir.resolve()
    if out.exists():
        raise BuildError(f"output directory already exists: {out}")
    if not (runtime / "assets/runtime/manifest.json").is_file():
        raise BuildError("runtime staging has no assets/runtime/manifest.json")
    if not (runtime / "jniLibs" / abi).is_dir():
        raise BuildError(f"runtime staging has no jniLibs/{abi}")
    if not (client / "pubspec.yaml").is_file():
        raise BuildError(f"client directory has no pubspec.yaml: {client}")
    source_hashes = []
    for name in UPSTREAM_FILES:
        source = dshgo / "app/android/app/src/main/kotlin"
        candidates = list(source.glob(f"io/github/*/dsh_app/runtime/{name}"))
        if len(candidates) != 1 or not candidates[0].is_file():
            raise BuildError(f"expected one upstream runtime helper {name} under dsh-Go checkout")
        source_hashes.append({"name": name, "sha256": sha256_file(candidates[0])})
    lock_path = runtime / "private-runtime-lock.json"
    runtime_lock = json.loads(lock_path.read_text(encoding="utf-8")) if lock_path.is_file() else None

    env = os.environ.copy()
    env.update(
        {
            "JINGYU_PRIVATE_DSH": "true",
            "JINGYU_DSH_ABI": abi,
            "JINGYU_DSH_RUNTIME_DIR": str(runtime),
            "JINGYU_DSH_GO_HOME": str(dshgo),
        }
    )
    if args.unsigned:
        env["JINGYU_UNSIGNED_RELEASE"] = "true"
    flutter = args.flutter or shutil.which("flutter")
    if not flutter:
        raise BuildError("Flutter SDK executable not found; pass --flutter or set PATH")
    if not args.skip_pub_get:
        subprocess.run(
            flutter_command(flutter, "pub", "get", "--enforce-lockfile"),
            cwd=client,
            env=env,
            check=True,
        )
    subprocess.run(
        flutter_command(
            flutter,
            "build",
            "apk",
            "--release",
            "--target-platform",
            ABIS[abi],
            *(["--build-name", args.build_name] if getattr(args, "build_name", None) else []),
            *(["--build-number", str(args.build_number)] if getattr(args, "build_number", None) else []),
        ),
        cwd=client,
        env=env,
        check=True,
    )
    artifact = find_apk(client)
    with zipfile.ZipFile(artifact) as zip_file:
        if zip_file.testzip() is not None:
            raise BuildError("built APK failed ZIP CRC verification")
    gate = verify_private_dsh_apk.inspect_apk(artifact, abi)
    if not gate["ok"]:
        raise BuildError("private DSH APK gate failed: " + "; ".join(gate["errors"]))
    license_report = check_release_apk_licenses.check_artifact(str(artifact))
    if not license_report["ok"]:
        raise BuildError("existing license/resource gate failed: " + json.dumps(license_report))

    target_name = f"jingyu-private-dsh-{abi}-release" + ("-unsigned" if args.unsigned else "") + ".apk"
    out.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=out.parent, prefix=".private-dsh-build-") as tmp:
        staged = Path(tmp) / "delivery"
        staged.mkdir()
        delivered = staged / target_name
        shutil.copy2(artifact, delivered)
        record = {
            "schemaVersion": 2,
            "mode": "private-dsh",
            "abi": abi,
            "commit": args.commit,
            "artifact": {
                "file": target_name,
                "bytes": delivered.stat().st_size,
                "sha256": sha256_file(delivered),
            },
            "upstream": {
                "dshGoPin": DSH_GO_PIN,
                "stagedSources": source_hashes,
                "runtimeLock": runtime_lock,
            },
            "signing": {"unsigned": bool(args.unsigned), "installable": not args.unsigned},
            "gate": {"ok": True, "staticBundleVerified": True},
            "runtimeVerified": False,
            "privateDistributionOnly": True,
            "licenseGate": {"ok": True},
        }
        (staged / "PRIVATE-DSH-PROVENANCE.json").write_text(
            json.dumps(record, ensure_ascii=False, indent=2) + "\n", encoding="utf-8"
        )
        (staged / "PRIVATE-DSH-APK-GATE.json").write_text(
            json.dumps(gate, ensure_ascii=False, indent=2) + "\n", encoding="utf-8"
        )
        (staged / "apk-licenses.json").write_text(
            json.dumps(license_report, ensure_ascii=False, indent=2) + "\n", encoding="utf-8"
        )
        shutil.move(str(staged), str(out))
    return record


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--abi", required=True, choices=tuple(ABIS))
    parser.add_argument("--runtime-dir", required=True, type=Path)
    parser.add_argument("--dsh-go-home", required=True, type=Path)
    parser.add_argument("--client-dir", type=Path, default=Path(__file__).resolve().parents[1] / "apps/client_flutter")
    parser.add_argument("--output-dir", required=True, type=Path)
    parser.add_argument("--flutter", help="Flutter executable or test runner path")
    parser.add_argument("--commit", default="")
    parser.add_argument("--build-name", help="Private Android versionName override")
    parser.add_argument("--build-number", type=int, help="Private Android versionCode override")
    parser.add_argument("--unsigned", action="store_true", help="explicitly produce a non-installable unsigned APK")
    parser.add_argument("--skip-pub-get", action="store_true")
    args = parser.parse_args(argv)
    try:
        record = run_build(args)
    except (OSError, BuildError, json.JSONDecodeError, zipfile.BadZipFile, subprocess.CalledProcessError) as error:
        print(f"build_private_dsh_apk: FAIL {error}", file=sys.stderr)
        return 1
    print(json.dumps({"ok": True, **record}, ensure_ascii=False))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
