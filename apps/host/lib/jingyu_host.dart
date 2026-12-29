/// 鲸言鲸语宿主应用装配。
///
/// [buildHost] 是唯一的装配入口：根入口只编排各领域 composer 与扁平模块
/// 顺序；新服务放入对应 composer，新模块在 [defaultModules] 追加其实例。
library;

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';

import 'src/accounts/accounts_store.dart';
import 'src/accounts/db_authenticator.dart';
import 'src/accounts/password_hasher.dart';
import 'src/composition/agent_modules.dart';
import 'src/composition/attention_modules.dart';
import 'src/composition/brain_modules.dart';
import 'src/composition/companion_modules.dart';
import 'src/composition/conversation_modules.dart';
import 'src/composition/creative_modules.dart';
import 'src/composition/identity_modules.dart';
import 'src/composition/image_producer_module.dart';
import 'src/composition/image_producers.dart';
import 'src/composition/image_vision_modules.dart';
import 'src/composition/lifecycle_modules.dart';
import 'src/composition/life_modules.dart';
import 'src/composition/migration_plan.dart';
import 'src/composition/models_modules.dart';
import 'src/composition/organism_modules.dart';
import 'src/references/content_ref_backfill.dart';
import 'src/brain/owner_direct_history.dart';
import 'src/composition/owner_about_me_context_adapter.dart';
import 'src/composition/owner_direct_turns_module.dart';
import 'src/composition/owner_direct_turns_service.dart';
import 'src/composition/document_module.dart';
import 'src/composition/document_delivery_module.dart';
import 'src/composition/document_delivery_service.dart';
import 'src/composition/owner_history_context_adapter.dart';
import 'src/composition/platform_modules.dart';
import 'src/composition/restore_read_only_module.dart';
import 'src/composition/voice_modules.dart';
import 'src/lifecycle/restore_data_dir_guard.dart';
import 'src/push/push_gateway.dart';

import 'src/storage/image_vision_ports.dart';
import 'src/config.dart';
import 'message_event_publisher.dart';
import 'src/messages/messages_module.dart';
import 'src/messages/legacy_seq_gap_backfill.dart';
import 'src/messages/blind_index.dart';
import 'src/ai/context/short_term_p2.dart';
import 'src/ai/memory/kurolace_assets.dart';
import 'src/ai/memory/kurolace_runtime.dart';
import 'src/ai/memory/memory_recall_maintenance_module.dart';
import 'src/stream/stream_hub.dart';
import 'src/world/sync.dart';
import 'src/system/system_module.dart';
import 'src/voice/doubao_voice_config.dart';
import 'src/voice/voice_rooms.dart';
import 'src/voice/voice_stream.dart';

export 'src/brain/brain_content.dart';
export 'src/storage/durable_task_store.dart';
export 'src/storage/durable_task_migrations.dart';
export 'src/storage/storage_upgrader.dart';
export 'src/storage/upgrade_migrations.dart';
export 'src/app_update/app_release.dart';
export 'src/app_update/app_release_response.dart';
export 'src/app_update/app_update_module.dart';
export 'src/app_update/directory_app_release_store.dart';
export 'src/brain/brain_liveness_settings.dart';
export 'src/brain/brain_module.dart';
export 'src/brain/owner_reply_liveness.dart';
export 'src/ai/life/life_module.dart';
export 'src/ai/context/organism_instance_ports.dart';
export 'src/ai/organism/organism_action_preference_store.dart';
export 'src/ai/organism/organism_instance_service.dart';
export 'src/ai/organism/organism_module.dart';
export 'src/ai/organism/organism_state_head_store.dart';
export 'src/ai/organism/organism_state_migrations.dart';
export 'src/ai/organism/organism_storage_upgrade.dart';
export 'src/ai/organism/organism_store_support.dart';
export 'src/ai/life/life_persona_sync.dart';
export 'src/ai/life/life_rules.dart';
export 'src/ai/life/life_service.dart';
export 'src/audit/audit_log.dart';
export 'src/accounts/accounts_module.dart';
export 'src/accounts/db_authenticator.dart';
export 'src/push/push_gateway.dart';
export 'src/push/push_migrations.dart';
export 'src/push/push_module.dart';
export 'src/push/push_service.dart';
export 'src/agent_execution/agent_execution_lease.dart';
export 'src/agent_execution/agent_execution_module.dart';
export 'src/agent_history/agent_history_models.dart';
export 'src/agent_history/agent_history_module.dart';
export 'src/agent_history/agent_history_service.dart';
export 'src/agent_history/agent_usage_report.dart';
export 'src/owner_files/agent_owner_file_routes.dart';
export 'src/owner_files/agent_owner_files.dart';
export 'src/owner_files/owner_files_module.dart';
export 'src/config.dart';
export 'src/creative/capsules/time_capsule_service.dart';
export 'src/creative/capsules/time_capsules_module.dart';
export 'src/creative/canvas/canvas_migrations.dart';
export 'src/creative/canvas/canvas_models.dart';
export 'src/creative/canvas/canvas_module.dart';
export 'src/creative/canvas/canvas_service.dart';
export 'src/creative/voicemail/voicemail_migrations.dart';
export 'src/creative/voicemail/voicemail_module.dart';
export 'src/creative/voicemail/voicemail_service.dart';
export 'src/creative/mood/mood_migrations.dart';
export 'src/creative/mood/mood_module.dart';
export 'src/creative/mood/mood_service.dart';
export 'src/creative/hosting/hosting_migrations.dart';
export 'src/creative/hosting/hosting_module.dart';
export 'src/creative/hosting/hosting_service.dart';
export 'src/creative/gifts/gifts_migrations.dart';
export 'src/creative/gifts/gifts_module.dart';
export 'src/creative/gifts/gifts_service.dart';
export 'src/creative/museum/museum_migrations.dart';
export 'src/creative/museum/museum_module.dart';
export 'src/creative/museum/museum_service.dart';
export 'src/creative/theater/theater_migrations.dart';
export 'src/creative/theater/theater_models.dart';
export 'src/creative/theater/theater_module.dart';
export 'src/creative/theater/theater_service.dart';
export 'src/http_server.dart';
export 'message_event_publisher.dart';
export 'src/messages/message_store.dart';
export 'src/messages/messages_module.dart';
export 'src/messages/legacy_seq_gap_backfill.dart';
export 'src/messages/message_seq_gap_migrations.dart';
export 'src/stream/stream_hub.dart';
export 'src/moments/moments_migration.dart';
export 'src/references/content_ref_backfill.dart';
export 'src/references/content_references.dart';
export 'src/references/reference_migrations.dart';
export 'src/moments/moments_module.dart';
export 'src/moments/moments_service.dart';
export 'src/security/url_guard.dart';
export 'src/creative/goals/goal_migrations.dart';
export 'src/creative/goals/goal_service.dart';
export 'src/creative/goals/goals_module.dart';
export 'src/creative/sticky/sticky_migrations.dart';
export 'src/creative/sticky/sticky_module.dart';
export 'src/creative/sticky/sticky_observer.dart';
export 'src/creative/sticky/sticky_service.dart';
export 'src/ai/companion/about_me.dart';
export 'src/ai/companion/commitments.dart';
export 'src/ai/companion/companion_migrations.dart';
export 'src/ai/companion/companion_module.dart';
export 'src/ai/companion/diary.dart';
export 'src/ai/companion/image_approval.dart';
export 'src/ai/companion/proposal_inbox.dart';
export 'src/composition/image_producer_module.dart';
export 'src/composition/image_producers.dart';
export 'src/system/system_module.dart';
export 'src/voice/doubao_asr_adapter.dart';
export 'src/voice/doubao_tts_adapter.dart';
export 'src/voice/doubao_voice_config.dart';
export 'src/voice/voice_gateway.dart';
export 'src/voice/voice_module.dart';

/// 已装配好的宿主。
class Host {
  Host._(
    this.registry,
    this.pipeline,
    this.auth, {
    this.voiceStreams,
    this.streams,
  });

  final Registry registry;
  final Pipeline pipeline;
  final AccountsDomain auth;

  /// 语音实时会话（WebSocket）承载层；没有装配语音会话模块时为 null。
  final VoiceStreamServer? voiceStreams;

  /// 普通消息与 AI 回复增量的实时事件流（`Routes.stream`）承载层。
  final StreamHub? streams;

  Future<List<Object>> shutdown() async {
    await streams?.close();
    return registry.shutdown();
  }
}

/// 默认模块顺序是对外装配契约。领域服务由 composers 构造，这里只保留一个
/// 可变的扁平列表，调用方仍可替换具体模块或调整顺序后交给 [buildHost]。
List<HostModule> defaultModules(
  HostConfig config,
  Clock clock, {
  DoubaoVoiceVendorConfig? voiceVendor,
  MessageEventPublisher? eventPublisher,
  PushGatewayRegistry? pushGateways,
  Duration? pushExecutorInterval,
  PasswordHasher? passwordHasher,
  Map<String, String> environment = const <String, String>{},
}) {
  final vendor = prepareVoice(voiceVendor);

  // Account/member revocation is a runtime callback. It must not dereference
  // this slot until the voice composer below has assigned the real room service.
  late final VoiceRoomService voiceRooms;
  final platform = composePlatform((
    config: config,
    clock: clock,
    migrations: defaultMigrationPlan(),
    onAccountRevoked: (accountId) => voiceRooms.revokeAccount(accountId),
    hasher: passwordHasher,
  ));
  // 图片接受戳晚于消息模块装配：先建槽位，图片模块就绪后回填。
  final imageStamperSlot = ImageSourceStamperSlot();
  // PR-2B 短期 P2 投影：模型/回复链路先建，生活模块装配时回填 reader。
  final shortTermP2 = ShortTermP2Slot();
  final conversation = composeConversation((
    storage: platform.storage,
    clock: clock,
    dataDir: config.dataDir,
    auth: platform.auth,
    onMemberRemoved: (conversationId, accountId) => voiceRooms.revokeMember(
      conversationId: conversationId,
      accountId: accountId,
    ),
    imageStamper: imageStamperSlot,
    pushGateways: pushGateways,
    pushExecutorInterval: pushExecutorInterval,
    organismWorldProjection: config.organismWorldProjection,
  ));
  // PR-2C-3：注意力闭环与在场证据由组合根统一装配（世界动作服务 + 账本投影 +
  // 既有 organism_events 决定账本；零迁移、零活动启动/恢复接口）。
  final attention = composeAttention((
    database: platform.storage.database,
    clock: clock,
    actions: conversation.actionService,
    projection: conversation.worldActionProjection,
  ));
  final models = composeModels(
    (
      workerExecutable: config.modelWorkerExecutable,
      workerPath: config.modelWorkerPath,
      database: platform.storage.database,
      cipher: platform.storage.cipher,
      clock: clock,
      urlGuard: platform.urlGuard,
      imageAttachments: (
        initiateUpload: conversation.attachments.initiateUpload,
        uploadChunk: conversation.attachments.uploadChunk,
        completeUpload: conversation.attachments.completeUpload,
        abortUpload: conversation.attachments.abortUpload,
        deleteAttachment: conversation.attachments.deleteAttachment,
        readImageBytes:
            ({
              required String ownerAccountId,
              required String attachmentId,
            }) async => (await conversation.attachments.readOwnImageContent(
              ownerAccountId: ownerAccountId,
              attachmentId: attachmentId,
            )).map((content) => (mime: content.mime, bytes: content.bytes)),
      ),
      references: conversation.references,
      shortTermP2: shortTermP2,
    ),
    imageFriendEligibility: conversation.imageFriendEligibility,
    imageFriendConversation: conversation.imageFriendConversation,
    imageDelivery: conversation.imageDelivery,
  );
  final identity = composeIdentity((
    storage: platform.storage,
    clock: clock,
    auth: platform.auth,
    // 直连 canonical 消息的搜索 token 与普通私聊同源：复用同一盲索引的分词
    // 与 HMAC，直连轮次因此可被 P1-3 历史词法通道命中。
    textHmacs: (text) =>
        conversation.blindIndex.tokenHmacs(BlindIndexService.tokensFor(text)),
  ));
  // 本地 Kurolace 运行时由组合根共享：语义记忆排序与召回语义通道（512 维）
  // 使用同一份模型；模型缺失时语义通道诚实关闭，绝不改走远程 Provider。
  final kurolaceRoot = resolveKurolaceAssetRoot();
  final kurolaceRuntime = KurolaceRuntime(
    embedModelDir: '$kurolaceRoot/kurolace-embed-small-zh-v1.1',
    rerankerModelDir: '$kurolaceRoot/kurolace-reranker-tiny-zh-v1',
  );
  final agent = composeAgent((
    storage: platform.storage,
    clock: clock,
    auth: platform.auth,
    attachments: conversation.attachments,
    references: conversation.references,
    kurolaceRuntime: kurolaceRuntime,
  ));
  final companion = composeCompanion((
    storage: platform.storage,
    clock: clock,
    auth: platform.auth,
    moments: conversation.moments,
    attachments: conversation.attachments,
    runtime: models.runtime,
    kurolaceRuntime: kurolaceRuntime,
    organismCommitmentProjection: config.organismCommitmentProjection,
  ));
  final imageVision = composeImageVision((
    storage: platform.storage,
    clock: clock,
    auth: platform.auth,
    attachments: conversation.attachments,
  ));
  imageStamperSlot.stamper = imageVision.service.stampInTx;
  // AC-12 producers are only assembled when the image-generation attachment
  // port exists; no silent provider dispatch happens without it.
  final imageGenerationForOwner = models.imageGenerationForOwner;
  final imageProducers = imageGenerationForOwner == null
      ? null
      : ImageProducerService(
          database: platform.storage.database,
          clock: clock,
          generationForOwner: imageGenerationForOwner,
          delivery: conversation.imageDeliveryService,
          approvals: companion.imageApprovals.create,
        );
  // R3/G4b bound-private-chat write-back: canonical messages, reply pairing,
  // versioned artifact delivery and idempotent receipts share one transaction.
  // R3/G7 PR2: the shared execution-right lease fences result submission too.
  final executionLease = agent.executionLease;
  final ownerDirectTurns = OwnerDirectTurnsService(
    database: platform.storage.database,
    messages: conversation.messages,
    attachments: conversation.attachments,
    references: conversation.references,
    executionLease: executionLease,
  );
  // R3/D2 separate send-to-conversation approval + G4b-compatible delivery:
  // owner-only decisions bound to target/version/digest/auth revision, then an
  // AI file message reusing agent_artifact_versions/receipts for dedupe.
  final documentDelivery = DocumentDeliveryService(
    database: platform.storage.database,
    documents: agent.documents,
    attachments: conversation.attachments,
    messages: conversation.messages,
    references: conversation.references,
    publisher: eventPublisher,
    executionLease: executionLease,
  );
  final brain = composeBrain((
    storage: platform.storage,
    clock: clock,
    runtime: models.runtime,
    budgetGate: models.budgetGate,
    statelessChat: models.statelessChat,
    messages: conversation.messages,
    blindIndex: conversation.blindIndex,
    levels: identity.levels,
    preferences: companion.preferences,
    memoryNotes: companion.memoryNotes,
    autoMemory: companion.autoMemory,
    semanticMemory: companion.semanticMemory,
    aboutMeContext: aboutMeContextPortFor(companion.aboutMeContext),
    historyContext: historyContextPortFor(companion.historyContext),
    history: OwnerDirectHistory(
      cipher: platform.storage.cipher,
      references: conversation.references,
    ),
    imageVision: imageVision.service,
    stickyObserver: companion.stickyObserver,
    publisher: eventPublisher,
    shortTermP2: shortTermP2,
    attention: attention.loop,
    // Shared local Kurolace runtime: ordinary S2 recall now runs the same
    // local-only semantic channels as the agent path (missing model => lexical).
    kurolaceRuntime: kurolaceRuntime,
    // Recall preset limits are resolved by #398 (recall-presets); until it is
    // merged the calibrated production defaults apply.
    recallLimits: null,
  ));
  final life = composeLife((
    storage: platform.storage,
    clock: clock,
    runtime: models.runtime,
    messages: conversation.messages,
    presence: conversation.presence,
    journeys: conversation.journeys,
    actions: conversation.actionService,
    organismCommitmentProjection: config.organismCommitmentProjection,
    organismLifeProjection: config.organismLifeProjection,
    shortTermP2: shortTermP2,
    activityEvidence: attention.evidence,
    worldActions: conversation.worldActionProjection,
    attentionDecisions: attention.journal,
  ));
  final creative = composeCreative((
    storage: platform.storage,
    clock: clock,
    auth: platform.auth,
    messages: conversation.messages,
  ));
  final voice = composeVoice((
    storage: platform.storage,
    clock: clock,
    runtime: models.runtime,
    statelessChat: models.statelessChat,
    messages: conversation.messages,
    auth: platform.auth,
    vendor: vendor,
  ));
  voiceRooms = voice.voiceRooms;
  final lifecycle = composeLifecycle((
    storage: platform.storage,
    clock: clock,
    dataDir: config.dataDir,
    environment: environment,
    messages: conversation.messages,
    conversations: conversation.conversations,
    direct: conversation.direct,
    membership: conversation.membership,
    references: conversation.references,
    attachments: conversation.attachments,
    downloads: conversation.downloads,
    vrm: conversation.vrmModule.assets,
  ));

  // 有机体 O6：实例状态头、初始化回执、动作偏好与撤权/版本存储；追加在末尾，
  // 不改变既有模块顺序与启动时序。跨域授权读取由组合根适配。
  final organism = composeOrganism((
    database: platform.storage.database,
    clock: clock,
    autoRun: true,
    batchSize: 64,
  ));

  return [
    platform.systemModule,
    platform.storageModule,
    platform.accountsModule,
    platform.adminAuditModule,
    platform.adminUsageModule,
    conversation.messagesModule,
    conversation.attachmentsModule,
    conversation.socialModule,
    conversation.groupToolsModule,
    conversation.momentsModule,
    MessageSeqGapUpgradeModule(backfill: conversation.seqGapBackfill),
    ReferenceUpgradeModule(backfill: conversation.referenceBackfill),
    conversation.worldModule,
    models.modelsModule,
    // R3/G8: server-Agent execution is retired. owner_files stays normal
    // business, history/usage is read-only, and G7 lease/operation routes are
    // mounted independently with no broker, scheduler or recovery.
    ...agent.modules,
    MemoryRecallMaintenanceModule(agent.recallMaintenance),
    voice.voiceModule,
    voice.voiceSessionsModule,
    identity.socialLevelModule,
    brain.groupRulesModule,
    brain.ownerAiReplyStatusModule,
    companion.ownerReplyPreferencesModule,
    companion.ownerMemoryNotesModule,
    companion.ownerAutoMemoryModule,
    companion.ownerSemanticMemoryModule,
    companion.ownerHistoryBackfillModule,
    companion.ownerAboutMeContextModule,
    companion.ownerMemoryLibraryModule,
    companion.ownerConversationSummaryModule,
    companion.ownerVisibilityModule,
    companion.ownerNoReplyModule,
    companion.ownerMemeLibraryModule,
    companion.ownerHistoryContextModule,
    companion.ownerRecallAuthorizationModule,
    companion.ownerDiaryMaterialModule,
    imageVision.module,
    companion.companionModule,
    companion.stickyNoteModule,
    brain.brainLivenessModule,
    identity.androidPrivateChatModule,
    life.ownerRuleGreetingModule,
    life.ownerModelProactiveModule,
    identity.personaModule,
    life.lifeModule,
    if (imageProducers != null) ImageProducerModule(imageProducers),
    creative.creativeAuthorizationModule,
    creative.goalsModule,
    creative.reportsModule,
    creative.radioModule,
    creative.timeCapsulesModule,
    creative.canvasModule,
    creative.voicemailModule,
    creative.moodModule,
    creative.hostingModule,
    creative.giftsModule,
    creative.museumModule,
    creative.theaterModule,
    lifecycle,
    // 应用内更新：只读安装包目录，放在末尾，不影响既有模块顺序与启动时序。
    platform.appUpdateModule,
    // v2.1 E8：VRM 好友可见资产库（独立模块，追加在末尾，勿改 world_module/stream_hub）。
    conversation.vrmModule,
    // R3/G4b：绑定私聊写回与交付幂等，追加在末尾，不改既有模块顺序。
    OwnerDirectTurnsModule(ownerDirectTurns, publisher: eventPublisher),
    // R3/D2：本人文档卡片与不可变版本只读路由（创建走 create_document 工具，
    // 字节经 A2 content-refs 下载），追加在末尾，不改既有模块顺序。
    DocumentModule(agent.documents),
    // R3/D2：发送至会话的单独审批与文件交付（流式 >512KiB、首分享 v2、G4b 去重）。
    DocumentDeliveryModule(documentDelivery),
    // R3/N2：系统推送设备绑定、投递时间线与 M1 推送分发目的地，追加在末尾，
    // 不改既有模块顺序。
    conversation.pushModule,
    // 有机体 O6：追加在末尾，不重排既有模块。
    organism.module,
    platform.clientDiagnosticsModule,
  ];
}

/// 装配并启动宿主（不监听端口）。
///
/// [environment] 只用于读取本机语音厂商配置的显式环境变量覆盖；测试可注入。
/// 配置无效/缺失只报告不含密钥的简短原因，不阻塞宿主启动。
Future<Host> buildHost({
  HostConfig config = const HostConfig(),
  Clock clock = const SystemClock(),
  List<HostModule>? modules,
  void Function(Object error, StackTrace stack)? onError,
  Map<String, String> environment = const <String, String>{},
  void Function(String reason)? onVoiceConfigWarning,
}) async {
  // R3/E2：恢复目录守卫。带恢复标记但尚未通过最终验证的数据目录绝不打开数据库、
  // 不启动调度/代理认领/投递等写入模块；只以只读状态模块提供 pending_verification。
  final restoreState = RestoreDataDirGuard.inspect(config.dataDir);
  if (!restoreState.writable) {
    final registry = Registry();
    registry.register(RestoreReadOnlyModule(restoreState));
    await registry.boot();
    final auth = AccountsDomain(
      store: InMemoryAccountsStore(),
      clock: clock,
      hasher: PasswordHasher(),
    );
    final pipeline = Pipeline(
      router: registry.router,
      authenticate: (_) async => null,
      onError: (error, stack, _) => onError?.call(error, stack),
    );
    return Host._(registry, pipeline, auth);
  }
  final registry = Registry();
  // Late-bound publisher: composers run before the stream hub exists, while the
  // hub is created after registry.boot(). The slot is a no-op until then.
  final publisherSlot = MessageEventPublisherSlot();
  final DoubaoVoiceVendorConfig? voiceVendor = modules != null
      ? null
      : await DoubaoVoiceVendorConfig.load(
          dataDir: config.dataDir,
          environment: environment,
          onWarning: onVoiceConfigWarning,
        );
  final list =
      modules ??
      defaultModules(
        config,
        clock,
        voiceVendor: voiceVendor,
        eventPublisher: publisherSlot,
        environment: environment,
      );
  for (final module in list) {
    registry.register(module);
  }
  for (final module in list.whereType<SystemModule>()) {
    module.moduleNames = () => registry.moduleNames;
  }
  await registry.boot();

  final auth = registry.services.get<AccountsDomain>();
  final authenticate = DbAuthenticator(auth).call;
  final pipeline = Pipeline(
    router: registry.router,
    authenticate: authenticate,
    onError: (error, stack, _) => onError?.call(error, stack),
  );
  final voiceHub = registry.services.maybeGet<VoiceSessionHub>();
  final voiceStreams = voiceHub == null
      ? null
      : VoiceStreamServer(hub: voiceHub, authenticate: authenticate);
  // 实时事件流：认证与 HTTP 管线同一个 Authenticator；可见性取社交模块登记的
  // MembershipCheck，缺席时一律拒绝投递（fail closed）。
  final membership = registry.services.maybeGet<MembershipCheck>();
  final streams = StreamHub(
    authenticate: authenticate,
    canRead: membership == null
        ? _denyAllConversations
        : (accountId, conversationId) =>
              membership.canRead(accountId, conversationId),
    hostVersion: config.hostVersion,
    clock: clock,
  );
  // 模块在发布时才解析该服务，因此启动后补登记即可；已登记（如测试替身）时不覆盖。
  if (registry.services.maybeGet<MessageEventPublisher>() == null) {
    registry.services.provide<MessageEventPublisher>(streams, owner: 'stream');
  }
  // 编辑/撤回的修订事件复用同一条事件流；未装配时差集同步仍会补齐。
  if (registry.services.maybeGet<MessageRevisionPublisher>() == null) {
    registry.services.provide<MessageRevisionPublisher>(
      streams,
      owner: 'stream',
    );
  }
  // P2-01：账号+会话合并已读上界事件；未装配时差集同步仍会补齐。
  if (registry.services.maybeGet<MessageReadPublisher>() == null) {
    registry.services.provide<MessageReadPublisher>(streams, owner: 'stream');
  }
  // The observer/composition slot starts forwarding previews and canonical AI
  // rows only once the hub above exists.
  publisherSlot.delegate = streams;
  // v2.1 §5.6：把 world 同步服务接到既有事件流连接（不新开第二条网络）。
  // 缺席（旧装配/测试替身）时不推送 world 帧，HTTP 轮询降级路径仍可用。
  final worldSync = registry.services.maybeGet<WorldSyncService>();
  if (worldSync != null) {
    streams.attachWorldSync(worldSync);
  }
  return Host._(
    registry,
    pipeline,
    auth,
    voiceStreams: voiceStreams,
    streams: streams,
  );
}

Future<bool> _denyAllConversations(
  String accountId,
  String conversationId,
) async => false;
