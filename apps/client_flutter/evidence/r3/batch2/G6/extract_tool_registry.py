# -*- coding: utf-8 -*-
"""G6 evidence: extract the locked DSH Go companion preset tool/plugin registry.

Reads the pinned `dsh-go-bridge/cordis.patch.yml` from the locked Android DSH Go
tree (pin ee03be9f5a72750c77372148007f22fa22af1e63, DSH 0.3.0-rc.2 + Android
patches) and emits a JSON list of the plugin entries declared by the
`dsh-go-companion` (persona-only) and `dsh-go-companion-full` (full capability)
agent presets. This is the "工具注册" master table for the G6 capability matrix.

Usage (read-only; never modifies the locked source tree):
    python extract_tool_registry.py <path/to/cordis.patch.yml> [--out tool-registry.json]

Reproduce: check out the pinned Android DSH Go tree, point this at
`runtime/<abi>/dsh-go-bridge/cordis.patch.yml` (or the equivalent build output
path), and diff the emitted JSON with the committed `tool-registry.json`.
"""
import argparse
import hashlib
import json
import pathlib
import re
import sys

PIN = "ee03be9f5a72750c77372148007f22fa22af1e63"
DSH_VERSION = "0.3.0-rc.2"

# Map preset plugin id -> the tool/capability it registers (user-facing).
CAPABILITY = {
    "tool-bash": "bash 命令执行工具",
    "tool-pwsh": "PowerShell 命令执行工具（Windows）",
    "tool-fs": "文件系统读写工具（read/write/edit）",
    "tool-fs-search": "文件搜索工具（glob/grep）",
    "tool-jobs": "后台任务工具",
    "tool-schedule": "定时/计划工具",
    "skill-filesystem": "文件系统技能包",
    "tool-skill": "技能调用工具",
    "command-goal": "/goal 目标命令",
    "tool-goal": "目标（goal）工具",
    "plan-mode": "计划模式（plan mode / exit_plan_mode）",
    "compaction": "上下文压缩组（compaction-basic/command-compact/tool-result-pruner）",
    "delegation": "子代理与工作流组（subagent/subagent_fork/workflow）",
    "tool-ask-user": "询问用户工具（ask_user_question）",
    "tool-todo": "待办清单工具（todo_write）",
    "tool-web": "网页获取/搜索工具",
    "present": "产物呈现工具（present）",
    "tool-plugin-manager": "插件管理工具",
    "tool-plugin-market": "插件市场工具（默认禁用）",
    "persona": "人设（persona）注入",
    "companion-full-context": "伙伴完整上下文（persona 前缀+后缀）",
    "agent-instructions": "Agent 指令（AGENTS.md 等）",
    "time-context": "时间上下文注入",
}


def parse_presets(text):
    """Return {preset_id: [ {id, name, disabled} ]} for preset-* blocks."""
    lines = text.splitlines()
    presets = {}
    current_preset = None
    in_plugins = False
    current = None
    for raw in lines:
        line = raw.rstrip("\n")
        stripped = line.strip()
        # preset block start: "- id: preset-<name>"
        m = re.match(r"-\s*id:\s*(preset-[\w-]+)\s*$", stripped)
        if m:
            current_preset = m.group(1)
            presets[current_preset] = []
            in_plugins = False
            current = None
            continue
        # the preset's own config id (id: dsh-go-companion[-full])
        if current_preset is not None and re.match(r"id:\s*dsh-go-companion", stripped):
            continue
        if current_preset is None:
            continue
        if stripped.startswith("plugins:"):
            in_plugins = True
            current = None
            continue
        if in_plugins:
            m = re.match(r"-\s*id:\s*([\w-]+)\s*$", stripped)
            if m:
                current = {"id": m.group(1), "name": None, "disabled": "false"}
                presets[current_preset].append(current)
                continue
            m = re.match(r"name:\s*'?\"?([\w@/.\-]+)'?\"?\s*$", stripped)
            if m and current is not None:
                current["name"] = m.group(1)
                continue
            m = re.match(r"disabled:\s*(.+)$", stripped)
            if m and current is not None:
                val = m.group(1).strip()
                if val.startswith("!!js"):
                    current["disabled"] = "conditional"
                    current["disabledExpr"] = val.split("!!js", 1)[1].strip()
                elif val == "true":
                    current["disabled"] = "true"
                else:
                    current["disabled"] = val
                continue
            # a new top-level "- id:" that is not a plugin ends the plugins list
            if re.match(r"-\s*id:\s*", stripped) and not re.match(r"-\s*id:\s*[\w-]+\s*$", stripped):
                in_plugins = False
    return presets


def main():
    ap = argparse.ArgumentParser(description="Extract DSH Go companion preset plugin registry")
    ap.add_argument("cordis", nargs="?", default="dsh-go-bridge/cordis.patch.yml",
                    help="path to the locked dsh-go-bridge/cordis.patch.yml")
    ap.add_argument("--out", default=None, help="output JSON path (default: next to this script)")
    args = ap.parse_args()

    cordis = pathlib.Path(args.cordis)
    raw = cordis.read_bytes()
    text = raw.decode("utf-8")
    sha = hashlib.sha256(raw).hexdigest()
    presets = parse_presets(text)
    out = {
        "schema": 1,
        "source": "dsh-go-bridge/cordis.patch.yml",
        "pin": PIN,
        "dshVersion": DSH_VERSION,
        "cordisSha256": sha,
        "presets": {},
    }
    for preset_id, plugins in presets.items():
        out["presets"][preset_id] = {
            "pluginCount": len(plugins),
            "plugins": [
                {
                    "id": p["id"],
                    "package": p["name"],
                    "capability": CAPABILITY.get(p["id"], ""),
                    "disabled": p["disabled"],
                }
                for p in plugins
            ],
        }
    dest = pathlib.Path(args.out) if args.out else pathlib.Path(__file__).with_name("tool-registry.json")
    dest.write_text(json.dumps(out, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    for pid, data in out["presets"].items():
        print(f"{pid}: {data['pluginCount']} plugins")
        for p in data["plugins"]:
            d = p["disabled"]
            flag = "" if d == "false" else f" [disabled={d}]"
            print(f"  - {p['id']} ({p['package']}){flag} :: {p['capability']}")
    print("cordisSha256:", sha)
    print("wrote", dest)


if __name__ == "__main__":
    sys.exit(main())
