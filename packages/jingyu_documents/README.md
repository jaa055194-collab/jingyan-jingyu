# jingyu_documents

鲸言鲸语 R3 五格式文档引擎（D0 样件 + D1 生成预算与换行修正）。纯 Dart SDK，**零第三方运行时依赖**，同一实现在 Dart VM 与 AOT 上工作；浏览器仍保留 `docs/plugins/samples/work-modes` 作为参考，不复用其 JS 依赖。

## 范围与边界

公开面只承担四项职责：

| 职责 | API | 说明 |
|---|---|---|
| 结构校验 | `validateDocumentIr(Object? input)` | 接受 JSON 兼容 Map，返回强类型 `DocumentIr`；拒绝信息保留 Work Modes 的 TypeError/RangeError 类别与中文文案。 |
| 体积估算 | `estimateDocument(DocumentIr)` | 返回预计字节数与保守上界；Markdown 精确，其余为启发式估计（不代替真实摘要）。 |
| 字节流 | `writeDocument(DocumentIr, {cancel, chunkSize, budgets})` | 输出 DOCX/XLSX/PPTX/HTML/Markdown；流式 ZIP+XML；可用 `DocumentCancelToken` 协作取消；`DocumentBudgets` 施加总量预算。 |
| 生成预算 | `measureDocumentUsage` / `enforceDocumentBudgets` | D1 新增：XLSX 总单元格 ≤100,000；DOCX/HTML/PPTX/Markdown 总文本 ≤2,000,000 code units；输出 ≤16 MiB；写时间默认 5 s 软预算。超限抛 `DocumentBudgetException`，见 `docs/r3/d1/budgets.md`。 |
| 预览模型 | `buildPreviewModel(DocumentIr)` | 从同一 IR 生成 JSON 兼容、纯文本预览模型；不含预渲染 HTML。 |

明确不在 D0 内：`updateWorkbookC`ell / `patchDocxTemplate`、读取任意既有 Office 文档生成预览（bytes→preview）、Office/LibreOffice 兼容编辑、D2 的 `create_document` 审批/发布/落库、旧 RTF 转换或预览。修改既有成品由 D1/D2 按 IR 再生成处理；旧 RTF 继续走现有 `save_file` 原格式读回/下载，见 `docs/r3/d0/rtf-compatibility.md`。

## 五格式 IR

DOCX/XLSX/PPTX 沿用 Work Modes `schemaVersion: 1` 与 `kind`。HTML/Markdown 是本包单独声明的扩展：**旧插件不接受这两种 kind**。

```json
{"schemaVersion":1,"kind":"docx","title":"标题","paragraphs":[{"text":"正文"},{"text":"一级标题","style":"heading1"},{"text":"要点","style":"bullet"}]}
{"schemaVersion":1,"kind":"xlsx","sheets":[{"name":"表1","rows":[["文本", 1, "", {"formula":"SUM(B1:B1)"}]]}]}
{"schemaVersion":1,"kind":"pptx","slides":[{"title":"第一页","bullets":["要点"]}]}
{"schemaVersion":1,"kind":"html","title":"HTML","blocks":[{"type":"heading","text":"H2","level":2},{"type":"paragraph","text":"行1\n行2"},{"type":"list","ordered":false,"items":["a","b"]}]}
{"schemaVersion":1,"kind":"markdown","text":"# 原文\n\n- 原样保留"}
```

- Office 极限与校验语义、35 条校验消息及拒绝例：`docs/r3/d0/ir-reference.md` 与 `reference/validation-cases.json`。
- HTML：仅 `heading`/`paragraph`/`list` 三种受限块，`level` 为 1..6 的整数，`ordered` 默认 false；块/每项列表 ≤2000，文本上限 50000 UTF-16 code units；不接受 raw HTML。
- Markdown：原文逐字节（UTF-8）保留；≤2,000,000 UTF-16 code units 且 ≤4 MiB；允许空源；显式拒绝非成对 UTF-16 代理项，避免静默替换为 U+FFFD。
- 未知键不参与输出（Dart 强类型规范化）；JS 参考保留未知键，这个差异已记录。
- 校验的空白判定镜像 JS `trim()`：U+FEFF 是空白，U+0085 不是。长度按 UTF-16 code unit，不按 rune 或字节数。

## 输出语义与安全

- DOCX：标题、正文、一级标题、真实编号列表；样式/编号/关系齐全；固定元数据，确保同 IR 同字节。**D1 起段内 `\n`/`\r\n`/`\r` 写成真实 `<w:br/>`**，Word 与 LibreOffice 中可见换行（D0 时 Word 会把 `w:t` 内的字面 LF 显示为空格）；无换行的文档字节与 D0 完全一致。
- XLSX：文本使用 inline string（`001`、`=1+1` 保持文本，不进公式）；有限数字写为数字；公式使用 `t="str"` + `<f>`，**不写缓存 `<v>`、不计算公式**，可被 openpyxl 与 SheetJS 读回为公式。写出器按 Excel 限额拒绝 >32767 字符的文本单元格与 >8192 字符的公式（校验仍对齐参考的 50000）。
- PPTX：固定主题/母版/版式，16:9，中文标题和要点；每页均为可编辑文本框；D0 样件 3 页。
- HTML：完整静态 UTF-8 文档，所有文本转义；CSP `default-src 'none'`、禁脚本/外链/表单；保留换行和列表。
- Markdown：原文 UTF-8，无 BOM、不换行规约、不改行尾空格。
- XML/HTML 无法表示的字符（孤立代理项、U+FFFE/U+FFFF、C0 控制字符）由写出器以 `DocumentWriteException` 受控拒绝；校验仍镜像参考正则。
- ZIP 自实现流式输出：raw DEFLATE、CRC32、data descriptor 与完整 central directory；固定 1980-01-01 时间戳、固定条目顺序、UTF-8 文件名；无 ZIP64，32 位溢出受控失败。不是从 HTML 改扩展名或把文本伪装为 Office 文件。
- 取消：默认分块为 65536 B；传入取消令牌时采用 ≤512 B 的取消切片，下一分块边界抛 `DocumentCancelledException`，不产出完整文档。
- 估算只是预览/预算提示；最终以真实输出字节与 SHA-256 为准。

## 使用

```dart
import 'package:jingyu_documents/jingyu_documents.dart';

final ir = validateDocumentIr({
  'schemaVersion': 1,
  'kind': 'docx',
  'title': '周报',
  'paragraphs': [
    {'text': '本周完成 D0 样件。'},
    {'text': '下一步', 'style': 'heading1'},
  ],
});
final estimate = estimateDocument(ir);
final preview = buildPreviewModel(ir);
final cancel = DocumentCancelToken();
final sink = BytesBuilder(copy: false);
await for (final chunk in writeDocument(ir, cancel: cancel)) {
  sink.add(chunk);
}
// sink.takeBytes() -> DOCX bytes
```

校验失败抛 `DocumentValidationException(type|range, message)`；写出失败抛 `DocumentWriteException`；取消抛 `DocumentCancelledException`；超总量预算抛 `DocumentBudgetException`（含 `budget`/`limit`/`actual`）。

### D1 预算要点

- 结构上限（校验层）：2,000 段 / 16 表 / 每表 5,000 行 / 256 列 / 100 页 / 每页 50 要点 / 单文本 50,000 code units，与 D0 参考一致。
- 总量预算（`writeDocument` 默认开启）：XLSX 总单元格 ≤100,000（含空单元格）；DOCX/HTML/PPTX/Markdown 总文本 ≤2,000,000 code units；输出字节 ≤16 MiB（流式检查，交给消费者的字节永不超预算）；写时间默认 5 s（只计生成耗时，消费者在块间的处理时间不计入；可用 `DocumentBudgets.withoutTimeLimit` 关闭或自行调大）。
- 超预算即中止：没有完整文档产出，调用方必须丢弃/删除已收到的部分字节。
- 解包侧预算常量（读取不受信任包时总量 ≤64 MiB、单条 ≤16 MiB）在本包导出，由 D1 安全读取器执行。

## 复验

```powershell
cd packages/jingyu_documents
dart pub get
dart analyze --fatal-infos
dart test

# 生成/复验 D0 样件、manifest、SHA-256
dart run tool/generate_samples.dart
python -X utf8 tool/verify_samples.py   # 需要 python-docx/openpyxl/python-pptx/lxml

# 每场景独立子进程的 VM/AOT 基准（时间、字节、RSS、取消）
dart run tool/bench.dart
dart compile exe tool/bench.dart -o build/d0_bench.exe
build/d0_bench.exe

# D1：样件 + manifest（含用量/预算字段）、预算接受/拒绝矩阵、VM/AOT 基准
dart run tool/generate_d1_samples.dart
dart run tool/verify_budgets.dart
dart run tool/bench.dart --unit R3/D1 ../../apps/client_flutter/evidence/r3/batch1/D1 ../../apps/client_flutter/evidence/r3/batch1/D1/bench-vm.json
dart compile exe tool/bench.dart -o build/d1_bench.exe
build/d1_bench.exe --unit R3/D1 ../../apps/client_flutter/evidence/r3/batch1/D1 ../../apps/client_flutter/evidence/r3/batch1/D1/bench-aot.json

# 浏览器参考夹具与 Dart 扩展夹具（仓库根，需 work-modes 的 npm 依赖）
node packages/jingyu_documents/reference/tools/verify_fixtures.mjs all
dart packages/jingyu_documents/reference/tools/verify_extensions.dart
```

本包运行时只依赖 Dart SDK（`dart:async/convert/io/typed_data`）。`archive`/`crypto`/`lints`/`test` 是 dev/test/tool 依赖；`archive` 只作独立 ZIP 读取校验器。

决策、候选对比、许可复核、旧 RTF 边界：`docs/r3/d0/decision.md`。样件与机器可读报告：`apps/client_flutter/evidence/r3/batch0/D0/`（D0）与 `apps/client_flutter/evidence/r3/batch1/D1/`（D1，含 `budget-report.json`、VM/AOT 基准与互开证据）。D1 预算决定：`docs/r3/d1/budgets.md`。
