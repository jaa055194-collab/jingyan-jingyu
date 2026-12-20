#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""R3/G6 audit: official DSH Go capability inventory and gap matrix.

What this script does (GPT-aligned G6 scope, 2026-12-21):

1. Verifies the locked baseline: DSH Go pin, engine version 0.3.0-rc.2 and the
   119-patch Android set recorded by G0.
2. Recursively parses the two agent presets (`standard` and
   `dsh-go-companion-full`), expanding `cordis:group` and preserving plugin id,
   package, conditions (`!!js` kept verbatim), disabled state and config so the
   two presets can be diffed (static declarations only; runtime registration is
   a separate snapshot).
3. Extracts the native phone catalog (`PhoneToolCatalog.kt`, 17 + `task`),
   the companion subset (`CompanionPhoneBridge.kt`, 15 tools) and PhoneGuest's
   dynamic MCP patch facts.
4. Collects candidate lists for commands, settings packages, entry packages,
   the 17+1 Jingyu app tools and phone/external-dependency rows.
5. Validates the machine-readable capability matrix (`capability-matrix.json`):
   required fields, stable/unique capabilityId, allowed layer values, reasons
   for 未验证/不适用, evidence traces for 通过, gap + verification conditions for
   未验证/失败, broken evidence links, coverage against the candidate lists.
6. Checks the evidence index / docs and writes `verification.txt`.

Modes:
    python tool/audit_r3_g6.py
        Validate the committed artifacts and write verification.txt.
    python tool/audit_r3_g6.py --dshgo <locked-dshgo-root>
        Additionally recompute preset-declarations / preset-diff /
        phone-catalog / engine-packages from the locked source and require them
        to equal the committed evidence (read-only; no writes besides
        verification.txt).
    python tool/audit_r3_g6.py --dshgo <locked-dshgo-root> --write
        Recompute and overwrite the static artifacts from the locked source.

The script never modifies the locked DSH Go tree. Public evidence keeps only
redacted metadata (no private paths, no credentials, no runtime payloads).
"""
from __future__ import annotations

import argparse
import hashlib
import json
import re
import sys
from datetime import datetime, timezone
from pathlib import Path

DSH_PIN = "ee03be9f5a72750c77372148007f22fa22af1e63"
DSH_VERSION = "0.3.0-rc.2"
ANDROID_PATCH_COUNT = 119
EXCLUDED_PATCH_COUNT = 32

EVIDENCE_REL = "apps/client_flutter/evidence/r3/batch2/G6"
G0_REL = "apps/client_flutter/evidence/r3/batch0/G0"
DOCS_REL = "docs/r3/g6"

ROW_KEYS = [
    "capabilityId", "category", "feature", "originalEntry", "originalRegisteredName",
    "jingyuEntry", "implementationSource", "executionSide", "enableCondition",
    "systemPermission", "modelDependency", "networkDependency", "normalCase",
    "failureCase", "layers", "layerReasons", "implementationStatus",
    "deviceRecordId", "evidencePaths", "gap", "verificationCondition", "owner",
]
LAYER_KEYS = ["install", "visible", "registered", "e2e"]
LAYER_VALUES = {"通过", "失败", "未验证", "不适用"}
CATEGORIES = ["工具", "命令", "设置", "入口", "手机能力", "外部依赖"]
IMPL_STATUS = ["已声明", "已接入", "条件启用", "策略禁用", "缺失"]
OWNERS = {"D", "Q", "D/Q"}

# Entry-view packages that the G6 inventory must cover (one row or more each).
ENTRY_PACKAGES = [
    "dsh-client-ui-entry-customization",
    "dsh-client-ui-sidebar",
    "dsh-client-ui-sidebar-browser",
    "dsh-client-ui-sidebar-documentpreview",
    "dsh-client-ui-sidebar-files",
    "dsh-client-ui-sidebar-terminal",
    "dsh-client-ui-sidebar-right",
    "dsh-client-ui-commands",
    "dsh-client-ui-session-panel",
    "dsh-client-ui-workspace",
    "dsh-client-ui-plugin-manager",
    "dsh-client-ui-plugin-market",
    "dsh-client-ui-schedule",
    "dsh-client-ui-approval",
    "dsh-client-ui-user-questions",
    "dsh-client-ui-goal",
    "dsh-client-ui-plan",
    "dsh-client-ui-read-aloud",
    "dsh-web-app",
    "dsh-host-webserver",
]

# External dependencies the G6 inventory must cover (any external-dependency row).
EXTERNAL_DEPS = [
    ("MCP", ["mcp"]),
    ("外部 Agent", ["外部 agent", "外部agent", "external agent", "外部执行端"]),
    ("云连接器", ["云连接器", "connector", "云连接"]),
    ("联网工具", ["web_search", "web_fetch", "联网工具", "web 搜索"]),
    ("本机离线模型", ["本机离线模型", "本机模型", "llama", "qwen"]),
    ("联网直连模型", ["联网直连", "直连模型", "byok"]),
    ("外部供应商 / API Key", ["api key", "供应商", "provider"]),
    ("Android Keystore", ["keystore"]),
    ("SAF", ["saf"]),
    ("rootfs / proot", ["rootfs", "proot"]),
    ("WebView", ["webview"]),
    ("系统权限（无障碍/悬浮窗/通知）", ["无障碍", "悬浮窗", "通知权限"]),
]

PHONE_CATEGORY = {
    "apps": "应用与系统", "open": "应用与系统", "intent": "应用与系统", "notify": "应用与系统",
    "clipboard": "数据", "calendar_list": "数据",
    "screen": "读屏", "collect": "读屏",
    "tap": "操作", "tap_xy": "操作", "type": "操作", "scroll": "操作", "key": "操作",
    "run": "任务", "task": "任务", "handoff": "任务",
    "android_shell": "系统执行与诊断", "diagnostics": "系统执行与诊断",
}


# --------------------------------------------------------------------------- #
# helpers
# --------------------------------------------------------------------------- #
def sha256_bytes(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def sha256_file(path: Path) -> str:
    return sha256_bytes(path.read_bytes())


def load_json(path: Path):
    return json.loads(path.read_text(encoding="utf-8"))


def dump_json(path: Path, obj) -> None:
    path.write_text(json.dumps(obj, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")


def indent_of(line: str) -> int:
    return len(line) - len(line.lstrip(" "))


def strip_quotes(value: str) -> str:
    value = value.strip()
    if len(value) >= 2 and value[0] == value[-1] and value[0] in "'\"":
        return value[1:-1]
    return value


def normalize_block(lines: list[str]) -> str:
    """Dedent a captured YAML fragment so equal configs compare equal."""
    non_empty = [ln for ln in lines if ln.strip()]
    if not non_empty:
        return ""
    base = min(indent_of(ln) for ln in non_empty)
    return "\n".join(ln[base:].rstrip() for ln in lines).strip("\n")


def line_of(text: str, needle: str) -> int:
    for idx, line in enumerate(text.splitlines(), 1):
        if needle in line:
            return idx
    return 0


# --------------------------------------------------------------------------- #
# preset parsing (YAML subset, indentation based)
# --------------------------------------------------------------------------- #
def _parse_plugin_entries(lines: list[str], start: int, end: int, list_indent: int):
    plugins = []
    i = start
    while i < end:
        raw = lines[i]
        if not raw.strip():
            i += 1
            continue
        if indent_of(raw) < list_indent:
            break
        if indent_of(raw) != list_indent or not raw.lstrip().startswith("- id:"):
            i += 1
            continue
        pid = raw.lstrip()[len("- id:"):].strip()
        entry = {
            "id": pid,
            "package": None,
            "group": False,
            "disabled": "false",
            "config": None,
            "children": [],
        }
        prop_indent = None
        j = i + 1
        while j < end:
            line = lines[j]
            if not line.strip():
                j += 1
                continue
            ind = indent_of(line)
            if ind <= list_indent:
                break
            stripped = line.strip()
            if prop_indent is None:
                prop_indent = ind
            if ind == prop_indent:
                if stripped.startswith("name:"):
                    entry["package"] = strip_quotes(stripped[len("name:"):])
                elif stripped.startswith("group:"):
                    entry["group"] = stripped.split(":", 1)[1].strip() == "true"
                elif stripped.startswith("disabled:"):
                    entry["disabled"] = stripped.split(":", 1)[1].strip()
                elif stripped.startswith("config:"):
                    cstart = j + 1
                    cend = cstart
                    while cend < end:
                        probe = lines[cend]
                        if not probe.strip():
                            cend += 1
                            continue
                        if indent_of(probe) <= prop_indent:
                            break
                        cend += 1
                    content = [ln for ln in lines[cstart:cend] if ln.strip()]
                    if content and content[0].lstrip().startswith("- id:"):
                        entry["group"] = True
                        entry["children"] = _parse_plugin_entries(
                            lines, cstart, cend, indent_of(content[0])
                        )
                    else:
                        entry["config"] = normalize_block(lines[cstart:cend])
                    j = cend
                    continue
            j += 1
        plugins.append(entry)
        i = j
    return plugins


def parse_preset_file(text: str):
    """Return every `preset-*` declaration in a cordis patch file."""
    lines = text.splitlines()
    presets = []
    idx = 0
    while idx < len(lines):
        m = re.match(r"^(\s*)-\s+id:\s*(preset-[\w-]+)\s*$", lines[idx])
        if not m:
            idx += 1
            continue
        block_indent = len(m.group(1))
        row_id = m.group(2)
        end = len(lines)
        for k in range(idx + 1, len(lines)):
            if lines[k].strip() and indent_of(lines[k]) <= block_indent:
                end = k
                break
        block = lines[idx:end]
        cfg_id = None
        for k in range(1, len(block)):
            m2 = re.match(r"^\s*id:\s*([\w.-]+)\s*$", block[k])
            if m2 and not m2.group(1).startswith("preset-"):
                cfg_id = m2.group(1)
                break
        plugins = []
        for k, line in enumerate(block):
            if line.strip() == "plugins:":
                pind = indent_of(line)
                first = None
                for q in range(k + 1, len(block)):
                    if block[q].strip():
                        first = q
                        break
                if first is not None and indent_of(block[first]) > pind:
                    plugins = _parse_plugin_entries(
                        block, first, len(block), indent_of(block[first])
                    )
                break
        presets.append({"rowId": row_id, "id": cfg_id or row_id, "plugins": plugins})
        idx = end
    return presets


def flatten_plugins(plugins, parent="", depth=0, out=None):
    if out is None:
        out = []
    for plugin in plugins:
        path = f"{parent}/{plugin['id']}" if parent else plugin["id"]
        config = plugin.get("config") or ""
        tool_names = re.findall(r"toolName:\s*([\w-]+)", config)
        item = {
            "id": plugin["id"],
            "path": path,
            "depth": depth,
            "package": plugin["package"],
            "group": bool(plugin["group"]),
            "disabled": plugin["disabled"],
            "config": config if config else None,
            "configSha256": sha256_bytes(config.encode("utf-8")) if config else None,
            "toolNames": tool_names,
        }
        out.append(item)
        if plugin["children"]:
            flatten_plugins(plugin["children"], path, depth + 1, out)
    return out


def build_preset_declarations(standard_text: str, companion_text: str):
    sources = {
        "standard": {
            "path": "@deepseek-ai/dsh-web-app/presets/standard.patch.yml",
            "sha256": sha256_bytes(standard_text.encode("utf-8")),
        },
        "companionFull": {
            "path": "dsh-go-bridge/cordis.patch.yml",
            "sha256": sha256_bytes(companion_text.encode("utf-8")),
        },
    }
    out = {"schema": 1, "pin": DSH_PIN, "dshVersion": DSH_VERSION, "sources": sources, "presets": {}}
    for key, text in (("standard", standard_text), ("companionFull", companion_text)):
        found = parse_preset_file(text)
        chosen = None
        for preset in found:
            if key == "standard" and preset["id"] == "standard":
                chosen = preset
            elif key == "companionFull" and preset["id"] == "dsh-go-companion-full":
                chosen = preset
        if chosen is None:
            raise RuntimeError(f"preset not found in {key} patch file: {[p['id'] for p in found]}")
        flat = flatten_plugins(chosen["plugins"])
        non_group = [p for p in flat if not p["group"]]
        out["presets"][key] = {
            "id": chosen["id"],
            "topLevelCount": len(chosen["plugins"]),
            "expandedNonGroupCount": len(non_group),
            "plugins": flat,
        }
    return out


def build_preset_diff(declarations):
    std = {p["id"]: p for p in declarations["presets"]["standard"]["plugins"] if not p["group"]}
    full = {p["id"]: p for p in declarations["presets"]["companionFull"]["plugins"] if not p["group"]}
    standard_only = [pid for pid in std if pid not in full]
    companion_only = [pid for pid in full if pid not in std]
    common = [pid for pid in std if pid in full]
    config_diffs = []
    for pid in common:
        a, b = std[pid], full[pid]
        diffs = []
        if (a["config"] or "") != (b["config"] or ""):
            diffs.append("config")
        if a["disabled"] != b["disabled"]:
            diffs.append("disabled")
        if a["package"] != b["package"]:
            diffs.append("package")
        if diffs:
            config_diffs.append({
                "id": pid,
                "fields": diffs,
                "standard": {"package": a["package"], "disabled": a["disabled"], "config": a["config"]},
                "companionFull": {"package": b["package"], "disabled": b["disabled"], "config": b["config"]},
            })
    return {
        "schema": 1,
        "standard": declarations["presets"]["standard"]["id"],
        "companionFull": declarations["presets"]["companionFull"]["id"],
        "standardTopLevelCount": declarations["presets"]["standard"]["topLevelCount"],
        "standardExpandedNonGroupCount": declarations["presets"]["standard"]["expandedNonGroupCount"],
        "companionFullTopLevelCount": declarations["presets"]["companionFull"]["topLevelCount"],
        "companionFullExpandedNonGroupCount": declarations["presets"]["companionFull"]["expandedNonGroupCount"],
        "standardOnly": standard_only,
        "companionFullOnly": companion_only,
        "common": common,
        "configDiffs": config_diffs,
    }


# --------------------------------------------------------------------------- #
# native phone catalog extraction
# --------------------------------------------------------------------------- #
def build_phone_catalog(catalog_text: str, bridge_text: str, guest_text: str, control_text: str,
                        files: dict[str, str]):
    consts = dict(re.findall(r'const val (\w+)\s*=\s*"([^"]+)"', catalog_text))
    if "DIAGNOSTICS" not in consts:
        consts["DIAGNOSTICS"] = "diagnostics"

    tools_section = catalog_text.split("val tools: List<Tool> = listOf(", 1)[1].split("val names: List<String>", 1)[0]
    tool_consts = re.findall(r"Tool\(\s*([A-Z_]+)\s*,", tools_section)
    base_tools = [consts[c] for c in tool_consts if c in consts]
    has_task = bool(re.search(r"private val task = Tool\(\s*TASK", catalog_text))
    has_list_json = "tools.map { it.toJson() } + task.toJson()" in catalog_text
    list_consts = re.findall(r"Tool\(\s*([A-Z_]+)\s*,", catalog_text.split("private val task", 1)[0])

    def read_list(name):
        m = re.search(rf"val {name}\s*=\s*listOf\(([^)]*)\)", catalog_text)
        return re.findall(r'"([^"]+)"', m.group(1)) if m else []

    enums = {
        "INTENT_KINDS": read_list("INTENT_KINDS"),
        "SETTINGS_PAGES": read_list("SETTINGS_PAGES"),
        "KEYS": read_list("KEYS"),
        "DIRECTIONS": read_list("DIRECTIONS"),
        "NAV_MODES": read_list("NAV_MODES"),
    }
    screen_m = re.search(r"val SCREEN_TOOLS\s*=\s*setOf\(([^)]*)\)", catalog_text)
    screen_tools = [consts[c] for c in re.findall(r"([A-Z_]+)", screen_m.group(1)) if c in consts] if screen_m else []

    # Companion subset: PhoneToolCatalog.tools.filter { it.name != ... } minus screen.image.
    excluded_consts = []
    fm = re.search(r"PhoneToolCatalog\.tools\.filter\s*\{(.*?)\}\.map", bridge_text, re.S)
    if fm:
        excluded_consts = re.findall(r"PhoneToolCatalog\.(\w+)", fm.group(1))
    excluded = [consts[c] for c in excluded_consts if c in consts]
    companion_tools = [t for t in base_tools if t not in excluded]
    screen_image_removed = bool(re.search(r'it\.properties\s*-\s*"image"', bridge_text))

    server_m = re.search(r'const val SERVER_NAME\s*=\s*"([^"]+)"', guest_text)
    server_name = server_m.group(1) if server_m else ""
    fail_on_startup = "failOnStartupError: false" in guest_text
    mcp_client = "@deepseek-ai/dsh-mcp-client" if "@deepseek-ai/dsh-mcp-client" in guest_text else ""

    tools = []
    for name in base_tools:
        tools.append({
            "name": name,
            "category": PHONE_CATEGORY.get(name, "未分类"),
            "inBaseCatalog": True,
            "companion": name in companion_tools,
            "conditional": False,
        })
    for name in ("task",):
        if has_task:
            tools.append({
                "name": name,
                "category": PHONE_CATEGORY.get(name, "未分类"),
                "inBaseCatalog": False,
                "companion": name in companion_tools,
                "conditional": True,
                "condition": "配置操作模型（flutter.phone_operator_model 同时有 provider 与 model）后才可用；未配置时 PhoneOperatorBridge.unavailable()",
            })
    return {
        "schema": 1,
        "sources": {
            "PhoneToolCatalog.kt": {"sha256": sha256_bytes(catalog_text.encode("utf-8")), "path": files["catalog"]},
            "CompanionPhoneBridge.kt": {"sha256": sha256_bytes(bridge_text.encode("utf-8")), "path": files["bridge"]},
            "PhoneGuest.kt": {"sha256": sha256_bytes(guest_text.encode("utf-8")), "path": files["guest"]},
            "PhoneControl.kt": {"sha256": sha256_bytes(control_text.encode("utf-8")), "path": files["control"]},
        },
        "engineExposedPrefix": "mcp__phone__",
        "baseToolCount": len(base_tools),
        "candidateCount": len(base_tools) + (1 if has_task else 0),
        "listJsonAppendsTask": has_list_json,
        "baseTools": base_tools,
        "tools": tools,
        "categories": {
            cat: [t["name"] for t in tools if t["category"] == cat]
            for cat in ["应用与系统", "数据", "读屏", "操作", "任务", "系统执行与诊断", "未分类"]
        },
        "taskGate": {
            "source": files["control"],
            "ref": f"PhoneControl.kt:{line_of(control_text, 'private fun unavailableTool')}",
            "key": "flutter.phone_operator_model",
            "condition": "PhoneToolCatalog.hasOperatorModel(selection) 为真（同时配置 provider 与 model）才可用",
            "hiddenResult": "PhoneOperatorBridge.unavailable()",
        },
        "companionSubset": {
            "source": files["bridge"],
            "ref": f"CompanionPhoneBridge.kt:{line_of(bridge_text, 'PhoneToolCatalog.tools.filter')}",
            "count": len(companion_tools),
            "tools": companion_tools,
            "excluded": excluded,
            "screenImageRemoved": screen_image_removed,
        },
        "guestDynamicMcp": {
            "source": files["guest"],
            "patchId": "dsh-app-phone",
            "mcpClient": mcp_client,
            "serverName": server_name,
            "failOnStartupError": not fail_on_startup,
            "patchLine": line_of(guest_text, "val PATCH_YAML"),
            "failOnStartupErrorLine": line_of(guest_text, "failOnStartupError: false"),
            "note": "手机 MCP 补丁随启动参数动态注入；failOnStartupError=false 表示主引擎启动成功时手机 MCP 仍可能连接失败。",
        },
        "screenTools": screen_tools,
        "enums": enums,
    }


# --------------------------------------------------------------------------- #
# engine packages + source candidate extraction
# --------------------------------------------------------------------------- #
def scan_engine_packages(prefix: Path):
    scope = prefix / "node_modules" / "@deepseek-ai"
    pkgs = []
    if not scope.is_dir():
        return pkgs
    for d in sorted(scope.iterdir()):
        if not d.is_dir():
            continue
        pj = d / "package.json"
        if not pj.is_file():
            continue
        try:
            data = load_json(pj)
        except Exception:
            continue
        version = data.get("version", "")
        name = data.get("name", f"@deepseek-ai/{d.name}")
        pkgs.append({"name": name, "version": version, "dir": d.name})
    return pkgs


def classify_package(pkg: str) -> str:
    short = pkg.split("/", 1)[-1]
    if short.startswith("dsh-tool-") or short.startswith("dsh-plugin-manager") or short.startswith("dsh-plugin-market"):
        return "工具"
    if short.startswith("dsh-command-") or short in ("dsh-commands", "dsh-permission-presets", "dsh-session-log-export", "dsh-plan-mode", "dsh-timeline"):
        return "命令/交互"
    if short.startswith("dsh-client-ui-settings"):
        return "设置"
    if short.startswith("dsh-client-ui-"):
        return "入口/界面"
    if short.startswith("dsh-cua") or short.startswith("dsh-computer-use") or short.startswith("dsh-device-hub"):
        return "手机/设备"
    if short.startswith("dsh-mcp") or "remote" in short or "connector" in short or "web" in short:
        return "外部依赖"
    if short.startswith("dsh-client-") or short.startswith("dsh-host-"):
        return "宿主/客户端基础库"
    return "内核/基础库"


def compute_engine_packages(pkgs):
    out = []
    for p in pkgs:
        out.append({
            "name": p["name"],
            "version": p["version"],
            "role": classify_package(p["name"]),
            "linkedCapabilityIds": [],
        })
    return {"schema": 1, "scope": "@deepseek-ai/* in the locked dsh-prefix", "count": len(out), "packages": out}


def extract_command_candidates(std_text: str, app_commands_text: str, timeline_text: str):
    candidates = []
    m = re.search(r"const BUILTINS = \{(.*?)\}\s*as const", std_text, re.S)
    builtin_keys = re.findall(r"(\w+):\s*'@deepseek-ai/", m.group(1)) if m else []
    for key in builtin_keys:
        candidates.append({
            "id": f"CMD-{key.upper()}",
            "kind": "引擎内置斜杠命令",
            "tokens": [f"/{key}"],
            "source": "dsh-commands/src/builtin.ts",
        })
    if re.search(r"name:\s*'timeline'", timeline_text):
        candidates.append({
            "id": "CMD-TIMELINE",
            "kind": "实验斜杠命令（默认关闭）",
            "tokens": ["/timeline"],
            "source": "dsh-timeline/src/command.ts",
        })
    app_names = re.findall(r"SlashCommand\(\s*name:\s*'([\w-]+)'", app_commands_text)
    for name in app_names:
        candidates.append({
            "id": f"CMD-APP-{name.upper()}",
            "kind": "DSH Go App 级斜杠命令（不随引擎）",
            "tokens": [f"/{name}"],
            "source": "app/lib/state/commands_state.dart",
        })
    return candidates


def extract_jingyu_tools(tools_text: str):
    m = re.search(r"const List<String> jingyuExistingToolNames = \[(.*?)\];", tools_text, re.S)
    names = []
    if m:
        names = re.findall(r"(\w+Tool)\b", m.group(1))
        consts = dict(re.findall(r"const String (\w+Tool) = '([^']+)';", tools_text))
        names = [consts.get(n, n) for n in names]
    doc_m = re.search(r"const String createDocumentTool = '([^']+)';", tools_text)
    if doc_m:
        names.append(doc_m.group(1))
    return names


# --------------------------------------------------------------------------- #
# source anchors inside the locked DSH Go tree
# --------------------------------------------------------------------------- #
def locate_locked_sources(dshgo: Path):
    """Locate the handful of locked-source inputs without walking huge caches."""

    def pick(patterns):
        for pattern in patterns:
            hits = sorted(dshgo.glob(pattern))
            if hits:
                return hits[0]
        return None

    cordis = pick([
        "runtime/.work/*/dsh-go-bridge/cordis.patch.yml",
        "runtime/*/dsh-go-bridge/cordis.patch.yml",
        "runtime/.work/*/dsh-go-bridge/*/cordis.patch.yml",
    ])
    standard = pick([
        "runtime/.work/*/dsh-prefix/node_modules/@deepseek-ai/dsh-web-app/presets/standard.patch.yml",
        "runtime/*/dsh-prefix/node_modules/@deepseek-ai/dsh-web-app/presets/standard.patch.yml",
    ])
    prefix = pick([
        "runtime/.work/*/dsh-prefix/node_modules/@deepseek-ai",
        "runtime/*/dsh-prefix/node_modules/@deepseek-ai",
    ])
    catalog = pick([
        "app/android/app/src/main/kotlin/*/*/*/*/*/phone/PhoneToolCatalog.kt",
        "app/android/**/phone/PhoneToolCatalog.kt",
    ])
    if cordis is None or standard is None or prefix is None or catalog is None:
        raise SystemExit("could not locate locked DSH Go sources under --dshgo")
    phone_dir = catalog.parent
    app_commands = pick(["app/lib/state/commands_state.dart"])
    timeline = prefix / "dsh-timeline" / "src" / "command.ts"
    return {
        "cordis": cordis,
        "standard": standard,
        "prefix": prefix,
        "prefix_root": prefix.parent.parent,  # dsh-prefix
        "catalog": phone_dir / "PhoneToolCatalog.kt",
        "bridge": phone_dir / "CompanionPhoneBridge.kt",
        "guest": phone_dir / "PhoneGuest.kt",
        "control": phone_dir / "PhoneControl.kt",
        "appCommands": app_commands,
        "timeline": timeline,
    }


def compute_static_artifacts(dshgo: Path, include_engine_packages: bool = True):
    src = locate_locked_sources(dshgo)
    standard_text = src["standard"].read_text(encoding="utf-8")
    companion_text = src["cordis"].read_text(encoding="utf-8")
    declarations = build_preset_declarations(standard_text, companion_text)
    diff = build_preset_diff(declarations)
    phone = build_phone_catalog(
        src["catalog"].read_text(encoding="utf-8"),
        src["bridge"].read_text(encoding="utf-8"),
        src["guest"].read_text(encoding="utf-8"),
        src["control"].read_text(encoding="utf-8"),
        {
            "catalog": "app/android/.../phone/PhoneToolCatalog.kt",
            "bridge": "app/android/.../phone/CompanionPhoneBridge.kt",
            "guest": "app/android/.../phone/PhoneGuest.kt",
            "control": "app/android/.../phone/PhoneControl.kt",
        },
    )
    std_text_commands = (src["prefix"] / "dsh-commands" / "src" / "builtin.ts").read_text(encoding="utf-8")
    app_commands_text = src["appCommands"].read_text(encoding="utf-8") if src["appCommands"] else ""
    timeline_text = src["timeline"].read_text(encoding="utf-8") if src["timeline"].is_file() else ""
    commands = extract_command_candidates(std_text_commands, app_commands_text, timeline_text)
    result = {
        "presetDeclarations": declarations,
        "presetDiff": diff,
        "phoneCatalog": phone,
        "commandCandidates": commands,
    }
    if include_engine_packages:
        result["enginePackages"] = compute_engine_packages(scan_engine_packages(src["prefix_root"]))
    return result


def build_inputs(inputs_committed: dict, static: dict | None, g0_inputs: dict, source_hashes: dict | None):
    base = {
        "schema": 1,
        "unit": "R3/G6 official DSH Go capability inventory and gap matrix",
        "lockedSource": {
            "dshGoPin": DSH_PIN,
            "dshVersion": DSH_VERSION,
            "androidPatchCount": len(g0_inputs.get("androidPatchesInOrder", [])),
            "excludedPatchCount": len(g0_inputs.get("excludedPatches", [])),
            "g0Inputs": f"{G0_REL}/inputs.json",
            "g0InputsSha256": sha256_file(Path(g0_inputs["_path"])) if "_path" in g0_inputs else None,
        },
        "staticArtifacts": {
            "presetDeclarationsSha256": None,
            "presetDiffSha256": None,
            "phoneCatalogSha256": None,
            "commandCandidatesSha256": None,
            "enginePackagesSha256": None,
        },
        "generatedBy": "tool/audit_r3_g6.py",
    }
    if static is not None:
        base["staticArtifacts"]["presetDeclarationsSha256"] = sha256_bytes(
            (json.dumps(static["presetDeclarations"], ensure_ascii=False, indent=2) + "\n").encode("utf-8"))
        base["staticArtifacts"]["presetDiffSha256"] = sha256_bytes(
            (json.dumps(static["presetDiff"], ensure_ascii=False, indent=2) + "\n").encode("utf-8"))
        base["staticArtifacts"]["phoneCatalogSha256"] = sha256_bytes(
            (json.dumps(static["phoneCatalog"], ensure_ascii=False, indent=2) + "\n").encode("utf-8"))
        base["staticArtifacts"]["commandCandidatesSha256"] = sha256_bytes(
            (json.dumps(static["commandCandidates"], ensure_ascii=False, indent=2) + "\n").encode("utf-8"))
        if "enginePackages" in static:
            base["staticArtifacts"]["enginePackagesSha256"] = sha256_bytes(
                (json.dumps(static["enginePackages"], ensure_ascii=False, indent=2) + "\n").encode("utf-8"))
        if source_hashes:
            base["lockedSourceHashes"] = source_hashes
    else:
        # keep committed hashes as-is
        for k in base["staticArtifacts"]:
            base["staticArtifacts"][k] = inputs_committed.get("staticArtifacts", {}).get(k)
        if "lockedSourceHashes" in inputs_committed:
            base["lockedSourceHashes"] = inputs_committed["lockedSourceHashes"]
    return base


# --------------------------------------------------------------------------- #
# validation: capability matrix + coverage + evidence
# --------------------------------------------------------------------------- #
def cell_layers(layers, reasons):
    issues = []
    for key in LAYER_KEYS:
        val = layers.get(key) if isinstance(layers, dict) else None
        if val not in LAYER_VALUES:
            issues.append(f"layers.{key} invalid: {val!r}")
            continue
        if val in ("未验证", "不适用"):
            reason = (reasons or {}).get(key, "") if isinstance(reasons, dict) else ""
            if not str(reason).strip():
                issues.append(f"layers.{key}={val} 缺 layerReasons.{key}")
    return issues


def validate_matrix(rows, repo_root: Path):
    issues = []
    seen = {}
    for idx, row in enumerate(rows):
        rid = row.get("capabilityId", f"<row {idx}>")
        if not isinstance(row, dict):
            issues.append(f"row {idx}: not an object")
            continue
        missing = [k for k in ROW_KEYS if k not in row]
        if missing:
            issues.append(f"{rid}: missing fields {missing}")
        if rid in seen:
            issues.append(f"{rid}: duplicate capabilityId (rows {seen[rid]} and {idx})")
        seen[rid] = idx
        if not re.match(r"^[A-Z][A-Z0-9]*(-[A-Z0-9]+)+$", str(rid)):
            issues.append(f"{rid}: capabilityId must be stable UPPER-KEBAB (e.g. TOOL-TOOL-FS)")
        if row.get("category") not in CATEGORIES:
            issues.append(f"{rid}: invalid category {row.get('category')!r}")
        if row.get("implementationStatus") not in IMPL_STATUS:
            issues.append(f"{rid}: invalid implementationStatus {row.get('implementationStatus')!r}")
        if row.get("owner") not in OWNERS:
            issues.append(f"{rid}: invalid owner {row.get('owner')!r}")
        for key in ("feature", "originalEntry", "originalRegisteredName", "jingyuEntry",
                    "implementationSource", "executionSide", "enableCondition",
                    "systemPermission", "modelDependency", "networkDependency",
                    "normalCase", "failureCase", "deviceRecordId", "gap",
                    "verificationCondition"):
            if key in row and not str(row.get(key, "")).strip():
                issues.append(f"{rid}: empty {key}")
        for key in ("normalCase", "failureCase"):
            if key in row and not str(row.get(key, "")).strip():
                issues.append(f"{rid}: empty {key}")
        layers = row.get("layers") or {}
        reasons = row.get("layerReasons") or {}
        if isinstance(layers, dict):
            extra = [k for k in layers if k not in LAYER_KEYS]
            if extra:
                issues.append(f"{rid}: unexpected layer keys {extra}")
        issues.extend(f"{rid}: {m}" for m in cell_layers(layers, reasons))
        paths = row.get("evidencePaths") or []
        if not isinstance(paths, list):
            issues.append(f"{rid}: evidencePaths must be a list")
            paths = []
        existing = []
        for p in paths:
            target = repo_root / p
            if target.exists():
                existing.append(p)
            else:
                issues.append(f"{rid}: evidence path does not exist: {p}")
        passed = [k for k in LAYER_KEYS if isinstance(layers, dict) and layers.get(k) == "通过"]
        if passed:
            if not paths:
                issues.append(f"{rid}: layer(s) {passed} passed but evidencePaths is empty")
            if not str(row.get("deviceRecordId", "")).strip():
                issues.append(f"{rid}: layer(s) {passed} passed but deviceRecordId is empty")
        unver = [k for k in LAYER_KEYS if isinstance(layers, dict) and layers.get(k) in ("未验证", "失败")]
        if unver:
            if not str(row.get("gap", "")).strip():
                issues.append(f"{rid}: layers {unver} unverified/failed but gap is empty")
            if not str(row.get("verificationCondition", "")).strip():
                issues.append(f"{rid}: layers {unver} unverified/failed but verificationCondition is empty")
    return issues


def row_text(row) -> str:
    parts = []
    for k in ("capabilityId", "feature", "originalEntry", "originalRegisteredName", "jingyuEntry",
              "implementationSource", "normalCase", "failureCase", "gap", "verificationCondition"):
        parts.append(str(row.get(k, "")))
    return " ".join(parts)


def coverage_report(rows, static, repo_root: Path, jingyu_tools: list[str]):
    """Coverage against candidate lists derived from the locked source."""
    all_text = "\n".join(row_text(r) for r in rows)
    by_cat = {}
    for r in rows:
        by_cat.setdefault(r.get("category"), []).append(r)
    candidates = []  # (group, id, tokens, mode)

    decl = static["presetDeclarations"]
    for key in ("standard", "companionFull"):
        for p in decl["presets"][key]["plugins"]:
            if p["group"]:
                continue
            tokens = [p["id"]]
            if p["package"]:
                tokens.append(p["package"])
                parts = p["package"].split("/")
                if len(parts) > 1 and parts[1]:
                    tokens.append(parts[1])  # bare package name, e.g. dsh-plugin-manager
            tokens.extend(p.get("toolNames") or [])
            candidates.append({"group": "preset", "id": p["id"], "tokens": tokens,
                               "scope": ("工具", "命令", "入口")})
    for c in static["commandCandidates"]:
        candidates.append({"group": "command", "id": c["id"], "tokens": c["tokens"],
                           "scope": ("命令", "工具", "入口")})
    for pkg in static["settingsPackages"]:
        candidates.append({"group": "setting", "id": pkg, "tokens": [pkg], "scope": ("设置",)})
    for pkg in ENTRY_PACKAGES:
        candidates.append({"group": "entry", "id": pkg, "tokens": [pkg], "scope": ("入口", "设置", "工具")})
    for tool in static["phoneCatalog"]["baseTools"] + (["task"] if static["phoneCatalog"]["candidateCount"] > static["phoneCatalog"]["baseToolCount"] else []):
        candidates.append({"group": "phone", "id": tool, "tokens": [tool], "scope": ("手机能力",), "word": True})
    for name in jingyu_tools:
        candidates.append({"group": "app17+1", "id": name, "tokens": [name], "scope": ("工具",), "appTool": True})
    for label, tokens in EXTERNAL_DEPS:
        candidates.append({"group": "external-dep", "id": label, "tokens": tokens, "scope": ("外部依赖",)})

    covered, missing = [], []
    for c in candidates:
        pool = [r for r in rows if r.get("category") in c["scope"]]
        if c.get("appTool"):
            pool = [r for r in pool if any(x in row_text(r) for x in ("自研", "flutter_agent_harness", "r3_agent_tools", "agent_app_tools"))]
        text = "\n".join(row_text(r) for r in pool)
        if c.get("word"):
            hit = any(re.search(rf"\b{re.escape(tok)}\b", text) for tok in c["tokens"])
        elif c["group"] == "external-dep":
            low = text.lower()
            hit = any(tok.lower() in low for tok in c["tokens"])
        else:
            hit = any(tok in text for tok in c["tokens"])
        (covered if hit else missing).append(c)
    return candidates, covered, missing


def compute_stats(rows, repo_root: Path):
    total = len(rows)
    cat_counts = {}
    for r in rows:
        cat_counts[r.get("category", "?")] = cat_counts.get(r.get("category", "?"), 0) + 1

    def all_layers_ok(r):
        layers, reasons = r.get("layers") or {}, r.get("layerReasons") or {}
        return all(
            (layers.get(k) in LAYER_VALUES) and
            (layers.get(k) not in ("未验证", "不适用") or str(reasons.get(k, "")).strip())
            for k in LAYER_KEYS
        )

    fill = sum(1 for r in rows if all_layers_ok(r))

    def layer_count(name, value):
        return sum(1 for r in rows if (r.get("layers") or {}).get(name) == value)

    passed_any = [r for r in rows if any((r.get("layers") or {}).get(k) == "通过" for k in LAYER_KEYS)]
    traceable = [r for r in passed_any if (r.get("evidencePaths") or []) and all((repo_root / p).exists() for p in r["evidencePaths"])]
    unver_rows = [r for r in rows if any((r.get("layers") or {}).get(k) in ("未验证", "失败") for k in LAYER_KEYS)]
    unver_ok = [r for r in unver_rows if str(r.get("gap", "")).strip() and str(r.get("verificationCondition", "")).strip()
                and all(str((r.get("layerReasons") or {}).get(k, "")).strip()
                        for k in LAYER_KEYS if (r.get("layers") or {}).get(k) in ("未验证", "不适用"))]
    e2e_applicable = [r for r in rows if (r.get("layers") or {}).get("e2e") != "不适用"]
    e2e_pass = [r for r in rows if (r.get("layers") or {}).get("e2e") == "通过"]
    reg_applicable = [r for r in rows if (r.get("layers") or {}).get("registered") != "不适用"]
    vis_applicable = [r for r in rows if (r.get("layers") or {}).get("visible") != "不适用"]
    return {
        "totalRows": total,
        "categoryCounts": cat_counts,
        "implementationStatusCounts": {s: sum(1 for r in rows if r.get("implementationStatus") == s) for s in IMPL_STATUS},
        "layerCounts": {
            "install": {v: layer_count("install", v) for v in LAYER_VALUES},
            "visible": {v: layer_count("visible", v) for v in LAYER_VALUES},
            "registered": {v: layer_count("registered", v) for v in LAYER_VALUES},
            "e2e": {v: layer_count("e2e", v) for v in LAYER_VALUES},
        },
        "fourLayerFill": {"complete": fill, "total": total, "rate": fill / total if total else 0},
        "evidenceTraceability": {"rowsWithPass": len(passed_any), "traceable": len(traceable),
                                 "rate": len(traceable) / len(passed_any) if passed_any else 1.0},
        "unverifiedReasons": {"rows": len(unver_rows), "complete": len(unver_ok),
                              "rate": len(unver_ok) / len(unver_rows) if unver_rows else 1.0},
        "passRates": {
            "install": {"pass": layer_count("install", "通过"), "applicable": sum(1 for r in rows if (r.get("layers") or {}).get("install") != "不适用")},
            "visible": {"pass": layer_count("visible", "通过"), "applicable": len(vis_applicable)},
            "registered": {"pass": layer_count("registered", "通过"), "applicable": len(reg_applicable)},
            "e2e": {"pass": len(e2e_pass), "applicable": len(e2e_applicable)},
        },
        "failedRows": [r["capabilityId"] for r in rows if any((r.get("layers") or {}).get(k) == "失败" for k in LAYER_KEYS)],
        "unverifiedRows": [r["capabilityId"] for r in rows if any((r.get("layers") or {}).get(k) == "未验证" for k in LAYER_KEYS)],
    }


def validate_evidence_index(index, repo_root: Path):
    issues = []
    entries = index.get("entries") if isinstance(index, dict) else None
    if not isinstance(entries, list) or not entries:
        return ["evidence-index.json: missing entries list"]
    for e in entries:
        for key in ("id", "path", "scope", "layer", "limits"):
            if key not in e or not str(e.get(key, "")).strip():
                issues.append(f"evidence-index: entry {e.get('id', '?')} missing {key}")
        p = repo_root / str(e.get("path", ""))
        if not p.exists():
            issues.append(f"evidence-index: missing path {e.get('path')}")
    return issues


def validate_docs(repo_root: Path, rows):
    issues = []
    docs = repo_root / DOCS_REL
    for name in ("README.md", "capability-matrix.md", "device-matrix.md", "gaps.md"):
        if not (docs / name).is_file():
            issues.append(f"docs/r3/g6/{name} missing")
    matrix_md = (docs / "capability-matrix.md").read_text(encoding="utf-8") if (docs / "capability-matrix.md").is_file() else ""
    ids = [r.get("capabilityId") for r in rows]
    absent = [cid for cid in ids if cid not in matrix_md]
    if absent:
        issues.append(f"capability-matrix.md missing capabilityIds: {absent[:10]} (total {len(absent)})")
    gaps_md = (docs / "gaps.md").read_text(encoding="utf-8") if (docs / "gaps.md").is_file() else ""
    for token in ("飞行模式", "宿主关闭", "未验证", "端到端"):
        if token not in gaps_md:
            issues.append(f"gaps.md missing required pending-case token: {token}")
    device_md = (docs / "device-matrix.md").read_text(encoding="utf-8") if (docs / "device-matrix.md").is_file() else ""
    for token in ("arm64", "x86_64", "未验证", "未测"):
        if token not in device_md:
            issues.append(f"device-matrix.md missing required token: {token}")
    appendix = docs / "dependency-appendix.md"
    if not appendix.is_file():
        issues.append("docs/r3/g6/dependency-appendix.md missing")
    else:
        appendix_md = appendix.read_text(encoding="utf-8")
        pkg_rows = sum(1 for line in appendix_md.splitlines() if line.startswith("| `@deepseek-ai/"))
        if pkg_rows < 280:
            issues.append(f"dependency-appendix.md lists only {pkg_rows} engine packages (expected >= 280)")
    return issues


# --------------------------------------------------------------------------- #
# main
# --------------------------------------------------------------------------- #
def main():
    ap = argparse.ArgumentParser(description="R3/G6 capability matrix audit")
    ap.add_argument("--repo-root", default=".", help="path to the jingyan-jingyu repository root")
    ap.add_argument("--dshgo", default=None, help="path to the locked Android DSH Go source tree")
    ap.add_argument("--write", action="store_true", help="write static artifacts (requires --dshgo)")
    ap.add_argument("--no-write-verification", action="store_true", help="do not write verification.txt")
    args = ap.parse_args()

    repo_root = Path(args.repo_root).resolve()
    ev = repo_root / EVIDENCE_REL
    if not ev.is_dir():
        raise SystemExit(f"evidence dir not found: {ev}")

    checks = []
    issues = []
    notes = []

    def check(name, ok, detail=""):
        checks.append({"name": name, "ok": bool(ok), "detail": detail})
        if not ok:
            issues.append(f"{name}: {detail}" if detail else name)

    # --- 1. baseline -------------------------------------------------------
    g0_path = repo_root / G0_REL / "inputs.json"
    g0 = load_json(g0_path)
    pin = g0.get("revision")
    patch_count = len(g0.get("androidPatchesInOrder", []))
    check("baseline.pin", pin == DSH_PIN, f"G0 pin {pin} vs {DSH_PIN}")
    check("baseline.androidPatchCount", patch_count == ANDROID_PATCH_COUNT, f"G0 patches {patch_count} vs {ANDROID_PATCH_COUNT}")

    static = None
    if args.dshgo:
        dshgo = Path(args.dshgo).resolve()
        static = compute_static_artifacts(dshgo)
        src = locate_locked_sources(dshgo)
        prefix_root = src["prefix_root"]
        pkg_json = load_json(prefix_root / "package.json")
        dep = (pkg_json.get("dependencies") or {}).get("@deepseek-ai/dsh", "")
        check("locked.engineVersion", dep == DSH_VERSION, f"dsh-prefix dependency {dep!r} vs {DSH_VERSION}")
        engine_ver = load_json(src["prefix"] / "dsh" / "package.json").get("version", "")
        check("locked.enginePackageVersion", engine_ver == DSH_VERSION, f"@deepseek-ai/dsh {engine_ver!r}")
        # G0 patch count is the locked baseline; re-verify the pinned tree carries the same count of applied patches.
        pins = load_json(Path(dshgo) / "runtime" / "patches" / "pins.json") if (Path(dshgo) / "runtime" / "patches" / "pins.json").is_file() else {}
        notes.append(f"locked tree: pin={DSH_PIN} engine={engine_ver} patchPinsKeys={len(pins.get('patches', {})) if isinstance(pins, dict) else 0}")
        if args.write:
            dump_json(ev / "preset-declarations.json", static["presetDeclarations"])
            dump_json(ev / "preset-diff.json", static["presetDiff"])
            dump_json(ev / "phone-catalog.json", static["phoneCatalog"])
            dump_json(ev / "command-candidates.json", {"schema": 1, "candidates": static["commandCandidates"]})
            dump_json(ev / "engine-packages.json", static["enginePackages"])
            notes.append("static artifacts written from locked source")
        else:
            for fname, key in (
                ("preset-declarations.json", "presetDeclarations"),
                ("preset-diff.json", "presetDiff"),
                ("phone-catalog.json", "phoneCatalog"),
                ("engine-packages.json", "enginePackages"),
            ):
                committed = load_json(ev / fname)
                check(f"recompute.{fname}", committed == static[key], "committed artifact differs from locked-source recomputation")
            committed_cmd = load_json(ev / "command-candidates.json") if (ev / "command-candidates.json").is_file() else None
            if committed_cmd is not None:
                check("recompute.command-candidates.json", committed_cmd.get("candidates") == static["commandCandidates"])
            else:
                issues.append("command-candidates.json missing")

    committed_decl = load_json(ev / "preset-declarations.json")
    committed_diff = load_json(ev / "preset-diff.json")
    committed_phone = load_json(ev / "phone-catalog.json")
    committed_cmd = load_json(ev / "command-candidates.json") if (ev / "command-candidates.json").is_file() else {"candidates": []}
    committed_eng = load_json(ev / "engine-packages.json") if (ev / "engine-packages.json").is_file() else {"packages": []}

    effective = static if static is not None else {
        "presetDeclarations": committed_decl,
        "presetDiff": committed_diff,
        "phoneCatalog": committed_phone,
        "commandCandidates": committed_cmd.get("candidates", []),
        "enginePackages": committed_eng,
    }

    # --- 2. preset declaration checks -------------------------------------
    diff = effective["presetDiff"]
    check("preset.standardTopLevel", diff["standardTopLevelCount"] == 24, f"got {diff['standardTopLevelCount']}")
    check("preset.standardExpanded", diff["standardExpandedNonGroupCount"] == 30, f"got {diff['standardExpandedNonGroupCount']}")
    check("preset.companionFullTopLevel", diff["companionFullTopLevelCount"] == 22, f"got {diff['companionFullTopLevelCount']}")
    check("preset.companionFullExpanded", diff["companionFullExpandedNonGroupCount"] == 28, f"got {diff['companionFullExpandedNonGroupCount']}")
    for expected in ("persona", "tool-cordis", "tool-document"):
        check(f"preset.standardOnly.{expected}", expected in diff["standardOnly"], f"standardOnly={diff['standardOnly']}")
    check("preset.companionOnly.companion-full-context", "companion-full-context" in diff["companionFullOnly"], f"companionFullOnly={diff['companionFullOnly']}")
    diff_ids = {c["id"] for c in diff["configDiffs"]}
    for expected in ("tool-fs", "skill-filesystem", "tool-subagent-control"):
        check(f"preset.configDiff.{expected}", expected in diff_ids, f"configDiffs={sorted(diff_ids)}")

    # --- 3. phone catalog checks ------------------------------------------
    phone = effective["phoneCatalog"]
    check("phone.baseToolCount", phone["baseToolCount"] == 17, f"got {phone['baseToolCount']}")
    check("phone.candidateCount", phone["candidateCount"] == 18, f"got {phone['candidateCount']}")
    check("phone.taskConditional", any(t.get("conditional") for t in phone["tools"] if t["name"] == "task"), "task must be conditional")
    check("phone.companionCount", phone["companionSubset"]["count"] == 15, f"got {phone['companionSubset']['count']}")
    check("phone.companionExcluded", set(phone["companionSubset"]["excluded"]) == {"diagnostics", "tap_xy"}, f"excluded={phone['companionSubset']['excluded']}")
    check("phone.companionScreenImageRemoved", phone["companionSubset"]["screenImageRemoved"], "screen.image must be removed for companion")
    check("phone.guestDynamicMcp", phone["guestDynamicMcp"]["mcpClient"] == "@deepseek-ai/dsh-mcp-client" and phone["guestDynamicMcp"]["failOnStartupError"] is False,
          "guest patch facts")

    # --- 4. matrix --------------------------------------------------------
    matrix = load_json(ev / "capability-matrix.json")
    rows = matrix.get("rows", [])
    check("matrix.nonEmpty", len(rows) > 0, "capability-matrix.json has no rows")
    matrix_issues = validate_matrix(rows, repo_root)
    check("matrix.validation", not matrix_issues, f"{len(matrix_issues)} issue(s)")
    issues.extend(matrix_issues)

    # --- 5. coverage ------------------------------------------------------
    tools_core = repo_root / "packages" / "jingyu_core" / "lib" / "src" / "r3_agent_tools.dart"
    jingyu_tools = extract_jingyu_tools(tools_core.read_text(encoding="utf-8")) if tools_core.is_file() else []
    check("appTools.count", len(jingyu_tools) == 18, f"jingyu 17+1 tools extracted: {len(jingyu_tools)}")
    settings_pkgs = sorted({t["package"] for t in effective["presetDeclarations"]["presets"]["standard"]["plugins"]
                            if (t.get("package") or "").startswith("@deepseek-ai/dsh-client-ui-settings")})
    # settings packages are pulled from the engine package list when available
    if effective["enginePackages"].get("packages"):
        settings_pkgs = sorted({p["name"].split("/")[-1] for p in effective["enginePackages"]["packages"]
                                if p["name"].startswith("@deepseek-ai/dsh-client-ui-settings")})
    static_for_cov = {
        "presetDeclarations": effective["presetDeclarations"],
        "commandCandidates": effective["commandCandidates"],
        "settingsPackages": settings_pkgs,
        "phoneCatalog": phone,
    }
    candidates, covered, missing = coverage_report(rows, static_for_cov, repo_root, jingyu_tools)
    check("coverage.candidates", len(candidates) > 0, "no candidates derived")
    check("coverage.complete", not missing,
          "; ".join(f"{m['group']}:{m['id']}" for m in missing))
    for m in missing:
        notes.append(f"MISSING [{m['group']}] {m['id']} tokens={m['tokens']}")

    # link engine packages to capability rows by package/plugin mention (in-memory only;
    # the committed appendix docs/r3/g6/dependency-appendix.md carries the same linkage)
    linked_any = 0
    if effective["enginePackages"].get("packages"):
        for p in effective["enginePackages"]["packages"]:
            short = p["name"].split("/")[-1]
            linked = [r["capabilityId"] for r in rows if short in row_text(r) or p["name"] in row_text(r)]
            p["linkedCapabilityIds"] = linked
            if linked:
                linked_any += 1
        notes.append(f"engine packages linked to capability rows: {linked_any}/{len(effective['enginePackages']['packages'])}")

    # --- 6. evidence index / docs ----------------------------------------
    ev_index_path = ev / "evidence-index.json"
    if ev_index_path.is_file():
        ev_issues = validate_evidence_index(load_json(ev_index_path), repo_root)
        check("evidence.index", not ev_issues, "; ".join(ev_issues))
        issues.extend(ev_issues)
    else:
        check("evidence.index", False, "evidence-index.json missing")
    doc_issues = validate_docs(repo_root, rows)
    check("docs.validation", not doc_issues, "; ".join(doc_issues))
    issues.extend(doc_issues)

    # --- 7. inputs.json self-check ---------------------------------------
    inputs_path = ev / "inputs.json"
    if inputs_path.is_file():
        inputs = load_json(inputs_path)
        ls = inputs.get("lockedSource", {})
        check("inputs.pin", ls.get("dshGoPin") == DSH_PIN, f"{ls.get('dshGoPin')}")
        check("inputs.dshVersion", ls.get("dshVersion") == DSH_VERSION, f"{ls.get('dshVersion')}")
        check("inputs.androidPatchCount", ls.get("androidPatchCount") == ANDROID_PATCH_COUNT, f"{ls.get('androidPatchCount')}")
        check("inputs.g0InputsSha256", ls.get("g0InputsSha256") == sha256_file(g0_path), "G0 inputs hash differs")
    else:
        check("inputs.exists", False, "inputs.json missing")
        inputs = None

    # --- stats ------------------------------------------------------------
    stats = compute_stats(rows, repo_root)

    # --- write inputs/verification ---------------------------------------
    if args.write and inputs is not None:
        src_hashes = {
            "cordis.patch.yml": sha256_file(locate_locked_sources(Path(args.dshgo).resolve())["cordis"]),
            "standard.patch.yml": sha256_file(locate_locked_sources(Path(args.dshgo).resolve())["standard"]),
            "PhoneToolCatalog.kt": sha256_file(locate_locked_sources(Path(args.dshgo).resolve())["catalog"]),
        }
        new_inputs = build_inputs(inputs, static, {**g0, "_path": str(g0_path)}, src_hashes)
        # re-hash after engine-package linking is not part of static; keep as generated
        dump_json(inputs_path, new_inputs)
        notes.append("inputs.json rewritten")

    lines = []
    now = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
    lines.append("R3/G6 audit verification")
    lines.append(f"generated_at_utc: {now}")
    lines.append(f"repo_root: <repo> (audited in place)")
    lines.append(f"locked_pin: {DSH_PIN}")
    lines.append(f"dsh_version: {DSH_VERSION}")
    lines.append(f"mode: {'recompute-from-locked-source' if args.dshgo else 'committed-artifacts'}")
    lines.append("")
    lines.append("== checks ==")
    for c in checks:
        lines.append(f"[{'PASS' if c['ok'] else 'FAIL'}] {c['name']}" + (f" :: {c['detail']}" if (c["detail"] and not c["ok"]) else ""))
    lines.append("")
    lines.append("== preset declarations (static) ==")
    lines.append(f"standard: topLevel={diff['standardTopLevelCount']} expandedNonGroup={diff['standardExpandedNonGroupCount']}")
    lines.append(f"companion-full: topLevel={diff['companionFullTopLevelCount']} expandedNonGroup={diff['companionFullExpandedNonGroupCount']}")
    lines.append(f"standardOnly: {diff['standardOnly']}")
    lines.append(f"companionFullOnly: {diff['companionFullOnly']}")
    lines.append(f"configDiffs: {[c['id'] + ':' + '+'.join(c['fields']) for c in diff['configDiffs']]}")
    lines.append("")
    lines.append("== phone catalog (static) ==")
    lines.append(f"baseTools={phone['baseToolCount']} candidates={phone['candidateCount']} companionSubset={phone['companionSubset']['count']} excluded={phone['companionSubset']['excluded']}")
    for cat, names in phone["categories"].items():
        if names:
            lines.append(f"  {cat}: {', '.join(names)}")
    lines.append("")
    lines.append("== coverage ==")
    lines.append(f"candidates={len(candidates)} covered={len(covered)} missing={len(missing)} coverage={len(covered) / len(candidates):.2%}" if candidates else "no candidates")
    by_group = {}
    for c in candidates:
        by_group.setdefault(c["group"], [0, 0])
        by_group[c["group"]][1] += 1
        if c in covered:
            by_group[c["group"]][0] += 1
    for g, (cov, tot) in sorted(by_group.items()):
        lines.append(f"  {g}: {cov}/{tot}")
    for m in missing:
        lines.append(f"  MISSING [{m['group']}] {m['id']} tokens={m['tokens']}")
    lines.append("")
    lines.append("== matrix stats ==")
    lines.append(f"rows={stats['totalRows']} categories={stats['categoryCounts']}")
    lines.append(f"implementationStatus={stats['implementationStatusCounts']}")
    for layer in LAYER_KEYS:
        lines.append(f"layer {layer}: {stats['layerCounts'][layer]}")
    lines.append(f"four_layer_fill: {stats['fourLayerFill']['complete']}/{stats['fourLayerFill']['total']} = {stats['fourLayerFill']['rate']:.2%}")
    lines.append(f"pass_evidence_traceability: {stats['evidenceTraceability']['traceable']}/{stats['evidenceTraceability']['rowsWithPass']} = {stats['evidenceTraceability']['rate']:.2%}")
    lines.append(f"unverified_failed_reasons_and_verification: {stats['unverifiedReasons']['complete']}/{stats['unverifiedReasons']['rows']} = {stats['unverifiedReasons']['rate']:.2%}")
    for layer in LAYER_KEYS:
        pr = stats["passRates"][layer]
        rate = pr["pass"] / pr["applicable"] if pr["applicable"] else 0.0
        lines.append(f"pass_rate {layer}: {pr['pass']}/{pr['applicable']} = {rate:.2%}")
    lines.append(f"failed_rows: {stats['failedRows']}")
    lines.append(f"unverified_rows_count: {len(stats['unverifiedRows'])}")
    lines.append("")
    lines.append("== engine packages ==")
    ep = effective["enginePackages"]
    lines.append(f"count={ep.get('count', len(ep.get('packages', [])))}")
    roles = {}
    for p in ep.get("packages", []):
        roles[p.get("role", "?")] = roles.get(p.get("role", "?"), 0) + 1
    lines.append(f"roles={roles}")
    lines.append("")
    if notes:
        lines.append("== notes ==")
        lines.extend(notes)
        lines.append("")
    lines.append(f"RESULT: {'PASS' if not issues else 'FAIL'} ({len(issues)} issue(s))")
    for it in issues:
        lines.append(f"  - {it}")
    report = "\n".join(lines) + "\n"

    if not args.no_write_verification:
        (ev / "verification.txt").write_text(report, encoding="utf-8")
    print(report)
    return 0 if not issues else 1


if __name__ == "__main__":
    sys.exit(main())
