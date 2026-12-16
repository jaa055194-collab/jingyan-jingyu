# R3/B0 · D0 五格式引擎取舍与样件 — 证据

本目录是 D0 的机器可读证据与样件；决策记录在 `docs/r3/d0/decision.md`。

## 内容

| 路径 | 内容 |
|---|---|
| `manifest.json` | 五格式 + 旧 RTF 样件的字节数、SHA-256、确定性、估算上界、预览字段 |
| `inputs/*.json` | 样件 IR 输入（`legacy-rtf.json` 为旧 RTF 信封样本） |
| `samples/sample.docx` | DOCX 样件（标题/一级标题/正文/编号列表、中文、转义） |
| `samples/sample.xlsx` | XLSX 样件（2 表、前导零、等号文本、数字、公式无缓存值） |
| `samples/sample.pptx` | PPTX 样件（3 页中文标题+要点、16:9） |
| `samples/sample.html` | HTML 样件（受限块、CSP、转义 `<script>` 文本） |
| `samples/sample.md` | Markdown 样件（原文逐字节保留） |
| `samples/legacy.rtf` | 旧 RTF 兼容样本（ASCII 信封，11 个 `\uN?` 转义） |
| `interop-report.json` | 独立 Python 读回/修改再保存报告（python-docx / openpyxl / python-pptx / lxml） |
| `bench-vm.json` | Dart VM、每场景独立子进程的时间/字节/取消/RSS |
| `bench-aot.json` | Windows x64 AOT 可执行文件（`dart compile exe`）、同场景结果 |

## 复现

```powershell
cd packages/jingyu_documents
dart run tool/generate_samples.dart        # 重写本目录 samples/ inputs/ manifest.json
python -X utf8 tool/verify_samples.py      # 重写 interop-report.json
dart run tool/bench.dart                   # 重写 bench-vm.json
dart compile exe tool/bench.dart -o build/d0_bench.exe
build/d0_bench.exe                         # 重写 bench-aot.json
```

## 样件摘要（与 `manifest.json` 一致）

| 格式 | 文件 | 字节 | SHA-256 |
|---|---|---:|---|
| docx | `samples/sample.docx` | 4,605 | `1ead27a7e1b25ea42d53046e3415daf4dc346ae436958c0d050d5f168d2a217e` |
| xlsx | `samples/sample.xlsx` | 4,158 | `f6986647dd62bf9c719ea5b01b905aca03a8408959250710e692d2c3a035b29b` |
| pptx | `samples/sample.pptx` | 10,137 | `80629601ad829b9bb91765399084865409be0f8f33d2890359b148ac6a04454a` |
| html | `samples/sample.html` | 1,966 | `87b0211c5d503628272543902a6a74482502a55aa5467f70659a5d0214d1e453` |
| markdown | `samples/sample.md` | 244 | `6f187b1eb8a4bbcc82e8bd701c35bac74d185c31526d718cbe2c411df442ae9e` |
| rtf-legacy | `samples/legacy.rtf` | 172 | `6250c7424c61485e3086b81a0ef99874c4091095a2b133890ad5e7f42028acff` |

两次生成字节一致；五格式的实际输出均不超过 `manifest.json` 的估算上界。

## 已验证 / 未验证

- 已通过：`zipfile.testzip()`、条目/路径/重复/宏/外部关系检查、全部 XML 解析；python-docx 1.2.0 读回并追加段落保存；openpyxl 3.1.5 读回（`001`、`=保持文本` 保持字符串，公式读为 `=…`，无缓存 `<v>`）并修改保存；python-pptx 1.0.2 读回 3 页并修改保存；HTML 标签/CSP/转义检查；Markdown 字节相等；旧 RTF 信封与 `\uN?` 解码检查。
- 补充：`docs/r3/d0/office-com-evidence.md` 记录 writer 用真实 Microsoft Office COM 对扩展样件做只读打开（Word/Excel/PowerPoint 均通过）；不是最终样件的视觉验收，且 Lead 的最终样件 COM 重试间歇性失败未计证据。
- 未验证：LibreOffice 打开、最终五件套样件在 Office 中的修改再保存、Android 真机/模拟器 AOT、旧 RTF host 测试（本机 native assets 下载超时）。详见 `docs/r3/d0/decision.md` §7–§9。
- 取消：AOT 在收到首块（512 B）后取消分别 1.59 ms（DOCX）/1.88 ms（XLSX），抛 `DocumentCancelledException`。
