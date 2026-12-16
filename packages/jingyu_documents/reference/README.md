# `jingyu_documents` 参考夹具（Work Modes IR 语义与拒绝例）

本目录是 R3 D0 的**参考夹具**，不是运行时依赖、也不是 Rust/Dart 代码。它把
`docs/plugins/samples/work-modes/src/engine.js`（下称 engine.js）的 IR 校验、规范化、
OOXML 生成、XLSX 回读、预览模型、模板补丁与 ZIP 安全语义固化为机器可核对的数据；
语义说明与缺口见 [`docs/r3/d0/ir-reference.md`](../../../../docs/r3/d0/ir-reference.md)。

- 事实源：`docs/plugins/samples/work-modes/src/engine.js`，基线
  `99761415b8f83a34fdbccde5973d69796b61d285`；依赖 `docx 9.16.2`、`pptxgenjs 4.0.1`、
  `jszip 3.10.1`、`xlsx 0.20.3`。
- 生成时间：2026-12-16（Asia/Shanghai）。
- 文件性质：JSON + engine.js 生成的金标准 OOXML 样件（`samples/`）+ 两个校验脚本。
  `samples/` 不含宏、外部关系或脚本；ZIP 炸弹/超限包只在内存中合成，不落盘。
- 复验结果（2026-12-16）：
  - `node packages/jingyu_documents/reference/tools/verify_fixtures.mjs all`
    → **434/434 checks passed, 0 failed**（Node v22.19.0）。
  - `dart packages/jingyu_documents/reference/tools/verify_extensions.dart`
    → **80/80 checks passed, 0 failed**（Dart SDK 3.14.0）。
  - 一次性探针把 `validation-cases.json` 226 条喂给当前 Dart `validateDocumentIr`：
    **224/226 一致**，仅 `kind-html-old-engine` / `kind-markdown-old-engine` 按设计不同
    （Dart 五格式扩展接受 html/markdown；engine.js 拒绝）。探针未提交。
  - `docs/plugins/samples/work-modes`：`node --test test/{engine,config,modes}.test.cjs` 14/14；
    `npm test`（含 Playwright/Chromium）20/20。

`.docx`/`.xlsx`/`.pptx` 样件由 engine.js 的依赖库真实生成。其中 DOCX、PPTX 会在
`docProps/core.xml` 写入当前 UTC 时间，因此**重新生成不会字节复现**存盘文件；XLSX 可字节复现。
清单里的 `sha256` 只标识本目录中存盘的那份文件；`writeCheck` 重新生成并逐部件比较
（忽略 `docProps/core.xml`）。Dart 包以固定元数据实现确定性输出（有意改进），所以
**不要用存盘 DOCX/PPTX 的 sha256 作为 Dart writer 的字节目标**；使用
`sample-manifest.json` 的 `checks` / `expectedReadBack` 做语义断言即可。

## 文件索引

| 文件 | 内容 | 条目 |
|---|---|---|
| `ir-samples.json` | 已接受的 minimal / full / edge IR（docx、xlsx、pptx） | 11 |
| `validation-cases.json` | `validateDocumentIr` 的接受/拒绝样例（含每个 throw 路径、边界、优先级） | 226（56 接受 / 170 拒绝） |
| `preview-cases.json` | `buildWorkbookPreviewModel` 的输出与拒绝 | 17（6 接受 / 11 拒绝） |
| `operation-cases.json` | `generateOfficeDocument`、`readWorkbook`、`updateWorkbookCell`、`patchDocxTemplate` | 105（32 接受 / 73 拒绝） |
| `zip-safety-cases.json` | `assertSafeZipPackage` 与字节/ZIP 上限、条目顺序 | 36（7 接受 / 29 拒绝） |
| `js-value-cases.json` | 纯 JSON 无法表达的 JS 值（`undefined`、`NaN`、`±Infinity`、稀疏数组、显式 `undefined` 键、boxed 原语、`Buffer`/`ArrayBuffer`、原型键） | 28 |
| `extension-cases.json` | **Dart-only** 五格式扩展中的 HTML/Markdown 校验（不属于 engine.js） | 16 samples + 64 cases |
| `sample-manifest.json` | 黄金样件清单：sha256、来源 IR、`expectedReadBack`、`checks`、`writeCheck`、确定性/语言观察 | 11 样件 |
| `samples/docx/*.docx` | `full.docx`、`minimal.docx`、`template.docx` | 3 |
| `samples/xlsx/*.xlsx` | `full.xlsx`、`minimal.xlsx`、`one-cell.xlsx`、`edge-cells.xlsx`、`edge-ref.xlsx`、`two-sheets.xlsx` | 6 |
| `samples/pptx/*.pptx` | `full.pptx`、`minimal.pptx` | 2 |
| `tools/verify_fixtures.mjs` | 把上述 engine.js 夹具逐条对 engine.js 重放（含 ZIP/SheetJS recipe 解释器） | — |
| `tools/verify_extensions.dart` | 把 `extension-cases.json` 对 Dart `lib/src/validation.dart` 重放 | — |

D0 包的职责是 validate / estimate / write stream / preview（见 `ir-reference.md` §7）。
`updateWorkbookCell` 与 `patchDocxTemplate` 不在 D0 包 API 内，仅作为 D1/D2 输入参考；
`sample-manifest.json` 中的 DOCX/PPTX 样件也不是 Dart writer 的逐字节模板。

## 消费约定

### 1. 纯 JSON 夹具（`ir-samples` / `validation-cases` / `preview-cases`）

- `expect: "accept"`：输入校验通过。对 `validation-cases.json`，engine.js 会**原样返回同一输入引用**；
  Dart `validateDocumentIr` 返回强类型 IR 并 `toJson()`（补默认值、丢未知键），所以 Dart 测试只断言
  “不抛异常”，**不要**断言返回的 JSON 等于输入（例如 `style` 缺省会在 `toJson()` 里补成 `"body"`，
  未知键被丢弃）。`preview-cases.json` 的 `output` 是 JS 预览模型；Dart 的 xlsx 预览对齐它，
  但空单元格统一为 `""`（参考模型保留 `null`/`undefined`/`""` 的区别，见
  `preview-empty-cells-preserved` 与 `js-value-cases.json`）。
- `expect: "reject"`：`error.name` 为 `TypeError` → Dart `DocumentErrorCategory.type`；
  `RangeError` → `.range`；`error.message` 逐字对比。Office 的消息/类别与 engine.js 一致是
  Lead 的决定（见 `ir-reference.md` §8）。带 `libraryDependent: true` 的条目属于原始库错误
  （JSZip / SheetJS），**不承诺** Dart 复现其文本/类型；Dart 应给受控错误。
- 超长/重复输入用哨兵以免 JSON 巨大：
  - `{"$repeat": {"text": "x", "count": 50001, "prefix": "", "suffix": ""}}` → `prefix + text.repeat(count) + suffix`
    （`prefix`/`suffix` 可省；`count` 为非负整数）。`text` 里可以是多 code unit 字符（如 `"😀"`）：
    总长度 = `text.length * count`，与 JS/Dart 的 UTF-16 code unit 语义一致。
  - `{"$repeatList": {"item": <任意 JSON>, "count": N}}` → 深拷贝 `item` `N` 次的数组。
  - 只在这两个文件与 `operation-cases`/`zip-safety`/`extension-cases` 的输入中出现；
    Dart 测试加载器需约 10 行展开函数（示例见 `tools/verify_extensions.dart` 的 `_expand`）。
    若不想支持哨兵，可只消费字面量输入（超长边界测试另行手写；`ir-reference.md` §3.1 给了具体值）。
- `validation-cases.json` 的 226 条覆盖了 `validateDocumentIr` 的每一条 throw 路径；`js-value-cases.json`
  另给 28 条 JSON 不可表达的边角（`undefined`/`NaN`/`±Infinity` 等）——Dart 测试用 `double.nan`、
  `Uint8List`、缺失/null 等直接构造等价输入，不要把 `expression` 字符串喂给 `jsonDecode`。

### 2. 字节输入（`operation-cases` / `zip-safety-cases`）

这些用例的 `input.bytes` 是声明式 recipe，不是 IR；它们需要合成包，无法写成纯 IR。
`tools/verify_fixtures.mjs` 实现了 recipe 解释器（供 JS 侧复验）：

- `{"builder": "sample", "path": "samples/xlsx/full.xlsx"}`：读本目录样件；
- `{"builder": "empty"}`、`{"builder": "nonUint8", "value": "abc"}`、`{"builder": "zeros", "length": N}`、
  `{"builder": "garbage", "bytes": [...]}`：直接构造输入字节/非字节值；
- `{"builder": "zip", "entries": [{"name": "...", "content": "..." | {"repeat": {"text": " ", "count": N}} }], "folders": [...], "compression": "DEFLATE"}`：
  用 JSZip 合成任意 ZIP（路径穿越、重复名、17MiB 条目、65MiB 总量、高压缩比等）；
- `{"builder": "zipExtendSample", "sample": "samples/...", "addFiles": {"prefix": "extra-", "suffix": ".txt", "count": 502, "content": "x"}, "addEntries": [{"name": "...", "content": "..."} | {"folder": true, "name": "dir/"}]}`：
  在合法样件上增补条目（条目数 512/513 边界、允许/不安全路径、重复条目等）；
- `{"builder": "zipPatchSample", "sample": "samples/...", "ops": [{"entry": "xl/workbook.xml", "regex": "...", "flags": "s", "replace": "..." | {"prefix": "...", "repeat": {"text": "x", "count": N}, "suffix": "..."}} | {"entry": "...", "find": "...", "replace": "..."}]}`：
  改写字样部件（32 字符表名、重复表名、>50000 文本、控制字符、0 张表）；
- `{"builder": "sheetjs-workbook", "sheets": [{"name": "S", "ref": "A1", "cells": [{"r": "A1", "t": "s"|"n"|"b"|"e", "v": ..., "f": ..., "w": ...}]}]}`：
  用 SheetJS 合成工作簿（缓存公式、错误码、布尔、偏移/稀疏范围、17 表等）。

`expectedInputEntries` 断言合成输入的条目数（由 JSZip 的 `zip.files` 统计，目录也计入）。
Dart 测试**不要**依赖 JSZip 本身：用 Dart 的 ZIP 库合成等价包；对 `libraryDependent: true` 的
条目只断言“拒绝/受控错误”，不要断言原库错误文本。`updateWorkbookCell` 用例的
`input = {bytes, sheetName, address, value}`；`patchDocxTemplate` 用例的
`input = {bytes, values}`；`readWorkbook` 用例的 `input = {bytes}`。
`expectedOutput` 用于 `readWorkbook` / `buildWorkbookPreviewModel` 的返回值；
`expectedReadBack` 用于“传入字节的写操作或样件”：对返回的字节再调 `readWorkbook` 后比较；
`expectedShape` 仅用于超大的合法范围回读（如 `A1:IV1` → 1×256、`A1:A5000` → 5000×1），
内部单元格均为 `""`。

用例里的 `checks`（仅 `operation-cases`/`zip-safety`/`sample-manifest`）由校验脚本解释：
`partContains` / `partNotContains` / `partMatches`（对返回字节解 ZIP 看文件文本）、
`partPresent` / `partAbsent` / `noPartContains`（遍历所有文件部件）、`entryCount`、
`docxParagraphTexts`（按 `<w:p>` 抽取 `<w:t>` 文本并解码实体，比较段落文本数组）。
Dart 测试实现其需要的子集即可（通常：解 ZIP 取 `word/document.xml` / `xl/worksheets/sheet1.xml`
做包含断言；xlsx 用回读比较）。

### 3. 黄金样件（`samples/` + `sample-manifest.json`）

- 每个样件由 `ir-samples.json` 中指定 `irSample` 经 `generateOfficeDocument` 生成；
  `path`、`sizeBytes`、`sha256` 标识存盘文件；`deterministic=false` 的 DOCX/PPTX 记录
  `nondeterministicParts: ["docProps/core.xml"]`。`writeCheck` 重新生成并比较
  `ignoreParts` 之外的部件（XLSX 无忽略项）。
- `checks` 中的 XML 片段证明“真实 OOXML 语义”（标题样式、转义、公式无缓存、几何/字号/颜色、
  元数据、目录/entries 等）；Dart 自研最小包只需满足同等的**语义契约**（`ir-reference.md` §4、§8），
  不要求逐 XML 字节/部件名与 `docx`/`pptxgenjs` 相同（尤其 PPTX 的 notesSlides、slideMasters、
  slideLayouts、空目录条目、app.xml 细节，以及 SheetJS 的 `t="e"` 公式怪癖）。
- `samples/xlsx/*.xlsx` 的 `expectedReadBack` 是 `readWorkbook(bytes)` 的完整输出预期；
  其中 `minimal.xlsx`（`rows: []`）回读为 `[[""]]`、`edge-cells.xlsx` 公式回读为 `{formula}`、
  `edge-ref.xlsx` 回读补 `""`——这些是参考读取器的固定行为。
- **语言观察**：`pptx/full.pptx` 中文本 run 的 `lang` 是 `en-US`，整包无 `"zh-CN"`
  （`ANY('zh-CN')` 断言通过、`slide1.xml` 断言 `lang="en-US"`）；这是 pptxgenjs 4.0.1 对
  `presentation.lang='zh-CN'` 配置的实际输出，Dart writer 的 `zh-CN` 选择是待决项（§8 G-11）。

### 4. `extension-cases.json`（Dart-only，不喂给 engine.js）

HTML/Markdown 是共享 Dart 包单独声明的 IR，不在 engine.js 中（旧插件对两者均抛
`RangeError('文档类型不受支持')`，见 `validation-cases.json` 的 `kind-html-old-engine` /
`kind-markdown-old-engine`）。`extension-cases.json` 的 `samples`/`cases` 用当前 Dart
`ir.dart`/`validation.dart` 的形状与消息；`output` 是 `validateDocumentIr(input).toJson()`
（含补默认值：heading `level` 1、list `ordered: false`、未知键丢弃）。校验命令：

```powershell
# 从 packages/jingyu_documents 运行
dart packages/jingyu_documents/reference/tools/verify_extensions.dart
```

该脚本直接 import `lib/src/validation.dart`（不依赖包入口/其它未完成文件）。
若修改 HTML/Markdown IR 或校验，同步更新 `extension-cases.json` 与该脚本。
当前 80/80 通过。

## 复验

```powershell
# 需要已安装 work-modes 依赖（Node >= 22）
node packages/jingyu_documents/reference/tools/verify_fixtures.mjs all
# 或仅核心 JS 夹具（不含 ZIP 炸弹/17MiB 合成，更快）
node packages/jingyu_documents/reference/tools/verify_fixtures.mjs core
# 或仅操作/ZIP 夹具 + 样件
node packages/jingyu_documents/reference/tools/verify_fixtures.mjs operations

dart packages/jingyu_documents/reference/tools/verify_extensions.dart
```

`verify_fixtures.mjs` 只读仓库、不写文件；`all` 会在内存中合成 17MiB/65MiB ZIP（约 10–30 秒）。
脚本退出码非 0 表示有夹具与 engine.js 不一致，并逐条打印失败。
