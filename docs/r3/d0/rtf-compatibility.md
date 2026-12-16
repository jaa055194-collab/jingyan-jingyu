# R3 D0 旧 RTF 兼容现状与验收证据（rtf-compatibility）

- 记录日期：2026-12-16（Asia/Shanghai）。执行角色：`format-research`。未修改任何 RTF 生产代码。
- 排单要求：`技术路线与排单交接` D1 末句“旧 RTF 按原格式读及下载”（306 行）；`实施排单:111` 的 D0 验收含“旧 RTF 兼容”。
- 结论一句话：**今天的 RTF 不是文档引擎格式，而是 `save_file` 的受限文本文件类型（ASCII RTF 信封，≤256 KiB）。“读”= 按原字节读回（Agent `read_file` 文本或 owner-files HTTP 内容路由），“下载”目前只有宿主 HTTP 内容路由，client_flutter 没有 owner-files 客户端/下载入口。D0 应把它登记为“原样保留 + 不重写、不迁移、不转 DOCX”的兼容项。**

## 1. 现状：今天 RTF 在代码里到底是什么

| 环节 | 实现位置 | 规则 |
|---|---|---|
| 工具声明 | `apps/host/lib/src/composition/agent_write_tools.dart:296-320` | `save_file`，tier=write（需审批），只存 UTF-8 文本到 owner 附件库；`text` 上限 256 KiB；MIME 列表含 `application/rtf`，并要求 `.rtf` 名、`{\rtf1` 开头、`}` 结尾、ASCII 信封、非 ASCII 用 `\uN?` |
| 服务层校验 | `apps/host/lib/src/agent/agent_owner_files.dart:143-151,390-409` | `allowedMimes` 含 `application/rtf`；RTF 必须 `.rtf` 名、前 6 字节为 `7b 5c 72 74 66 31`（`{\rtf1`）、末字节 `0x7d`（`}`）、全部字节 ≤0x7f，否则 `invalidArgument/invalid RTF owner file`；注释明确原始非 ASCII UTF-8 正文在不同 Word 版本/代码页不可移植 |
| 大小与配额 | 同上 `:49-65` | 默认 `maxContentBytes=256*1024`、`maxReadBytes=256*1024`、每 owner 64 MiB/100 文件、每 run 8 次、列表上限 50 |
| 存储 | 同上 `:198-252` | 走附件上传（initiate → chunk → complete，带 SHA-256），`kind='text'`，`conversation_id` 为空；`owner_files` 表保存加密文件名、mime、size、runId、幂等键 |
| Agent 读回 | `apps/host/lib/src/composition/agent_read_tools.dart:559-596` | `read_file` 返回 `attachmentId/name/mime/size/text`（`utf8.decode`）；`list_files` 只返回元数据（:525-557） |
| 字节下载 | `apps/host/lib/src/agent/agent_owner_file_routes.dart:8-10,53-71` | `GET /api/v1/owner-files/{attachmentId}/content` → `{attachmentId,name,mime,size,sha256,dataBase64}`；鉴权按 principal，只读本人文件；`GET /api/v1/owner-files` 列表不含 `dataBase64` |
| 附件读回层 | `apps/host/lib/src/messages/attachments.dart:1050-1109` | `readOwnTextContent`：mime 白名单含 `application/rtf`、必须有界（默认 256 KiB，最大 1 MiB）、SHA-256 校验、按 size 有界读 blob |
| 路由挂载 | `apps/host/lib/src/agent/agent_event_bus.dart:63` | `mountAgentOwnerFileRoutes` |
| 模型侧提示 | `apps/host/lib/src/agent/agent_core_supervisor.dart:290-298,405-417` | 暴露 `save_file` 时明确要求“用 `application/rtf` + `.rtf` 名，非 ASCII 用 `\uN?`，不得声称生成了二进制 `.docx`”；`write` 到 `.doc/.docx/.rtf` 被拦截并导向 `save_file` |
| 历史 | PR #415（merge `6268097e`） | `b475eb8e`（2026-12-12，owner 文件库与工具）、`d342c1d0`（2026-12-15，把 `application/rtf` 加入允许列表并提示模型）、`e9027d2e`（2026-12-15，RTF 信封/ASCII 强校验与 loop-safe 提示） |

也就是说：**RTF 在这里是“Word 可打开的 ASCII 文本信封”，不是 OOXML，也不经过任何解析/渲染。** 仓库内没有 RTF parser/renderer，`apps/host` 与 `packages` 中的 RTF 相关代码只有上面这些校验与提示（grep 全仓结果）；`pub.dev rtf@0.1.0` 也只是创建器，不解决读取。

## 2. 现有测试证据（可直接作为 D0 兼容证据引用）

| 测试 | 覆盖点 |
|---|---|
| `apps/host/test/agent_owner_files_test.dart:132-160` | RTF 保存并按原字节读回：`{\rtf1\ansi\u20013?\u25991?}`（中文以 `\uN?` 表示），`utf8.decode(read.value.bytes) == text` |
| 同上 `:162-190` | 拒绝：`.docx` 名 + RTF 内容、非 RTF 正文 `plain text`、含原始中文的 `{\rtf1 中文}`（非 ASCII） |
| `apps/host/test/agent_write_tools_test.dart:1366-1377` | `save_file` 接受 `application/rtf`，`owner_files` 行 mime 正确 |
| `apps/host/test/agent_core_supervisor_test.dart:106-137` | 系统提示包含 `application/rtf`、`save_file`、`.rtf filename` 等 |
| `apps/host/test/agent_owner_files_test.dart:280-340` | owner-files 路由：列表不含 `dataBase64`、内容路由 base64 原样返回、他人读取/删除 404、limit 上限 400 |
| `apps/host/test/agent_read_tools_test.dart`（`read_file` 用例） | Agent 文本读回通道 |

**运行缺口（如实记录）**：本次未重跑上述 host 测试。Lead 反馈 host 测试在本机需要下载 sqlite3/onnxruntime 原生资源（`release-assets.githubusercontent.com`），下载超时导致无法本地运行。因此本文件把“源码契约 + 已有测试”作为证据，运行验证状态标为**待补（host 原生资源可达后重跑 `dart test` 的相关用例）**。

## 3. D0 样件核验（Lead 生成的兼容样本）

对象：`apps/client_flutter/evidence/r3/batch0/D0/samples/legacy.rtf` 与 `inputs/legacy-rtf.json`、`manifest.json`。
校验脚本：`docs/r3/d0/research/verify-legacy-rtf.mjs`；结果：`docs/r3/d0/research/raw/legacy-rtf-check.json`。

- 172 B，SHA-256 `6250c7424c61485e3086b81a0ef99874c4091095a2b133890ad5e7f42028acff`，与 manifest 的 `bytes`/`sha256` 完全一致（`manifest.json:110-118` 标为 `kind: rtf-legacy`，`generatedBy: existing host RTF envelope contract`）。
- 通过宿主契约四项：`.rtf` 名、`{\rtf1` 头、`}` 尾、ASCII-only（非 ASCII 字节数 0）。
- 11 个 `\uN?` 转义解码为 `公司汇报` 与 `项目：完成案例`（`{\rtf1\ansi\ansicpg1252…}` 信封保留）。
- `inputs/legacy-rtf.json` 的 `text` 与样件逐字节一致；`mime=application/rtf`。

这份样件适合作为 D0 的“原格式读/下载”基准：同一 SHA-256 在保存、读回、下载三条路径上应保持一致。

## 4. 边界与风险（D0/decision.md 必须写明）

1. **不是新格式**：五格式引擎（DOCX/XLSX/PPTX/HTML/Markdown）不包含 RTF；`create_document`（D2/G4a）不得接受 RTF kind，也不得把 RTF 转 DOCX。旧 RTF 只能走现有 `save_file` 路径。
2. **读取是字节原样返回，不是解析**：`read_file` 把 RTF 当 UTF-8 文本返回（ASCII 子集因此安全）；它不做 `\uN?` 解码、排版或预览。若 UI 要“预览 RTF 内容”，那是新需求，不在 D0。
3. **下载通道只有宿主 HTTP**：当前 `apps/client_flutter/lib` 中没有 owner-files API/页面/下载实现（grep `ownerFile|owner-files|OwnerFile` 无命中）。浏览器插件也只处理 DOCX/XLSX/PPTX（`work-modes/src/main.js` 与 `engine.js:107` 只接受这三类）。所以“旧 RTF 按原格式下载”今天只能由宿主路由提供；客户端下载入口若需要，应在 D2 或后续排单中补齐。
4. **大小限制**：保存/读回默认 256 KiB；`readOwnTextContent` 上限 1 MiB。RTF 不适用于大二进制文档，D2 的 `save_file` 256 KiB 文本上限继续保留（`技术路线与排单交接:312`）。
5. **不伪造 DOCX**：系统提示已禁止声称生成 `.docx`（`agent_core_supervisor.dart:290-298`）；D0 决策记录应保留这一“RTF 仅 Word 可打开文本”的表述，避免把 RTF 当 DOCX 交付。
6. **样本为 ASCII 信封**：原始非 ASCII UTF-8 正文在 Word 各版本/代码页不可移植（`agent_owner_files.dart:391-393`），因此旧文件若含原始中文 UTF-8，读取/下载可以原样进行，但保存新 RTF 仍会被拒绝；这个差异需在验收用例中体现。
7. **许可与依赖**：RTF 路径不引入任何新依赖；`rtf@0.1.0`（BSD-3，Flutter 依赖、只创建）未被采用。

## 5. 建议的 D0 验收用例（待环境可达后执行）

1. 用 §3 的 `legacy.rtf` 走 `save_file`（`application/rtf`、`.rtf` 名）→ `read_file` 文本与原文一致 → `GET /api/v1/owner-files/{id}/content` 的 `dataBase64` 解码后 SHA-256 仍为 `6250c742…`、mime/size 不变。
2. 负例：`.docx` 名 + RTF、无 `{\rtf1` 头、缺 `}` 尾、含原始中文 UTF-8、超过 256 KiB，均应 `invalidArgument` 且不产生附件行（对应 `agent_owner_files_test.dart:162-190`）。
3. 权限：他人 attachmentId 读取/删除返回 404；列表不泄漏 `dataBase64`（对应 `agent_owner_files_test.dart:280-340`）。
4. 在 Word（以及如可行 LibreOffice Writer）中打开样件，确认中文经 `\uN?` 正确显示；记录“原格式下载”= 字节不变，而非格式转换。
5. host 测试在原生资源可下载的环境重跑，并记录命令与结果；在此之前状态为“源码与已有测试证据，运行待补”。

## 6. 给 Lead 的开放问题

1. “下载”是否需要在 client_flutter 增加 owner-files 下载入口？若需要，属于 D2 交付还是本 D0 的兼容缺口？
2. D2 的工具输入声明中是否需要显式拒绝 `kind=rtf`，并把旧 RTF 的重定向说明写入工具描述（防止模型用 `create_document` 生成 RTF）？
3. 是否要把 §3 的 RTF 样件与 SHA-256 纳入 D2 的回归样例（与五格式 samples 同一 manifest 管理）？
4. 旧 RTF 是否需要预览（纯文本预览即可，还是 Word 渲染预览）？当前没有任何渲染实现。
