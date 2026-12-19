# tool/interop —— R3/D1 互开证据脚本

本目录的脚本只用于生成 `apps/client_flutter/evidence/r3/batch1/D1/{office,libreoffice,screenshots}/` 下的互开证据，
**不修改样件、输入、生成器或读取器代码**。所有真实应用都打开样件的临时副本。

## 环境

- Windows 11，Windows PowerShell 5.1（`powershell.exe`；脚本不含 PS7 专属语法）。
- Microsoft Office（Word / Excel / PowerPoint，COM 可用）。
- LibreOffice：官方 MSI 由 Lead 解包组装（未执行 msiexec、未写注册表），
  默认 `-LoProgram C:\Users\hu888\Documents\deepseek-harness\default-workspace\tools\libreoffice\LibreOffice\program`。
- 独立读者：Python 3.12 + python-docx 1.2.0 / openpyxl 3.1.5 / python-pptx 1.0.2。

> 注意：脚本内含中文，**必须以 UTF-8 BOM 保存**，否则 Windows PowerShell 5.1 会按 ANSI 解析并报语法错误。

## 脚本

| 脚本 | 作用 |
|---|---|
| `win32.ps1` | 点源库：窗口枚举（对话框探测）、`Show-AppWindow`、`Capture-AppWindow`（PrintWindow PW_RENDERFULLCONTENT）、`Write-JsonFile`（UTF-8 无 BOM）。 |
| `office_interop.ps1` | Office 驱动：每个应用依次跑 open → pdf → modify → 修复提示探测，合并写出 `office/office-raw.json`，并复核样件 SHA-256 未变。 |
| `office_app.ps1` | 单应用单阶段执行器（open / modify），每步写 `<TempDir>/office-app-<app>-<phase>.log`。 |
| `office_export_pdf.ps1` | 子进程导出 PDF（带 120 s 超时；Word 导出曾挂起）。 |
| `office_dialog_probe.ps1` | `DisplayAlerts=ON` 打开副本，探测是否有修复/模态提示。 |
| `libreoffice_interop.ps1` | LibreOffice 驱动：起带 socket 的 soffice GUI，UNO 载入副本 → PrintWindow 截图 → UNO 修改另存 → 重开读回；另跑 headless `--convert-to` 复核。 |
| `libreoffice_interop.py` | UNO 工作脚本（用 LibreOffice 自带 `python.exe` 运行）：`--mode open|modify|terminate`。 |
| `verify_interop.py` | 独立读者校验修改再保存产物，写 `office/interop-report.json` / `libreoffice/interop-report.json`。 |

## 复跑

```powershell
# Office（Word/Excel/PowerPoint）
powershell -NoProfile -ExecutionPolicy Bypass -File tool/interop/office_interop.ps1 -TempDir <临时目录>
python -X utf8 tool/interop/verify_interop.py --suite office

# LibreOffice（Writer/Calc/Impress）
powershell -NoProfile -ExecutionPolicy Bypass -File tool/interop/libreoffice_interop.ps1 -TempDir <临时目录>
python -X utf8 tool/interop/verify_interop.py --suite libreoffice
```

产物：

- `apps/client_flutter/evidence/r3/batch1/D1/office/{word-mod.docx,excel-mod.xlsx,powerpoint-mod.pptx,*-open.pdf,office-raw.json,interop-report.json}`
- `apps/client_flutter/evidence/r3/batch1/D1/libreoffice/{writer-mod.docx,calc-mod.xlsx,impress-mod.pptx,libreoffice-raw.json,interop-report.json}`
- `apps/client_flutter/evidence/r3/batch1/D1/screenshots/{office,libreoffice}-*.png`

## 已知限制（如实记录，详见 `docs/r3/d1/interop.md`）

- Office 的 COM 是单实例服务器，残留实例会让后续阶段挂到坏状态；驱动在每个阶段前会结束同名进程。
- LibreOffice 解包环境缺少 PDF 导出过滤器（`pdffilterlo.dll`），PDF 导出失败属环境限制，改用 GUI 窗口截图。
