# R3 D0 · Work Modes IR 语义与拒绝例（ir-reference）

- 记录日期：2026-12-16（Asia/Shanghai）。执行角色：`ir-reference`。
- 事实源：`docs/plugins/samples/work-modes/src/engine.js`（351 行）与其测试 `test/engine.test.cjs` 等；代码基线 `99761415b8f83a34fdbccde5973d69796b61d285`（`agent/docs-d0-e4d4eb889562`）。
- 机器可读夹具：`packages/jingyu_documents/reference/`（`ir-samples.json`、`validation-cases.json`、`preview-cases.json`、`operation-cases.json`、`zip-safety-cases.json`、`js-value-cases.json`、`extension-cases.json`、`sample-manifest.json`、`samples/`、`tools/`）。
- 配套：`selection-evidence.md`、`license-audit.md`、`rtf-compatibility.md`。
- 本文口径：**docx/xlsx/pptx 的 IR、校验、生成、回读、预览与 ZIP 安全检查全部以 `engine.js` 为准**；HTML/Markdown 是 Dart 包单独声明的扩展（旧插件拒绝），单列于 §8 并标为 Dart-only。
- 验证状态：以下结果均由本角色实际运行（见 §9）。`node_modules` 在本角色首次尝试前缺失、由 Lead 安装；本角色**未执行 `npm ci`**，只运行了测试与夹具校验。

## 0. 结论速览

1. 旧插件 `validateDocumentIr` **只接受** `docx` / `xlsx` / `pptx`（`kind` 白名单，`engine.js:107`）；`kind: "html" | "markdown"` → `RangeError('文档类型不受支持')`。Dart 包在同一入口额外接受 `html` / `markdown`，属 Dart-only 扩展，不能写成 `engine.js` 语义。
2. 校验**不做规范化**：`validateDocumentIr(ir)` 校验通过后返回同一个输入对象引用（不克隆、不补默认值、不删未知键）；默认值（DOCX 缺省 `style: "body"`）、跳过空单元格、`!ref` 计算等发生在生成/读取/预览阶段。Dart `validateDocumentIr` 返回强类型 IR，`toJson()` 会补出默认值并丢弃未知键——这是 Dart 设计选择，测试不要在 Dart 侧期望“原样返回”。
3. 文本上限 50000 是 **UTF-16 code unit**（JS `String.length` 与 Dart `String.length` 同为 UTF-16）；`😀` 记 2。空白判定按 **JS `trim()`** 集合（含 U+FEFF、NBSP、各类 Zs；**不含 U+0085**）；Dart 已用 `_jsBlank` 镜像（`validation.dart:9-14`）。
4. 校验只拒绝 C0 控制字符 `[\u0000-\u0008\u000B\u000C\u000E-\u001F]`；**允许** `\t\n\r`、DEL、C1（U+007F..U+009F）、U+FFFE/U+FFFF 与孤立代理项。Dart 决策：校验保持该正则；XML/HTML 无法表示的值由 **writer 抛 `DocumentWriteException`**（受控失败）；Markdown 校验器另行显式拒绝孤立代理项（`utf8.encode` 会静默替换为 U+FFFD）。
5. XLSX 写入：文本是**内联字符串**（`<c t="str"><v>…</v></c>`，无 sharedStrings）；公式只写 `<f>…</f>`、**不写缓存 `<v>`**；公式文本不透明（不校验语法、不去掉/添加前导 `=`）；`null`/`""`/`undefined` 单元格跳过；`!ref` 恒从 A1 起、末行=`rows.length-1`、末列=最后一个非空单元格列。**SheetJS 0.20.3 会额外给公式单元格加 `t="e"`**——这是库怪癖，Dart 不镜像（Lead 决定）。
6. Excel 单元格文本实际上限 32767：IR 校验允许到 50000，但 JS 的 SheetJS writer 在 **32768** 抛原始 `Error: Text length must not exceed 32767 characters`（未包装）。Dart 决策：校验保持 50000；writer 对 >32767 抛受控 `DocumentWriteException`。该 32768..50000 区间只能经校验或读取路径出现，不能经 JS 生成出现。
7. 生成字节可复现性：**只有 XLSX 是字节确定性的**；DOCX 与 PPTX 在 `docProps/core.xml` 写入当前 UTC 时间（`dcterms:created/modified`），隔 ≥1.1s 重新生成时仅该部件不同，其余部件逐字节一致。Dart 以固定元数据实现“同 IR 同字节”是有意改进。因此 `samples/*.docx|pptx` 的 sha256 只标识本目录存盘文件，**不能**作为 Dart 输出的字节目标；语义断言见 `sample-manifest.json` 的 `checks` / `writeCheck`（忽略 `docProps/core.xml`）。
8. `buildWorkbookPreviewModel` 在 `engine.js` 里**只支持 xlsx**，先 `validateDocumentIr` 再要求 `kind === "xlsx"`；预览模型保留 `""`、`null`、`undefined` 的区别。Dart `buildPreviewModel` 覆盖五格式、把空单元格统一为 `""`，docx/pptx/html/markdown 的预览形状是 Dart-only 新声明（xlsx 形状对齐参考）。
9. `updateWorkbookCell` / `patchDocxTemplate` **不在 D0 包的四个职责**（校验/估算/流式写/预览）内，本文与夹具仅作为 D1/D2 输入记录。参考行为有三个坑：`updateWorkbookCell(..., null|undefined)` 在校验通过后读 `value.formula` 抛**原始 TypeError**；`""` 写成**显式空字符串单元格**；`patchDocxTemplate` 对**任意安全 ZIP**都接受（传 XLSX 也成功），不校验 DOCX 部件。
10. 死代码：`finiteInteger()`（`engine.js:30-35`）从未被调用；`必须在1至N之间` 系列消息不可达。枚举类错误（`schemaVersion`、`kind`、DOCX `style`）用 `RangeError`，不是 `TypeError`。

## 1. 复验命令与结果

```powershell
# 1) 旧插件测试（依赖已由 Lead 安装；本角色未跑 npm ci）
cd docs/plugins/samples/work-modes
node --test test/engine.test.cjs test/config.test.cjs test/modes.test.cjs   # 14/14 pass
npm test                                                                   # 20/20 pass, 0 fail (160.9s, 含 Playwright/Chromium)

# 2) 全部 JS 夹具逐条对 engine.js 重放（Node v22.19.0；约 1 分钟，含 ZIP 炸弹合成）
cd <repo>
node packages/jingyu_documents/reference/tools/verify_fixtures.mjs all
# => fixtures verified against engine.js: 434/434 checks passed, 0 failed

# 3) Dart-only 的 HTML/Markdown 扩展夹具（Dart SDK 3.14.0）
dart packages/jingyu_documents/reference/tools/verify_extensions.dart
# => extension fixtures verified against Dart validation.dart: 80/80 checks passed, 0 failed
```

另：本角色用一次性探针把 `validation-cases.json` 的 226 条同时喂给当前 Dart `validateDocumentIr`（类别+消息逐条对比）：**224/226 一致**；唯二差异是 `kind-html-old-engine` / `kind-markdown-old-engine`——engine.js 拒绝、Dart 按五格式扩展接受 html/markdown，属预期差异（探针未提交）。其余 Office 接受/拒绝（含 U+0085、U+FEFF、代理对长度、边界与优先级）均与参考一致。

依赖版本（`work-modes/package.json` 锁定）：`docx 9.16.2`、`pptxgenjs 4.0.1`、`jszip 3.10.1`、`xlsx 0.20.3`（SheetJS CE，CDN tgz）、`docx-preview 0.4.1`、`playwright 1.65.2`、`esbuild 0.28.2`。

夹具规模与校验数（全部通过）：

| 文件 | 内容 | 条目 | 说明 |
|---|---|---|---|
| `ir-samples.json` | 已接受的 minimal/full/edge IR | 11 | docx 3 / xlsx 6 / pptx 2；含 `$repeat` 哨兵 |
| `validation-cases.json` | `validateDocumentIr` 逐条接受/拒绝 | 226（56 接受、170 拒绝） | 覆盖每条 throw 路径、字段、边界与优先级 |
| `preview-cases.json` | `buildWorkbookPreviewModel` | 17（6 接受、11 拒绝） | 输出、克隆语义、xlsx-only 限制 |
| `operation-cases.json` | `generateOfficeDocument` / `readWorkbook` / `updateWorkbookCell` / `patchDocxTemplate` | 105（32 接受、73 拒绝） | 字节输入用声明式 recipe |
| `zip-safety-cases.json` | `assertSafeZipPackage` 与字节上限 | 36（7 接受、29 拒绝） | 条目数/路径/重复/单条/总量/压缩比/顺序 |
| `js-value-cases.json` | JSON 无法表达的 JS 值（`undefined`/`NaN`/`±Infinity`/稀疏数组/显式 `undefined` 键/boxed/`Buffer`/`ArrayBuffer`/原型键） | 28 | `expression` 由校验脚本求值；Dart 测试自行构造等价条件 |
| `sample-manifest.json` + `samples/` | engine.js 生成的黄金样件与语义断言 | 11 个文件 | docx 3 / xlsx 6 / pptx 2；sha256、`expectedReadBack`、`checks`、`writeCheck` |
| `extension-cases.json` | Dart-only HTML/Markdown | 16 samples + 64 cases（80 检查） | 见 §8；**不**喂给 engine.js |
| `tools/verify_fixtures.mjs` | 夹具重放器（含 ZIP/SheetJS recipe 解释器） | — | 只读，不写仓库 |
| `tools/verify_extensions.dart` | HTML/Markdown 夹具对 `validation.dart` 校验 | — | 直接 import 源文件 |

`$repeat` 哨兵（避免 50000 字面量膨胀）：`{"$repeat":{"text":"x","count":50001,"prefix":"","suffix":""}}` → `prefix + text.repeat(count) + suffix`；`$repeatList` → `item` 深拷贝 `count` 次。Dart 测试若直接 `jsonDecode` 读夹具，需要 ~10 行同样的展开函数（见 `tools/verify_extensions.dart` 的 `_expand`）；`$repeat` 仅用于超长/重复输入，其余输入均为可直接喂给 `validateDocumentIr` 的纯 IR。`js-value-cases.json` 只给 JS 校验脚本用，Dart 测试按 `notes` 直接构造（如 `double.nan`、`Uint8List`）。

## 2. 五格式 IR 边界

| 格式 | IR 形状（JSON 键） | engine.js | Dart D0 |
|---|---|---|---|
| DOCX | `{schemaVersion:1, kind:"docx", title, paragraphs:[{text, style?}]}` | 接受 | 接受；`toJson()` 补 `style:"body"` |
| XLSX | `{schemaVersion:1, kind:"xlsx", sheets:[{name, rows:[[cell…]]}]}`；cell = string / finite number / `{formula}` / `""` / `null` | 接受 | 接受；空单元格归一为 `XlsxEmptyCell`，`toJson()` 输出 `""` |
| PPTX | `{schemaVersion:1, kind:"pptx", slides:[{title, bullets:[string…]}]}` | 接受 | 接受 |
| HTML | Dart-only：`{schemaVersion:1, kind:"html", title, blocks:[heading|paragraph|list]}` | **拒绝** `RangeError('文档类型不受支持')` | 接受（§8） |
| Markdown | Dart-only：`{schemaVersion:1, kind:"markdown", text}` | **拒绝** `RangeError('文档类型不受支持')` | 接受（§8） |

顶层检查（顺序固定）：`!ir || typeof ir !== "object" || Array.isArray(ir)` → `TypeError('文档IR必须是对象')`（`null`、数组、字符串、数字、布尔都落到这里；`undefined` 同，见 JS-only 夹具）→ `ir.schemaVersion !== 1` → `RangeError('文档IR版本不受支持')`（缺失、`2`、`"1"`、`true` 都拒绝；数值 `1.0` 等价于 `1` 通过）→ `kind` 白名单 → `RangeError('文档类型不受支持')`（大小写敏感；缺失/非字符串同）。未知顶层/对象键：JS **接受且保留**，生成/预览忽略；Dart 丢弃。

## 3. 校验语义

### 3.1 `text(value, field, {allowEmpty})`（`engine.js:19-28`）

顺序：**类型/非空（仅 `allowEmpty:false` 用 trim 判空）→ 长度 > 50000 → C0 控制字符正则**。长度先于控制字符，故 50001 个 `x` 再拼一个 `\u0001` 报“内容过长”。

| 字段（field） | allowEmpty | 非空/类型消息 | 超长（RangeError） | 控制字符（TypeError） | 调用点 |
|---|---|---|---|---|---|
| `DOCX标题` | false | `DOCX标题必须是非空字符串` | `DOCX标题内容过长` | `DOCX标题包含不支持的XML控制字符` | validateDocx；generate |
| `DOCX段落` | true | `DOCX段落必须是字符串` | `DOCX段落内容过长` | `DOCX段落包含不支持的XML控制字符` | validateDocx |
| `工作表名称` | false | `工作表名称必须是非空字符串` | `工作表名称内容过长` | `工作表名称包含不支持的XML控制字符` | validateXlsx；updateWorkbookCell 先调一次 text，再经 validateXlsx |
| `单元格文本` | true | `单元格文本必须是字符串`（validate 路径不可达：只对已确认 string 调用） | `单元格文本内容过长` | `单元格文本包含不支持的XML控制字符` | validateXlsx；updateWorkbookCell 经 validateXlsx |
| `单元格公式` | false | `单元格公式必须是非空字符串` | `单元格公式内容过长` | `单元格公式包含不支持的XML控制字符` | validateFormula |
| `幻灯片标题` | false | `幻灯片标题必须是非空字符串` | `幻灯片标题内容过长` | `幻灯片标题包含不支持的XML控制字符` | validatePptx |
| `幻灯片要点` | true | `幻灯片要点必须是字符串` | `幻灯片要点内容过长` | `幻灯片要点包含不支持的XML控制字符` | validatePptx |
| `模板补丁${key}` | true | `模板补丁${key}必须是字符串` | `模板补丁${key}内容过长` | `模板补丁${key}包含不支持的XML控制字符` | patchDocxTemplate（D1/D2 参考） |
| `HTML标题` / `HTML标题文本` / `HTML段落文本` / `HTML列表项` | 标题 false，其余 true | Dart-only；见 §8 | `…内容过长` | `…包含不支持的XML控制字符` | Dart 扩展 |
| `Markdown原文` | —（独立规则） | `Markdown原文必须是字符串` | `Markdown原文内容过长`（>2,000,000 units） | `Markdown原文包含不支持的控制字符` | Dart 扩展 |

- **JS trim 空白集合**（决定非空判定）：`U+0009–U+000D`、`U+0020`、`U+00A0`、`U+1680`、`U+2000–U+200A`、`U+2028`、`U+2029`、`U+202F`、`U+205F`、`U+3000`、`U+FEFF`；**不含** `U+0085`、`U+200B`、`U+180E`。因此：`"\uFEFF"` 作为标题 → 空错误；`"\u0085"` 作为标题/表名/公式/幻灯片标题 → **被 engine.js 接受**（`docx-title-u0085` 等夹具）。Dart 原先 `String.trim()` 会 trim U+0085，Lead 已改为 `_jsBlank` 并加测试。空判定只在 `allowEmpty:false` 字段生效；`"\u0001"` 单独不是空白，会走控制字符错误；单独的 `\u000B`/`\u000C`/`\u0009` 是空白 → 报“必须是非空字符串”（空白检查先于控制字符）。
- **长度**：`value.length` = UTF-16 code unit。`'x'.repeat(50000)` 通过、`50001` 拒绝；`'😀'.repeat(25000)`（50000 units）通过、`25001`（50002）拒绝；工作表名 31 上限同规则（`'😀'*15 + 'a'` = 31 通过；`'😀'*16` = 32 拒绝）。Dart 用 `String.length` 即一致；不要用 runes/code points/UTF-8 字节数。
- **控制字符正则**：`/[\u0000-\u0008\u000B\u000C\u000E-\u001F]/u`。允许：`\t`(09)、`\n`(0A)、`\r`(0D)、DEL(7F)、C1(80–9F)、U+FFFE/U+FFFF、孤立代理项。Dart 校验保持该正则；XML/HTML 写不出/不合法的值（C1 在 XML 1.0 实际合法但不受欢迎；U+FFFE/U+FFFF 与孤立代理项不合法）由 writer 抛 `DocumentWriteException`（Lead 决定，见 §8）。

### 3.2 DOCX（`validateDocx`，`engine.js:37-49`）

- `title`：`text(..., allowEmpty:false)`；空白/非字符串 → 非空错误；原文（含首尾空格）不裁剪。
- `paragraphs`：必须数组且长度 ≤ 2000（**空数组允许**）；否则 `RangeError('DOCX段落必须是至多2000项的数组')`。长度先于元素检查（`new Array(2001)` 直接报数量）。
- 每个 paragraph：`!paragraph || typeof paragraph !== 'object'` → `TypeError('DOCX段落格式无效')`（`null`、字符串、数字、`true`、`0`、`""` 都算；**数组**与对象一样过此关，随后因 `text` 为 `undefined` 报 `DOCX段落必须是字符串`）。`text`：`text(..., 'DOCX段落')`，空串/空白串允许。`style`：`paragraph.style ?? 'body'`，仅 `body|heading1|bullet`；`null`/缺失 → `body`；`""`、`"Body"`、数字、数组、对象 → `RangeError('DOCX段落样式不受支持')`。按 paragraph 顺序：对象检查 → text → style；未知字段忽略。
- 接受例：`docx-paragraphs-2000-max`、`docx-paragraphs-default-style`、`docx-paragraphs-empty-text`、`docx-title-allowed-controls`；拒绝例见 §3.5 表。

### 3.3 XLSX（`validateXlsx` / `validateFormula`，`engine.js:51-87`）

- `sheets`：必须数组且长度 1..16，否则 `RangeError('XLSX必须包含1至16个工作表')`；空数组合并同消息。
- 每 sheet：`!sheet || typeof sheet !== 'object'` → `TypeError('工作表格式无效')`（`null`、字符串、数字、`true`、`""`；数组是对象，随后因 `name` 缺失报名称错误）。
- `name`：`text(..., allowEmpty:false)`；随后 `name.length > 31 || /[\\/*?:[\]]/u.test(name) || names.has(name)` → `RangeError('工作表名称重复、过长或包含保留字符')`（三条同一消息；顺序在 text 的长度/控制检查之后，所以 50001 字符名先报 `工作表名称内容过长`）。**重复判定精确/大小写敏感**（`S` 与 `s` 可共存；`S` 与 `S ` 可共存）；不 trim、不 Unicode 归一。允许空格、撇号、`& < > "`（写入时转义）；保留字符仅 `\ / * ? : [ ]`。31 是 UTF-16 units。
- `rows`：必须数组且长度 ≤ 5000（空允许），否则 `RangeError('工作表行数超出限制')`。**行元素**：`!Array.isArray(row) || row.length > 256` → `RangeError('工作表列数超出限制')`（注意：`rows: [null]`、`rows: ["x"]`、稀疏行洞都报“列数”而非“行格式”）；257 列同消息。空行 `[]` 允许。
- 单元格（按行优先顺序）：
  - `""`、`null`、`undefined`：跳过（允许；`undefined` 仅 JS-only 夹具）。
  - string（含仅空白）：`text(cell, '单元格文本')` → 空允许；长度 >50000 → `单元格文本内容过长`；控制字符 → `单元格文本包含不支持的XML控制字符`。
  - number：`Number.isFinite`；`NaN`、`±Infinity` → `TypeError('单元格数字必须有限')`（JS-only 夹具）；其余任何有限数（整数/小数/负数/`-0`/`1e308`/次正规/`>2^53`）接受，不取整。
  - 其他 → `validateFormula(value)`：必须**非 null、非数组对象、`Object.keys` 恰为 1 个键且 `typeof value.formula === "string"`**；否则 `TypeError('单元格只支持文本、有限数字或{formula}对象')`。因此 `true/false`、`[]`、`{}`、`{html:…}`、`{formula:5}`、`{formula:null}`、`{formula:"x",cached:1}` 都报此消息；`Object.keys` 计入显式 `undefined` 值键（`{formula:"x", extra:undefined}` 拒绝，JS-only），忽略 Symbol 键（接受，JS-only）。通过形状后 `text(value.formula, '单元格公式', {allowEmpty:false})`：空白（`""`/空格/`\t`/NBSP/`\uFEFF`）→ `单元格公式必须是非空字符串`；`\u0085` 单独 → 非空白 → 通过（`xlsx-formula-u0085-only`）；>50000 → `单元格公式内容过长`；控制字符 → `单元格公式包含不支持的XML控制字符`。**公式不校验 Excel 语法**，前导 `=` 原样保留。
- 生成语义见 §4.2。

### 3.4 PPTX（`validatePptx`，`engine.js:89-102`）

- `slides`：必须数组且长度 ≥1，否则 `RangeError('PPTX至少一张幻灯片')`（`undefined`、`null`、字符串、对象、`[]` 同消息）；长度 >100 → `RangeError('PPTX幻灯片数量超出限制')`（先查数量，101 个坏 slide 仍报数量）。
- 每 slide：`!slide || typeof slide !== 'object'` → `TypeError('幻灯片格式无效')`；`title`：`text(..., allowEmpty:false)`；`bullets`：必须数组且长度 ≤50，否则 `RangeError('幻灯片要点数量超出限制')`（缺失/null/非数组/51 项同消息；空数组允许；长度检查先于元素）。bullets 元素：`text(bullet, '幻灯片要点')`，`allowEmpty:true`（`""`、空白、仅 `\t\n\r` 允许）；非字符串 → `幻灯片要点必须是字符串`。按 slide 顺序：对象 → title → bullets 数量 → 元素；`title` 错误先于 bullets 数量错误。

### 3.5 拒绝例（消息 → 条件 → 夹具 ID）

所有 35 条 `validateDocumentIr` 消息均有夹具；下表每类给代表 ID（完整清单见 `validation-cases.json`）。

| 消息（错误类） | 触发条件 | 代表夹具 ID |
|---|---|---|
| `文档IR必须是对象`（T） | `null`/数组/字符串/数字/布尔/`undefined` | `top-null`、`top-array`、`top-string` |
| `文档IR版本不受支持`（R） | `schemaVersion !== 1`（缺失/2/`"1"`/`true`） | `schemaVersion-missing`、`schemaVersion-2` |
| `文档类型不受支持`（R） | `kind` 非 `docx/xlsx/pptx`（含 html/markdown、大小写、缺失） | `kind-pdf`、`kind-html-old-engine` |
| `DOCX标题必须是非空字符串`（T） | 缺失/null/数字/布尔/对象/`""`/空白/`FEFF`/`NBSP`/`\u000B`（空白） | `docx-title-empty`、`docx-title-vt-only` |
| `DOCX标题内容过长`（R） | 50001 units；或 `😀`×25001；长度先于控制字符 | `docx-title-50001-code-units`、`docx-title-length-before-control` |
| `DOCX标题包含不支持的XML控制字符`（T） | 含 C0（00–08,0B,0C,0E–1F）；单独 `\u0001` 也命中 | `docx-title-control-nul`、`docx-title-control-u0001-only` |
| `DOCX段落必须是至多2000项的数组`（R） | `paragraphs` 缺失/非数组/>2000（长度先于元素） | `docx-paragraphs-missing`、`docx-paragraphs-2001` |
| `DOCX段落格式无效`（T） | 元素为 `null`/字符串/数字/`true`/`0`/`""`；稀疏洞 | `docx-paragraph-null`、`docx-paragraph-empty-string` |
| `DOCX段落必须是字符串`（T） | 元素为数组/`{}`/`text` 非字符串/缺失 | `docx-paragraph-empty-object`、`docx-paragraph-text-number` |
| `DOCX段落内容过长`（R） | paragraph text >50000 units | `docx-paragraph-text-50001` |
| `DOCX段落包含不支持的XML控制字符`（T） | paragraph text 含 C0 | `docx-paragraph-text-control` |
| `DOCX段落样式不受支持`（R） | style 不在 `body|heading1|bullet`（`""`/`Body`/数字/数组/对象） | `docx-paragraph-style-heading2`、`docx-paragraph-style-empty` |
| `XLSX必须包含1至16个工作表`（R） | `sheets` 缺失/非数组/空/17 个 | `xlsx-sheets-empty`、`xlsx-sheets-17` |
| `工作表格式无效`（T） | sheet 为 `null`/字符串/数字/`true`/`""`；稀疏洞 | `xlsx-sheet-null`、`xlsx-sheet-empty-string` |
| `工作表名称必须是非空字符串`（T） | 缺失/null/数字/`""`/空白/NBSP；`{}`/`[]` | `xlsx-sheet-name-empty`、`xlsx-sheet-empty-object` |
| `工作表名称重复、过长或包含保留字符`（R） | >31 units（含 `😀`×16）、任一 `\ / * ? : [ ]`、精确重复 | `xlsx-sheet-name-32-ascii`、`xlsx-sheet-name-duplicate-exact`、`xlsx-sheet-name-reserved-slash` |
| `工作表名称内容过长`（R） | 名称 >50000 units（先于 31 字符规则） | `xlsx-sheet-name-50001` |
| `工作表名称包含不支持的XML控制字符`（T） | 名称含 C0 | `xlsx-sheet-name-control` |
| `工作表行数超出限制`（R） | `rows` 缺失/非数组/>5000 | `xlsx-sheet-rows-missing`、`xlsx-sheet-rows-5001` |
| `工作表列数超出限制`（R） | 行非数组（含 null/字符串/`{}`）或 >256 列 | `xlsx-sheet-row-null`、`xlsx-sheet-row-257` |
| `单元格文本内容过长`（R） | 文本 >50000 units | `xlsx-cell-text-50001` |
| `单元格文本包含不支持的XML控制字符`（T） | 文本含 C0 | `xlsx-cell-text-control-nul` |
| `单元格只支持文本、有限数字或{formula}对象`（T） | 布尔/数组/`{}`/键数≠1/`formula` 非字符串/显式 `undefined` 键 | `xlsx-cell-true`、`xlsx-cell-formula-extra-key`、`xlsx-cell-empty-object` |
| `单元格数字必须有限`（T） | `NaN`/`Infinity`/`-Infinity`（JS-only） | `js-value-cases.json` → `validate-xlsx-cell-nan` |
| `单元格公式必须是非空字符串`（T） | `formula` 为 `""`/空白/`\t`/NBSP | `xlsx-cell-formula-empty`、`xlsx-cell-formula-tab-only` |
| `单元格公式内容过长`（R） | formula >50000 units（先于控制字符） | `xlsx-cell-formula-50001` |
| `单元格公式包含不支持的XML控制字符`（T） | formula 含 C0 | `xlsx-cell-formula-control` |
| `PPTX至少一张幻灯片`（R） | `slides` 缺失/非数组/空 | `pptx-slides-empty`、`pptx-slides-missing` |
| `PPTX幻灯片数量超出限制`（R） | `slides` >100（长度先于元素） | `pptx-slides-101` |
| `幻灯片格式无效`（T） | slide 为 `null`/字符串/数字/`false` | `pptx-slide-null`、`pptx-slide-false` |
| `幻灯片标题必须是非空字符串`（T） | 缺失/null/数字/`""`/空白/NBSP；`{}`/`[]` | `pptx-title-empty`、`pptx-slide-array` |
| `幻灯片标题内容过长`（R） | >50000 units | `pptx-title-50001` |
| `幻灯片标题包含不支持的XML控制字符`（T） | 含 C0 | `pptx-title-control` |
| `幻灯片要点数量超出限制`（R） | bullets 缺失/非数组/>50 | `pptx-bullets-missing`、`pptx-bullets-51` |
| `幻灯片要点必须是字符串`（T） | 要点为 null/数字/布尔/对象/数组 | `pptx-bullet-null`、`pptx-bullet-array` |
| `幻灯片要点内容过长`（R） | >50000 units | `pptx-bullet-50001` |
| `幻灯片要点包含不支持的XML控制字符`（T） | 含 C0 | `pptx-bullet-control` |

（T=TypeError→Dart `DocumentErrorCategory.type`；R=RangeError→`.range`。`validateDocumentIr` 的**所有** throw 路径见 `validation-cases.json`；`finiteInteger` 不可达。）

### 3.6 检查顺序与优先级（夹具已固定）

- 顶层：对象 → `schemaVersion` → `kind` → 各格式字段（`order-version-before-kind-before-fields`、`order-kind-before-fields`）。
- DOCX：title → paragraphs 数组/数量 → 每段 对象 → text → style（`docx-order-paragraph-count-before-elements`、`docx-order-paragraph-body-before-style`）。
- XLSX：sheets 数量 → 每表 name（text → 31/保留/重复）→ rows 数量 → 每行列数 → 每格（行优先）；第一张表的错误先于第二张表的重复名（`xlsx-order-first-sheet-error-before-second-duplicate`、`xlsx-order-column-before-cell`、`xlsx-order-row1-error-before-row2`）。
- PPTX：slides 数量上下限 → 每页 对象 → title → bullets 数量 → 元素（`pptx-order-slide-count-before-slide`、`pptx-order-title-before-bullets-count`）。

## 4. 规范化、生成与回读语义

### 4.1 DOCX（`createDocx`，`engine.js:118-138`）

- 标题：`Paragraph({heading: HeadingLevel.TITLE, children:[TextRun({text: title, bold:true})]})` → `word/document.xml` 中 `<w:pStyle w:val="Title"/>` + 加粗 run；正文段：
  - `heading1` → `<w:pStyle w:val="Heading1"/>`；
  - `body`（含缺省/null）→ 无 `pStyle` 的普通段；
  - `bullet` → `<w:pStyle w:val="ListParagraph"/>` + `<w:numPr><w:ilvl w:val="0"/><w:numId w:val="1"/></w:numPr>`。
- 文本由 docx 库做 XML 转义（`<`→`&lt;`、`&`→`&amp;` 等）；IR 文本不改写、不裁剪、不归一（NFC 等不做）。
- 元数据：`docProps/core.xml` 的 `dc:title` = IR title、`dc:creator` = `Jingyu Work Modes Mini Engine`、`dc:description` = `Generated locally from the versioned Work Modes IR.`、`cp:lastModifiedBy` = `Un-named`、`cp:revision` = 1、`dcterms:created/modified` = 当前 UTC 时间（**导致 DOCX 字节不确定**）。
- 页面：A4 纵向 `pgSz 11906×16838 twips`、边距 1440、页眉/页脚 708；`word/numbering.xml` **即使零 bullet 也生成**；共 17 个文件条目、无目录条目。`styles.xml` 定义 Title/Heading1/ListParagraph 等；theme/footnotes/endnotes/settings/fontTable 由库生成，非 IR 契约。
- 样件：`samples/docx/{full,minimal,template}.docx`；断言见 `sample-manifest.json`（标题/三种样式/转义/元数据/17 条目/零段落时无 Heading1/ListParagraph、仍含 numbering；模板占位符逐段）。

### 4.2 XLSX（`sheetFromRows` / `workbookFromIr` / `workbookBytes`，`engine.js:140-177`）

- 字符串：SheetJS 以**内联字符串**写 `<c r="A1" t="str"><v>text</v></c>`；**没有 `xl/sharedStrings.xml`**；首尾/纯空白文本加 `xml:space="preserve"`。文本保持原值（`"001"`、`"=1+1"` 仍是字符串）。
- 数字：`<c r="C2"><v>0.8</v></c>`（默认 `t="n"` 省略）；JS 数字格式化（`1e+308`、`-3.5`、`0.1`）。
- 公式：输入 `{formula: "SUM(A1:B1)"}` → `<f>SUM(A1:B1)</f>`，**无 `<v>`**（不伪造、不计算缓存结果）；`"=SUM(A1:B1)"` 原样进 `<f>`；`<`、`&`、`"` 在 `<f>` 内 XML 转义。SheetJS CE 0.20.3 额外写 `t="e"`（`<c r="A2" t="e"><f>…</f></c>`）——**库怪癖，不是 IR 契约**；Dart 写标准公式单元格（无 `t="e"`、无缓存 `<v>`）。
- 空单元格：`""`/`null`/`undefined` 不写出。`!ref` = `A1 : (rows.length-1, 最后一个非空单元格列)`；无任何非空单元格时（含 `rows: []`）→ `A1`。**末尾空行仍推进末行**（`rows: [[], []]` → `A1:A2`）；**前导空列不裁剪**（始终从 A1 起）。示例：`samples/xlsx/edge-ref.xlsx`（`[["","a",""], [], ["b"], ["","c"]]` → `A1:B4`）；`edge-cells.xlsx`（末尾 `[]` → `A1:G3`）。
- 工作表：`workbook.xml` 的 `<sheet name="…" sheetId="N" r:id="rIdN"/>` 按 IR 顺序，名称 XML 转义（`&`、`<`、`>`、`'` 等）；每个 sheet 一个 `xl/worksheets/sheetN.xml`；共 10 个文件条目、无目录。
- 元数据：`docProps/core.xml` 为空 `<cp:coreProperties …/>`（无标题/作者/时间）→ **XLSX 字节确定**。
- 写后回读（`readWorkbook`）：`samples/xlsx/full.xlsx` 回读等于 IR；`edge-cells`：公式→`{formula}`、被跳过的 `null`/`""` 与缺口→`""`、末尾空行补 7 个 `""`；`edge-ref` 行 2/补列补 `""`；`minimal.xlsx`（`rows: []`）回读为 **`[[""]]`**（`!ref A1` 填充），空表不会读回 `[]`；这些是 `expectedReadBack` / 夹具 `expectedOutput` 的固定预期。
- 32767 限制：IR 校验允许 50000；JS 生成 32768..50000 个字符的单元格 → 原始 `Error: Text length must not exceed 32767 characters`（`libraryDependent`；32767 成功）。故 50000 文本边界只能在校验/读取路径测试。Dart 写入器 >32767 → `DocumentWriteException`（Lead 决定），校验仍 50000。

### 4.3 PPTX（`createPptx`，`engine.js:272-307`）

- 布局：`LAYOUT_WIDE` → `p:sldSz cx="12192000" cy="6858000"`（13.333in × 7.5in，16:9）、`notesSz 6858000×12192000`；`presentation.xml` 含 `sldMasterId 2147483648 rId1`、每页 `sldId` 256/257…、notesMaster rId4。
- 每页：背景 `F7F8FA`；标题文本框 `off (594360,502920) ext (10972800,640080)` = 0.65in/0.55in、12in×0.7in，28pt 加粗、色 `18212F`、`anchor="ctr"`、`normAutofit`（fit shrink）、`buNone`；要点用**一个**文本框 `off (777240,1508760) ext (10515600,4389120)` = 0.85in/1.65in、11.5in×4.8in，20pt、色 `2E3A48`、项目符号 `•`（`<a:buChar char="&#x2022;"/>`）、缩进 `marL=228600 indent=-228600`（18pt）、段后 12pt（`spcAft 1200`）、`normAutofit`；每个 bullet 一段。**bullets 为空时不加该文本框**（`pptx-minimal` 只有标题形状，`name="Text 0"`，无 `name="Text 1"`、无 `buChar`、无 `sz="2000"`）。
- 元数据：`dc:title` = `slides[0].title`；`dc:subject` = `Generated locally from the versioned Work Modes IR`；`dc:creator`/`cp:lastModifiedBy` = `Jingyu Work Modes Mini Engine`；`cp:revision`=1；`dcterms:created/modified` 当前 UTC（秒级；**PPTX 字节不确定**，与 DOCX 同）。`app.xml`：`Application=Microsoft Office PowerPoint`、`PresentationFormat=On-screen Show (16:9)`、`Slides`/`Notes` 数量、`Company=Jingyu`。
- 每页生成一张空 notes slide（`ppt/notesSlides/notesSlideN.xml`）；另有 slideMasters/slideLayouts、theme（含字体 `Aptos Display`/`Aptos`）、空目录条目等 pptxgenjs 细节。这些**不是** IR 契约，Dart 写最小自研包即可，不要求镜像。
- **语言观察（重要）**：代码设置 `presentation.lang = 'zh-CN'`、`theme.lang = 'zh-CN'`，但 pptxgenjs 4.0.1 实际输出里文本 run 是 `lang="en-US"`，**整个包不含 `"zh-CN"` 字符串**（`sample-manifest.json` 对 `pptx-full` 断言 `ANY('zh-CN')` 不存在、`slide1.xml` 含 `lang="en-US"`）。这是“配置意图 ≠ 字节输出”的参考事实；Dart writer 是否输出 `zh-CN` 待定（见 §8）。
- 转义：标题/要点做 XML 转义，IR 不改写。

### 4.4 `readWorkbook`（`engine.js:212-243`）

顺序：`bytes instanceof Uint8Array && 0 < length <= 16MiB`（`RangeError('XLSX字节为空或超出16MiB限制')`，`ArrayBuffer` 不接受；Node `Buffer` 是 `Uint8Array` 子类 → 接受）→ `assertSafeZipPackage`（§6）→ `XLSX.read(bytes,{cellFormula:true,cellText:false,cellDates:false})` → `1..16` 表（`RangeError('工作表数量超出限制')`，0 或 17 张都命中）→ 每表：
- `!ref`（缺失则 A1）解码；`e.r >= 5000 || e.c >= 256` → `RangeError('工作表尺寸超出限制')`（只查 end；`A1:IV1`/`A1:A5000` 通过，`IW1`/`A5001` 拒绝；`range.s` 不校验）。
- 行/列循环从 `range.s` 到 `range.e`；输出行**从范围起点开始**（`B2:C3` 读回 2×2 `[["x",""],["",5]]`，不补 A1 前导）；缺口补 `""`。
- `cellModel(cell)`：falsy（undefined）→ `""`；`cell.f !== undefined` → `{formula: cell.f}`（**缓存 `v` 丢弃**，即使 `<f>1+1</f><v>2</v>` 也只得 `{formula:"1+1"}`）；`typeof v === "string" | "number"` → `v`；`v` 为 `undefined`/`null` → `""`；否则 `RangeError('工作表包含不受支持的单元格类型')`。
- 最终 `validateDocumentIr(result)`：可因**表名 >31/保留字符/精确重复**、单元格文本/公式 >50000、控制字符等在这里拒绝（`read-crafted-long-sheet-name`、`read-crafted-duplicate-sheet-names`、`read-crafted-long-cell-string`、`read-crafted-control-cell-string`）。SheetJS 读取本身接受 32 字符表名/重复表名/长字符串。
- 边角（夹具固定）：布尔单元格 → `工作表包含不受支持的单元格类型`；**错误单元格** `t="e", v=42` → `cellModel` 把数字错误码当数字，读回 `42`（`read-sheetjs-error-cell`，**危险行为，仅记录**；Dart 必须另行决定如何处理 `t="e"`）；公式缓存值丢弃；0 表/17 表拒绝；空表读回 `[[""]]`。
- 原始库错误：非 ZIP 字节 → JSZip `Error: Can't find end of central directory …`；ZIP 无有效 xlsx 部件（如 512 个 `.txt`）→ `Error: Unsupported ZIP file`；均**未包装**（`libraryDependent`）。Dart 应定义受控错误类别。

### 4.5 `buildWorkbookPreviewModel`（`engine.js:339-351`）

- `expectKind(ir,'xlsx')`：先 `validateDocumentIr(ir)`，再 `ir.kind !== 'xlsx'` → `RangeError('文档类型不匹配：期望xlsx')`。因此合法 docx/pptx → 不匹配；**非法 docx/pptx**（如空标题）→ 先报校验错误；html/markdown → `文档类型不受支持`。
- 输出：`{schemaVersion:1, kind:"xlsx", sheets:[{name, rows}]}`；每格 `cell && typeof cell === "object" ? {formula: cell.formula} : cell`。**保留 `""` 与 `null`**（`undefined` 也保留，JSON 化后为 `null`）；公式格 → 新 `{formula}` 对象；未知输入键丢弃；`formula` 不附加缓存值。返回新对象：顶层/sheets/每行/每个 formula 对象均为新引用，字符串/数字/名称共享；修改返回模型或输入公式对象互不影响。模型**不含 `html` 键**；恶意文本（`<img …>`、`<script>`）原样作数据保留，不转义、不预渲染。
- 夹具：`preview-cases.json`；Dart 差异（五格式、空值归一为 `""`、docx/pptx 预览形状）见 §8。

### 4.6 `updateWorkbookCell`（`engine.js:245-270`，D1/D2 参考；非 D0 API）

顺序：`text(sheetName,'工作表名称',{allowEmpty:false})` → 地址正则 `^[A-Z]{1,3}[1-9][0-9]*$`（小写/`A0`/`A01`/`A1:B2`/4 字母/空串/非字符串/null → `RangeError('单元格地址无效')`；`XFD1`/`ZZZ1`/`IW1`/`A5001` 正则通过但范围越界 → `RangeError('单元格地址超出限制')`；`IV1`、`A5000` 通过）→ `validateXlsx({sheets:[{name:sheetName, rows:[[value]]}]})`（值规则与 §3.3 相同；表名 31/保留字符在此以 `工作表名称重复、过长或包含保留字符` 报；>50000 先报 `工作表名称内容过长`）→ 字节检查 → ZIP 安全 → `XLSX.read` → `SheetNames.includes(sheetName)`（**大小写敏感**，`Report` 可、`report` → `工作表不存在`）→ 写单元格：
- string → `{t:'s', v}`（`""` 写成显式空字符串单元格 `<c r="B2" t="str"><v></v></c>`，读回 `""`，**不是清除**）；number（有限）→ `{t:'n', v}`；其余（formula 对象）→ `{t:'n', f: value.formula}`（SheetJS 实际又写 `t="e"`，不镜像；无缓存 `<v>`）。
- **`null`/`undefined` 值**：`validateXlsx` 视为空单元格放行，随后 `value.formula` 抛原始 `TypeError: Cannot read properties of null (reading 'formula')`（`js-value-cases.json` 记录；引擎 bug）。
- `!ref` 扩展：与地址取 min/max（`E5`：A1:C3 → A1:E5；`IV1`：→ A1:IV3；`A5000`：→ A1:C5000）；中间空单元格/行读回 `""`。
- 不重新校验输入工作簿其它表/尺寸/表数量，也不校验更新后结果过 IR；`XLSX.write` 重写全工作簿（SheetJS 不保证保留不支持部件）。返回 `Promise<Uint8Array>`（`XLSX.write` 的 `compression: true`；输出对同输入确定）。
- 参数/值校验先于字节；字节先于 ZIP；ZIP 先于读取与表查找（`update-precedence-*`）。
- `patchDocxTemplate` 同名消息：`update-value-*` 复用 `单元格…`；`update-sheetname-*` 复用 `工作表名称…`；`update-address-*` 单独两条；`工作表不存在`、`XLSX字节为空或超出16MiB限制`、ZIP 消息。

### 4.7 `patchDocxTemplate`（`engine.js:309-330`，D1/D2 参考；非 D0 API）

顺序：字节（`Uint8Array`、非空、≤16MiB；否则 `RangeError('DOCX模板字节为空或超出16MiB限制')`）→ ZIP 安全 → `values` 必须非 null、非数组对象（`null`/数组/字符串/数字 → `TypeError('模板补丁必须是对象')`）→ 按 `Object.entries(values)` 插入顺序逐键：键正则 `^[A-Za-z][A-Za-z0-9_-]{0,63}$`（1..64 字符；首字符 ASCII 字母；`_`/`-`/数字不能开头；中文/空格/点不行）→ 否则 `RangeError('模板占位符名称无效')`；值 `text(value, \`模板补丁${key}\`)`，`allowEmpty:true`（`""` 允许；非字符串 → `模板补丁${key}必须是字符串`；>50000 → `模板补丁${key}内容过长`；C0 → `模板补丁${key}包含不支持的XML控制字符`）→ `patches[key] = {type: PatchType.PARAGRAPH, children:[new TextRun(value)]}` → `patchDocument({outputType:'uint8array', data:bytes, patches, keepOriginalStyles:true})`。
- 占位符：docx 库默认 `{{key}}` 字面量；只替换**每段中**匹配 `{{key}}` 的位置（含 Title 段与 bullet 段），**保留前后文本与段样式**（Title 替换 run 继承加粗）；同一占位符多次出现全部替换；未在 `values` 中出现的占位符原样保留；带空格 `{{ name }}` 不匹配；`values` 中多余键忽略；键 64 字符/`a_b-c`/`A1` 均合法（不存在的占位符 → 仍成功）。
- 转义：替换文本由 docx `TextRun` XML 转义（`小明 <&>` → `小明 &lt;&amp;&gt;`）。
- **不校验 DOCX 部件**：任意安全 ZIP 均可（传 `samples/xlsx/full.xlsx` + `{name:'x'}` 成功，返回重打包字节，10 个 xlsx 部件仍在；Dart D1/D2 需决定是否要求 DOCX 部件）。
- 即使 `values: {}` 也会由 `patchDocument` 重写 `word/document.xml` 并重打包：字节与模板不同（9774 → 9779），但文本/样式语义不变；输出中的 `docProps/core.xml` 时间戳来自模板字节。对固定模板字节 + 固定 values，输出字节确定（`deterministic: true`）；但模板由 `generateOfficeDocument` 生成时带时间戳，故跨次生成不保证同字节。
- 模板样件 `samples/docx/template.docx` 的段落与替换结果（`docxParagraphTexts` 断言）：

| # | 模板段落文本 | `{name:'小明 <&>', action:'提交汇报', empty:''}` | `{name:'N'}` | `{}` |
|---|---|---|---|---|
| 0 | `模板 {{name}}`（Title） | `模板 小明 <&>` | `模板 N` | 不变 |
| 1 | `{{name}}：{{action}}` | `小明 <&>：提交汇报` | `N：{{action}}` | 不变 |
| 2 | `前缀 {{name}} 中缀 {{missing}} 后缀`（Heading1） | `前缀 小明 <&> 中缀 {{missing}} 后缀` | `前缀 N 中缀 {{missing}} 后缀` | 不变 |
| 3 | `{{empty}}结尾`（bullet） | `结尾` | `{{empty}}结尾` | 不变 |
| 4 | `无占位符段落` | 不变 | 不变 | 不变 |
| 5 | `{{ name }} 带空格` | 不变 | 不变 | 不变 |
| 6 | `{{name}}{{name}}` | `小明 <&>小明 <&>` | `NN` | 不变 |

## 5. 样件（`samples/` 与 `sample-manifest.json`）

| 样件 | 来源 IR | 字节确定性 | 关键断言（详见 manifest） |
|---|---|---|---|
| `docx/full.docx` | `docx-full` | 否（core.xml 时间戳） | 17 条目；Title/Heading1/ListParagraph+numPr；标题/正文转义；core 元数据；无 `zh-CN`；`<Q4>` 不裸出现 |
| `docx/minimal.docx` | `docx-minimal` | 否 | 仅 Title 段 + sectPr；无 Heading1/ListParagraph/numPr；仍含 numbering.xml |
| `docx/template.docx` | `docx-template` | 否 | 7 段占位符文本（含空格/重复/缺失键），Title/Heading1/bullet 样式 |
| `xlsx/full.xlsx` | `xlsx-full` | **是** | 10 条目；无 sharedStrings；内联字符串；`A1:C3`；数字 `<v>`；回读=IR |
| `xlsx/minimal.xlsx` | `xlsx-minimal` | 是 | `<dimension ref="A1"/>`、`<sheetData/>`；回读 `[[""]]` |
| `xlsx/one-cell.xlsx` | `xlsx-one-cell` | 是 | 单格 `x`；供 ZIP/XML 合成补丁读取例使用 |
| `xlsx/edge-cells.xlsx` | `xlsx-edge-cells` | 是 | `A1:G3`；公式无缓存；`=` 前导原样；`001`/`=1+1` 保持字符串；`null`/`""` 跳过；末尾空行在 ref 内；公式 `t="e"` 怪癖不设为断言 |
| `xlsx/edge-ref.xlsx` | `xlsx-edge-ref` | 是 | `A1:B4`；空行/空格省略、前导空列不裁；回读补 `""` |
| `xlsx/two-sheets.xlsx` | `xlsx-two-sheets` | 是 | 表名 `& < > '` 转义；`sheet1/sheet2.xml`、rId1/rId2；顺序保持 |
| `pptx/full.pptx` | `pptx-full` | 否（core.xml 时间戳） | 16:9 `sldSz`、背景、标题/要点几何/字号/颜色、bullet 字符、`en-US` run、无 `zh-CN`、无 `<Q4>` 裸文本；core/app 元数据；notesSlides |
| `pptx/minimal.pptx` | `pptx-minimal` | 否 | 只有标题形状；无 `buChar`/`name="Text 1"`/`sz="2000"`；无 slide2；`Slides=1`、`Notes=1` |

- 存盘 `sha256` 见 manifest；因 DOCX/PPTX 时间戳，重新运行 `generateOfficeDocument` **不会**复现存盘文件字节；`writeCheck` 重新生成并比较除 `docProps/core.xml` 外的全部部件（DOCX/PPTX），XLSX 比较全部部件——当前全部通过。
- 断言语义：`checks` 支持 `partContains`/`partNotContains`/`partMatches`/`partPresent`/`partAbsent`/`noPartContains`/`entryCount`/`docxParagraphTexts`；`expectedReadBack` 对 xlsx 样件调 `readWorkbook` 做深比较。Dart 测试可只实现其需要的子集（文本/段落/回读），不必逐 XML 字节镜像库输出；XML 片段用于证明“真实 OOXML 结构与语义”，不是要求 Dart 生成完全相同的 XML。

## 6. ZIP 安全（`assertSafeZipPackage`，`engine.js:187-210`）

`readWorkbook` / `updateWorkbookCell` / `patchDocxTemplate` 共用；在 XML 解析之前调用。顺序：

1. `JSZip.loadAsync(bytes)`：损坏包抛**原始 JSZip Error**（未包装；`libraryDependent`）。
2. `entries = Object.entries(zip.files)`（**含目录条目**）；`entries.length > 512` → `RangeError('OOXML包条目数超出512项限制')`。
3. 逐条目（按归档/插入顺序）：取 `entry.unsafeOriginalName`（字符串时）否则 `name`；`\`→`/`；以 `/` 开头、或 `^[A-Za-z]:`、或按 `/` 分割含 `..` → `RangeError('OOXML包包含不安全路径')`。
4. 逐条目：名字 `toLocaleLowerCase('en-US')` 放入 `seen`，已见 → `RangeError('OOXML包包含重复条目')`（目录也参与）。
5. 逐条目：`size = entry.dir ? 0 : entry._data.uncompressedSize`；非安全整数或 <0 → `RangeError('OOXML包条目大小不可读')`；`size > 16MiB` → `RangeError('OOXML包单条解压大小超出16MiB限制')`；`total += size`；`total > 64MiB` → `RangeError('OOXML包总解压大小超出64MiB限制')`。
6. 循环后：`bytes.length > 0 && total / bytes.length > 100` → `RangeError('OOXML包压缩比超出100倍限制')`。

要点与边界：

- 所有上限为**严格 `>`**：512 条目通过（夹具：`xlsx-one-cell.xlsx` 10 条目 + 502 个扁平 `extra-*.txt` = 512，读取成功；513 → 条目数错误）；单条 16MiB、总 64MiB、压缩比 100 同样边界通过。`readWorkbook` 的字节上限 `> 16MiB` 也严格（16777217 拒绝；恰好 16MiB 通过字节检查后进入 ZIP 解析）。
- **目录条目计入**条目数/重复/路径（`read-entry-count-directories-count-too`：513 个目录名 → 条目数错误；`dir/` 与 `DIR/` → 重复）。
- 路径规则只看 `..` 段、前导 `/`、盘符前缀；**不**拒绝 `.` 段、空段（`//`）、非遍历反斜杠、`..a`、`.hidden`（`read-allowed-path-*` 6 例全部读取成功，额外部件被 SheetJS 忽略）。`./ok.xml` 未设为夹具：JSZip 会为它自动建 `./` 目录条目，加载时该条目被规范化为 `/`，引擎因 `startsWith('/')` 报不安全路径——这是 JSZip 行为产物，不是引擎显式规则；Dart ZIP 读取器需自行定义对 `./`、`.` 段、反斜杠、UNC、盘符前缀、绝对路径的策略（见 §8）。
- 重复：JSZip 的 `.file()` 同名覆盖，**精确重名无法经 JSZip 构造**；可达路径是大小写不敏感冲突（`a.xml`+`A.XML`）与目录（`dir/`+`DIR/`）。原始 ZIP 里保留的重名条目在 JSZip 加载时已被折叠；Dart 读取器应在原始条目层去重。
- 压缩比：分母是整个输入字节长度（含 ZIP 头、目录等）；分子是全部条目解压大小之和（目录 0）。2MiB 空格 → zip 2363B、比值 ≈887 → 拒绝；200KiB `A` → 比值 ≈387 → 拒绝（说明小文件也可能触发）。真实生成的小 XLSX（~8.7KB，解压约 20KB）比值 ~2，能通过。
- 顺序：条目数 → 逐条目（路径 → 重复 → 大小）→ 总量 → 压缩比；`read-order-oversized-first-then-unsafe`（尺寸先）、`read-order-unsafe-first-then-oversized`（路径先）、`read-order-513-entries-with-unsafe`（条目数先）已固定。
- 覆盖调用方：`readWorkbook`、`updateWorkbookCell`、`patchDocxTemplate` 都经同一 guard（`update-unsafe-zip`、`patch-unsafe-zip`、`patch-single-entry-17MiB` 等）；`updateWorkbookCell` 先做参数/值校验再查字节/ZIP；`patchDocxTemplate` 先查字节/ZIP 再查 `values`。
- 无法由普通 JSZip 输入触发：`OOXML包条目大小不可读`（依赖 JSZip 内部 `_data.uncompressedSize`）；精确 16MiB/64MiB/100 倍等号边界（未单独构造，按代码 `>` 语义记录）；`libraryDependent` 的 JSZip/SheetJS 原始错误（损坏 ZIP、`Unsupported ZIP file`、32767 文本）。
- 样件与 recipe：`zip-safety-cases.json`；字节输入以声明式 `bytes` recipe 表达，由 `verify_fixtures.mjs` 解释（`sample`、`zip`、`zipExtendSample`、`zipPatchSample`、`sheetjs-workbook`、`empty`、`nonUint8`、`zeros`、`garbage`）；Dart 测试用自身 ZIP 库构造等价包。`expectedInputEntries` 断言构造输入的条目数。

## 7. 范围：D0 包职责与参考操作

- Lead 定义 D0 包四个职责：**validate / estimate / write stream / preview**。本参考中：
  - `validateDocumentIr` → Dart `validateDocumentIr`（Office 三条与 `validation-cases.json` 逐条对齐；HTML/Markdown 见 §8）。
  - `generateOfficeDocument` 的 DOCX/XLSX/PPTX 语义 → Dart 流式写出器（§4.1-4.3；`sample-manifest.json` 的语义断言）；`estimate` 无 `engine.js` 对应物（Dart 新设计，不在本参考）。
  - `buildWorkbookPreviewModel` 的 xlsx 行为 → Dart `buildPreviewModel` 的 xlsx 子集（`preview-cases.json`）；其余格式预览为 Dart-only。
  - `readWorkbook` 是 D1 读取器输入；`updateWorkbookCell`、`patchDocxTemplate` 是 D1/D2 输入。后两者**不**要求出现在 D0 包 API 中，仅作行为参考。
- 不纳入参考：`modes.js` 模式提示（另有测试与文档）、浏览器页面/桥（`browser.test.cjs`、`main.js`）、`estimate`、D0 包的 ZIP 流式写入/取消/预算。

## 8. 明确缺口与 Dart 待决策（含 Lead 已决项）

**已由 Lead 决定并落地/待落地（记录以免回退）：**

- **G-01 trim**：Dart 镜像 JS trim（`_jsBlank`：含 U+FEFF，不含 U+0085）；标题/表名/公式/幻灯片标题/更新表名的非空判定与 `engine.js` 一致。`docx-title-u0085`、`xlsx-sheet-name-u0085`、`xlsx-formula-u0085-only`、`pptx-title-u0085-only` 为引擎接受例。
- **G-02 长度**：两边都用 UTF-16 code units；Dart 不得改用 runes/字节数。夹具用 `'😀'×25000`/`×25001` 固定。
- **G-03 五格式**：Dart 接受 5 种 kind；HTML/Markdown 为 Dart-only 扩展，文档/测试不得声称来自 `engine.js`；旧插件拒绝两者（`kind-html-old-engine`、`kind-markdown-old-engine`）。
- **G-04 校验范围**：Office 校验保持参考正则/上限；校验允许但 XML/HTML 非法的值（C1 之外的 U+FFFE/U+FFFF、孤立代理项等）由 writer 以 `DocumentWriteException` 受控拒绝；Markdown 校验器显式拒绝 ill-formed UTF-16（`Markdown原文包含无效Unicode`）。
- **G-05 XLSX 文本上限**：校验 50000；writer >32767 抛 `DocumentWriteException`（不静默截断/不镜像 SheetJS 原始 Error）。
- **G-06 XLSX 公式**：标准 `<c><f>…</f></c>`（无缓存 `<v>`、无 `t="e"`）；前导 `=` 原样；不做公式语法校验；公式上限仍 50000（校验）/writer 行为由 Dart 实现决定（参考未给公式长度库限制实测）。
- **G-07 预览空值**：Dart xlsx 预览把 `""`/`null`/`undefined` 统一为 `""`；JS 预览保留差异（`preview-cases.json` 的 `preview-empty-cells-preserved`）。xlsx 预览形状（`schemaVersion/kind/sheets[{name, rows}]`、公式格 `{formula}`、无 `html` 键、恶意文本只作数据）对齐参考。
- **G-08 预览五格式**：JS 只有 xlsx 预览；Dart `buildPreviewModel` 对 docx/pptx/html/markdown 的预览形状（docx `{title, paragraphs:[{text,style}]}`、pptx `{slides:[{title,bullets}]}`、html `{title, blocks}`、markdown `{text}`）为 Dart-only 新声明，无 `engine.js` 对应；Dart 测试不要把 `buildWorkbookPreviewModel` 的 xlsx-only 限制、`文档类型不匹配：期望xlsx` 套到 Dart 五格式入口上（Dart 入口名/语义不同）。
- **G-09 DOCX/PPTX 确定性**：JS 的 core.xml 时间戳导致字节不确定；Dart writer 固定元数据、同 IR 同字节（有意改进）；不得拿存盘 DOCX/PPTX sha256 断言 Dart 输出字节；`writeCheck` 忽略 `docProps/core.xml`。
- **G-10 范围**：`updateWorkbookCell`/`patchDocxTemplate` 非 D0 API；示例保留在夹具与 §4.6/4.7。

**仍需 Dart 明确（或需在 Dart 测试/实现中显式记录）的缺口/歧义：**

- **G-11 PPTX 语言**：engine.js 设 `presentation.lang`/`theme.lang='zh-CN'`，pptxgenjs 实际输出 run 为 `en-US`、全包无 `zh-CN`（参考样件已固定该观察）。Dart 自研 PPTX 应明确选择：输出 `zh-CN`（建议，符合意图）还是照抄 `en-US`？样件断言 `anyPartContains('zh-CN')===false` 仅描述 JS 样件，不是 Dart 要求。
- **G-12 PPTX 最小包边界**：参考的 notesSlides、slideMasters/slideLayouts、theme/app.xml、空目录条目均非 IR 契约；Dart 最小包应给出自己的部件清单与 `[Content_Types]`/rels 结构，并保证至少标题/要点文本、页序、转义、16:9 或自定版面等语义可验。Dart 的 notes（无/有）、主题字体（Aptos 是否沿用）、背景/字号/颜色是否沿用参考，需在 Dart 包文档/测试中写明（本参考只记录 JS 值）。
- **G-13 DOCX 元数据/部件**：Dart 固定元数据的值（creator/title/description/时间）、最小部件集合（是否保留 numbering/styles/theme 等）、以及“A4 纵向/标题加粗/三种样式映射”是否沿用，需写入 Dart 契约；参考只固定语义映射与 17 条目的 JS 事实。
- **G-14 XLSX 读取器（D1）的错误值/布尔/日期**：参考把 `t="e"` 错误码读成数字（42，危险）、布尔抛 `工作表包含不受支持的单元格类型`、`cellDates:false` 使日期序列号为数字。Dart 读取器需明确：错误单元格应保留错误类别/拒绝而非变成数字；布尔是否支持（参考不支持）；日期是否保持序列号；`cellText:false` 不取格式化文本。`read-sheetjs-error-cell` 仅记录参考行为，不可作为 Dart 期望。
- **G-15 XLSX 读取器范围与名称**：参考从 `!ref` 的 `range.s` 开始输出（`B2:C3` 不补 A1）、只校验 `e.r/e.c`；表名大小写精确重复/精确查找（Excel 本身大小写不敏感）；读取可接受 31 字符内但含首尾空格/`\u0085` 的名称（引擎校验放行）。Dart 是否归一化到 A1、是否做 Excel 风格大小写不敏感重名/查找、是否限制表名首尾空格，需明确（若偏离需在 Dart 测试标注非参考）。
- **G-16 XLSX 读取文本上限**：JS 读取路径可返回 32768..50000 字符串（夹具 `read-crafted-long-cell-string` 反向验证 >50000 拒绝；32768..50000 由最终校验放行，但 SheetJS 写不出）。Dart writer 上限 32767，reader 是否允许读到 50000（参考）或统一 32767，需拍板。
- **G-17 `updateWorkbookCell` 契约（D1/D2）**：`null`/`undefined` 值的原始 TypeError（应改为明确校验错误还是“清空单元格”？）、`""` 写空字符串单元格（非清除）、表查找大小写、是否重新校验其它表/尺寸/表数量、是否保留输入不支持部件、`t="e"` 输出不带。夹具记录了参考行为（含 `libraryDependent` 与 bug 注记），Dart 不应照抄 bug。
- **G-18 `patchDocxTemplate` 契约（D1/D2）**：是否要求 DOCX 部件（参考接受任意安全 ZIP）、占位符解析是否沿用 `{{key}}` 字面量/单段内/inline（参考模板的占位符在单 run 内；跨 run 拆分、跨段、值内含 `{{…}}` 语法的再替换、同一 key 多次出现均未系统探测）、是否保留样式/Title 可补、是否允许空 `values` 重写、输出确定性/时间戳策略、键/值上限（64/50000）。当前夹具只覆盖 `template.docx` 与上述已探测行为。
- **G-19 ZIP 读取器实现（Dart 自研）**：参考依赖 JSZip 的 `unsafeOriginalName`、自动目录条目与 `_data.uncompressedSize`；Dart 需基于**原始条目名**实现等价策略：前导 `/`、盘符、`..` 段、`.` 段/`./`（JS 观察：可能被间接拒绝）、反斜杠（含 UNC）、重复（大小写不敏感；`toLocaleLowerCase('en-US')` 与 Dart `toLowerCase()` 的非 ASCII 差异，如 `İ`）、目录条目计数、条目数/单条/总量/压缩比边界、ZIP64/加密/损坏/无解压大小条目的受控错误、`bytes.length` 为 0 的不可达分支。建议 Dart 测试直接构造恶意条目并断言自己的错误类别，而非复用 JSZip 错误文本。
- **G-20 HTML/Markdown 新 IR（Dart-only）**：当前声明与夹具见 `extension-cases.json`（16 samples + 64 cases，80/80 通过），要点：HTML 三块型（heading/paragraph/list，无 raw HTML）、`level` 1..6 默认 1、`ordered` 默认 false、块 ≤2000、列表项 ≤2000、文本复用 50000/控制字符；Markdown 原文保留、≤2,000,000 code units、≤4MiB UTF-8、C0 控制字符（`\t\n\r` 允许）、显式拒绝孤立代理项、允许 U+0085/U+FFFE、空源允许。待确认/需写进 Dart 文档：`level` 必须是 Dart `int`（JSON `1.0` 解为 double 会被拒，而 JS 数值 1.0 等于 1；无夹具因 JSON 序列化把 1.0 写成 1）；HTML 文本允许 U+FFFE/U+FFFF/孤立代理项由 writer 如何处理（转义/拒绝）；HTML 块/列表项错误消息与优先级已由夹具固定；若后续调整 IR，需同步更新 `extension-cases.json` 与 `verify_extensions.dart`。
- **G-21 表名校验与 Excel 兼容**：引擎允许大小写不同的表名（`S`/`s`）、首尾空格、`\u0085`、非 ASCII，但 Excel 本身大小写不敏感且会拒绝部分名称。Office 校验按 Lead 决策保持参考规则；Dart writer 应明确是否额外拒绝（若额外拒绝会与“Office 校验对齐参考”冲突，需在测试标注为 writer 限制，不放进 `validateDocumentIr` 夹具）。
- **G-22 错误类别/消息对比**：参考用 `TypeError`/`RangeError`（消息为中文）；Dart 用 `DocumentValidationException(type|range, message)`。Office 消息与类别可逐条对比；库级错误（SheetJS 32767、JSZip 损坏包、SheetJS `Unsupported ZIP file`）**不**承诺消息对齐，Dart 应给受控错误。`finiteInteger` 不可达、`schemaVersion`/`kind`/style 用 RangeError 属参考原样，需保留以对齐夹具。
- **G-23 未知键与“原样返回”**：JS 校验返回同一引用并保留未知键；Dart 返回强类型并丢弃未知键（`toJson()` 规范化）。夹具中 `extra-top-level-keys-ignored`、`xlsx-extra-keys-ignored` 在 engine.js 接受；Dart 侧等价输入仍应接受，但 `toJson()` 不含额外键——Dart 测试不要断言保留未知键。`schemaVersion: 1.0`（JSON 数字）JS/Dart 都应接受（Dart `1.0 == 1`）；`schemaVersion: true` 拒绝（未单列夹具，属 `!== 1` 分支）。
- **G-24 预览输入不变量**：JS `buildWorkbookPreviewModel` 是 xlsx-only；Dart `buildPreviewModel` 接受已校验 IR；若 Dart 选择同时接受 JSON Map，需自行决定是否先校验、未知键处理与空值归一——参考不提供该入口。`preview-cases.json` 的 `preview-docx-valid`（`文档类型不匹配：期望xlsx`）**不**适用于 Dart 五格式预览；Dart 只需保留 xlsx 形状/克隆/无 HTML/恶意文本纯数据这些语义。
- **G-25 未探测的参考边角**：`patchDocxTemplate` 跨 run 占位符/值内占位符语法；`readWorkbook` 共享公式/富文本/合并单元格/`t="d"`/超链接单元格的 `cellModel` 结果；`<f>` 带 `t="e"` 以外的公式类型；`updateWorkbookCell` 对含 17 表/超限表的输入；ZIP 精确边界（16MiB/64MiB/ratio=100）与 `条目大小不可读`；JSZip 的 `./` 归一化细节；`patchDocument` 在无占位符模板上的 XML 重写差异。若要作为 D1/D2 契约，应补探针后再写入夹具。

## 9. 交付物与复验说明

- `packages/jingyu_documents/reference/README.md`：夹具格式、哨兵、recipe、Dart 测试消费方式。
- `docs/r3/d0/ir-reference.md`（本文）：语义表、拒绝例索引、样件与缺口。
- 复验（结果见 §1）：`verify_fixtures.mjs all` → **434/434**；`verify_extensions.dart` → **80/80**；`validation-cases.json` 对当前 Dart `validateDocumentIr`（一次性探针）→ 224/226（仅 2 条 html/markdown 为 Dart-only 扩展的预期差异）；work-modes 测试 14/14（非浏览器）与 20/20（全量，含浏览器）。
- 说明：`verify_fixtures.mjs` 依赖 `docs/plugins/samples/work-modes/node_modules`（`npm ci --ignore-scripts` 或已有安装）与 Node ≥22；`verify_extensions.dart` 仅依赖 Dart SDK，直接 import `lib/src/validation.dart`，不要求包已能编译 writers。
- 未执行/未验证：本角色**未**运行 `npm ci`（依赖由 Lead 装入）；未在真机/模拟器验证；未对 Dart writer 输出做字节级对照（Dart 侧由 Lead 的测试与 `tool/generate_samples.dart` 负责）；未验证 HTML/Markdown writer（D0 其它交付物）。
