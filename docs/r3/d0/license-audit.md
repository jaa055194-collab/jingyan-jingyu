# R3 D0 许可复核（license-audit）

- 复核日期：2026-12-16（Asia/Shanghai）。执行角色：`format-research`（ticket docs-d0-e4d4eb889562）。
- 仓库许可：`LICENSE:1-3` 为 MIT（Copyright (c) 2026 jaa055194-collab and contributors）。本项目按 MIT 分发，因此 copyleft 候选（GPL/LGPL）默认排除，除非逐案评审。
- 复核对象：`docs/plugins/samples/work-modes` 浏览器样例插件（D0 保留的“样本与预览参考”），以及 `packages/jingyu_documents` 的 Dart 候选依赖。
- 方法：只读取证据，不修改任何生产文件；不凭记忆写许可结论。
  1. `package.json`（直接依赖）+ `package-lock.json`（lockfileVersion 3）中的版本、resolved、integrity、license。
  2. 已安装 `node_modules/<pkg>/package.json` 与 LICENSE 文件逐包比对（脚本 `docs/r3/d0/research/verify-installed-licenses.mjs`，结果 `docs/r3/d0/research/raw/node-modules-license-crosscheck.json`）。
  3. `bundle/THIRD_PARTY_NOTICES.txt`（由 `build.mjs:57-78` 从 lockfile 生成）与 `dist/jingyu.work_modes-1.0.1.jingyu-plugin` 实际打包内容。
  4. Dart 候选：pub.dev `/api/packages/<name>` 与 `/score`（原始响应存于 `docs/r3/d0/research/raw/pubdev/`），并用 `dart pub cache add` 下载候选后读取其 LICENSE/README（缓存位于 `%LOCALAPPDATA%\Pub\Cache\hosted\pub.dev`）。

## 1. 结论速览

| 依赖 | 锁定版本 | 声明（SPDX） | 判定 | 分发时必须做 |
|---|---|---|---|---|
| docx | 9.16.2 | MIT | 可用 | 在随包 notices 中保留版权与 MIT 全文 |
| PptxGenJS | 4.0.1 | MIT | 可用 | 同上 |
| docx-preview | 0.4.1 | Apache-2.0 | 可用 | 保留 Apache-2.0 全文与版权；若有修改须标注；无 NOTICE 文件需补内容 |
| SheetJS `xlsx` | 0.20.3（CDN tarball） | Apache-2.0 | 可用（CE） | 同上；只能按 CE 使用，Pro 功能/素材不随 Apache 授权 |
| JSZip | 3.10.1 | `(MIT OR GPL-3.0-or-later)` | 可用，**选择 MIT** | 在决策/分发声明中记录“本项目选择 MIT 分支”；保留 MIT 版权与全文 |

共享 Dart 引擎 `packages/jingyu_documents` **零第三方运行时依赖**（`lib/` 中无 `package:archive`/`package:crypto` 导入，见 `docs/r3/d0/research/` 的导入扫描；`archive`、`crypto`、`lints`、`test` 均为 dev_dependencies），因此五个 Office/文本格式在 VM/Android AOT 上的生成**不引入新的运行时许可义务**。上面的五包只进入浏览器样例插件 `bundle/main.js`（1,034,407 B）及 `dist` 插件包。

## 2. 五个锁定依赖：证据与注意事项

### 2.1 docx 9.16.2 — MIT

- 锁定与完整性：`docs/plugins/samples/work-modes/package.json:13`；`package-lock.json:482-495`，`resolved=https://registry.npmjs.org/docx/-/docx-9.16.2.tgz`，`integrity=sha512-fAfSwHxuZMad4f3c8A58mATZIv9SV4bm2rDBoFHvUaGdeT06SvJpLY0Q+eJAvCNCnIISQr1Hmu740y83WJa77w==`，`license=MIT`；运行时依赖 `@types/node ^26.6.2`、`fflate ^0.8.3`、`nanoid ^6.0.1`。
- 已安装包：`node_modules/docx/package.json`（version 9.16.2、license MIT、repository `git+https://github.com/dolanmiu/docx.git`）；`node_modules/docx/LICENSE` 为 MIT，Copyright (c) 2016 Dolan。
- 随包 notices：`bundle/THIRD_PARTY_NOTICES.txt:49` 起（“docx 9.16.2 — MIT”），与 LICENSE 内容一致。
- 用途：`src/engine.js:1-9`（DOCX 生成与模板补丁），会被 esbuild 打进 `bundle/main.js`。
- 注意：`@types/node`/`undici-types` 是类型包，无运行时代码；它们出现在 notices 中属于依赖树声明，不扩大义务。

### 2.2 PptxGenJS 4.0.1 — MIT

- 锁定与完整性：`package.json:16`；`package-lock.json:663-674`，`resolved=https://registry.npmjs.org/pptxgenjs/-/pptxgenjs-4.0.1.tgz`，`integrity=sha512-TeJISr8wouAuXw4C1F/mC33xbZs/FuEG6nH9FG1Zj+nuPcGMP5YRHl6X+j3HSUnS1f3at6k75ZZXPMZlA5Lj9A==`，`license=MIT`。
- 已安装包：`node_modules/pptxgenjs/package.json`（license MIT、repository `git+https://github.com/gitbrent/PptxGenJS.git`）；`node_modules/pptxgenjs/LICENSE` 为 MIT，Copyright (c) 2015-2022 Brent Ely；`node_modules/pptxgenjs/README.md` 的 License 段同样指向 MIT。
- notices：`bundle/THIRD_PARTY_NOTICES.txt:1087`（“pptxgenjs 4.0.1 — MIT”）。
- 运行时依赖树：`@types/node ^22.8.1`、`https ^1.0.0`、`image-size ^1.2.1`（被 `package.json:23-25` 的 `overrides.image-size=2.3.0` 强制为 2.3.0，MIT）、`jszip ^3.10.1`。
- 注意：`https@1.0.0` 与 `isarray@1.0.0` 未随包提供 LICENSE 文件（见 §4 的降级处理）；`image-size` 的版本与上游声明不同，notices 必须以 2.3.0 为准。

### 2.3 docx-preview 0.4.1 — Apache-2.0

- 锁定与完整性：`package.json:14`；`package-lock.json:496-504`，`resolved=https://registry.npmjs.org/docx-preview/-/docx-preview-0.4.1.tgz`，`integrity=sha512-Dv4g+LeE0swHpPvNC0lAT0YsR5Zq5pAxw7d3vHQ8EChBLgIrqqe9VPL5nVt2HBJap8bEZbXUI0TJob7kBeNU9w==`，`license=Apache-2.0`，唯一运行时依赖 `jszip >=3.0.0`。
- 已安装包：`node_modules/docx-preview/package.json`（license Apache-2.0、repository `git+https://github.com/VolodymyrBaydalka/docxjs.git`）；`node_modules/docx-preview/LICENSE` 为 Apache License 2.0；包内只有 `dist/`、`LICENSE`、`package.json`、`README.md`，**没有 NOTICE 文件**。
- notices：`bundle/THIRD_PARTY_NOTICES.txt:74` 起，包含 Apache-2.0 全文与附录版权行 “Copyright (c) 2016-2023 Volodymyr Baydalka”（同文件 263 行附近）。
- 用途：`src/main.js:1`（`renderAsync`，浏览器内 DOCX 预览）。它不进入共享 Dart 引擎。
- 义务：Apache-2.0 §4 要求分发时提供许可全文、保留版权/专利/商标/归属声明；若将来 fork/修改需标注改动；若上游日后补 NOTICE 文件，分发时须一并带上。

### 2.4 SheetJS `xlsx` 0.20.3 — Apache-2.0（Community Edition）

- 来源不是 npm registry 版本号，而是直接 URL：`package.json:17` 为 `"xlsx": "https://cdn.sheetjs.com/xlsx-0.20.3/xlsx-0.20.3.tgz"`；`package-lock.json:744-755` 中 `resolved=https://cdn.sheetjs.com/xlsx-0.20.3/xlsx-0.20.3.tgz`，`integrity=sha512-oLDq3jw7AcLqKWH2AhCpVTZl8mf6X2YReP+Neh0SJUzV/BdZYjth94tG5toiMB1PPrYtxOCfaoUCkvtuH+3AJA==`，`license=Apache-2.0`，无运行时依赖。
- 已安装包：`node_modules/xlsx/package.json`（version 0.20.3、license Apache-2.0、repository `https://git.sheetjs.com/SheetJS/sheetjs`、homepage `https://sheetjs.com/`）；`node_modules/xlsx/LICENSE` 为 Apache License 2.0；无 NOTICE 文件。
- notices：`bundle/THIRD_PARTY_NOTICES.txt:1389`（“xlsx 0.20.3 — Apache-2.0”）。
- CE 与 Pro 的边界（证据均在该 tarball 的 `node_modules/xlsx/README.md`）：
  - README:3 “The SheetJS Community Edition offers battle-tested open-source solutions …”，README:7 把 [SheetJS Pro](https://sheetjs.com/pro) 单列；README:16 的可下载脚本/模块指向 `https://cdn.sheetjs.com`（与 lockfile 的 CDN tarball 来源一致）。
  - README:39-40：“Please consult the attached LICENSE file for details. All rights not explicitly granted by the Apache 2.0 License are reserved by the Original Author.”
- 判定：本项目只使用 CE 的 XLSX 读/写能力（`src/engine.js:12,140-269`），按 Apache-2.0 使用即可；不得把 Pro 的示例/文档/素材混入分发，也不要暗示 SheetJS 对本项目背书（Apache-2.0 §6 不授予商标权）。升级时 `package.json` 的 URL 与 lockfile integrity 必须同时更新并重新核对此项。

### 2.5 JSZip 3.10.1 — MIT 或 GPL-3.0-or-later（选择 MIT）

- 锁定与完整性：`package.json:15`；`package-lock.json:589-600`，`resolved=https://registry.npmjs.org/jszip/-/jszip-3.10.1.tgz`，`integrity=sha512-xXDvecyTpGLrqFrvkrUSoxxfJI5AH7U8zxxtVclpsUtMCq4JQ290LY8AW5c7Ggnr/Y/oK+bQMbqK2qmtk3pN4g==`，`license="(MIT OR GPL-3.0-or-later)"`。
- 已安装包：`node_modules/jszip/package.json`（license `(MIT OR GPL-3.0-or-later)`、repository `https://github.com/Stuk/jszip.git`）；`node_modules/jszip/LICENSE.markdown` 首段即 “JSZip is dual licensed. At your choice you may use it under the MIT license or the GPLv3 license.”，MIT 版权为 Copyright (c) 2009-2016 Stuart Knightley, David Duponchel, Franz Buchinger, António Afonso。
- notices：`bundle/THIRD_PARTY_NOTICES.txt:372` 起同时收录 MIT 与 GPL-3.0 全文。
- 判定：**本项目选择 MIT 分支**，无 GPL 义务；在决策记录中写明该选举，分发时保留 MIT 版权与全文。若某下游选择 GPL 分支，则需另行评审 copyleft。JSZip 的传递依赖 `lie`（MIT）、`pako`（`(MIT AND Zlib)`）、`readable-stream`（MIT）、`setimmediate`（MIT）均为宽松许可。

## 3. 传递运行时依赖（lockfile 非 dev 全量，25 项）

证据：`docs/r3/d0/research/raw/work-modes-lock-extract.json`（由 `extract-lock.mjs` 生成）与 `node-modules-license-crosscheck.json`；已安装包的 version/license 与 lockfile 完全一致（Windows 上仅 `@esbuild/win32-x64` 一个可选二进制被安装，其余平台可选包未安装，属预期）。

| 包@版本 | 许可 | 许可文件 / notices 行 |
|---|---|---|
| @types/node@26.6.11（docx） | MIT | `bundle/THIRD_PARTY_NOTICES.txt:1` |
| @types/node@22.20.7（pptxgenjs 嵌套） | MIT | notices:1112 **被误标为 `pptxgenjs 22.20.7`** |
| core-util-is@1.0.3 | MIT | notices:26 |
| fflate@0.8.3 | MIT | notices:279 |
| https@1.0.0 | ISC | notices:304；包内**无 LICENSE 文件**，notices 为 `License: ISC / Upstream: …` 降级文本 |
| image-size@2.3.0（override） | MIT | notices:310 |
| immediate@3.0.6 | MIT | notices:323 |
| inherits@2.0.4 | ISC | notices:347 |
| isarray@1.0.0 | MIT | notices:366；包内**无 LICENSE 文件**，降级文本 |
| lie@3.3.0 | MIT | notices:1027 |
| nanoid@6.0.2 | MIT | notices:1038 |
| pako@1.0.11 | `(MIT AND Zlib)` | notices:1062 |
| process-nextick-args@2.0.1 | MIT | notices:1162 |
| readable-stream@2.3.8 | MIT | notices:1185 |
| safe-buffer@5.1.2 | MIT | notices:1236 |
| setimmediate@1.0.5 | MIT | notices:1261 |
| string_decoder@1.1.1 | MIT | notices:1285 |
| undici-types@8.9.0 | MIT | notices:1336 |
| undici-types@6.21.0（嵌套） | MIT | notices:1137 **被误标为 `pptxgenjs 6.21.0`** |
| util-deprecate@1.0.2 | MIT | notices:1361 |
| docx@9.16.2 / docx-preview@0.4.1 / pptxgenjs@4.0.1 / jszip@3.10.1 / xlsx@0.20.3 | 见 §2 | notices:49 / 74 / 1087 / 372 / 1389 |

全部为 MIT / ISC / Apache-2.0 / Zlib / BSD 类宽松许可，未发现 copyleft 或未知许可。

## 4. 已发现的问题（需要 Lead 分派修复或记录）

1. **notices 的嵌套包名称标错（确切缺陷）**
   - 现象：`bundle/THIRD_PARTY_NOTICES.txt:1112` 为 `pptxgenjs 22.20.7 — MIT`、`:1137` 为 `pptxgenjs 6.21.0 — MIT`；它们实际是 `@types/node@22.20.7` 与 `undici-types@6.21.0`（lockfile `package-lock.json:675-689`，installed 交叉核对一致）。
   - 根因：`build.mjs:63` 的 `key.replace(/^node_modules\//u, '').replace(/\/node_modules\/.+/u, '')` 把 `node_modules/pptxgenjs/node_modules/@types/node` 截成父包名。
   - 影响：已发布的 `dist/jingyu.work_modes-1.0.1.jingyu-plugin` 内含 `THIRD_PARTY_NOTICES.txt`（81,393 B），其中两行归属错误；许可文本本身仍是正确 MIT 文本，但署名对象错了。
   - 建议：改为取最后一个 `node_modules/` 段（例如 `key.split('node_modules/').filter(Boolean).pop()`），重建 bundle/dist，并加一条测试断言 notices 名称与 lockfile 一致。本文件不改生产文件。
2. **两个传递包没有 LICENSE 文件**：`https@1.0.0`（ISC）与 `isarray@1.0.0`（MIT）。notices 用降级文本记录声明（`build.mjs:74` 的回退分支），未含全文；MIT/ISC 全文在 notices 其他包段落中已出现，合规风险低，但建议把回退文本扩为完整许可文本。
3. **JSZip 双许可未记录选举**：notices 同时印出 MIT 与 GPL-3.0 全文，但没有写“本项目选 MIT”。请在决策记录与插件 README 中补上，避免下游误以为默认 GPL。
4. **开发依赖不进 notices 属正常**：`esbuild@0.28.2`（MIT）、`playwright@1.65.2`/`playwright-core@1.65.2`（Apache-2.0，含 LICENSE 与 NOTICE）仅用于构建/测试，`build.mjs:59` 的 `dev !== true` 过滤正确；esbuild 的多平台可选二进制未安装，不要写入 notices 当作已分发内容。
5. **仓库根 `THIRD_PARTY_NOTICES.md` 未覆盖 work-modes/Dart 候选**：当前未提及 docx/SheetJS/PptxGenJS/JSZip/archive。浏览器插件自带 notices 已满足其分发义务；若根文件被当作全仓唯一清单，需补一条指向插件 notices 的链接。

## 5. Dart 候选许可（未进入运行时；如需升级成运行时依赖必须补进应用 notices）

| 包@版本 | 许可 | 证据 |
|---|---|---|
| archive 4.7.1 | MIT | pub.dev `archive.score.json` 的 `license:mit`；缓存 `archive-4.7.1/LICENSE`（Copyright (c) 2013-2021 Brendan Duncan） |
| xml 7.2.0 | MIT | pub.dev tags；缓存 `xml-7.2.0/LICENSE`（Copyright (c) 2006-2026 Lukas Renggli） |
| crypto 3.0.7/3.0.8 | BSD-3-Clause | pub.dev tags；缓存 `crypto-3.0.7/LICENSE`（BSD 三段式，Dart project authors） |
| html 0.15.7/0.15.8 | MIT | pub.dev tags；缓存 `html-0.15.7/LICENSE` |
| markdown 7.4.0 | BSD-3-Clause | pub.dev `markdown.score.json` |
| quds_office_engine 1.5.1 | MIT | pub.dev tags；缓存 `quds_office_engine-1.5.1/LICENSE`（Copyright (c) 2026 Mohammed Asaad Asaad） |
| excel_plus 2.29.4 | MIT | pub.dev tags；缓存 `excel_plus-2.29.4/LICENSE`（Copyright (c) 2026 Masum） |
| excel_community 2.6.2 | MIT | pub.dev tags；缓存 `excel_community-2.6.2/LICENSE`（Copyright (C) 2021 Kawaljeet Singh） |
| excel 4.0.6 / spreadsheet_decoder 2.3.0 | MIT | pub.dev tags；`spreadsheet_decoder-2.3.0/LICENSE`（Copyright (C) 2016 Stéphane Este-Gracias） |
| docx_template 0.4.0 | Apache-2.0 | pub.dev tags；`docx_template-0.4.0/LICENSE`（Apache-2.0 全文） |
| docx_creator 2.0.0 | MIT（pub.dev tag 为 `license:unknown`） | 缓存 `docx_creator-2.0.0/LICENSE`（MIT, Copyright (c) 2024 Ali Hassan）；tag 与包内 LICENSE 不一致，采用需注明 |
| open_xml 0.3.2 | Apache-2.0 | pub.dev tags；`open_xml-0.3.2/LICENSE` |
| rtf 0.1.0 | BSD-3-Clause | pub.dev tags；`rtf-0.1.0/LICENSE` |
| essential_xlsx 2.0.0 | **GPL-3.0** | pub.dev `essential_xlsx.score.json` 的 `license:gpl-3.0` → **排除** |
| pdf 3.13.1 | Apache-2.0 | pub.dev tags；PDF 不在 D0 五格式范围 |
| syncfusion_flutter_xlsio 35.2.17 等 | pub.dev tag `license:unknown` | `raw/pubdev/syncfusion_flutter_xlsio.score.json`；商业/未知许可且依赖 `syncfusion_officecore`，未作候选 |

## 6. 给决策记录的最低许可动作

1. 按 §2 逐包记录五包版本 + SPDX + 证据路径（可直接引用本文件）。
2. JSZip 明确“选 MIT”。
3. 修复或记录 notices 嵌套包署名缺陷（§4-1），再重建 `bundle/THIRD_PARTY_NOTICES.txt` 与 dist。
4. `packages/jingyu_documents` 维持零运行时依赖；若日后把 `archive`/`xml`/`excel_plus`/`quds_office_engine` 升为运行时依赖，需同步版本、SPDX、应用 notices 与锁文件。
5. 浏览器样例插件继续随包附带 `THIRD_PARTY_NOTICES.txt`；`dist` 重新打包后复核该文件存在（当前已包含，81,393 B）。
