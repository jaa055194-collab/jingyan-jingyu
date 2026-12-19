# R3/D1 互开证据：真实 Microsoft Office 与 LibreOffice（`docs/r3/d1/interop.md`）

本文件记录 D1 第三个 PR 的互开证据：**真实 Microsoft Word / Excel / PowerPoint 与 LibreOffice Writer / Calc / Impress**
打开 D1 最终样件副本、核验语义、做一处真实修改再保存、并用独立读者读回的结果。

- 证据目录：`apps/client_flutter/evidence/r3/batch1/D1/{office,libreoffice,screenshots}/`
- 脚本目录：`tool/interop/`（见 `tool/interop/README.md`，可复跑）
- 样件与输入未被修改：每个阶段都打开样件的**临时副本**；运行前后样件 SHA-256 与
  `apps/client_flutter/evidence/r3/batch1/D1/interop-report.json` 中记录的期望值一致
  （Office 与 LibreOffice 两套报告均为 `samplesUnchanged=true`）。

## 1. 结论摘要

| 通道 | 覆盖 | 结果 |
|---|---|---|
| Microsoft Word 打开 | `sample.docx` 副本 | 通过：9 段、真实样式（标题/标题 1/正文/列表段落）、真实项目符号列表（`ListType=2`、`ListString=•`）、`<w:br/>` 在 `Range.Text` 中表现为垂直制表（可见换行）、597 字中文长段、`DisplayAlerts=ON` 探测 `openedOk=true`、`dialogCount=0`（无修复提示） |
| Microsoft Word 修改再保存 | 追加一段 → `office/word-mod.docx` | 通过：独立读者读回 10 段，追加段落生效，原 9 段文本/样式/编号/换行不变 |
| Microsoft Excel 打开 | `sample.xlsx` 副本 | 通过：3 表、`001`/`=保持文本`/`+7 与 -9 与 @文本` 保持文本、`SUM(C2:C4)=2.3`、`B2*C2=37.5` 等公式被识别并重算、无修复提示 |
| Microsoft Excel 修改再保存 | 改 2 个单元格 → `office/excel-mod.xlsx` | 通过：`明细!B2 3→4`（`D2 37.5→50`）、`周报!C2 0.8→0.9`（`C5 2.3→2.4`），公式与文本单元格保持 |
| Microsoft PowerPoint 打开 | `sample.pptx` 副本 | 通过：4 页、每页 `Title 1` + `Content 2` 两个文本框、标题与要点文本可读、无修复提示 |
| Microsoft PowerPoint 修改再保存 | 改首页标题 → `office/powerpoint-mod.pptx` | 通过：4 页仍在，首页标题为修改后文本，其余页标题/要点不变 |
| LibreOffice Writer 打开 | `sample.docx` 副本 | 通过：9 段、样式 `Title`/`Heading 1`/`Standard`/`List Paragraph`、列表段 `NumberingStyleName=WWNum1`（真实列表）、段内换行 `lineBreakCount=1`、597 字长段 |
| LibreOffice Writer 修改再保存 | 追加一段 → `libreoffice/writer-mod.docx`（`MS Word 2007 XML`） | 通过：独立读者读回 10 段，样式/编号/`<w:br/>` 保留，追加段落在末尾 |
| LibreOffice Calc 打开 | `sample.xlsx` 副本 | 通过：3 表、文本单元格保持文本（`001`、`=保持文本`、`+7 与 -9 与 @文本`）、公式被识别并重算（`SUM=2.3`、`B2*C2=37.5`）、空单元格为 EMPTY |
| LibreOffice Calc 修改再保存 | 改 2 个单元格 → `libreoffice/calc-mod.xlsx`（`Calc MS Excel 2007 XML`） | 通过：`明细!B2 3→4`（`D2 37.5→50`）、`周报!C2 0.8→0.9`（`C5 2.3→2.4`），公式与文本单元格保持 |
| LibreOffice Impress 打开 | `sample.pptx` 副本 | 通过：4 页、每页 `Title 1` + `Content 2`、标题与要点可读 |
| LibreOffice Impress 修改再保存 | 改首页标题 → `libreoffice/impress-mod.pptx`（`Impress MS PowerPoint 2007 XML`） | 通过：4 页，首页标题为修改后文本，其余不变 |
| LibreOffice PDF 导出 | Writer/Calc/Impress | **失败（环境限制）**：UNO `storeToURL(*_pdf_Export)` 与 headless `--convert-to pdf` 均报 `Io Class:Write Code:16`；该解包环境缺 PDF 导出过滤器，截图改用 GUI 窗口捕获（见第 6 节） |

独立读者校验：

- `office/interop-report.json`（`tool/interop/verify_interop.py --suite office`）：`allPassed=true`、`samplesUnchanged=true`。
- `libreoffice/interop-report.json`（`--suite libreoffice`）：`allPassed=true`、`samplesUnchanged=true`。
- 读者版本：python-docx 1.2.0 / openpyxl 3.1.5 / python-pptx 1.0.2 / Python 3.12.10。

## 2. 环境与实际应用版本

| 项 | 值 |
|---|---|
| 操作系统 | Microsoft Windows 11 Pro（10.0.26200.0） |
| 执行方式 | Windows PowerShell 5.1.26100.9818（`powershell.exe`），COM 自动化 + UNO socket + 子进程超时 |
| Microsoft Word | 16.0（Build 16.0.20625），`WINWORD.EXE` 16.0.20625.20232 |
| Microsoft Excel | 16.0（Build 20625），`EXCEL.EXE` 16.0.20625.20232 |
| Microsoft PowerPoint | 16.0（Build 20625），`POWERPNT.EXE` 16.0.20625.20232 |
| LibreOffice | 官方 MSI 由 Lead 解包组装（**未执行 msiexec 安装、未写注册表**），路径 `tools\libreoffice\LibreOffice\program`；`soffice.com --headless --version` 输出 `LibreOffice <版本号被本机隐私网关替换> 861effc5289d539f15c4c18d1ba8579ffd78728b`；`version.ini` 的 `buildid=861effc5289d539f15c4c18d1ba8579ffd78728b` |
| LibreOffice 启动方式 | GUI：`soffice.exe -env:UserInstallation=file:///…/lo_profile_interop --norestore --nologo --nodefault --nofirststartwizard --accept=socket,host=127.0.0.1,port=2002;urp;StarOffice.ServiceManager`；UNO 由 LibreOffice 自带 `python.exe` 连接 |
| 独立读者 | Python 3.12.10 + python-docx 1.2.0 / openpyxl 3.1.5 / python-pptx 1.0.2 |
| 运行时间 | Office 驱动 `2026-12-19T20:01:31+08:00`–`20:04:10+08:00`（Word 段落在 `20:19:32`–`20:20:05` 重跑一轮补齐修复提示探测）；LibreOffice 驱动 `2026-12-19T20:14:00+08:00`–`20:17:16+08:00` |

> LibreOffice 的版本号字符串（`--version`、`ooSetupVersionAboutBox`、MSI `DisplayVersion`）在本机会被本地隐私网关
> 替换为占位串，因此这里只记录 `buildid`，不猜测版本号。

## 3. 证据目录与截图索引

`apps/client_flutter/evidence/r3/batch1/D1/`：

| 路径 | 内容 |
|---|---|
| `office/word-mod.docx` / `excel-mod.xlsx` / `powerpoint-mod.pptx` | 真实 Office 修改再保存后的产物 |
| `office/word-open.pdf` / `excel-open.pdf` / `powerpoint-open.pdf` | 真实 Office 导出 PDF（打开态，未修改） |
| `office/office-raw.json` | 每个应用 open / pdf / save / reopen / 修复提示探测的原始记录（含命令、退出码、单元格与段落读回） |
| `office/interop-report.json` | 独立读者校验报告（`allPassed`） |
| `libreoffice/writer-mod.docx` / `calc-mod.xlsx` / `impress-mod.pptx` | LibreOffice 修改再保存后的产物（另存为 OOXML） |
| `libreoffice/libreoffice-raw.json` | 每个模块的 soffice 命令、窗口信息、UNO 读回、截图元数据、修改/重开与 headless `--convert-to` 复核结果 |
| `libreoffice/interop-report.json` | 独立读者校验报告（`allPassed`） |
| `screenshots/office-*.png`、`screenshots/libreoffice-*.png` | 真实应用窗口截图（见下表） |

截图（全部为**真实应用窗口自身渲染**，方法：`PrintWindow(hwnd, hdc, PW_RENDERFULLCONTENT=2)`，
窗口先 `SW_RESTORE` + `SetWindowPos(40,30,1500,950)`；不是 mockup、不是全屏抓屏、不是二次绘制）：

| 截图 | 内容 | 生成命令 | 时间（本地） |
|---|---|---|---|
| `screenshots/office-word-open.png` | Word 打开 `sample.docx` 副本（标题/一级标题/正文/项目符号/可见换行） | `office_app.ps1 -App word -Phase open` | 2026-12-19 20:19（重跑轮次） |
| `screenshots/office-word-modified.png` | Word 只读重开 `office/word-mod.docx`（末尾可见追加段落） | `office_app.ps1 -App word -Phase reopen` | 2026-12-19 20:19（重跑轮次） |
| `screenshots/office-excel-open.png` | Excel 打开 `sample.xlsx` 副本（`周报` 表：`001`、`=保持文本`、`+7 与 -9 与 @文本`、`合计 2.3`） | `office_app.ps1 -App excel -Phase open` | 2026-12-19 20:01 |
| `screenshots/office-excel-modified.png` | Excel 只读重开 `office/excel-mod.xlsx`（`C5=2.4`） | `office_app.ps1 -App excel -Phase reopen` | 2026-12-19 20:02 |
| `screenshots/office-powerpoint-open.png` | PowerPoint 打开 `sample.pptx` 副本（4 页缩略图 + 首页标题与要点） | `office_app.ps1 -App powerpoint -Phase open` | 2026-12-19 20:03 |
| `screenshots/office-powerpoint-modified.png` | PowerPoint 只读重开 `office/powerpoint-mod.pptx`（首页标题已改） | `office_app.ps1 -App powerpoint -Phase reopen` | 2026-12-19 20:03 |
| `screenshots/libreoffice-writer-open.png` | LibreOffice Writer 打开 `sample.docx` 副本（窗口标题 `lo-writer-source.docx — LibreOffice Writer`） | `libreoffice_interop.ps1`（UNO `open` + PrintWindow） | 2026-12-19 20:14:42 |
| `screenshots/libreoffice-calc-open.png` | LibreOffice Calc 打开 `sample.xlsx` 副本（`001`、`=保持文本`、`+7 与 -9 与 @文本`、`合计 2.3`） | 同上 | 2026-12-19 20:15:09 |
| `screenshots/libreoffice-impress-open.png` | LibreOffice Impress 打开 `sample.pptx` 副本 | 同上 | 2026-12-19 20:15:40 |

截图尺寸均为 1500×950；原始元数据（窗口类名 `OpusApp` / `SALFRAME`、rect、bytes、timestamp、method）见
`office/office-raw.json` 与 `libreoffice/libreoffice-raw.json`。

## 4. 逐项语义对照

期望值来自 `apps/client_flutter/evidence/r3/batch1/D1/inputs/*.json`（与生成器输入同源）。
「打开」列为真实应用读回（Office=COM，LibreOffice=UNO）；「修改再保存」列为**独立读者**
（python-docx / openpyxl / python-pptx）读回 `*-mod.*` 的结果。

### 4.1 DOCX

| 期望 | Office 打开 | Office 修改再保存（`office/word-mod.docx`） | LibreOffice 打开 | LibreOffice 修改再保存（`libreoffice/writer-mod.docx`） |
|---|---|---|---|---|
| 标题样式 `Title`：`鲸言鲸语 R3 D1 文档引擎样件 <复核> & 互开` | P1 `styleNameLocal=标题`，文本一致 | 段落 1 样式 `Title`、文本一致 | 段落 1 `ParaStyleName=Title`，文本一致 | 样式 `Title`、文本一致 |
| 一级标题 `Heading 1` ×2 | P2/P8 `标题 1` | 两处 `Heading 1` 仍在 | P2/P8 `Heading 1`（`OutlineLevel=1`） | 仍在 |
| 正文 `Normal` ×5（含 597 字中文长段） | P3/P4/P5/P9 `正文`；P5 长度 598（含段末 CR，597 字） | 文本逐字一致，最长段 597 字 | `Standard`；P5 `length=597` | 文本逐字一致 |
| 段内换行 `\n` → `<w:br/>` | P4 `verticalTabCount=1`（垂直制表=可见换行） | `<w:br/>` 仍在（`brElementsTotal=1`） | P4 `lineBreakCount=1`（段内换行） | `<w:br/>` 仍在 |
| 真实编号列表 ×2 | P6/P7 `ListType=2`、`ListString=•` | `numPr` 仍在（`numberingParagraphs=2`） | P6/P7 `NumberingStyleName=WWNum1`、同一 `ListId` | `numPr` 仍在 |
| 修改：追加一段 `【Word 互开修改】…` / `【LibreOffice 互开修改】…` | — | 段落数 9→10，第 10 段即追加文本 | — | 段落数 9→10，末段为追加文本 |
| 无修复提示 | 打开/重开阶段可见对话框 0 个；`DisplayAlerts=ON` 探测 `openedOk=true`、`dialogCount=0` | — | UNO 载入无异常（worker exit 0） | — |

### 4.2 XLSX

| 期望 | Office 打开 | Office 修改再保存（`office/excel-mod.xlsx`） | LibreOffice 打开 | LibreOffice 修改再保存（`libreoffice/calc-mod.xlsx`） |
|---|---|---|---|---|
| 3 个工作表：`周报`/`明细`/`只读说明` | `sheetCount=3`，名称与顺序一致 | 表名与顺序一致 | 3 表，用域 `A1:D5`/`A1:D4`/`A1:B4` | 表名与顺序一致 |
| 文本 `001`（前导零） | `周报!D2`、`只读说明!A2` `hasFormula=False`、`Text=001` | 仍为字符串 `001` | 类型 `TEXT`、`string=001`（`getFormula()='001`） | 仍为字符串 |
| 文本 `=保持文本` / `=1+1` | `hasFormula=False`，原样 | 仍为字符串 | 类型 `TEXT`、原样 | 仍为字符串 |
| 文本 `+7 与 -9 与 @文本` | `hasFormula=False`，原样 | 仍为字符串 | 类型 `TEXT`、原样 | 仍为字符串 |
| 公式 `SUM(C2:C4)` | `hasFormula=True`、`Value=2.3`（打开即重算） | 公式保留，缓存值 `2.4` | 类型 `FORMULA`、`value=2.3` | 公式保留，缓存值 `2.4` |
| 公式 `B2*C2`/`B3*C3`/`B4*C4` | `hasFormula=True`，值 `37.5/16/42.5` | 公式保留，`D2=50` | 类型 `FORMULA`，值 `37.5/16/42.5` | 公式保留，`D2=50` |
| 空单元格 | 保持空白 | 仍为空 | 类型 `EMPTY` | 仍为空 |
| 修改：`明细!B2 3→4`、`周报!C2 0.8→0.9` | — | 两处修改生效，依赖公式重算正确 | — | 两处修改生效，依赖公式重算正确 |
| 无修复提示 | 打开阶段对话框 0 个；探测 `openedOk=true`、`dialogCount=0` | — | UNO 载入无异常 | — |

### 4.3 PPTX

| 期望 | Office 打开 | Office 修改再保存（`office/powerpoint-mod.pptx`） | LibreOffice 打开 | LibreOffice 修改再保存（`libreoffice/impress-mod.pptx`） |
|---|---|---|---|---|
| 4 页、960×540 pt | `slideCount=4`、`960×540` | 4 页 | 4 页，页面 `33867×19050`（1/100 mm，即 960×540 pt） | 4 页 |
| 每页标题 + 要点文本框 | 每页 2 个形状（`Title 1`、`Content 2`） | 4 页标题与要点齐全 | 每页 `Title 1` + `Content 2`，要点以 `\n` 分行 | 4 页标题与要点齐全 |
| 4 个标题文本 | 逐字一致 | 首页标题为修改后文本，其余 3 页不变 | 逐字一致 | 首页标题为修改后文本，其余不变 |
| 修改：首页标题 | — | `鲸言鲸语 R3 D1 文档引擎样件（PowerPoint 互开修改）` | — | `鲸言鲸语 R3 D1 文档引擎样件（LibreOffice 互开修改）` |
| 无修复提示 | 打开阶段对话框 0 个；探测 `openedOk=true`、`dialogCount=0` | — | UNO 载入无异常 | — |

### 4.4 HTML / Markdown

`sample.html` 与 `sample.md` 不属于「Office/LibreOffice 互开」范围（D1 要求为 Word/Excel/PowerPoint 与
Writer/Calc/Impress），本 PR 只核对其 SHA-256 在互开过程中未变（`samplesUnchanged=true`）。
HTML/Markdown 的语义读回仍以 PR1 的 `interop-report.json` 为准。

### 4.5 LibreOffice headless 复核（打开→另存，不修改）

| 格式 | `--convert-to` 目标 | 退出码 | 产物 |
|---|---|---|---|
| DOCX | `docx:MS Word 2007 XML` | 0 | 7,392 B |
| XLSX | `xlsx:Calc MS Excel 2007 XML` | 0 | 8,800 B |
| PPTX | `pptx:Impress MS PowerPoint 2007 XML` | 0 | 13,575 B |
| DOCX/XLSX/PPTX | `pdf` | 1 | 无（`Io Class:Write Code:16`） |

## 5. 实际命令

```powershell
# Office（每个应用每个阶段一个子进程 + 超时；原始记录写入 office/office-raw.json）
powershell -NoProfile -ExecutionPolicy Bypass -File tool/interop/office_interop.ps1 -TempDir <临时目录>
#   └─ 内部依次调用：
#      office_app.ps1           -App <word|excel|powerpoint> -Phase <open|reopen> -RepoRoot <repo> -TempDir <tmp> -OutJson <json>
#      office_export_pdf.ps1    -Format <word|excel|powerpoint> -Path <临时副本> -OutPdf <pdf> -OutJson <json>
#      office_save.ps1          -App <word|excel|powerpoint> -SourceSample <样件> -Target <office/*-mod.*> -TempDir <tmp> -OutJson <json>
#      office_dialog_probe.ps1  -Format <word|excel|powerpoint> -Path <临时副本> -OutJson <json> -Seconds 12

# LibreOffice（每个模块一个带 socket 的 soffice GUI 实例；UNO 载入→截图→修改另存→重开）
powershell -NoProfile -ExecutionPolicy Bypass -File tool/interop/libreoffice_interop.ps1 -TempDir <临时目录>
#   └─ 内部调用：<LO>/program/python.exe tool/interop/libreoffice_interop.py --mode open|modify|terminate
#                --format writer|calc|impress --source <副本> --pdf <pdf> --modified <file> --json <json> --port 2002

# 独立读者校验（写 office/interop-report.json 与 libreoffice/interop-report.json）
python -X utf8 tool/interop/verify_interop.py --suite office
python -X utf8 tool/interop/verify_interop.py --suite libreoffice
```

## 6. 限制、未决与如实说明

1. **窗口截图方式**：使用 `PrintWindow(PW_RENDERFULLCONTENT)` 抓取应用窗口自身渲染，因此截图里没有任务栏、
   也不会被其它置顶窗口（本机 OfficePLUS 插件弹窗）遮挡；这不是全屏抓屏。PowerPoint 窗口在 1500×950 下
   首页内容右侧被裁切，但 4 页缩略图与首页标题/要点可读。LibreOffice 三张截图均为 GUI 窗口（`SALFRAME`）。
2. **LibreOffice PDF 导出失败（环境限制）**：UNO `storeToURL(writer_pdf_Export / calc_pdf_Export / impress_pdf_Export)`
   与 headless `--convert-to pdf` 都返回 `SfxBaseModel::impl_store … failed: 0xc10(Error Area:Io Class:Write Code:16)`，
   与 Lead 之前定位的「该解包环境缺 `pdffilterlo.dll`」一致。因此 LibreOffice **没有** PDF 渲染截图，
   改用真实 GUI 窗口截图；PDF 导出不作为 LibreOffice 的证据来源。
3. **LibreOffice 版本号不可读**：`--version` / `ooSetupVersionAboutBox` / MSI `DisplayVersion` 在本机被隐私网关替换，
   只记录 `buildid=861effc5289d539f15c4c18d1ba8579ffd78728b`。
4. **「修改再保存」与窗口捕获必须分进程（Office）**：在同一进程里同时加载窗口捕获/枚举辅助（`win32.ps1`）时，
   Word 的 `SaveAs2` 在本机会挂起（CPU 空转、无对话框）；把修改另存放到最小脚本 `office_save.ps1`
   后 1 秒内完成。截图与读回改在 `reopen` 阶段做（只读重开已保存文件），因此「修改后」截图显示的是
   **已保存文件**在真实应用中的样子，而不是保存前的内存态。LibreOffice 侧不存在该问题（UNO 直接 `storeToURL`）。
5. **Word 追加段落的写法**：`Paragraphs.Add()` 在本机会把文本插进最后一个已有段落；
   改用 `Content.InsertParagraphAfter()` + 对新的最后一段 `InsertBefore` 才得到「末尾追加一段」。
6. **PowerPoint 的 PDF 导出**：`ExportAsFixedFormat(Path, 2)` 在 PowerShell 后期绑定下报
   「无法将 int 转换为 Object」，改用 `Presentation.SaveAs(pdf, 32)`（`ppSaveAsPDF`）成功（110,188 B）。
   Word/Excel 的 `ExportAsFixedFormat` 正常。
7. **修复提示探测**：主流程用 `DisplayAlerts=OFF`（可能吞掉提示），因此另用 `office_dialog_probe.ps1`
   以 `DisplayAlerts=ON` 打开副本并枚举 `#32770` 对话框窗口 12 秒。三个应用的探测结果均为
   `openedOk=true`、`dialogCount=0`、`blockedByModalDialog=false`（Word 在 2026-12-19 20:19 的重跑轮次补齐；
   早前轮次该字段为空的情况已在当时的记录中如实标注）。
8. **单实例 COM**：Word/Excel/PowerPoint 的 COM 是单实例服务器，残留实例会让后续阶段挂到坏状态；
   驱动在每个阶段前结束同名进程，并在每个阶段用独立子进程 + 超时（超时如实记 `timedOut=true`）。
9. **未做**：没有 Android 真机/模拟器；本证据只代表 Windows 上的真实应用兼容性；LibreOffice 的
   ODF 原生格式往返未做（只验证了 OOXML 另存）。

## 7. 与既有实现的复用/对齐

1. **D1 引擎职责**：受控五格式生成（DOCX/XLSX/PPTX/HTML/Markdown）+ 安全读取/校验，补齐锁定版 DSH
   没有的「从零生成」与「统一校验」。**验证与互开复用既有实现**：python-docx / openpyxl / python-pptx
   独立读者 + 真实 Microsoft Office 与 LibreOffice，D1 不自建额外的转换器或渲染器。
2. **D2 的 `create_document`**：对 D1 生成的产物复用锁定版 DSH office 技能的
   `document_render` / `document_convert` / `document_recalculate`（这三个工具都要求已有文件，正好由 D1
   产物喂入）；安全读取器用于不可信输入的先验检查。
3. **本机验证环境没有可调用的锁定版 DSH office 工具**，因此本文件的互开证据直接使用同类的
   真实 Office / LibreOffice / Python 读者，**不冒充 DSH 工具**；DSH 工具的接入属于 D2 范围。
