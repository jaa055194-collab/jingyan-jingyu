# R3/G6 证据 · 官方 DSH Go 能力清点与差距表

本目录是 G6（官方 DSH Go 能力清点与差距表 / 完整能力与设备矩阵）的机器可读证据。配套文档：`docs/r3/g6/README.md`、`capability-matrix.md`、`device-matrix.md`、`gaps.md`、`dependency-appendix.md`。校验脚本：`tool/audit_r3_g6.py`。

## 文件

| 文件 | 说明 |
|---|---|
| `inputs.json` | 锁定基线摘要：DSH Go pin、引擎版本、119 项 Android 补丁、G0 inputs 哈希、静态证据哈希、锁定的源文件哈希 |
| `preset-declarations.json` | `standard`（顶层 24 / 展开非组 30）与 `dsh-go-companion-full`（顶层 22 / 展开非组 28）递归解析：插件 id、包名、组、disabled 条件、config 规范化文本、config sha256、toolName |
| `preset-diff.json` | 两预设差异：standard 独有 `persona`/`tool-cordis`/`tool-document`；companion-full 独有 `companion-full-context`；同名 config 差异 `tool-fs`/`skill-filesystem`/`tool-subagent-control` |
| `phone-catalog.json` | `PhoneToolCatalog` 17 基础工具 + `task` = 18 候选；伙伴子集 15（排除 `diagnostics`/`tap_xy`，移除 `screen.image`）；`task` 门控；`PhoneGuest` 动态 MCP 补丁（`failOnStartupError: false`）；系统意图/设置页/按键枚举 |
| `command-candidates.json` | 斜杠命令候选：builtin 6 + timeline 1 + DSH Go App 级 5 |
| `engine-packages.json` | 锁定 `dsh-prefix` 下 389 个 `@deepseek-ai/*` 包（包名/版本/归类） |
| `capability-matrix.json` | 统一能力母表 228 行：稳定 `capabilityId`、分类、原版入口/注册名、鲸言入口、实现来源、执行端、启用条件、系统权限、模型/网络依赖、正常用例、拒绝/失败恢复用例、四层状态与原因、实现状态、设备记录、证据路径、差距、补验条件、责任人 |
| `evidence-index.json` | 证据索引：每条证据的路径、可确认范围（scope）、对应层与限制；复用不得越界 |
| `verification.txt` | `python tool/audit_r3_g6.py --dshgo <locked>` 的输出：全部检查 PASS、覆盖率、四层填写率、通过率与未验证原因完整性 |
| `extract_tool_registry.py` + `tool-registry.json` | 早期切片：解析 `cordis.patch.yml` 两个伙伴预设（companion 4 条、companion-full 31 条）；已被 `preset-declarations.json` 完整覆盖，保留作对照 |
| `README.md` | 本文件 |

## 锁定输入

- 仓库：`ccch1mneyyy/dsh-Go`，pin `ee03be9f5a72750c77372148007f22fa22af1e63`（与 `apps/client_flutter/evidence/r3/batch0/G0/inputs.json` 一致）。
- 引擎：DSH `0.3.0-rc.2` + 119 项 Android 补丁。
- 静态输入（锁定源码树内）：`runtime/.work/<abi>/dsh-go-bridge/cordis.patch.yml`、`runtime/.work/<abi>/dsh-prefix/node_modules/@deepseek-ai/dsh-web-app/presets/standard.patch.yml`、`runtime/.work/<abi>/dsh-prefix/node_modules/@deepseek-ai/*`、`app/android/.../phone/{PhoneToolCatalog,PhoneControl,CompanionPhoneBridge,PhoneGuest}.kt`、`app/lib/state/commands_state.dart`。
- 公开证据只保留脱敏元数据（不含私有路径、凭据或运行时载荷）。

## 复现

```powershell
# 1) 校验已提交证据 + 矩阵，并重写 verification.txt
python tool/audit_r3_g6.py

# 2) 从锁定 DSH Go 源码重算静态证据并与已提交证据逐项比对（只读）
python tool/audit_r3_g6.py --dshgo <path/to/locked-dshgo>

# 3) 可选：从锁定源码重写静态证据
python tool/audit_r3_g6.py --dshgo <path/to/locked-dshgo> --write
```

2026-12-21 本机实跑（`--dshgo` 模式）：`recompute.preset-declarations.json`、`recompute.preset-diff.json`、`recompute.phone-catalog.json`、`recompute.engine-packages.json`、`recompute.command-candidates.json` 全部 PASS；`RESULT: PASS (0 issue(s))`。结果见 `verification.txt`。

## 口径说明

- **四层状态**：`通过 / 失败 / 未验证 / 不适用`；未验证与不适用必填原因；通过必须有真实证据路径与设备记录。安装 ≠ 界面可见 ≠ 工具注册 ≠ 端到端通过。
- **实现状态**：`已声明 / 已接入 / 条件启用 / 策略禁用 / 缺失`。
- `disabled` 条件原样保留（`!!js` 表达式）：`tool-bash`/`tool-pwsh` 为平台条件（Android 上 bash 启用、pwsh 禁用）；`tool-plugin-manager` 为 `!ctx.get('profileContext')`；`tool-plugin-market` 为 `true`（恒禁用）。
- **静态声明数 ≠ 运行时注册数**。公开层工具注册证据仅 G0 x86_64 会话日志中的 `read`/`write`；其余工具、全部斜杠命令与鲸言 `jingyu-persona` 下的注册均标「未验证」。
- 自研 `flutter_agent_harness` 的 17+1 应用工具（`APP-TOOL-*`）**不是** DSH 工具注册；`tool-document` 与鲸言 `create_document`/D2 五格式分别验收。
- 统计：母表 228 行；候选覆盖 147/147 = 100%；四层填写 228/228 = 100%；通过项证据可追溯 68/68 = 100%；未验证/失败原因与补验完整 207/207 = 100%；端到端通过 0/206 = 0%。
