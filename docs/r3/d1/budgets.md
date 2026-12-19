# R3/D1 生成预算与 DOCX 换行决定

- 单元：R3 批次 1 · D1「五格式生成器与互开」（3 个 PR 中的 1/3）。
- 前置：D0（PR #425）已合并；本文件定稿 D0 `decision.md` §4 的“建议 D1 采用的预算起点”。
- 执行环境：Windows 11 x64；Dart 3.14.0；Python 3.12.10（python-docx / openpyxl / python-pptx / lxml）。

## 1. 定稿预算

| 预算 | 定稿值 | 执行位置 | 拒绝方式 |
|---|---|---|---|
| DOCX 段落 | 2,000 | `validateDocumentIr`（D0 沿用参考） | `DocumentValidationException(range)` |
| XLSX 表 / 行 / 列 | 16 / 每表 5,000 / 256 | 同上 | 同上 |
| PPTX 页 / 每页要点 | 100 / 50 | 同上 | 同上 |
| 单文本字段 | 50,000 UTF-16 code units | 同上 | 同上 |
| XLSX 单元格文本 / 公式 | 32,767 / 8,192（Excel 硬限制） | XLSX 写出器 | `DocumentWriteException` |
| **XLSX 总单元格** | **100,000**（含空单元格，`sum(row.length)`） | `enforceDocumentBudgets`，`writeDocument` 产出任何字节之前 | `DocumentBudgetException(totalCells)` |
| **总文本** | **2,000,000 UTF-16 code units**，适用 DOCX / HTML / PPTX / Markdown | 同上 | `DocumentBudgetException(totalTextCodeUnits)` |
| **输出字节** | **16 MiB** | 流式逐块检查，交给消费者的累计字节永不超预算 | `DocumentBudgetException(outputBytes)` |
| **写时间** | **默认 5 s 软预算**，可用 `DocumentBudgets` 调整或 `withoutTimeLimit` 关闭 | 每个块边界检查，只计生成耗时 | `DocumentBudgetException(writeTime)` |
| 解包总量 / 单条 | 64 MiB / 16 MiB | 常量在本包导出，由 D1 安全读取器（2/3）执行 | 读取器受控异常 |

与 D0 起点的差异只有“从建议变为默认开启”。两点显式说明：

1. **XLSX 不套用 2,000,000 总文本**：D0 把该预算限定为 DOCX/HTML/PPTX/Markdown。XLSX 由总单元格（100,000）、单格 32,767/8,192 与输出 16 MiB 共同约束；`measureDocumentUsage` 仍统计其文本量供诊断。
2. **时间预算不含消费者耗时**：`Stopwatch` 在 `yield` 期间暂停，慢消费者/背压不会触发 `writeTime`。压缩在某一步内部阻塞时只能在下一个块边界中断，这与 D0 已记录的取消粒度限制一致；需要硬抢占时调用方应同时使用 `DocumentCancelToken` 并在隔离执行体中终止。

超预算或取消时**没有完整文档产出**：总量预算在任何字节之前拒绝；字节/时间预算在流中拒绝，调用方必须丢弃或删除已写出的部分文件（D2 落库需用临时文件 + 原子改名）。

## 2. API

```dart
const budgets = DocumentBudgets.defaults; // 上表默认
final usage = measureDocumentUsage(ir);   // totalCells / totalTextCodeUnits
enforceDocumentBudgets(ir);               // 预检，不产生字节
await for (final chunk in writeDocument(ir, budgets: budgets)) { ... }
```

`DocumentBudgetException` 暴露 `budget`（`totalCells` / `totalTextCodeUnits` / `outputBytes` / `writeTime`）、`limit` 与 `actual`（时间预算单位为 ms）。`lib/src/writers.dart` 的低级 `write*Bytes` 不做总量预算，公开入口是 `writeDocument`。

## 3. DOCX 换行（D0 §6 差异项的处置）

D0 记录：Word 把单个 `w:t` 里的字面 `\n`/`\r\n` 显示为空格，python-docx 按原换行回读。D1 决定：**段内 `\n`、`\r\n`、`\r` 各写成一个真实 `<w:br/>`**，每个源文本行一个 `<w:t xml:space="preserve">` 段；只有换行的段落写 `<w:r><w:br/></w:r>`；尾随换行保留为末尾 `<w:br/>`。标题与三种段落样式共用该逻辑。

- 不含换行的文档字节与 D0 **完全一致**（D0 样件 DOCX SHA-256 `1ead27a7…217e` 在 `test/docx_linebreak_test.dart` 锁定）。
- 含换行的 D0 参考夹具仅用于校验层，不锁定字节；`test/write_test.dart` 中两条旧断言已改为 `<w:br/>` 语义。
- 效果由 python-docx 读回（`paragraph.text` 含 `\n`）与 PR3 的 Word/LibreOffice 真实打开共同验证。

## 4. 样件与机器可读证据

`apps/client_flutter/evidence/r3/batch1/D1/`：

| 样件 | 字节 | 内容 |
|---|---:|---|
| `sample.docx` | 4,895 | 标题、2 个一级标题、真实编号列表、含 `<w:br/>` 的双行段、约 500 字长中文段 |
| `sample.xlsx` | 4,874 | 3 表；`001`、`=保持文本`、`+7 与 -9 与 @文本` 保持字符串；`SUM(C2:C4)`、`B2*C2` 显式公式无缓存 `<v>` |
| `sample.pptx` | 11,513 | 4 页中文标题 + 要点，可编辑文本框 |
| `sample.html` | 2,028 | 受限静态 HTML；CSP `default-src 'none'`；`<script>` 仅转义文本 |
| `sample.md` | 260 | 原文 UTF-8 逐字节 |

- `manifest.json`：字节、SHA-256、两次生成确定性、`usage`、预算与估算核对。
- `budget-report.json`：14 个接受/拒绝用例全过（100,000 单元格接受 / 100,020 拒绝且 0 块、2,000,000 与 2,000,001 文本边界、输出字节“恰好上限接受 / 上限-1 拒绝且消费者不超预算”、零时间预算中止、背压不计时、取消只有部分输出）。
- `interop-report.json`：独立 Python 读者读回 + 三 Office 格式修改再保存 + 包安全（CRC/路径/XML/无宏/无外部关系），`allPassed=true`。
- `bench-vm.json` / `bench-aot.json`：每场景独立子进程的时间、输出、RSS、确定性。

生成与复验命令见 `packages/jingyu_documents/README.md`「复验」。

## 5. 实测（本机，非设备承诺）

每场景独立子进程；全部 `deterministicAcrossRuns=true`。

| 场景 | VM 中位 | AOT 中位 | AOT 输出 | AOT 进程峰值 RSS |
|---|---:|---:|---:|---:|
| D1 样件 DOCX / XLSX / PPTX | 4.75 / 7.72 / 6.45 ms | 1.73 / 1.70 / 4.86 ms | 4,895 / 4,874 / 11,513 B | 27.7–30.2 MB |
| D1 样件 HTML / Markdown | 0.36 / 0.09 ms | 0.04 / 0.01 ms | 2,028 / 260 B | 14.8 / 14.6 MB |
| stress-docx（2,000 段长中文） | 53.80 ms | 53.93 ms | 20,382 B | 59.6 MB |
| stress-xlsx（80,000 单元格） | 193.31 ms | 194.85 ms | 477,059 B | 67.4 MB |
| stress-pptx（100 页 × 50 要点） | 86.91 ms | 75.45 ms | 167,945 B | 58.2 MB |
| stress-html / stress-markdown | 30.20 / 19.81 ms | 12.08 / 10.90 ms | 762,534 / 1,620,016 B | 48.6 / 78.7 MB |
| 取消（收到首块 512 B 后） | 41.8 / 42.5 ms（含 `dart run` 启动） | 0.579 / 1.70 ms | 仅 512 B 后抛 `DocumentCancelledException` | — |

最大场景 AOT ≤195 ms、峰值 RSS ≤78.7 MB，远低于 5 s 时间预算与 128 MiB 工作集目标；`budget-report.json` 的 100,000 单元格与 2,000,000 文本用例同样在默认预算内完成。

## 6. 未决与边界

- Android 真机/模拟器 AOT 仍未测；5 s 时间预算与 128 MiB 工作集目标需在设备上复核后收紧或放宽（D1/G0 后续）。
- PPTX 要点的 `\n` 仍按 D0 行为保留在 `<a:t>` 文本中；PR3 真实 Office/LibreOffice 互开若发现显示差异，将单独记录或跟进。
- `updateWorkbookCell` / `patchDocxTemplate` / `create_document` 审批落库不在本 PR；读取器在 2/3，互开证据在 3/3。
