# 需求追踪与验收

基线：需求v4.2及2026-11-13原始答复；代码主干`b4ab568`（M01 PR #6、M02 PR #9及后端增量PR #7已合并）。本记录仅覆盖已调查要求，不宣称完整需求矩阵或全产品验收。

| ID | 来源/章节 | 要求摘要 | 审批 | 可观察验收 | 实现 | 检查/证据 | 状态与缺口 |
|---|---|---|---|---|---|---|---|
| REQ-001 | plugins/01-plugin-spec §3–4 | 插件私有存储隔离、激活期持续、停用释放 | 已授权 | 指令连续读写相同状态，插件间隔离，权限快照，失效上下文拒绝访问 | client_kit/plugin_host.dart | plugin_context_test；RED先观察丢状态/扩权/停用后仍可调用，再修复GREEN | 验证通过（内存生命周期），不声明重启持久化 |
| REQ-002 | FR-63 / decisions B-6 | 20GB默认可调；80%告警；满额拒>50MB文件；磁盘<10%全停 | 已授权 | 大小/比例精确边界、文字图片不计配额、语音可发 | lifecycle/quota.dart | quota_test：16个测试 | 纯策略通过；未接入实际计量/上传；技术单位GiB/MiB |
| REQ-003 | decisions B-6 | 8MB分片、每账号并发≤3 | 已授权 | 第4个许可拒绝，账号隔离、重复/跨gate释放不增名额 | UploadGate | quota_test | 纯策略通过；未执行真实上传 |
| REQ-004 | FR-04～07 / M02 | 持久账号、邀请、设备与鉴权 | 已授权 | 主干M02契约/HTTP/持久化验收 | 主干PR #9 | 沿用canonical主干tests，不维护第二套账号 | 已合并；本票最终全仓须重验 |
| REQ-005 | FR-09 / M11 | Android与Windows客户端 | 已授权 | 双端构建/设备行为/真实Before–After | 独立PR #8 | 本票未运行客户端验收 | 未完成，不声明草案可用 |
| REQ-006 | FR-14 / M03 | 单调seq、幂等、差集、持久ack | 已授权 | 并发重放不重复，重启保持，加密落盘不出现正文 | messages/服务端认证ack路由`Routes.messageAck`、MessagesModule；sqlite_message_store.dart既有head clamp | sqlite_message_store_test15、host_test默认装配回归、message_ack_boundary_test真实撤销/轮转/身份错配/缺策略/无写入/持久化4项；host472项及全仓543项与各包analysis通过 | 服务端ack路由局部已验证；撤权在途遵C-5，WebSocket、客户端last_ack持久化和跨端未读UI未接入，AC-18未全验收 |
| REQ-007 | FR-22 / M04 | 群成员服务器权限 | 已授权 | 非成员不可列出/读取/发送；仅owner加成员；有效账号检查 | social/conversation_service.dart、social_routes.dart、Migration300 | conversation_membership_test 6项、social_routes_test 7项 | 局部通过；好友/私聊/拉黑/群角色/退出未完成 |
| REQ-008 | decisions C-1 | 房主可选择仅入群后历史 | 已授权 | 同Tx取head+1，服务器忽略越界afterSeq，分页不泄露旧内容 | HistoryMembershipCheck、MessagesModule._sync | message_membership_boundary_test 2项；默认host端到端补充验证 | 局部通过；不把客户端过滤当权限 |
| REQ-009 | M01/M03/M04工程约束 | 统一迁移装配 | 已授权 | 默认单库顺序1/100/200/300、旧M01默认不变 | StorageModule optional migrations、defaultModules | storage_extra_migrations_test 1项，先缺参数RED后GREEN | 局部通过，最终全仓重验 |
| REQ-010 | FR-57 / NFR-06 / M05 | owner隔离provider配置与密钥不回读 | 已授权 | A/B CRUD隔离、仅掩码响应、安全审计、加密AAD绑定 | models/provider_registry.dart、models_module.dart、Migration500 | provider8+HTTP6测试，独立review无新严重发现；已保存provider目录发现另见REQ-053 | 局部通过，已挂配置路由；保存前连接测试未完成 |
| REQ-011 | M05/M06身份接口 | AiId与AccountId显式映射 | 工程前置 | 有效AI+当前operator才可注册/解析，跨owner404，独立随机档案ID | ai_identity.dart、Migration501 | 11项identity+6项注册HTTP测试 | 局部通过；尚无人格业务/新AI创建HTTP |
| REQ-012 | NFR-05 / M05 | DNS校验与真实连接一致、TLS原域验证 | 已授权 | pinned IP、拒私网答案、HTTPS不明文、证书/hostname拒绝、3xx不跟 | security/guarded_http.dart + process_http.dart | guarded13/process6真实本地HTTP/TLS测试；独立review复验 | 单独guarded仅原型，生产经子进程回收；不宣称所有保留地址全覆盖 |
| REQ-013 | FR-57 / M05 | 单次OpenAI-compatible规范响应 | 已授权 | 保留base path、严格usage/roles、安全错误，无retry/fallback | openai_chat_adapter.dart | 10项测试含int溢出与错误脱敏 | 局部通过；接内部budget/binding/runtime，无真实公网或自动AI回复链 |
| REQ-014 | FR-58 / B-5 / M05 | 独立绑定与停用保留 | 已授权 | chatFast不读chat，跨owner404，model空白拒绝，有引用provider不可删除 | binding_matrix/config_routes、502 | binding12/config7/provider8、真实SQLite | 验证通过的局部；无有序fallback |
| REQ-015 | FR-48/58 | 显式预算与真实用量硬停 | 已授权 | 无默认总额/时区、未知用量阻断、begin同Tx层策略、幂等结算 | usage_meter/budget_configuration/model_gateway、503/504 | usage13/budget10/gateway19/runtime5，独立review关闭竞态 | 内部调用链通过，非自动回复产品验收；在途可超额但照实入账 |
| REQ-016 | NFR-05 / 网络生命周期 | 超时可靠回收出站TLS | 工程前置 | kill并wait退出，peer断开，名额恢复，秘密仅stdin | process_http/http_worker | process6+原guarded13，真实Windows停滞TLS重复3次 | 验证通过；生产组合用process，不单独使用guarded原型 |
| REQ-017 | FR-49/50 / M06 / A-7 | 加密记忆与采集闸门 | 已授权局部 | opt-out零写入、空分类T1、pending不注入、T2 model用途排除、模型不能自确认 | ai/memory/memory_store、可选Migration600 | memory7项真实SQLite/AES，空分类先RED后修；父独立复跑7项及host analyze通过 | 内部仓储验证通过，未生产装配；fixture授权不能算跨用户/外部群传播权限 |
| REQ-018 | FR-08/22 / M04 | 好友同意、拉黑与私聊只读 | 已授权 | target接受才好友；拉黑双向和人类AI继承；解除需重新申请；既有私聊只读 | friendship_service/routes 301、private_conversations/routes 302、CombinedMembership | friend9/HTTP5/private7/HTTP5、重排装配1，独立review | 后端链路通过；AI预授权/双端UI未完成 |
| REQ-019 | FR-48 / 2026-11-13长期上下文要求 | 显式窗口预算与少量相关召回 | 已授权 | 固定人格不裁剪、完整近期轮次、来源与scope/topK阈值、省略ID可见 | ai/context/context_assembler | 21项含万轮历史、Unicode、计数overhead、恶意召回角色隔离，独立review | 内部装箱通过；精确tokenizer、持久重要事实召回及端到端延迟未验，不承诺零遗忘 |
| REQ-020 | FR-41 / decisions A1 / 长期人格隔离要求 | 人格分层版本、锁定和撤回 | 已授权 | P0/P1锁生效、P2自主；canonical AI才能迭代；证据/CAS/不可替换历史/加密隔离 | ai/persona/persona_service、601；默认PersonaModule owner HTTP initialize/current/edit/lock | 内部21项SQLite/AES；HTTP13项与默认装配2项、host_models2项合跑38通过；默认缺路由404 RED，analysis清洁；独立静态review无Critical/Important | operator手动配置及有界history/revert HTTP已接默认宿主：版本升序分页默认50、上限100，仅解密返回条目；revert以所选before完整快照追加新版本，保留当前锁（也会撤销之后的内容修改）。本增量证据见下方“人格历史与恢复”记录。不含UI/自迭代触发/记忆授权，不算端到端抗污染已完成 |
| REQ-021 | FR-48 / 长期上下文要求 | 人格与窗口到模型调用一致 | 已授权局部 | 当前卡固定提示、输出预留max_tokens一致、profile/provider/model精确匹配、换绑不误用tokenizer | ContextualChat、runtime/gateway expected pair | contextual10/gateway-runtime35，父合跑58与review关闭profile错绑Important | 内部组合通过；无自动回复入口/真实tokenizer/记忆ACL默认 |
| REQ-022 | FR-42/45 / M06 | 60秒规则心跳与恢复gap | 已授权局部 | 不调模型，每60秒至多一条；重启只记一次gap不造活动；当前owner权限 | LifeEngine、可选602 | life13项Clock/SQLite/回滚/枚举SQL/错误脱敏，独立review | 内部规则能力通过；未生产调度/主动行为/静默窗 |
| REQ-023 | FR-22 / AC-32 | 群主转让、成员退出及AI移除 | 已授权 | 有效成员间转让；群主不能孤儿退出；退出立即撤权；operator仅撤回自己的AI | conversation_service、group_management_routes | service17/HTTP5+装配回归，独立review | 后端通过；群管理员角色与UI未完成 |
| REQ-024 | FR-23 / A3/A4 | 群AI发言限额与配置 | 已授权局部 | 群主控cap/主持/静音，AI owner控间隔，跨午夜轮次限额，自主插话间隔 | group_ai_policy/routes、303 | policy14/HTTP19，review发现跨日/间隔/整数溢出先RED后修，父合跑58 | 策略与配置已验证；admission尚未与实际AI发言事务接线 |
| REQ-025 | FR-25 / C1 | 话题引用元数据与父群历史权限 | 已授权局部 | root不可见即404、逐source历史边界、关联仅sender/owner、scope使用profile ID、认证元数据HTTP | TopicService/topic_routes、304默认装配 | service17/HTTP8、父33集成测试与host分析通过；scope混用先RED后修，独立review | 元数据子集通过；话题回复、AI上下文、撤权未完成 |
| REQ-026 | FR-04 / M02 | 人类管理自己的独立AI账户 | 已授权局部 | 非管理员可创建自身AI、管理员无跨owner覆盖；列表当前归属、allowlist字段；创建无凭据/好友/私聊副作用 | AccountsModule ownAiAccounts / live AccountSession.ownAiMetadata | 9项真实SQLite+重启/撤销/越权测试，父17项集成回归，独立静态review | 账号接口已验证；profile/persona/好友与完整创建向导仍单独处理 |

| REQ-027 | FR-38/39/60 / plugin lifecycle contract | 并发安全的插件隔离与卸载 | 已授权 | pending ID唯一、贡献按实例原子发布、失败隔离、卸载立即撤销并清理取消激活、清理重入无死锁 | PluginHost / PluginRegistrar / PluginContext | 14个Completer/Stream订阅回归先RED后GREEN，最新clientkit32、全仓检查及独立复审通过 | 激活永不settle时资源清理不能强制完成；不构成恶意原生Dart插件沙箱 |

| REQ-029 | FR-15 / M03 / AC-19(编辑留痕) | 消息编辑与旧版本留痕 | 已授权局部 | 仅发送者编辑未撤回消息；旧正文加密入message_edits；当前正文更新；审计只记edit_id；旧版仅管理员路由可读，普通成员403 | messages/edit、迁移206、MessagesModule._edit(admin _editHistory)、Routes.messageEdit(s) | 契约(内存+SQLite)编辑历史一致性与message_edit_test真实SQLite/Audit 3项，先RED后GREEN；复审修复会话作用域与插入顺序后host490/全仓561通过 | 服务端编辑子能力；无客户端标记"已编辑"UI，无重新生成 |
| REQ-030 | FR-20 / M03 / AC-19(定时) / B-4 | 定时消息入库、到点投递、取消 | 已授权局部 | deliverAt必须未来；仅成员可建；仅发送者可取消；到点追加一次；>24h未投标记expired不补发 | messages/scheduled.dart、迁移207、MessagesModule 调度路由+30s timer | message_scheduled_test真实SQLite/FakeClock 5项（投递一次/取消/拒绝/过期/亚秒不提前），先RED后GREEN；全仓566项与各包analysis通过 | 服务端定时能力；无客户端入口、无“未发出”通知通道 |
| REQ-031 | FR-15 / M03 / AC-19(表情回应) | 消息表情回应（tapback） | 已授权局部 | 成员对可见消息切换同一emoji添加/取消；非成员/未知消息404、匿名401、空/超长/非字符串emoji 400；按消息列出回应 | messages/reactions.dart、迁移208、MessagesModule 路由 | message_reactions_test真实SQLite 2项，先RED后GREEN；全仓568项与各包analysis通过 | 服务端回应子能力；回应未嵌入同步载荷、无客户端交互 |
| REQ-034 | FR-17 / AC-20 / 需求方A+B选择 | 搜索加密盲索引（B） | 已授权 | 只存token HMAC与message id；密钥列加密；发送/编辑重建、撤回清除；查询候选解密校验+可见性过滤；无明文索引 | messages/blind_index.dart、迁移210、MessagesModule钩子、MessageSearchService | blind_index_test真实SQLite 3项+message_search集成mode=blind，先RED后GREEN；全仓576项与analysis通过 | B已落地消息；A客户端FTS待M11；收藏/文件/链接/动态待对应数据模型 |
| REQ-033 | FR-15 / M03 / AC-19(置顶) | 会话内消息置顶 | 已授权局部 | 成员可置顶/取消可见消息；单会话≤50；重复置顶幂等；非成员/未知消息404、匿名401 | messages/pins.dart、迁移209、MessagesModule 路由 | message_pins_test真实SQLite 2项，先RED后GREEN；全仓573项与各包analysis通过 | 服务端置顶子能力；无客户端置顶面板、无上限提示UI |
| REQ-032 | FR-17 / M03 / AC-20 | 全局消息搜索按可见范围过滤 | 已授权局部 | 仅返回调用者可读会话且不早于入群历史的命中；支持senderId/kind/from/to/limit；匿名401、缺q/坏limit/kind/from 400 | messages/search.dart、MessagesModule._search、Routes.search | message_search_test真实SQLite 3项（跨会话隔离/joined历史/参数拒绝），先RED后GREEN；全仓571项与各包analysis通过 | 服务端有界扫描；非FTS5性能实现，无收藏/文件/动态搜索与客户端 |
| REQ-028 | FR-15 / M03 / AC-19(撤回) | 消息撤回：24h、留审计、无正文 | 已授权局部 | 仅发送者24h内可撤回；成功后同步只回占位、seq不变；审计无正文；他人/非成员/未知/超时/重复拒绝且数据不变 | messages/message_store.recall、sqlite迁移205、MessagesModule._recall、Routes.messageRecall | 契约(内存+SQLite，含正文为撤回占位的两实现一致性)与message_recall_test真实SQLite/Audit/FakeClock 7项 | 服务端撤回子能力；闪照/搜索/附件与客户端入口未完成 |

| REQ-035 | FR-16/17 / AC-20 / 收藏与文件等搜索授权 | 本人收藏基础与收藏搜索 | 已授权局部 | 收藏仅本人可列/搜/删；消息引用按当前成员/历史/撤回状态决定可见性；无正文快照；标题内容加密；type=favorite独立分流；坏输入400/密文损坏500 | FavoritesService、Migration211、MessagesModule收藏与搜索路由 | favorites_test 9项真实SQLite回归；search/assembly合跑14项；最终全仓585项（host514）与所有包analysis通过，独立复审无剩余Important | 自填文本/链接/文件元数据及消息引用子集；未实现真实附件内容、A客户端FTS、收藏盲索引与十分钟物理清理 |

| REQ-036 | FR-16/17 / AC-20 / 收藏专用盲索引授权 | 收藏专用加密盲索引 | 已授权局部 | 只存 token HMAC 与收藏 id；密钥独立行 `favorite-index` 列加密；新增/删除维护 token；搜索候选解密校验 + 全量扫描兜底（任意子串召回与无索引扫描一致）；消息引用只索引标题、正文以实时来源为准 | messages/favorite_blind_index.dart、Migration212、FavoritesService(可选blind) | favorite_blind_index_test 真实SQLite 9项（HMAC不含明文/密钥加密/盲命中与候选范围/盲与扫描结果一致/消息来源编辑与撤回/owner隔离/损坏失败关闭/候选满额跳过扫描） | 服务端收藏搜索候选加速（命中满额时提速；常见小结果集仍会扫描）；token 等值/频率泄露，非明文FTS；不替代附件/动态搜索 |
| REQ-037 | FR-62/63 / M03 附件与配额 | 附件上传与内容提取 | 已授权局部 | 分片顺序上传与断点续传幂等；声明大小与 sha256 校验后落 blob；文本类正文抽取（html去标签/实体、json/xml、utf8容忍非法字节、1MiB上限）加密存；owner或会话成员可见、owner删除；配额/磁盘<10% 闸门 | messages/attachments.dart、attachment_extraction.dart、attachments_module.dart、Migration213、Routes 附件路由、默认宿主装配 AttachmentsModule | attachments_test 真实SQLite/AES/临时mediaDir 17项（抽取各类型/分片往返复原/续传/大小-sha拒绝/可见性/删除/配额/磁盘<10%/HTTP 401与400/往返/恶意id拒绝/会话成员校验） | 服务端能力；对外分片 512KiB 以适配 1MiB JSON 传输；单附件≤128MiB、正文抽取仅≤4MiB；M12 真实配额/磁盘探测未接线（默认按充足，仅限 pending 上传数=3）；PDF/DOCX/图片/音视频正文未抽取（如实标 unsupported） |
| REQ-037A | v4.2 FR-62；#131 B / R2 | 未完成分片可续传 | 已授权局部 | 按 SQLite 已提交进度继续；有效重试不改已收字节，下一片或完成时去掉未提交尾部；已提交前缀短缺、越权不写；并发完成仅发布一份 | [AttachmentService](../apps/host/lib/src/messages/attachments.dart) | Windows / Dart 3.14，基线 e43cde7：[attachments_test](../apps/host/test/attachments_test.dart) 8 个断点/并发/边界回归，附件相关定向套件 38 通过，使用真实 SQLite 和临时文件 | 单宿主进程内自动化验证通过；不覆盖跨进程协调、完成阶段崩溃恢复、客户端选文件/播放或 Android 真机 |
| REQ-038 | FR-17 / M11 客户端搜索 | 客户端本地索引（A） | 已授权局部 | 按账号隔离正向+倒排；增/改/删；AND缩候选+contains复核；会话过滤/limit/seq升序；单CJK字与Latin子串可命中；清除账号；JSON快照导入导出 | jingyu_client_kit/local_search_index.dart | local_search_index_test 15项 + client_kit整包47项，analyze无问题 | 纯 Dart 能力；未接入 M11 Flutter 外壳（PR#8 未合并），落盘加密由外壳负责 |
| REQ-039 | FR-17/FR-62 / M03 附件消息与文件搜索 | 附件消息引用与附件正文搜索 | 已授权局部 | 消息可引用发送者本人且上传即绑定该会话的附件；他人附件/跨会话/未知/非法引用拒绝；`GET /search?type=file` 仅在本人自有附件内按已抽取正文包含匹配并返回片段，隔离他人 | messages/attachments.dart(assertSendable/searchOwn)、messages_module._send/_search、Routes.search type=file、默认宿主装配 | attachment_message_test 真实SQLite/AES 6项（引用成功/他人404/跨会话400/未知404/非字符串400/文本发送不受影响/file搜索自有一致与他人隔离）；attachments_test 17项仍通过 | 服务端能力；文件搜索仅本人私有、基于已抽取正文（≤4MiB），非跨用户/动态搜索；二进制正文未抽取 |
| REQ-040 | FR-16 / AC-20 收藏标签与备注 | 收藏标签与备注及按标签过滤 | 已授权局部 | 收藏可带≤20个标签（每个≤50字符）与备注（≤2000字符），标签/备注加密存储；列表返回 tags/note；`GET /favorites?tag=` 大小写不敏感按标签过滤；搜索匹配标签与备注文本；`PATCH /favorites/{id}` 整体替换标签/备注（null 清空）并重索引；旧收藏 tags/note 为空 | messages/favorites.dart、Migration214、MessagesModule._addFavorite/_listFavorites/_updateFavorite | favorite_tags_test 真实SQLite 8项（加密落库/返回/搜索标签备注/非法拒绝/无标签为空/标签过滤/更新替换与重索引/仅本人可改）；favorites_test 9项仍通过 | 服务端局部；AI“她的收藏”与客户端UI未做 |
| REQ-041 | FR-22 / M04 群公告 | 群公告设置与读取 | 已授权局部 | 仅群主可设置/清空（≤2000字符），公告加密落库（AAD 绑定会话 id）；成员可读、非成员404、匿名401；空串清空；非群主设置404 | social/conversation_service.dart(setAnnouncement/getAnnouncement)、Migration305、group_management_routes PUT/GET、Routes.groupAnnouncement、默认宿主装配 | group_announcement_test 真实SQLite/AES 2项（设置/成员读/非成员拒绝/非群主拒绝/加密落库/清空/超长与坏字段400） | 服务端能力；群公告为纯文本；群管理员角色与客户端UI未做 |
| REQ-042 | FR-22 / M04 群成员列表 | 群成员列表接口 | 已授权局部 | 当前成员可 `GET /conversations/{id}/members` 获取 accountId/isOwner/joinedAt；非成员 404、匿名 401 | social/conversation_service.dart(listMembers)、social_routes GET、Routes.conversationMembers | group_members_test 真实SQLite 2项（成员可见含群主标记/非成员拒绝/匿名401）；social_routes 与 conversation_membership 回归 | 服务端只读列表；群名片、群管理员角色与客户端UI未做 |

| REQ-044 | v4.2 FR-48:393 / FR-58:468 | 当前operator读取AI今日已记录token按层/能力汇总 | 已授权局部 | 当前active canonical owner/profile同Tx核验，服务端时钟+持久显式offset取日；已结算计数精确decimal-string BigInt聚合、超额/零可见；所有日期pending按能力单独标记；旧owner数据不泄漏，无admin绕过；无账本写入/网络调用 | UsageSummary、usage_routes、ModelsModule、Routes.aiUsage | usage_summary_test 15真实SQLite/HTTP，缺路由404 RED；usage/budget/assembly合跑40通过、analysis清洁；独立复跑38通过无Critical/Important | 后端部分能力，非双端面板/周趋势/费用/provider归因；未完成全FR-48/58验收 |
| REQ-043 | FR-14 / M11 客户端本地数据 | 客户端本地消息缓存 | 已授权局部 | 按账号/会话/seq 有序保存；同身份同 seq 覆盖(编辑)，冲突身份拒绝；深不可变正文；撤回终态拒绝旧同步页与旧快照复活；afterSeq/limit 分页；账号与会话隔离；版本化快照整体验证后原子导入；纯内存不落盘 | jingyu_client_kit/local_message_cache.dart | local_message_cache_test 17项 + client_kit整包49项，analyze无问题；8个初始回归先RED，旧快照复活回归追加RED→GREEN | 纯 Dart 能力；未接入 M11 Flutter 外壳，加密持久化由外壳负责；不含网络同步 |

| REQ-045 | v4.2 FR-48:393 用量趋势后端子集 | owner读取滚动七个已记录预算日token趋势（不是calendar/ISO本周） | 已授权局部 | 当前active canonical owner/profile同Tx核验；持久显式offset+服务端时钟只采样一次；七个升序记录日含零填充/分层BigInt字符串总量/日pending，另标所有历史pending；不重分历史offset/不藏超额，不写账本配置审计 | UsageTrend、usage_trend_routes、ModelsModule、Routes.aiUsageTrend | usage_trend_test 14真实SQLite/HTTP，缺路由404 RED；usage/budget/assembly合跑39通过、analysis清洁；独立静态review无严重项 | 后端rolling7 recordedBudgetDay，仅记录token；非费用/provider归因/历史预算利用率/周一周日定义/双端UI完整交付 |
| REQ-046 | v4.2 FR-07:99–101 / NFR-07/10 | 管理员分页读取全局审计envelope | 已授权局部 | Access.admin+同Tx真实hash/设备/账号/expiry/refresh行/active human admin复核；按id独占游标LIMIT+1，decimal-string ID；仅六字段、不选meta或正文，不更改audit source/schema | AdminAuditModule、AdminAuditReader、默认宿主、Routes.adminAudit | read11+默认host2+storage/accounts回归合跑32通过，缺路由404 RED，analysis清洁；同Tx revoke/只准Tx SELECT spy/JS超精度与int64边界/失效权限覆盖 | 不含UI/全部审计来源/筛选导出/保留删除政策；A8旧正文路由独立，游标不作永久复制保证；认证仍可touch设备last_used_at |
| REQ-047 | v4.2 FR-18:164–167 | 当前账号持久化自身会话置顶偏好 | 已授权后端子集 | GET缺省false无写入；PUT仅pinned bool，按account+conversation隔离；active canonical账号/唯一group-direct实体/当前成员与操作同Tx；歧义ID/非成员无admin绕过；私聊沿读权限不依赖发帖许可 | ConversationPreferences、306、SocialModule路由、Routes.conversationPreferences | 9服务/HTTP+升级1+默认host2，含真实认证宿主/重启/旧库升级/无嵌套Tx/回滚/权限失效；与private/dependency/assembly合跑20通过、analysis清洁；缺路由404 RED；独立静态无Critical/Important | 仅后端偏好，不排序既有会话列表、不含mute/folders/theme/UI；退出保留但不可读，重新符合当前成员条件恢复；既有session复核不冒称同Tx吊销 |
| REQ-048 | v4.2 FR-22:187–190 | 当前human群主更新群名 | 已授权后端子集 | exact name:string，raw≤100/trim沿create；owner相等+active human+当前成员与name-only UPDATE同Tx；admin/legacyAI/失效身份不绕过；成功审计无名字 | ConversationService.setName、group_management_routes、Routes.groupName | group_name7+defaultsmoke1及group/membership/dependency回归31通过，缺路由404 RED、analysis清洁；真实默认宿主/重启/Tx-only/rollback/disabledservice/权限失效；独立静态无Critical/Important | 无UI/头像/群admin角色/消息通知；既有audit独立写与session边界未加强，非完整FR22 |
| REQ-049 | FR-10/14 / NFR-03 | 发件箱并发flush共享单一FIFO提交 | 已授权可靠性修复 | 调callback前发布flight；重叠调用共享首调用callbacks/report/error，无隐式retry；transient保队首，永久失败drop一次；throw释放guard；追加项仍按序 | client_kit Outbox.flush/_drain | deterministic RED实际submit2应1；12并发/错误/reentry测试，全client44通过、analysis清洁；独立review另记PR | 不含客户端持久化/草稿/Flutter/完整AC18；callback不得await自己阻塞的flight；body/restore语义未改 |
| REQ-050 | FR-14 / AC-18可靠重试支撑 | queued JSON正文容器快照避免同ID重试内容变异 | 已授权可靠性修复 | OutboxItem构造深拷贝冻结map/list；原输入可变但不再alias；公开body容器不可改，ID/time/attempts/restoreidentity不变；不提前JSONencode/validator | client_kit OutboxItem/_snapshotBody | alias实际JSON变异RED；7snapshot+全client39通过、analysis清洁；覆盖nested/source/retry/restore/protocol/customleaf/cycle | 不复制任意customleaf/不承诺其不可变；无持久化/Flutter/flight/完整AC18；外部写queuedbody改为UnsupportedError |

| REQ-051 | v4.2 FR-07:98–101 | 管理员累计已记录token全局汇总 | 已授权后端子集 | 同Tx当前hash/账号设备/expiry/refresh行/activehumanadmin复核，所有retained ledger rows已知BigInt精确聚合、完整layer/cap映射与unknown标记；不返回owner/profile/requestID/body/key，不过滤历史disabled/transferred记录 | AdminUsageReader/Module、默认宿主、Routes.adminUsage | 新usage8+默认smoke1+既有usage/budget回归共32通过，route404 RED、analysis清洁；真实默认认证/重启/大计数/历史权限/Tx-only pre-read撤销/安全投影 | O(N)全账本materialize与串行BEGIN IMMEDIATE可阻塞DB，非执行有界/计费/全部平台完整使用量；无UI/schema/meterpolicy变化 |
| REQ-052 | protocol严格Err契约 / FR14可靠性支撑 | 非finite整数输入安全拒绝 | 已授权局部修复 | _asInt转换前要求double.isFinite；合法JSON指数溢出不抛toInt异常，有限整数double兼容；不改finite范围/sequence/schema | codec._asInt | 1e999合法JSON实际UnsupportedError RED；13新增+原9=protocol22通过、analysis清洁，raw/map五入口正负溢出/finite/fraction/NaN覆盖 | 无实际生产decode调用点，不宣称host远程漏洞；无UI/协议版本变化 |

| REQ-054 | v4.2 FR43 / M06 social_level | operator显式保存每个AI的L0–L4配置 | 已授权配置子集 | 缺省unconfigured无写；active canonical owner/AI/profile同Tx；严格等级与owner隔离，转移不继承、转回保留旧owner设置；metadata审计 | SocialLevelModule、SocialLevelService/Store、SQLite、Migration603、Routes.aiSocialLevel、默认宿主 | 缺路由404先RED；22契约/SQLite/HTTP/装配通过与analysisclean；时间overflowRED→canonicalUTC修复；升级无backfill/保留persona-life、CHECK、同owner多profile、audit身份时间覆盖 | 配置前置，不含L0取消/实际AI回复/好友同意/L4开关或完整FR43/AC04；audit postcommit非原子，身份token与数据Tx边界分开 |
| REQ-053 | v4.2 FR-57 / M05 provider模型发现 | 当前owner查询已保存启用provider的模型目录 | 已授权M05子集 | 真实bearer/账号设备复核，owner隔离无admin绕过；保留base path且受保护GET；响应仅去重id，拒畸形/越界/密钥回显，无付费生成/绑定/用量写入 | ProviderModelDiscovery、ModelsModule、Routes.modelProviderModels、默认host受限process request注入 | 缺路由404及缺DI先RED；23项SQLite/HTTP/装配定向检查和相关analysis通过；独立静态review无Critical/Important，C1控制符反馈已RED→GREEN | 后端已保存OpenAI兼容目录子集；无真实外部provider互通、保存前连接测试、客户端选择UI或完整FR57验收；现有UrlGuard地址范围与可信worker部署边界不扩大保证 |

## 验证口径
2026-11-13在当前增量上，31项新持久消息/群权限/HTTP/迁移测试主代理及独立审查均通过；全仓 `tool/check.ps1` 输出 `ALL CHECKS PASSED`：core 20、protocol 9、host_kit 10、client_kit 18、host 144，所有分析无问题。其后仅新增默认host的joined群端到端回归；`host_test.dart` 19项全部通过，最终host分析无问题。该回归验证真实登录后创建群、管理员非成员404、owner添加成员、服务器只返回入群后消息、列表可见。总计当前覆盖的各包测试为202项（全仓201项 + 后加的host回归1项），不是202条产品需求验收。旧工作树结果不作为未来提交通过证据。

最新子进程与预算runtime工作树完整执行 `tool/check.ps1`：`ALL CHECKS PASSED`，core20/protocol9/host_kit10/client_kit18/host272（总329），各包分析无问题。随后仅新增trusted worker配置装配1项，assembly2项通过、最终host analyze无问题，共覆盖330项，不代表330条需求验收。独立review发现的层降级竞态和legacy model生成pending两Important均先RED回归后修复并复验关闭；config路由account/device与bearer匹配也已回归通过。

最新好友/私聊、上下文与人格并行增量已完整执行 `tool/check.ps1`：ALL CHECKS PASSED，core20/protocol9/host_kit10/client_kit18/host349，总406项，各包分析无问题。随后仅加强模块重排测试的私聊路由断言，该目标再次通过。Social缺accounts依赖的404回归已RED→GREEN；persona SQL REPLACE不可变历史回归已RED→GREEN。上下文与人格内部能力仍不计全产品长期可靠性验收。

2026-11-14 ContextualChat与规则心跳增量全仓 `tool/check.ps1` 再次ALL CHECKS PASSED：core20/protocol9/host_kit10/client_kit18/host383，总440项，所有分析无问题。之后只校正迁移号说明注释及本文档，不改可执行逻辑。profile换绑回归验证错误profile在pending前拒绝、preflight中换绑仍固定原已匹配dispatch。此为内部组合验证，不等于真实公网或长期产品使用验收。

2026-11-14群管理及AI设置增量修后 `tool/check.ps1` 完整执行 ALL CHECKS PASSED：core20/protocol9/host_kit10/client_kit18/host432，共489项，各包分析无问题。独立review复验跨午夜轮次、自主插话间隔和Duration溢出回归；AI admission未接实际消息发送事务，不能算自动群聊验收。

2026-11-14话题引用元数据与认证HTTP增量完整执行 `tool/check.ps1`：ALL CHECKS PASSED，core20/protocol9/host_kit10/client_kit18/host457，总514项，各包分析无问题；父33项装配/私聊回归与独立review通过。这不包含话题回复或AI上下文跟随验收。

2026-11-14自身AI账户HTTP增量完整执行 `tool/check.ps1`：ALL CHECKS PASSED，core20/protocol9/host_kit10/client_kit18/host466，总523项，各包分析无问题。父17项profile/账号装配回归与独立静态review通过；producer另跑31项现有账户兼容回归通过。新增账号接口不隐式产生好友、私聊、profile或persona。

2026-11-14插件生命周期并发修复后完整执行 `tool/check.ps1`：ALL CHECKS PASSED，core20/protocol9/host_kit10/client_kit32/host466，总537项，各包分析无问题。插件14项新增回归与clientkit全测32项通过；独立review确认同ID串用、跨插件回滚、pending取消清理及卸载重入路径已修复。新增群history边界和加入写入同一BEGIN IMMEDIATE事务，服务器同步强制最低seq。

2026-11-14设备ACK认证路由最终callback版本完整执行 `tool/check.ps1`：ALL CHECKS PASSED，core20/protocol9/host_kit10/client_kit32/host472，共543项，各包分析无问题。默认宿主与依赖重排24项通过，新增SQLite边界4项验证真实轮转/撤销、principal错配、拒绝无写入、缺策略及重开持久化；独立review未确认剩余Important。此为服务端游标传输子集，不是双端未读UI或完整AC-18验收。

2026-11-14消息撤回切片最终版完整执行 `tool/check.ps1`：ALL CHECKS PASSED，core20/protocol9/host_kit10/client_kit32/host483，共554项，各包分析无问题。撤回契约覆盖内存/SQLite（含正文恰为撤回占位的两实现一致性）；HTTP真实SQLite覆盖他人403、非成员/未知404、匿名401、恰好24h成功、24h+1s失败、内存Clock边界、审计失败不返回500。独立review确认的Important（内存按正文判定撤回状态）先RED后修。撤回与审计为两次写入，审计失败不回滚，是已知限制；编辑/定时/闪照/搜索/附件及客户端入口未完成。

2026-11-14消息编辑留痕切片完整执行 `tool/check.ps1`：ALL CHECKS PASSED，core20/protocol9/host_kit10/client_kit32/host488，共559项，各包分析无问题。覆盖仅发送者编辑、撤回后拒绝、越权403/非成员未知404/匿名401/畸形400、旧正文AAD加密不含明文、审计仅editId、管理员读旧版与成员403。无客户端"已编辑"UI与重新生成。

2026-11-14编辑历史复审修复后完整执行 `tool/check.ps1`：ALL CHECKS PASSED，core20/protocol9/host_kit10/client_kit32/host490，共561项，各包分析无问题。修复点：内存`editHistory`按会话过滤、SQLite按`rowid`插入顺序返回；契约新增多次编辑顺序与错误会话空结果用例。

2026-11-14定时消息切片及投递时间比较修复后完整执行 `tool/check.ps1`：ALL CHECKS PASSED，core20/protocol9/host_kit10/client_kit32/host495，共566项，各包分析无问题。覆盖未来时间校验、成员/发送者权限、到点投递一次、取消、>24h过期不投递、亚秒deliverAt不提前（按DateTime解析比较，不依赖ISO文本）。前一次全仓出现guarded_http真实TLS时序flake，单独复跑13/13通过、重跑全仓通过。无客户端入口与“未发出”通知。

2026-11-14消息表情回应切片完整执行 `tool/check.ps1`：ALL CHECKS PASSED，core20/protocol9/host_kit10/client_kit32/host497，共568项，各包分析无问题。覆盖添加/取消/列出、非成员/未知404、匿名401、空/超长/非字符串emoji 400。

2026-11-14消息搜索切片完整执行 `tool/check.ps1`：ALL CHECKS PASSED，core20/protocol9/host_kit10/client_kit32/host500，共571项，各包分析无问题。覆盖跨会话可见性隔离、joined历史不下发、发送者/类型过滤、匿名与畸形参数拒绝；实现为加密正文的有界扫描，不是FTS5。

2026-11-14消息置顶与搜索加密盲索引切片完整执行 `tool/check.ps1`：ALL CHECKS PASSED，core20/protocol9/host_kit10/client_kit32/host505，共576项，各包分析无问题。盲索引Token仅HMAC、密钥列加密；搜索命中mode=blind并可退化为scan；置顶上限50且幂等。

收藏与收藏搜索最终工作树完整执行 `tool/check.ps1`：ALL CHECKS PASSED，core20/protocol9/host_kit10/client_kit32/host514，共585项，所有包分析无问题。9项收藏SQLite回归验证搜索分流、owner隔离、当前来源权限/历史边界、来源编辑/撤回/退群、标题与内容加密、缺策略零解密、坏输入零写入、损坏密文安全错误与空标题误命中；独立只读复审无剩余Important。本证据仅覆盖收藏基础及type=favorite搜索，不计文件内容提取、本地FTS或完整AC-20验收。

2026-11-14 附件上传/内容提取、收藏专用盲索引、客户端本地索引增量（PR #16）：各包 `dart analyze --fatal-infos` 无问题；`jingyu_core` 20、`jingyu_protocol` 9、`jingyu_host_kit` 10、`jingyu_client_kit` 47（含 local_search_index_test 15）通过；新增 `favorite_blind_index_test` 9 与 `attachments_test` 17 通过；`apps/host` 定向 93 项（新能力 + 收藏/搜索/盲索引/配额/迁移/社交装配/撤回/默认宿主装配与HTTP/真实端口冒烟）通过，`guarded_http_test`+`process_http_test` 真实网络/TLS 19 项单独跑通过。因新增 attachments 模块与迁移 212/213，同步更新了默认宿主模块列表与迁移版本列表两处既有装配测试期望。全仓 `tool/check.ps1` 由 CI（windows-latest）执行。

2026-11-15 附件消息与文件搜索增量（PR #16 续）：新增 `AttachmentService.assertSendable` 与 `GET /search?type=file`（仅本人自有附件、按已抽取正文包含匹配并返回片段）。`attachment_message_test` 6 项真实 SQLite/AES 通过；`attachments_test` 17、`favorites_test` 9、`message_search_test` 3、`host_models_assembly_test` 2 合跑 37 项通过；`apps/host` analyze 无问题；全仓 `tool/check.ps1` 由 CI 执行。

## 人格历史与恢复（2026-11-15，REQ-020 增量）

- 基线 `3a94137`；实现为 `PersonaService.historyPage`、`PersonaModule` 的 `GET /persona/history` 与 `POST /persona/revert`、`Routes.aiPersonaHistory/aiPersonaRevert`；无迁移或依赖变更。
- 新HTTP用例先观察缺路由404而失败（修正损坏历史fixture需显式移除不可变触发器后重跑，确认失败原因仍为缺路由）；实现后服务/HTTP/默认宿主装配合跑43项通过，随后补102版本分页/内部history兼容及凭证边界。独立只读审查复跑44项，再对最新2项边界用例重跑通过；未发现Critical/Important。最终当前工作树host分析无问题，服务/HTTP/默认装配合跑45项通过。第一次全仓检查五包分析无问题、四个库测试通过，但host既有TLS时序用例在guarded_http_test.dart:499失败（16个socket期望、实际14）；单用例复跑在:501失败（期望16、实际17）。相关生产代码/用例未变更；全部guarded_http独立13项随后通过。生产/测试修订`2c207c7`的GitHub Windows完整检查（run 43670177925）最终SUCCESS，含全部包分析与测试；本机第二次完整复跑在工单重试时被中断，不计通过。第一轮625项host通过、1项既有时序失败已保留，不以局部通过覆盖失败记录。PR #32的完整CI通过支持本后端子集交付，不代表完整M06验收。
- 覆盖顺序/游标/默认50/上限100/终页、diff与原因/证据/快照、不可变历史、非owner/admin拒绝、旧凭据/账号或设备错配/撤销/过期、AI停用/归属转让/同owner不同profile、损坏sentinel不解密与选中行安全500、revert完整before恢复/当前锁保留/旧记录不变/重开持久化、并发CAS仅一项接受和输入拒绝无写入。
- 局限：行数上限不是字节或延迟上限；现有适配器对重复query键归一为单值，不宣称重复键拒绝；无人格UI、模型自迭代触发或生产记忆授权，不计完整M06或端到端产品验收。

## M09 Creative 只读装配与活动授权（2026-11-17）

| ID | 来源/版本/章节 | 原始要求摘要 | 审批状态 | 验收条件 | 实现位置 | 检查/证据 | 状态/缺口 |
|---|---|---|---|---|---|---|---|
| REQ-055 | v4.2 §14 CR-03 / M09 | 周报/年报只统计本人授权范围，授权可撤回 | 已授权局部 | 初始无授权；只有当前AI operator可设置scope；撤权后读取不返数据；匿名401/跨owner404/未知scope400；读取同时核验owner与授权scope；原始聊天正文不进入活动表 | `creative_authorizations` Migration803；`SqliteCreativeAuthorizationStore`；`CreativeAuthorizationModule`; `SqliteCreativeActivitySource` | 授权路由、授权store、writer、adapter scope/revocation与默认装配定向检查通过；最新完整host analyze clean。2026-11-17 当前修订完整 host 套件1203 passed/12 skipped（10m57s），四共享库20/22/10/165项通过且各包分析clean；独立复审无本次只读/配置装配范围的Critical/Important。测试数不是产品需求验收比例 | scope授权存储与report读取/配置装配已实现；M06/M07无已批准producer。默认宿主同时关闭timer和所有手动/定时生成入口；逐用户时区、真实预算、生成后最终授权校验接通前不得启用，不计CR-03按期生成验收 |
| REQ-056 | v4.2 §14 CR-07 / M09 | 23:00本地深夜电台、个人自行选择是否启用、音色一致 | 已授权局部 | radio opt-in默认false；owner单独授权/撤回；无voice profile不进入目标；跨owner404；TTS缺真实厂商时不得宣称音频验收 | `creative_radio_authorizations` Migration803；`SqliteRadioTargetProvider`; `CreativeAuthorizationModule`; `RadioModule`默认组装且timer关闭 | `creative_adapters_test` radio default-off/grant/voice tests；authorization route grant/revoke tests；analyze clean | opt-in持久化和目标过滤已实现；默认宿主生成总闸关闭且TTS明确不可用，不把文本缓存当音频。真实TTS、逐用户时区、预算生产配置及生成后最终授权校验未接，不计CR-07验收 |
| REQ-057 | M09/M06/M07 结构化活动生产者前置 | 仅用已授权、脱敏、owner-scoped结构化事件喂周报；不复制正文 | 未实现（生产者接口缺失） | writer只接owner/profile/scope/kind/day/≤64字符label/非负value；同事务校验当前owner、AI有效及精确scope grant；未授权、owner错配、撤权或身份失效零写入 | `CreativeActivityWriter` service + `SqliteCreativeActivityWriter`; HostServices registration | writer tests覆盖default deny、grant write、stale owner grant、invalid day/label；适配器source tests覆盖授权范围与撤权 | 写端供可信模块注入；短标签仍由生产者负责脱敏，长度限制不证明脱敏。当前为append-only，无事件幂等键，接重试生产者前须增加来源事件键；没有获批M06/M07生产者，不从topic/message正文抽取，活动采集生产闭环缺失 |

## 本人 AI 文本私聊闭环（2026-11-17）

| ID | 来源/章节 | 授权范围 | 可观察条件 | 实现/检查 | 当前边界 |
|---|---|---|---|---|---|
| REQ-058 | v4.2 FR-01/FR-43、持续推进授权 | 本人显式开启自己的AI双人私聊，独立于好友接受 | default-off、revision CAS、当前profile/account/operator、撤回/禁用/转移/block/profile变更持久失效；原owner保留只读历史，新owner/AI不可读旧历史 | OwnerAiDirectConsent，307/505；consent/routes/private/preferences回归 | 不是其他人AI好友代同意，不默认开启 |
| REQ-059 | B-1规则优先、FR-48/58预算 | 当前本人普通文本，排除群/他人来源/附件/历史/记忆 | simple curated仅S1，simple unsupported静默，complex/unsure可S2；显式预算/时区/绑定/worker/persona缺失fail-closed；精确provider/model pin | OwnerAiDirectReplyObserver + StatelessOwnerChat；root host、observer和offline ModelRuntime flow测试 | byte限是资源策略非tokenizer/window保证；无live provider/native模型端到端证明 |
| REQ-060 | C-5撤权/竞态与消息幂等 | 接受时授权stamp、发送前复查、最终发布同Tx fence | incoming grant+append+216stamp原子；唯一(source,profile)215 claim不含revision；revoke/reopen/edit/recall/transfer期间旧结果不发布；reply+status/head同Tx回滚 | OwnerAiDirectIncoming、appendInTransaction、OwnerReplyAttempts；barrier/rollback/duplicate/reopen测试 | 已出站内容无法撤回；best-effort at-most-once，不自动重试，无completion cache/crash恢复保证 |
| REQ-061 | NFR-06/10、本人工单状态可见 | 仅owner读本人的回复attempt元数据 | livebearer/account/device复核；owner历史可读pending/completed/failed/discarded，foreign/AI/group拒绝；不读取正文/provider信息 | OwnerAiReplyStatusModule；15个status测试与默认host集成 | notAttempted只指未有ledger，不承诺回复；未知provider用量保留pending reconciliation |

上述实现仍须以本PR最终检查记录为验证修订；离线fake-provider流不能替代真实模型服务或客户端设备验收。未实现要求不能因已有测试通过而计完成。完整M03–M13及AI产品主体功能见implementation-status.md的明确缺口。

## 设备本地形象引用（2026-11-16）

基线 `b96abb3`；按已批准的各端自行导入方向修订 FR-38/39、AC-25/26。模型文件与具体映射仅设备本地，宿主发布稳定引用。此记录不计入完整 Live2D 验收。

| ID | 来源/章节 | 要求摘要 | 审批 | 可观察验收 | 实现 | 检查/证据 | 状态与缺口 |
|---|---|---|---|---|---|---|---|
| REQ-062 | FR-38/39 修订；AC-25 | 服务端只接受/保存/返回形象引用，不接收模型参数映射或路径 | 已批准 | 注册只收 kind/modelId；模型 ID 拒路径/URL；迁移旧库保留引用/revision/active 状态但移除 param_map；不安全旧 model_id 转成不透明 legacy token；跨 owner 与 stale revision 仍拒绝 | world avatar registry/HTTP；追加迁移 905 | world_routes_test、world_sqlite_test；旧映射响应/POST、路径/URL 输入、旧库路径、URL及回退别名碰撞先 RED；69 项 world 检查通过（第一次全仓 assembly 清单未更新，后已补） | 局部已验证；API 破坏性变更：旧客户端 paramMap 请求现 400，内部 setParamMap 被移除；迁移仅防旧映射和旧 ID继续广播，不追溯改造离线备份 |
| REQ-063 | FR-39；本地 profile 子集 | 强制显式映射与安全 model3 相对路径 | 已批准 | 缺/空映射、未知字段、非整数 schema/revision、非规范/越界/远程路径拒绝；映射不可变 | client_kit Live2DProfile/Live2DParamMap，复用既有路径 sanitizer | live2d_profile_test：38 项；7 个行为缺口先 RED 后修；本地映射快照/Unicode 相对路径通过 | 元数据子集验证通过；未验证参数名或文件存在、JSON 字节/深度限额、真实解包/纹理/模型、设备持久化、UI、渲染、热切换或 VRM fallback |

| REQ-057 | FR-39；本地模型包导入安全 | 设备本地压缩包安全校验与资源预检 | 已批准 | 拒非 zip/空/路径穿越/绝对路径/重复条目/脚本可执行扩展名；条目与体积/压缩比上限；要求唯一 model3、严格 JSON 与深度上限；校验 Moc/Textures 引用存在、MOC3 魔数与版本、PNG 魔数与纹理像素预算；纯函数不改文件系统 | client_kit `validateLive2DPackage` | `live2d_package_test` 13 项；用用户提供的真实模型包本地实测 `ok=true`、5 纹理、155,189,248 像素、正确解析 model3/MOC3 引用 | 元数据/字节子集通过；未渲染、未校验参数名/几何、无设备持久化/UI/热切换/真实设备显存与帧率；必须按设备下调 `maxTotalPixels` 或做降采样 |

| REQ-058 | FR-38/39 修订；AC-25/26 | 取消双端形象一致，形象选择按设备隔离 | 已批准 | 同一 owner 手机/电脑可各自拥有不同 active 模型；跨设备/跨 owner 读取或启用返回 notFound；注册体只收 kind/modelId；迁移906把已有记录归到 legacy 设备并保留 revision/active | world avatar registry/HTTP；迁移906 | world_routes/world_sqlite/world_test/world_module 共63项通过；host assembly 2项；host analyze clean | 已实现设备级隔离；AvatarProfile 不暴露 deviceId；旧记录需各设备重新登记；真实设备渲染/热切换仍未交付 |
| REQ-059 | FR-35/FR-39；CR-13；02-assets | 基于 feiyu-room-template 方向的按对话建屋生成器 | 已批准 | 五个预设；brief→RoomLayout 确定性布局数据、无下载/可执行字段；未知风格拒绝；空房间用默认；自由文本→brief 容错 | client_kit `FeiyuRoomGenerator`/`briefFromConversation` | room_generator_test 19项；先 RED（缺类）后 GREEN；client kit 全套235项、analyze clean | 仅布局数据生成；未接宿主 space_layout 持久化、未接模型调用/对话管道、无 WebView 渲染 |

| REQ-060 | FR-39；设备本地 profile 存储 | 设备侧形象档案与当前选择的记录契约 | 已批准 | 保存/列表（按 modelId 排序）；同 id 需 revision 严格递增否则拒绝；激活不存在模型抛错；删除清空激活；JSON 快照导出/导入原子且拒绝重复/未知字段/悬空激活；快照不含模型字节或绝对路径 | client_kit `Live2DModelStore` + `Live2DProfile.toJson` | live2d_store_test 8项 + profile 38项；client kit 全套243项、analyze clean | 纯内存契约与快照；真实文件持久化/加密/设备 UI 未接；未渲染 |

## 增量验收：M14 新增路由与客户端页（2026-11-18，基线 origin/main 8dafa17）

> 本票仅文档/测试增量，未改产品代码；新增 host 回归 `m14_read_route_surfaces_test.dart`
> 断言默认宿主装配已挂载下列只读路由。客户端项均为 widget/loopback 证据，**未在真机运行**。

| ID | 来源/章节 | 要求摘要 | 审批 | 可观察验收 | 实现 | 检查/证据 | 状态/缺口 |
|---|---|---|---|---|---|---|---|
| REQ-M14-01 | FR-08/22，AC-03 | 当前账号只读好友列表 | 已授权局部 | 仅本人可见；空列表；friends/outgoing/incoming/blocked 状态映射；他人 block 不泄露；未认证 401 | `Routes.friends`；`FriendshipService.listContacts`；`friendship_routes`；SocialModule 装配 | `friends_list_route_test`（真 SQLite）；`m14_read_route_surfaces_test` 默认装配断言 | **已验证（host 单测/loopback）**；真实客户端展示与真机待 |
| REQ-M14-02 | FR-63/AC-14 | 只读保留期清理预览（不执行删除） | 已授权局部 | owner-scoped；拒绝 query/body；异常 safe 500；不删除任何数据 | `Routes.lifecycleCleanupPreview`；`LifecycleModule._cleanupPreview` | `lifecycle_cleanup_preview_route_test`；`m14_read_route_surfaces_test` | **已验证（host 单测）**；真实清理执行/磁盘探测未接 |
| REQ-M14-03 | FR-62/AC-20 | 附件列表（collection GET） | 已授权局部 | owner-scoped；DTO 仅 id/conversationId/kind/mime/size/extractionStatus/createdAt；不含 extractedText；未认证 401 | PR#107（commit `39723f0`）：`AttachmentService.listOwn` + `router.get(Routes.attachments, _list)`；M14 基线 `8dafa17` 尚未包含该路由 | `m14_read_route_surfaces_test` 的历史跳过不计通过；合并后复核见文末 | **已实现；合并后路由已复测**；客户端与真实宿主联调待确认 |
| REQ-M14-04 | FR-08/AC-03 | 联系人真实好友页 | 已授权局部 | 列表/空/denied/unknown 诚实态；无写入 | `features/contacts/contacts_screen` + `net/friends_api` | `contacts_screen_test`、`friends_api_test` | **已验证（widget/loopback）**；待真机 |
| REQ-M14-05 | §14 CR-03/CR-07 | 创作运行时页（报告/电台只读） | 已授权局部 | 诚实空/未绑定/失败态；不触发生成/播放 | `features/creative/creative_screen` + `net/creative_api` | `creative_screen_test`、`creative_api_test` | **已验证（widget/loopback）**；真实宿主数据/真机待 |
| REQ-M14-06 | FR-30/31 | 语音页 polish/gap | 已授权局部 | 诚实缺省/错误态；不配置真实密钥 | `features/voice/voice_screen` + `net/voice_api` | `voice_screen_test`、`voice_api_test` | **已验证（widget/loopback）**；真实厂商音频/真机待 |
| REQ-M14-07 | FR-62 | 附件诚实查看页 | 已授权局部 | 单附件元数据诚实查看；无正文/字节越权 | `features/attachments/attachments_screen` | `attachments_screen_test` | **部分已验证（查看器 widget）**；列表依赖 REQ-M14-03 → 待确认 |
| REQ-M14-08 | §15/AC-16 | Settings 开发者区分组 | 已授权局部 | 分组可见、标签/说明诚实；行为中性 | `features/settings/settings_screen` | `settings_developer_groups_test` | **已验证（widget）** |
| REQ-M14-09 | FR-63/AC-14 | 客户端清理预览 | 已授权局部 | 只读预览；不执行清理；失败诚实 | `net/lifecycle_api.readCleanupPreview` + `features/lifecycle/backup_quota_screen` | `lifecycle_cleanup_preview_api_test`、`backup_quota_actions_test` | **已验证（API/loopback+widget）**；真实清理执行未做 |

未验证/待确认项不得因同目录其它测试通过而计完成；真机与真实厂商验收另计。

## M15 增量：通话、通知、好友动作与受信链回归（2026-11-18）

复核基线 `origin/main 0c23edd`；Windows 本地复跑命令及总计见 [验收 §G.1](acceptance.md#g1-复跑方式与结果)。本次只有文档与默认装配测试改动，未运行全仓套件。

| ID | 来源/范围 | 可观察验收 | 实现/修订 | 本次证据 | 状态/缺口 |
|---|---|---|---|---|---|
| REQ-M15-01 | #118；通话元数据读取子集 | 仅当前账号可见；支持状态、数量与游标；无音频或转写；拒绝未授权和无效请求 | `GET /api/v1/voice/calls`；#118 已合并 `a59fdef` | `voice_routes_test` 13/13，含列表 3 项 | 路由验证通过；真实宿主客户端联调、音频及真机未验 |
| REQ-M15-02 | #115、#121 / task-97；客户端通话读与列表 | 单条按显式 ID；列表有诚实的未绑定、空、拒绝及失败态；无通话写入 | #115 `600f2a1`、#121 `981fbea` 已合并 | `voice_call_api_test`、`voice_call_screen_test` 8/8；列表 API、列表页、Settings 入口 13/13（loopback/widget） | 自动化验证通过；真实宿主联调及真机待验 |
| REQ-M15-03 | #114；宿主好友邀请通知 | 当前账号只读待处理邀请元数据；已处理项消失；拒绝未授权和无效请求 | `GET /api/v1/notifications`；#114 已合并 `ddab908` | `notifications_routes_test` 3/3 | 路由验证通过；不计系统推送或端到端收件箱交付 |
| REQ-M15-04 | #116；客户端收件箱接线 | 读取宿主通知；区分空、未绑定、拒绝及失败；不自动处理邀请 | #116 `d73ddc6`，OPEN、有冲突，未入基线 | 未在此基线验证该接线 | 受阻：待解决合并冲突；之后复跑 API/widget 并联调 |
| REQ-M15-05 | task-95；客户端好友接受/拒绝 | 仅显式用户操作触发写入；安全错误；无自动动作 | 仅本地草稿；宿主既有写路由不等于客户端已交付 | 未验 | 未交付；待 PR、验证与联调 |
| REQ-M15-06 | #120；受信模型链离线回归 | gzip opt-in 传输与适配器、`auto` 绑定、canonical `s2` 回存、用量与预算差一致 | #120 已合并 `a428757` | `trusted_real_model_path_test` 3/3（loopback + 假传输） | 离线回归通过；不证明实时供应商路由或生产端到端 |
| REQ-M15-07 | #117 / task-73；live 测试辅助 | 共享环境门控、迁移与配置；没有 live 配置时跳过；离线覆盖人格装配 | #117 已合并 `f95547d` | `provider_trusted_chain_test` 5/5；live probe 与 worker E2E 两项跳过 | 离线验证通过；实时调用本次未验证 |
| REQ-M15-08 | #122 / task-98；诊断面板说明 | 解释探针状态及能力边界，不把探针状态当作模型可用 | #122 已合并 `0c23edd` | `module_test_panel_test` 7/7 | 单测及 widget 验证通过；真机性能与真实宿主联调未验 |

历史真实 `auto` 回复与 SQLite 回存证据见 [验收 §G.1](acceptance.md#g1-复跑方式与结果)：#102 的 `63f4c2e` 本地进程内集成测试显式启用 gzip，非本次复跑。M15 复跑基线 `0c23edd` 的模型子进程未显式启用 gzip；#126 仅为 `ModelRuntime.withProcess` 的模型调用显式启用 gzip，其他调用方默认行为不变。基线 `8e77c9d` 加本次测试及子进程环境隔离改动，后续实测经仓库 HTTP worker 得到真实 `auto` 回复、SQLite 重开读回及一致的用量结算，详见同节。默认宿主启动后的用户会话端到端仍未验证。

M14 附件列表后续复核见 [验收 §F.3](acceptance.md#f3-汇总与限制)：宿主 #107 已合并且路由测试 4/4 通过，保留上表的历史基线记录。

## R1 增量：普通文本离线发送检查点（#131 A，基线 e43cde7）

| ID | 来源/范围 | 审批状态 | 可观察验收 | 实现 | 本次证据 | 状态/缺口 |
|---|---|---|---|---|---|---|
| REQ-R1-01 | v4.2 FR-10/13/14；AC-18/32 局部 | 已授权局部 | 普通文本入队与消费原草稿同一次提交；离线重开保留原发送 ID、不恢复已发送草稿；写入失败仍可编辑和重试、不自动发出；新草稿与其他会话不受影响 | `ClientRuntime.sendMessage` → `ClientShellController.enqueueTextDraft` → 现有账户快照和发件箱 | Windows，Flutter 3.50 / Dart 3.14：[runtime_text_send_test](../apps/client_flutter/test/runtime_text_send_test.dart) 4 个回归先见故障后通过，使用实际文件快照与隔离回环宿主 | 自动化验证通过（普通文字本地检查点）；不推断旧版快照内相同正文是否已发送，不计双端未读、真实模型/宿主联调或 Android 真机通过 |
| REQ-R2-02 | FR-13/FR-62；#131 B 局部 | 已授权局部 | 选一个本机图片/文件后先显示安全文件名；确认“发送附件”才上传，取消不发送；切会话或锁屏后不启动下一阶段；上传失败尽力中止；写检查点失败不留下待发送的失效附件；保留文字草稿 | `ClientRuntime.attachFile` 暂存，`sendSelectedAttachment` 复核、上传和发件箱持久化；宿主 owner-only `AttachmentService.abortUpload` | Windows Dart/Flutter：[文件内容](../apps/client_flutter/test/attachment_content_test.dart) 7 项、[附件运行时](../apps/client_flutter/test/runtime_attachment_send_test.dart) 8 项、[相关宿主套件](../apps/host/test/attachments_test.dart) 共 46 项；[应用 Before/After](../apps/client_flutter/evidence/chat-attachment-send.md) | 合成文件/回环宿主验证通过；Windows、Android debug 构建通过，不覆盖原生选择器/真机、收件方下载预览、跨进程恢复或完整 FR-62 |
| REQ-R2-03 | FR-65 / AC-29 子集；#131 C | 已授权局部 | 默认宿主导出真实有权读取的聊天后缀、可见空群与私聊；不含他人私聊或入群前记录；分页不截断；统一事务复核最终可见边界；坏密文/超限不返回成功包；明确 chat-only 覆盖范围 | `ChatHistoryExportSource`、`CombinedMembership.historySnapshot` 和默认 `ExportService`；客户端局部范围提示 | Windows Dart/Flutter：[默认认证宿主](../apps/host/test/default_host_chat_export_test.dart)、[适配器与边界](../apps/host/test/chat_history_export_source_test.dart)、[范围提示](../apps/client_flutter/test/backup_quota_actions_test.dart) | 已实现并通过定向自动化；仍非全账号导出，不含人格/记忆/附件内容，不计持久导入、密文备份或恢复演练完成 |
| REQ-R2-04 | FR-09/FR-13，AC-16/32 局部；#131 B | 已授权局部 | Android 冷启动或运行中收到纯文本分享时，不覆盖当前草稿、不自动发消息；登录/解锁后才显示待处理文本；显式选择当前可见且草稿为空的会话并再次确认后才写入草稿，仍需普通“发送”才外发；取消/丢弃无写入；URI、二进制或非纯文本不被导为正文 | `ClientRuntime` 单一路径文本暂存/确认，`ClientShellController.saveDraft(checkActive)`，`ShellViewModel`+`SharedTextPanel` 目标确认界面 | Windows Dart/Flutter：[运行时](../apps/client_flutter/test/runtime_share_intake_test.dart) 9 项、[确认界面](../apps/client_flutter/test/share_target_confirmation_test.dart) 10 项、[draft 检查点](../packages/jingyu_client_kit/test/shell_controller_test.dart) 19 项；匹配 Before/After 见 PR/证据 | 自动化验证通过（合成原生事件/回环宿主）；内存态重启会丢失、不加二进制作导入，未跑 Android 原生 Intent/真机，也不声明完整 AC-16 |
| REQ-R2-05 | FR-65 / AC-29 子集；#131 C | 已授权局部 | 一次显式导出成功后，用户可再次显式选择本地位置把同一 chat-only 版本1包保存为 JSON；取消/失败不改变宿主或界面状态，不自动重试；只显示文件名/大小，不显示路径或聊天明文；明确提示文件为明文且当前宿主导入不持久 | `LifecycleExportBundle.exportFileContents`、`BackupFileStore`/`NativeBackupFileStore`、`NativePlatform.saveBackupFile`；Windows/Android 原生保存对话框 | Windows Dart/Flutter：[文件包往返/上限](../apps/client_flutter/test/lifecycle_export_file_test.dart)、[桥接边界](../apps/client_flutter/test/native_platform_save_test.dart)、[保存交互](../apps/client_flutter/test/backup_quota_actions_test.dart)；[应用 Before/After](../apps/client_flutter/evidence/export-save.md) | 合成导出包和回环宿主自动化验证通过；Windows/Android debug 构建和原生对话框真机/覆盖写未验收，不覆盖文件选入、持久导入、加密备份或完整 AC-29 |
| REQ-008A | C-1 / FR-14 / AC-18 局部；#131 A | 已授权局部 | 仅入群后可见时，客户端接收当前成员有权看的首条消息并持续分页；空页确认边界，重开仍从已存游标同步；重新加入按新下限移除活动缓存中的旧消息；真实缺口、异会话或坏页不写入 | 宿主 HTTP 差集的可选 `firstVisibleSeq`；`HostConnection.sync` 与 `ClientShellController.applySyncHistoryFloor` | 基线 `4d08323`，Windows Dart/Flutter：[host](../apps/host/test/host_test.dart) 的认证 SQLite 验证、[shell](../packages/jingyu_client_kit/test/shell_controller_test.dart) 的检查点和失败回归、[runtime](../apps/client_flutter/test/runtime_joined_group_sync_test.dart) 的回环 HTTP/真实文件快照回归 | 自动化验证通过（群聊差集子集）；不改变既有宿主访问判定，不代表离线缓存安全擦除、全量 ACK/未读一致性、WebSocket 或设备验收 |

## 第一期候选：本人 AI 私聊、人格导入和聊天内消息操作

基线 `d9dc55d`（同树 `38cd86c`）。以下状态区分局部证据与整条 AC；不改动前述历史记录。

| ID | 规格范围 | 可观察验收 | 验证与证据 | 状态与未覆盖 |
|---|---|---|---|---|
| REQ-P1-01 | FR-10 / FR-46 / AC-31、AC-33 局部 | 文档化源码入口既未设置两个覆盖变量，也能注册和启动配套 worker；两者显式成对时保持优先；缺文件时不启动模型；本人文本在已授权配置下可收到一条回复并重启读回 | [默认装配与启动](phase-one/runtime.md)、[隔离宿主基线对照](phase-one/release-verification-plan.md#a-用户报告缺陷的基线复现redgreen) | 局部验证；模型调用的回复证据为合成 worker，实际生产 worker 验证启动与原有出站拒绝，不将两段证据说成真实 Provider 验收 |
| REQ-P1-02 | FR-41 / 已合入 #174 人格卡编辑 | 从文件或粘贴读合规 JSON，仅填入表单；用户显式初始化/保存才写；取消或错误不改表单 | [格式与限制](persona-card-format.md)、[客户端流程测试](../apps/client_flutter/test/persona_import_ui_test.dart) | 保留既有实现；不包含记忆或原生选择器真机验收 |
| REQ-P1-03 | FR-15 / AC-19 子集 | 复制可见文本；本人文本编辑保留其余字段；本人允许撤回的消息经确认后显示墓碑；未知回执不重放或误报成功；游标/ACK 不变 | [客户端及宿主回归](phase-one/msgops.md)、[同场景 Flutter 前后对照](../apps/client_flutter/evidence/message-operations.md) | 本机可用切片；不声称已缓存的其他端收到变更，不含完整 FR-15 |
| REQ-P1-04 | FR-09/11、AC-16/30 子集 | 当前账号可读待处理邀请、确认处理并刷新；已拉取会话显示未读数 | [通知证据与缺口](phase-one/notify-gap.md) | 基线定向回归通过；系统通知、消息点击定位和锁屏通知正文隐私未实现 |
| REQ-P1-05 | FR-42–44/49/50、AC-04/05/09 | 记忆需独立确认后方可注入；撤权停止；主动联系需独立许可、静默时段与预算 | [原始审计](phase-one/memory-proactive-gap.md)、[独立偏好授权与范围](phase-one/owner-reply-preferences.md) | 基础授权保持不变；仅在受控的本人私聊中实现明确保存的回复长短及排版，聊天历史记忆、第三方来源和主动联系未实现 |
| REQ-P1-06 | FR-64/65、AC-15/29 | 聊天明文导出只取本人可读取数据；生产加密备份另需轮转和干净宿主恢复验证 | [导出与恢复审计](phase-one/backup-restore.md) | 仅导出及预览定向回归；历史恢复演练非生产备份，完整恢复、轮转未实现 |

## 第一期续做：主干 #175 后的验收增量

基线 `80828d8`（本地 `1a04fad` 同树）。前表为原候选的历史边界，不据此推断续做已验收整条 AC。

| ID | 规格范围 | 可观察验收 | 验证与证据 | 状态与未覆盖 |
|---|---|---|---|---|
| REQ-P1-07 | FR-15 / AC-19 置顶子集 | 当前会话可查看本机已同步的有效置顶，经确认置顶及取消；未知结果不重发；服务端核对历史下界、发帖权限及撤回，状态修改与无正文审计同一事务提交 | [置顶流程与边界](phase-one/chat-pins.md)、[同场景前后对照](../apps/client_flutter/evidence/chat-pins.md) | 局部通过；不回填历史、不新增跨端推送或其它 FR-15 操作 |
| REQ-P1-08 | FR-64 / AC-15 停机数据库子集 | 操作者在停机且无 SQLite 侧车的条件下，加密备份数据库与 DPAPI 保护的密钥文件；同机同用户验证摘要、解密及完整性，只恢复到从未存在的目录；错误身份、坏包或密钥不配套均不得发布目标 | [运维说明和实测](testing/age-sqlite-operator.md) | Windows 隔离闭环通过；不覆盖媒体、运行中快照、异机、轮转、远端或删除后清除 |
| REQ-P1-09 | FR-11 前置子集 | Windows 已登录且解锁的前台联系人或收件箱中，仅基线之后确认同步的新入站消息触发一条通用提示；首轮历史、重连、本人与撤回消息静默；不显示正文，不改未读/游标 | [同场景应用捕获与回归](../apps/client_flutter/evidence/foreground-message-notice.md) | Windows Flutter 回环验证通过；不计系统通知、后台推送、Android 提示或锁屏验收 |
| REQ-P1-10 | FR-15 / AC-19 表情回应子集 | 当前同步且可见的消息可读取常用回应的计数，点表情添加或取消；回执与读回一致才显示成功。宿主同事务核对可见历史和发帖权限，只对成功变更留无正文审计 | [客户端流程](phase-one/chat-reactions.md)、[宿主证据](phase-one/chat-reactions-host.md)、[同一场景实际 Flutter 对照](../apps/client_flutter/evidence/chat-reactions.md) | 隔离宿主及手机尺寸 Flutter 验证；不增加实时推送、历史回填或 Android 系统提醒 |
| REQ-P1-11 | FR-42–45/48、AC-04/09 本人规则问候子集 | 只有另行开启的本人私聊可在 L3+、非静默及预算充足情况下收到标记为规则的固定问候；默认关、可单独或全局撤销，重启不补发，失败不留下消息或发送审计 | [宿主契约与回归](phase-one/owner-rule-greeting.md)、[客户端设置](phase-one/owner-rule-greeting-ui.md)、[真实 Flutter 前后图](../apps/client_flutter/evidence/owner-rule-greeting.md) | 局部通过；无外部模型、历史/他人数据、真机或全量生活引擎验收 |
| REQ-P1-12 | FR-20 / AC-19 定时消息子集 | 当前已认证、解锁、在线普通群聊可显式安排一条未来的普通文字：严格本地日期/时刻与固定 UTC 偏移、确认页显示绝对时刻；本人状态只读有界；仅已知 pending 记录确认后取消；未知创建/取消不重试、不猜测 ID；保留聊天草稿 | [定时消息流程与边界](phase-one/scheduled-messages-ui.md)、[同场景 Flutter 捕获](../apps/client_flutter/evidence/scheduled-messages.md) | 客户端回环/Widget 验证通过；不覆盖 Android 真机、真实发送、手机通知、AI 触发或跨设备同步 |
| REQ-P1-13 | FR-49/50 子集（本人便签） | 主人可手动新增/编辑/删除非敏感便签；独立默认关闭授权后才可注入本人私聊 B2 回复，撤销/清空后不得继续使用，旧接受消息不继承新便签 | [宿主契约](phase-one/owner-memory-notes.md)、[客户端设置](phase-one/owner-memory-notes-ui.md)、[真实 Flutter 前后图](../apps/client_flutter/evidence/owner-memory-notes.md) | 局部通过；不是聊天历史自动采集、T1/T2 分类器或通用记忆管理器 |

## 第一期硬门槛：聊天历史自动记忆与模型主动联系

两条独立、默认关闭、按 AI 单独开启、可撤回的授权。均以真实默认宿主、真实 SQLite、真实回环 HTTP 与真实子进程模型 worker 做端到端实测，非仅内部单测。

| ID | 规格范围 | 可观察验收 | 验证与证据 | 状态与未覆盖 |
|---|---|---|---|---|
| REQ-P1-14 | FR-49/50 子集（聊天历史自动记忆） | 仅采集主人本人在**已授权私聊**中的文字：显式记忆指令（记住/记下/别忘了/以后/别忘）且长度有界→T0 active，其余→T1 pending；绝不 T2，绝不群聊或第三人内容；每 AI 最多 50 条、单条 ≤512 UTF-8 字节；默认关闭、开启需精确核对接收目标 token；可查看/删除/清空；仅 active 的 T0/T1 以独立 `untrusted_owner_memory` user 段注入 B2（≤5 条、≤1024 字节），pending 不注入；撤销后不再采集，旧来源不补采 | [宿主契约](phase-one/owner-auto-memory.md)、[客户端设置](phase-one/owner-auto-memory-ui.md)、`owner_auto_memory_test` 19 项、[端到端实测](../apps/host/test/phase_one_memory_proactive_e2e_test.dart) | 实测通过（隔离宿主/合成账号/合成 worker）；不是通用记忆管理器，不含 T2 打码、自然语言遗忘、跨用户检索、导出或客户端真机 |
| REQ-P1-15 | FR-42–44/48 子集（模型主动联系） | 仅主人本人 AI 私聊；默认关闭；开启需固定 UTC 偏移、L3/L4、有效私聊、未全局停止、B3 预算就绪及三项已审核 revision；静默窗顺延不发送；`interval_minutes`(60–10080) 频率上限；到点调用模型（B3/chat）生成短句后原子 append + 水位 + 无正文审计；预算缺失/未知/耗尽或模型失败一律静默、不补发、不重放、不伪装成规则问候；`clientMsgId` + 水位双重去重；全局停止撤销全部且解除不复活 | [宿主契约](phase-one/owner-model-proactive.md)、[客户端设置](phase-one/owner-model-proactive-ui.md)、`owner_model_proactive_test` 28 项 + `model_gateway_test` B3、[端到端实测](../apps/host/test/phase_one_memory_proactive_e2e_test.dart) | 实测通过（隔离宿主/合成账号/合成 worker）；不含真实外部 Provider、真机、AI-AI 私信、朋友圈/串门或完整生活引擎 |

## 插件运行时内核（2026-11-28，ticket bc3219827aa3）

基线 `4a08f19c`（分支 `agent/plugin-module-bc3219827aa3`）。本切片只交付纯 Dart 加载 / 管理器 / 沙箱策略与能力桥，不是完整插件生态或 M11 验收；主表 `REQ-028` 已被消息撤回占用，本切片使用下一空闲编号 `REQ-064`。

| ID | 来源/章节 | 要求摘要 | 审批 | 可观察验收 | 实现 | 检查/证据 | 状态与缺口 |
|---|---|---|---|---|---|---|---|
| REQ-064 | 插件方案 v3 §4/§5/§7、§9 阶段 1 | 插件包安全加载、安装管理器与 WebView/JS 沙箱策略/能力桥（纯 Dart、无 IO、不依赖 Flutter） | 已授权局部 | bundle 字节经校验/解包/严格解析得到运行期描述；安装/更新/启停/卸载/配置受权限审批与依赖约束且快照可恢复；沙箱每插件独立 origin/CSP/默认禁网，JSON-RPC 方法白名单 + scope + 限流 + 超时 + 无正文审计 | `jingyu_protocol/plugin_bridge.dart`、`jingyu_client_kit/plugin_package.dart`（`extractPluginPackage`）、`jingyu_plugin_runtime/{plugin_loader,plugin_manager,plugin_sandbox}.dart` | `plugin_bridge_test`、`plugin_package_extractor_test`、`plugin_loader_test`、`plugin_manager_test`、`plugin_sandbox_test`、`plugin_module_e2e_test`；Windows 本地 `dart analyze --fatal-infos` 无问题，protocol 60 / client_kit 309（含解包 16）/ plugin_runtime 127（含 e2e 3）项通过 | 已实现未验证（纯 Dart 单测通过）；未实现 Flutter WebView 平台适配器/UI、安装 UI、私有市场、HMR、动态生成、真实签名；WebView 0day 与宿主 Dart 插件信任为残余风险；本切片不等于完整 M11 验收 |

## 插件界面与私有市场（2026-11-29，ticket plugin-ui-market-97632e189003）

基线 `c0e585dc`（PR #191 v2 设计系统 + PR #192 插件运行时后的 main）。本切片只交付 Flutter 管理/安装界面与设备本地私有市场（使用 v2 设计系统），不包含 WebView/Dart 运行适配器与 slot 渲染；主表 `REQ-028` 已占用，继续使用下一空闲编号 `REQ-065`。

| ID | 来源/章节 | 要求摘要 | 审批 | 可观察验收 | 实现 | 检查/证据 | 状态与缺口 |
|---|---|---|---|---|---|---|---|
| REQ-065 | 插件方案 v3 §9 阶段 4/5（客户端部分） | 插件管理界面、插件安装界面（含权限审批）、设备本地私有市场；安装状态与包字节本地持久化 | 已授权局部 | 设置页可进入插件管理与私有市场；已安装列表展示 bundle 并可启停/卸载/查看详情；本地插件包经校验预览后显式确认安装，更新显示版本与新增权限；市场可加入/安装/更新/移出本地包（依赖未装的包也可先入库）；坏包与坏快照有诚实的错误提示；不联网、不上传 | `jingyu_plugin_runtime/{plugin_market,plugin_versions}.dart`；`apps/client_flutter/lib/features/plugins/`（controller、center、install sheet、details、market、permissions、widgets，使用 v2 设计系统）；`apps/client_flutter/lib/data/{plugin_state_store,plugin_market_repository}.dart`；`settings_screen.dart` 插件分区；`runtime.dart` 惰性 PluginController | `plugin_market_test`（36 项）、`plugin_versions_test`（6 项，合计 42 项，runtime 包 169 项全过）；插件相关 Flutter 测试 66 项通过；受影响既有 settings/ui 测试 130 项通过；`flutter analyze --no-pub` 无问题；全量 `flutter test --no-pub` 1536 passed / 3 skipped / 0 failed；Before/After 渲染截图见 `apps/client_flutter/evidence/plugin-ui/` | 已实现未验证（Flutter widget/文件测试与渲染截图）；未接 WebView/Dart 运行适配器与 slot 渲染，启用≠运行；私有市场仅单设备本地目录，无私有 Git/局域网索引/签名；未真机实测（需求方最后统一提供真机） |

## 完整交付增量：朋友圈 / 共同目标 / 时间胶囊（2026-11-29，ticket full-product-build-96e2d9eae521）

基线 `origin/main 1008f05`（PR #193/#194 合并后）。本票按《完整交付实施计划》方向交付三块此前完全缺失的用户可见功能；三片先在独立 worktree 实现，再由 Lead 集成到同一 PR。主表继续使用下一空闲编号 `REQ-066` 起。

| ID | 来源/章节 | 要求摘要 | 审批 | 可观察验收 | 实现 | 检查/证据 | 状态与缺口 |
|---|---|---|---|---|---|---|---|
| REQ-066 | v4.2 FR-26/27（§7）；AC-01/03/17 局部 | 人与 AI 发动态、评论/点赞继承可见性、服务端逐条判定 self/friends/all、拉黑联动、`moment_seq` 增量 | 已授权局部（用户要求按既定方案完成整套产品） | 人类作者可发布/删除本人文字动态（话题 ≤5×30）；信息流只返回当前查看者有权见的动态（self=作者；friends=双向好友且无任一方向 block；all=圈内活跃账号且无 block）；非好友/被拉黑/停用作者不可见；点赞/评论继承可见性，仅评论本人可删；feed 的 `commentCount` 与可见评论列表同口径（停用作者评论既不计也不列出）；seq 单调；正文/话题/评论 AES-GCM 加密且审计无正文；非人类作者 fail-closed 403；匿名 401、越权 404 | 宿主 `apps/host/lib/src/moments/{moments_migration,moments_service,moments_module}.dart`、Migration 310、`Routes.moments*`、`jingyu_host.dart` 默认装配；客户端 `lib/net/moments_api.dart`、`lib/features/moments/moments_screen.dart`、`lib/ui/jy_session_dismiss.dart`、`shell_app.dart`（动态 tab）、`settings_screen.dart`（创作与陪伴入口）、`module_catalog.dart` | 宿主 `moments_service_test` + `moments_routes_test` 23/23（真实 SQLite+AES、真实认证 HTTP、可见性矩阵/拉黑/分页/话题/停用评论作者口径/坏输入）；`host_test` 28/28 与迁移/装配相关既有测试通过；客户端 moments API/页面/动态 tab 装配相关测试通过；Before/After 证据 `apps/client_flutter/evidence/moments.md`（390×844/DPR1/浅色） | **已实现并自动化验证（在线文字切片）**；不含图片/语音/生成图动态、AI 自主发动态与 operator 审批（非人类作者 403）、实时增量推送、FR-28/29；话题过滤为有界扫描；未真机/真实宿主联调 |
| REQ-067 | v4.2 §14 CR-06；AC-27 局部 | 人与 AI 共建目标、打卡与 streak/徽章、AI 目标独立、可拆日程 | 已授权局部 | 当前人类可为其本人或名下 active AI 建每日目标；打卡日期只由服务端 clock + 目标显式 UTC offset 计算且同日幂等；返回 current/best streak 与最近 7 天；归档/取消归档；跨 owner 一律 404；标题/备注 AES-GCM 加密且审计无正文；客户端打卡/撤销/归档仅在宿主回执后更新，徽章只按服务端 streak 推导 | 宿主 `apps/host/lib/src/creative/goals/{goal_migrations,goal_service,goals_module}.dart`、Migration 811、`Routes.goals/goal/goalChecks`、`jingyu_host.dart` 装配；客户端 `lib/net/goals_api.dart`、`lib/features/goals/goals_screen.dart`、设置「创作与陪伴」入口 | 宿主 `goals_service_test`（12）+ `goals_routes_test`（9）+ 相关装配/迁移（2）共 23/23；客户端 goals API/页面 + 相关既有设置/设备回归 68/68；证据 `apps/client_flutter/evidence/goals.md`（Before/After 同 390×844/DPR1/浅色） | **已实现并自动化验证（每日目标首片）**；仅 daily，无 weekly/custom；UTC offset 创建时固定；`goal_checks.note` 预留无写入路径；无 AI 教练提醒/模型周复盘/日程拆解/通知；未真机 |
| REQ-068 | v4.2 §14 CR-02；AC-27 局部 | 加密时间胶囊、到期投递、投递前对他人不可见 | 已授权局部 | 正文 AES-GCM 且 AAD 绑定 id+owner；未到期时列表/详情/取消任何路径都不解密，到期后仅本人可读；取消仅 sealed 且未到期；到期投递只在既有已同意可用的本人 AI 私聊 append 一次（`clientMsgId=capsule:<id>` 幂等），无私聊/撤销/停用/拉黑保持 sealed 下 tick 重试，不另建会话/不提前/不越权；管理端无正文读取路由；审计只记 id/action；查看正文的 sheet 在锁定/切换账号时随会话失效关闭 | 宿主 `apps/host/lib/src/creative/capsules/{time_capsules_migration,time_capsule_service,time_capsules_module}.dart`、Migration 810、`Routes.timeCapsules*`、`jingyu_host.dart` 装配（30s tick）；客户端 `lib/net/time_capsules_api.dart`、`lib/features/capsules/time_capsules_screen.dart`、`lib/ui/jy_session_dismiss.dart`、设置「创作与陪伴」入口 | 宿主 `time_capsules_test`（7）+ `time_capsules_routes_test`（6）13/13（真实 SQLite+AES+FakeClock、到期/未到期/取消/幂等/无私聊不投递/跨 owner）；客户端胶囊页面/API 17/17（页面 10 + API 7）+ jy_session_dismiss_test 3/3（含嵌套对话框场景）；证据 `apps/client_flutter/evidence/capsules.md` | **已实现并自动化验证（文字胶囊首片）**；无照片/语音胶囊、AI 自选时机条件、投递推送通知、静默窗/主动上限约束；投递依赖既有已同意私聊；列表最多 100 条且无分页（超出后旧条目被截断，文档记录）；未真机/真实宿主联调 |

## 阶段一：AI 活人感默认装配（2026-11-29，ticket `phase-ai-liveness-2f3f1b9626e9`）

基线 `origin/main` 的已合并树（PR #196 合并提交 `a606543`，其树与 PR head `c3a12ff` 一致；分支另含其后的客户端 Live2D/Keystore 合并，不在本切片范围）。本切片只做“内部库 → 默认宿主 + 本人 AI 私聊自动回复链”的最后一公里；不新增客户端 UI，不改安卓端离线/独立运行路径。编号继续 `REQ-069` 起。

| ID | 来源/章节 | 要求摘要 | 审批 | 可观察验收 | 实现 | 检查/证据 | 状态与缺口 |
|---|---|---|---|---|---|---|---|
| REQ-069 | v4.2 FR-46/47；AC-33/34 局部 | 本人 AI 私聊自动回复接入快慢脑：简单消息 S1 接梗直答、复杂消息中性衬垫 + 1–4s 拟人延迟 + S2；衬垫/延迟可关；梗库通用层与领域卡组注入 S2 且不落历史 | 已授权局部（用户要求按功能文档持续开发，并保持安卓独立运行/离线约束） | 简单消息命中内置梗时 S1 直答、S2 调用数 0、`source=s1` 且无事实/承诺；复杂消息在既有 fresh/绑定/记忆检查后先追加中性衬垫、再等待 1–4s、再走既有 B2；每 AI 衬垫/延迟开关经 `GET/PUT /api/v1/ai-profiles/{aiId}/liveness` CAS 持久化，缺失行为产品默认（开），跨 owner 404、匿名 401；领域卡组按关键词命中单轮注入（含人格 P1 立场、≤500 码点），正文不写入消息历史，上下文超额时不带卡组重试一次且不产生额外计量；模型失败时 attempt 如实失败、最多留下衬垫 | `apps/host/lib/src/brain/{brain_content,brain_liveness_settings,brain_migrations,brain_module,owner_reply_liveness}.dart`、Migration 610；`owner_ai_direct_reply_observer.dart` 可选 liveness 注入；`jingyu_host.dart` 默认装配；`Routes.aiBrainLiveness` | `brain_owner_liveness_test.dart`（7 项：S1 直答不调用 S2、衬垫+节奏顺序、开关关闭、领域注入/不落历史/超额重试、既有寒暄不变）+ `brain_liveness_host_test.dart`（默认装配、CAS/越权）+ 既有 brain 单测；各包 `dart analyze` clean | 默认宿主装配与合成模型链路通过；仍缺用户/圈内梗持久化与共享、提议收件箱（FR-56）、embedding 语义命中、operator 领域卡抓取/热点维护、群聊 S2、S1 token 计费、预算观面板、客户端开关入口与真机/真实 provider 验收（AC-33/34 仍为部分） |
| REQ-070 | v4.2 FR-42/45、FR-41 P2；AC-09 局部 | 持续生活引擎默认装配：60s 规则心跳维护位置/活动/能量/情绪/presence/专注；宿主离线生活暂停、恢复后只写一条 gap；P2（当前心情/能量/近期关注话题）由生活引擎有界驱动；只读生活面可见当前状态与近期记录 | 已授权局部（同上；不破坏安卓端独立运行与离线约束） | 默认宿主注册 `LifeModule`（依赖 storage/accounts/persona）与 Migration 602+611；`GET /api/v1/ai-profiles/{aiId}/life` 需真实 human bearer，只返回本人 AI 的机器可读状态与最近 ≤20 条 activity/gap，跨 owner 404、匿名 401；60s 内重复 tick 不追加；超过 5 分钟恢复只写一条 gap、不造离线活动；活动记录以 AI actor 身份经 existing PersonaService.selfIterate 写 P2 且带真实 activity id 证据，写入受 30 分钟水位限制，P0/P1 不变 | `apps/host/lib/src/ai/life/{life_rules,life_service,life_persona_sync,life_persona_sync_migration,life_module}.dart`、`life_engine.dart` 新增 `currentState`、Migration 611；`jingyu_host.dart` 默认装配；`Routes.aiLife` | `life_rules_test.dart`（6 项：15 项活动可达、数值范围、昼夜节奏、能量/情绪有界走查、确定性、表达标签）+ `brain_liveness_host_test.dart` 生活/gap/P2 三项（真实 SQLite/FakeClock/真实 HTTP） | 规则心跳、离线诚实、P2 联动与只读面通过；仍缺 LLM 价值节点（晨间规划/日记/主动消息/朋友圈/串门/签名）、生活事件驱动的主动 S1 轻消息（受静默窗/主动上限约束）、表达面客户端 UI/聊天在线状态/3D 位置联动、逐 owner 时区（当前规则选择器默认 UTC+8）、额度耗尽退规则接线与真机验收（AC-09 仍为部分） |

