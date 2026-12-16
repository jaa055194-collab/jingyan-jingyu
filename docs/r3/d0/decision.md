# R3/D0 决策记录：五格式文档引擎取舍与样件

- 单元：R3 批次 0 · D0「五格式引擎取舍与样件」；主责 D/H，协作 Q。
- 代码基线：`main@99761415b8f83a34fdbccde5973d69796b61d285`（本工单分支 `agent/docs-d0-e4d4eb889562` 自其切出）。
- 执行环境：Windows 11 x64；Dart 3.14.0 / Flutter 3.50.0；Node 22.19.0；Python 3.12.10。**无 Android 真机/模拟器 AOT，LibreOffice 未测**；Microsoft Office COM 只读打开证据见 `office-com-evidence.md`（扩展样件），其余缺口见 §9。
- 结论：按 D0 交付 **IR 语义与拒绝例、共享 Dart 包 `packages/jingyu_documents`、五格式样件与摘要、逐格式选型、旧 RTF 兼容记录、五包许可复核**。五格式统一采用**自研最小写入器 + 自研流式 ZIP，零第三方运行时依赖**；浏览器插件保留为参考与预览样本，不改其生产代码。

## 1. 交付物索引

| 交付物 | 位置 |
|---|---|
| 本决策记录 | `docs/r3/d0/decision.md` |
| IR 语义与拒绝例（参考导出） | `docs/r3/d0/ir-reference.md`、`packages/jingyu_documents/reference/` |
| 共享 Dart 包（校验/估算/字节流/预览） | `packages/jingyu_documents/`（`README.md`、`lib/`、`test/`、`tool/`） |
| 逐格式选型证据与候选探针 | `docs/r3/d0/selection-evidence.md`、`docs/r3/d0/research/` |
| 许可复核 | `docs/r3/d0/license-audit.md` |
| 旧 RTF 兼容 | `docs/r3/d0/rtf-compatibility.md` |
| Microsoft Office COM 只读打开证据 | `docs/r3/d0/office-com-evidence.md` |
| 样件与机器可读证据 | `apps/client_flutter/evidence/r3/batch0/D0/`（`README.md`、`manifest.json`、`samples/`、`inputs/`、`interop-report.json`、`bench-vm.json`、`bench-aot.json`） |

## 2. IR 决策

1. **Office 三格式沿用 Work Modes IR**：`schemaVersion: 1` + `kind: docx|xlsx|pptx`，字段、上限、校验顺序与 35 条消息对齐 `docs/plugins/samples/work-modes/src/engine.js`。详细表与每条拒绝例见 `ir-reference.md` 与 `reference/validation-cases.json`（226 例，56 接受 / 170 拒绝；Dart 回放 224/226 一致，唯二差异是下述 Dart-only 扩展）。
2. **HTML/Markdown 单独声明（Dart-only，旧插件拒绝）**：
   - HTML：`{schemaVersion:1, kind:"html", title, blocks}`，块只允许 `heading`（`text`、`level` 1..6，默认 1）、`paragraph`（`text`）、`list`（`items`、`ordered` 默认 false）；块 ≤2000、每列表项 ≤2000、文本 ≤50000 UTF-16 code units。**没有 raw HTML 块或字段**。
   - Markdown：`{schemaVersion:1, kind:"markdown", text}`，原文逐字节 UTF-8 保留（标题/列表/换行/行尾空格原样）；≤2,000,000 UTF-16 code units 且 ≤4 MiB；允许空源与 U+FFFE/U+FFFF；显式拒绝非成对代理项（否则 `utf8.encode` 会静默替换为 U+FFFD）。
3. **校验语义**：类别保留 JS `TypeError`/`RangeError` 映射为 `DocumentValidationException(type|range, message)`；长度按 UTF-16 code unit；空白判定镜像 JS `trim()`（U+FEFF 视为空白，**U+0085 不视为空白**）。校验只拒绝参考的 C0 控制字符正则；XML/HTML 无法表示的值（孤立代理项、U+FFFE/U+FFFF）在写出阶段以 `DocumentWriteException` 受控拒绝。
4. **类型化规范化**：Dart 校验返回强类型 `DocumentIr`，`toJson()` 补默认值（DOCX 缺省 `body`）、空单元格归一为 `""`、丢弃未知键；JS 校验返回原引用并保留未知键。该差异已写入 `ir-reference.md` G-07/G-23 与测试。
5. **范围边界**：`validateDocumentIr` / `estimateDocument` / `writeDocument` / `buildPreviewModel` 四项职责以外的 `readWorkbook`、`updateWorkbookCell`、`patchDocxTemplate` 不在 D0 包 API；参考行为与陷阱（如 `updateWorkbookCell(null)` 原始 TypeError、`patchDocxTemplate` 接受任意安全 ZIP）保存在 `reference/`，作为 D1/D2 设计输入，不照抄 bug。
6. **预览模型**：只从同一 IR 生成的纯文本/JSON 结构构建，特意做 **IR→preview**，不做 bytes→preview 解析；xlsx 形状对齐参考（公式格 `{formula}`、无 `html` 键、恶意文本只作数据），docx/pptx/html/md 形状为 Dart-only 新声明（`preview.dart` 与 `preview_estimate_test.dart`）。

## 3. 逐格式选型决策

**统一结论：五个格式都采用本包自研最小写入器；运行时零第三方依赖；`archive` 4.7.1 仅作 dev/test 的独立 ZIP 校验器。** 候选筛选、版本求解失败与探针数字见 `selection-evidence.md`；许可见 `license-audit.md`。

| 格式 | 决策 | 实现与语义 | 主要理由 |
|---|---|---|---|
| DOCX | 自研最小 WordprocessingML | 9 个部件：`[Content_Types].xml`、`_rels/.rels`、`docProps/{core,app}.xml`、`word/{document,styles,numbering,settings}.xml`、`word/_rels/document.xml.rels`；Title / Heading1 / ListParagraph+numPr / Normal；A4 纵向（11906×16838 twips，1in 边距）；固定元数据（creator `Jingyu Documents`，日期 2024-01-01），同 IR 同字节 | 无满足流式/取消/确定性/许可契约的活跃 Dart DOCX 写入器；`quds_office_engine` 仅整包 `Uint8List` 且低采用度；`docx_template` 需 Word 内容控件模板且停更 |
| XLSX | 自研最小 SpreadsheetML | 多表（≤16）；inline string（`001`、`=1+1` 保持文本）；有限数字为数字；公式 `t="str"` + `<f>`、**无缓存 `<v>`、不计算公式**；空单元格省略；维度从 A1 到最后一个非空单元格；固定元数据 | `excel_plus` 写空 `<v></v>` 且两次 save 字节不同；`excel`/`spreadsheet_decoder` 与当前 archive/xml 锁冲突且停更；`essential_xlsx` 为 GPL-3.0；SheetJS CE 仅作浏览器参考 |
| PPTX | 自研最小 PresentationML | 19 个部件：固定 16:9 主题/母版/单一版式、presentation/presProps/viewProps、每页 slide+rels、docProps；标题与要点为可编辑文本框；run `lang="zh-CN" altLang="en-US"`；固定元数据、同 IR 同字节 | pub.dev 无维护中的纯 Dart PPTX 写入器；`quds_office_engine` 无流式/取消/预算契约；PptxGenJS 仅作浏览器参考 |
| HTML | 自研受限块编码 | 完整静态 UTF-8 HTML；文本全部转义；CSP `default-src 'none'; style-src 'unsafe-inline'; base-uri 'none'; form-action 'none'`；无脚本/外链/表单；`white-space: pre-wrap` 保留换行 | 受限块结构无需 HTML 解析库；从结构直接编码更易证明不注入 |
| Markdown | 自研原文编码 | `MarkdownIr.text` 的 UTF-8 原字节，无 BOM、不规约换行、不改行尾空格 | 原文保留即可，无需 Markdown 库；`markdown@7.4.0` 仅列为未来预览解析候选 |

补充取舍：

- **XLSX 文本/公式长度**：校验对齐参考（文本、公式均 ≤50000），写出器按 Excel 实际限额对 >32767 的文本单元格、>8192 的公式抛受控 `DocumentWriteException`（不截断、不抛出 SheetJS 原始 `Error`）。D1 互开时需确认该失败样本表现。
- **XLSX 公式 `t="str"`**：不写缓存 `<v>`；实测 SheetJS `read` 会丢弃无类型的纯 `<c><f>`，`t="str"` 使 openpyxl（`data_type='f'`，值 `=…`）与 SheetJS（`{formula}`）都能读回，且不伪造缓存值；不采用 SheetJS 自身写出的 `t="e"` 怪癖。
- **DOCX/PPTX 确定性**：参考的 JS DOCX/PPTX 在 `docProps/core.xml` 写当前时间导致字节不确定（仅 XLSX 字节确定）；Dart 固定元数据实现同 IR 同字节，是**有意改进**，参考存盘样件的 sha256 不作为 Dart 字节目标。
- **ZIP**：自研流式 ZIP（raw DEFLATE、CRC32、data descriptor、完整 central directory、固定 1980-01-01 时间戳与条目顺序、UTF-8 名）；无 ZIP64，32 位溢出/超 65535 条目受控失败；`archive` 4.7.1 流式与缓冲编码器同输入字节不同（871 vs 807 B），且会把 `path`/`posix` 拉入运行时并撞 `client_flutter` 的 archive 3.6.1 锁，故不做运行时依赖。

## 4. 字节流、取消、估算与内存

- `writeDocument(ir, {cancel, chunkSize=65536})` 为可取消异步字节流；不传令牌时每块恰为 `chunkSize`（末块除外）；传令牌时采用 ≤512 B 取消切片，在下一分块边界抛 `DocumentCancelledException`。预取消不发任何块。
- 写出器本身为同步惰性 `Iterable<List<int>>`；`lib/` 无 `dart:async`（`write.dart` 除外）、无第三方 import；`dart:io` 仅用于 `ZLibEncoder(raw: true)` 流式压缩。
- `estimateDocument` 返回 `estimatedBytes`（启发式）与 `upperBoundBytes`（保守上界；Markdown 精确）；样件全部满足 `actual ≤ upperBound`，见 `manifest.json` 的 `estimate.withinUpperBound`。实现见 `lib/src/estimate.dart` 与 `preview_estimate_test.dart`。
- **取消限制**：`ZLibEncoder` 没有 `Z_SYNC_FLUSH`；压缩输出很小的单个 entry 可能在 entry close 时才释放首块。常规样本/压力样本均可用 ≤512 B 切片取消，但对“高压缩比且单 entry 很小”的极端重复文本，entry 内取消延迟仍受 zlib 块边界限制。D1 如需严格抢占，须另行决定存储/deflate 策略或 entry 上限；不能宣称任意时点都可即时取消。
- **取消与内存实测**（每场景独立子进程；本机时间非设备承诺；详见 `bench-vm.json` / `bench-aot.json`）：

| 场景 | 输入规模 | AOT 中位耗时 | AOT 输出 | AOT 进程峰值 RSS | VM 中位耗时 |
|---|---|---:|---:|---:|---:|
| sample-docx | D0 样件 | 4.48 ms | 4,605 B | 27.6 MB | 5.78 ms |
| sample-xlsx | D0 样件 | 3.93 ms | 4,158 B | 27.6 MB | 10.32 ms |
| sample-pptx | D0 样件 | 9.40 ms | 10,137 B | 30.1 MB | 16.89 ms |
| sample-html | D0 样件 | 0.13 ms | 1,966 B | 14.8 MB | 1.31 ms |
| sample-markdown | D0 样件 | 0.04 ms | 244 B | 14.6 MB | 0.35 ms |
| stress-docx | 2000 段 × ~500 中文字符（约 100 万 code units） | 197.94 ms | 20,382 B | 59.6 MB | 199.16 ms |
| stress-xlsx | 16 表 × 500 行 × 10 列 = 80,000 单元格 | 684.69 ms | 477,059 B | 67.8 MB | 919.46 ms |
| stress-pptx | 100 页 × 50 要点 | 267.59 ms | 167,945 B | 58.1 MB | 301.52 ms |
| stress-html | 2000 段转义密集中文 | 47.21 ms | 762,534 B | 48.6 MB | 61.60 ms |
| stress-markdown | 约 1.4M code-unit 原文 | 39.94 ms | 1,620,016 B | 78.5 MB | 39.83 ms |

  - 取消（取消切片 512 B，收到首块后取消）：AOT `cancel-docx-stream` 1.59 ms / `cancel-xlsx-stream` 1.88 ms，均只发出 512 B 后抛 `DocumentCancelledException`；VM 分别 138.69 ms / 80.89 ms（`dart run` 子进程 JIT 启动开销包含在内）。`cancel-before-start` 不发块并抛错，VM/AOT 均通过。
  - VM RSS 受 `dart run` 进程基线影响（子进程基线约 282 MB、峰值约 300–311 MB），不适合作为工作集指标；AOT 数值是更可信的引擎增量参考。所有 `deterministicAcrossRuns=true`。

- **建议 D1 采用的预算起点**（由上述样本测定，D1 在真实 Office/LibreOffice 与目标设备上复核后定稿）：
  - IR 上限沿用参考：2000 段 / 16 表 / 每表 5000 行 / 256 列 / 100 页 / 每页 50 要点 / 单文本 50000 code units；另设**总单元格 ≤100,000**（本次压测 80,000 单元格 AOT 685 ms、峰值 67.8 MB）、**总文本 ≤2,000,000 code units**（DOCX/HTML/PPTX/Markdown；Markdown 已有 2M/4 MiB 上限）、**输出字节 ≤16 MiB**、**解包总量 ≤64 MiB、单条 ≤16 MiB**（与参考 ZIP 安全边界一致）。
  - 处理时间软目标：允许输入在基线机 AOT ≤2 s、VM ≤5 s（本次最大 AOT 685 ms / VM 919 ms）；超时以前端取消令牌终止，清理半成品。
  - 峰值工作集目标：AOT ≤128 MiB（本次最大 78.5 MB）；Android 设备数由 D1/G0 实测后收紧。

## 5. 许可复核与选举

依据 `license-audit.md`（对已安装 `node_modules` + lockfile + `bundle/THIRD_PARTY_NOTICES.txt` 交叉核验）：

| 依赖（work-modes 浏览器参考锁定版本） | 声明 | D0 判定 |
|---|---|---|
| docx 9.16.2 | MIT | 随包保留 MIT 版权与全文 |
| PptxGenJS 4.0.1 | MIT | 同上 |
| docx-preview 0.4.1 | Apache-2.0（包内无 NOTICE 文件） | 保留 Apache-2.0 全文与版权；若修改须标注 |
| SheetJS `xlsx` 0.20.3（CDN tarball） | Apache-2.0（Community Edition） | 仅按 CE 使用；Pro 不在授权范围、不暗示背书 |
| JSZip 3.10.1 | `(MIT OR GPL-3.0-or-later)` | **本项目选择 MIT 分支**；无 GPL 义务 |

- 25 个运行时传递依赖全部为 MIT/ISC/Apache-2.0/Zlib 类宽松许可，无 copyleft/未知许可；`esbuild`/`playwright` 为 dev 依赖，不进 notices。
- `packages/jingyu_documents` **运行时零第三方依赖**（`lib/` 不 import archive/crypto/xml；dev 依赖 `archive 4.7.1` MIT、`crypto 3.0.7/3.0.8` BSD-3、`lints`、`test`），不引入新的分发许可义务。
- **已发现、本 PR 仅记录不修的缺陷**：work-modes 的 `bundle/THIRD_PARTY_NOTICES.txt:1112` 把 `@types/node@22.20.7` 误标为 `pptxgenjs 22.20.7`、`:1137` 把 `undici-types@6.21.0` 误标为 `pptxgenjs 6.21.0`；根因是 `docs/plugins/samples/work-modes/build.mjs:63` 对嵌套 `node_modules` 的包名截断；`dist/jingyu.work_modes-1.0.1.jingyu-plugin` 嵌入了该 notices。建议后续单独小 PR：改为取最后一个 `node_modules/` 段、重建 notices/bundle/dist 并加断言。另有 `https@1.0.0`、`isarray@1.0.0` 无 LICENSE 文件（现为降级声明文本）、仓库根 `THIRD_PARTY_NOTICES.md` 未链接 work-modes notices，均记入 `license-audit.md` §4，不阻塞 D0。

## 6. 样件、摘要与互开验证

样件输入/输出在 `apps/client_flutter/evidence/r3/batch0/D0/{inputs,samples}/`，机器可读摘要见 `manifest.json` 与 `interop-report.json`。生成器：`dart run packages/jingyu_documents/tool/generate_samples.dart`（两次生成字节一致，`deterministic: true`）。

| 格式 | 样件 | 字节 | SHA-256 | 内容要点 |
|---|---|---:|---|---|
| DOCX | `samples/sample.docx` | 4,605 | `1ead27a7e1b25ea42d53046e3415daf4dc346ae436958c0d050d5f168d2a217e` | 标题、一级标题、正文、两个真实编号列表项；中文、`<&>`、长段 |
| XLSX | `samples/sample.xlsx` | 4,158 | `f6986647dd62bf9c719ea5b01b905aca03a8408959250710e692d2c3a035b29b` | 2 表；中文表名/文本、前导零 `001`、`=保持文本`、数字 0.8/1、公式 `SUM` 与跨列公式、空值 |
| PPTX | `samples/sample.pptx` | 10,137 | `80629601ad829b9bb91765399084865409be0f8f33d2890359b148ac6a04454a` | 3 页中文标题与要点；16:9；可编辑文本框 |
| HTML | `samples/sample.html` | 1,966 | `87b0211c5d503628272543902a6a74482502a55aa5467f70659a5d0214d1e453` | 标题、两个标题级别、含换行段落、无序/有序列表；`<script>` 文本被转义；CSP 禁脚本/外链 |
| Markdown | `samples/sample.md` | 244 | `6f187b1eb8a4bbcc82e8bd701c35bac74d185c31526d718cbe2c411df442ae9e` | 标题/列表/空行/行尾空格/续行/中文与 `<&>`，逐字节原文 |
| 旧 RTF | `samples/legacy.rtf` | 172 | `6250c7424c61485e3086b81a0ef99874c4091095a2b133890ad5e7f42028acff` | 旧 RTF 兼容样本（ASCII 信封、11 个 `\uN?` 转义） |

**独立读回/修改再保存**（`python -X utf8 packages/jingyu_documents/tool/verify_samples.py`，报告 `interop-report.json`，`allPassed=true`；reader 版本：python-docx 1.2.0、openpyxl 3.1.5、python-pptx 1.0.2、lxml 6.1.3、Python 3.12.10）：

- 三个 Office 样件均通过 `zipfile.testzip()`、无重复/不安全路径、所有 XML（含 `.rels`）可被 lxml 解析、无外部关系、无宏部件；ZIP 条目/CRC/central directory/EOCD 一致。
- DOCX：python-docx 打开后段落文本与期望一致，样式为 `Title` / `Heading 1` / `Normal` / `List Paragraph`，`word/document.xml` 含 `<w:numPr>`；追加段落保存后重新打开成功。
- XLSX：openpyxl 以 `data_only=False` 打开两表，逐行值匹配（`001` 保持字符串、`=保持文本` 保持字符串、`SUM`/`B2*C2` 读为公式、空值为 None）；工作表 XML 有 `<f>` 且**无缓存 `<v>`**；修改单元格保存后重开值正确。
- PPTX：python-pptx 按序读出 3 页标题与要点，修改首页文本保存后重开 3 页与第 2 页标题仍在。
- HTML/Markdown：HTML 解析检查标题/段落/列表文本、无 `script/iframe/object/embed/link/img/form/base`、CSP 含 `default-src 'none'` 且无 `script-src`、无外部 URL、无裸 `<script>alert(1)</script>`；Markdown 与输入 UTF-8 逐字节相等。
- **真实 Microsoft Office 只读打开**：`dart-writers` 已用 Word/Excel/PowerPoint COM 对同实现的扩展样件做只读、隐藏窗口打开，均通过（真实列表、文本框、公式识别与重算；详见 `office-com-evidence.md`）。这不是对最终五件套样件逐项的视觉验收；Lead 对最终样件的 COM 重试出现间歇性停滞/索引错误，未计为证据。LibreOffice 未安装、未测；D1 要求的 Word/Excel/PowerPoint 与 Writer/Calc/Impress 各打开、修改再保存、比较语义仍需在具备这些应用的制作环境复核。
- **DOCX 换行差异**：Word 的 `Range.Text` 会把单个 `w:t` 内字面 `\n`/`\r\n` 显示为空格，python-docx 则按原换行回读（参考实现为单段单 TextRun）。D1 若要求可见换行，须明确按 `<w:br/>` 拆分后的跨应用语义，不得把 Word 的空格呈现误记为丢失文本。

## 7. 旧 RTF 兼容决策

详见 `rtf-compatibility.md`。**RTF 不属于五格式引擎**：今天 RTF 是 `save_file` 的受限 ASCII 文本信封（`application/rtf`、`.rtf` 名、以 `{\rtf1` 开头、以 `}` 结尾、全部字节 ≤0x7F、≤256 KiB），读取/下载按原字节返回；仓库无 RTF 解析/渲染器。

- D0 不改 RTF 生产代码，不迁移、不转 DOCX；`packages/jingyu_documents` 不提供 RTF kind，D2 的 `create_document` 必须拒绝 RTF，旧 RTF 继续走 `save_file` 路径并保留原 MIME/字节。
- `legacy.rtf`（172 B，摘要见 §6）通过宿主信封四项检查与 11 个 `\uN?` 解码校验；样件与摘要纳入 `manifest.json`。
- **缺口**：`client_flutter` 目前没有 owner-files 下载 API/UI，“下载”只有宿主 `GET /api/v1/owner-files/{id}/content`；是否补客户端入口由 D2/后续排单决定。RTF 无预览实现。
- **测试运行状态**：现有 host RTF 测试（`agent_owner_files_test.dart:132-190`、`agent_write_tools_test.dart:1366-1377`）本次**未能在本机执行**：`dart test` 触发 native build hooks 下载 sqlite3/onnxruntime 预编译库，访问 `release-assets.githubusercontent.com` 超时（先 sqlite3 后 onnxruntime；属环境/网络，非代码失败）。已有测试源码与 PR #415 的合并记录保留为证据；需在网络可达环境重跑并记录，状态标为**待补**。

## 8. 已执行验证（最终状态）

| 验证 | 命令 | 结果 |
|---|---|---|
| work-modes 现有非浏览器测试 | `node --test test/engine.test.cjs test/config.test.cjs test/modes.test.cjs` | **14/14 通过** |
| work-modes 现有完整测试（含 Playwright/Chromium） | `npm test` | **20/20 通过，0 失败**（193.7 s） |
| JS 参考夹具逐条对 engine.js 重放 | `node packages/jingyu_documents/reference/tools/verify_fixtures.mjs all` | **434/434 通过** |
| Dart 扩展夹具对 `validation.dart` | `dart packages/jingyu_documents/reference/tools/verify_extensions.dart` | **80/80 通过** |
| Dart 包静态分析 | `dart analyze --fatal-infos`（`packages/jingyu_documents`，含 reference/tools） | **No issues found** |
| Dart 包全套测试 | `dart test`（`packages/jingyu_documents`） | **80/80 通过** |
| 样件生成确定性 | `dart run tool/generate_samples.dart` 两次 | 五格式字节一致，manifest `deterministic: true` |
| 独立读回/修改再保存 | `python -X utf8 tool/verify_samples.py` | **allPassed=true**（docx/xlsx/pptx/html/markdown/rtf 全通过） |
| VM 基准 | `dart run tool/bench.dart` | 完成，`bench-vm.json` |
| Windows AOT 编译与基准 | `dart compile exe tool/bench.dart -o build/d0_bench.exe`；`build/d0_bench.exe` | 编译成功、运行成功，`bench-aot.json` |
| Microsoft Office COM 只读打开 | writer 对扩展样件用 Word/Excel/PowerPoint 隐藏只读打开 | 通过，见 `office-com-evidence.md`；Lead 的最终样件脚本间歇性停滞/索引错误，未计证据；LibreOffice 未测 |
| 旧 RTF host 测试 | `dart test test/agent_owner_files_test.dart test/agent_write_tools_test.dart` | **未执行成功**（native assets 下载超时，见 §7；非断言失败） |

说明：`reference/validation-cases.json` 的 226 条在 `test/reference_validation_test.dart` 中回放（`kind-html-old-engine`/`kind-markdown-old-engine` 按 Dart-only 扩展改期望为接受），`extension-cases.json` 64 条一并回放；Dart 测试共 80 项含这些回放与 `write_test.dart`/`zip_stream_test.dart` 的写出/取消/安全/边界用例。

## 9. 未决与后续

1. **真实 Office / LibreOffice 互开**（D1）：Microsoft Office COM 已对扩展样件做只读打开并通过（`office-com-evidence.md`），LibreOffice 未测、最终五件套样件的 Office 修改再保存未做。D1 必须用 Word/Excel/PowerPoint 与 LibreOffice Writer/Calc/Impress 打开、修改再保存并比较语义（真实列表、中文长段跨页、前导零/等号文本/公式/多表、≥3 页中文可编辑文本框），保存截图与摘要。
2. **Android 真机/模拟器 AOT**：本记录仅 Windows x64 AOT 代理（`dart compile exe`）；Android 同实现路径（纯 Dart + `dart:io` + `dart:typed_data`）待 D1/G0 在设备上复跑并记录时间、内存、包体。
3. **D1/D2 行为契约**：读取器、`updateWorkbookCell`、`patchDocxTemplate`、`create_document` 审批/落库/版本化不在 D0；见 `ir-reference.md` G-14..G-19、G-21、G-25，不照抄参考 bug；读取错误单元格不得变成数字。
4. **工作集/时间预算**：§4 的 D1 起点需在 Android 设备与真实互开中复核后写死；D1 还要明确“总输出字节/总单元格/解包体积/时间”的拒绝路径与取消清理。
5. **浏览器插件 notices 嵌套包署名缺陷**：按 §5 后续小 PR 修复；本 PR 不改 `docs/plugins/samples/work-modes` 生产文件。
6. **旧 RTF 客户端下载入口**：当前只有宿主 HTTP 路由；归属 D2/后续排单；host RTF 测试待网络可达时补跑。
7. **下一单元**：D0 完成后进入 **D1「五格式生成器与互开」**（前置 D0）；D0 的 IR 契约同时解除 G4a 对 D0 的前置（G4a 仍依赖 G1、B1）。D2 仍待 D1、A2、G4a。

## 10. 对 `ir-reference.md` §8 开放项的 D0 签核

| 项 | D0 决定 |
|---|---|
| G-11 PPTX 语言 | 发 `lang="zh-CN" altLang="en-US"`（样件已核对），不照抄参考实际 `en-US` |
| G-12 PPTX 最小包 | 固定 19 部件（见 §3）；16:9；固定主题/母版/单一版式；无 notesSlides；标题/要点为可编辑文本框；固定元数据；无图片/动画/SmartArt |
| G-13 DOCX 部件/元数据 | 固定 9 部件（含 `settings.xml`）；A4 纵向；Title/Heading1/ListParagraph+numPr/Normal；creator `Jingyu Documents`，日期 2024-01-01；`title` 写入 core 属性 |
| G-14 XLSX 读取器错误值 | D1 决定；不得把 `t="e"` 错误码读成数字；布尔/日期策略在 D1 契约中写明 |
| G-15 XLSX 读取范围/表名 | D1 决定 A1 归一化与 Excel 风格表名规则；D0 校验保持参考精确规则 |
| G-16 读取文本上限 | D1 明确读取器对 32768..50000 的行为；写出器已固定 32767 文本 / 8192 公式 |
| G-17 `updateWorkbookCell` | 不在 D0；D1/D2 不照抄 null 原始 TypeError，明确清空/拒绝语义 |
| G-18 `patchDocxTemplate` | 不在 D0；D1 决定是否要求 DOCX 部件与占位符/重打包契约 |
| G-19 ZIP 读取器 | 不在 D0（仅有流式写出器）；D1 读取器基于原始条目名实现安全策略并构造恶意例测试 |
| G-20 HTML/MD | 采用 `extension-cases.json` 的声明；`level` 必须为 int；HTML writer 拒绝 XML 非法字符；Markdown 校验拒绝孤立代理项 |
| G-21 表名校验 | 校验保持参考；writer 不加额外规则；Excel 对大小写/首尾空格的限制作为 D1 互开发现项记录 |
| G-22 错误类别 | Office 消息/类别对齐参考；库级错误统一为受控 `DocumentWriteException`，不承诺 JS 库原始文本 |
| G-23 未知键/原样返回 | Dart 强类型 `toJson()` 规范化、丢弃未知键；输入接受参考的未知键；已写入 `ir-reference.md` 与测试 |
| G-24 预览输入 | 只接受已校验 `DocumentIr`，不接受未校验 JSON Map；xlsx 形状/无 HTML/纯数据语义保留 |
| G-25 未探测边角 | 归入 D1 探针清单，不写为 D0 承诺 |
