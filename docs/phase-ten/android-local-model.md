# Android 本机小模型：内置运行时与权重管理

## 范围与当前状态

本切片把 **Android 设备资源** 与既有「宿主同机 OpenAI 兼容服务」分开：

- 仓库内 `packages/jingyu_llama_android` 以 Dart FFI + C++ 直接封装固定归档中的 llama.cpp b8201；支持 Android ARM64 / API 26+，当前不提供 x86_64 原生推理。每次生成创建独立 context/sampler，不保留跨回复或账号的 KV 状态；包装层不写 prompt/path/token 日志。
- 设置 →「手机本机模型」提供权重下载、完整性校验、原生加载与试运行、显式本机/远程切换、替换和卸载。
- `AndroidPrivateModelApi` 在本机已选择时调用共享 `AndroidLocalModelController`；失败直接报错，不把同一条私密消息静默重试到远程 HTTPS。
- 不启动 HTTP 服务，不把 GGUF 字节经 MethodChannel 传输，不把宿主 bearer 或 API key 用于模型下载，不播放音频。
- 既有宿主 `/model-providers/local/*`、`chatFast` 和 deepseek-flash 设置保持原样。

**当前不是完整首次使用闭环**：现有 `AndroidPrivateAiChatController` 在调用注入的 `generate` 之前仍要求私聊记录中存在远程 HTTPS endpoint/model/key。本票为避开同时进行的全离线工单，没有修改它的 route/controller/port。因而已经配置过远程私聊的设备可以在运行时切换本机；完全没有远程配置的新设备仍需等全离线工单合并后，给 controller 增加明确的本机配置分支。宿主 B1/chatFast 也尚未迁移到手机；若需要该能力，必须另做有 owner/device/AI/model digest 绑定、deadline 和 token usage 的认证设备推理桥，不能用手机 loopback 冒充宿主本机服务。

## 权重生命周期

1. 唯一内置目录项是 Qwen2.5 0.5B Instruct Q4_K_M，固定 revision、491400032 字节和 SHA-256；不能接受用户任意 URL。
2. ARM64 检查通过后，下载前要求「权重字节数 + 128 MiB」可用空间。
3. HTTPS 直连、正常 CA 校验、无代理/凭据/压缩/自动重定向；仅允许有限次数的 Hugging Face HTTPS 跳转。连接、响应头、流空闲分别限时，15 分钟绝对期限覆盖所有跳转与正文；取消会关闭流并删除 `.part`。
4. 流式写入 `.part`，独立核对精确字节数和 SHA-256；原生加载前还检查 GGUF magic。失败保留旧文件和旧选择。
5. 下载成功 **不选择模型**。只有原生加载和固定 `OK` 试运行成功后才写入 selection。
6. 文件下载期间旧模型仍可用；原生切换/激活新模型时才释放旧 context 和旧模型，避免同时常驻两个大型模型。文件替换沿用 `.old`/原子 manifest 提交。
7. 卸载先清 selection，再停止/释放原生模型，最后删除权重；远程配置保留。
8. 重启先恢复缺失主文件对应的有效 `.old` 恢复副本，再清理临时文件；每次本机回复前重新核对 selection、文件大小和 SHA-256，缺失/损坏/不可读均 fail closed，不转云端。本机私聊首次使用时懒加载，不需要先打开设置页。

## 许可

- llama.cpp 的 MIT 全文与来源包归属：`apps/client_flutter/assets/licenses/llama_runtime.txt`。
- Qwen Apache-2.0 全文：`apps/client_flutter/assets/licenses/qwen2.5.txt`。
- 页面「许可与来源」离线读取这两个打包资产；仓库登记见 `THIRD_PARTY_NOTICES.md`。
- GGUF 不随 APK 预装；模型许可独立于 llama.cpp 运行时许可。

## 验证证据

- 新 Dart/Flutter 测试覆盖 catalog 固定性、下载/大小/哈希/取消/空间/替换/删除/恢复、原生路径/GGUF 检查、超时/输出上限/取消/并发、canary 后才选择、重启恢复、无私聊云端 fallback、页面确认与许可读取。
- `flutter analyze --no-pub` 在本功能页修正后为 `No issues found`；最终以工单完整运行记录为准。
- Before/After：`apps/client_flutter/evidence/android-local-model/{before,after}/local-model-page.png`。两者均为真实生产页面的 390×844、DPR 1、浅色主题、文本缩放 1、相同 CJK/图标字体和首次未安装 fixture。Before 页面 blob 已核对与实时 main `4749d65f31b5bc0e7a36c27854b98cd5eb6466e4` 相同；After 为本工单页面。它们是 Flutter 实际渲染捕获，不是 native 真机截图。
- 适配捕获：`after-narrow/`（320×700）、`after-landscape/`（844×390）与 `after-dark/`（390×844、深色、字体 1.3）；逐张检查无空白/横向裁切。长页面底部内容按设计可继续滚动，截图不把视口底部误称为全部内容已显示。
- 外部 Hugging Face 元数据直连在本机 20 秒超时；没有把这次失败写成真实权重下载成功。

## 明早真机验收（不可由 Windows 单测替代）

1. ARM64 真机安装后，打开设置 →「手机本机模型」；确认运行时加载、许可页面和未下载状态。
2. 真实下载固定 GGUF，核对进度、大小、SHA-256、断网/取消/重启恢复和低空间拒绝。
3. 原生加载与 `OK` 试运行；记录冷/热加载、首 token、生成速度、峰值内存、发热与停止/重载稳定性。
4. 在已经配置过远程私聊的记录上切本机，断网后完成一条本人 AI 私聊，确认没有 `/chat/completions` 请求；失败后确认没有云端重试。
5. 替换校验失败保留旧模型；卸载后释放内存并回收磁盘；切回远程保留原配置。
6. 锁屏、退后台、账号切换、进程被杀后的 selection 和原生资源状态。
7. 全离线工单合并后补「零远程配置的首次本机私聊」验收；宿主 B1/chatFast 不在本切片已验证范围内。
