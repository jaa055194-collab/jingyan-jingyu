# 对话 / 工作 / 开发模式与 Mini 文档引擎设计

> 状态：需求与兼容性设计基线；宿主升级范围已于 2026-12-07 获需求方允许，本工单实现。原始需求保存在内部工单，公开仓库不复制私聊原文或链接。
>
> 本文先固定可观察行为、边界和验收口径，再记录开源参考与选型；不把参考资料当成新的产品需求。

## 1. 目标与不变量

### 1.1 用户目标

1. AI 私聊输入区左下提供胶囊模式选择：`对话模式 / 工作模式 / 开发模式`。
2. 对话模式完全沿用现有人格、历史和回复链路，不附加办公或开发提示。
3. 工作模式只在当前会话临时附加办公技能，能制作、修改并预览真实 `.docx`、`.xlsx`、`.pptx` 文件。
4. 开发模式只在当前会话临时附加程序开发与网页制作技能。
5. 以现有 `.jingyu-plugin` 包导入，复用包校验、权限审批、slot、沙箱和 SDK，不建立第二套插件框架。

### 1.2 不变量

- **人格优先**：模式附加提示位于既有人格之后，不能替换人格、行为约束或安全策略。
- **默认零改变**：未安装、未启用、停用、卸载插件，以及选择对话模式时，现有请求与界面行为保持不变。
- **会话级、非持久注入**：切换会话即恢复默认；模式不写入人格，不改变其他会话，不同步为全局设定。
- **用户确认文件动作**：文档只在用户明确操作时创建、覆盖、导出或发送；禁止后台上传，宏和外部链接不执行。
- **诚实能力**：近似预览不冒充 Office 完整保真；纯文本编辑不冒充复杂排版编辑；未接宿主能力时不显示虚假成功。
- **AC-12 隔离**：不改生图开关、图片生成/审批/投递、宿主控制面或其追踪矩阵，不新增 `/画图` 入口。

## 2. 交互与状态设计

### 2.1 模式胶囊

- 位置：私聊输入区左下，在既有附件/语音动作之前，不挤压发送按钮。
- 控件：单一胶囊按钮显示当前模式；点按打开三个互斥选项，选中项同时有文字和勾选状态，不只靠颜色区分。
- 默认：`对话模式`。工作、开发模式显示一行短说明，明确“仅本次会话附加能力”。
- 状态：覆盖默认、展开、选中、关闭、加载失败、宿主不兼容、插件停用后的恢复；触屏目标至少 48dp，支持屏幕阅读器与系统字号。
- 忙碌：正在生成时允许查看模式，但当前请求固定使用发送时的快照；切换不会改写已在生成的请求。
- 会话切换、账号切换、锁屏、插件停用或卸载：清除附加模式并回到对话模式，不遗留临时提示。

### 2.2 文档工作台与对话预览

1. 用户在工作模式要求制作文档，或从工作台选择新建/导入。
2. AI 产出结构化文档草案；引擎把草案生成真实 OOXML，而不是把 HTML 改扩展名。
3. 对话消息显示文件名、格式、大小和只读预览入口；预览渲染为受控文本/表格/幻灯片，不执行宏、脚本或外部关系。
4. 用户修改文本/单元格/幻灯片文字后重新导出；复杂对象保持原包条目，无法安全编辑的对象明确标记只读。
5. 保存到系统文档选择器或发送到当前会话均需显式点击；失败保留草案，不清空输入。

## 3. Mini 引擎边界

### 3.1 第一版格式能力

统一采用版本化 JSON 中间模型（IR）：AI/工作台修改 IR，成熟开源库生成真实 OOXML；预览和文件来自同一 IR。首版只承诺反复修改本插件产物及受控模板，不承诺任意 Office 文件自由编辑。

| 格式 | 新建 | 修改 | 对话内预览 | 明确不含 |
|---|---|---|---|---|
| DOCX | `docx` 从 IR 生成标题、正文、列表 | 自有 IR 再生成；受控 `{{占位符}}` 模板用 `patchDocument` | `docx-preview` 对真实 DOCX 近似渲染 | 任意复杂文档无损编辑、完整分页、修订、宏 |
| XLSX | SheetJS CE 从 IR 生成文本/数字工作表 | 读取受支持 XLSX，修改单元格后写出 | 自制有界只读表格 | 公式自动重算、完整 CSS 样式、图表/透视表、宏 |
| PPTX | PptxGenJS 从 slide IR 生成标题与要点 | 修改本插件 slide IR 后重新生成 | 同一 slide IR 的 HTML 设计预览 | 任意 PPTX 读取编辑、母版全保真、动画、SmartArt、宏 |

### 3.2 引擎分层

```text
模式/技能（只生成结构化意图）
        ↓
OOXML Mini Engine（版本化 IR + 成熟生成/读取库）
        ↓
真实 .docx / .xlsx / .pptx 字节
        ↓
近似只读预览 → 受控 WebView 文本/表格/幻灯片
        ↓
显式保存 / 发送到会话（需要宿主文件桥）
```

- DOCX/XLSX 输入按不可信 ZIP 处理：限制路径、条目数、解压大小和预览行数；DOCX 只接受受控模板补丁，PPTX 不宣称可解析任意文件。
- 自建表格和幻灯片预览使用 `textContent`/节点创建；`docx-preview` 在禁外链导航、禁下载、禁新窗口的现有沙箱内运行，不执行宏或外部关系。
- 新建与再次生成均走同一版本化 IR；XLSX 单元格修改、DOCX 受控模板补丁保留库支持的原部件，无法支持的修改明确拒绝。
- 不支持旧二进制 `.doc/.xls/.ppt`，不改名伪装，不调用在线转换服务。

## 4. 技能组织

| 模式 | 附加内容 | 输出约束 |
|---|---|---|
| 对话 | 无 | 与原聊天完全一致 |
| 工作 | DOCX、XLSX、PPTX、写作、文案、汇报 | 先澄清交付物；输出结构化草案；真实文件与内容一致；不谎称已保存/发送 |
| 开发 | 需求拆解、程序实现、调试、测试、网页制作 | 沿用现有项目约定；先读后改；补测试；不把不可运行片段称为完成 |

技能采用简短触发规则 + 输出契约 + 检查清单，避免把长篇外部提示无差别塞入每轮对话。外部 skill 只吸收可验证的方法，不复制来源许可不清的文本。

用户可通过插件配置页分别为工作模式和开发模式导入 Markdown 技能文件。导入只读取 1..32768 字节的有效 UTF-8 文本并写入对应模式的提示字段，不执行文件内脚本、命令或链接；切换模式时发送链只读取当前模式的提示，因此上一模式的技能不会继续注入。

## 5. 现有插件系统复用与兼容矩阵

| 需求 | 现有可复用能力 | 当前结论 |
|---|---|---|
| 可导入包 | `plugin_sdk.dart check/pack`、zip 安全校验、权限审批、本地导入 | 可直接复用 |
| 页面与沙箱 | Android 私有 WebView、固定 CSP、插件私有 origin、SDK | 可直接复用 |
| 输入区入口 | `conversation.composer.actions/dock` 与 `PluginSlotView` | 普通 ChatPane 可复用；目标 `AndroidPrivateAiScreen` 没有插件 slot，需由宿主新增紧凑胶囊 |
| 会话级提示 | Host 扩展可注册 `systemPrompt`；bundle 配置 schema 有界默认值 | 插件声明提示，私聊 controller 在发送快照中追加；不改持久化人格 |
| 文档本地生成/预览 | 包内 JS 可离线运行 | 页面内已实现 |
| 导出到安卓文档 | 原生已有显式保存对话框 | 新增 `document.save` 窄桥并复用 ACTION_CREATE_DOCUMENT |
| 对话内预览 | 目标私聊只保存文本 exchange | 新增本机会话预览卡，不写入聊天记录；持久化同步不在本工单 |
| AI 调用文档工具 | 统一 Agent 工具箱已有 | 当前模型供应商未接 tools/tool_choice，本工单仍由用户在插件页生成/修改 |

### 5.1 已确认并实现的宿主接口

1. **模式贡献与消费者**：私聊 controller 保存内存模式；发送开始读取原始选择，提示失效则恢复对话并拒绝本次发送，不静默降级。可用提示追加到人格之后，供远程与本机模型共用。
2. **胶囊宿主锚点**：目标私聊输入区新增紧凑模式胶囊与“文档”入口，不用 280dp dock 冒充。
3. **受限文档桥**：`document.save`/`document.present` 有界字节、MIME/扩展名、必需 OOXML 部件、条目/大小限制；保存复用 ACTION_CREATE_DOCUMENT，不开放路径。
4. **文档消息预览**：目标私聊显示本机会话预览卡；不写入聊天记录，不同步。若要持久化/同步，另立私有记录协议。

这些属于 App 宿主升级，不是 zip 自身能获得的权限。在需求方确认前，只能交付设计、独立 Mini Engine 与可导入工作台草案，不能宣称完整三模式插件可用。

## 6. 开源参考与选型

> 检索日期：2026-12-07。参考项目不代表已审计全部代码；实际内置依赖需固定版本并保留许可证。

| 项目 / 标准 | 可借鉴点 | 本设计取舍 |
|---|---|---|
| [docx](https://github.com/dolanmiu/docx) / [patchDocument](https://docx.js.org/usage/patcher)（MIT） | 从 IR 生成真实 DOCX；对受控 `{{占位符}}` 模板做补丁 | 固定版本采用；不当作任意 DOCX 完整编辑器 |
| [docx-preview](https://github.com/VolodymyrBaydalka/docxjs)（Apache-2.0） | 浏览器把真实 DOCX 渲染为近似 HTML | 固定版本采用；只作只读预览，不宣称 Word 保真 |
| [SheetJS CE](https://github.com/SheetJS/sheetjs)（Apache-2.0，官方 0.20.3） | XLSX 读写与 `sheet_to_html` 数据预览 | 只处理 XLSX mini 子集；公式不重算，样式不冒充 Pro |
| [PptxGenJS](https://github.com/gitbrent/PptxGenJS)（MIT） | 浏览器生成真实 PPTX | 只用于自有 slide IR 生成；不读取任意 PPTX |
| [JSZip](https://github.com/Stuk/jszip)（MIT 或 GPL-3.0，本包选择 MIT） | ZIP 创建、读取和替换，多个库的共同底层 | 随依赖使用；不手搓通用 Office 编辑器 |
| [ECMA-376 / Office Open XML](https://learn.microsoft.com/openspecs/office_standards/ms-oe376) | DOCX/XLSX/PPTX 的 ZIP 部件、XML 与关系模型 | 用于理解边界，不复制规范文本 |
| [Android WebView 文件包含安全](https://developer.android.com/privacy-and-security/risks/webview-unsafe-file-inclusion) | 禁任意文件访问、使用白名单资源加载 | 沿用现有私有 origin 与 WebViewAssetLoader，不打开 file:// |
| [Anthropic skills](https://github.com/anthropics/skills)（相关 Office skills 现为 Apache-2.0） | 文档技能的触发、结构化输出和 QA 清单 | 固定 commit 后提炼流程；其 Python/LibreOffice 脚本不进 Android 包 |
| [Aider](https://github.com/Aider-AI/aider)（Apache-2.0）与 [Aider edit formats](https://aider.chat/docs/more/edit-formats.html) | 局部补丁、diff、测试回滚协议 | 开发模式借鉴检查清单，不引入 Python 或 repo map |
| [github/awesome-copilot](https://github.com/github/awesome-copilot)（MIT） | 程序/网页/文档技能规则组织 | 只精选、改写和核对；不整库注入 |
| [LangGPT](https://github.com/langgptai/LangGPT)（Apache-2.0） | Role/Goal/Rules/Workflow 中文结构 | 只借结构，不覆盖人格或采用夸张开场 |

### 6.1 不选的路线

- 不把完整 LibreOffice / OnlyOffice / Collabora 打进插件：体积、原生集成与授权/维护成本均不符合 mini。
- 不用 Mammoth/HTML 转存冒充 DOCX 修改：复杂格式容易丢失。
- 不依赖 CDN、在线 Office、云转换或远程 MCP：沙箱禁网且文档应可离线处理。
- 不开放 WebView `file://`、任意文件路径、下载监听器或直接 `chat.sendCard`：绕开现有安全边界。

## 7. 需求追踪与验收

审批口径：原始功能为已提出需求；宿主接口新增范围为待确认。以下状态只代表本设计，不代表实现或设备验收通过。

| ID | 要求摘要 | 验收条件 | 当前状态/缺口 |
|---|---|---|---|
| WM-001 | 私聊左下胶囊三模式 | 同一私聊可互斥切换，默认对话；触屏/读屏可用 | 已实现；Flutter widget 通过，真机未验收 |
| WM-002 | 对话模式不变 | 请求人格、历史、模型与未安装插件基线逐项相同 | 已实现；controller 自动化通过，真机未验收 |
| WM-003 | 工作模式临时技能 | 当前发送包含办公技能且保留人格；另会话/停用后不包含 | 已实现；红绿测试通过，真机未验收 |
| WM-004 | 开发模式临时技能 | 当前发送包含开发技能且保留人格；切回对话后无附加 | 已实现；红绿测试通过，真机未验收 |
| WM-014 | 分模式导入技能文件 | 配置页分别导入工作/开发 `.md`；只读有界 UTF-8 文本，不执行脚本；切换后仅当前模式技能进入请求 | 已实现；Flutter 与 controller 自动化通过；真机未验收 |
| WM-005 | 新建真实 OOXML | DOCX/XLSX/PPTX 含必需部件与关系，文本转义，ZIP 可重读 | 已实现；Node/Chromium 测试通过 |
| WM-006 | 修改文档 | 本插件 IR 可重复生成；DOCX 受控补丁与 XLSX 单元格修改通过 | 已实现；Node 测试通过 |
| WM-007 | 对话内预览 | 文档消息可打开受控预览；无脚本/宏/外链执行 | 本机会话预览已实现；真机未验收；持久化同步范围外 |
| WM-008 | 显式保存/发送 | 用户点击后才保存或进入受限预览；失败可恢复 | 保存与预览桥已实现；系统选择器等待不再被普通 10 秒网关超时取消；预览失败仍保留可保存字节；真机未验收 |
| WM-009 | 可导入包 | 现有 CLI check/pack 与真实安装校验通过，权限如实展示 | 1.0.1 包由 Linux CI 校验/重建；真机导入未验收 |
| WM-010 | 生命周期撤销 | 切会话/账号/锁屏/停用/卸载清除模式、会话和临时字节 | controller 内存态已实现；真机未验收 |
| WM-011 | 安全与限额 | ZIP 炸弹、路径穿越、超大文档、恶意 XML/文本均不执行且可控失败 | Mini Engine 与桥校验自动化通过 |
| WM-012 | AC-12 不冲突 | 不改 AC-12 文件、接口、默认开关和验收证据 | 设计与 diff 检查保持隔离 |
| WM-013 | 视觉证据 | 基线与变更 revision 下同视口、主题、状态 Before/After | 配置页 390×844 浅色证据已捕获；见 `apps/client_flutter/evidence/work-modes/before-config-390x844-light.png` 与 `after-config-390x844-light.png` |

## 8. 当前决策点

- **App 宿主升级**：已于 2026-12-07 获需求方明确允许；本工单同步交付插件包与宿主接入。
- **首版保真范围**：按本文的 IR、受控模板和单元格修改范围验收；任意复杂 Office 文件无损编辑需另立大型文档套件任务。
- **实际安卓验收**：需要已授权模拟器/真机；包校验、Node 单测或桌面浏览器截图不能替代设备上的导入、系统保存、WebView 桥和预览。

## 9. 已执行验证与证据（2026-12-07）

| 层 | 命令 / 证据 | 结果 | 边界 |
|---|---|---|---|
| 插件源码 | `npm test`，Playwright 使用本机 Chrome 390×844 | 18 项通过 | 模式、DOCX/XLSX/PPTX、ZIP 安全、文档桥 UI 行为 |
| 运行时依赖 | `npm audit --omit=dev` | 0 vulnerabilities | `image-size` 使用 2.3.0 override；文本产物不读图片 |
| 插件协议 | `dart test test/plugin_bridge_test.dart` 与 `dart analyze --fatal-infos` | 65 项通过 / 无问题 | 只新增受限 document 方法与 scope |
| 插件 SDK | `node --test docs/plugins/sdk/jingyu_plugin_sdk.test.cjs` | 5 项通过 | document.save/present 只包装线契约 |
| Dart 打包 | `plugin_sdk.dart check` / `pack` | 通过；包 sha256 见 PR 描述 | CLI 校验不等于设备导入 |
| Flutter 私聊/桥 | screen、controller、skills、document、gateway、page、native save 定向测试 | 多轮通过，含 25 项模式测试与 OOXML 结构用例 | Widget 测试不是真机系统验收 |
| Android 原生 | Gradle `:app:testDebugUnitTest --tests SaveFileNameTest` 与 Kotlin 编译 | Build successful | 尚未跑真机保存 |
| 视觉 | `apps/client_flutter/evidence/work-modes/before-chat-390x844-light.png`、`after-work-...png`、`after-document-...png` | Before 基线 `53177f7`；After 当前分支；同 fixture/视口/主题 | Flutter widget 渲染，不是真机系统截图 |
| 完整套件 | Flutter 全量、plugin runtime 全量 | 见 PR；Windows 临时目录清理与一次 loopback 传输偶发失败单独复跑通过 | 如有剩余失败逐项记录，不冒充全绿 |

已排除的威胁模型：文档预览只使用受限文本行，不把 OOXML XML/AI 文本注入 `innerHTML`；宏、脚本、外部关系和任意文件路径不执行。仍无法防御 WebView 内核与宿主原生边界之外的既有风险。

## 10. 1.0.1 修复验证（2026-12-10）

Linux CI 使用 Flutter 3.50.0、Dart 3.14.0 与 Node 22 执行，不以本机 Windows 宿主结果冒充：

| 层 | 验证 | 结果 |
|---|---|---|
| 技能导入/模式 | `work_mode_skills_test`、`plugin_config_form_test`、`plugin_page_gateway_test`、`plugin_document_test` | 33 项通过 |
| 文档保存链 | sandbox 定向测试（含超过普通超时仍等待保存、整条消息字符串预算） | 通过 |
| 插件 SDK | `node --test docs/plugins/sdk/jingyu_plugin_sdk.test.cjs` | 通过；文档选择器请求不套用普通超时 |
| 插件浏览器 | `work-modes npm test`（真实 Chromium 390×844） | 通过；覆盖预览失败仍可保存、保存不带预览字段 |
| 可导入包 | `plugin_sdk.dart check/pack` 与 Linux 重建核心条目比较 | 1.0.1 包通过；`THIRD_PARTY_NOTICES` 因 npm 暴露可选许可证差异不计入核心比较 |
| 视觉 | 配置页 390×844 浅色、同一 fixture | Before `985fa54` 与 After 当前分支；见 evidence 文件 |

仍保留的限制：没有 Android 真机/模拟器可用，因此系统文件选择器、Android WebView 和 1.0.1 商店式安装未在设备上验收；模型对话仍不能直接调用 WebView Mini Engine，Word 生成仍由工作台完成。
