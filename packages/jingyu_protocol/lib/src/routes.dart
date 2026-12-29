/// 路由常量。
///
/// 所有 HTTP 路径集中在此处，客户端与服务端都从这里取，禁止各写字符串字面量。
/// 版本前缀 `/api/v1`：破坏性变更必须抬版本，不允许原地改语义。
library;

/// HTTP/WS 路由表。
abstract final class Routes {
  /// 版本前缀。
  static const String prefix = '/api/v1';

  /// 存活探测（不需要认证）。
  static const String health = '$prefix/health';

  /// 宿主能力与版本（管理员详情）。
  static const String hostInfo = '$prefix/host';

  /// Android 部署核对用的公开协议与功能模块清单，不含管理或服务详情。
  static const String hostCompatibility = '$prefix/host/compatibility';

  /// Authenticated, write-only client diagnostics.
  static const String clientDiagnostics = '$prefix/client/diagnostics';

  /// 应用内更新：服务器上最新 Android 安装包清单（版本号、大小、SHA-256 与下载路径）。
  static const String appUpdate = '$prefix/app/update';

  /// 应用内更新：按清单返回的文件名下载安装包（二进制响应）。
  static const String appUpdateDownload =
      '$prefix/app/update/download/{fileName}';

  /// 登录（换取设备 token）。
  static const String authLogin = '$prefix/auth/login';

  /// 刷新设备 token。
  static const String authRefresh = '$prefix/auth/refresh';

  /// 当前账号的设备列表。
  static const String authDevices = '$prefix/auth/devices';

  /// 远程下线某设备：`/auth/devices/{deviceId}/revoke`。
  static const String authDeviceRevoke =
      '$prefix/auth/devices/{deviceId}/revoke';

  /// 兑换邀请码创建账号。
  static const String authInviteRedeem = '$prefix/auth/invites/redeem';

  /// Current human operator's AI accounts; no implicit friendship or profile.
  static const String ownAiAccounts = '$prefix/accounts/me/ai';

  /// A single current human operator's own AI account; logical removal only.
  static const String ownAiAccount = '$prefix/accounts/me/ai/{accountId}';

  /// Account-wide stop for local owner rule greetings, not a dispatch route.
  static const String ownerRuleGreetingStop =
      '$prefix/accounts/me/owner-rule-greetings';

  /// 管理员账号元数据与账号创建。
  static const String adminAccounts = '$prefix/admin/accounts';
  static const String adminUsage = '$prefix/admin/usage';

  /// Administrator resets a human account's password; existing sessions are revoked.
  static const String adminAccountPasswordReset =
      '$prefix/admin/accounts/{accountId}/reset-password';

  /// Administrator disables an account; the sole administrator is protected.
  static const String adminAccountDisable =
      '$prefix/admin/accounts/{accountId}/disable';

  /// Bounded administrator audit envelopes; no entry metadata or bodies.
  static const String adminAudit = '$prefix/admin/audit';

  /// 管理员邀请码管理。
  static const String adminInvites = '$prefix/admin/invites';

  /// Revoke an existing invitation by its metadata ID, never its secret code.
  static const String adminInviteRevoke =
      '$prefix/admin/invites/{inviteId}/revoke';

  /// 会话列表。
  static const String conversations = '$prefix/conversations';
  static const String conversationPreferences =
      '$prefix/conversations/{conversationId}/preferences';
  static const String directConversations = '$prefix/direct-conversations';

  /// Current human's explicit ownerTextOnly consent (GET/POST/DELETE), no dispatch.
  static const String ownerAiDirectConsent =
      '$prefix/ai-profiles/{aiId}/direct-conversation';

  /// Read-only authorized full history of the current human's own AI direct
  /// conversation: complete owner/AI turn pairs, newest page first. Never
  /// creates a session, dispatches or changes consent.
  static const String ownerDirectHistory =
      '$prefix/ai-profiles/{aiId}/owner-direct-history';

  /// G4b bound-private-chat write-back: submit one real official-session turn
  /// (question, final answer, versioned artifacts) and query committed receipts.
  /// Same-account owner-only; idempotent by stable operation key.
  static const String ownerDirectTurns =
      '$prefix/ai-profiles/{aiId}/owner-direct-turns';
  static const String ownerDirectTurnReceipt =
      '$prefix/ai-profiles/{aiId}/owner-direct-turns/{operationKey}';

  /// R3/D2 owner-private document cards and immutable artifact versions.
  /// Read-only: list the owner's cards for one AI, or one card plus every
  /// immutable version. Creation goes through the `create_document` tool;
  /// bytes are downloaded through the A2 content-reference routes.
  static const String ownerDocuments = '$prefix/ai-profiles/{aiId}/documents';
  static const String ownerDocument =
      '$prefix/ai-profiles/{aiId}/documents/{artifactId}';

  /// R3/D2 separate send-to-conversation approval. Requesting an approval never
  /// sends anything; the owner's `once` decision is bound to the target, the
  /// exact immutable version, its digest and the live auth revision.
  static const String ownerDocumentShareApprovals =
      '$prefix/ai-profiles/{aiId}/documents/{artifactId}/share-approvals';
  static const String ownerDocumentShareApproval =
      '$prefix/ai-profiles/{aiId}/documents/{artifactId}/share-approvals/{approvalId}';

  /// R3/D2 deliver one approved document version as an AI file message.
  static const String ownerDocumentDeliveries =
      '$prefix/ai-profiles/{aiId}/documents/{artifactId}/deliveries';

  /// Owner-private Android transcript exchanges for the current human's own AI:
  /// GET a bounded cursor page, POST one already-produced exchange pair. This
  /// is not ordinary chat, consent, model dispatch or any other AI setting.
  static const String androidPrivateChat =
      '$prefix/ai-profiles/{aiId}/android-private-chat';

  /// Separate, default-off settings for a local rule greeting to the owner.
  static const String aiOwnerRuleGreeting =
      '$prefix/ai-profiles/{aiId}/owner-rule-greeting';

  /// Current human's owner-scoped contacts list (friends/pending/blocked).
  /// Read-only; never accepts an owner or actor from the request.
  static const String friends = '$prefix/friends';
  static const String friendState = '$prefix/friends/{accountId}';
  static const String friendRequest = '$prefix/friends/{accountId}/requests';
  static const String friendAccept = '$prefix/friends/{accountId}/accept';
  static const String friendDeny = '$prefix/friends/{accountId}/deny';
  static const String friendBlock = '$prefix/friends/{accountId}/block';

  /// Owner-scoped notifications/inbox (metadata only; currently friend invites).
  static const String notifications = '$prefix/notifications';

  /// Group owner adds an existing account after approving membership.
  static const String conversationMembers =
      '$prefix/conversations/{conversationId}/members';
  static const String groupName = '$prefix/conversations/{conversationId}/name';
  static const String groupOwner =
      '$prefix/conversations/{conversationId}/owner';
  static const String groupLeave =
      '$prefix/conversations/{conversationId}/leave';
  static const String groupMember =
      '$prefix/conversations/{conversationId}/members/{accountId}';
  static const String groupAnnouncement =
      '$prefix/conversations/{conversationId}/announcement';
  static const String groupAiWithdraw =
      '$prefix/conversations/{conversationId}/ai/{accountId}/withdraw';
  static const String groupAiSettings =
      '$prefix/conversations/{conversationId}/ai-settings';

  /// R3/M4: authorized group-member read of group AI success counts, limits and
  /// (for the AI's ledger operator only) T4 model usage. GET only; no body.
  static const String groupAiStats =
      '$prefix/conversations/{conversationId}/ai-stats';
  static const String groupAiInterval =
      '$prefix/conversations/{conversationId}/ai/{accountId}/interval';
  static const String groupAiMute =
      '$prefix/conversations/{conversationId}/ai/{accountId}/mute';

  /// Topic metadata references existing group messages; these are not send routes.
  static const String groupTopics =
      '$prefix/conversations/{conversationId}/topics';
  static const String topic = '$prefix/topics/{topicId}';
  static const String topicReferences = '$prefix/topics/{topicId}/references';

  /// 全局消息搜索（服务端按可见性过滤）。
  static const String search = '$prefix/search';

  /// 收藏夹（本人私有）。
  static const String favorites = '$prefix/favorites';
  static const String favorite = '$prefix/favorites/{favoriteId}';

  /// 会话内消息：`/conversations/{conversationId}/messages`。
  static const String messages =
      '$prefix/conversations/{conversationId}/messages';

  /// Original human owner's reply-attempt metadata for an exact source message.
  static const String ownerAiReplyStatus =
      '$prefix/conversations/{conversationId}/messages/{messageId}/owner-reply';

  /// Per-device message acknowledgement for one conversation.
  static const String messageAck = '$prefix/conversations/{conversationId}/ack';

  /// Emoji reactions on one message (POST toggles, GET lists).
  static const String messageReactions =
      '$prefix/conversations/{conversationId}/messages/{messageId}/reactions';

  /// Pinned messages in one conversation (POST/DELETE one message, GET list).
  static const String messagePin =
      '$prefix/conversations/{conversationId}/messages/{messageId}/pin';
  static const String conversationPins =
      '$prefix/conversations/{conversationId}/pins';

  /// Scheduled messages for one conversation (schedule/cancel are explicit routes).
  static const String scheduledMessages =
      '$prefix/conversations/{conversationId}/scheduled-messages';
  static const String scheduledMessage =
      '$prefix/conversations/{conversationId}/scheduled-messages/{scheduledId}';

  /// Edit one of the caller's own messages; keeps encrypted prior versions.
  static const String messageEdit =
      '$prefix/conversations/{conversationId}/messages/{messageId}/edit';

  /// Admin-only read of encrypted prior versions.
  static const String messageEdits =
      '$prefix/conversations/{conversationId}/messages/{messageId}/edits';

  /// Recall one of the caller's own recent messages.
  static const String messageRecall =
      '$prefix/conversations/{conversationId}/messages/{messageId}/recall';

  /// Bounded image bytes for one visible message's own attachment (GET).
  static const String messageAttachment =
      '$prefix/conversations/{conversationId}/messages/{messageId}/attachment';

  /// Bounded M4A bytes for one visible audio message's own attachment (GET).
  static const String messageVoiceAttachment =
      '$prefix/conversations/{conversationId}/messages/{messageId}/voice-attachment';

  /// 单会话差集同步：`/conversations/{conversationId}/sync`。
  static const String sync = '$prefix/conversations/{conversationId}/sync';

  /// 附件上传。
  static const String attachments = '$prefix/attachments';

  /// 分片上传：初始化一次上传会话。
  static const String attachmentUploads = '$prefix/attachments/uploads';

  /// Abort one pending upload owned by the caller.
  static const String attachmentUpload =
      '$prefix/attachments/uploads/{uploadId}';

  /// 上传一个分片；[index] 从 0 起按序递增，支持断点续传。
  static const String attachmentUploadChunk =
      '$prefix/attachments/uploads/{uploadId}/chunks/{index}';

  /// 完成上传：校验大小与 sha256，落库并抽取正文。
  static const String attachmentUploadComplete =
      '$prefix/attachments/uploads/{uploadId}/complete';

  /// 单个附件元数据（含可选解密正文）。
  static const String attachment = '$prefix/attachments/{attachmentId}';

  /// R3/A2: source-bound metadata for one visible content reference.
  static const String contentReference = '$prefix/content-refs/{refId}';

  /// R3/A2: bounded, versioned byte range of one visible content reference.
  static const String contentReferenceContent =
      '$prefix/content-refs/{refId}/content';

  /// R3/A3: my attachments — visible source references, keyset paginated.
  static const String myAttachments = '$prefix/my-attachments';

  /// R3/A3: hide or restore one visible reference in the caller's own list.
  static const String contentReferenceHidden =
      '$prefix/content-refs/{refId}/hidden';

  /// R3/A3: revoke one reference through its source authority (expectedRevision).
  static const String contentReferenceRevoke =
      '$prefix/content-refs/{refId}/revoke';

  /// 记忆管理。
  static const String memories = '$prefix/memories';

  /// Separate, default-off consent to use fixed owner-only reply preferences.
  static const String aiOwnerReplyPreferences =
      '$prefix/ai-profiles/{aiId}/owner-reply-preferences';

  /// Owner's manually confirmed encrypted memory notes and separate use grant.
  static const String aiOwnerMemoryNotes =
      '$prefix/ai-profiles/{aiId}/owner-memory-notes';

  /// 每 AI「把近期对话历史交给模型」开关：GET 读取（默认开），PUT CAS 写入。
  /// 只存开关与 revision，不接受任何消息正文或模型输出。
  static const String aiOwnerHistoryContext =
      '$prefix/ai-profiles/{aiId}/owner-history-context';

  /// 每 AI 召回授权开关：GET 读取（无行=默认关），PUT CAS 写入。
  /// 只存开关与 revision，不接受任何消息正文、证据或模型输出。
  static const String aiOwnerRecallAuthorization =
      '$prefix/ai-profiles/{aiId}/owner-recall-authorization';
  static const String aiOwnerMemoryNote =
      '$prefix/ai-profiles/{aiId}/owner-memory-notes/{noteId}';
  static const String aiOwnerMemoryNoteSettings =
      '$prefix/ai-profiles/{aiId}/owner-memory-notes/settings';

  /// Owner's default-off, per-AI opt-in auto chat-history memory: it captures
  /// only the owner's own authorized private chat and offers a bounded manager
  /// to view, confirm/revoke and clear captured entries. No group or third
  /// party content is ever collected.
  static const String aiOwnerAutoMemory =
      '$prefix/ai-profiles/{aiId}/owner-auto-memory';
  static const String aiOwnerAutoMemorySettings =
      '$prefix/ai-profiles/{aiId}/owner-auto-memory/settings';
  static const String aiOwnerAutoMemoryEntry =
      '$prefix/ai-profiles/{aiId}/owner-auto-memory/{memoryId}';

  /// Owner confirmation of a pending T1 entry. Only the authenticated human
  /// owner may call it; the model has no route to confirm its own memory.
  static const String aiOwnerAutoMemoryConfirm =
      '$prefix/ai-profiles/{aiId}/owner-auto-memory/{memoryId}/confirm';

  /// Owner rejection of a pending T1 entry. Rejected entries never inject.
  static const String aiOwnerAutoMemoryReject =
      '$prefix/ai-profiles/{aiId}/owner-auto-memory/{memoryId}/reject';

  /// Owner-only move of a captured T0/T1 entry into the private T2 layer.
  /// There is no automatic T2 capture.
  static const String aiOwnerAutoMemoryMarkPrivate =
      '$prefix/ai-profiles/{aiId}/owner-auto-memory/{memoryId}/private';

  /// Owner-only T2 manager. T2 never appears in the normal list, injection or
  /// export; this route is the only readable surface.
  static const String aiOwnerAutoMemoryPrivate =
      '$prefix/ai-profiles/{aiId}/owner-auto-memory/private';
  static const String aiOwnerAutoMemoryPrivateEntry =
      '$prefix/ai-profiles/{aiId}/owner-auto-memory/private/{memoryId}';

  /// Default-off owner switch for bundled Kurolace semantic re-ranking of the
  /// already-authorized auto-memory subset. GET reads, PUT compares revision.
  static const String aiOwnerAutoMemorySemantic =
      '$prefix/ai-profiles/{aiId}/owner-auto-memory/semantic';

  /// One-time, bounded history backfill authorization: GET reads the current
  /// grant, POST estimates / creates / consumes / revokes it. It never carries
  /// message text, memory or summaries.
  static const String aiOwnerHistoryBackfill =
      '$prefix/ai-profiles/{aiId}/owner-history-backfill';

  /// P5 图片视觉理解：GET 读取当前每会话图片许可，POST 只用 `action`
  /// (`set`/`revoke`) 携带授权开关与披露确认；绝不接受图片或正文。
  static const String aiOwnerImageVision =
      '$prefix/ai-profiles/{aiId}/owner-image-vision';

  /// 每 AI 只读「记忆库」：只挂 GET，不接受任何写方法。
  static const String aiMemoryLibraryContext =
      '$prefix/ai-profiles/{aiId}/memory-library/context';
  static const String aiMemoryLibraryHealth =
      '$prefix/ai-profiles/{aiId}/memory-library/health';
  static const String aiMemoryLibraryMemories =
      '$prefix/ai-profiles/{aiId}/memory-library/memories';
  static const String aiMemoryLibraryMemoryItem =
      '$prefix/ai-profiles/{aiId}/memory-library/memories/{memoryId}';
  static const String aiMemoryLibrarySummaries =
      '$prefix/ai-profiles/{aiId}/memory-library/summaries';
  static const String aiMemoryLibrarySummaryItem =
      '$prefix/ai-profiles/{aiId}/memory-library/summaries/{summaryId}';

  /// P4 摘要巩固（首版本地）：列表/详情只读；开关与显式生成为显式写方法。
  static const String aiOwnerSummaries =
      '$prefix/ai-profiles/{aiId}/owner-summaries';
  static const String aiOwnerSummaryItem =
      '$prefix/ai-profiles/{aiId}/owner-summaries/{summaryId}';
  static const String aiOwnerSummarySettings =
      '$prefix/ai-profiles/{aiId}/owner-summaries/settings';
  static const String aiOwnerSummaryConsolidate =
      '$prefix/ai-profiles/{aiId}/owner-summaries/consolidate';

  /// P6 可见性与健康：只挂 GET，只读展示生效授权、门槛与字节口径用量。
  static const String aiVisibility = '$prefix/ai-profiles/{aiId}/visibility';
  static const String aiVisibilityHealth =
      '$prefix/ai-profiles/{aiId}/visibility/health';

  /// 每 AI「日记素材」开关：写日记时是否读取她的行程、是否读取当天的私聊。
  /// GET 读取，PUT 以 expectedRevision 比较并写入；绝不接受任何正文。
  static const String aiOwnerDiaryMaterial =
      '$prefix/ai-profiles/{aiId}/owner-diary-material';

  /// 未回复计数与按条暂停：GET 只读；三个 POST 为显式记录与恢复入口。
  static const String aiOwnerNoReply = '$prefix/ai-profiles/{aiId}/noreply';
  static const String aiOwnerNoReplyDelivery =
      '$prefix/ai-profiles/{aiId}/noreply/delivery';
  static const String aiOwnerNoReplyResponse =
      '$prefix/ai-profiles/{aiId}/noreply/response';
  static const String aiOwnerNoReplyResume =
      '$prefix/ai-profiles/{aiId}/noreply/resume';

  /// 梗库（默认关、每 AI 独立）：GET 列表/候选只读；PUT 启停为 CAS；
  /// POST used 为显式记录一次主动发起，用于冷却与每日上限。
  static const String aiOwnerMeme = '$prefix/ai-profiles/{aiId}/meme';
  static const String aiOwnerMemeCandidates =
      '$prefix/ai-profiles/{aiId}/meme/candidates';
  static const String aiOwnerMemeItem =
      '$prefix/ai-profiles/{aiId}/meme/{memeId}';
  static const String aiOwnerMemeUsed =
      '$prefix/ai-profiles/{aiId}/meme/{memeId}/used';

  // ---- M06 记忆与陪伴（阶段二）：关于我、日记、约定、提议收件箱 ----

  /// FR-51「关于我」档案：owner 读取/整体保存；AI 只能通过 proposals 提议。
  static const String aiAboutMe = '$prefix/ai-profiles/{aiId}/about-me';

  /// 每 AI「在对话中使用关于我」开关：GET 读取（默认开），PUT CAS 写入。
  /// 只存开关与 revision，不接受任何档案正文或模型输出。
  static const String aiAboutMeContext =
      '$prefix/ai-profiles/{aiId}/about-me-context';
  static const String aiAboutMeHistory =
      '$prefix/ai-profiles/{aiId}/about-me/history';
  static const String aiAboutMeRollback =
      '$prefix/ai-profiles/{aiId}/about-me/rollback';
  static const String aiAboutMeProposals =
      '$prefix/ai-profiles/{aiId}/about-me/proposals';

  /// FR-52 AI 日记：列表、手动生成当天、单条读取（owner 获同意后才回正文）。
  static const String aiDiary = '$prefix/ai-profiles/{aiId}/diary';
  static const String aiDiaryGenerate =
      '$prefix/ai-profiles/{aiId}/diary/generate';
  static const String aiDiaryEntry =
      '$prefix/ai-profiles/{aiId}/diary/{entryId}';

  /// FR-53 约定、日程与提醒。
  static const String aiCommitments = '$prefix/ai-profiles/{aiId}/commitments';
  static const String aiCommitmentCandidates =
      '$prefix/ai-profiles/{aiId}/commitments/candidates';
  static const String aiCommitmentReminders =
      '$prefix/ai-profiles/{aiId}/commitments/reminders';
  static const String aiCommitment =
      '$prefix/ai-profiles/{aiId}/commitments/{commitmentId}';
  static const String aiCommitmentReminderAck =
      '$prefix/ai-profiles/{aiId}/commitments/{commitmentId}/reminders/{kind}';

  /// FR-56 统一提议收件箱（待决事项聚合与逐条裁决）。
  static const String aiProposalInbox =
      '$prefix/ai-profiles/{aiId}/proposal-inbox';
  static const String aiProposalInboxItem =
      '$prefix/ai-profiles/{aiId}/proposal-inbox/{itemId}';

  // ---- CR-12 便利贴（仅追加；本人与自己 AI 的 canonical 私聊）----

  /// 目标板列表（GET）与一键清空（DELETE，CAS + clientOperationId）。
  static const String aiStickyNotes = '$prefix/ai-profiles/{aiId}/sticky-notes';

  /// 单条便利贴（PATCH 修改/清除到期）。
  static const String aiStickyNote =
      '$prefix/ai-profiles/{aiId}/sticky-notes/{noteId}';

  /// 收件箱候选的确认/拒绝（POST `{decision:'approve'|'reject'}`）。
  static const String aiStickyNoteDecision =
      '$prefix/ai-profiles/{aiId}/sticky-notes/{noteId}/decision';

  /// 升级为 FR-53 候选约定（POST `{expectedRevision}`）。
  static const String aiStickyNoteUpgrade =
      '$prefix/ai-profiles/{aiId}/sticky-notes/{noteId}/upgrade';

  /// 页面位点提醒列表（GET）。本模块不注册 GET 单条便利贴，因此不会与
  /// `{noteId}` 形状冲突；注册顺序仍把 reminders 放在单条路由之前。
  static const String aiStickyNoteReminders =
      '$prefix/ai-profiles/{aiId}/sticky-notes/reminders';

  /// 页面提醒回执（POST `{expectedRevision}`）。
  static const String aiStickyNoteReminderAck =
      '$prefix/ai-profiles/{aiId}/sticky-notes/{noteId}/reminder-ack';

  /// Separate, default-off settings for a model-driven proactive message to the
  /// owner's own private chat; unlike the fixed rule greeting this invokes the
  /// model under the B3 budget and sends a generated short message.
  static const String aiOwnerModelProactive =
      '$prefix/ai-profiles/{aiId}/owner-model-proactive';
  static const String ownerModelProactiveStop =
      '$prefix/accounts/me/owner-model-proactive';

  /// 模型接入配置。
  static const String modelProviders = '$prefix/model-providers';
  static const String modelProvider = '$prefix/model-providers/{providerId}';

  /// Saved provider model catalog discovery; normal body limits, no chat.
  static const String modelProviderModels =
      '$prefix/model-providers/{providerId}/models';

  /// FR-58 account-level default bindings; an explicit per-AI binding wins.
  static const String accountModelDefaults =
      '$prefix/accounts/me/model-defaults';
  static const String accountModelDefault =
      '$prefix/accounts/me/model-defaults/{capability}';

  /// FR-58 ordered fallback chain for the main chat binding; voice never falls
  /// back and image/audio providers cannot auto-switch.
  static const String aiChatFallbacks =
      '$prefix/ai-profiles/{aiId}/bindings/chat/fallbacks';

  /// Provider-card manual/discovered catalog and declared capability badges.
  static const String modelProviderCatalog =
      '$prefix/model-providers/{providerId}/catalog';

  static const String aiProfileRegister = '$prefix/ai-profiles/register';
  static const String aiProfile = '$prefix/ai-profiles/{aiId}';
  static const String aiBindings = '$prefix/ai-profiles/{aiId}/bindings';
  static const String aiBinding =
      '$prefix/ai-profiles/{aiId}/bindings/{capability}';
  static const String aiBudget = '$prefix/ai-profiles/{aiId}/budget';

  /// FR-59 first-slice settings/visibility and idempotent generation ledger.
  static const String aiImageGenerationSettings =
      '$prefix/ai-profiles/{aiId}/image-generation';
  static const String aiImageGenerations =
      '$prefix/ai-profiles/{aiId}/image-generations';
  static const String aiImageGeneration =
      '$prefix/ai-profiles/{aiId}/image-generations/{generationId}';

  /// AC-12 second slice: owner-managed per-(AI, friend) generated-image grants.
  static const String aiImageGenerationFriendGrants =
      '$prefix/ai-profiles/{aiId}/image-generation/friend-grants';
  static const String aiImageGenerationFriendGrant =
      '$prefix/ai-profiles/{aiId}/image-generation/friend-grants/{accountId}';
  static const String aiImageGenerationFriendConversation =
      '$prefix/ai-profiles/{aiId}/image-generation/friend-grants/{accountId}/conversation';

  /// Owner-triggered delivery of one completed generation by its AI to the
  /// exact canonical direct conversation with one actively granted friend.
  static const String aiImageGenerationDelivery =
      '$prefix/ai-profiles/{aiId}/image-generations/{generationId}/delivery';

  /// Owner-only bytes of one completed generation's original owner asset.
  static const String aiImageGenerationAttachment =
      '$prefix/ai-profiles/{aiId}/image-generations/{generationId}/attachment';
  static const String aiUsage = '$prefix/ai-profiles/{aiId}/usage';
  static const String aiUsageTrend = '$prefix/ai-profiles/{aiId}/usage/trend';

  /// R3/T4 owner-scoped capability usage attempts and reconciliation detail.
  static const String aiUsageAttempts =
      '$prefix/ai-profiles/{aiId}/usage/attempts';
  static const String aiUsageAttempt =
      '$prefix/ai-profiles/{aiId}/usage/attempts/{publicId}';

  /// Current operator's explicit L0-L4 configuration, not reply authorization.
  static const String aiSocialLevel = '$prefix/ai-profiles/{aiId}/social-level';

  /// Owner-scoped S1 padding and human pacing switches for the owner's own AI
  /// automatic private-chat replies (FR-46). GET reads, PUT compare-and-sets.
  static const String aiBrainLiveness = '$prefix/ai-profiles/{aiId}/liveness';

  /// FR-47 meme library: general is built-in read-only, circle is shared by the
  /// host circle, and personal is scoped to one owner/AI pair.
  static const String aiMemes = '$prefix/ai-profiles/{aiId}/memes';
  static const String aiMeme = '$prefix/ai-profiles/{aiId}/memes/{memeId}';

  /// FR-47 AI-proposed memes remain pending until the owner approves them.
  static const String aiMemeProposals =
      '$prefix/ai-profiles/{aiId}/meme-proposals';
  static const String aiMemeProposalDecision =
      '$prefix/ai-profiles/{aiId}/meme-proposals/{proposalId}/decision';

  /// Read-only current life state plus the recent rule heartbeat log (FR-42).
  /// It is an expression surface for clients; it never starts model work and no
  /// client-provided owner/AI value is trusted.
  static const String aiLife = '$prefix/ai-profiles/{aiId}/life';

  /// Explicit owner persona initialization and CAS-based configuration.
  static const String aiPersona = '$prefix/ai-profiles/{aiId}/persona';
  static const String aiPersonaInitialize =
      '$prefix/ai-profiles/{aiId}/persona/initialize';
  static const String aiPersonaLock = '$prefix/ai-profiles/{aiId}/persona/lock';

  /// Current operator's bounded change history and full-snapshot restoration.
  static const String aiPersonaHistory =
      '$prefix/ai-profiles/{aiId}/persona/history';
  static const String aiPersonaRevert =
      '$prefix/ai-profiles/{aiId}/persona/revert';

  // ===== 阶段五：人格框架 v2.1（仅追加）=====
  /// 回不回策略（persona card `reply.policy`）：GET 读取，PUT CAS 写入。
  static const String aiReplyPolicy = '$prefix/ai-profiles/{aiId}/reply-policy';

  /// 她略过的消息（judge 模式下的可见记录）：GET 列表，DELETE 清空。
  static const String aiSkippedMessages =
      '$prefix/ai-profiles/{aiId}/skipped-messages';

  /// 她会自己改主动消息设置：最近变更历史与一键改回。
  static const String aiOwnerModelProactiveHistory =
      '$prefix/ai-profiles/{aiId}/owner-model-proactive/history';
  static const String aiOwnerModelProactiveRevert =
      '$prefix/ai-profiles/{aiId}/owner-model-proactive/revert';

  /// 她的日常：今日日程、按需补细节。
  static const String aiLifePlan = '$prefix/ai-profiles/{aiId}/life/plan';
  static const String aiLifeDetail = '$prefix/ai-profiles/{aiId}/life/detail';

  /// 本机小模型：状态、登记/更换、切换绑定、卸载回退。
  static const String modelProviderLocal = '$prefix/model-providers/local';
  static const String modelProviderLocalStatus =
      '$prefix/model-providers/local/status';
  static const String modelProviderLocalSetup =
      '$prefix/model-providers/local/setup';
  static const String modelProviderLocalSwitch =
      '$prefix/model-providers/local/switch';

  /// WebSocket 长连接（通知与实时事件）。
  static const String stream = '$prefix/stream';

  // ---- M08 voice：音色档案、短期试听票据与 1v1 通话 ----

  /// 某 AI 的音色档案（GET 读取）。
  static const String aiVoiceProfile =
      '$prefix/ai-profiles/{aiId}/voice-profile';

  /// 某 AI 的短期试听/合成会话票据（POST 签发，5 分钟有效）。
  static const String aiVoiceTicket = '$prefix/ai-profiles/{aiId}/voice-ticket';

  /// 创建 1v1 通话（POST）。
  static const String voiceCalls = '$prefix/voice/calls';

  /// 通话列表（GET）：当前账号可见通话元数据。与 [voiceCalls] 同路径，按方法区分。
  static const String voiceCallList = '$prefix/voice/calls';

  /// 单通通话的状态（GET）。
  static const String voiceCall = '$prefix/voice/calls/{callId}';

  /// 应答通话（POST）。
  static const String voiceCallAnswer = '$prefix/voice/calls/{callId}/answer';

  /// 结束通话（POST）。
  static const String voiceCallEnd = '$prefix/voice/calls/{callId}/end';

  /// 打断当前发言（POST）：取消 LLM、清 TTS 队列、停播并标记截断。
  static const String voiceCallInterrupt =
      '$prefix/voice/calls/{callId}/interrupt';

  /// 当前账号的某段本人 AI 私聊：用该 AI 固定音色朗读一段文本（POST）。
  ///
  /// 宿主按 `conversationId` 解析出已授权的 AI 档案与服务端音色档案，客户端
  /// 只拿到有界音频字节，永不接触厂商 key（FR-30/31、NFR-06）。
  static const String conversationAiVoice =
      '$prefix/conversations/{conversationId}/ai-voice';

  /// 当前账号的语音转写（POST）：上传有界 WAV/PCM 音频，返回识别文本。
  ///
  /// 复用本机配置的 ASR 厂商；不落盘原始音频、不回显厂商凭据（FR-30）。
  static const String voiceTranscription = '$prefix/voice/transcription';

  /// 本机语音厂商配置状态（GET）：只返回是否可用与固定标签，不含密钥。
  static const String voiceVendorStatus = '$prefix/voice/vendor-status';

  // ===== M10 world：街区/房间/形象（仅追加） =====

  /// 房间布局：GET 读取 / PUT 保存（带 expectedVersion 的 CAS）。
  static const String worldSpaceLayout =
      '$prefix/world/spaces/{spaceId}/layout';

  /// 某空间当前 presence 位置快照（2–5Hz 下发由客户端轮询/推送）。
  static const String worldSpacePresence =
      '$prefix/world/spaces/{spaceId}/presence';

  /// 连续移动行程：客户端导出 waypoint graph，宿主计算路径并推进位置。
  static const String worldJourneys = '$prefix/world/journeys';

  /// 当前认证居民的进行中/最近一段行程。
  static const String worldJourneyCurrent = '$prefix/world/journeys/current';

  /// 发起拜访（visitorId 取自认证主体；body 含 hostOwnerId/location/邀请 token）。
  static const String worldVisits = '$prefix/world/visits';

  /// 结束拜访。
  static const String worldVisitEnd = '$prefix/world/visits/{visitId}/end';

  /// 寻路超时/卡住回自家。
  static const String worldVisitTimeout =
      '$prefix/world/visits/{visitId}/timeout';

  /// 主人给访客发室内邀请，返回一次性 token。
  static const String worldSpaceInvitations =
      '$prefix/world/spaces/{spaceId}/invitations';

  /// R3/W2 撤销室内邀请（owner）：`DELETE`，删除给该访客的待用邀请并立即结束
  /// 其由邀请建立的室内拜访；撤权即时停帧清内景。仅空间主人可操作，他人 404。
  static const String worldSpaceInvitationRevoke =
      '$prefix/world/spaces/{spaceId}/invitations/{visitorId}';

  /// 主人不在时 AI 接待开关（FR-37）：GET 读取 / PUT 更新，仅空间主人可操作。
  static const String worldSpaceReception =
      '$prefix/world/spaces/{spaceId}/reception';

  /// 形象：GET 列表 / POST 登记。
  static const String worldAvatars = '$prefix/world/avatars';

  /// 启用（切换）某形象。
  static const String worldAvatarEnable =
      '$prefix/world/avatars/{avatarId}/enable';

  /// 停用某形象（owner-only、引用级）。
  ///
  /// body 可选 `{expectedRevision}`：带版本时按 CAS 校验；省略时宿主按当前
  /// 版本停用，重复调用只保证 active 被清空（幂等），不产生新形象。
  static const String worldAvatarDisable =
      '$prefix/world/avatars/{avatarId}/disable';

  /// 当前启用形象的 model_id + profile_rev 广播。
  static const String worldAvatarActive = '$prefix/world/avatars/active';

  /// v2.1 行走权威（FR-36/§5.6）：登记有界移动意图（≤5Hz）。
  ///
  /// 客户端只提交方向/速度等意图，不提交权威坐标；宿主按既有 250ms tick
  /// 推进自身 presence，并在响应里返回权威位置供客户端校正。旧客户端不调用
  /// 该路由，行为完全不变。
  ///
  /// R3/W3：响应 `seq` 对同一居民单调非减（`max(上次已受理 seq, intent.seq)`；
  /// 缺省取宿主序号且不低于上次）；`intent.seq` 低于已受理 seq 视为过期意图，
  /// 返回 409 conflict 且不改位置/意图；同一居民的 seq 检查与提交原子串行，
  /// 并发旧输入不会覆盖较新的换房/意图。室内**零位移**换房（`move.dx=dz=0`
  /// 且 `cellId` 指向相邻房间）必须经可通行 canonical 门洞（arch 常开；关闭的
  /// 铰链门 403 + `walk.denied`；非相邻 400；移动中的换房 400
  /// `room_change_requires_zero_move`），且**不受 5Hz 行走节流桶约束、也不刷新
  /// 行走桶**；受理时即权威生效，响应里的 `cellId/x/z` 已是目标房间值（clamp
  /// 到目标房间盒或落到其安全锚点）。普通行走仍按 200ms 限频；无 `cellId` 的
  /// 自由室内行走经 open 门/arch 穿越门洞，墙体与家具（外扩 0.3m，扫掠采样
  /// 0.1m）阻挡。响应权威 presence 的 `x/z/yaw/cellId/location` 供客户端
  /// `player` 校正。
  static const String worldPresenceSelf =
      '$prefix/world/spaces/{spaceId}/presence/self';

  /// v2.1 批量 presence（降级路径）：GET `?ids=<spaceId>,<spaceId>...`（≤13）。
  ///
  /// 与单空间 `/presence` 返回同样的记录集合，只是把 N+1 次请求合并成一次；
  /// 推送不可用时客户端用它拿位置，旧宿主 404 时客户端回退逐空间读取。
  static const String worldSpacesPresence = '$prefix/world/spaces/presence';

  /// v1.6 进入室内（`POST {}`，可选 doorId）。owner 可直接进，其他账号必须持有
  /// 该空间有效 indoor 拜访；成功返回 layout + 门禁后的 positions + 当前门状态。
  ///
  /// R3/W2 起同时登记本设备的室内帧订阅并重放初始全量快照：响应追加
  /// `epoch/seq/tServer/frozen/frozenSince?` 供客户端对齐。
  ///
  /// R3/W5 追加可选 `objects?`（交互物全量，按观看者计算 self 标记）、
  /// `layoutVersion`（布局版本；无保存行时为 400㎡ 默认布局 version=1）与
  /// `generation`（每空间恢复代次）。
  static const String worldSpaceEnter = '$prefix/world/spaces/{spaceId}/enter';

  /// R3/W2 室内帧订阅（`POST`，body 严格 `{afterSeq?, epoch?}`）：先登记订阅，
  /// 再重放初始全量快照，随后 2–5Hz 增量帧与可靠事件；owner 或有效室内访客。
  static const String worldSpaceHomeSubscribe =
      '$prefix/world/spaces/{spaceId}/home/subscribe';

  /// v1.6 门交互：`POST {open?, locked?, commandId?, expectedRevision?}`，缺省
  /// 切换。owner 可开/关自己家门；他人室内门同样要求有效 indoor 拜访。返回宿主
  /// 权威 `doorState`（R3/W3 追加 `revision` 对象版本与可选 `pendingClose`）。
  ///
  /// R3/W3：关门时若 canonical 门洞占用区内有人，门保持 open 并记待关闭
  ///（`doorState.pendingClose=true`、顶层 `deferred:true`），tick 清空后自动
  /// 落 closed 并发 `door.changed` + 新快照；`expectedRevision` 可选 CAS，
  /// 不匹配返回 409 且不改门。
  ///
  /// R3/W5：`locked` 成为持久权威门状态（`world_doors.state='locked'`）。仅 owner
  /// 可 `locked:true/false`（非 owner 403）；`open` 与 `locked` 同时给出 → 400；
  /// `locked:false` 解锁回 `closed`；locked 门不可被 open/toggle 打开、不可穿越
  ///（W4 动作路线/室内行走阻断）。CAS `expectedRevision` 沿用。
  static const String worldSpaceDoor =
      '$prefix/world/spaces/{spaceId}/doors/{doorId}';

  /// v1.6 当前空间的门状态列表（owner 或有效 indoor 访客）；不存在的状态按 closed。
  ///
  /// R3/W3：每项含 `doorId/state/revision`，延迟关门时另含 `pendingClose:true`。
  static const String worldSpaceDoors = '$prefix/world/spaces/{spaceId}/doors';

  /// R3/W5 固定交互动作（POST）：灯开关/坐/起/拿/放走固定动作库，不做实时仿真。
  ///
  /// body 严格 `{commandId, action, objectId, expectedObjectRevision?, layoutVersion?,
  /// target?:{x,z,yaw?}}`；`action` ∈ `light.toggle | seat.sit | seat.stand |
  /// item.pick | item.place`；`objectId` = `light:{roomId}:ceiling` 或
  /// `furn:{furnitureId}`（该空间目录内）。`target` 仅 `item.place` 接受
  ///（由宿主复验，不信任客户端落点）。成功 200 返回 `{commandId, action, objectId,
  /// objectRevision, state, phase:"completed", claimId?, landing?:{roomId,x,z,yaw?},
  /// layoutVersion, duplicate?}`；`(accountId, deviceId, commandId)` 持久幂等：
  /// 重放返回首次结果 + `duplicate:true`，同 id 异 body → 409 `command_reused`。
  /// 失败带 `error` + 机器可读 `reason`（见 `WorldInteractReason` 固定枚举）+
  /// 当前 `objectRevision`/`layoutVersion`。
  static const String worldInteractions =
      '$prefix/world/spaces/{spaceId}/interactions';

  /// R3/W5 交互 claim 续租（POST）：body `{claimIds?}`（≤16；缺省续本账号/设备
  /// 全部 claim）→ 200 `{claims:[{claimId, objectId, leaseExpiresAt,
  /// objectRevision}], layoutVersion}`；失效/非本人 claim → 409 `claim_expired`。
  ///
  /// 人类 claim 租约 6s（客户端约每 2s 续租）；当前连接代次的显式断开立即释放
  /// 该账号+设备 claim（旧代次迟到 close/release 不影响任何行）；无心跳过 TTL
  /// 由 250ms tick 释放。
  static const String worldInteractHeartbeat =
      '$prefix/world/spaces/{spaceId}/interactions/heartbeat';

  /// R3/W5 启动恢复快照（GET）：`{spaceId, epoch, generation, recoveredAt,
  /// restarted, self:{residentId, spaceId, x, y, z, roomId?, cellId?,
  /// location?, motion}, endedVisitIds:[...], journeys:[{journeyId, status,
  /// destinationRoomId?}], layoutVersion}`。**只返回调用者本人信息**（owner 或
  /// 曾在该空间有拜访记录者；其余 404 不泄露存在性）。
  static const String worldSpaceRecovery =
      '$prefix/world/spaces/{spaceId}/recovery';

  /// v2.1 多人实时动作（§5.6）：幂等离散动作上行。
  ///
  /// body `{commandId, kind, spaceId?, targetId?, cellId?, expectedRevision?}`；
  /// `kind` 取 `wave/sit/stand/door.open/door.close/knock/enter/room`。宿主按
  /// commandId 去重 + 速率闸 + 权限校验后落 motion/门状态/室内层级，并广播 world
  /// 事件。旧客户端不调用该路由，行为不变。
  ///
  /// R3/W3：门动作权限为 owner 或有效 indoor 访客（yard 访客 403 + `door.denied`）；
  /// `door.open/door.close` 结果追加 `doorRevision/pendingClose?/deferred?` 并支持
  /// `expectedRevision` CAS；`enter/room` 要求 indoor 权限且换房经可通行门洞。
  static const String worldActions = '$prefix/world/actions';

  /// v2.1 world 推送订阅（§5.6）：登记本连接关注的空间/cell。
  ///
  /// body `{spaceIds:[...], cellId?}`（≤13 个空间）；空数组取消订阅。宿主据此
  /// 经既有 StreamHub 连接按可见性扇出 `world.snapshot`/`world.event`；不订阅
  /// 的旧客户端不会收到任何 world 帧。
  static const String worldWatch = '$prefix/world/watch';

  // ===== v2.1 E8：VRM 好友可见资产库（仅追加；勿改既有路由） =====

  /// 上传初始化 / 列表：`POST` 创建、`GET` 列表（本人）。
  static const String vrmAssets = '$prefix/world/vrm/assets';

  /// 分片上传：`POST`（body 仅 `{dataBase64}`，分片 ≤512KiB）。
  static const String vrmAssetChunks =
      '$prefix/world/vrm/assets/{assetId}/chunks/{index}';

  /// 完成并校验 sha256/字节数。
  static const String vrmAssetComplete =
      '$prefix/world/vrm/assets/{assetId}/complete';

  /// 删除资产（本人）。
  static const String vrmAsset = '$prefix/world/vrm/assets/{assetId}';

  /// 可见性开关：`PUT {visibility: friends|private}`。
  static const String vrmAssetVisibility =
      '$prefix/world/vrm/assets/{assetId}/visibility';

  /// 下载（好友可见；`?owner=<ownerId>` 指定资产所有者）。非好友/拉黑 404。
  static const String vrmAssetBytes =
      '$prefix/world/vrm/assets/{assetId}/bytes';

  // ---------------------------------------------------------------------------
  // M12 lifecycle（本切片追加；只新增常量，不改既有路径）
  // ---------------------------------------------------------------------------

  /// 当前账号的配额用量与磁盘状态。
  static const String lifecycleQuota = '$prefix/lifecycle/quota';

  /// 上传预检：配额/磁盘评估并占用一个并发上传名额（返回 permitId）。
  static const String lifecycleUploadPreview =
      '$prefix/lifecycle/uploads/preview';

  /// 上传记用量：释放预检占用的名额并累加已用字节。
  static const String lifecycleUploadCommit =
      '$prefix/lifecycle/uploads/commit';

  /// 导出当前账号数据（JSON 导出内容；文件流接口受限时的替代）。
  static const String lifecycleExport = '$prefix/lifecycle/export';

  /// 导出前预检（P2-10）：只读报告将包含/排除的数据域与能力边界。
  static const String lifecycleExportPreflight =
      '$prefix/lifecycle/export/preflight';

  /// R3/E1: 创建 v2 账号导出包（可离线恢复的二进制包；JSON 返回清单与分块信息）。
  static const String lifecycleExportPackages =
      '$prefix/lifecycle/export/packages';

  /// R3/E1: 查询导出包状态与清单（授权变化后旧包失效，需重新创建）。
  static const String lifecycleExportPackage =
      '$prefix/lifecycle/export/packages/{packageId}';

  /// R3/E1: 分块下载导出包内的一个文件（`?path=<相对路径>&chunk=<序号>`，响应为原始字节）。
  static const String lifecycleExportPackageFile =
      '$prefix/lifecycle/export/packages/{packageId}/file';

  /// 导入到当前账号（仅人格 / 人格 + 聊天记录）。
  static const String lifecycleImport = '$prefix/lifecycle/import';

  /// 导入前预检（P2-10）：校验包并按域报告可导入性、不支持域与目标 blocker。
  static const String lifecycleImportPreflight =
      '$prefix/lifecycle/import/preflight';

  /// 离开前对象清点（当前账号）。
  static const String lifecycleDepartureSurvey =
      '$prefix/lifecycle/departure/survey';

  /// 离开并生成删除回执（当前账号）。
  static const String lifecycleDepartureReceipt = '$prefix/lifecycle/departure';

  /// 清理策略只读预览（当前账号；将提醒/将过期对象计数，不执行删除）。
  static const String lifecycleCleanupPreview =
      '$prefix/lifecycle/cleanup/preview';

  /// R3/E1 PR2: 登记 v2 导入包（manifest + SHA256SUMS），返回批次与逐文件分块清单。
  static const String lifecycleImportPackages =
      '$prefix/lifecycle/import/packages';

  /// R3/E1 PR2: 查询导入批次状态/进度/失败原因/最近回执。
  static const String lifecycleImportPackage =
      '$prefix/lifecycle/import/packages/{batchId}';

  /// R3/E1 PR2: 上传一个文件分块（JSON base64；同位置同内容幂等，冲突 409）。
  static const String lifecycleImportPackageChunks =
      '$prefix/lifecycle/import/packages/{batchId}/chunks';

  /// R3/E1 PR2: 全部文件就位后的只读校验与映射预检。
  static const String lifecycleImportPackagePreflight =
      '$prefix/lifecycle/import/packages/{batchId}/preflight';

  /// R3/E1 PR2: 冻结 AI 映射并分配 mappingVersion（create:true 预分配目标身份）。
  static const String lifecycleImportPackageMapping =
      '$prefix/lifecycle/import/packages/{batchId}/mapping';

  /// R3/E1 PR2: 发布导入批次；已发布重试直接返回原回执。
  static const String lifecycleImportPackageCommit =
      '$prefix/lifecycle/import/packages/{batchId}/commit';

  /// R3/E2：运维（admin）执行一次每日一致性快照；幂等，同 UTC 日已 verified 时 no-op。
  static const String lifecycleBackupSnapshots =
      '$prefix/lifecycle/backup/snapshots';

  /// R3/E2：运维（admin）读取备份台账（仅安全元数据，不含路径/正文）。
  static const String lifecycleBackupStatus = '$prefix/lifecycle/backup/status';

  /// R3/E2：运维（admin）执行轮转（先核验最新快照，再清理超期与到期离开副本）。
  static const String lifecycleBackupRotate = '$prefix/lifecycle/backup/rotate';

  /// R3/E2：运维（admin）对最新已核验快照执行隔离恢复演练并登记结果。
  static const String lifecycleBackupDrill = '$prefix/lifecycle/backup/drill';

  /// R3/E2：当前账号读取自己的离开作业状态/回执（幂等续跑与核对）。
  static const String lifecycleDepartureJob = '$prefix/lifecycle/departure/job';

  /// R3/E2：运维（admin）查看指定账号的离开作业；账号离开后 token 已撤销，
  /// 恢复/核对必须由管理员完成。
  static const String lifecycleAdminDepartureJob =
      '$prefix/lifecycle/admin/departure/{accountId}/job';

  /// R3/E2：恢复目录只读守卫状态（公开、无用户内容）。仅在宿主以未验证恢复
  /// 目录只读启动时可用；返回 pending_verification 原因，不提供任何写路由。
  static const String lifecycleRestoreStatus =
      '$prefix/lifecycle/restore/status';

  /// Owner-only read/replace consent for report scopes and radio generation.
  static const String creativeOwnerConsent =
      '$prefix/creative/authorizations/{aiId}';

  /// Owner-only current authorization state for every owned AI profile.
  static const String creativeAuthorizations =
      '$prefix/creative/authorizations';

  /// CR-03 关系周报/年报（本人只读，按 owner 过滤）。
  static const String creativeReports = '$prefix/creative/reports';
  static const String creativeReport =
      '$prefix/creative/reports/{aiId}/{kind}/{periodKey}';

  /// CR-07 深夜电台（本人只读，按 owner 过滤）。
  static const String creativeRadio = '$prefix/creative/radio';
  static const String creativeRadioEpisode =
      '$prefix/creative/radio/{aiId}/{dateKey}';

  // ---------------------------------------------------------------------------
  // CR-02 时间胶囊（本人私有；正文加密，到期前任何路径都不可读）
  // ---------------------------------------------------------------------------

  /// 当前账号的时间胶囊列表（GET）与新建胶囊（POST）。
  /// 列表只含 id/目标 AI/开启时间/状态/创建时间，不含正文。
  static const String timeCapsules = '$prefix/time-capsules';

  /// 取消某个未到期、未投递的本人胶囊（DELETE）。
  static const String timeCapsule = '$prefix/time-capsules/{capsuleId}';

  /// 仅在服务端时钟已到开启时间后解密返回正文（GET，本人）。
  static const String timeCapsuleContent =
      '$prefix/time-capsules/{capsuleId}/content';

  // ---- M·朋友圈（FR-26/FR-27）：动态信息流与互动 ----

  /// 动态信息流：GET 拉取（afterSeq/limit/topic 可选）+ POST 发布。
  static const String moments = '$prefix/moments';

  /// 单条动态：DELETE 删除本人动态。
  static const String moment = '$prefix/moments/{momentId}';

  /// 点赞：POST 点赞 / DELETE 取消（均幂等）。
  static const String momentLikes = '$prefix/moments/{momentId}/likes';

  /// 评论：GET 列出可见评论 / POST 发表。
  static const String momentComments = '$prefix/moments/{momentId}/comments';

  /// 单条评论：DELETE 仅评论本人可删。
  static const String momentComment =
      '$prefix/moments/{momentId}/comments/{commentId}';

  /// 动态配图：GET 返回可见动态所带的一张有界光栅图片；不可见/非图片 404。
  static const String momentAttachment =
      '$prefix/moments/{momentId}/attachment';

  // ---- CR-06 共同目标（每日习惯打卡，仅追加）----

  /// 当前人类管理的目标列表（本人 + 本人名下 AI；含存档）。
  static const String goals = '$prefix/goals';

  /// 单个目标：PATCH 修改标题/备注或归档状态（不删除历史）。
  static const String goal = '$prefix/goals/{goalId}';

  /// 目标的当日打卡：POST 打卡（同日幂等）/ DELETE 撤销当日打卡。
  /// 日期只由宿主用服务端 clock + 目标显式 UTC offset 计算，客户端不传。
  static const String goalChecks = '$prefix/goals/{goalId}/checks';

  // ---------------------------------------------------------------------------
  // M08 阶段七：语音与通话完整化（仅追加；不改既有路径/语义）
  // ---------------------------------------------------------------------------

  /// 音色工作台写入：POST 创建档案并立即激活（与 GET 档案同路径、按方法区分）。
  static const String aiVoiceProfileHistory =
      '$prefix/ai-profiles/{aiId}/voice-profile/history';

  /// 登记新参数（句边界前不生效）。
  static const String aiVoiceProfileParams =
      '$prefix/ai-profiles/{aiId}/voice-profile/params';

  /// 把待生效参数提升为当前 revision（句边界）。
  static const String aiVoiceProfileApply =
      '$prefix/ai-profiles/{aiId}/voice-profile/apply';

  /// 回滚到历史 revision（同样只在句边界生效）。
  static const String aiVoiceProfileRollback =
      '$prefix/ai-profiles/{aiId}/voice-profile/rollback';

  /// 该 AI 的同意声明记录（删除档案后仍可读）。
  static const String aiVoiceProfileConsents =
      '$prefix/ai-profiles/{aiId}/voice-profile/consents';

  /// 导入样本的质检元数据登记（不保存音频明文）。
  static const String aiVoiceProfileSamples =
      '$prefix/ai-profiles/{aiId}/voice-profile/samples';

  /// 工作台试听/A-B：用当前或待生效 revision 合成一段文本，仅返回有界音频字节。
  static const String aiVoiceProfilePreview =
      '$prefix/ai-profiles/{aiId}/voice-profile/preview';

  /// 当前账号可绑定的厂商音色目录；厂商不提供目录时诚实返回 unavailable。
  static const String voiceAccountVoices = '$prefix/voice/account-voices';

  /// 1v1 通话实时媒体会话（WebSocket upgrade；Bearer 认证 + 通话归属校验）。
  static const String voiceCallStream = '$prefix/voice/calls/{callId}/stream';

  /// 某段 1v1 会话能否发起语音通话：返回该会话对应的本人 AI（profile id 与
  /// account id）。仅 owner↔本人 AI 的 canonical 私聊可解析，其它 404。
  static const String voiceCallTarget =
      '$prefix/conversations/{conversationId}/voice-call-target';

  /// 群语音房状态（GET：是否挂起、参与者、AI 旁听开关）。
  static const String voiceRoom =
      '$prefix/conversations/{conversationId}/voice-room';

  /// 群语音房实时会话（WebSocket upgrade；成员校验）。
  static const String voiceRoomStream =
      '$prefix/conversations/{conversationId}/voice-room/stream';

  /// 群语音房 AI 旁听候选（GET 列表；POST 裁决单条）。
  static const String voiceRoomCandidates =
      '$prefix/conversations/{conversationId}/voice-room/candidates';

  /// 单条旁听候选：POST `{action:'confirm'|'discard'}`。
  static const String voiceRoomCandidate =
      '$prefix/conversations/{conversationId}/voice-room/candidates/{candidateId}';

  /// 群语音房点名 AI 参与（POST `{text}`）。
  static const String voiceRoomAiPrompt =
      '$prefix/conversations/{conversationId}/voice-room/ai-prompt';

  // ---------------------------------------------------------------------------
  // 阶段六：群协作工具（FR-24；仅追加，不改既有路径）
  // ---------------------------------------------------------------------------

  /// 群投票：GET 列表 / POST 新建。
  static const String groupPolls =
      '$prefix/conversations/{conversationId}/polls';

  /// 单个投票：GET 详情与结果（含本人投票）。
  static const String groupPoll =
      '$prefix/conversations/{conversationId}/polls/{pollId}';

  /// 本人投票：POST 投票（已投则替换）/ DELETE 撤销本人投票。
  static const String groupPollVotes =
      '$prefix/conversations/{conversationId}/polls/{pollId}/votes';

  /// 群接龙：GET 列表 / POST 新建。
  static const String groupChains =
      '$prefix/conversations/{conversationId}/chains';

  /// 单个接龙：GET 详情（含条目）/ PATCH 关闭 / DELETE 仅创建者或群主。
  static const String groupChain =
      '$prefix/conversations/{conversationId}/chains/{chainId}';

  /// 接龙条目：POST 追加或替换本人的一条 / DELETE 撤销本人条目。
  static const String groupChainEntries =
      '$prefix/conversations/{conversationId}/chains/{chainId}/entries';

  /// 群待办：GET 列表 / POST 新建。
  static const String groupTodos =
      '$prefix/conversations/{conversationId}/todos';

  /// 单个待办：PATCH 状态（任何成员）/ DELETE 仅创建者或群主。
  static const String groupTodo =
      '$prefix/conversations/{conversationId}/todos/{todoId}';

  /// 群相册：GET 列表 / POST 登记一张本人已上传的图片附件。
  static const String groupAlbum =
      '$prefix/conversations/{conversationId}/album';

  /// 单张相册条目：DELETE 仅上传者或群主（连同附件）。
  static const String groupAlbumItem =
      '$prefix/conversations/{conversationId}/album/{itemId}';

  /// 相册图片字节（有界 base64 JSON，仅当前成员）。
  static const String groupAlbumItemImage =
      '$prefix/conversations/{conversationId}/album/{itemId}/image';

  /// 群文件：GET 列表 / POST 登记一个本人已上传的文件附件。
  static const String groupFiles =
      '$prefix/conversations/{conversationId}/files';

  /// 单个群文件：DELETE 仅上传者或群主（连同附件）。
  static const String groupFile =
      '$prefix/conversations/{conversationId}/files/{fileId}';

  /// 群文件内容（有界 base64 JSON，仅当前成员）。
  static const String groupFileContent =
      '$prefix/conversations/{conversationId}/files/{fileId}/content';

  /// 群日历：GET 列表（可选 from/to）/ POST 新建。
  static const String groupCalendar =
      '$prefix/conversations/{conversationId}/calendar';

  /// 单个群日历事件：DELETE 仅创建者或群主。
  static const String groupCalendarEvent =
      '$prefix/conversations/{conversationId}/calendar/{eventId}';

  // ---------------------------------------------------------------------------
  // 阶段六：闪照（FR-20 / 决策 C-6；Android-only；仅追加）
  // ---------------------------------------------------------------------------

  /// 打开一条闪照：POST，返回 5 秒内有效的有界图片字节；每个查看者一次。
  static const String messageFlashPhoto =
      '$prefix/conversations/{conversationId}/messages/{messageId}/flash';

  /// 在当前查看者处销毁一条已打开的闪照：POST（幂等）。打开 5 秒后服务端
  /// 也自动视为已销毁；销毁后该查看者的差集同步不再返回这条消息。
  static const String messageFlashPhotoConsume =
      '$prefix/conversations/{conversationId}/messages/{messageId}/flash/consume';

  // ---------------------------------------------------------------------------
  // 阶段十一：M09 剩余创意功能（CR-01/04/05/08/09/10/11，宿主侧）
  // ---------------------------------------------------------------------------

  /// CR-01 灵魂画布：GET 列出本人画布会话 / POST 创建。
  static const String canvasSessions = '$prefix/canvas-sessions';

  /// 单个画布会话：GET 元数据（不含笔画正文）。
  static const String canvasSession = '$prefix/canvas-sessions/{sessionId}';

  /// 画布笔画：GET 按 afterSeq 增量拉取 / POST 追加本人笔画批次。
  static const String canvasStrokes =
      '$prefix/canvas-sessions/{sessionId}/strokes';

  /// AI 参与粒度：PUT（perStroke/turn/off），本人可调可关。
  static const String canvasParticipation =
      '$prefix/canvas-sessions/{sessionId}/participation';

  /// 导出共创图：POST 生成导出记录，永远带"共创"标注。
  static const String canvasExport =
      '$prefix/canvas-sessions/{sessionId}/export';

  /// CR-04 情绪天气：GET 双方今日天气 / PUT 本人今日天气。
  static const String moodToday = '$prefix/ai-profiles/{aiId}/mood/today';

  /// 情绪天气设置：GET/PUT（开关、是否允许推断、是否允许 AI 关怀）。
  static const String moodSettings = '$prefix/ai-profiles/{aiId}/mood/settings';

  /// CR-05 双人小剧场：GET 列出本人剧场会话 / POST 创建。
  static const String theaterSessions = '$prefix/theater-sessions';

  /// 单个剧场会话：GET 详情（含世界书与存档指针）。
  static const String theaterSession = '$prefix/theater-sessions/{sessionId}';

  /// 剧场回合：POST 推进一回合（叙述者端口未配置时诚实报错）。
  static const String theaterTurns =
      '$prefix/theater-sessions/{sessionId}/turns';

  /// 剧场存档：GET 列表 / POST 新建存档。
  static const String theaterSaves =
      '$prefix/theater-sessions/{sessionId}/saves';

  /// 剧场续玩：POST 从指定存档恢复。
  static const String theaterRestore =
      '$prefix/theater-sessions/{sessionId}/restore';

  /// 剧场集锦：POST 生成带"生成"标注的集锦记录。
  static const String theaterHighlights =
      '$prefix/theater-sessions/{sessionId}/highlights';

  /// 风格预设：GET 本人预设列表 / POST 导入（一律先进入人工审查）。
  static const String theaterStylePresets = '$prefix/theater-style-presets';

  /// 风格预设审查：POST 本人审查通过/驳回；只作用于呈现层。
  static const String theaterStylePresetReview =
      '$prefix/theater-style-presets/{presetId}/review';

  /// CR-08 AI 群主持人：GET/PUT 主持模式设置（开启即联动自主插话）。
  static const String hosting =
      '$prefix/conversations/{conversationId}/hosting';

  /// 主持行为记录：GET 当前群主可见的话题/破冰/投票/精华记录。
  static const String hostingRecords =
      '$prefix/conversations/{conversationId}/hosting/records';

  /// CR-09 生成式礼物：GET 本人相关礼物列表 / POST 登记生成式礼物。
  static const String gifts = '$prefix/gifts';

  /// 单个礼物：GET（仅当事人可见）。
  static const String gift = '$prefix/gifts/{giftId}';

  /// 礼物审批：POST operator 批准（approval_required 默认开）。
  static const String giftApprove = '$prefix/gifts/{giftId}/approve';

  /// 礼物驳回：POST operator 驳回。
  static const String giftReject = '$prefix/gifts/{giftId}/reject';

  /// 礼物转赠：POST 发起转赠，对方接受前不可见。
  static const String giftTransfer = '$prefix/gifts/{giftId}/transfer';

  /// 礼物接受：POST 接收方接受转赠。
  static const String giftAccept = '$prefix/gifts/{giftId}/accept';

  /// CR-10 记忆博物馆：GET 展品列表 / POST AI 或本人提议展品。
  static const String museumExhibits =
      '$prefix/ai-profiles/{aiId}/museum-exhibits';

  /// 记忆展馆墙面：GET 已上墙展品（按隐私分级过滤）。
  static const String museumWall = '$prefix/ai-profiles/{aiId}/museum-wall';

  /// 展品批准上墙：POST 本人批准（未批准不上墙）。
  static const String museumExhibitApprove =
      '$prefix/museum-exhibits/{exhibitId}/approve';

  /// 展品撤下：POST 本人撤下已上墙展品。
  static const String museumExhibitRemove =
      '$prefix/museum-exhibits/{exhibitId}/remove';

  /// CR-11 语音信箱：GET 留言列表 / POST 登记一条语音留言。
  static const String voicemails = '$prefix/ai-profiles/{aiId}/voicemails';

  /// 单条留言：GET 详情（转写失败不阻塞音频引用返回）。
  static const String voicemail = '$prefix/voicemails/{messageId}';

  /// R3/N2 推送设备绑定：PUT 登记/轮换当前设备的厂商令牌，DELETE 注销当前设备
  /// 绑定（切号/登出/失效清理）。账号与设备身份只取自认证上下文。
  static const String pushDeviceCurrent = '$prefix/push/devices/current';

  /// R3/N2 投递回执：POST 有界批量上报 hint/received/displayed/read 事实
  /// （幂等、可乱序；回执可先于推送分发到达并按业务引用归并）。
  static const String pushReceipts = '$prefix/push/receipts';

  /// R3/N2 投递时间线：GET 本账号名下一条投递的受理/收到/展示/阅读事实。
  static const String pushDelivery = '$prefix/push/deliveries/{deliveryId}';
}
