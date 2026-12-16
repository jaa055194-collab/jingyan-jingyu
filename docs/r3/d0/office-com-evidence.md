# R3/D0 真实 Microsoft Office COM 只读打开证据（office-com-evidence）

## 证据边界

- 以下内容记录 `dart-writers` 对同一 `jingyu_documents` 实现生成的**扩展样件**执行 Microsoft Office COM **只读、隐藏窗口**打开的结果；不是对最终 `apps/client_flutter/evidence/r3/batch0/D0/samples/` 样件逐一的视觉验收。
- 最终样件已有独立 Python 读回 + 修改再保存证据（`interop-report.json`，全通过）。本文件用于补充“真实 Office 能识别本实现生成的 OOXML/公式/列表/文本框”这一兼容性信号；**Lead 针对最终样件重写的 COM 脚本在本机间歇性停滞/索引错误，未计为最终样件证据**。
- 环境：Windows x64、已安装 Microsoft Word/Excel/PowerPoint；COM 调用以只读、隐藏窗口进行，结束后关闭/退出应用并清理进程；未进行视觉人工验收，无 LibreOffice。

## Word（DOCX）

- 打开 writer 生成的 DOCX 扩展样件（11 段、1 节）及一个空 DOCX（1 段）；均可读出段落与样式：
  - 标题样式、正文、标题 1、列表段落；列表段落的 `listType=2`（`wdListBullet`），空项目同样保持真实列表类型。
  - 中文、`& < > " '`、emoji、tab、首尾空格与转义文本均可读取；未出现修复提示。
- **换行例外**：单个 `w:t` 中的字面 `\n`/`\r\n` 在 Word 的 `Range.Text` 中按空格呈现（python-docx 则按原换行回读）。这来自 mini engine“每一段、一个 TextRun”的参考实现选择，不是字节损坏。D1 若要显示换行需决定按 `<w:br/>` 拆段，并注明 Word 与 python-docx 的换行语义差异；不能用此替代多段布局。

## Excel（XLSX）

- 打开 writer 生成的 XLSX 扩展样件（4 表）：
  - `000123` 等前导零仍为文本；`= 不是公式`、`=1+1` 等以等号开头的文本 `HasFormula=False`，不会被误判为公式。
  - `SUM(C2:C3)` 被识别为公式并在打开时重算（示例 =12）；`IF(1<2,"是","否")` 识别为公式并重算为“是”。
  - `CONCAT("a&b","c")` 同样被识别为公式，但该 Excel 构建缺少 CONCAT 支持，得到 `#NAME?`（函数可用性问题，非文件结构问题）。
  - 4 个工作表名（含中文、空格与 `& < >`）可读；换行/首尾空格保留；空单元格仍为空白；未出现修复提示。
- 与 Lead 决策一致：公式单元格使用 `t="str"` + `<f>` 且不写缓存 `<v>`，可被 Excel 在打开时按公式重算；Python openpyxl 仍报告 `data_type='f'`。

## PowerPoint（PPTX）

- 打开 writer 生成的 PPTX 扩展样件（4 页，960×540 pt）：
  - 页序正确；标题/要点都在文本框中可读（第 1、2、4 页各 2 个形状；第 3 页 bullets 为空数组，仅标题形状）。
  - 空要点保留；换行表现为行分隔；首尾空格、emoji、字面 `<script>` 文本均保留；关闭应用正常。
- 未出现修复提示。

## 与最终样件的互证

| 通道 | 覆盖 | 结果 |
|---|---|---|
| Writer 的 Office COM 只读打开 | 扩展样件：DOCX / XLSX / PPTX | 通过（上述各段；无修复提示） |
| Lead 的 `verify_samples.py` | 最终样件：DOCX / XLSX / PPTX / HTML / Markdown / legacy RTF | `allPassed=true`（python-docx 1.2.0、openpyxl 3.1.5、python-pptx 1.0.2、lxml 6.1.3；含修改再保存） |
| SheetJS + `engine.readWorkbook` / `updateWorkbookCell` | writer 的 XLSX 扩展样件 | 通过（需要 `t="str"` + 无缓存 `<v>`；再保存成功） |

## 未覆盖

- **LibreOffice Writer/Calc/Impress 未安装、未测**；D1 必须补其打开、修改再保存和语义比对。
- D0 最终五件套样件尚未逐项用 Microsoft Office 做后续复跑（Lead 的脚本间歇性停滞/索引错误）；D1 需用同一最终样件再次验证并保留实际读回/截图证据。
- 没有 Android 真机/模拟器；本次 Office COM 只是 Windows 上的真实应用兼容性证据，不代表 Android WebView/客户端行为。
