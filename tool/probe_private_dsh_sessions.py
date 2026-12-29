"""Opt-in real DSH web probe. See docs/private-dsh-profile-check.md."""

import argparse
import hashlib
import json
import os
from pathlib import Path
import queue
import shutil
import socket
import subprocess
import tempfile
import threading
import time
import uuid


ASSETS = (Path(__file__).resolve().parents[1] /
          "apps/client_flutter/android/app/src/privateDsh/assets/jingyu")
SESSION = "dsh-sample-1"
DIGEST = "e" * 64
PROMPT = "Literal local test {{example}}"
PROFILE = dict(name="Sample", scope="a" * 64, prompt=PROMPT,
               persona=hashlib.sha256(PROMPT.encode()).hexdigest())


def prepare(args, root):
    work = root / "workspace"
    work.mkdir()
    # Keep all writes in this throwaway profile. Only guest absolute paths
    # change in the copy. Run the actual bridge, including its RPC framing.
    source = (ASSETS / "local-sessions.mjs").read_text(encoding="utf-8")
    for old, new in (("/root/workspace", work),
                     ("/root/.dsh/jingyu-session-receipts", root / "receipts")):
        if repr(old) not in source:
            raise RuntimeError("guest path changed, update the probe")
        source = source.replace(repr(old), json.dumps(str(new)))
    addon = root / "local-sessions.mjs"
    addon.write_text(source, encoding="utf-8")
    shutil.copyfile(ASSETS / "jingyu-persona.mjs", root / "jingyu-persona.mjs")
    patch = root / "test.yml"
    patch.write_text("- insert:\n    - id: jingyu-local-sessions\n      name: "
                     + json.dumps(addon.as_posix()) + "\n", encoding="utf-8")
    env = {k: os.environ[k] for k in ("SystemRoot", "COMSPEC", "PATHEXT", "WINDIR",
                                      "SYSTEMDRIVE", "PATH") if k in os.environ}
    env.update({k: str(root) for k in ("HOME", "USERPROFILE", "APPDATA", "LOCALAPPDATA",
                                       "TMP", "TEMP", "TMPDIR", "XDG_CACHE_HOME")})
    env.update(DSH_HOME=str(root / "home"), NARB_DISABLE_NATIVE_CACHE="1",
               NO_COLOR="1", npm_config_offline="true", pnpm_config_offline="true")
    if args.native_modules:
        env["NODE_PATH"] = str(args.native_modules.resolve(strict=True))
    command = [str(args.node.resolve(strict=True))]
    if args.koffi:
        # Koffi supports host-specific binaries under resourcesPath. Never
        # mutate the supplied guest packages or replace their lock functions.
        binary = root / "koffi" / args.koffi.parent.name / "koffi.node"
        binary.parent.mkdir(parents=True)
        shutil.copyfile(args.koffi, binary)
        preload = root / "native.mjs"
        preload.write_text("process.resourcesPath = import.meta.dirname\n", encoding="utf-8")
        command.append("--import=" + preload.as_uri())
    cli = args.stage / "dsh-prefix/node_modules/@deepseek-ai/dsh/lib/bin.js"
    return command + [str(cli.resolve(strict=True)), "web", "--patch", str(patch),
                      "--host", "127.0.0.1", "--no-open"], env, work


def run(command, env, work, phase):
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        port = sock.getsockname()[1]
    proc = subprocess.Popen(
        [*command, "--port", str(port)], env=env, cwd=work,
        stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
        encoding="utf-8", errors="replace",
        creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0),
    )
    replies = queue.Queue()

    def read():
        # Discard all engine output, including the login URL and credentials.
        try:
            for line in proc.stdout:
                if f"dsh web: http://127.0.0.1:{port}/" in line:
                    replies.put({"rid": "boot"})
                elif line.startswith("JY1 ") and len(line) <= 1024:
                    replies.put(json.loads(line[4:]))
        finally:
            replies.put(None)

    def wait(rid, step, seconds):
        deadline = time.monotonic() + seconds
        while True:
            try:
                result = replies.get(timeout=max(0, deadline - time.monotonic()))
            except queue.Empty:
                raise TimeoutError(f"phase {phase} timed out during {step}") from None
            if result is None:
                raise RuntimeError(f"phase {phase} engine exited during {step}")
            if result.get("rid") == rid:
                return result

    def check(op, *, expect=None, **fields):
        req = {"id": SESSION, "rid": str(uuid.uuid4()), "op": op,
               "auth": 1, "generation": 1, **fields}
        proc.stdin.write("JY1 " + json.dumps(req) + "\n")
        proc.stdin.flush()
        result = wait(req["rid"], op, 25)
        for key, value in (expect or {"ok": True}).items():
            if result.get(key) != value:
                raise RuntimeError(f"phase {phase} {op} failed its {key} check")

    reader = threading.Thread(target=read, daemon=True)
    reader.start()
    try:
        wait("boot", "startup", 300)
        ready = dict(ok=True, exists=True, attached=True, listed=True, ready=True, digest=DIGEST)
        stale = dict(ok=False, reason="stale_generation")
        revoked = dict(ok=False, reason="revoked")
        if phase == 1:
            check("bind", **PROFILE)
            check("inspect", expect=dict(ok=True, exists=False))
            check("create", digest=DIGEST, expect=dict(ok=True, digest=DIGEST))
            check("inspect", expect=dict(ok=True, exists=True, digest=DIGEST))
            check("create", digest="d" * 64, expect=dict(ok=False, reason="session_conflict"))
            check("attach", expect=ready)
            check("inspect", expect=ready)
        elif phase == 2:
            check("retire", expect=revoked)
            check("bind", **PROFILE)
            check("inspect", expect=ready)
            check("inspect", generation=2, expect=dict(ok=False, reason="session_conflict"))
            check("revoke", ids=[SESSION])
            check("bind", expect=stale, **PROFILE)
        else:
            check("retire", auth=2, expect=revoked)
            check("retire", generation=2, expect=revoked)
            check("retire")
            check("bind", expect=stale, **PROFILE)
            check("inspect", expect=revoked)
    finally:
        # Abrupt exit prevents a graceful shutdown hook masking lost writes.
        if proc.poll() is None:
            proc.kill()
        proc.wait(timeout=15)
        reader.join(timeout=5)
        proc.stdin.close()
        proc.stdout.close()


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--stage", type=Path, required=True, help="ABI directory with dsh-prefix")
    parser.add_argument("--node", type=Path, required=True, help="host-compatible Node executable")
    parser.add_argument("--native-modules", type=Path, help="optional host NODE_PATH")
    parser.add_argument("--koffi", type=Path, help="optional matching <platform>_<arch>/koffi.node")
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix="jy-session-probe-") as directory:
        inputs = prepare(args, Path(directory).resolve())
        for phase, label in enumerate(("create and attach", "recover and revoke",
                                       "confirm retirement after restart"), 1):
            run(*inputs, phase)
            print(f"PASS {phase} {label}", flush=True)


if __name__ == "__main__":
    main()
