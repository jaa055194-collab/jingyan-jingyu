# R3 D0 五格式选型证据（selection-evidence）

- 记录日期：2026-12-16（Asia/Shanghai）。执行角色：`format-research`。
- 依据：`鲸言鲸语-R3-技术路线与排单交接-2026-12-16.md` D0/D1（290-306 行）、`鲸言鲸语-R3-实施排单-2026-12-16.md:111`。
- 配套文件：`license-audit.md`（五包许可复核）、`rtf-compatibility.md`（旧 RTF）。
- 证据材料：`docs/r3/d0/research/`（脚本、`raw/` 原始数据、`probes/` 可复跑的探针工程）。
- 工具环境：Windows x64、Node v22.19.0、Dart SDK 3.14.0、Flutter 3.50.0。VM = `dart run`；AOT 证据 = `dart compile exe` 产物（Windows AOT 作为 Android AOT 的代理验证；真机/模拟器未跑，见 §6 缺口）。

## 1. 推荐结论（逐格式）

**五个格式统一选择：自研最小写入器 + 自研流式 ZIP，零第三方运行时依赖。**
当前 `packages/jingyu_documents` 已按此落地：`lib/src/zip_stream.dart`（自研流式 ZIP）、`lib/src/writers/{docx,xlsx,pptx,html,markdown}_writer.dart`、`lib/src/write.dart`（`DocumentCancelToken` + 分块字节流）。`lib/` 无 `package:archive`/`package:crypto` 导入；`archive`、`crypto` 只在 `test/zip_stream_test.dart:4-5`、`tool/generate_samples.dart`、`tool/bench.dart` 中使用（dev_dependencies）。`archive` 作为独立 ZIP 读取 oracle（`test/zip_stream_test.dart:188`）。

| 格式 | 首版选择 | 版本/依赖 | 许可 | VM/AOT 证据 | 中文 | 多页 | 峰值内存 | 取消 | 互开/回读 |
|---|---|---|---|---|---|---|---|---|---|
| DOCX | 自研最小 OOXML 写入器（标题/正文/heading1/bullet + 样式、编号、关系） | 零运行时依赖 | 项目 MIT | 引擎样本由 `tool/generate_samples.dart` 产出（manifest 记录 deterministic=true）；外部候选 quds 已做 VM/AOT 探针 | 引擎 IR 允许全 Unicode；参考 `engine.test.cjs:55-66` | 分页由 Word/Writer 渲染；D0 只保证段落结构 | 见 §4 探针；引擎预算数值由 Lead bench 记录 | `DocumentCancelToken`（分块边界检查） | 结构校验+预览模型已覆盖；Office/LibreOffice 实开待验 |
| XLSX | 自研最小 SpreadsheetML（多表名、空值、有限数字、文本原值存字符串、公式仅 `<f>` 不伪造缓存值） | 零运行时依赖 | 项目 MIT | 同上 | 中文表名/单元格；前导零与 `=` 开头文本保持字符串 | 多表（≤16）、每表 ≤5000 行 ×256 列 | 同上 | 同上 | 公式不计算、无缓存值（对齐 `engine.test.cjs:116-126`）；Office/Calc 核对公式与多表引用待验 |
| PPTX | 自研最小 PPTX 模板（固定主题/母版/版式、页标题+要点、溢出记录） | 零运行时依赖 | 项目 MIT | 同上 | 中文标题/要点（XML 转义） | ≥3 页中文样例（D1），≤100 页 ×50 要点 | 同上 | 同上 | 页序/换行/可编辑文本框待 Office/Impress 实开 |
| HTML | 自研受限块结构 → UTF-8 HTML（转义、仅本地静态、禁脚本/外链） | 零运行时依赖 | 项目 MIT | 引擎样本 deterministic=true | UTF-8 中文、`<&>` 转义 | 长文按块流式输出 | 字符串分块，无整包缓存 | 同上 | 文本编辑器/浏览器读回；预览仅静态 |
| Markdown | 原文 UTF-8 写入，保留标题/列表/换行/原文 | 零运行时依赖 | 项目 MIT | 引擎样本 deterministic=true；估算 exact=true | UTF-8 原文 | 原文保留 | 字节数精确可估 | 同上 | 文本编辑器及受限预览读回一致 |

**不选第三方 Dart 写入库的总理由**：D0 要求“同一实现跑 VM 与 Android AOT、流式 ZIP、最小 OOXML 模板、可取消、有字节/单元格/解包体积/时间预算、输出可复现（样本 + 摘要）”。下列候选要么无法与当前锁文件共存，要么不满足流式/取消/预算/确定性契约，要么许可或维护状态不合格；只有 `quds_office_engine` 与 `excel_plus` 通过实际生成探针，仍因契约不匹配落选。零运行时依赖还避免 `apps/client_flutter/pubspec.lock`（archive 3.6.1，direct main）与 `apps/host/pubspec.lock`（archive 4.7.1，transitive）之间的版本协调成本。

## 2. 候选筛查（Dart，pub.dev 于 2026-12-16 拉取）

原始数据：`research/raw/pubdev/*.json`（含 `/score` 的 license tag、likes、points）、`research/raw/pubdev/search.json`（`pptx`/`powerpoint`/`docx`/`xlsx`/`ooxml`/`spreadsheet`/`excel` 等搜索结果）。候选包已用 `dart pub cache add` 下载并读取 LICENSE/README。

| 候选@版本 | 最近发布 | 许可 | likes/points | 依赖与当前锁文件相容性 | 探针/证据 | 判定 |
|---|---|---|---|---|---|---|
| archive 4.7.1 | 2026-11-13 | MIT | 909 / 150 | `path ^1.8.0`+`posix ^6.0.2`；`archive/archive.dart` 无 dart:io/dart:ffi 导入（io 工具在 `archive_io.dart`） | `probes/zip_probe`：VM+AOT 生成/回读中文 ZIP 成功 | **仅作 dev/test oracle**，不进运行时（理由见 §3.1） |
| xml 7.2.0 | 2026-12-04 | MIT | 449 / 150 | 与 host 现有传递版本一致 | 仅元数据 | 暂不需要；写 XML 用模板+转义即可 |
| crypto 3.0.7/3.0.8 | 2026-10-26 | BSD-3-Clause | 1899 / 160 | 已在 host 使用 | 仓库既有 | dev 用（样本 SHA-256） |
| quds_office_engine 1.5.1 | 2026-11-10 | MIT | **6** / 160 | 仅 `crypto ^3.0.7`，sdk `^3.12.0`（高于包 `^3.9.0` 下限） | `probes/quds_probe`：DOCX/XLSX/PPTX 三格式 VM+AOT 均生成成功 | 落选（§3.2），作为“唯一覆盖三 Office 格式的活跃纯 Dart 引擎”留档 |
| excel_plus 2.29.4 | 2026-12-04 | MIT | 81 / 160 | `web`、`xml ^7.0.1`、`archive ^4.5.1`、`csv_plus`，sdk `^3.11.4`，pub get 成功（11 包） | `probes/excel_plus_probe`：VM+AOT XLSX 生成/回读成功 | 落选（§3.3）；未来读取复杂 XLSX 可再评 |
| excel_community 2.6.2 | 2026-10-25 | MIT | 23 / 150 | `xml >=7 <8`、`archive >=4.0.9 <=5` 相容 | 仅元数据+LICENSE/README | 备选 XLSX，未跑探针；与 excel_plus 同属 excel 系 |
| excel 4.0.6 | **2024-08-20** | MIT | 1246 / 115 | 解析失败：`xml >=5 <7`、`archive ^3.6.1` | `raw/probes/resolve_excel.log`（exit 1）；`resolve_excel_alone.log` 显示它把 archive 拉回 3.6.1、xml 拉回 6.6.1 | 排除（停更 + 版本冲突） |
| spreadsheet_decoder 2.3.0 | 2024-09-09 | MIT | 120 / 140 | 解析失败：`xml ^6.5.0`、`archive ^3.6.1` | `raw/probes/resolve_spreadsheet_decoder.log`（exit 1） | 排除 |
| docx_template 0.4.0 | **2023-09-21** | Apache-2.0 | 107 / 130 | 解析失败：`xml ^6.4.2`、`archive ^3.3.0` | `raw/probes/resolve_docx_template.log`（exit 1）；README 要求 Word 内容控件模板，且明示 LibreOffice 不支持 | 排除（模板模型与 D0“最小写入”不符） |
| docx_creator 2.0.0 | 2026-11-30 | MIT（pub.dev tag `unknown`） | 13 / 140 | 解析成功但要 **28 个包**（http、web、image、pointycastle、uuid、markdown、html…） | `raw/probes/resolve_docx_creator.log`（exit 0） | 落选：依赖面大、采用度低；未跑生成探针 |
| open_xml 0.3.2 | 2026-10-25 | Apache-2.0 | 3 / 130 | `xml ^6.6.1` 与 xml 7.2.0 冲突；含 `dart_style`、`code_builder` 等 codegen 依赖 | 仅元数据+README/LICENSE | 排除 |
| rtf 0.1.0 | 2025-01-23 | BSD-3-Clause | 1 / 160 | 依赖 Flutter SDK；README 仅“create RTF file” | 缓存 README/LICENSE | 对旧 RTF 兼容无帮助（不是解析器） |
| essential_xlsx 2.0.0 | 2023-07-21 | **GPL-3.0** | 8 / 110 | — | `raw/pubdev/essential_xlsx.score.json` | **许可排除**（仓库 MIT） |
| flutter_deck_pptx_export 0.5.0 | 2026-11-18 | MIT | 0 / 160 | 依赖 Flutter、`open_xml`、`file_saver` | 仅元数据 | 不适合 VM/AOT 无界面生成 |
| office 0.0.8 | 2018-07-12 | `license:unknown` | 0 / 15 | Flutter SDK | 仅元数据 | 排除 |
| pdf 3.13.1 | 2026-09-19 | Apache-2.0 | 3057 / 160 | 纯 Dart | 仅元数据 | PDF 不在 D0 五格式，范围外 |
| syncfusion_flutter_xlsio 等 | 2026-12-08 | `license:unknown` | 406 / 150 | 依赖 `syncfusion_officecore`、Flutter | 仅元数据 | 排除 |
| 其余 `pptx`/`ooxml` 搜索结果 | — | — | — | — | `search.json` | 未发现可维护的纯 Dart PPTX 写入器；`quds_office_engine` 是唯一活跃候选 |

## 3. 关键取舍依据

### 3.1 ZIP：自研流式 ZIP 优于把 `archive` 升为运行时依赖

- 证据（`probes/zip_probe`）：`archive` 4.7.1 能正确生成带中文文件名/内容的 ZIP，缓冲与流式编码器都能被 `ZipDecoder` 完整回读（`raw/probes/zip_probe-vm.json`、`zip_probe-aot.json`）。AOT 下首次编码 5 ms、流式 3 ms、解码 0 ms，20 次暖身编码 72 ms，RSS 增量约 2.35 MB；VM 冷启动编码 588 ms、暖身 20 次 439 ms，RSS 增量约 3.11 MB。
- 但探针同时记录：同一输入下**流式编码器输出 871 B、缓冲编码器输出 807 B**（`streamedEqualsBuffered=false`，两端都合法可回读）。D0 需要“同一 IR 同一实现得到可复现字节”，必须固定编码路径并自己控制 entry 顺序、时间戳与压缩级别；自研 `zip_stream.dart` 直接给出这个保证。
- 运行时代价：`archive` 会把 `path`、`posix` 拉进依赖图（`posix` 的 `libc.dart`/`pwd.dart` 含 dart:ffi，虽未被 `archive/archive.dart` 导入，但进入锁文件与包体）；`apps/client_flutter` 目前锁 `archive 3.6.1`，升为 4.7.1 需另做锁文件与回归协调。D0 把 `archive` 留在 dev 侧做独立校验，运行时不引入它。
- 若自研 ZIP 的维护成本超过收益，退路是把 `archive` 4.7.1（MIT）升为运行时依赖并固定缓冲编码路径，同时接受上面的依赖/锁文件成本。

### 3.2 DOCX/PPTX：`quds_office_engine` 探针通过但不满足 D0 契约

- 探针（`probes/quds_probe`，日志 `raw/probes/quds_probe-{vm,aot}.log`，产物在 `probes/quds_probe/out/`）：
  - DOCX 3379 B、7 个包条目，含 `[Content_Types].xml`、`_rels/.rels`、`word/document.xml`、`word/styles.xml`、`word/numbering.xml` 等；中文标题与正文在 `word/document.xml`，标题被正确转义为 `项目汇报 &lt;Q4&gt; &amp; 风险`。
  - XLSX 2852 B、7 个条目（含 `xl/sharedStrings.xml`）；PPTX 8699 B、18 个条目（含 `ppt/theme/theme1.xml`、`ppt/slideMasters/`、`ppt/slideLayouts/`、3 页 `ppt/slides/slideN.xml`）。
  - AOT：总计 69 ms（docx 14 / xlsx 5 / pptx 16），RSS 14.1→17.5 MB（+3.40 MB）；VM（冷 JIT）：1390 ms（638/248/397），RSS +6.64 MB；同输入两次构建字节完全一致（deterministic=true）。
- 落选原因：API 只返回整包 `Uint8List`（无分块字节流、无取消令牌、无字节/解包体积预算钩子）；主题/母版/版式、图表、公式引擎、PDF 等远超 D0“最小写入”范围；仅 6 likes、单维护者、2026 新项目，且 sdk `^3.12.0` 抬高下限。它适合后续“富文档/读取既有文件”的再评估，不适合 D0 的受控最小写入。

### 3.3 XLSX：`excel_plus` 探针通过但与参考语义有两点不一致

- 探针（`probes/excel_plus_probe`，日志 `raw/probes/excel_plus_probe-{vm,aot}.log`，产物 `probes/excel_plus_probe/out/excel_plus.xlsx`）：
  - 中文表名 `汇报`、中文单元格、前导零文本 `00123`（以 shared string 形式保存，`xl/sharedStrings.xml` 第 9 项）、特殊字符 `特殊字符 <&>` 转义为 `特殊字符 &lt;&amp;&gt;`、数值 0.8 正常；库自身 `decodeBytes` 回读表名/行值一致。
  - AOT：4226 B，首次 35 ms、第二次 31 ms、回读 9 ms，RSS +4.99 MB；VM：4456/519/490 ms，RSS +4.87 MB。
- **不一致点 1（公式缓存值）**：生成 `<c r="D4" s="1"><f>SUM(C2:C3)</f><v></v></c>`，即带**空 `<v>`**；work-modes 参考 `engine.js:152` 只写 `<f>`，`engine.test.cjs:121-123` 明确禁止 `<f>…</f><v>`。D0 语义是“公式文本原样保存、不伪造缓存结果”，所以不能用 excel_plus 的默认输出直接对齐。
- **不一致点 2（字节可复现性）**：同输入连续两次 `save()` 字节不同（VM/AOT 均 `deterministic=false`），原因未深挖（推测 ZIP 时间戳/元数据）；D0 的样本摘要与去重需要可复现输出。
- 附：excel_plus 有 `encodeToStream` 流式保存、async isolate 编解码与公式计算引擎（README:243,368-373,719-741），若未来需要读取/编辑用户已有 XLSX，可作为候选再评估；届时要同时处理上述两点。

### 3.4 HTML/Markdown：不需要第三方库

- D0 明确“HTML、Markdown 采用单独声明的纯文本或受限块结构”。HTML 由受限 IR 编码（heading/paragraph/list 三种块），文本做实体转义、输出 UTF-8，预览只允许本地静态内容，因此**不需要 HTML 解析器**；Markdown 保留原文，预览模型携带 source text，因此 **D0 也不需要 Markdown 解析器**。
- `markdown@7.4.0`（BSD-3）与 `html@0.15.8`（MIT）的联合解析探针成功（`raw/probes/resolve_markdown_html.log`，8 个依赖），若 D2 之后要做 Markdown→HTML 预览或读取外部 HTML，可再引入；`flutter_markdown`（BSD-3）/ `markdown_widget`（MIT）属于 Flutter UI 渲染，不在共享引擎职责内。

## 4. 可行性探针汇总（可复跑）

探针全部位于 `docs/r3/d0/research/probes/`（独立 pubspec，不改仓库依赖），原始输出位于 `docs/r3/d0/research/raw/probes/`。

| 探针 | 内容 | VM 结果 | Windows AOT 结果 |
|---|---|---|---|
| `zip_probe` | archive 4.7.1，4 个含中文条目，缓冲+流式编码、回读、RSS | 冷启动 2143 ms；暖身 20 次编码 439 ms；RSS +3.11 MB；两种编码均可完整回读 | 总计 82 ms；编码 5 ms、流式 3 ms、解码 0 ms；暖身 20 次 72 ms；RSS +2.35 MB |
| `quds_probe` | quds_office_engine 1.5.1 生成 DOCX/XLSX/PPTX，中文、结构检查、确定性 | 1390 ms；RSS +6.64 MB；deterministic=true | 69 ms（14/5/16）；RSS +3.40 MB；deterministic=true |
| `excel_plus_probe` | excel_plus 2.29.4 写 XLSX（中文、前导零、公式）、库内回读 | 4456/519/490 ms；RSS +4.87 MB；deterministic=false | 35/31/9 ms；RSS +4.99 MB；deterministic=false |
| `resolve_excel` / `resolve_docx_template` / `resolve_spreadsheet_decoder` | 与 `archive ^4.7.1`+`xml ^7.2.0` 共存 | 全部 exit 1（version solving failed），建议改用 archive ^3.6.1、xml ^6.6.1 | — |
| `resolve_excel_alone` | 单独解析 excel 4.0.6 | exit 0，9 包，archive 3.6.1、xml 6.6.1（新版本被约束挡掉） | — |
| `resolve_docx_creator` | docx_creator 2.0.0 与 archive/xml/html/markdown 共存 | exit 0，28 包 | — |
| `resolve_markdown_html` | markdown 7.4.0 + html 0.15.8 | exit 0，8 包 | — |
| `legacy-rtf` 校验脚本 | `research/verify-legacy-rtf.mjs` | 见 `raw/legacy-rtf-check.json`，通过 | — |

说明：VM 冷启动数字包含 JIT 预热，不代表稳态；AOT 数字是同机同输入的参考量级，不是 Android 真机承诺值。所有探针只生成/解析小样本，未做压力测试。`archive` 与 `quds` 的 pub get 使用本地缓存（`--offline`），`excel_plus` 走网络；pub.dev 元数据于 2026-12-16 拉取。

## 5. 失败样本与缺口（D0 决策记录必须保留）

候选失败/落选记录（含证据）：
1. `excel@4.0.6`、`docx_template@0.4.0`、`spreadsheet_decoder@2.3.0`：与 `archive ^4.7.1`/`xml ^7.2.0` 版本求解失败（`raw/probes/resolve_*.log`），且分别停更于 2024-08、2023-09、2024-09。
2. `docx_template` 额外不适配：只能基于 Word 内容控件模板生成，README 明示 LibreOffice 不支持。
3. `essential_xlsx@2.0.0`：GPL-3.0，与 MIT 仓库不兼容。
4. `open_xml@0.3.2`：`xml ^6.6.1` 冲突 + codegen 依赖链（`dart_style`、`code_builder`、`http` 等）。
5. `docx_creator@2.0.0`：能解析但需 28 个依赖；pub.dev license tag 为 unknown（包内 LICENSE 为 MIT），采用度低。
6. `excel_plus@2.29.4`：生成成功但公式写空 `<v></v>`、两次 save 字节不一致（§3.3）。
7. `quds_office_engine@1.5.1`：生成成功但无流式/取消/预算契约，低采用度（§3.2）。
8. `rtf@0.1.0`：只创建不解析，依赖 Flutter，不能解决旧 RTF 兼容。
9. `office@0.0.8`（2018，license unknown）、`essential_xlsx`、`syncfusion_flutter_xlsio`（license unknown）直接排除。

验证缺口（本记录未覆盖，需在 decision.md 标记负责人与状态）：
1. **Android 真机/模拟器 AOT**：本记录只有 Windows AOT 代理证据；Android 上需复跑同样本并记录时间、内存、包体。
2. **Office 与 LibreOffice 互开**：D1 要求 Word/Excel/PowerPoint 与 Writer/Calc/Impress 各打开、修改再保存并比较语义（DOCX 真实列表与长段跨页、XLSX 前导零/等号文本/公式与多表引用、PPTX ≥3 页中文与可编辑文本框）。本记录未执行真实 Office/LibreOffice 打开；Lead 后续已用 Windows Microsoft Office COM 做**只读打开**检查（见 `office-com-evidence.md`；writer 扩展样件，非最终五件套逐项视觉验收），并用 Python 读回/修改再保存（`interop-report.json`）。LibreOffice 未安装、未测，仍属 D1 缺口。
3. **峰值内存与预算**：D1 的总字节、总单元格、解包体积、处理时间预算已由 Lead 的 `tool/bench.dart`、`bench-vm/aot.json` 与 samples manifest 测定并写入 `decision.md` §4；本文件的探针 RSS 只是小样本参考。
4. **大图/大表/极限 IR**：未跑 2000 段、16 表、5000 行 ×256 列、100 页、单文本 50,000 字符的极限样本；未做 XML 非法码点、ZIP 炸弹、恶意路径等 hostile 输入的系统测试。
5. **预览模型读取范围**：`packages/jingyu_documents/lib/src/preview.dart` 只从 IR 生成预览模型，不解析已有字节。若“读取预览模型”被期望覆盖已生成/经 Office 修改的文件，这是范围缺口，需要 Lead 明确 D0 边界。
6. **外部工具验证**：Lead 已用 Python `zipfile`/`openpyxl`/`python-docx`/`python-pptx` 做交叉读回与修改再保存（见 `interop-report.json`，全通过）；本记录本身仅保留 Dart/JS 侧探针证据。
7. **浏览器样例差异**：浏览器参考仍用 docx/PptxGenJS/SheetJS/JSZip/docx-preview，Dart 引擎与其 XML 结构不同属预期；如需字节级对照，只比较 IR 语义、条目清单与文本内容，不比较字节。

## 6. 给 Lead 的开放问题

1. 预览模型是否只需 IR→preview（当前实现），还是也要 bytes→preview？后者需要引入 XLSX/DOCX 读取器（候选 excel_plus 或 quds），会改变零运行时依赖结论。
2. `packages/jingyu_documents` 的 sdk 下限 `^3.9.0` 与部分候选（quds `^3.12.0`、excel_plus `^3.11.4`）不一致；若日后采用候选需抬下限并核对宿主 Flutter 版本。
3. 预算与峰值内存的验收数值由谁记录？建议 decision.md 直接引用 `tool/bench.dart` 输出与 samples manifest，本文件不替代。
4. XLSX 公式最终形态：自研写 `<f>` 不带 `<v>`（与参考一致），需在 Excel/Calc 实开时确认“未计算缓存值”表现符合预期。
5. 许可侧待办：`license-audit.md` §4 的 notices 嵌套包署名缺陷、JSZip MIT 选举、回退许可文本。
6. 旧 RTF 的“下载”目前只有 host HTTP 内容路由，client_flutter 没有 owner-files API/下载 UI（见 `rtf-compatibility.md`）；D2 是否补客户端下载入口需要排单。
7. 本文件结论基于 2026-12-16 的锁文件与 pub.dev 状态；任何依赖升级后需重跑 §2 的版本相容性探针与许可复核。
