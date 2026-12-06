# Host 模块边界检查（A-01）

目标是把 `docs/architecture/01-layering.md` 的“host 模块之间不得 import 实现文件”变成可执行门禁：冻结当前存量边，禁止新增；后续结构拆分只能减少，不能让依赖继续增长。

本 PR **不移动业务文件、不宣称现有依赖合理，也不减少任何存量边**。它只是后续 A-03/A-04/A-05 结构工作的前置约束。

## 运行

在仓库根目录：

```powershell
python tool/architecture/check_imports.py `
  --repo-root . `
  --policy tool/architecture/import_policy.json `
  --baseline tool/architecture/import_baseline.json `
  --fail-on-new
```

退出码：

- `0`：没有新增边；存量边减少时也会通过，并打印 `baseline still records N removed edge(s)` 提醒更新基线；
- `1`：出现基线外的新跨模块边，逐行给出源文件、行号和归一后的目标；
- `2`：policy/baseline 缺失、JSON 无效、路径越界或源码无法读取。

`import_policy.json` 使用 JSON 而不是 Runbook 草案中的 YAML，以继续只依赖 Python 标准库，不给 CI 新增第三方包。`hostLibRoot` 固定为 `apps/host/lib`，共享内核白名单沿用原 Runbook：

- `apps/host/lib/src/storage/**`
- `apps/host/lib/src/audit/**`
- `apps/host/lib/src/security/**`
- `apps/host/lib/src/config.dart`
- `apps/host/lib/src/auth/**`

## 边的定义

- 扫描 `apps/host/lib/**/*.dart` 的实际 `import` 指令（含条件 import 的每个 URI、拼接相邻字符串、严格 percent-decode、跳过行/块注释和多行字符串；非 raw URI 含反斜杠转义时直接 fail closed，避免用 `\x2f` 等隐藏真实目标）；同时处理 `package:jingyu_host/...` 和相对路径，目标统一为仓库内 POSIX 路径。
- `apps/host/lib/jingyu_host.dart` 等组合根入口、同顶层模块内部 import、`dart:`/第三方包、白名单共享内核不计为跨模块边。
- 只比较不同 `src/<top-module>` 之间的边。稳定的基线 key 是 `源文件 -> 目标文件`，不包含行号；行号只用于新增边诊断。
- 当前基线在 #256 合并后的 main（`08e44f80f3027e9622bfbc96c8b3608995c59ef0`）生成，共 **101 条**。它包含现有模块耦合以及 #255 新增的 `src/runtime` tick guard 边，冻结不代表认可这些边。
- 这是 Dart import 边检查，不解析 export、运行时服务定位、动态跳转或类型流；它不能替代人工架构评审。

## 更新基线

只有结构 PR 已经减少依赖时，才在人工核对当前扫描结果后显式重建：

```powershell
python tool/architecture/check_imports.py `
  --repo-root . `
  --policy tool/architecture/import_policy.json `
  --baseline tool/architecture/import_baseline.json `
  --write-baseline
```

`--write-baseline` 会覆盖基线文件。不得为了让 PR 变绿而直接登记新增边；确实需要新增架构依赖时，必须先在 PR 中解释并由人工调整设计/白名单。

CI 的 pull_request 门禁不只读取 PR 工作树里的基线，而是用 Git 读取 base commit 中的基线：

```powershell
python tool/architecture/check_imports.py `
  --repo-root . `
  --policy tool/architecture/import_policy.json `
  --baseline tool/architecture/import_baseline.json `
  --baseline-git-ref <base-commit-sha> `
  --allow-missing-baseline-ref `
  --fail-on-new
```

因此，PR 同时新增 import、运行 `--write-baseline` 并提交基线，不能把新增边伪装成存量。`--allow-missing-baseline-ref` 只用于基线文件首次引入的 bootstrap PR；base 已含基线时不会伪造通过。

## 负向与回归测试

```powershell
python -m unittest discover -s tool/architecture -p 'test_*.py' -v
```

测试覆盖相对/package import 归一、条件 import 的多个 URI、相邻字符串拼接、percent-decode 与无效编码、注释/多行字符串排除、共享内核与同模块忽略、组合根忽略、转义 URI fail closed、基线写入、基线外新增边失败、存量边减少、受保护 base 基线阻止同 PR 改写，以及配置错误；另在当前真实仓库执行 `--fail-on-new`，防止基线失效。
