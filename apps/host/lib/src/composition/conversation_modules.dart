import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';

import '../brain/owner_ai_direct_incoming.dart';
import '../messages/accepted_message_dispatcher.dart';
import '../messages/attachments.dart';
import '../messages/attachments_module.dart';
import '../messages/blind_index.dart';
import '../messages/favorite_blind_index.dart';
import '../messages/favorites.dart';
import '../messages/flash_photos.dart';
import '../messages/legacy_seq_gap_backfill.dart';
import '../storage/message_seq_deletions.dart';
import '../messages/messages_module.dart';
import '../messages/pins.dart';
import '../messages/reactions.dart';
import '../messages/scheduled.dart';
import '../messages/search.dart';
import '../messages/sqlite_message_store.dart';
import '../ai/organism/organism_commitment_switch.dart';
import '../ai/organism/world_action_projection.dart';
import '../ai/organism/world_fact_events.dart';
import '../models/image_generation_friend_grants.dart';
import '../moments/moments_module.dart';
import '../moments/moments_service.dart';
import '../push/push_gateway.dart';
import '../push/push_module.dart';
import '../push/push_service.dart';
import '../references/content_download.dart';
import '../references/content_ref_backfill.dart';
import '../references/content_references.dart';
import '../references/my_attachments.dart';
import '../social/combined_membership.dart';
import '../social/conversation_service.dart';
import '../social/friendship_service.dart';
import '../social/group_tools/group_album_service.dart';
import '../social/group_tools/group_files_service.dart';
import '../social/group_tools/group_media_storage.dart';
import '../social/group_tools/group_tools_module.dart';
import '../social/owner_ai_direct_consent.dart';
import '../social/private_conversations.dart';
import '../social/social_module.dart';
import '../storage/database.dart';
import '../storage/image_vision_ports.dart';
import '../storage/sqlite_audit_log.dart';
import '../world/action_service.dart';
import '../world/journey.dart';
import '../world/journey_store.dart';
import '../world/database_visit_access_policy.dart';
import '../world/default_layout.dart';
import '../world/runtime_store.dart';
import '../world/sqlite_avatar_registry.dart';
import '../world/sqlite_doors.dart';
import '../world/sqlite_interact_store.dart';
import '../world/sqlite_presence_service.dart';
import '../world/sqlite_reception_settings_store.dart';
import '../world/sqlite_space_layout_store.dart';
import '../world/sqlite_vrm_asset_store.dart';
import '../world/vrm_module.dart';
import '../world/world_module.dart';
import 'composition_inputs.dart';
import 'generated_image_delivery.dart';

typedef ConversationInputs = ({
  StoragePorts storage,
  Clock clock,
  String dataDir,
  AuthPorts auth,
  Future<void> Function(String conversationId, String accountId)
  onMemberRemoved,
  ImageSourceStamperSlot? imageStamper,
  PushGatewayRegistry? pushGateways,
  Duration? pushExecutorInterval,

  /// PR-2C-2 世界动作开关原值（`JINGYU_ORGANISM_WORLD_PROJECTION`）。
  String? organismWorldProjection,
});

typedef ConversationComposition = ({
  SqliteMessageStore messages,
  AttachmentService attachments,
  ContentDownloadService downloads,
  BlindIndexService blindIndex,
  MessageSearchService search,
  FavoritesService favorites,
  ScheduledMessageService scheduled,
  ConversationService conversations,
  PrivateConversations direct,
  CombinedMembership membership,
  SqlitePresenceService presence,
  WorldJourneyService journeys,
  WorldActionService actionService,
  WorldActionProjection worldActionProjection,
  MessagesModule messagesModule,
  AttachmentsModule attachmentsModule,
  SocialModule socialModule,
  GroupToolsModule groupToolsModule,
  MomentsModule momentsModule,
  WorldModule worldModule,
  VrmAssetModule vrmModule,
  MomentService moments,
  ImageGenerationFriendEligibility imageFriendEligibility,
  ImageGenerationFriendConversationResolver imageFriendConversation,
  GeneratedImageDeliveryHandler imageDelivery,
  GeneratedImageDeliveryService imageDeliveryService,
  ContentReferenceService references,
  ContentRefBackfillService referenceBackfill,
  LegacySeqGapBackfill seqGapBackfill,
  PushService pushService,
  PushModule pushModule,
});

/// Messages, social and world share real construction edges: conversations read
/// message history, message modules consume membership, and life consumes the
/// same world presence/journey instances. Keeping them together avoids a second
/// mutable dependency box or an artificial two-phase module lifecycle.
ConversationComposition composeConversation(ConversationInputs inputs) {
  final storage = inputs.storage;
  final clock = inputs.clock;
  // R3/A1 reference index and unified visibility decision. Membership and
  // moment policies are composed below and wired into it before the host
  // serves requests; reference writes never need those policies.
  final references = ContentReferenceService(
    database: storage.database,
    cipher: storage.cipher,
    clock: clock,
  );
  final attachments = AttachmentService(
    database: storage.database,
    cipher: storage.cipher,
    mediaDir: '${inputs.dataDir}/media',
    clock: clock,
  )..references = references;
  final downloads = ContentDownloadService(
    references: references,
    mediaDir: '${inputs.dataDir}/media',
  );
  final direct = PrivateConversations(db: storage.database, clock: clock);

  Future<Result<void>> imageFriendEligibility(
    Tx tx, {
    required String ownerAccountId,
    required String aiAccountId,
    required String friendAccountId,
  }) async {
    if (friendAccountId == aiAccountId || friendAccountId == ownerAccountId) {
      return err(FailureCode.invalidArgument, 'Invalid grant target');
    }
    final friendKind = await FriendshipService.activeKindInTx(
      tx,
      friendAccountId,
    );
    if (friendKind == null) {
      return err(FailureCode.notFound, 'Friend account unavailable');
    }
    if (!await FriendshipService.friendsInTx(
          tx,
          aiAccountId,
          friendAccountId,
        ) ||
        await FriendshipService.isBlockedInTransaction(
          tx,
          aiAccountId,
          friendAccountId,
        )) {
      return err(FailureCode.forbidden, 'Friend unavailable');
    }
    return const Ok(null);
  }

  final generatedImageGuard = GeneratedImageDeliveryService.guard(
    database: storage.database,
    direct: direct,
    attachments: attachments,
    clock: clock,
  );
  final messages = SqliteMessageStore(
    database: storage.database,
    cipher: storage.cipher,
    clock: clock,
    generatedImageGuard: generatedImageGuard,
    references: references,
  );
  final ownerIncoming = OwnerAiDirectIncoming(
    database: storage.database,
    messages: messages,
    imageStamper: inputs.imageStamper?.call,
  );
  final blindIndex = BlindIndexService(
    database: storage.database,
    cipher: storage.cipher,
  );
  final messageSearch = MessageSearchService(
    database: storage.database,
    store: messages,
    blind: blindIndex,
    // R3/M4 FR-17：搜索游标 v2 的 HMAC 密钥经宿主列加密封存在
    // search_index_key（id=search-cursor），消息域与服务路由共用同一把钥匙。
    cipher: storage.cipher,
  );
  final favoriteBlindIndex = FavoriteBlindIndexService(
    database: storage.database,
    cipher: storage.cipher,
  );
  final favorites = FavoritesService(
    database: storage.database,
    cipher: storage.cipher,
    clock: clock,
    blind: favoriteBlindIndex,
  );
  // FR-26/FR-27: encrypted moments feed. Audit rows never carry body text.
  final moments = MomentService(
    database: storage.database,
    cipher: storage.cipher,
    clock: clock,
    writeAudit: SqliteAuditLog.recordInTransaction,
    references: references,
  );
  // AC-12: a visible moment may expose exactly one generated image. The R3/A1
  // unified decision is applied first; bytes are then read from the author's
  // attachment library with the same owner-scoped bounds as message images.
  Future<Result<({String mime, int size, String sha256, List<int> bytes})>>
  momentImageBytes({
    required String viewerAccountId,
    required String momentId,
  }) async {
    final visible = await references.resolveSource(
      principal: viewerAccountId,
      sourceKind: ContentRefKind.moment,
      sourceId: momentId,
      slot: 'content',
      purpose: 'preview',
    );
    if (visible.isErr) return Err(visible.failureOrNull!);
    final content = await attachments.readOwnImageContent(
      ownerAccountId: visible.value.ownerAccountId,
      attachmentId: visible.value.attachmentId,
    );
    return content.map(
      (image) => (
        mime: image.mime,
        size: image.size,
        sha256: image.sha256,
        bytes: image.bytes,
      ),
    );
  }

  final flashPhotos = FlashPhotoService(
    database: storage.database,
    cipher: storage.cipher,
    attachments: attachments,
    clock: clock,
  );
  final conversations = ConversationService(
    database: storage.database,
    clock: clock,
    cipher: storage.cipher,
    headSeq: messages.headSeqInTransaction,
    accountExists: (tx, id) async => (await tx.query(
      'SELECT id FROM account WHERE id = ? AND disabled = 0',
      [id],
    )).isNotEmpty,
    onMemberRemoved: inputs.onMemberRemoved,
  );
  final membership = CombinedMembership(
    db: storage.database,
    group: conversations,
    direct: direct,
    groupHistoryInTransaction: conversations.firstVisibleSeqInTransaction,
    groupPostingHistoryInTransaction:
        conversations.firstVisibleSeqInTransaction,
  );
  // R3/N2: system push delivery timeline. The push service is the single writer
  // for device bindings, per-device deliveries and receipts; it receives the
  // M1 `push` lane through the host service registry, runs its gateway executor
  // outside message transactions and records read coverage inside the read ACK
  // transaction. Without configured vendor gateways every provider resolves to
  // UnavailablePushGateway (event stream + reconnect diff remain the path).
  final pushService = PushService(
    database: storage.database,
    cipher: storage.cipher,
    clock: clock,
    gateways: inputs.pushGateways ?? PushGatewayRegistry(),
    visibility: membership.firstVisibleSeqInTransaction,
    audit: storage.auditLog,
  );
  messages.ackFollowUps = pushService;
  references.configure(
    firstVisibleSeqInTransaction: membership.firstVisibleSeqInTransaction,
    canRead: membership.canRead,
    momentVisibleInTransaction: moments.visibleMomentInTransaction,
  );
  final referenceBackfill = ContentRefBackfillService(
    database: storage.database,
    cipher: storage.cipher,
    references: references,
    clock: clock,
  );
  // R3/M2：旧库缺号盘点/删除补标（B1 有界升级，迁移完成后由启动模块驱动）。
  final seqGapBackfill = LegacySeqGapBackfill(
    database: storage.database,
    clock: clock,
  );
  final scheduledMessages = ScheduledMessageService(
    database: storage.database,
    cipher: storage.cipher,
    store: messages,
    historyAccess: membership.firstVisibleSeqInTransaction,
    attachmentCheck:
        (
          tx, {
          required ownerAccountId,
          required attachmentId,
          required conversationId,
        }) => attachments.assertSendableInTransaction(
          tx,
          ownerAccountId: ownerAccountId,
          attachmentId: attachmentId,
          conversationId: conversationId,
        ),
    clock: clock,
  );
  final pins = PinsService(
    database: storage.database,
    historyAccess: membership.firstVisibleSeqInTransaction,
    writeAudit: SqliteAuditLog.recordInTransaction,
    clock: clock,
  );
  final reactions = ReactionsService(
    database: storage.database,
    historyAccess: membership.firstVisibleSeqInTransaction,
    writeAudit: SqliteAuditLog.recordInTransaction,
    clock: clock,
  );
  final worldPolicy = DatabaseVisitAccessPolicy(
    database: storage.database,
    clock: clock,
  );
  final presence = SqlitePresenceService(
    database: storage.database,
    clock: clock,
    policy: worldPolicy,
  );
  // R3/W3：roomMove 需要布局存储（否则 startRoomMove 永远 unavailable）；布局
  // 存储与门仓库都由 journeys 与 WorldModule 共享同一实例，保证门感知 A* 与
  // 门状态持久化在生产装配下真正生效。
  final worldLayouts = SqliteSpaceLayoutStore(
    database: storage.database,
    clock: clock,
  );
  // R3/W5：内部消费者（roomMove/动作锚点）读取无保存行空间时按 400㎡ canonical
  // 默认布局工作；路由层用原始 store + 显式默认回退（保持未知空间 404 口径）。
  final worldLayoutsWithDefault = DefaultingSpaceLayoutStore(
    inner: worldLayouts,
    clock: clock,
  );
  final worldDoors = SqliteDoorRegistry(
    database: storage.database,
    clock: clock,
  );
  // R3/W5：每空间恢复代次 + 主人在线计数（world_space_runtime）、交互物账本
  // （objects/claims/commands）与行程持久化（world_journeys）。
  final worldRuntime = SqliteSpaceRuntimeStore(database: storage.database);
  final worldInteractStore = SqliteInteractStore(database: storage.database);
  // PR-2C-2：独立世界域开关；生活域开启不自动授予世界域采集权限。
  final worldSwitch = OrganismCommitmentSwitch.parse(
    inputs.organismWorldProjection,
  );
  final worldFacts = WorldFactEventRecorder(
    database: storage.database,
    clock: clock,
    config: worldSwitch,
    grantActiveInTx:
        (tx, {required String ownerId, required String aiProfileId}) async =>
            await OwnerAiDirectConsent.resolveForAiInTx(
              tx,
              ownerAccountId: ownerId,
              aiProfileId: aiProfileId,
            ) !=
            null,
  );
  final worldProjection = WorldActionProjection(
    database: storage.database,
    clock: clock,
    config: worldSwitch,
    events: worldFacts.events,
  );
  final journeys = WorldJourneyService(
    presence: presence,
    clock: clock,
    layouts: worldLayoutsWithDefault,
    doors: worldDoors,
    store: SqliteJourneyStore(database: storage.database),
    worldActionEventRecorder: worldFacts.recordEvent,
  );
  // R3/W4：宿主动作服务与 WorldModule、生活心跳共享同一 presence/布局/门仓库，
  // 是 AI 家中动作位置的唯一写入者。
  final actionService = WorldActionService(
    presence: presence,
    layouts: worldLayoutsWithDefault,
    doors: worldDoors,
    clock: clock,
    worldActionEventRecorder: worldFacts.recordEvent,
  );
  // Latency P0: run post-ACK indexing and the accepted-message fanout from a
  // durable host-local queue instead of inside the send response.
  final acceptedDispatch = AcceptedMessageDispatcher(
    database: storage.database,
    clock: clock,
    messages: messages,
    blindIndex: blindIndex,
  );
  final messagesModule = MessagesModule(
    store: messages,
    appendIncoming: ownerIncoming.append,
    authenticate: inputs.auth.authenticate,
    scheduled: scheduledMessages,
    reactions: reactions,
    search: messageSearch,
    pins: pins,
    blind: blindIndex,
    favorites: favorites,
    attachments: attachments,
    flash: flashPhotos,
    acceptedDispatch: acceptedDispatch,
    deletions: SqliteMessageDeletionLog(database: storage.database),
    references: references,
    // R3/M4 FR-17：六域搜索接线（依赖倒置：messages 不反向依赖 moments/social）。
    // 动态域搜索端口沿用 MomentService 的可见性规则；未注入时 fail-closed。
    momentSearch: moments.searchPage,
    // 会话域搜索的 owner-AI 直聊可见性端口：未标记的普通直聊可读；被
    // owner_ai_direct_grants 标记的会话只有当前获准的 owner / AI 可读。
    ownerAiDirectReadable: (tx, conversationId, accountId) async {
      final tag = await OwnerAiDirectConsent.tagInTx(tx, conversationId);
      return tag == null ||
          await OwnerAiDirectConsent.taggedReadInTx(tx, tag, accountId);
    },
    database: storage.database,
    cipher: storage.cipher,
    clock: clock,
  );
  final imageDelivery = GeneratedImageDeliveryService(
    database: storage.database,
    attachments: attachments,
    direct: direct,
    messages: messagesModule,
    clock: clock,
  );
  final avatars = SqliteAvatarRegistry(database: storage.database, clock: clock);
  final vrm = VrmAssetModule(
    store: SqliteVrmAssetStore(
      database: storage.database,
      rootDirectory: Directory('${inputs.dataDir}/vrm'),
      clock: clock,
    ),
    policy: DatabaseVisitAccessPolicy(database: storage.database),
    clock: clock,
  );
  // R3/A3: one unified single-reference revoke entry. Each source keeps its own
  // authorization and transaction; the group media services below are only used
  // for their item-delete transaction (the HTTP delete routes additionally call
  // AttachmentService.deleteAttachment, which is forbidden for single-ref
  // revoke because it marks every active reference of the object deleted).
  final groupMediaStorage = GroupMediaStorage(
    mediaDir: '${inputs.dataDir}/media',
  );
  final groupFilesForRevoke = GroupFilesService(
    database: storage.database,
    cipher: storage.cipher,
    clock: clock,
    storage: groupMediaStorage,
    references: references,
  );
  final groupAlbumForRevoke = GroupAlbumService(
    database: storage.database,
    cipher: storage.cipher,
    clock: clock,
    storage: groupMediaStorage,
    references: references,
  );
  final myAttachments = MyAttachmentsService(
    references: references,
    database: storage.database,
    cipher: storage.cipher,
    clock: clock,
    audit: storage.auditLog,
    revokeMessage:
        ({
          required String accountId,
          required String conversationId,
          required String sourceId,
          required int expectedRevision,
        }) async {
          final result = await messagesModule.recallMessage(
            accountId: accountId,
            conversationId: conversationId,
            messageId: sourceId,
            expectedRefRevision: expectedRevision,
          );
          if (result.isErr) return Err<void>(result.failureOrNull!);
          return const Ok<void>(null);
        },
    revokeGroupFile:
        ({
          required String accountId,
          required String conversationId,
          required String sourceId,
          required int expectedRevision,
        }) async {
          final result = await groupFilesForRevoke.delete(
            actorAccountId: accountId,
            conversationId: conversationId,
            fileId: sourceId,
            expectedRefRevision: expectedRevision,
          );
          if (result.isErr) return Err<void>(result.failureOrNull!);
          return const Ok<void>(null);
        },
    revokeGroupAlbum:
        ({
          required String accountId,
          required String conversationId,
          required String sourceId,
          required int expectedRevision,
        }) async {
          final result = await groupAlbumForRevoke.delete(
            actorAccountId: accountId,
            conversationId: conversationId,
            itemId: sourceId,
            expectedRefRevision: expectedRevision,
          );
          if (result.isErr) return Err<void>(result.failureOrNull!);
          return const Ok<void>(null);
        },
    revokeMoment:
        ({
          required String accountId,
          required String momentId,
          required int expectedRevision,
        }) => moments.deleteMoment(
          actorAccountId: accountId,
          momentId: momentId,
          expectedRefRevision: expectedRevision,
        ),
  );
  return (
    messages: messages,
    attachments: attachments,
    blindIndex: blindIndex,
    search: messageSearch,
    favorites: favorites,
    scheduled: scheduledMessages,
    conversations: conversations,
    direct: direct,
    membership: membership,
    presence: presence,
    journeys: journeys,
    actionService: actionService,
    worldActionProjection: worldProjection,
    messagesModule: messagesModule,
    attachmentsModule: AttachmentsModule(
      attachments: attachments,
      references: references,
      downloads: downloads,
      myAttachments: myAttachments,
    ),
    socialModule: SocialModule(
      direct: direct,
      conversations: conversations,
      database: storage.database,
      clock: clock,
    ),
    groupToolsModule: GroupToolsModule(
      database: storage.database,
      cipher: storage.cipher,
      clock: clock,
      accounts: inputs.auth.accounts,
      audit: storage.auditLog,
      attachments: attachments,
      mediaDir: '${inputs.dataDir}/media',
      references: references,
    ),
    momentsModule: MomentsModule(
      moments: moments,
      accounts: inputs.auth.accounts,
      imageBytes: momentImageBytes,
    ),
    worldModule: WorldModule(
      roomModel: (viewer, resident) => avatars.roomModel(vrm.assets, viewer, resident),
      layouts: worldLayouts,
      presence: presence,
      journeys: journeys,
      actions: actionService,
      avatars: avatars,
      // R3/W3：门状态 SQLite 持久化（world_doors，迁移 912），与 journeys 共享
      // 同一仓库；宿主启动/重启由 WorldModule.start 调 loadPersisted 载入，
      // revision 跨重启单调。
      doors: worldDoors,
      reception: SqliteReceptionSettingsStore(
        database: storage.database,
        clock: clock,
      ),
      interactStore: worldInteractStore,
      runtime: worldRuntime,
      policy: worldPolicy,
      // R3/W5：启动恢复（安全点/claims 释放/拜访与行程结算/generation+1）直接
      // 在单 SQLite 事务内完成。
      database: storage.database,
      clock: clock,
      // W5 回执可在 TTL/重启清理后以同 commandId 重试：同修订同稳定载荷按幂等
      // 回执处理；同键改载荷仍由该入口拒绝并回滚业务事务。
      worldActionEventRecorder: worldFacts.recordEventIfAbsent,
      worldActionEventRecorderInTx: worldFacts.recordEventIfAbsentInTx,
      worldActionRecoveryRecorder: worldFacts.reconcileNonTerminalInTx,
    ),
    // v2.1 E8：VRM 好友可见资产库（字节在 dataDir/vrm，media/ 之外；独立模块）。
    vrmModule: vrm,
    imageFriendEligibility: imageFriendEligibility,
    imageFriendConversation:
        GeneratedImageDeliveryService.resolveFriendConversationInTransaction,
    imageDelivery: imageDelivery.deliver,
    moments: moments,
    imageDeliveryService: imageDelivery,
    references: references,
    downloads: downloads,
    referenceBackfill: referenceBackfill,
    seqGapBackfill: seqGapBackfill,
    pushService: pushService,
    pushModule: PushModule(
      service: pushService,
      executorInterval:
          inputs.pushExecutorInterval ?? const Duration(milliseconds: 500),
    ),
  );
}
