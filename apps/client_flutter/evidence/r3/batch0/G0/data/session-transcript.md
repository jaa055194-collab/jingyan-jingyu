# G0 私有构建 · 官方 DSH Web 会话记录（x86_64 模拟器，宿主浏览器驱动）

会话 ID `session-8d52bde6-678e-4b85-a460-ec3383d76c77`，工作区 `/root/workspace`，
模型路由 `magpie` / `deepseek/deepseek-flash`（本机 OpenAI 兼容网关，经 `adb reverse` 暴露）。
事件取自 guest 内 `~/.dsh/sessions/.../session.v4.jsonl.zstd`，已裁剪系统提示与重试事件。

| 序号 | 角色 | 内容 |
|---|---|---|
| 1 | user | 第一轮：请只回复四个字：收到一 |
| 2 | assistant | 收到一 |
| 3 | user | 第二轮：请只回复四个字：收到二 |
| 4 | assistant | 收到二 |
| 5 | user | 第三轮：请使用文件读取工具读取工作区里的 note.txt，并只回复该文件的第一行内容。 |
| 6 | tool-call | read {"file_path":"/root/workspace/note.txt","limit":1} |
| 7 | tool-result | <path>/root/workspace/note.txt</path> <type>file</type> <content> 1: g0-note-line-1  (Showing lines 1-1 of 2. Use offset=2 to continue.) </content> |
| 8 | assistant | g0-note-line-1 |
| 9 | command | permission  read-only |
| 10 | command-done | success :: preset read-only |
| 11 | user | 第四轮：请在工作区创建文件 g0-out.txt，内容为 g0-approved-write，完成后只回复：已写入。 |
| 12 | tool-call | write {"file_path":"/root/workspace/g0-out.txt","content":"g0-approved-write"} |
| 13 | tool-result | Error: [sandbox: file access denied under read-only mode] [sandbox: escalation available — retry this exact operation once with sandbox_permissions (the narrowest wider mode that suffices) + justification; the approval prompt asks the user] |
| 14 | tool-call | write {"file_path":"/root/workspace/g0-out.txt","content":"g0-approved-write","sandbox_permissions":"workspace-write","justification":"需要写入工作区文件 g0-out.txt 以完成用户请求。"} |
| 15 | approval-asked | write :: escalate sandbox to workspace-write: 需要写入工作区文件 g0-out.txt 以完成用户请求。 |
| 16 | approval-decided | allowed-once |
| 17 | tool-result | <path>/root/workspace/g0-out.txt</path> <type>file</type> <content> Created file </content> |
| 18 | assistant | 已写入。 |

## 读回

- 只读工具：`read` `/root/workspace/note.txt`（limit 1）→ `1: g0-note-line-1`。
- 写入：只读模式下首次 `write` 被拒（`[sandbox: file access denied under read-only mode]`），
  随后带 `sandbox_permissions: workspace-write` 与理由重试，触发 `approval/asked` → `approval/decided: allowed-once`，
  工具结果 `Created file`；guest 内 `/root/workspace/g0-out.txt` 内容为 `g0-approved-write`（17 B）。
- 会话统计（官方界面显示）：4 轮 7 步，约 88.2K tok，缓存命中 85%，约 220 tok/s。
