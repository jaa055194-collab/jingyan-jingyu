# 实现状态与接续边界

当前主干基线：`b4ab568`，包含 M01（PR #6）、M02（PR #9）与后端基础增量（PR #7）。本分支按用户授权继续实现；这是完整交付中的增量，不能当作全产品已完成。本轮技术审核范围与重点见review-handoff.md；完整产品验收仍未完成。

## 已合并前置

M01 提供 SQLite、事务迁移、Windows 密钥保护、加密列及持久审计。M02 提供持久账号/邀请/设备、生产鉴权、HTTP、初始化与限流。沿用主干实现，不保留第二套账号 schema 或鉴权；早期本票账号原型已移出工作树，避免与主干冲突。

## 本分支增量

- 插件 Agent/MCP 生产激活与跨启动信任持久化：`PluginActivationService` 按安装记录的 sha256 重新读取并校验真实包字节，把 `runtime: dart` 的受信任 Host 扩展与 `runtime: declarative` 的 MCP 会话真正激活，暴露统一工具箱 `tools` / `callTool`；停用/卸载/更新/退出撤销贡献并关闭会话。插件中心与详情页显示无正文激活状态、工具数量与诊断；发布者信任（原始 Ed25519 公钥、撤销 keyId、要求签名）保存到 `<appData>/plugins/trust.json` 并在启动恢复，坏文件显示不可读且不覆盖。模型适配器仍未接入 `tools`/`tool_choice`，工具只能经工具箱 API 调用；未做真机、真实 MCP 服务器与公网市场验收。见 `docs/plugins/12-plugin-agent-mcp.md`。
- Outbox.flush增加每实例single-flight：重叠调用共享首调用的submit/onDropped和report/error，不再并发读取同一head然后删错队首；transient保持显式下一次重试，throw后释放guard。原FIFO/永久失败drop/追加期间继续drain语义不变。12个确定性并发/错误/reentry测试与全client44通过；未接真实持久化/Flutter，callback不得await自身阻塞的flight。
- OutboxItem构造时为JSON map/list建立独立只读容器快照，调用方后改source或试图改items/submit看到的容器不再改变相同clientMsgId的重试内容。ID/time/attempts/restoreidentity保留；custom非容器leaf仍同对象，序列化与校验仍交既有encoder；非JSONcycle用memo保持有限构造，不冒称可序列化。7项snapshot与全client39通过，未接持久化/Flutter/并发flight改动。
- protocol整数解码在double转换前拒绝非finite值，合法JSON `1e999`解析为Infinity后不再toInt抛异常，而返既有invalidArgument。有限整值double仍兼容，不扩展数值范围/序号/schema规则；13新增+原9=22项protocol测试与分析通过。当前无生产decoder调用点，不宣称已证明远程host攻击路径。

- 插件激活期复用受限上下文，保持私有内存状态；能力不可变快照，失败激活/停用后上下文失效。并发激活按实例隔离贡献并预留ID；停用立即撤销上下文，未结束的激活完成后清理资源并防止复活。若激活永不结束，宿主无法强制执行其清理。公开签名不变，不承诺跨重启保存。
- M12 配额与并发许可纯策略，边界测试覆盖；未接入真实上传、清理或备份。
- Migration 200 与 `SqliteMessageStore`：正文 AES-GCM（AAD含消息id）、事务 seq/幂等、分页、设备ack、重启持久化。MessageStore仍是内部可信仓储，权限由服务器成员策略执行。
- 默认宿主提供认证设备ACK接口，重新核对bearer账号与设备、检查当前会话可见性，再调用已有持久存储推进该设备游标；倒序不回退、超出head裁剪。成员检查与写入分开，撤权在途遵C-5；WebSocket、客户端读位点与跨端未读仍未完成。
- 默认宿主提供消息撤回接口：仅发送者本人、发送后 24 小时内、未撤回时成功；成功后正文重加密为 `{"recalled": true}` 占位、`recalled_at` 落库、seq 不变，审计只记消息 id 与会话 id 不含正文。他人消息/非成员/未知消息/超时/重复撤回按 403/404/400 拒绝且不改数据。撤回与审计分属两次数据库写入：若审计插入失败，撤回已生效但请求不报 500（不静默回滚），这是本切片的已知限制。
- 默认宿主提供消息编辑接口：仅发送者可编辑自己的未撤回消息；旧正文以 `message_edits` 加密保存（AAD 绑定 edit_id），当前消息正文更新，差集同步返回新正文；审计只记 edit_id。管理员专用路由可读取旧版本明文（按 decisions A-8），普通成员请求该路由返回 403。
- 默认宿主提供定时消息：POST `.../scheduled-messages` 校验未来时间与成员权限后加密入库（迁移207）；DELETE `.../{scheduledId}` 仅发送者可取消；宿主每30秒投递到点消息，复用消息追加的 `scheduled:<id>` 幂等键保证只写一次；超过24小时未投递的按 B-4 标记 expired 不补发。本项目尚无通知通道，故“未发出”通知未实现。
- 默认宿主提供消息表情回应：`POST .../messages/{messageId}/reactions` 按当前成员权限对可见消息添加/取消同一 emoji（重复切换即取消），`GET` 按同权限列出回应；迁移208按(消息,账号,emoji)唯一存储。回应状态不嵌入差集同步载荷，客户端需另行查询。
- 默认宿主提供全局消息搜索 `GET /api/v1/search?q=...`：按当前账号逐会话校验可见性（含入群历史下界）后解密扫描正文，支持 senderId/kind/from/to 过滤与 limit(1–100)；不返回非成员或入群前正文。因正文加密无法建立明文FTS索引，当前为有界扫描（每会话最多20页×200条），不是高性能FTS实现。
- 默认宿主提供消息置顶：`POST/DELETE .../messages/{messageId}/pin` 按成员权限置顶/取消，`GET .../pins` 列出；迁移209按(会话,消息)唯一存储，单会话最多50条；重复置顶幂等。
- 搜索增加加密盲索引（B）：迁移210存 `message_search_tokens`（仅 HMAC token 与消息 id）与 `search_index_key`（随机密钥经列加密保存）；发送/编辑重建该消息 token、撤回清除。`/search` 先取盲索引候选并解密校验，再以有界扫描补齐；结果带 `mode: blind|scan`。已知边界：token 等值/频率泄露；不替代 FTS，不支持任意子串。
- 收藏基础与搜索：迁移211提供本人私有的文本、链接及文件元数据收藏；标题和自填内容使用绑定owner/id的AAD加密。消息收藏只保存来源引用，创建/列表/`GET /search?type=favorite`均核验当前成员与入群历史，读取实时正文；来源编辑即时反映，撤回或失去成员权限后整项（含标题）不再返回。收藏搜索不依赖消息搜索服务装配。尚未实现收藏本地FTS/盲索引、真实文件内容检索、标签/备注编辑、客户端UI与C-2十分钟物理清理；不宣称完整FR-16或AC-20完成。
- Migration 300 与群成员权限：创建群、列出本人群、owner添加已存在且有效账号；默认历史all，可创建joined历史群。同一事务记录成员及当时消息head+1；服务器同步强制历史下界。
- 默认宿主装配上述持久消息/成员服务，缺少成员策略时拒绝消息读取和发送，不再默认放行。提供认证群创建、列表及成员添加路由；身份只取principal。
- `StorageModule`增加可选迁移列表参数，默认保持M01原样；默认宿主统一应用1/100/200/300，M02自身启动检测已存在迁移不重复执行。
- 收藏专用盲索引：Migration212 `favorite_search_tokens`（只存 token HMAC 与收藏 id，密钥独立行 `favorite-index` 经列加密），`FavoriteBlindIndexService` 与 `FavoritesService` 可选注入；新增/删除维护 token，搜索先取候选解密校验再以全量扫描兜底，保证任意子串召回与既有行为一致（候选满额时可跳过扫描）；消息引用类只索引标题、正文以实时来源为准。
- 附件上传与内容提取：Migration213 `attachments`/`attachment_uploads`/`attachment_upload_chunks`；`AttachmentService` 分片顺序上传与断点续传、声明大小与 sha256（流式校验）后落 blob 到媒体目录、正文抽取加密存 `extracted_text`、owner 或会话成员可见读取、owner 删除；`AttachmentTextExtractor` 支持文本类（html 去标签/实体、json/xml、1MiB 上限），二进制/PDF/DOCX 等如实标 unsupported；`AttachmentsModule` 提供五条认证路由并加入默认宿主。限制：对外分片 512KiB 适配 1MiB JSON；单附件≤128MiB、正文抽取仅≤4MiB；M12 真实配额/磁盘探测未接线（默认按充足，仅限制每账号 pending 上传数=3）；媒体 blob 按 FR-62 明文落盘，仅抽取文本加密。
- 客户端本地索引：`jingyu_client_kit` 新增纯 Dart `LocalSearchIndex`（账号隔离正向+倒排、增改删、AND 候选+contains 复核、会话过滤/limit/seq 排序、单 CJK 字与 Latin 子串、清除账号、JSON 快照导入导出）；未接入 M11 Flutter 外壳（PR #8 未合并），落盘加密由外壳负责。
- 附件消息与文件搜索：`AttachmentService.assertSendable` 校验消息引用的附件属于发送者本人且上传时绑定同一会话（他人附件/跨会话/未知/非法引用拒绝，成员与历史由发送处策略判定）；`GET /search?type=file` 仅在本人自有附件内按已抽取正文做包含匹配并返回片段（他人不可见）。
- 收藏标签与备注：Migration214 为 `favorites` 增加加密的 `tags`（JSON 数组）与 `note` 列；`FavoritesService` 创建时校验（≤20 标签、每个≤50、备注≤2000字符）并加密落库，列表返回 tags/note，搜索匹配标签/备注；`GET /favorites?tag=` 大小写不敏感按标签过滤；`PATCH /favorites/{id}` 仅本人可整体替换标签/备注（null 清空）并尽力重索引。
- 群公告：Migration305 为 `social_conversations` 增加加密 `announcement` 列；`ConversationService.setAnnouncement/getAnnouncement` 仅群主可设置/清空（≤2000字符）、成员可读、非成员拒绝；认证 `PUT/GET /conversations/{id}/announcement` 已挂默认宿主。
- 群成员列表：认证 `GET /conversations/{id}/members` 供当前成员列出成员（accountId、是否群主、加入时间）；非成员 404、匿名 401；身份只取 principal。
- 客户端本地消息缓存：`jingyu_client_kit` 新增纯 Dart `LocalMessageCache`（按账号/会话/seq 有序、同身份编辑覆盖、冲突身份拒绝、深不可变正文、撤回终态、分页、账号隔离、版本化快照原子导入导出）；旧页和旧快照不复活已知撤回正文，损坏快照不清空现有数据。不落盘，加密持久化与服务端授权由外壳负责。
- 插件包安全校验：`jingyu_client_kit` 新增纯 Dart `validatePluginPackage`（基于 archive 解压校验 + crypto sha256 完整性；zip-slip/zip-bomb/条目数/体积/压缩比/重复/符号链接/清单严格解析/JSON 深度；不读文件系统、不改既有插件接口），附契约测试；未接入 M11 安装 UI 与真实签名。
- 插件运行时内核：新增纯 Dart `jingyu_plugin_runtime`（`plugin_loader` / `plugin_manager` / `plugin_sandbox`）与 `jingyu_protocol` JSON-RPC 2.0 能力桥（严格编解码、方法/scope/slot 目录、大小/深度限制），`jingyu_client_kit` 增加 `extractPluginPackage` 有界流式安全解包。实现 bundle 字节→校验→解包→bundle 解析→运行期描述；安装/更新/启停/卸载/配置的权限审批、依赖检查与状态快照持久化接口；每插件独立 origin、CSP、默认禁网、方法 scope、限流、超时与无正文审计的沙箱策略与能力桥。各包 `dart analyze --fatal-infos` 无问题；`jingyu_protocol` 60 项、`jingyu_client_kit` 309 项（含插件解包 16 项）、`jingyu_plugin_runtime` 127 项（含 e2e 3 项）测试通过。未实现 Flutter WebView 平台适配器/UI、安装 UI、私有市场、HMR、动态生成与真实签名；WebView 0day 与宿主 Dart 插件信任是残余风险；本切片不等于完整 M11 验收。
- 插件界面与私有市场：`jingyu_plugin_runtime` 新增纯 Dart `PrivatePluginMarket`（本地市场目录模型：严格快照、同 bundleId 版本递增替换、依赖未装可先入库、store 失败回滚）与 `plugin_versions`（与 `PluginManager` 一致、基于 `pub_semver` 的版本比较）；`apps/client_flutter` 新增插件中心（已安装列表/启停/详情/卸载、安装与更新预览的权限审批、包文件落盘）、设置页「插件」分区与设备本地私有市场（加入/安装/更新/移出，不联网），界面使用 v2 设计系统（`lib/ui`）。`PluginManager` 的权限审批、版本与依赖规则全部复用，安装/更新成功后保存包字节 `<sha256>.jingyu-plugin`。未实现 WebView/Dart 运行适配器与 slot 渲染——启用状态不代表插件已在运行；私有市场为单设备本地目录，未实现私有 Git/局域网索引与签名验证。
- 朋友圈（FR-26/FR-27）：Migration 310 新增 `moments`/`moment_topics`/`moment_likes`/`moment_comments` 与单调 `moment_seq`；`MomentService` 服务端判定 self/friends/all 可见性（好友=双向好友、任一方向拉黑即不可见；停用作者不出现在信息流），发布/删除本人动态、点赞/取消、评论增列删（仅评论本人可删）、话题标签（≤5×30）与有界话题过滤；feed 的 `commentCount` 与可见评论列表同口径（停用作者评论既不计也不列出）；正文/话题/评论 AES-GCM 加密（AAD 绑定作者与实体 id），审计只记 action/ids。认证路由 `GET/POST /moments`、`DELETE /moments/{id}`、`POST|DELETE /moments/{id}/likes`、`GET|POST /moments/{id}/comments`、`DELETE /moments/{id}/comments/{commentId}` 已挂默认宿主。客户端 `MomentsScreen` 接入主导航「动态」（原 CR-03/CR-07 只读创作页移到设置「创作与陪伴」入口），发布/评论 sheet 在锁定或切换账号时随会话关闭；点赞对同一行有进行中保护。本片不含图片/语音/生成图动态、AI 自主发动态与 operator 审批（非人类作者 fail-closed 403）、实时增量推送与 FR-28/29。
- 共同目标（CR-06）：Migration 811 新增 `goals`/`goal_checks`；`GoalService` 仅当前人类 operator 管理本人或名下 active AI 的每日目标，`utc_offset_minutes` 显式（-720..840），`check_day` 只由服务端 clock + 目标 offset 计算、同日幂等，返回 current/best streak 与最近 7 天，支持归档/取消归档；标题/备注 AES-GCM 加密，审计只记 ids/action。认证路由 `GET/POST /goals`、`PATCH /goals/{id}`、`POST|DELETE /goals/{id}/checks` 已挂默认宿主；客户端 `GoalsScreen` 从设置「创作与陪伴」进入（3/7/30 天徽章仅按服务端 streak 推导）。本片仅每日目标、UTC offset 创建时固定；无 AI 教练提醒/模型周复盘/日程拆解/通知。
- 时间胶囊（CR-02）：Migration 810 新增 `time_capsules`；`TimeCapsuleService` 正文 AES-GCM 加密且 AAD 绑定 `id+owner`，到期前任何路由（含列表）都不解密，到期后仅本人可读；取消仅 sealed 且未到期；模块默认 30s tick 对到期胶囊执行投递：仅当 owner↔AI 存在既有已同意且可用的私聊时，由 AI 身份 append 一条文本消息（`clientMsgId=capsule:<id>` 幂等），否则保持 sealed 下次重试，绝不提前/越权/另建会话；审计只记 ids/action。认证路由 `GET/POST /time-capsules`、`DELETE /time-capsules/{id}`、`GET /time-capsules/{id}/content` 已挂默认宿主；客户端 `TimeCapsulesScreen` 从设置「创作与陪伴」进入，查看/创建 sheet 通过 `lib/ui/jy_session_dismiss.dart` 在锁定或切换账号时关闭（不把已解密正文留在锁屏之上）。本片不含照片/语音胶囊、AI 自选时机、投递推送通知、静默窗与主动上限约束；列表最多 100 条且无分页；管理端无任何正文读取路由。


## 管理员审计envelope读取

默认AdminAuditModule提供`GET /api/v1/admin/audit?afterId=0&limit=50`，每页最多100，升序主键游标与ID以十进制字符串返回。Access.admin之外，在同一Tx中重新验证hash对应的当前设备、账号、access expiry、refresh行存在及active human admin，然后只选择id/at/actorId/action/targetKind/targetId；不选择meta、不读取旧正文、不更改审计写入接口或schema。默认真实宿主已认证smoke、权限失效/同Tx撤销、边界分页/精度/错误参数/不改审计与重启测试已覆盖。

这是FR07全局审计的有限后端子集，不是完整管理UI/全部来源/筛选导出或删除保留政策；既有A8历史正文路由与此分开。游标只遍历当前记录（INTEGER PRIMARY KEY可被删除后重用），不是永久复制/防篡改保证。正常认证仍会更新设备last_used_at，既有账号鉴权加载行为和BEGIN IMMEDIATE事务锁未改。

## 验证

局部31项持久消息/成员/路由/历史/迁移测试已通过。独立审查未发现本增量的严重问题，确认同Tx历史边界、服务器过滤及M02差异行持久化不会覆盖消息/社交数据。默认宿主端到端和最终全仓证据在PR描述及需求追踪中更新；旧版本的测试结果不代表后续提交通过。

## M05 模型配置与内部调用链

`GET /api/v1/ai-profiles/{aiId}/usage` 为当前operator返回AI今日已记录token按层/能力汇总。拥有关系、显式offset与账本同Tx读取，计数用BigInt并以十进制字符串输出；旧日期未结算usage单独按能力标未知。即使额度耗尽或有pending仍可读，不作为模型放行凭据；不含周趋势、UI、费用、余额或provider历史归因，无新网络调用/账本写入。未配置/legacy空offset要求配置，不推断UTC。
`GET /api/v1/ai-profiles/{aiId}/usage/trend` 为当前operator返回滚动七个已记录预算日（今日+前6日）token趋势。响应明确window=rolling7/basis=recordedBudgetDay，不冒充calendar/ISO本周；当前显式offset与服务端时钟定范围，不重分历史记录日；BigInt十进制字符串分层汇总并标日内/所有历史pending。无新模型调用或账本/配置/审计写入（正常认证仍可更新设备last_used_at）。无周趋势UI、费用/provider归因或历史预算利用率。
管理员`GET /api/v1/admin/usage`返回basis=allRecordedLedgerRows累计已记录token、完整layer/capability decimal-string汇总与unknown标记。不含owner/profile/request IDs/正文/keys/费用；历史disabled或转归属记录仍计入，无budget/timezone依赖。同Tx实时hash/账号设备/expiry/refresh行/admin资格先于账本读。精确BigInt聚合需扫描materialize全账本（O(N)内存与工作），现有单连接BEGIN IMMEDIATE会占用DB队列；不是执行有界、计费、lifetime-ever或全平台用量保证。未改meter/schema/来源，正常鉴权仍touch设备。

按认证账号隔离的provider CRUD与加密key存储（Migration500）仅返回掩码视图；501显式映射AiId档案与AI账号。502保存独立chat/chatFast绑定，禁用不改配置，有绑定provider删除返回conflict。503持久预算/usage账本，504原子配置显式时区；旧null时区要求配置，不默认UTC。认证注册已有AI、绑定、预算路由已挂默认宿主。

内部ModelRuntime经持久化时区调用gateway：解析绑定→预算/降级→取凭证→事务登记pending→单次调用→真实usage结算。B1不替用S2；B2层耗尽只有可信主人私聊允许，日/能力硬停仍优先。unknown usage保留pending并阻止同能力后续调用，需可信对账；重复请求不重发，没有结果缓存。

旧Guarded HTTP原型的停滞TLS握手不能单独强制回收，生产组合改用每请求独立Dart子进程。凭据仅stdin、有界IPC、deadline杀进程并等待退出；真实本地TLS测试验证3次停滞调用后peer断开且进程退出。worker使用真实DNS与固定IP/TLS原域验证，无私网测试绕过。部署显式设置JINGYU_MODEL_WORKER_EXECUTABLE与JINGYU_MODEL_WORKER_PATH两个绝对路径后注册runtime服务；缺省仅提供配置接口，不偷偷调用本机SDK。无真实公网模型调用或自动回复触发链。

独立review检出的层降级inspect→begin竞态已由同Tx策略重检修复；模型空白/legacy脏值在pending前拒绝；binding配置bearer必须匹配principal账户与device。定向证据与最终全仓结果记录于需求追踪和PR。

认证GET/POST `/api/v1/accounts/me/ai`现可列出/创建当前人类operator自己的AI账户，POST仅接受displayName，GET只返回ID/名称/disabled并实时查询当前归属；管理员也不能替别人创建。创建不产生AI登录凭据、profile、persona、好友或私聊；随后仍须显式注册profile/配置模型。这不是完整AI创建向导或自动AI回复链。尚无有序fallback、流式、保存前连接测试、生图和自动对账，不宣称整个M05/AC10已完成。

当前认证owner可用 `GET /api/v1/model-providers/{providerId}/models` 查询自己已保存、启用的OpenAI兼容provider模型目录。每次复核bearer账号/设备；未知或他人provider统一404，无admin绕过。仅发一次受保护的GET `/models`，保留base path；返回去重后的 `{models:[{id}]}`，不转发上游元数据或错误正文，不生成付费聊天、不写绑定/用量。生产只在既有worker配置完整时注入受限子进程传输；未配置时安全返回模型不可用，不回落直连。目录≤4MiB、≤1000条，ID≤256代码单元且拒空白/C0-C1控制字符/完整密钥回显。23项SQLite/HTTP/默认装配定向检查与相关分析通过；独立静态review未发现阻塞问题，C1校验反馈已回归修复。真实外部provider单轮互通已由 `apps/host/test/live_model_chat_test.dart`（opt-in、密钥仅经环境变量注入、CI默认跳过）在真实OpenAI兼容服务上验证通过：人格→上下文装箱→ModelRuntime→Gateway→ProviderRegistry→UrlGuard→适配器→真实HTTPS，返回非空助手回复并记录用量。保存前连接测试、客户端模型选择UI与完整FR57仍未完成。

## M06 内部记忆仓储（未生产装配）

可选Migration600与内部MemoryStore复用MemoryPolicy：opt-out先于验证/事务零写入；空分类T1 pending；正文AAD绑定owner/AI/scope/条目；SQL过滤owner/AI/active/非T2后逐条同Tx授权与解密，损坏密文返回安全internal；模型不能自行确认，状态变更及审计同事务。7项真实SQLite/AES测试已父/独立review通过。

必须显式提供MemoryAuthorization，没有生产默认放行。测试群fixture核验AI principal成员、历史下界和真实来源，只证明内部授权port可用，不是生产跨用户许可。私聊/话题/来源撤权/群外传播授权未齐，未挂宿主、未接模型上下文，也未声明T2脱敏或完整记忆管理器。

2026-11-14只读核查确认：候选的opt-out布尔不等于持久授权，真实source ID不能证明摘要无第三人内容；MemoryContext只有talkingWith账号，缺实际目标会话/scope/用途。来源撤回状态、同意与十分钟清除/反悔流程也未建立，因此即使owner-only私聊也没有可安全默认放行的生产子集。不能以fixture、operator身份或缺少禁止记录代替同意。

## 好友同意与私聊

Migration301记录双向好友同意与拉黑；人类拉黑关系按canonical operator映射影响其AI，单独拉黑AI不影响主人或同胞。解除拉黑不会恢复好友，必须重新申请同意。认证状态/申请/接受/拒绝/拉黑接口逐次匹配bearer账户和device。AI预授权尚未实现，operator不能代AI同意。

Migration302独立私聊固定成员与canonical唯一账户对；好友同意后可打开私聊、发送及同步。拉黑后双方仍可读历史但不能发送，解除后重新同意才恢复。群与私聊策略按持久实体类型选择，共享ID歧义时全部拒绝，防消息仓储串读。真实HTTP/SQLite回归覆盖上述链路；Social启用好友时显式依赖accounts，注册重排不丢路由。

## 会话置顶偏好（FR18后端子集）

独立Migration306与GET/PUT `/api/v1/conversations/{conversationId}/preferences`保存当前账号自己的pinned bool。GET缺省false不建行，PUT只收pinned；账号活跃性、唯一group/direct类型、当前成员与读写同Tx，非成员/admin无越权，operator不能通过payload替AI改偏好。私聊沿固定成员读历史权限，不因拉黑/禁发帖剥夺自己偏好管理；退出群后保留不可读行，再次成为同一会话成员时恢复。既有会话列表payload与排序不变，无UI/免打扰/分组/主题，不能当完整FR18验收。

## 群管理与AI发言设置

`PUT /api/v1/conversations/{conversationId}/name`仅当前active human群主且仍为成员时可改已有群名；认证账号/设备复核后，owner/member/active-kind与name-only UPDATE同Tx。沿create原始Dart长度≤100且trim非空，存trim值，无admin/operator绕过，legacy AI owner拒绝。原成员列表回读即见新名，无新migration/UI/头像/角色/通知。成功审计只记actor/group/action，不含旧新名字；审计仍是既有独立post-commit写，不保证与rename原子。

群主可将所有权转给现有有效人类成员；非群主成员可退出，群主须先转让；群主可移除成员，operator可退出其当前持有的AI。成员身份撤销立即阻止群消息读写，joined历史群重新加入从新边界开始。认证群管理路由校验当前bearer账号与设备，非成员不获管理员越权。

Migration303及认证配置路由保存群AI策略：群主设置群共享每日上限、轮次数、主持/自主插话及静音；AI operator单独配置该AI间隔，不被群主共享配置覆盖。默认需被提及，自主插话间隔只统计自主发言、每轮限制跨午夜不重置；日限额使用可信调用方提供的时区日。内部原子admission可以防并发超限，但**尚未接入AI触发与实际发消息事务**，不宣称群AI已自动发言或绝不会超发。HTTP秒数在构造Duration前验证可表示范围，避免整数回绕。

## 话题引用元数据

默认Migration304和TopicService只为已有群消息建立话题及引用，不复制正文、不发送回复；根消息和每条关联都在同一事务内重新核验当前成员和入群历史边界，根不可见则话题不可见。仅原发送者或群主可关联消息，群与私聊ID冲突拒绝。AI话题scope通过501映射得到真实profile ID，而不是AI账户ID；scope本身不授权记忆采集或外传。17项SQLite测试覆盖来源消失、退群、历史边界和不同身份映射。已挂默认宿主的认证元数据/引用HTTP，逐次校验bearer账户/设备并拒绝正文或actor字段；8项HTTP回归覆盖隐藏根、第三人关联、旧凭据、退群及损坏密文仍只返元数据。尚未实现话题回复、上下文跟随与来源撤权，不能当完整FR25。

## 有界上下文与版本化人格（内部能力）

ContextAssembler要求真实模型的完整输入token计数器及显式窗口/输出/安全预留，不默认估算；固定系统/人格和当前用户输入装不下则报错，不截断人格；只选近期完整轮次、授权同scope摘要及过阈值topK记忆。召回文本为带来源的user-role数据，不能提升为system。21项测试与独立review通过，包括万轮历史。调用方仍须分页检索、消化省略ID并保全重要事实；精确tokenizer、摘要生成和自动回复装配未完成，不宣称不会遗忘或提示注入不可能。

Migration601人格服务提供明确P0/P1/P2初始化、加密当前卡与只追加历史、版本CAS、operator锁定/编辑/撤回及AI自迭代理由/证据。现已在默认宿主注册既有601（不启用memory600），PersonaModule提供当前operator的显式初始化、当前卡读取、带reason/expectedVersion的手动PATCH与lock/unlock HTTP；不默认初始化，不允许JSON伪造actor/owner，非owner/admin无越权。遵A1锁定P0/P1而P2自主，owner手动编辑不受自主锁限制；旧M06笼统锁定验收冲突保留。历史仍加密且只追加；当前operator另可通过GET `/ai-profiles/{aiId}/persona/history`按版本升序分页（afterVersion≥0、limit 1–100，默认50），返回diff/原因/证据引用及前后快照；每页重新核验当前归属，SQL最多取limit+1条且只解密返回条目。POST `.../persona/revert`严格接收changeId/expectedVersion/reason，复用同事务CAS，将所选变更的before完整快照作为新版本恢复，因此也撤销之后的内容修改，但保留当前锁定状态；初始化和锁记录不可作为恢复目标。内部无界history保持兼容，不对HTTP开放。分页只限制行数、不承诺响应字节上限；现有HTTP适配器将重复query键归一为单值，不宣称重复键拒绝。无公开selfIterate或自动迭代/模型/记忆触发器，未接人格UI或生产记忆授权，不宣称端到端人格污染防护验收完成。

ContextualChat内部组合已将当前加密人格卡→固定system上下文→装箱→有预算runtime连通。显式profile绑定provider/model/tokenizer/窗口，runtime/gateway一次解析后精确匹配并固定同一dispatch；过期profile在pending前拒绝，输出预留贯通为实际max_tokens。可信scopeKey与AI必须精确一致，输出包含省略ID。10项真实SQLite/加密/回调provider测试通过；没有HTTP/定时自动回复入口，生产记忆授权和真实tokenizer仍由可信调用方提供。

## 显式AI社交等级配置（FR43后端子集）

默认宿主Migration603及SocialLevelModule提供当前operator的 `GET/PUT /api/v1/ai-profiles/{aiId}/social-level`。无配置时只返回configurationRequired=true及null等级/时间，不猜测通用L0/L1默认、不写种子行。PUT严格接受L0–L4；每次设置/读取与active human owner、active AI及profile关系在同一事务校验，无admin越权。按owner/profile保存；转移后新owner未配置、旧owner不可访问，若AI再次转回原owner则其保留的旧设置可能恢复。只存枚举与UTC时间，损坏非canonical时间失败关闭；审计只记录等级/目标，沿既有postcommit写入而非配置审计原子提交。

22项memory/SQLite契约、默认宿主HTTP/鉴权、重启、升级无默认且保留persona/life、CHECK、同owner多profile、时间损坏和回滚测试通过，相关分析clean。独立源review无Critical/Important；两Minor（时间溢出及承诺覆盖）已回归修正。这只保存显式选择，不执行L0任务取消、实际回复、好友同意或L4开关/多轮权限，不宣称完整FR43/AC04。

## 规则生活心跳（默认装配）

可选Migration602与LifeEngine要求显式gap阈值、注入规则selector与Clock，不新建timer、不调LLM、不发主动消息。每60秒至多一条实际活动，持久化cadence，恢复只记一条gap而不补造离线活动；结构化状态/枚举SQL检查，没有自由正文。当前operator/active AI每次同Tx核验，记录ID可供后续S1证据引用。13项定向上游测试通过。

阶段一已把该引擎默认装配：`LifeModule` 每60s对所有 canonical owner↔AI 对 tick（存储/身份失败只跳过该对），`lifeMigrations`(602) 加入默认迁移列表；`defaultLifeRuleSelector` 以注入Random的纯规则在15项活动库内维护活动/位置/能量/情绪/presence/专注（默认本地UTC+8，未接逐owner时区）；新增Migration611水位表与 `LifePersonaSync`，用AI账号身份经既有PersonaService.selfIterate 只写P2（当前心情/能量/近期关注话题，证据=activity id），每AI最多30分钟一次；`GET /api/v1/ai-profiles/{aiId}/life` 返回本人AI的state与最近≤20条机器记录（跨owner 404/匿名401/坏ID400），gap记录不携带活动状态。`life_rules_test` 6项与 `brain_liveness_host_test` 生活/gap/P2 3项通过；无LLM生活节点、主动消息、静默窗/预算接线、客户端生活面、真机与逐owner时区，AC-09仍为部分（REQ-070）。

## AI 活人感默认装配（阶段一，FR-46/47）

默认 `BrainLivenessModule`（name `brain`）注册 `BrainLivenessSettings`/`OwnerReplyLiveness` 并挂载 `GET/PUT /api/v1/ai-profiles/{aiId}/liveness`（真实bearer/设备/账号同事务复核，CAS revision，缺失行=产品默认开，跨owner 404/匿名401/坏输入400）；Migration610只存两个布尔开关与revision。本人AI私聊自动回复链（`OwnerAiDirectReplyObserver` 可选liveness，无注入时行为不变）现支持：简单消息命中内置通用梗层（12条）由S1直答、S2调用数0、`source=s1`；复杂消息在既有fresh/绑定/记忆/预算链通过后追加中性S1衬垫（`嗯……`）→1–4s拟人延迟→单轮领域卡组（≤500码点，含人格P1立场）注入S2 system；衬垫不是attempt的reply，模型失败时attempt如实失败且最多留衬垫；领域卡上下文超额时本地校验失败的调用不带卡重试一次（未计量）。卡组不写消息历史。`brain_owner_liveness_test` 7项、`brain_liveness_host_test` 5项与既有brain单测通过。仍缺用户/圈内/个人梗持久化与共享、提议收件箱（FR-56）、embedding语义命中、operator领域卡/RSS维护、群聊S2、S1计费、预算观、客户端开关UI与真实provider/真机；AC-33/34仍为部分（REQ-069）。

## 阶段六：群聊协作工具、闪照与语音消息转写（2026-11-30，FR-24/FR-20/FR-19 子集）

默认宿主新增 `GroupToolsModule`（name `group_tools`）与 Migration 320–323/330–331：群投票（问题+2–10 选项/截止/多选/匿名/一票可改/宿主计数）、群接龙（宿主 position、一人一条改不换位）、群待办（指派本群成员、任何成员完成/重开、creator/群主编辑删除）、群相册（图片附件登记 ≤8MiB、sha256 校验下发、上传者/群主删除连附件）、群文件（文件附件登记、内容 ≤8MiB、删除连附件）、群日历（显式 UTC offset、窗口过滤、可选关联本人 AI 已确认约定）；正文 AES-GCM 列加密、审计仅 id、成员+`history_visibility='joined'` 历史边界同事务、非成员 404。Migration 217 与 `FlashPhotoService` 接入 `MessagesModule`：闪照 Android-only、查看一次 5 秒按查看者焚毁、差集过滤（含全隐页边界）、C-2 各入口 fail-closed、7 天 TTL 惰性清理。语音消息客户端新增 Android AudioRecord 16kHz 单声道 WAV 录制/发送/播放与逐条 ASR 转写（复用既有无状态 `/voice/transcription`；宿主语音附件 mime 增加 `audio/wav`）。客户端新增群工具 Hub（六入口）、六个工具页与严格解析 API；离线/锁屏诚实不可用、不本地伪造权威结果。验证（rebase 到 main `043c5e0` 后）：宿主新增 76 项定向测试全绿 + 全量 2103 passed / 17 skipped / 0 failed（全绿）+ 真实宿主 HTTP 冒烟 77/77；客户端全量 2183 passed / 3 skipped / 20 failed，20 个失败全部是当前 main `478a4ac` 既存失败（`settings_chat_model_picker_test` 10 + `settings_persona_history_route_test` 10，干净基线 worktree 复跑得到完全相同的 20 项），本票无新增失败；Before/After headless 证据 + 模拟器启动截图见 `apps/client_flutter/evidence/{group-tools,flash-photo,voice-transcription}/`。仍未完成：语音消息 AAC-LC 48k m4a/波形/变速/续播、闪照截屏检测、群相册自动聚合与「那年今天」、群日历编辑与推送提醒、实时 WebSocket、真机验证。详见 `docs/requirements-traceability.md` REQ-082–090 与 `docs/acceptance.md` §L。

## 明确未完成

M03/M04仍缺群管理员角色、AI好友预授权/群自动发言接线、朋友圈图片/语音动态与 FR-28/29 分享、「那年今天」、实时WebSocket、客户端读位点同步/跨端未读；消息撤回/编辑/定时仅完成服务端能力，无客户端入口与定时“未发出”通知。阶段六已补：群投票/接龙/待办/群相册/群文件/群日历（含 FR-53 约定引用）、闪照（FR-20/C-6）、语音消息 WAV 录制/发送/播放与逐条转写（非 AAC-LC 格式）、群工具 Hub 与客户端入口。仍未完成：真实二进制正文抽取（PDF/DOCX）、附件与消息发送/UI 接线（阶段六已补群相册/群文件/语音消息路径）、8MiB 流式上传适配、客户端本地索引接入 M11 外壳、真机验证。

M05剩余模型调用链、M06记忆治理（T0/T2通用采集、管理器、关于我/日记/约定/时间线/重生成/提议收件箱）、M07快慢脑其余（用户梗库/提议收件箱/预算观/群S2/S1计费）、M08语音通话、M09创造性功能、M10世界、M12其余与M13全量验收尚未交付。阶段一已默认装配本人私聊的S1/S2衬垫/节奏/梗+S2领域卡，以及60s规则生活心跳/P2联动/只读生活面（REQ-069/070），但不构成 M07/M06 全量或完整AI聊天产品。M11按 Android 客户端范围验收；Windows/Linux 保留为宿主，电脑客户端已取消，不设相应验收项。

## 阶段七：语音与通话完整化（2026-11-30，ticket `phase-voice-calls-6817d096ad94`）

本切片在 M08 阶段三（真实豆包 TTS/ASR + 本人 AI 私聊朗读）之上补齐 FR-31/32/33/34 的纵向首片：默认宿主装配 + WebSocket 实时会话 + Android 页面 + 自动化测试 + headless Before/After 证据。与阶段六并行，只在共享文件末尾追加。上面「明确未完成」中 M08 语音通话指阶段三时的状态，本切片已交付其**部分（子集）**，不改变该段的历史记录。

- **实时会话协议**：`packages/jingyu_protocol/lib/src/voice_session.dart` 定义 v1 严格帧（UTF-8 JSON 控制帧 ≤32 KiB + 紧随其后的二进制数据体；WAV ≤2 MiB/≤60s、帧图 ≤1 MiB/长边 ≤1280；未知类型/坏 JSON/超大帧 → `error` + 关闭 1008）；宿主/客户端下行类型白名单互不放行。
- **默认装配与路由**：`jingyu_host.dart` 注册 `voiceMigrations`（700–703、710、720–721，编号唯一）与 `VoiceSessionsModule`（`CallMediaService` + `VoiceRoomService` + `VoiceStreamServer`）；`http_server.serve(..., voiceStreams)` 只对命中 `VoiceSessionHub` 的 WebSocket upgrade 分流，普通 HTTP 不变。未带 Bearer → 401 不升级；跨 owner `callId`、非成员 `conversationId`、人类↔人类私聊 → 404（`GET /voice/calls/target` 只解析 owner↔本人 AI 的 canonical 私聊）。
- **FR-31 音色工作台**：`voice_module.dart` 追加创建/绑定已有 `voice_id`、参数 stage/apply、history、rollback、consents、样本元数据、preview（current vs pending 两次合成）、账户音色目录、DELETE；严格 body 白名单与参数范围（speed 0.5–2.0、pitch −12..12、volume 0–2、instruction/emotion ≤200）；厂商目录/克隆不可用时如实 `vendor_list_unavailable`/`vendor_voice_clone_unavailable`，到期/保活未知只显示诚实标签。客户端 `voice_workbench_launcher.dart`/`voice_workbench_screen.dart`；设置入口由「语音音色」只读页改为「音色工作台」。
- **FR-32/33 1v1 通话**：`call_media.dart` 实时管线（ringing/active/ended、30s 未接沿用 `CallService`；每句 WAV→ASR→`CallBrain`→固定音色 TTS→`speech`+二进制；ASR/LLM/TTS 失败诚实降级）；打断取消在途 LLM/TTS、停播并下发 `interrupted{marker:'中途被打断'}`；字幕只在本端内存/下行帧，不写历史；结束 append `kind=card` 摘要卡（时长/话题/画面证据等级/音色 revision，`clientMsgId=call-summary:<callId>` 幂等；未接听不写卡）。视觉帧客户端脱敏后单帧出站，宿主 `VisionFrameGuard` 二次校验；描述只作本轮临时上下文（用后即清），`visual_unverified`/`unavailable`，默认 `UnavailableVisionUnderstanding` 不伪造。客户端 `voice_call_stream.dart`/`voice_call_media_api.dart`/`voice_call_screen.dart` + Android `VoiceCallMedia.kt`（AudioRecord 16k VAD 分句、Camera2 单帧 + FaceDetector 人脸像素化/去元数据）。
- **FR-34 群语音房**：`voice_rooms.dart` 内存房间 presence/进出广播/断线自动 leave/同账号重复 join 幂等；`room.speak` 原样转发给房内其他成员且不落盘、不写消息；AI 旁听 ASR → `voice_room_candidates`（AES-GCM 密文列、默认 pending、群主可列/裁决）；点名 AI 每房 10s 限流、无 brain/TTS 时 `model_unavailable`；无人 5 分钟惰性挂起。客户端 `voice_room_screen.dart`/`voice_room_stream.dart`/`voice_room_api.dart`。
- **表**：Migration 720 `voice_rooms`、721 `voice_room_candidates`（候选正文密文，AAD 绑定 candidateId）；不新增音频/blob 表。
- **验证与证据**：命令/数字/exit code 与 AC-11/13/21 的「部分（子集）」判定见 [`docs/acceptance.md` §L](acceptance.md)。本机实测（修复前快照）：host analyze 0 issue、定向 94/94 通过、全量 **2025 passed / 17 skipped / 2 failed**（2 项为默认装配断言清单未同步——Lead 已更新迁移清单补 720/721、模块清单补 `voice_sessions`，最终以 PR CI 为准）；protocol analyze 0 issue、**65/65 通过**；client analyze 0 issue、全量 **2008 passed / 3 skipped / 24 failed**（其中 20 项在同一基线 worktree 同样失败=本机既有环境问题，3 项旧「语音音色」入口测试已由 Lead 更新，1 项并发 flake 隔离复跑通过）。Before/After（headless widget render，390×844/DPR1/浅色，Before = 本地快照 `3232a28` / GitHub main `043c5e0`）见 [`apps/client_flutter/evidence/phase-seven/`](../apps/client_flutter/evidence/phase-seven/README.md)。
- **明确未完成**：真实视觉模型出站链路（默认不可用）；厂商音色克隆/目录/到期保活；真机音频输出、AEC/回声消除、Tailscale 真机端到端；群聊 S2 模型链（点名默认可能 `model_unavailable`）；服务端混音/全双工；候选确认自动注入群记忆。不据此声明 AC-11/13/21 全量验收。

## 阶段九：CR-12 便利贴（2026-12-01，ticket `phase-remaining-gaps-0f846251d53f`）

基线为 PR #206 合并后的 main `5e34d72`（本分支内容相同）。本切片交付 CR-12 的宿主 + Android 纵向主路径；开发/测试静音，无模型调用与付费服务。

- **宿主**：Migration 812（`sticky_notes`/`sticky_note_boards`/`sticky_note_operations`）；`StickyNoteService` + `StickyNoteObserver` 只从 `owner_ai_direct_sources` 证明的 owner↔本人 AI canonical 私聊识别显式待办/承诺/链接/想法候选；正文/quote AES-GCM 加密，审计无正文；六个认证路由覆盖 list/decision/due/clear/upgrade/reminders/ack；一键清空 board CAS + clientOperationId 幂等；升级只创建 FR-53 candidate。`ProposalInboxService` 通过本地 `StickyInboxPort` 聚合/同事务裁决 `sticky_candidate`，依赖方向为 M09→M06。
- **Android**：`StickyApi` 严格解析与共享 Routes（limit 100）；`OfflineStickyRepository` 按 account+AI 加密分区，只缓存本人 AI confirmed 行，离线清空持久队列、CAS/operation 幂等、409 拉取最新、损坏 fail-closed、写后 `applyNote` 更新缓存；目标板/收件箱/聊天顶部 banner 接线；canonical direct 成员对只持久化 owner+一个 enabled own AI，离线重启仍可显示缓存 banner；「记忆与陪伴」离线使用 runtime 恢复的 own-AI 目录；锁屏由 `JySessionDismiss` + `sessionActive` pop 目标板 route 并清正文。
- **验证与证据**：命令/数字见 [`docs/acceptance.md` §N](acceptance.md)；实现边界见 [`docs/phase-nine/sticky-notes.md`](phase-nine/sticky-notes.md)；Before/After 见 `apps/client_flutter/evidence/sticky-phase-nine/`。
- **明确未完成**：模型自然语言抽取；系统通知/后台调度；升级受既有 FR-53 标题≤100 与 startsAt 范围限制（超出时如实 400，便利贴保留）；upgrade 两阶段未做崩溃注入证明；`stickyDirectMembers` best-effort；未真机。

## 2026-12-15 当前状态：实时消息、S1 本地通知与群 AI 单轮回复（P3-02 对账）

> 对账基线：main `a6e51ef70a2ba227f57ce96fbaaf3915f4ce3903`（合并 #408 后）。**本文件上文是按各自日期记录的历史快照，保留原文**；尤其第 133–137 行「明确未完成」中“实时 WebSocket、客户端读位点同步/跨端未读、AI 好友预授权/群自动发言接线、通知通道”等描述早于当前实现，其中“实时事件流、S1 本地消息通知、群内 S1 单轮快速回复、设备级 ACK”已被下述当前状态部分取代；“自动主持（多人群主持）和跨设备未读一致”仍需单独核实/待测。**本节只追加当前状态与证据，不修改历史段落，不升级任何 AC/REQ，不把未验证项写成已验收。** 规格文件 `鲸言鲸语-需求规格-v4.2.md` 内含 v4.3 增量。完整分场景证据表另见 [`docs/phase-one/notify-gap.md`](phase-one/notify-gap.md) 第 8 节。
>
> 行号说明：审核报告 P3-02 引用 `runtime.dart:5731/5975` 为提交 `0a70798` 的行号；当前基线中 `_startEventStream` 位于 `runtime.dart:5904`、`_maybeNotifyMessage` 位于 `runtime.dart:6196`，`message.event` 分发在 `:6015-6016`。

### 按场景的当前状态

| 场景 | 当前状态（2026-12-15） | 可定位实现 | 验收证据（仓库相对链接） | 缺口/未验证 |
|---|---|---|---|---|
| 前台（应用可见、未锁屏） | **已实现（代码+自动化子集）**：宿主实时推送 `message.event`/`message.revision`/`ai.reply.delta`，客户端流帧合并进 shell；前台不弹系统通知（仍推进去重水位）；旧宿主/断流回退 1.2s 前台读与 15s 刷新。 | 宿主 [messages_module.dart:156-168](../apps/host/lib/src/messages/messages_module.dart#L156-L168)→[message_event_publisher.dart:17-20](../apps/host/lib/message_event_publisher.dart#L17-L20)→[stream_hub.dart:255](../apps/host/lib/src/stream/stream_hub.dart#L255)；客户端 [runtime.dart:5904](../apps/client_flutter/lib/app/runtime.dart#L5904)、[:5987](../apps/client_flutter/lib/app/runtime.dart#L5987)、[:6015-6024](../apps/client_flutter/lib/app/runtime.dart#L6015-L6024)、[:6072](../apps/client_flutter/lib/app/runtime.dart#L6072)；通知门禁前台抑制 [message_notifications.dart:86](../apps/client_flutter/lib/app/message_notifications.dart#L86)。 | [stream_hub_test.dart](../apps/host/test/stream_hub_test.dart)；[latency_p0_stream_test.dart](../apps/client_flutter/test/latency_p0_stream_test.dart)；[runtime_message_notification_test.dart](../apps/client_flutter/test/runtime_message_notification_test.dart)；[message_notification_policy_test.dart](../apps/client_flutter/test/message_notification_policy_test.dart)。 | 真实宿主/设备前台 E2E、弱网/切号重连未验；不据此声明完整 FR-09。 |
| 保活后台（进程存活、Android 前台服务） | **已实现 S1 本地通知（代码+自动化子集；仅活进程）**：前台服务维持进程/连接；后台接受的消息经门禁生成每会话一条、原地更新的系统通知；点击打开会话并清除；锁屏+隐藏正文时正文替换为“新消息”。 | 客户端 [runtime.dart:6161](../apps/client_flutter/lib/app/runtime.dart#L6161)、[:6178-6194](../apps/client_flutter/lib/app/runtime.dart#L6178-L6194)、[:6196](../apps/client_flutter/lib/app/runtime.dart#L6196)、[:6213-6228](../apps/client_flutter/lib/app/runtime.dart#L6213-L6228)；[KeepAliveService.kt:30-34](../apps/client_flutter/android/app/src/main/kotlin/com/jingyu/client_flutter/KeepAliveService.kt#L30-L34)、[:47-54](../apps/client_flutter/android/app/src/main/kotlin/com/jingyu/client_flutter/KeepAliveService.kt#L47-L54)；[MainActivity.kt:230-250](../apps/client_flutter/android/app/src/main/kotlin/com/jingyu/client_flutter/MainActivity.kt#L230-L250)；[MessageNotifications.kt:65-107](../apps/client_flutter/android/app/src/main/kotlin/com/jingyu/client_flutter/MessageNotifications.kt#L65-L107)；[message_notifications.dart:48-100](../apps/client_flutter/lib/app/message_notifications.dart#L48-L100)。 | [runtime_message_notification_test.dart](../apps/client_flutter/test/runtime_message_notification_test.dart)（6 项）；[message_notification_policy_test.dart](../apps/client_flutter/test/message_notification_policy_test.dart)（12 项）；[MessageNotificationWireTest.kt](../apps/client_flutter/android/app/src/test/kotlin/com/jingyu/client_flutter/MessageNotificationWireTest.kt)（4 项，CI `android-jvm`）；设备集成测试定义 [notify_s1_smoke_test.dart](../apps/client_flutter/integration_test/notify_s1_smoke_test.dart) 与 [android-nightly.yml:34-68](../.github/workflows/android-nightly.yml#L34-L68)。 | **未做模拟器/真机验收**：真实后台保活时长、Doze/厂商省电、权限授予/撤销、锁屏/悬浮预览、点击/冷启动；仅覆盖活进程 S1 范围。 |
| 进程退出（划掉/强杀/重启） | **未实现/未交付**：仅活进程可发通知；划掉/强杀/重启后无系统消息通知，无后台推送/ntfy 兜底；重开应用后靠同步/刷新补齐。 | [MessageNotifications.kt:45-52](../apps/client_flutter/android/app/src/main/kotlin/com/jingyu/client_flutter/MessageNotifications.kt#L45-L52)（S1 范围声明）；[KeepAliveService.kt:46-53](../apps/client_flutter/android/app/src/main/kotlin/com/jingyu/client_flutter/KeepAliveService.kt#L46-L53)（`START_NOT_STICKY`、“系统限制下可能漏接”）；[runtime.dart:5901-5903](../apps/client_flutter/lib/app/runtime.dart#L5901-L5903)。 | 无（功能不存在，不以保活/来电通知替代）。 | 进程退出/重启提醒、点击定位、免打扰/静默窗、可选 ntfy 推送未交付。 |
| 多人群主持（自动主持） | **未接入 / 需单独核实、待测**：宿主只有群主持设置与纯行为闸门/意图记录；默认关闭；**未装配生产群 AI 触发链**，意图记录→真实 admission/消息发送的事务串联仍是明确缺口。 | [hosting_service.dart:1-10](../apps/host/lib/src/creative/hosting/hosting_service.dart#L1-L10)、[:41-44](../apps/host/lib/src/creative/hosting/hosting_service.dart#L41-L44)；[hosting_module.dart:32-42](../apps/host/lib/src/creative/hosting/hosting_module.dart#L32-L42)；`GroupRulesModule` 仅单提及简单文本单轮回复。 | [hosting_service_test.dart](../apps/host/test/hosting_service_test.dart)（13 项用例定义）、[hosting_routes_test.dart](../apps/host/test/hosting_routes_test.dart)（5 项）；[group_rules_host_test.dart](../apps/host/test/group_rules_host_test.dart) 仅单轮 S1。 | **自动主持（多人群主持）与多 AI 多轮发言未实现/待测**；群聊 S2、模型生成文案、主持联动均未接；需单独核实/排期与设备验证。 |
| 单轮回复（群内被 @ 的 S1 快速回复） | **已实现（宿主自动化子集）**：群内文本且恰好提及一个 AI、命中内置规则且分类 simple 时以该 AI 身份回一条 S1 文本；确定性 clientMsgId 幂等；走群 AI 策略限额（被提及）、预算与准入复核；落库后发布实时事件并建索引；复杂/未命中/多提及/未提及沉默。 | [group_rules_module.dart:50-73](../apps/host/lib/src/brain/group_rules_module.dart#L50-L73)；装配 [brain_modules.dart:204-261](../apps/host/lib/src/composition/brain_modules.dart#L204-L261)、[:270-279](../apps/host/lib/src/composition/brain_modules.dart#L270-L279)；[owner_s1_dispatch.dart:70-105](../apps/host/lib/src/brain/owner_s1_dispatch.dart#L70-L105)。 | [group_rules_module_test.dart](../apps/host/test/group_rules_module_test.dart)（1）；[group_rules_composition_test.dart](../apps/host/test/group_rules_composition_test.dart)（3）；[group_rules_host_test.dart](../apps/host/test/group_rules_host_test.dart)（12 项用例定义）；[owner_s1_dispatch_test.dart](../apps/host/test/owner_s1_dispatch_test.dart)（4）。 | 仅 S1 内置规则单轮；无群聊 S2/模型生成、无多轮、无自动主持；真机群聊未验。 |
| ACK 回执与设备读位点 | **设备级 ACK 已实现；跨设备未读一致未实现/需单独核实、待测**：宿主按（会话, 设备）记录已读游标并单调裁剪到 head；客户端推进本地已读并尽力发一次回执；宿主无读位点读取/同步路由，未读按本机 `readSeqFor` 计算。 | 宿主 [messages_module.dart:205](../apps/host/lib/src/messages/messages_module.dart#L205)、[:1518-1568](../apps/host/lib/src/messages/messages_module.dart#L1518-L1568)；[messages_migrations.dart:22](../apps/host/lib/src/messages/messages_migrations.dart#L22)；[sqlite_message_store.dart:336-352](../apps/host/lib/src/messages/sqlite_message_store.dart#L336-L352)；客户端 [runtime.dart:5654](../apps/client_flutter/lib/app/runtime.dart#L5654)、[:5698-5726](../apps/client_flutter/lib/app/runtime.dart#L5698-L5726)、[:1381-1389](../apps/client_flutter/lib/app/runtime.dart#L1381-L1389)。 | [message_ack_boundary_test.dart](../apps/host/test/message_ack_boundary_test.dart)（4 项）；[runtime_unread_test.dart](../apps/client_flutter/test/runtime_unread_test.dart)。 | **跨设备未读一致未实现/待测**；单设备已读不会清除另一设备未读；不据此声明 FR-09/AC-18 跨设备未读通过。 |

### 模拟器 / 真机 / 未执行项（分开列）

- **模拟器结果**：仓库内没有 S1 消息通知的模拟器执行记录；仅有设备集成测试定义 [notify_s1_smoke_test.dart](../apps/client_flutter/integration_test/notify_s1_smoke_test.dart) 与 [android-nightly.yml:34-68](../.github/workflows/android-nightly.yml#L34-L68) 的 API 36 emulator 脚本（含 `POST_NOTIFICATIONS` 授权与日志断言）；[requirements-traceability.md:543-544](requirements-traceability.md#L543-L544) 的 A8 记录当时“夜间设备与 HTTP workflow 尚未在 GitHub/真实宿主执行”。脚本存在不等于已执行，本项亦未运行模拟器/集成测试。
- **真机结果**：没有 S1 消息通知/点击打开/锁屏遮罩/后台保活的真机记录；`docs/acceptance.md` §Q 真机验收（2026-12-02）早于 S1 通知实现，其 AC-16/AC-30 行仍是“无消息通知消费者”的历史快照，不能替代消息通知验收。
- **非设备自动化用例（本项为文档对账，未重跑；结果以各 PR/CI 记录为准）**：宿主 `stream_hub_test.dart`、`group_rules_module_test.dart`、`group_rules_composition_test.dart`、`group_rules_host_test.dart`、`owner_s1_dispatch_test.dart`、`message_ack_boundary_test.dart`；客户端 `message_notification_policy_test.dart`、`runtime_message_notification_test.dart`、`latency_p0_stream_test.dart`、`runtime_unread_test.dart`；Android JVM `MessageNotificationWireTest.kt`。
- **未执行项**：模拟器/真机通知权限授予与撤销、后台保活时长、Doze/厂商省电、锁屏与悬浮预览、通知点击/冷启动/多会话通知；多人群主持、群聊 S2、跨设备未读一致、多设备同步、免打扰/静默窗、ntfy 兜底、通知栏快捷回复。

> 与历史/验收文档的关系：本文件第 133–137 行「明确未完成」及阶段六/七等段落保留为历史；`docs/acceptance.md` 的 AC-16/AC-30 与 `docs/requirements-traceability.md` 的 REQ-P1-04 仍按各自日期快照记录，本项不改写、不升级；后续验收对账需把“S1 本地通知已实现（仅活进程）+ 自动主持/跨设备未读/进程退出未实现或待测”分开登记。详细说明与证据链接见 [`docs/phase-one/notify-gap.md`](phase-one/notify-gap.md) 第 8 节。

## 2026-12-24 校准：人格写入口、约定改期与追问投影（PR-1）

> 对账基线 `main@4e68c9b6`。本节只追加当前契约变化，不改写上文历史段落。
>
> - **人格权限**：`docs/architecture/02-decisions.md` 第 1 行与 `docs/modules/M06-ai-core.md` 规则 1 已按 2026-12-24 修订更新——AI actor 无论锁定与否都只能写 P2，触及 P0/P1 或 `replaceV2` 一律拒绝；上文关于"P0/P1 锁定/A1"的历史表述按当时口径保留，以修订后的决策与模块文档为准。
> - **约定**：新增 `reschedule`（同 root + 排期代次 + 命令幂等 + CAS），提醒按代次确认；迁移 1330。
> - **追问**：新增 `organism_events` 事件账本与 `organism_commitment_followups` 唯一占位（迁移 1331），追问完成标记与投递同事务；候选锚点为"事情具备结果的时间"，每条约定最多追问一次且改期不重发；`proactive_life_context` 不再把未来计划写成正在发生，旧 `life_followups` 不再提前 12 小时进入提示。
> - **开关**：`JINGYU_ORGANISM_COMMITMENT_PROJECTION` 默认 `off`；`shadow` 旁路只计算；`pilot:<ownerId>:<aiProfileId>` 单实例试点。
> - **未交付**：情绪/身体/输出完整性/记忆整理/人格偏好增量等见 [`docs/persona-rethink-2026-12-24.md`](persona-rethink-2026-12-24.md)；真机、真实模型双盲与自然长周期未验证。

## 2026-12-27：R3/V2 候选与 G8 退役后的最终验证状态

> 候选 `8d7f0747d755bd56e585345847590bc58a3185ac`。本节只追加当前证据与缺口，不改写前面任何历史快照。完整发布验证见 [`r3/v2/README.md`](r3/v2/README.md)，62 项 AC/NFR/CR 见 [`r3/v2/acceptance-matrix.md`](r3/v2/acceptance-matrix.md)。

| 面 | 候选实际状态与证据 | 未完成/未验证边界 |
|---|---|---|
| 宿主 Agent 执行层 | G8 #509 已退役；旧 `agent_broker/agent_tools/agent_read_tools/agent_write_tools/agent_scheduled_delivery/agent_event_bus` 套件已删除，不再作为通过依据。当前替代证据：`agent_retirement_test` 2/2、`agent_history_module_test` 4/4、`g8_writeback_fence_test` 2/2。 | 历史保留只读；私有 DSH 实际执行端口、真实换机与旧备份真机恢复未验证。 |
| 全量自动化 | CI run `52029410031` 12/12 全绿；宿主 4257 过/31 跳/0 败，客户端 5038 过/63 跳/0 败；Node 137/137；导入门禁 0 new edges。 | 跳过用例不计通过；测试替身不冒充真实设备、真实模型、厂商通道。 |
| 跨用户/撤权/删除/重复执行/G7 | 跨用户回归、F-03/A-04、删除水位、迟到回执 evidence-only、租约/operations/routes 在候选 CI 有非零通过记录。 | 真机多账号、双端同时在线、真实外部 operationKey/扣费对账未验证。 |
| 通知与群 AI | S1 本机通知（活进程）与群规则单轮快速回复保留；P3-02 的本节历史说明由 V2 追加候选证据索引。 | 进程退出推送、Doze/OEM、锁屏正文隐藏、自动主持、跨设备未读仍未验证或未实现。HTTP 冒烟缺真实宿主/测试账号 secrets。 |
| 制品与更新 | 本地通用 debug APK 完成许可、签名读取、版本化更新暂存与摘要相等校验；宿主+客户端更新自动化用例在候选 CI 全绿。 | debug 包不可分发；正式 AAB/universal/per-ABI 签名包因 production secrets 缺失未产出；真机升级/回滚未验证。 |
| v4.3 世界/形象 | 世界同步与 VRM 资产库代码入口、相关自动化用例存在；AC-36/37/38 新状态按候选记录。 | 双机帧率/P95/无幽灵穿墙、好友 VRM 真机可见、真实模型接地回答仍受阻；AC-24 卡通化身主路径、CR-08 生产主持链待实现。 |

**结论**：R3/V2 已把“当前实现/自动化证据”和“完整验收/发布放行”分开登记。当前候选**不具备正式生产发布放行证据完整性**；缺环境项逐项给出补验步骤，已执行失败保留原日志。
