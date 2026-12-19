# R3/D1 证据目录

- `inputs/`：五格式样件 IR 输入（JSON）。
- `samples/`：D1 样件（生成器 `packages/jingyu_documents/tool/generate_d1_samples.dart`，同 IR 同字节）。
- `manifest.json`：字节 / SHA-256 / 确定性 / 用量与预算核对。
- `budget-report.json`：`tool/verify_budgets.dart` 的接受/拒绝矩阵（`allPassed=true`）。
- `interop-report.json`：`tool/verify_d1_samples.py` 的独立 Python 读回、包安全与修改再保存（`allPassed=true`）。
- `bench-vm.json` / `bench-aot.json`：每场景独立子进程基准（`tool/bench.dart --unit R3/D1`）。
- 真实 Microsoft Office / LibreOffice 互开、修改再保存与截图由 D1 第三个 PR 补充（`office/`、`libreoffice/`、`screenshots/` 与 `docs/r3/d1/interop.md`）。
  - `office/`：真实 Word/Excel/PowerPoint 的修改再保存产物（`word-mod.docx`、`excel-mod.xlsx`、`powerpoint-mod.pptx`）、
    打开态导出 PDF（`*-open.pdf`）、原始记录 `office-raw.json` 与独立读者校验 `interop-report.json`
    （`tool/interop/verify_interop.py --suite office`）。
  - `screenshots/office-*.png`：真实应用窗口截图（`PrintWindow(PW_RENDERFULLCONTENT)`）。
  - `libreoffice/`：LibreOffice Writer/Calc/Impress 的同类证据（随第二个提交补齐）。

预算定稿与 DOCX `<w:br/>` 决定见 `docs/r3/d1/budgets.md`。
