# R3/D1（2/3）安全读取器：五格式 bytes→IR 与恶意输入拒绝

- 单元：R3 批次 1 · D1「五格式生成器与互开」（3 个 PR 中的 2/3；PR1 生成预算、PR3 互开证据）。
- 分支：`agent/r3-d1-reader/docs-d1-90634a5404e8`；基线 `origin/main@c837e7de`（D0 已合并）。
- 包：`packages/jingyu_documents`。读取器运行时**零第三方依赖**：只用 `dart:convert`、`dart:io`（仅 `ZLibDecoder` 做 raw inflate）与 `dart:typed_data`。`archive 4.7.1` 只在测试里做独立对照。
- 范围：五格式 bytes→IR（DOCX/XLSX/PPTX/HTML/Markdown）、自研安全 ZIP/XML/HTML 解析、恶意输入拒绝、读取预算与受控异常。**不改** `lib/src/{budget,write,ir,estimate,errors}.dart`、`lib/src/writers/**`、`tool/`、`docs/r3/d0/**`、D0 样件/evidence；唯一共享文件 `lib/jingyu_documents.dart` 只在末尾追加 `export 'src/read.dart'`。
- 读取结果统一经 `validateDocumentIr` 再返回强类型 `DocumentIr`，因此 `buildPreviewModel(read…)`、`writeDocument(read…)` 可直接复用；IR 之外的解析状态（样式、合并单元格、页眉页脚等）不保留。

## 1. API

```dart
import 'package:jingyu_documents/jingyu_documents.dart';

// 指定格式（推荐，避免歧义）
final DocxIr docx = readDocx(bytes);
final XlsxIr xlsx = readXlsx(bytes);
final PptxIr pptx = readPptx(bytes);
final HtmlIr html = readHtml(bytes);
final MarkdownIr md = readMarkdown(bytes);

// 统一入口；format 省略时按内容嗅探
DocumentIr readDocument(
  List<int> bytes, {
  DocumentReadFormat? format,               // docx | xlsx | pptx | html | markdown
  DocumentReadLimits limits = const DocumentReadLimits(),
});
```

| 名称 | 说明 |
|---|---|
| `readDocument` | 统一入口；返回已校验的 `DocumentIr`，可直接交给 `buildPreviewModel` / `writeDocument`。同步执行。 |
| `readDocx` / `readXlsx` / `readPptx` / `readHtml` / `readMarkdown` | 指定格式的便捷包装，返回对应强类型 IR。 |
| `DocumentReadFormat` | `docx / xlsx / pptx / html / markdown`。 |
| `DocumentReadLimits` | 输入/解包/压缩比/单元格/XML/时间预算，全部有默认值；负数配置按 `budget` 拒绝；`Duration.zero` 在第一个检查点失败。 |
| `DocumentReadException` | 读取器抛出的**唯一**异常类型；字段 `category`（见下表）与 `message`（中文，含被拒原因/样本定位）。 |
| `DocumentReadCategory` | `zip / xml / macro / external / xxe / budget / formula / unsupported`。 |

**嗅探规则**（`format == null`）：ZIP 魔数（`PK\x03\x04`、空包 `PK\x05\x06`、分卷 `PK\x07\x08`）→ 解析为 OOXML 包并按主部件/内容类型确定 DOCX/XLSX/PPTX；非 ZIP 文本去空白后以 `<!doctype html` 或 `<html` 开头（不区分大小写）→ HTML；其余文本 → Markdown。空输入无法嗅探（`unsupported`），空 Markdown 须显式 `format: DocumentReadFormat.markdown`。显式格式与包内格式不一致 → `unsupported`。非 ZIP 字节显式请求 OOXML → `zip`。

**异常契约**：所有失败路径都抛 `DocumentReadException`（`zip/xml/macro/external/xxe/budget/formula/unsupported` 之一）；`FormatException`、`RangeError`、`StateError`、`ZLibException` 等不会逃逸。除各检查点显式抛错外，公开入口还有一层兜底：未预期错误转为 `unsupported`（“受控兜底”），用于防御实现缺陷，不是正常拒绝路径。

## 2. 读取预算（`DocumentReadLimits` 默认值）

| 预算 | 默认值 | 执行点 | 类别 | 说明 |
|---|---:|---|---|---|
| 输入字节 | 16 MiB（`16,777,216`） | 进入任何解析前；`>` 拒绝 | `budget` | 恰好 16 MiB 通过字节检查；17 MiB 拒绝。 |
| ZIP 条目数 | 512 | 解析中央目录前（含目录条目） | `budget` | 与 D0 参考一致；`> 512` 拒绝。 |
| 单条解压大小 | 16 MiB | 中央目录声明值；及流式 inflate 的实际输出 | `budget` | 声明超限直接拒绝；实际超限在解压过程中中止。 |
| 总解压大小 | 64 MiB | 中央目录声明总和（逐条累计），循环后检查；`>` 拒绝 | `budget` | 先于压缩比检查。 |
| 压缩比 | 100 倍 | 声明总解压 **且** `> 4 MiB` 时检查 `总解压 > 100 × 输入字节` | `budget` | 双阈值：比率 + 总量下限（`minCompressionRatioTotalBytes`，默认 4 MiB），另受 16/64 MiB 绝对上限约束。见 §4.4。 |
| XLSX 单元格数 | 100,000 | 每表 `maxRow × maxCol`（含填充空格）累计 | `budget` | 与 PR1 `总单元格 ≤ 100,000` 对齐；`dimension` 与实际单元格取并集后计算。 |
| XML/HTML 节点数 | 500,000 / 每个被解析部件 | XML 解析器 / HTML 解析器 | `budget` | 元素 + 文本段（相邻文本合并）。 |
| XML/HTML 嵌套深度 | 64 | 解析器递归入口 | `budget` | 防止深递归。 |
| 时间预算 | 5 s（软目标，VM） | 入口、ZIP 循环、每个/每若干 XML 元素、每个单元格/行、HTML 循环 | `budget` | 协作式检查点；**不是**硬抢占：单次原生 inflate 或单个超长文本节点可能越过截止时刻，在下个检查点抛错。`Duration.zero` 立即失败。 |
| IR 文本/结构上限 | 校验器既有值 | `validateDocumentIr` | `budget` / `unsupported` | 单文本 50,000、DOCX 2,000 段、XLSX 16 表/5,000 行/256 列、PPTX 100 页/50 要点、HTML 2,000 块/2,000 项、Markdown 2,000,000 units 与 4 MiB。 |

校验器错误到读取类别的映射：消息含 `内容过长` / `超出限制` / `数量超出` / `超过4MiB` / `至多2000项` / `行数超出` / `列数超出` → `budget`；其余（空标题、控制字符、非法结构等）→ `unsupported`。

## 3. 类别语义与拒绝点总表

| 类别 | 含义 | 代表拒绝点 |
|---|---|---|
| `zip` | ZIP 结构/完整性 | 找不到 EOCD、截断/尾随垃圾、中央目录与 EOCD 不一致、条目数不符、ZIP64（哨兵、ZIP64 EOCD 定位器、`0x0001` 扩展字段）、分卷/多磁盘、加密标志（位 0/位 6/AES `0x9901`/方法 99）、不支持的压缩方法（仅 0/8）、不安全条目名、重复名、本地头/中央目录方法或名字不一致、多个条目共享本地头、目录条目带数据、存储条目大小不一致、DEFLATE 数据损坏、CRC 不符、解压大小与声明不符、空包（→`unsupported`）。 |
| `xml` | 标记/编码/语法错误 | 非 UTF-8（含 UTF-16 BOM）、非法 UTF-8、XML/HTML 语法错误（未闭合、错配、属性/实体语法）、XML 1.0 非法字符/非法字符引用、未声明命名空间前缀、缺失必需部件、关系目标不存在/类型不符、`dimension`/单元格引用格式错误、重复单元格、数字值非法/非有限、共享字符串索引错误、HTML 结构/属性/实体语法错误、Markdown 非法 UTF-8。 |
| `macro` | 宏/ActiveX/表单控件 | 条目名含 `vbaProject` / `vbaData` / `activeX/` / `ctrlProps/` 或 `.xlsm/.docm/.pptm/.xlsb/.docb`；内容类型 Override 含 `macroEnabled` / `vbaProject` / `vba` / `activeX` / `xlsm` / `docm` / `pptm`；`Default` 扩展名为宏格式，或宏类型 `Default` 映射存在同扩展名实际条目；关系类型含 `vbaproject` / `activex`；解析部件中的 `control` 元素。 |
| `external` | 外部引用/嵌入对象/外部调用 | 关系 `TargetMode="External"`、关系目标为 scheme/`//`/反斜杠、关系类型 `externalLink` / `oleObject` / `attachedTemplate` / `hyperlink` / `dde`；条目名含 `embeddings/` / `oleObject` / `externalLink` / `externalBook` / `ddeLink` / `queryTables/` / `webQueries/` / `connections.xml`；内容类型 Override 含 `externalLink` / `oleObject`；解析部件中的 `object` / `oleObject` / `oleObj` / `externalLink(s)` / `externalReference(s)` / `externalBook` / `ddeLink` / `ddeService` / `altChunk` / `subDoc` / `attachedTemplate` 元素；DOCX 域代码中的外部关键字/URL/UNC；HTML 的 URL 属性、外部 CSS 引用、CSP 外部来源、`meta refresh`。 |
| `xxe` | DTD/实体 | 任意 XML/rels 部件原文含 `<!DOCTYPE` / `<!ENTITY` / `<!ELEMENT` / `<!ATTLIST` / `<!NOTATION`（含未解析部件与注释内）；HTML 的 `<!ENTITY` 等声明、带内部子集/外部标识的 doctype；XML 中未声明实体引用 `&name;`；HTML 中 `<!ENTITY` 等。 |
| `budget` | 资源/大小/时间 | §2 全部预算；XLSX 表数 >16、行 >5,000、列 >256、单元格数超限；DOCX 段数/文本超限；PPTX 页数/要点/文本超限；HTML 块/列表项/文本超限；Markdown 长度/字节超限；时间预算。 |
| `formula` | 公式级拒绝 | `<f>` 带 `t="shared"` / `array` / `dataTable` / 其它非 `normal`；公式空白或空；公式含 `[` 或 `]`（外部工作簿引用或结构化引用）；含 `\`（UNC/本地路径）；含 `//` 或 `://`；含 `http:` / `https:` / `ftp:` / `file:` / `mailto:` / `data:` / `smb:`；调用 DDE/DDEAUTO/WEBSERVICE/RTD/CALL/REGISTER.ID/REGISTER/EXEC/RUN/FOPEN/FREAD/FWRITE/FCLOSE/SENDKEYS/IMPORTXML/IMPORTHTML/IMPORTDATA/IMPORTRANGE/CUBE* 等函数。 |
| `unsupported` | 格式良好但超出支持子集 | 错误单元格 `t="e"`（无 `<f>`）、布尔 `t="b"`、ISO 日期 `t="d"`、未知 `t`；DOCX 表格、Heading2..9、未知块元素、空/空白标题；PPTX `graphicFrame`（表格/图表/SmartArt）、无标题文本；HTML 允许子集外的元素/属性、事件处理属性、内联 `style`、未知命名实体、缺失/非法 CSP、未知 `meta`、`<title>` 与 header h1 不一致；工作表空/空白/保留字符/超 31/精确重名；Markdown C0 控制字符；格式嗅探歧义（空输入）等。 |

**处理顺序**：输入字节检查 →（嗅探）→ ZIP 元数据全量校验（EOCD → ZIP64/多磁盘 → 条目数 → 逐条标志/方法/扩展字段/名字/重复/单条大小 → 本地头 → 总量 → 压缩比）→ 条目名宏/外部扫描 → **全部** `.xml`/`.rels` 部件解压 + UTF-8 解码 + DTD 标记扫描 → `[Content_Types].xml` 解析与宏/外部内容类型检查 → **全部** `.rels` 解析与外部检查 → 主部件定位/格式判定 → 各格式部件解析（XML 全部再经 DTD 拒绝与安全解析器）→ `validateDocumentIr` → 返回。

只对实际读取的部件解压并校验 CRC：所有 XML/rels 部件（扫描 DTD 时解压，故都校验 CRC）与格式所需部件；未读取的二进制部件（图片等）只做条目名/内容类型/关系层检查，不解压、不校验 CRC。

## 4. ZIP 读取器（G-19 决定）

自研缓冲/流式读取器（`lib/src/read/zip_reader.dart`）。输入整体在内存（≤16 MiB），条目按需流式 inflate。

### 4.1 原始条目名策略

- 在**中央目录原始字节**层面校验/去重，不做路径归一化（不用 `package:path`，也不把 `\` 换成 `/`）。
- 拒绝：空名、控制字符（<0x20 或 0x7F）、前导 `/`、任意 `\`（含 UNC `\\server\share`）、盘符前缀 `[A-Za-z]:`、空路径段（`a//b`）、`.` 段（`a/./b`）、`..` 段（`../x`、`a/../../x`）。**比 D0 参考更严**（参考只拒前导 `/`、盘符、`..` 段；Dart 在本 PR 把 `.`/空段/一切反斜杠也拒了，以消除歧义）。
- 目录条目（以 `/` 结尾、且未压缩/压缩大小均为 0）允许并计入条目数/重复/路径校验，读取时忽略；目录条目带数据 → `zip`。
- 重复名：大小写不敏感（key = `name.toLowerCase()`）；`a/` 与 `a` 不算重复。Dart `toLowerCase()` 与 JS `toLocaleLowerCase('en-US')` 在个别非 ASCII 字符（如 `İ`）上可能不同，这是已记录的实现差异。
- 条目名编码：设置 UTF-8 标志（位 11）→ 严格 UTF-8 解码，非法 → `zip`；未设置标志 → 仅接受 ASCII（含非 ASCII 字节 → `zip`，受控拒绝而非猜测 CP437）。
- 宏/外部名与内容类型检查见 §5。

### 4.2 结构与完整性

- EOCD：在文件末尾 65,557 字节内向前搜索；候选必须满足 `pos + 22 + commentLen == 文件长度`（尾随垃圾/截断 → `zip`）。EOCD 注释允许。
- ZIP64：EOCD 任一条目数/大小/偏移字段为 `0xFFFF`/`0xFFFFFFFF`、EOCD 前 20 字节出现 ZIP64 EOCD 定位器（`0x07064b50`）、中央/本地扩展字段含 `0x0001`、或条目大小/偏移字段为哨兵 → `zip`（“ZIP64 不受支持”）。**不支持 ZIP64**，受控拒绝。
- 分卷/多磁盘（disk/cdDisk 非 0 或 entriesOnDisk ≠ totalEntries）→ `zip`。
- 条目数 > `maxEntries` → `budget`；遍历条目后中央目录位置必须恰好结束、且 `cdOffset + cdSize == eocd`。
- 加密：中央或本地标志位 0（加密）/位 6（强加密）、方法 99、AES 扩展字段 `0x9901` → `zip`。不尝试解密。
- 压缩方法：仅 0（存储）与 8（DEFLATE）。存储条目要求 `compressedSize == uncompressedSize`；其它方法 → `zip`。
- 本地文件头：`localOffset` 必须在中央目录前；签名必须为 `0x04034b50`；方法、原始名字节必须与中央目录一致；本地加密标志/本地 ZIP64 扩展字段同样拒绝；`dataOffset + compressedSize` 不得越过中央目录起点；**多个条目共享同一 `localOffset` → `zip`**（避免重叠条目混淆）。
- CRC/大小：对实际读取的条目，inflate 完成后要求 `实际输出长度 == 中央目录声明` 且 `CRC-32 == 中央目录声明`；存储条目直接比较。任一不符 → `zip`。
- 中央目录是权威来源；本地头中的 CRC/大小（data descriptor 形式时为 0）不参与计算，只用于结构一致性检查。

### 4.3 流式 inflate（防解压炸弹内存放大）

- 仅依赖声明的解压大小不够（可谎报）。DEFLATE 使用 `ZLibDecoder(raw: true).startChunkedConversion`，每 64 KiB 压缩数据追加一次，输出写入限流 sink：
  - 实际输出 > `maxEntryUncompressedBytes` → `budget`；
  - 实际输出 > 中央目录声明（且未超过单条上限）→ `zip`（声明不一致）。
- 预检（声明总量/单条/比率）与流式实际限流双保险；解压错误（损坏 deflate）→ `zip`。
- 声明大小谎报样本 `reject/zip-declared-size-lie.docx`（`word/extra.xml` 声明 1000 字节、实际 1 MiB 零字节）→ `zip`；比率炸弹 `reject/zip-bomb-ratio.docx`（5 MiB 零字节，声明真实）→ `budget`；单条炸弹 `reject/zip-bomb-single-entry.docx`（17 MiB）→ `budget`；总量炸弹 `reject/zip-bomb-total.docx`（5×14 MiB）→ `budget`；条目数 `reject/zip-entry-count.docx`（515 条）→ `budget`。

### 4.4 压缩比双阈值（有意偏离 D0 参考）

参考 `assertSafeZipPackage` 无条件执行 `total / bytes.length > 100 → 拒绝`。本读取器的默认策略是：

> 仅当 **声明总解压 > 4 MiB**（`minCompressionRatioTotalBytes`）**且** `声明总解压 > 100 × 输入字节`（`maxCompressionRatio`）时以 `budget` 拒绝；单条 16 MiB 与总量 64 MiB 绝对上限始终生效。

理由：本包写出器对高度重复的长中文文档压缩比可超过 100。实测 2,000 段 × 350 字中文（约 70 万 UTF-16 units）：解压 2,223,525 B、压缩后 16,475 B，比率 ≈135；若按无下限的 100 倍规则会被自己的读取器拒绝。加 4 MiB 下限后，小于 4 MiB 的合法高压缩文档可读回，而 5 MiB 零字节炸弹（比率约 800+、总量 >4 MiB）仍被拒；4 MiB–64 MiB 区间内比率 >100 的归档一律拒绝。比率 >100 且总量 ≤4 MiB 的归档（如 512 KiB 零字节，比率数百）在默认预算下**允许**，因为绝对上限已把内存限制在 4 MiB 内；测试 `read_zip_test.dart` 用 512 KiB 样本验证了“默认通过 / 把下限设为 0 则拒绝”的开关行为。该取舍与 D0 参考不同，已在此记录。

> 已知限制：解压总量 >4 MiB 且压缩比 >100 的**合法**高度重复文档会被拒（例如接近 2,000,000 字全中文极限的 DOCX）。这是以“拒绝优先”换资源上界的保守选择；调用方可用 `minCompressionRatioTotalBytes`/`maxCompressionRatio` 调整（调高上限即放宽），但须自行承担解压内存风险。

## 5. 宏、外部引用与 OOXML 包级检查

所有检查在格式解析前完成，且覆盖“不会被读取的部件”：

- **宏/ActiveX**（`macro`）：
  - 条目名（小写）含 `vbaproject`、`vbadata`、`activex/`、`ctrlprops/`，或以 `.xlsm/.docm/.pptm/.xlsb/.docb` 结尾。
  - `[Content_Types].xml` 的 **Override** 内容类型含 `macroenabled`、`vbaproject`、`vba`、`activex`、`xlsm`、`docm`、`pptm`、`xlsb`、`docb`。
  - `[Content_Types].xml` 的 **Default** 映射：扩展名本身是宏格式，或类型含宏关键字且**存在该扩展名的实际条目**（例如 `Default Extension="bin"` + `xl/macro.bin`）。**SheetJS 行为**：普通 `.xlsx` 会写 `Default Extension="bin" ContentType="application/vnd.ms-excel.sheet.binary.macroEnabled.main"`，但包内并无 `.bin` 条目；该映射是惰性的，不能据此把合法 xlsx 判为宏（D0 `reference/samples/xlsx/*.xlsx` 必须可读）。有实际 `.bin` 条目时即拒绝。
  - 关系类型含 `vbaproject`/`activex`。
  - 解析部件中的 `control` 元素（ActiveX/表单控件）。
- **外部引用/OLE**（`external`）：
  - 条目名含 `embeddings/`、`oleobject`、`externallink`、`externalbook`、`ddelink`、`querytables/`、`webqueries/`、`connections.xml`（`xl/connections.xml` 或任意 `*/connections.xml`）。
  - 内容类型 Override / Default 含 `externallink` / `oleobject`。
  - 关系：`TargetMode="External"`（大小写不敏感）一律拒绝；类型含 `externallink` / `oleobject` / `attachedtemplate` / `hyperlink` / `dde` 一律拒绝；目标含 `\`、以 `//` 开头、或匹配 `^[A-Za-z][A-Za-z0-9+.-]*:`（`http:`、`file:`、`C:` 等）一律拒绝；目标含 `%` / `?` / `#` 以 `unsupported` 拒绝（不做百分号解码/查询串/片段解析）。
  - 关系目标解析：`..` 可回退但不能逃逸包根；空段/未知前缀均拒绝；解析后的部件必须实际存在。
  - 解析部件中出现的危险元素（按 localName，大小写不敏感）：`object`、`oleObject`、`oleObjects`、`oleObj`、`externalLink`、`externalLinks`、`externalReference`、`externalReferences`、`externalBook`、`ddeLink`、`ddeService`、`altChunk`、`subDoc`、`attachedTemplate` → `external`；`control` → `macro`。
  - DOCX 域：`w:instrText` / `w:delInstrText` / `w:fldSimple@w:instr` 中按词边界、大小写不敏感匹配 `DDE`、`DDEAUTO`、`INCLUDETEXT`、`INCLUDEPICTURE`、`INCLUDEPDF`、`INCLUDE`、`LINK`、`EMBED`、`HYPERLINK`、`DATABASE`、`IMPORT`，或包含 `://` / `\\` → `external`。正文纯文本里的 `DDE(...)`、`HYPERLINK`、URL 不受影响（仍是文本）。
  - **全部** `.rels` 都被解析与检查（含页眉页脚/备注/幻灯片等未读取部件的关系），因此隐藏在外围部件关系里的外部引用同样被拒。
- **XXE**（`xxe`）：
  - 所有 `.xml` 与 `.rels` 部件先按严格 UTF-8 解码（UTF-16 BOM 或非法 UTF-8 → `xml`），再对原文扫描 `<!DOCTYPE`、`<!ENTITY`、`<!ELEMENT`、`<!ATTLIST`、`<!NOTATION`；命中即 `xxe`。包括未读取的部件与注释内的字面出现（故意从严）。
  - XML 解析器本身也拒绝上述声明、任何处理指令（XML 声明除外）、未知/未声明实体、非法字符引用；只接受 `&amp; &lt; &gt; &quot; &apos;` 与十进制/十六进制数字字符引用；数字引用必须是 XML 1.0 `Char`（拒绝 0、代理项、控制字符、`U+FFFE/U+FFFF`、>`U+10FFFF`）。
  - 样本：`reject/docx-xxe-doctype.docx`（外部实体）、`docx-xxe-param-entity.docx`（参数实体 + 外部 DTD）、`docx-xxe-unused-part.docx`（未被读取的 `word/settings.xml`）、`xlsx-xxe-sharedstrings.xlsx`（未被引用的 sharedStrings）、`pptx-xxe-slide.pptx`、`docx-entity-unknown.docx`、`html-doctype-subset.html`。

## 6. 最小 XML 解析器

`lib/src/read/xml_reader.dart`）：自研非验证、严格的 DOM 解析（无第三方依赖）。

- 输入：仅 UTF-8（可带 BOM；去掉 BOM）；`<?xml version="1.0" [encoding="UTF-8"] [standalone="yes|no"]?>` 可选且只允许在文档最开头；其它处理指令拒绝。
- 元素/属性：完整命名空间解析（默认命名空间、`xmlns:prefix`、`xml:` 前缀；未声明前缀 → `xml`）；重复属性（原始名与解析后 `{ns}local`）拒绝；属性值必须加引号、不能含 `<`；属性值按 XML 规则做空白归一化（字面 tab/LF/CR → 空格；字符引用保留原字符）；文本做 EOL 归一化（字面 CRLF/CR → LF；`&#xD;` 保留 CR）。
- 实体：仅五个预定义 + 数字字符引用；未知命名实体 → `xxe`；其他格式错误 → `xml`。
- 注释、CDATA 支持（CDATA 不展开实体、做 EOL 归一化与字符校验）；`]]>` 在文本中未专门拒绝（保守性不受影响）。
- 元素按 **localName** 匹配 OOXML 结构（容忍 Transitional/Strict 前缀与默认命名空间）；关系 id 属性要求命名空间为 Transitional 或 Strict 的 officeDocument relationships 命名空间；其余属性按 localName 查找（Unprefixed 优先，否则取同名任意命名空间属性，以支持 `w:val`、`w:styleId`、`w:instr` 等写法）。
- 预算：`maxXmlNodes`（元素 + 合并后的文本段）、`maxXmlDepth`、时间检查点；解析失败一律 `xml`。
- 非目标：DTD/实体扩展、XInclude、XSLT、XML Schema 校验、编码探测（UTF-16/32）、宽松 HTML 式纠错。

## 7. 各格式语义与决定

### 7.1 XLSX（G-14 / G-15 / G-16 决定）

**G-14 错误/布尔/日期与缓存值**

- `t="e"` **且无 `<f>`**：受控拒绝，类别 `unsupported`（“错误单元格 t="e" 不受支持（不得读成数字；无缓存结果可供安全表达）”）。理由：IR 没有错误类型；映射成数字正是 D0 记录的参考 bug（`read-sheetjs-error-cell` 把 `v=42` 读成 42），映射成 `#DIV/0!` 文本又会与用户字面文本混淆；IR 无缓存结果可无损表达。**错误码永不变成数字或文本**。
- **有 `<f>` 的单元格一律是公式**（`XlsxFormulaCell`），缓存 `<v>` 丢弃，缓存类型 `t="e"/"b"/"d"/"n"/"str"` 一律忽略。依据：D0 参考 `cellModel` 在 `cell.f !== undefined` 时返回 `{formula}`；SheetJS 0.20.3 给公式格写 `t="e"` 是库怪癖（D0 reference xlsx 样件正是如此），若不忽略缓存类型，D0 参考样件与普通 Excel 布尔/错误结果公式都无法读取。这里不存在“把错误读成数字”：错误只作为被丢弃的缓存类型出现，公式文本是唯一输出。
- 无 `<f>` 时：`t="b"`（布尔）→ `unsupported`（IR 无布尔类型，不映射为 1/0 或 "TRUE"）；`t="d"`（ISO 8601 日期）→ `unsupported`（不做日期→序列号转换）；未知 `t` → `unsupported`。**不静默变数字/文本**。
- 日期策略：`t="d"` 拒绝；`t="n"`/缺省 `t` 的数字即使带日期数字格式（样式在 `styles.xml` 中），也按**原始有限数字（Excel 序列号）**读入，因为读取器不解析样式。我们的写出器不写日期格式。`cellText:false` 等价：从不读取格式化文本。
- 空单元格：无 `<v>`、空 `<v>`、空白 `<v>`、裸 `<c/>` 均读为空单元格（IR 的 `XlsxEmptyCell`）。

**共享字符串 / inlineStr / 数字 / 文本**

- `t="s"`：经工作簿关系类型 `.../sharedStrings` 或默认 `xl/sharedStrings.xml` 加载；`<si>` 支持直接 `<t>` 与富文本 `<r><t>` 拼接，忽略 `<rPh>` 拼音与 `rPr`。部件缺失、索引非整数/负数/越界 → `xml`。
- `t="inlineStr"`：`<is>` 同上（直接 `<t>` / `<r><t>` / 忽略 `<rPh>`）；无 `<is>` 时若存在 `<v>` 则按文本读取，否则空。
- `t="str"`（无 `<f>`）：`<v>` 文本原样读为文本（D0 参考 SheetJS 样件用 `t="str"` 写普通文本；保留 `=1+1`、`001` 等）；不做任何公式解释。
- 数字：`<v>` 去首尾空白；词法校验 `[+-]?(digits[.digits]?|.digits)([eE][+-]?digits)?`；纯整数词法且能放入 Dart `int` → `int`，否则 `double`；`NaN/Infinity/1e999/0x..` 等 → `xml`；结果必须有限。
- 文本单元格（inlineStr / shared string / `t="str"` / 富文本）**永远是文本**：即使以 `=`、`+`、`-`、`@`、制表符开头也原样保留为 `XlsxTextCell`，绝不变成公式（“公式注入拒绝”= 不解释文本）。样本 `accept/xlsx-formula-like-text.xlsx` 覆盖 `=1+1`、`+1`、`-1`、`@SUM(A1)`、`\t=1+1`、`001`、`=HYPERLINK("http://…")`、`DDE("cmd")`：全部为文本；写回再读仍为文本（`read_malicious_test.dart`、`read_xlsx_test.dart`）。
- 仅显式 `<f>` 产生公式：
  - 公式文本原样保存（含前导 `=`，与 D0 一致）；**不计算公式、不保留缓存值**。
  - 公式类别：`t="shared"` / `t="array"` / `t="dataTable"` / 其它非 `normal` → `formula`（共享/数组公式不支持，避免误读从属格）；空或纯空白（JS blank）公式 → `formula`。
  - 外部引用/调用拒绝（`formula`）：含 `[` 或 `]`（外部工作簿 `[1]Sheet1!A1`、`'[Book1.xlsx]Sheet1'!A1`，以及结构化引用 `Table1[Column]` 一并保守拒绝）；含 `\`（UNC/本地路径）；含 `//` 或 `://`；含 `http:`/`https:`/`ftp:`/`file:`/`mailto:`/`data:`/`smb:`；按词边界（不区分大小写）调用 `DDE`、`DDEAUTO`、`WEBSERVICE`、`RTD`、`CALL`、`REGISTER.ID`、`REGISTER`、`EXEC`、`RUN`、`FOPEN`、`FREAD`、`FWRITE`、`FCLOSE`、`SENDKEYS`、`IMPORTXML`、`IMPORTHTML`、`IMPORTDATA`、`IMPORTRANGE`、`CUBEVALUE`、`CUBEMEMBER`、`CUBESET`、`CUBERANKEDMEMBER`、`CUBEKPIMEMBER`、`CUBEMEMBERPROPERTY`、`CUBESETCOUNT`。匹配对字符串字面量同样生效（保守，宁可拒绝）。`HYPERLINK` 仅在含 URL/UNC/外部地址时拒绝；本地跨表引用（`Sheet2!A1`、`'表 2'!A1`）允许。
  - 公式长度：读取接受至 IR 上限 50,000（与文本一致）；>50,000 → `budget`。写出仍受 Excel 硬限制 8,192（`DocumentWriteException`），因此 8,193..50,000 的公式可读入但不可由本包重写。见 §7.4 G-16。
- 样本：`reject/xlsx-formula-{external-index,external-book,unc,webservice,dde,call,rtd,shared,array,empty}.xlsx`；接受样本 `accept/xlsx-formula-error-cache.xlsx`（`t="e"`/`t="b"` 缓存 + `<f>` 读为公式）与 `accept/xlsx-shared-strings.xlsx`。

**G-15 A1 归一化与表名规则**

- 单元格引用：大小写不敏感、允许 `$`（`a1`、`$A$1` 归一为 A1 位置）；缺失 `r` 的 `<c>` 按上一个单元格列 +1 位置推导；缺失 `r` 的 `<row>` 按上一个行号 +1 推导；引用与所在行不一致、重复引用、`A0`/格式非法 → `xml`；行 >5,000 或列 >256 → `budget`。`<row>` 隐式递增后超过 5,000 或 `<c>` 隐式列超过 256 → `budget`。
- `dimension`：解析 `A1` 或 `A1:B2`（大小写/`$` 容忍）；格式非法、起止颠倒、空 ref → `xml`；end 行 >5,000 或 end 列 >256 → `budget`。**只取 end 作为范围上界；start 不裁剪**。
- **输出网格总是从 A1 起**（与参考从 `!ref` 起点输出不同，属 Dart 决定）：范围 = `dimension` end 与实际单元格坐标的并集；缺口与行尾/列尾补空；空表（无单元格且无 dimension/`A1`）读回 `[[""]]`；`rows: [[], []]`（两行空行）→ dimension `A1:A2` → 读回 2×1 全空（保留尾部空行）；显式 `dimension A1:D4` 但仅 A1 有值 → 4×4 网格（余为空）。`xlsxPackage` 的 dimension 缺失时按实际单元格推导，空表仍为 1×1。
- 单元格总数 = 各表 `maxRow × maxCol` 之和；超过 `maxCells`（默认 100,000）→ `budget`。因此伪造 `dimension ref="A1:IV5000"`（1,280,000 格）→ `budget`（样本 `reject/xlsx-dimension-oversize.xlsx`）。
- 工作表集合来自 `xl/workbook.xml` 的 `<sheets><sheet name r:id/>`（顺序保持）；通过 `xl/_rels/workbook.xml.rels` 的 `r:id` → 关系（类型必须以 `/worksheet` 结尾）→ 目标部件（相对 `xl/` 解析，支持 `/xl/...` 包内绝对路径与 `../` 回退但不能逃逸）。
- 表名规则（与 D0 校验/写出器一致，保证读回自身输出）：非空且非 JS `trim()` 空白（U+FEFF 视为空白，U+0085 不是）；长度 ≤31 UTF-16 units；不含 `\ / * ? : [ ]`；**精确**（大小写敏感）不重复。因此 `S` 与 `s` 可共存、`S` 与 `S ` 可共存、首尾空格/`U+0085`/`& < > '` 允许（`Writer` 与校验允许，读取器不额外收紧）。**不施加** Excel 额外限制（大小写不敏感重名、首尾撇号、保留名如 `History` 等），因为那会拒绝本包写出器按 D0 契约写出的合法 IR，破坏“读回自身输出”的总性；这类名字若交给 Excel 可能被要求修复，属已知互开风险（G-21 记录）。
- 表数：0 表 → `unsupported`；>16 表 → `budget`；表缺 `name` → `unsupported`；缺 `r:id`、关系缺失/类型不符/目标不存在 → `xml`。
- 其它工作簿/工作表元素：`mergeCells`（不展开合并）、`sheetViews`、`sheetFormatPr`、`pageMargins`、`ignoredErrors`、`definedNames`、`calcPr`、`styles` 等**忽略**；`externalReferences`/`externalReference`/`oleObjects`/`oleObject`/`controls`/`control` 在解析部件上拒绝（`external`/`macro`）。样式不解析，故数字格式/日期格式不生效（日期序列号保持数字）。

### 7.2 DOCX

- 主部件：根关系 `officeDocument` 目标；缺失时回退 `word/document.xml`。根元素必须 `document` 且有 `body`。
- **标题**：第一个非空白（JS `trim()` 语义）的 Title 样式段落作为 `title` 并从正文消费；若没有这样的段落，回退 `docProps/core.xml` 的 `dc:title`；两者都空 → `unsupported`。样式识别：段落 `pStyle@val` 直接匹配 `Title`/`Heading1`/`Heading 1`（大小写不敏感）或经 `word/styles.xml`（关系类型 `*/styles` 或默认 `word/styles.xml`）把 styleId 映射到样式名（`Title` / `heading 1`），以支持本地化 styleId（如 `1` → `heading 1`）。后续 Title 段落映射为 `heading1`；未知样式按 `body`。
- **正文样式**：`Heading1` → `heading1`；`Heading 2..9`（按 styleId 或解析出的样式名）→ `unsupported`（IR 只有一级标题，不静默降级）；带 `w:numPr` 且 `numId != 0` 的段落 → `bullet`（Title/Heading 优先）；`ListParagraph` 但无 `numPr` → `body`；`numId=0` 视为无编号。**编号列表与项目符号列表都映射为 `bullet`**：IR 不区分 ordered/unordered，这是已知有损点（读回再写出会变成项目符号编号定义）。
- **文本**：按文档顺序拼接 `w:t`；`<w:br/>`（任意 type，含 page/column）、`<w:cr/>` → `\n`（PR1 的新换行语义）；`<w:tab/>` → `\t`；`<w:noBreakHyphen/>` → U+2011；`<w:softHyphen/>` → U+00AD；`<w:del>`/`<w:moveFrom>`/`<w:delText>` 内容忽略；`<w:ins>`/`<w:moveTo>` 内容包含；`<w:hyperlink w:anchor>` 文本包含；`w:smartTag`/`w:sdt`（sdtContent）/`w:customXml` 递归；`mc:AlternateContent` 只取 Choice（否则 Fallback）；`w:drawing`/`w:pict`/`w:txbxContent`/嵌套 `w:p`/`w:tbl` 子树跳过（文本框/图片内文字不进 IR；OLE 另由元素扫描拒绝）；`w:sym`、脚注/尾注/批注引用、`w:fldChar` 忽略；`w:instrText`/`w:delInstrText` 只扫描域指令（不进正文）；`w:fldSimple@w:instr` 扫描后包含其显示文本。
- **块结构**：`w:p`；`w:sdt`→`sdtContent`；`w:customXml`/`w:ins`/`w:moveTo`/`AlternateContent`(Choice/Fallback) 递归；`w:del`/`w:moveFrom` 跳过；`sectPr`、书签、`proofErr`、权限/批注/移动范围标记跳过；`w:tbl` → `unsupported`；`w:altChunk`/`w:subDoc` → `external`；其它未知块元素 → `unsupported`（不静默丢内容）。
- **域/外部**：见 §5；`w:object`/`w:control` 等由元素扫描拒绝。`word/embeddings/*`、`vbaProject.bin` 等由包级检查拒绝。
- **忽略**：页眉/页脚/脚注/尾注/批注/图片/文本框/主题/编号定义/设置等部件不参与 IR（其 `.rels` 仍做外部检查，XML 仍做 DTD 扫描）；`docProps/app.xml` 不解析。
- **限制**：段落 ≤2,000、单文本 ≤50,000、标题 ≤50,000（校验器，超限 `budget`）；`docProps/core.xml` 存在但格式错误 → `xml`；`word/styles.xml` 被解析且格式错误 → `xml`。`vbaProject.bin` 等宏件、OLE、altChunk 拒绝。
- 样本：`accept/docx-br-tab.docx`（`<w:br/>`/`<w:tab/>`）、`accept/docx-core-title-only.docx`（core 标题回退）、`reject/docx-{table,heading2,malformed-xml,macro-vba,macro-contenttype,activex,external-hyperlink-rel,external-image-rel,embedding-ole,field-dde,field-hyperlink,altchunk,object-element,xxe-*,entity-unknown,xml-invalid-utf8}.docx`。

### 7.3 PPTX

- 主部件：根关系 `officeDocument` → `ppt/presentation.xml`。幻灯片段落在 `p:sldIdLst/p:sldId@r:id` 顺序；通过 `ppt/_rels/presentation.xml.rels` 解析（关系类型必须以 `/slide` 结尾，目标相对 `ppt/`）。0 页 → `unsupported`；>100 页 → `budget`；缺 `r:id`/关系/目标/类型不符 → `xml`；隐藏幻灯片（`show="0"`）仍按页读入。
- **标题选择**（优先级）：① 有 `title`/`ctrTitle` 占位符且含非空文本的 `p:sp`；② 名称为 `Title 1` 且含非空文本的形状；③ 第一个含非空文本的形状。都没有 → `unsupported`。标题 = 该形状各 `a:p` 文本以 `\n` 连接（单段即原文）。本包写出器标题形状名为 `Title 1`、无占位符；D0 参考样件标题形状名为 `Text 0`，由规则③命中。
- **要点**：其余形状按 `p:spTree` 顺序（`p:grpSp` 递归）收集每个 `a:p` 为一个要点；跳过标题占位符形状（第二个 title/ctrTitle 也不转成要点）、页脚/日期/页码/页眉占位符（`ftr`/`dt`/`sldNum`/`hdr`）、以及“占位符且所有段落为空”的空占位符；**非占位符文本框的空段落保留为 `""` 要点**（IR 允许空要点，写出器对 `bullets:[""]` 会写一个空段落）。
- 文本：`a:t` 拼接；`a:br` → `\n`；`a:fld`（页码/日期域）跳过；`a:pPr`/`a:rPr`/`a:endParaRPr` 忽略。
- 形状：`p:sp` 读取；`p:grpSp` 递归；`p:graphicFrame`（表格/图表/SmartArt）→ `unsupported`；`p:pic`（图片）、`p:cxnSp`（连接符）、`p:contentPart` 忽略；其它忽略。
- 包级：备注页、母版、版式、主题、presProps/viewProps 不参与 IR（忽略）；其 `.rels` 仍做外部检查、XML 仍做 DTD 扫描。`ppt/embeddings/*`、`vbaProject.bin`、ActiveX → 包级拒绝；`p:oleObj` 等元素 → `external`；`p:control` → `macro`。
- 限制：页数/要点数/文本长度由校验器约束（>限 `budget`）。
- 样本：`accept/pptx-placeholders.pptx`（title/body/ftr/sldNum 占位符 + 域）、`reject/pptx-{table,macro-vba,external-rel,ole-object,xxe-slide}.pptx`。

### 7.4 HTML（受限静态子集）

读取器**只接受**受限静态 HTML（本包 HTML 写出器的形态及等价手写文档），不是 HTML5 解析器：

```
(<!doctype html>)? html[lang] > head + body
head: meta[charset="utf-8"] · meta[name+content] · meta[http-equiv="Content-Security-Policy"] · title · style（可选，可多个）
body: main[class] > (header[class] > h1[class])? + (h1..h6 | p | ul | ol)[class]
ul/ol > li[class]
```

- 标签/属性名大小写不敏感；属性值必须加引号；标签必须显式闭合（无隐式闭合）；`meta` 等 HTML void 元素按 void 处理；`title`（RCDATA，解码实体）与 `style`/`script`/`textarea`（原始文本）按原始文本读到对应结束标签；注释允许；doctype 仅接受 `<!doctype html>`（大小写不敏感、可省略）；带内部子集/`ENTITY`/`SYSTEM`/`PUBLIC` 的 doctype → `xxe`；其它 doctype → `unsupported`；第二个 doctype → `xml`。
- 属性白名单：`html@lang`；`meta@charset|name|content|http-equiv`；`main/header/h1..h6/p/ul/ol/li@class`；`title/style/body/head` 无属性。其余属性：URL 属性（`href`/`src`/`action`/`formaction`/`data`/`poster`/`background`/`cite`/`longdesc`/`usemap`/`ping`/`manifest`/`codebase`/`archive`/`xlink:href`/`srcset`/`srcdoc`/`profile`/`icon`/`classid`/`code`）→ `external`；`on*`、`style`、`id`、`data-*` 等 → `unsupported`。URL 属性优先于其它未知属性（`<link rel="stylesheet" href="https://…">` 归 `external`）。
- 不在白名单的元素：`_htmlExternalCapableTags`（`a/area/applet/audio/base/button/canvas/embed/form/frame/frameset/iframe/img/input/link/math/object/option/portal/script/select/source/svg/template/textarea/track/video`）若有 URL 属性或属性值含 `://`、`//`、`javascript:`、`data:`、`vbscript:` → `external`，否则 `unsupported`；其它未知元素 → `unsupported`。文本块（`h*`/`p`/`li`）内只允许文本，出现任何子元素按同一规则拒绝（如 `<p><b>x</b></p>` → `unsupported`，`<p><img src=…></p>` → `external`）。
- **CSP**：必须恰有一个 `<meta http-equiv="Content-Security-Policy" content="…">`。`default-src` 必须恰好为 `'none'`；`style-src` 只允许 `'none'`/`'unsafe-inline'`；`base-uri`、`form-action` 若出现必须为 `'none'`；其它指令只允许 `'none'`（如 `script-src 'none'` 可接受）；重复指令、缺 `default-src`、空来源 → `unsupported`；任何未加引号的来源、`*`、`'self'`、scheme 来源出现在非 `'none'` 指令 → `external`。`meta http-equiv="refresh"` → `external`；其它 `http-equiv` → `unsupported`；`meta charset` 仅 `utf-8`；`meta name` 需带 `content`；至少要有 `charset`/`name`/`http-equiv` 之一。
- **标题**：`<title>` 与 `header > h1`（仅一个 h1，且 header 内只能有空白与 h1）都可提供；两者都有且文本不同（且都非空）→ `unsupported`；一个为空则取另一个；都没有 → `unsupported`。标题与正文块分开，header 不产生块。
- 文本：`h1..h6` → heading（level 由标签数字给出，`level` 无需额外校验）；`p` → paragraph；`ul`/`ol` → list（`ordered` 由标签决定；列表项为 `li`，可为空；列表可为空）；`main`/`head`/`body` 直接裸文本（非空白）→ `unsupported`。文本按原文保留（含首尾空格/制表符/换行）；字面 CRLF/CR → LF；`&#xD;` 保留为 CR；字面 tab/LF 在属性值中归一为空格。
- 实体：仅五个预定义 + 数字引用；未知命名实体（含 `&nbsp;`）→ `unsupported`；引用语法错误/非法码点 → `xml`。
- CSS（`<style>` 内容）：拒绝 `\`（CSS 转义）、`@import`、`url(`、`@font-face`、`@namespace`、`image-set(`、`cross-fade(` → `external`；`expression(`、`javascript:`、`vbscript:`、`behavior`、`-moz-binding` → `unsupported`；其它（如 `@media`、注释、字体/颜色）允许。`<style>` 位于 head 内；禁止 `style` 属性。
- 编码：仅 UTF-8（去 BOM）；UTF-16 BOM/非法 UTF-8 → `xml`；字面 NUL 等非法字符 → `xml`。
- 预算：块 ≤2,000、列表项 ≤2,000、文本 ≤50,000（校验器 → `budget`）；节点/深度/时间/输入字节按 §2。注意 CSS/`<title>` 文本不属于 IR 文本预算，但受输入字节与节点/时间预算约束。
- 样本：`accept/html-restricted-valid.html`（CRLF、`&#xD;`、实体、空列表项）；`reject/html-{script,script-src,iframe-src,object-data,embed-src,link-stylesheet,img-external,form-action,base-href,anchor-external,event-handler,missing-csp,csp-star,csp-script-src,css-import,css-url,unknown-element,missing-title,malformed,invalid-utf8,entity-unknown,doctype-subset}.html`。

### 7.5 Markdown

- 原文即 IR：严格 UTF-8 解码；**不解析** Markdown 结构、不转义、不重排；标题/列表/HTML 样文本都是纯文本。
- BOM：`utf8.decode` 会剥掉 UTF-8 BOM；读取器在检测到开头 `EF BB BF` 时补回 `U+FEFF`，保证 `utf8.encode(ir.text) == 输入字节`（`accept/md-crlf-bom.md` 验证）。空源合法（显式 `format: markdown`；空输入嗅探 → `unsupported`）。
- 拒绝：非法 UTF-8 / UTF-16 BOM → `xml`；C0 控制字符（`\t\n\r` 除外）→ `unsupported`；>2,000,000 UTF-16 units 或 >4 MiB UTF-8 → `budget`。`U+0085`、`U+FFFE`、补充平面字符允许（校验器不拒；UTF-8 可表示）。
- 样本：`reject/md-invalid-utf8.md`、`reject/md-nul.md`、`accept/md-crlf-bom.md`、`accept/md-empty.md`。

## 8. G-14 / G-15 / G-16 / G-19 决定摘要

| 项 | 决定 |
|---|---|
| **G-14** XLSX 错误/布尔/日期 | `t="e"` 无 `<f>` → `unsupported`（绝不读成数字/文本）；`t="b"` 无 `<f>` → `unsupported`；`t="d"` → `unsupported`；数字格上的日期数字格式按原始序列号数字读入（不解析样式、不转日期）；有 `<f>` 时缓存值（含 `t="e"/"b"/"d"` 缓存类型）全部丢弃、只读公式。不读取格式化文本。 |
| **G-15** XLSX 范围/表名 | 输出网格正则化到 **A1 起点**；范围 = `dimension` end ∪ 实际单元格；空表 `[[""]]`；`dimension` start 不裁剪；`dimension`/单元格引用大小写与 `$` 归一；表名按 D0 校验规则（非空白、≤31、无保留字符、精确不重复），**不**额外施加 Excel 的大小写不敏感/首尾空格/撇号等限制（以便读回本包按 D0 契约写出的所有合法 IR）；表查找按 `r:id` 关系，不做名称查找。 |
| **G-16** XLSX 文本上限 | 读取接受 32,767、32,768..50,000 的文本（不截断、不改写），>50,000 → `budget`；公式同样接受到 50,000；写出器仍保持 32,767 文本 / 8,192 公式，超出时 `DocumentWriteException`。即“可读入但未必可被本包重写”，读回后由调用方决定。 |
| **G-19** ZIP 读取器 | 基于原始中央目录条目名：前导 `/`、盘符、`..` 段、`.` 段、空段、任何 `\`（含 UNC）、控制字符、重复（Dart `toLowerCase()`）均拒绝；目录条目允许但计数/校验后忽略；加密（位 0/6/AES/方法 99）、ZIP64（哨兵/定位器/扩展字段）、分卷、非 0/8 方法、本地头不一致、共享本地头、CRC/大小不符受控拒绝；条目数 512、单条 16 MiB、总量 64 MiB、比率 100（仅当总解压 >4 MiB）；流式 inflate 限流防谎报；压缩比采用“比率 + 总量下限”双阈值（见 §4.4）；不接受 ZIP64，不处理加密。 |

## 9. 保守决定与偏差记录（非 D0 参考要求）

1. **ZIP 路径更严**：`.` 段、空段、所有反斜杠都拒绝（参考仅拒前导 `/`、盘符、`..` 段）；目录条目允许（参考 JSZip 会自动生成目录条目，参考样件 `pptx/full.pptx` 含 19 个目录条目，可正常读取）。
2. **重复名按 Dart `toLowerCase()`**：非 ASCII 大小写折叠可能与 JS `toLocaleLowerCase('en-US')` 有差异；对常见 ASCII 路径一致。
3. **压缩比下限 4 MiB**（§4.4）。
4. **`[Content_Types].xml` 可选**：缺失时仍可依靠根关系/部件名读取，但内容类型层的宏/外部检查不可用；宏部件名/关系仍会拦截。D0/Office 包均带该部件。
5. **SheetJS 的 `.bin` macroEnabled Default 映射按“有实际 `.bin` 条目才拒绝”处理**（§5）；否则 D0 参考 xlsx 样件全部被误判为宏。
6. **未知/宽松结构**：`.rels` 根下出现未知子元素 → `xml`（严格）；DOCX 未知块元素 → `unsupported`（不静默丢）；DOCX 未知内联容器默认递归以保留 `w:t`；XLSX 工作表未知元素忽略（`mergeCells` 等常见结构不阻断读取）。
7. **DOCX 编号列表 → `bullet`**；**Heading2..9 拒绝**（不降级为 body/heading1）；后续 Title 段 → `heading1`。
8. **DOCX 标题优先级**：非空 Title 段落 > core `dc:title` > 拒绝。纯空白 Title 段落被丢弃并回退 core。
9. **PPTX 标题/要点是启发式**：标题占位符 > 名称 `Title 1` > 首个非空文本形状；其余形状段落平铺为要点；页脚/日期/页码占位符与空占位符忽略；`graphicFrame` 拒绝；图片/连接符忽略。无文本框形状模型、无版式信息。
10. **HTML 是受限子集而非解析器**：严格闭合、不支持隐式标签、仅五个实体 + 数字引用（`&nbsp;` 等等价写法需改为数字引用或字面字符）；CSP 校验规则如 §7.4；`<title>` 与 header h1 不一致即拒绝；`style` 属性拒绝。
11. **Markdown BOM 保留为 U+FEFF**（字节往返）；空输入无法嗅探。
12. **时间预算是协作式软目标**；同步 API、输入整体驻留内存。
13. **公式与文本的安全判定偏保守**：公式中 `[`/`]`、`\`、`//`、任何 URL scheme 子串、DDE 等函数名（即使出现在字符串字面量中）都拒绝；这超出“只拒绝真实外部引用”的最小集合，但保证没有漏网的外部引用/调用。
14. **全部 XML 部件（含未读取部件与注释）出现 DTD 标记即拒绝**；HTML 同理（含注释内 `<!ENTITY` 字面）。
15. **IR 归一化**：读回结果经 D0 校验器规范化（DOCX 缺省样式、XLSX 空单元格、HTML 字段默认值等）；对第三方文件，`write(read(bytes))` 不保证字节相同，只保证语义；对本包自己写出且已归一化的样件，测试验证了字节级往返（DOCX/XLSX/PPTX/HTML/Markdown 各一样例）。
16. **测试条件**：`test/read_roundtrip_test.dart` 中的 PR1 D1 证据测试在 `apps/client_flutter/evidence/r3/batch1/D1/` 存在时运行，否则 skip（我的分支基线尚无 PR1 证据）；合并 PR1 后自动启用。另以 PR1 分支上的 5 个样件手工验证：DOCX/XLSX/PPTX/HTML/Markdown 读回与 `inputs/*.json` 完全一致（XLSX 按归一化网格）。

## 10. 不支持的 OOXML 特性与限制（非目标：完整 Office 解析）

**明确拒绝（受控错误）**：宏/VBA/ActiveX/表单控件；OLE 嵌入对象/embeddings；外部关系、externalLink、外部数据连接/queryTable/webQuery、`externalReferences`、`altChunk`/`subDoc`、`attachedTemplate`；DTD/XXE/实体；ZIP64、加密 ZIP、AES、分卷 ZIP、非 0/8 压缩方法；DOCX 表格、Heading2..9、未知块元素、DDE/HYPERLINK/INCLUDE 等域；PPTX 表格/图表/SmartArt（`graphicFrame`）；XLSX 共享/数组/数据表公式、错误/布尔/ISO 日期/未知单元格类型、外部引用/调用公式；HTML 任何脚本/嵌入/表单/外链/样式属性/事件属性/未知元素/外部 URL；非 UTF-8 XML/HTML/Markdown。

**忽略（不进入 IR，不报错）**：DOCX 页眉/页脚/脚注/尾注/批注/图片/文本框/主题/编号定义/设置/`docProps/app.xml`；PPTX 备注页/母版/版式/主题/presProps/viewProps/图片/连接符；XLSX 合并单元格（不展开）、样式/数字格式（日期保持序列号）、定义名称、calcChain、打印设置、`ignoredErrors`、图表/图片（其部件不解析，但危险名称/关系仍被包级检查覆盖，e.g. `xl/charts/*` 中嵌入工作簿关系若为 External 会被关系扫描拒）；未知的 `.rels` 目标部件不解析。

**非目标**：完整 Office 格式保真解析（版式/字体/颜色/图片/批注/修订/域结果/模板占位符）；公式计算与缓存校验；OOXML Schema/规范校验；恢复损坏文档（corrupt → 受控拒绝）；HTML5/Markdown 解析与 sanitize 输出；把任意 Office 文件读成 IR 后再写回得到原文件；RTF；加密/签名文档；ZIP64；在读取器内执行任何宏、公式、脚本或网络访问；跨文档外部引用解析。

**其它已知限制**：
- 读取是同步的、输入整体在内存（≤16 MiB）；大文档 XML DOM 峰值内存未在 Android 设备上实测（节点/深度/解压上限提供上界），D1 未承诺设备内存数字。
- 时间预算不是抢占式；单次原生 inflate 或超长文本行可能超过软目标才在下个检查点抛错。需要硬取消时请在 isolate 中运行并终止 isolate。
- 未对真实 Word/Excel/PowerPoint 保存的“含复杂版式/图片/修订/表格”等文档做兼容承诺；可读范围以 §7/§10 为准。
- PR1 的 DOCX 换行语义（`\n`/`\r\n`/`\r` → `<w:br/>`）读回为 `\n`：`\r\n`/`\r` 在写入时已归一为换行，读回不恢复 CR（语义等价、字节不等价）；标题同。
- 未做 AOT/Android 基准；仅 Windows VM 下测试运行。

## 11. 样本清单（`reference/malicious/`）

- 生成器：`reference/malicious/generate_malicious.dart`（自校验：先生成/读取合法基线包，再校验每个拒绝样本的类别与每个接受样本可读）；辅助 `zip_builder.dart`（原始 ZIP 构造，仅 reference/test 用）；清单 `manifest.json`（`file`/`format`/`expect`/`category`/`threat`/`note`，按文件路径排序）。重跑命令：`dart run reference/malicious/generate_malicious.dart`（两次运行全部文件 SHA-256 一致）。
- 规模：**96 个拒绝样本 + 10 个接受边界样本**；拒绝类别分布：`macro` 8、`external` 26、`xxe` 7、`unsupported` 15、`xml` 5、`budget` 6、`formula` 10、`zip` 19。

**拒绝样本（按威胁）**

| threat | 类别 | 样本 |
|---|---|---|
| zip-structure | zip | `zip-empty.docx`（0 字节）、`zip-not-a-zip.docx`、`zip-truncated.docx`、`zip-unsupported-method.docx`（方法 12） |
| zip-integrity | zip | `zip-bad-crc.docx` |
| zip-encrypted | zip | `zip-encrypted.docx`（标志位 0） |
| zip64 | zip | `zip64-eocd.docx`（EOCD 哨兵）、`zip64-extra.docx`（扩展字段 `0x0001`） |
| zip-path | zip | `zip-slip.docx`、`zip-slip-nested.docx`、`zip-absolute.docx`、`zip-backslash.docx`、`zip-unc.docx`、`zip-drive.docx`、`zip-dot-segment.docx`、`zip-empty-segment.docx` |
| zip-duplicate | zip | `zip-duplicate.docx`（精确重名）、`zip-duplicate-case.docx`（大小写重名） |
| zip-budget | budget | `zip-entry-count.docx`（515 条） |
| zip-bomb | budget/zip | `zip-bomb-ratio.docx`（5 MiB 零字节，比率）、`zip-bomb-single-entry.docx`（17 MiB 单条）、`zip-bomb-total.docx`（5×14 MiB 总量）、`zip-declared-size-lie.docx`（声明 1000 B、实际 1 MiB → `zip`） |
| macro | macro | `docx-macro-vba.docx`、`docx-macro-contenttype.docx`、`docx-activex.docx`、`xlsx-macro-vba.xlsx`、`xlsx-macro-contenttype.xlsx`、`xlsx-vba-data.xlsx`、`xlsx-macro-bin-mapping.xlsx`（Default `bin` 映射 + 实际 `.bin`）、`pptx-macro-vba.pptx` |
| external | external | `docx-external-hyperlink-rel.docx`、`docx-external-image-rel.docx`、`docx-embedding-ole.docx`、`docx-field-dde.docx`、`docx-field-hyperlink.docx`、`docx-altchunk.docx`、`docx-object-element.docx`、`xlsx-external-rel.xlsx`、`xlsx-external-link-part.xlsx`、`xlsx-embedding-ole.xlsx`、`xlsx-connections.xlsx`、`xlsx-external-reference-element.xlsx`、`pptx-external-rel.pptx`、`pptx-ole-object.pptx` |
| xxe | xxe | `docx-xxe-doctype.docx`、`docx-xxe-param-entity.docx`、`docx-xxe-unused-part.docx`、`docx-entity-unknown.docx`、`xlsx-xxe-sharedstrings.xlsx`、`pptx-xxe-slide.pptx`、`html-doctype-subset.html` |
| xml-encoding / xml-malformed | xml | `docx-xml-invalid-utf8.docx`、`docx-malformed-xml.docx`、`html-invalid-utf8.html`、`html-malformed.html`、`md-invalid-utf8.md` |
| formula-external | formula | `xlsx-formula-external-index.xlsx`（`[1]Sheet1!A1`）、`xlsx-formula-external-book.xlsx`、`xlsx-formula-unc.xlsx`、`xlsx-formula-webservice.xlsx`、`xlsx-formula-dde.xlsx`、`xlsx-formula-call.xlsx`、`xlsx-formula-rtd.xlsx` |
| formula-unsupported | formula | `xlsx-formula-shared.xlsx`（`t="shared"`）、`xlsx-formula-array.xlsx`（`t="array"`）、`xlsx-formula-empty.xlsx`（空白公式） |
| cell-error / cell-bool / cell-date / cell-unknown | unsupported | `xlsx-error-cell.xlsx`（`t="e"` `v=42` 无 `<f>`）、`xlsx-bool-cell.xlsx`、`xlsx-date-cell.xlsx`、`xlsx-unknown-cell-type.xlsx` |
| read-budget | budget | `xlsx-dimension-oversize.xlsx`（`A1:IV5000` → 1,280,000 格）、`xlsx-cell-row-over-limit.xlsx`（`A5001`） |
| unsupported-ooxml | unsupported | `docx-table.docx`、`docx-heading2.docx`、`pptx-table.pptx` |
| markdown-control | unsupported | `md-nul.md` |
| html-active | external/unsupported | `html-script.html`（无 URL → unsupported）、`html-script-src.html`、`html-iframe-src.html`、`html-object-data.html`、`html-embed-src.html`、`html-form-action.html`、`html-base-href.html`、`html-event-handler.html`（unsupported） |
| html-external | external | `html-link-stylesheet.html`、`html-img-external.html`、`html-anchor-external.html` |
| html-csp | external/unsupported | `html-missing-csp.html`（unsupported）、`html-csp-star.html`（external）、`html-csp-script-src.html`（unsupported） |
| html-css | external | `html-css-import.html`、`html-css-url.html` |
| html-subset | unsupported | `html-unknown-element.html`、`html-missing-title.html`、`html-entity-unknown.html` |

**接受边界样本**：`accept/docx-br-tab.docx`（`<w:br/>`/`<w:tab/>`）、`accept/docx-core-title-only.docx`（core 标题回退）、`accept/pptx-placeholders.pptx`（占位符/页脚/页码）、`accept/zip-directory-entry.docx`（目录条目）、`accept/xlsx-formula-like-text.xlsx`（公式注入尝试 → 全文本）、`accept/xlsx-formula-error-cache.xlsx`（`t="e"`/`t="b"` 缓存 + `<f>` → 公式）、`accept/xlsx-shared-strings.xlsx`（共享字符串/富文本/拼音/`t="str"`）、`accept/html-restricted-valid.html`、`accept/md-crlf-bom.md`、`accept/md-empty.md`。

## 12. 测试与复验

新增测试（`packages/jingyu_documents/test/`）：`read_roundtrip_test.dart`（写→读往返、D0 参考样件、PR1 D1 证据条件测试、嗅探/格式不匹配）、`read_malicious_test.dart`（manifest 逐样本类别 + 接受样本语义）、`read_xlsx_test.dart`（G-14/15/16 语义与边界）、`read_docx_test.dart`、`read_pptx_test.dart`、`read_html_test.dart`、`read_markdown_test.dart`、`read_zip_test.dart`（预算/ZIP 结构/异常契约）、`read_archive_crosscheck_test.dart`（`archive` 独立对照）、`read_support.dart`（测试辅助：OOXML/HTML 构造、写回、manifest 读取）。

```powershell
cd packages/jingyu_documents
dart pub get
dart analyze --fatal-infos
dart test
dart run reference/malicious/generate_malicious.dart   # 重新生成并自校验恶意样本
```

本机实际结果（Windows 11 x64，Dart 3.14.0，本分支基线 `origin/main@c837e7de`）：

| 验证 | 结果 |
|---|---|
| `dart analyze --fatal-infos` | **No issues found!** |
| `dart test` | **+328 ~1: All tests passed!**（D0 既有 80 项全绿 + 新增 248 项 read 测试；1 项为 PR1 D1 证据条件测试，在无证据的分支上 skip） |
| 恶意样本生成器自校验 | **96 reject / 10 accept** 全部符合预期类别；两次运行 109 个文件 SHA-256 一致（`deterministic=True`） |
| D0 参考样件 | 11 个（docx 3 / xlsx 6 / pptx 2）全部读回语义与应用级期望一致（含 SheetJS `t="e"` 公式、目录条目、`pptxgenjs` 文本框） |
| PR1 D1 五件套样件（手工在 PR1 分支验证） | 5/5 读回与 `inputs/*.json` 一致；XLSX 按归一化网格（5 行×4 列等）完全相等；合并 PR1 后 `read_roundtrip_test.dart` 对应测试自动启用 |
| PR1 兼容性复跑（临时副本，不改 PR1 分支） | 以 PR1 分支的包（PR1 writer/预算 + `apps/.../D1` 证据）为底，叠加本 PR 的 `read*` 源码/样本/测试后跑 9 个 read 测试文件：**249/249 通过**（含 D1 五件套条件测试由 skip 变为实际通过，PR1 `<w:br/>` 换行写出被读回为 `\n` 且写→读→写字节一致） |
| 写→读→写字节往返 | DOCX/XLSX/PPTX/HTML/Markdown 各归一化样例 `writeBytes(read(bytes)) == bytes` |
| `archive 4.7.1` 独立对照 | 写出器 DOCX 9 条目 CRC 全部通过且与 reader 一致；D0 `edge-cells.xlsx` 的 `t="e"><f>` 由 archive 原始 XML 证实；Zip Slip 原始名 `../evil.txt` 可见；重复名 archive 折叠为 1 而 reader 在原始中央目录层拒绝；炸弹总量/比率与 reader 预算触发原因一致；stored/deflate 均可读 |
| 性能（单例探针，VM，非承诺） | 2,000 段×约 350 字中文 DOCX（16,475 B 压缩 / 2,223,525 B 解压、比率 135）约 404 ms 读回；默认 4 MiB 下限下可读，若关闭下限则触发压缩比 `budget`（§4.4 依据） |

## 13. 边界与产物索引

| 产物 | 说明 |
|---|---|
| `lib/src/read.dart` | 公开 API、类别/预算类型、嗅探、UTF-8/校验辅助、统一异常兜底。 |
| `lib/src/read/zip_reader.dart` | 安全 ZIP 读取器（元数据校验、流式 inflate 限流、CRC、原始名策略）。 |
| `lib/src/read/xml_reader.dart` | 最小严格 XML 解析器 + 命名空间 + DTD/实体/字符校验 + DOM 辅助。 |
| `lib/src/read/ooxml.dart` | 包级扫描（宏/外部名、内容类型、全部 `.rels`、全 XML DTD 扫描）、主部件/关系解析。 |
| `lib/src/read/{docx,xlsx,pptx,html,markdown}_reader.dart` | 五格式语义读取。 |
| `lib/jingyu_documents.dart` | 仅末尾追加 `src/read.dart` 导出（`DocumentReadCategory/Exception/Format/Limits`、`readDocument/readDocx/readXlsx/readPptx/readHtml/readMarkdown`）。 |
| `reference/malicious/**` | 生成器、ZIP 构造器、manifest、96+10 样本。 |
| `test/read_*.dart` | 上述测试（9 个测试文件 + `read_support.dart`）。 |
| `docs/r3/d1/reader.md` | 本文。 |

未改：`lib/src/{budget,write,ir,estimate,errors}.dart`、`lib/src/writers/**`、`lib/src/{validation,preview,zip_stream,writers}.dart`、`tool/`、`docs/r3/d0/**`、D0 样件/evidence、其他包与 app。PR1 的 D1 样件/预算与 PR3 的互开证据不在本 PR 范围。
