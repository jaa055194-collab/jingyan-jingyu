/// 鲸言鲸语宿主应用装配。
///
/// [buildHost] 是唯一的装配入口：测试与 `bin/server.dart` 都从这里取，
/// 新模块只需在 [defaultModules] 里追加一行（或由插件清单注入）。
library;

import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import 'src/brain/brain_liveness_settings.dart';
import 'src/brain/brain_migrations.dart';
import 'src/brain/brain_module.dart';
import 'src/brain/group_rules_module.dart';
import 'src/brain/owner_ai_direct_incoming.dart';
import 'src/brain/owner_ai_direct_reply_observer.dart';
import 'src/brain/owner_ai_direct_source_migration.dart';
import 'src/brain/owner_ai_reply_status_module.dart';
import 'src/brain/owner_reply_attempts_migration.dart';
import 'src/brain/owner_reply_liveness.dart';
import 'src/messages/accepted_message_fanout.dart';
import 'src/models/binding_matrix.dart';
import 'src/models/stateless_owner_chat.dart';
import 'src/ai/social_level/social_level_service.dart';
import 'src/models/budget_configuration.dart';
import 'src/models/usage_meter.dart';
import 'src/models/provider_registry.dart';
import 'src/social/group_ai_policy.dart';
import 'src/messages/message_store.dart';

import 'package:jingyu_host_kit/jingyu_host_kit.dart';

import 'src/ai/life/life_migrations.dart';
import 'src/ai/life/life_module.dart';
import 'src/ai/life/life_persona_sync.dart';
import 'src/ai/life/life_persona_sync_migration.dart';
import 'src/ai/life/life_presence.dart';
import 'src/ai/life/life_rules.dart';
import 'src/ai/life/life_scheduler.dart';
import 'src/ai/life/life_scheduler_migration.dart';
import 'src/ai/life/life_service.dart';
import 'src/ai/life/life_small_things_migration.dart';
import 'src/ai/life/owner_model_proactive.dart';
import 'src/ai/life/owner_model_proactive_history_migration.dart';
import 'src/ai/life/owner_model_proactive_migration.dart';
import 'src/ai/life/owner_model_proactive_module.dart';
import 'src/ai/life/proactive_history.dart';
import 'src/ai/life/proactive_life_context.dart';
import 'src/ai/life/owner_rule_greeting.dart';
import 'src/ai/life/owner_rule_greeting_migration.dart';
import 'src/ai/life/owner_rule_greeting_module.dart';
import 'src/ai/companion/about_me.dart';
import 'src/ai/companion/commitments.dart';
import 'src/ai/companion/companion_migrations.dart';
import 'src/ai/companion/companion_module.dart';
import 'src/ai/companion/diary.dart';
import 'src/ai/companion/proposal_inbox.dart';
import 'src/ai/memory/memory_migrations.dart';
import 'src/ai/memory/owner_auto_memory.dart';
import 'src/ai/memory/owner_auto_memory_migration.dart';
import 'src/ai/memory/owner_auto_memory_module.dart';
import 'src/ai/memory/owner_memory_notes.dart';
import 'src/ai/memory/owner_memory_notes_migration.dart';
import 'src/ai/memory/owner_memory_notes_module.dart';
import 'src/ai/memory/owner_reply_preferences.dart';
import 'src/ai/memory/owner_reply_preferences_migration.dart';
import 'src/ai/memory/owner_reply_preferences_module.dart';
import 'src/ai/persona/persona_migrations.dart';
import 'src/ai/persona/persona_module.dart';
import 'src/ai/persona/reply_prompt_templates.dart';
import 'src/ai/prediction/reply_decision.dart';
import 'src/ai/social_level/social_level_migrations.dart';
import 'src/ai/social_level/social_level_module.dart';
import 'src/ai/social_level/sqlite_social_level_store.dart';
import 'src/audit/admin_audit_module.dart';
import 'src/audit/admin_audit_reader.dart';
import 'src/android_private_chat/android_private_chat_migration.dart';
import 'src/android_private_chat/android_private_chat_module.dart';
import 'src/accounts/accounts_module.dart';
import 'src/accounts/db_authenticator.dart';
import 'src/accounts/password_hasher.dart';
import 'src/accounts/accounts_sql_store.dart';
import 'src/accounts/accounts_migrations.dart';
import 'src/messages/messages_migrations.dart';
import 'src/models/models_migrations.dart';
import 'src/models/admin_usage_module.dart';
import 'src/models/admin_usage_reader.dart';
import 'src/models/ai_identity.dart';
import 'src/models/binding_migrations.dart';
import 'src/models/usage_migrations.dart';
import 'src/models/budget_timezone_migration.dart';
import 'src/models/model_runtime.dart';
import 'src/models/models_module.dart';
import 'src/security/url_guard.dart';
import 'src/security/process_http.dart';
import 'src/messages/sqlite_message_store.dart';
import 'src/social/combined_membership.dart';
import 'src/social/conversation_service.dart';
import 'src/social/social_migrations.dart';
import 'src/social/conversation_preferences_migration.dart';
import 'src/social/group_ai_migrations.dart';
import 'src/social/topic_migrations.dart';
import 'src/social/friendship_migrations.dart';
import 'src/social/private_conversations.dart';
import 'src/social/private_conversation_migration.dart';
import 'src/social/owner_ai_direct_migration.dart';
import 'src/social/social_module.dart';
import 'src/storage/migrations.dart';
import 'src/storage/sqlite_audit_log.dart';
import 'src/storage/storage_module.dart';
import 'src/config.dart';
import 'src/http_server.dart' show maxJsonBodyBytes;
import 'src/messages/blind_index.dart';
import 'src/messages/favorite_blind_index.dart';
import 'src/messages/favorites.dart';
import 'src/messages/attachments.dart';
import 'src/messages/attachments_module.dart';
import 'src/messages/flash_migrations.dart';
import 'src/messages/flash_photos.dart';
import 'src/messages/messages_module.dart';
import 'src/messages/pins.dart';
import 'src/messages/reactions.dart';
import 'src/messages/scheduled.dart';
import 'src/messages/search.dart';
import 'src/social/group_tools/group_calendar_migrations.dart';
import 'src/social/group_tools/group_collab_migrations.dart';
import 'src/social/group_tools/group_media_migrations.dart';
import 'src/social/group_tools/group_tools_module.dart';
import 'src/moments/moments_migration.dart';
import 'src/moments/moments_module.dart';
import 'src/moments/moments_service.dart';
import 'src/creative/creative_activity_writer.dart';
import 'src/creative/creative_adapters.dart';
import 'src/creative/creative_authorization_module.dart';
import 'src/creative/creative_migrations.dart';
import 'src/creative/canvas/canvas_migrations.dart';
import 'src/creative/canvas/canvas_module.dart';
import 'src/creative/canvas/canvas_service.dart';
import 'src/creative/voicemail/voicemail_migrations.dart';
import 'src/creative/voicemail/voicemail_module.dart';
import 'src/creative/voicemail/voicemail_service.dart';
import 'src/creative/mood/mood_migrations.dart';
import 'src/creative/mood/mood_module.dart';
import 'src/creative/mood/mood_service.dart';
import 'src/creative/hosting/hosting_migrations.dart';
import 'src/creative/hosting/hosting_module.dart';
import 'src/creative/hosting/hosting_service.dart';
import 'src/creative/gifts/gifts_migrations.dart';
import 'src/creative/gifts/gifts_module.dart';
import 'src/creative/gifts/gifts_service.dart';
import 'src/creative/museum/museum_migrations.dart';
import 'src/creative/museum/museum_module.dart';
import 'src/creative/museum/museum_service.dart';
import 'src/creative/theater/theater_migrations.dart';
import 'src/creative/theater/theater_module.dart';
import 'src/creative/theater/theater_service.dart';
import 'src/creative/goals/goal_migrations.dart';
import 'src/creative/goals/goal_service.dart';
import 'src/creative/goals/goals_module.dart';
import 'src/creative/sqlite_creative_authorization_store.dart';
import 'src/creative/creative_time.dart';
import 'src/creative/capsules/time_capsule_service.dart';
import 'src/creative/capsules/time_capsules_migration.dart';
import 'src/creative/capsules/time_capsules_module.dart';
import 'src/creative/sticky/sticky_migrations.dart';
import 'src/creative/sticky/sticky_module.dart';
import 'src/creative/sticky/sticky_observer.dart';
import 'src/creative/sticky/sticky_service.dart';
import 'src/creative/radio/radio_models.dart';
import 'src/creative/radio/radio_module.dart';
import 'src/creative/radio/radio_service.dart';
import 'src/creative/radio/sqlite_radio_store.dart';
import 'src/creative/reports/reports_module.dart';
import 'src/creative/reports/reports_service.dart';
import 'src/creative/reports/sqlite_reports_store.dart';
import 'src/voice/doubao_asr_adapter.dart';
import 'src/voice/doubao_tts_adapter.dart';
import 'src/voice/doubao_voice_config.dart';
import 'src/voice/call_media.dart';
import 'src/voice/sqlite_calls.dart';
import 'src/voice/sqlite_voice_profiles.dart';
import 'src/voice/vision_understanding.dart';
import 'src/voice/voice_access_revocation.dart';
import 'src/voice/voice_gateway.dart';
import 'src/voice/voice_migrations.dart';
import 'src/voice/voice_module.dart';
import 'src/voice/voice_ownership.dart';
import 'src/voice/voice_rooms.dart';
import 'src/voice/voice_sessions_module.dart';
import 'src/voice/voice_stream.dart';
import 'src/world/world_migrations.dart';
import 'src/world/world_module.dart';
import 'src/world/sqlite_avatar_registry.dart';
import 'src/world/sqlite_presence_service.dart';
import 'src/world/sqlite_space_layout_store.dart';
import 'src/lifecycle/chat_history_export_source.dart';
import 'src/lifecycle/cleanup.dart';
import 'src/lifecycle/departure.dart';
import 'src/lifecycle/export.dart';
import 'src/lifecycle/import.dart';
import 'src/lifecycle/lifecycle_migrations.dart';
import 'src/lifecycle/lifecycle_module.dart';
import 'src/lifecycle/quota_service.dart';
import 'src/lifecycle/sqlite_cleanup_store.dart';
import 'src/lifecycle/sqlite_departure_store.dart';
import 'src/lifecycle/sqlite_import_sink.dart';
import 'src/lifecycle/sqlite_quota_store.dart';
import 'src/system/system_module.dart';

export 'src/brain/brain_content.dart';
export 'src/brain/brain_liveness_settings.dart';
export 'src/brain/brain_module.dart';
export 'src/brain/owner_reply_liveness.dart';
export 'src/ai/life/life_module.dart';
export 'src/ai/life/life_persona_sync.dart';
export 'src/ai/life/life_rules.dart';
export 'src/ai/life/life_service.dart';
export 'src/audit/audit_log.dart';
export 'src/accounts/accounts_module.dart';
export 'src/accounts/db_authenticator.dart';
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
export 'src/messages/message_store.dart';
export 'src/messages/messages_module.dart';
export 'src/moments/moments_migration.dart';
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
export 'src/ai/companion/proposal_inbox.dart';
export 'src/system/system_module.dart';
export 'src/voice/doubao_asr_adapter.dart';
export 'src/voice/doubao_tts_adapter.dart';
export 'src/voice/doubao_voice_config.dart';
export 'src/voice/voice_gateway.dart';
export 'src/voice/voice_module.dart';

/// 已装配好的宿主。
class Host {
  Host._(this.registry, this.pipeline, this.auth, {this.voiceStreams});

  final Registry registry;
  final Pipeline pipeline;
  final AccountsDomain auth;

  /// 语音实时会话（WebSocket）承载层；没有装配语音会话模块时为 null。
  final VoiceStreamServer? voiceStreams;

  Future<List<Object>> shutdown() => registry.shutdown();
}

/// 框架阶段默认模块。后续模块按 docs/modules 的编号追加。
///
/// [voiceVendor] 来自本机配置（数据目录文件或环境变量）。为 null 或未配置
/// TTS/ASR 时，语音模块保持既有"厂商不可用→只降文字"的行为，宿主照常启动。
List<HostModule> defaultModules(
  HostConfig config,
  Clock clock, {
  DoubaoVoiceVendorConfig? voiceVendor,
}) {
  TtsAdapter? ttsAdapter;
  AsrAdapter? asrAdapter;
  VoiceProfileDefaults? defaultVoice;
  var vendorStatus = VoiceVendorStatus.unconfigured;
  if (voiceVendor != null) {
    ttsAdapter = DoubaoWebSocketTtsAdapter(config: voiceVendor);
    asrAdapter = DoubaoWebSocketAsrAdapter(config: voiceVendor);
    if (voiceVendor.ttsConfigured) {
      defaultVoice = VoiceProfileDefaults(
        provider: 'doubao',
        model: voiceVendor.voiceModel,
        voiceId: voiceVendor.defaultSpeaker,
        consentRef: voiceVendor.consentRef,
        params: voiceVendor.params,
      );
    }
    vendorStatus = VoiceVendorStatus(
      provider: 'doubao',
      ttsConfigured: voiceVendor.ttsConfigured,
      asrConfigured: voiceVendor.asrConfigured,
      defaultSpeakerConfigured: voiceVendor.defaultSpeaker.isNotEmpty,
    );
  }
  final storage = StorageModule(
    databasePath: '${config.dataDir}/host.sqlite',
    migrations: [
      ...allMigrations,
      ...accountsMigrations,
      ...messagesMigrations,
      flashPhotoMigration,
      ownerReplyAttemptsMigration,
      ownerAiDirectSourceMigration,
      ...socialMigrations,
      ...groupCollabMigrations,
      ...groupCalendarMigrations,
      ...groupMediaMigrations,
      friendshipMigration,
      privateConversationMigration,
      groupAiMigration,
      topicMigration,
      conversationPreferencesMigration,
      ownerAiDirectMigration,
      momentsMigration,
      momentsIdempotencyMigration,
      ...modelsMigrations,
      aiIdentityMigration,
      ownerAiProfileInvalidationMigration,
      bindingMigration,
      ...usageMigrations,
      budgetTimezoneMigration,
      ...personaMigrations,
      ...lifeMigrations,
      lifeSchedulerMigration,
      lifeSmallThingsMigration,
      ownerModelProactiveHistoryMigration,
      socialLevelMigration,
      ownerReplyPreferencesMigration,
      ownerRuleGreetingMigration,
      ownerMemoryNotesMigration,
      ...memoryMigrations,
      ownerAutoMemoryMigration,
      ownerModelProactiveMigration,
      companionMigration,
      androidPrivateChatMigration,
      ...brainMigrations,
      lifePersonaSyncMigration,
      ...creativeMigrations,
      timeCapsulesMigration,
      goalMigration,
      stickyNoteMigration,
      canvasMigration,
      voicemailMigration,
      moodMigration,
      hostingMigration,
      giftsMigration,
      museumMigration,
      theaterMigration,
      ...voiceMigrations,
      ...worldMigrations,
      ...lifecycleMigrations,
    ],
  );
  final messages = SqliteMessageStore(
    database: storage.database,
    cipher: storage.cipher,
    clock: clock,
  );
  final ownerIncoming = OwnerAiDirectIncoming(
    database: storage.database,
    messages: messages,
  );
  final blindIndex = BlindIndexService(
    database: storage.database,
    cipher: storage.cipher,
  );
  final messageSearch = MessageSearchService(
    database: storage.database,
    store: messages,
    blind: blindIndex,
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
  // FR-26/FR-27: encrypted moments feed. Server-side visibility and authorship
  // checks live in MomentService; audit rows never carry body text.
  final moments = MomentService(
    database: storage.database,
    cipher: storage.cipher,
    clock: clock,
    writeAudit: SqliteAuditLog.recordInTransaction,
  );
  final attachments = AttachmentService(
    database: storage.database,
    cipher: storage.cipher,
    mediaDir: '${config.dataDir}/media',
    clock: clock,
  );
  // FR-20 / 决策 C-6：闪照按查看者一次打开、5 秒焚毁；字节只在显式打开时下发。
  final flashPhotos = FlashPhotoService(
    database: storage.database,
    cipher: storage.cipher,
    clock: clock,
    attachments: attachments,
  );
  // A-03：成员移除/账号停用提交后立即撤销语音房连接。voiceRooms 在下方
  // 语音装配段创建；这里的回调只在运行期触发（账号/成员变更），不在装配期。
  late final VoiceRoomService voiceRooms;
  final conversations = ConversationService(
    database: storage.database,
    clock: clock,
    cipher: storage.cipher,
    headSeq: messages.headSeqInTransaction,
    accountExists: (tx, id) async => (await tx.query(
      'SELECT id FROM account WHERE id = ? AND disabled = 0',
      [id],
    )).isNotEmpty,
    onMemberRemoved: (conversationId, accountId) => voiceRooms.revokeMember(
      conversationId: conversationId,
      accountId: accountId,
    ),
  );
  final direct = PrivateConversations(db: storage.database, clock: clock);
  final membership = CombinedMembership(
    db: storage.database,
    group: conversations,
    direct: direct,
    groupHistoryInTransaction: conversations.firstVisibleSeqInTransaction,
    // Group posting already uses the same active-member/history policy.
    groupPostingHistoryInTransaction:
        conversations.firstVisibleSeqInTransaction,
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
  final chatExport = ExportService(
    clock: clock,
    maxImportRequestBytes: maxJsonBodyBytes,
    source: ChatHistoryExportSource(
      listConversationIds: (owner) async {
        final groups = (await conversations.list(owner)).value;
        final directs = (await direct.list(owner)).value;
        return [
          for (final group in groups) group.id,
          for (final conversation in directs) conversation.id,
        ];
      },
      firstVisibleSeq: membership.firstVisibleSeq,
      readVisibilitySnapshot: membership.historySnapshot,
      headSeq: messages.headSeq,
      readPage: messages.since,
    ),
  );
  final accounts = AccountsDomain(
    // A-03：纯委托装饰器；admin disable / removeOwnAi 提交后撤语音连接。
    store: VoiceAccessRevocationStore(
      SqlAccountsStore(storage.database),
      onAccountRevoked: (accountId) => voiceRooms.revokeAccount(accountId),
    ),
    clock: clock,
    hasher: PasswordHasher(),
  );
  final urlGuard = UrlGuard();
  final executable = config.modelWorkerExecutable;
  final workerPath = config.modelWorkerPath;
  if ((executable == null) != (workerPath == null)) {
    throw ArgumentError('Both model worker executable and path are required');
  }
  final runtime = executable == null
      ? null
      : ModelRuntime.withProcess(
          db: storage.database,
          cipher: storage.cipher,
          urlGuard: urlGuard,
          clock: clock,
          executable: executable,
          workerPath: workerPath!,
        );
  final levels = SqliteSocialLevelStore(
    database: storage.database,
    clock: clock,
  );
  // Local-only sequential gates. Admission is atomic in GroupAiPolicy, but a
  // later append failure may consume its slot; no crash replay/queue is promised.
  Future<({String owner, AiId profile})?> resolve(
    StoredMessage incoming,
    String target,
  ) async {
    final rows = await storage.database.query(
      '''
SELECT o.operator_id AS owner,p.id AS profile FROM messages m
JOIN account human ON human.id=m.sender_id AND human.kind='human' AND human.disabled=0
JOIN social_conversations g ON g.id=m.conversation_id
JOIN social_members source ON source.conversation_id=g.id AND source.account_id=human.id AND source.first_visible_seq<=m.seq
JOIN account ai ON ai.id=? AND ai.kind='ai' AND ai.disabled=0
JOIN ai_operator o ON o.ai_id=ai.id
JOIN account owner ON owner.id=o.operator_id AND owner.kind='human' AND owner.disabled=0
JOIN ai_profile p ON p.account_id=ai.id
JOIN social_members member ON member.conversation_id=g.id AND member.account_id=ai.id AND member.first_visible_seq<=m.seq
WHERE m.message_id=? AND m.conversation_id=? AND m.sender_id=? AND m.seq=? AND m.kind='text' AND m.recalled_at IS NULL
AND NOT EXISTS(SELECT 1 FROM message_edits e WHERE e.message_id=m.message_id)
AND NOT EXISTS(SELECT 1 FROM direct_conversations d WHERE d.id=g.id)
''',
      [
        target,
        incoming.messageId,
        incoming.conversationId,
        incoming.senderId,
        incoming.seq,
      ],
    );
    if (rows.length != 1) return null;
    final owner = rows.single['owner'] as String,
        profile = AiId.parse(rows.single['profile'] as String);
    final level = await levels.get(owner: AccountId.parse(owner), ai: profile);
    if (level.valueOrNull?.level == null ||
        level.valueOrNull!.level == AiSocialLevel.l0) {
      return null;
    }
    return (owner: owner, profile: profile);
  }

  Future<BudgetDay?> budget(({String owner, AiId profile}) target) async {
    final config = await BudgetConfiguration.forOwner(
      ownerId: target.owner,
      db: storage.database,
      clock: clock,
    ).get(target.profile);
    if (config.isErr) return null;
    final gate =
        await UsageMeter.forOwner(
          ownerId: target.owner,
          db: storage.database,
          clock: clock,
          dayForClock: (c) =>
              BudgetDay.fromClock(c, offsetMinutes: config.value.offsetMinutes),
        ).inspect(
          target.profile,
          layer: BudgetLayer.b1FastBrain,
          capability: ProviderCapability.chatFast,
        );
    return gate.valueOrNull?.day;
  }

  final ownerReplyPreferences = OwnerReplyPreferences(
    database: storage.database,
    cipher: storage.cipher,
    clock: clock,
  );
  final ownerMemoryNotes = OwnerMemoryNotes(
    database: storage.database,
    cipher: storage.cipher,
    clock: clock,
  );
  // Default-off, per-AI opt-in auto chat-history memory. Capture only ever sees
  // accepted owner texts in an authorized own-DM; group and third-party content
  // never reach it.
  final ownerAutoMemory = OwnerAutoMemory(
    database: storage.database,
    cipher: storage.cipher,
    clock: clock,
  );
  // M07 活人感 defaults: curated general memes, starter domain cards, the
  // optional S1 padding line and 1-4s pacing. All switches are owner-scoped and
  // persisted; when a row is absent the FR-46 product defaults (on) apply.
  final brainSettings = BrainLivenessSettings(
    database: storage.database,
    clock: clock,
  );
  final brainLiveness = OwnerReplyLiveness(
    database: storage.database,
    cipher: storage.cipher,
    clock: clock,
    settings: brainSettings,
  );
  // v2.1 §4：回不回开关、预判条子、连发合并与略过记录。runtime 为空时预判
  // 恒为“无条子”，judge 模式 fail-open 直回，always 照旧；默认开启 1.5s/3s
  // 合并等待（产品行为），可通过 mergeWait 关闭。
  final replyDecision = OwnerReplyDecisionService.forHost(
    database: storage.database,
    cipher: storage.cipher,
    clock: clock,
    runtime: runtime,
  );
  // 阶段七：通话/语音房的文本大脑与主动回复共用同一条有界、可预算的
  // StatelessOwnerChat 通道；runtime 缺失时保持 null（只降文字/不可用）。
  final statelessChat = runtime == null
      ? null
      : StatelessOwnerChat.fromRuntime(
          db: storage.database,
          cipher: storage.cipher,
          clock: clock,
          runtime: runtime,
        );
  final ownerReplies = OwnerAiDirectReplyObserver(
    database: storage.database,
    cipher: storage.cipher,
    messages: messages,
    system: defaultReplyEngineRules,
    maxTokens: 512,
    admitS1: (grant) async =>
        await budget((
          owner: grant.ownerAccountId,
          profile: AiId.parse(grant.aiProfileId),
        )) !=
        null,
    resolveBinding: (grant) => BindingMatrix.forOwner(
      grant.ownerAccountId,
      storage.database,
    ).resolve(AiId.parse(grant.aiProfileId), ProviderCapability.chat),
    preferences: ownerReplyPreferences,
    memoryNotes: ownerMemoryNotes,
    autoMemory: ownerAutoMemory,
    liveness: brainLiveness,
    replyDecision: replyDecision,
    chat: statelessChat,
  );
  // M06 持续生活引擎：existing 60s rule engine, now default-assembled with a
  // production rule selector. Offline time pauses life and returns exactly one
  // persisted gap record; the module never sends a message or calls a model.
  // v2.1 §3：注入日程器后，模型只在早上排日程/按需补细节（b0Life 预算层），
  // 心跳仍只读已存日程、不调模型。
  final lifeScheduler = runtime == null
      ? null
      : LifeScheduler(
          database: storage.database,
          cipher: storage.cipher,
          clock: clock,
          chat: runtime.chat,
        );
  final presenceService = SqlitePresenceService(
    database: storage.database,
    clock: clock,
  );
  final lifePresence = LifePresenceBridge(
    database: storage.database,
    presence: presenceService,
    clock: clock,
  );
  final lifeService = LifeService(
    database: storage.database,
    clock: clock,
    ruleSelector: defaultLifeRuleSelector(random: Random.secure()),
    gapThreshold: const Duration(minutes: 5),
    scheduler: lifeScheduler,
    presenceBridge: lifePresence,
  );
  final lifePersonaSync = LifePersonaSync(
    database: storage.database,
    cipher: storage.cipher,
    clock: clock,
  );
  // v2.1 §2：主动消息可调、她可自改并留历史；她的日常计划供主动消息挑话题。
  final proactiveHistory = ProactiveHistoryStore(
    database: storage.database,
    cipher: storage.cipher,
    clock: clock,
  );
  final proactiveLife = lifeScheduler == null
      ? null
      : LifeProactiveContext(scheduler: lifeScheduler);
  // Assigned after the companion/sticky services below; GroupRulesModule
  // composes the fanout during registry.boot(), after defaultModules returns.
  late final StickyNoteObserver stickyObserver;
  final groupRules = GroupRulesModule(
    composeObserver: (rules) => AcceptedMessageFanout([
      rules,
      ownerReplies,
      ownerAutoMemory,
      stickyObserver,
    ]),
    dispatch: (incoming, target, reply) async {
      final first = await resolve(incoming, target);
      if (first == null || await budget(first) == null) return;
      final current = await resolve(incoming, target);
      if (current == null || current != first) return;
      final day = await budget(current);
      if (day == null) return;
      final gate =
          await GroupAiPolicy(
            actorId: AccountId.parse(target),
            database: storage.database,
            clock: clock,
            budgetDay: (_) => day,
          ).tryConsumePost(
            ConversationId.parse(incoming.conversationId),
            roundId: incoming.messageId,
            mentioned: true,
          );
      if (gate.isErr) return;
      final id =
          's1_${sha256.convert(utf8.encode('${incoming.messageId}:$target')).toString().substring(0, 48)}';
      final sent = await messages.append(
        conversationId: incoming.conversationId,
        senderId: target,
        clientMsgId: id,
        kind: MessageKind.text,
        body: {'text': reply.text, 'source': 's1', 'activityRefs': <String>[]},
      );
      if (sent.isOk && !sent.value.duplicate) {
        try {
          await blindIndex.indexMessage(
            messageId: sent.value.message.messageId,
            conversationId: incoming.conversationId,
            body: sent.value.message.body,
          );
        } catch (_) {}
      }
    },
  );
  final providerDiscoveryRequest = executable == null
      ? null
      : ProcessHttpTransport(
          executable: executable,
          workerPath: workerPath!,
        ).request;
  final creativeAuthorization = SqliteCreativeAuthorizationStore(
    database: storage.database,
    clock: clock,
  );
  final creativeActivityWriter = SqliteCreativeActivityWriter(
    database: storage.database,
  );
  final creativeDirectory = CreativeTargetDirectory(
    database: storage.database,
    authorization: creativeAuthorization,
  );
  final creativeActivity = SqliteCreativeActivitySource(
    database: storage.database,
  );
  // CR-06 shared goals: owner-managed daily habit checks for the owner and
  // their own active AI accounts. No model call, notification or reminder.
  final goalsService = GoalService(
    database: storage.database,
    cipher: storage.cipher,
    clock: clock,
    writeAudit: SqliteAuditLog.recordInTransaction,
  );
  // 阶段二「记忆与陪伴」：关于我档案、AI 日记、约定日程与统一提议收件箱。
  // 日记生成需要 B0 预算层的模型调用（v4.2 FR-48），当前默认装配没有该调用
  // 路径，因此 writer 留空：生成接口如实返回 modelUnavailable，绝不伪造日记。
  // 其它三个子域不依赖模型，默认装配即真实可用。
  final aboutMeService = AboutMeService(
    database: storage.database,
    cipher: storage.cipher,
    clock: clock,
    writeAudit: SqliteAuditLog.recordInTransaction,
  );
  final diaryService = DiaryService(
    database: storage.database,
    cipher: storage.cipher,
    clock: clock,
    writeAudit: SqliteAuditLog.recordInTransaction,
  );
  final commitmentService = CommitmentService(
    database: storage.database,
    cipher: storage.cipher,
    clock: clock,
    writeAudit: SqliteAuditLog.recordInTransaction,
  );
  // CR-12: rule-only sticky-note candidates in the owner's own authorized
  // private chat. Upgrade bridges to the existing FR-53 candidate service with
  // a stable `sticky:<noteId>` dedupe key; the candidate still needs inbox
  // approval. No model, notification, group/third-party capture.
  final stickyNoteService = StickyNoteService(
    database: storage.database,
    cipher: storage.cipher,
    clock: clock,
    writeAudit: SqliteAuditLog.recordInTransaction,
    createCommitmentCandidate: (request) async {
      final created = await commitmentService.createCandidate(
        ownerAccountId: request.ownerAccountId,
        aiAccountId: request.aiAccountId,
        title: request.title,
        startsAt: request.startsAt,
        utcOffsetMinutes: request.utcOffsetMinutes,
        evidenceLevel: 'user_stated',
        source: 'chat_rule',
        confidence: 100,
        quote: request.quote,
        sourceMessageIds: request.sourceMessageIds,
        dedupeKey: request.dedupeKey,
      );
      if (created.isErr) return Err(created.failureOrNull!);
      final view = created.value['commitment'];
      if (view is! Map) {
        return err(FailureCode.internal, 'Commitment candidate is invalid');
      }
      return Ok(view.cast<String, Object?>());
    },
    readCommitmentCandidate:
        (
          tx, {
          required ownerAccountId,
          required aiAccountId,
          required commitmentId,
        }) => commitmentService.readForStickyInTransaction(
          tx,
          ownerAccountId: ownerAccountId,
          aiAccountId: aiAccountId,
          commitmentId: commitmentId,
        ),
  );
  stickyObserver = StickyNoteObserver(service: stickyNoteService);
  final companionInbox = ProposalInboxService(
    database: storage.database,
    aboutMe: aboutMeService,
    diary: diaryService,
    commitments: commitmentService,
    sticky: stickyNoteService,
    clock: clock,
    writeAudit: SqliteAuditLog.recordInTransaction,
  );
  final creativeTimeZone = const UserTimeZone(Duration.zero);
  final reportsService = ReportsService(
    store: SqliteReportsStore(database: storage.database),
    activitySource: creativeActivity,
    clock: clock,
    timeZone: creativeTimeZone,
    targetProvider: SqliteReportTargetProvider(creativeDirectory),
    letterWriter: const TemplateReportLetterWriter(),
    generationEnabled: false,
  );
  final radioService = RadioService(
    store: SqliteRadioStore(database: storage.database),
    scriptSource: const TemplateRadioScriptSource(),
    voice: const UnavailableCreativeVoiceSynthesizer(),
    generationEnabled: false,
    clock: clock,
    timeZone: creativeTimeZone,
    targetProvider: SqliteRadioTargetProvider(
      directory: creativeDirectory,
      voices: SqliteCreativeVoiceDirectory(database: storage.database),
    ),
  );
  // CR-02: owner-encrypted capsules delivered by the AI itself into an already
  // consented owner↔AI private chat. Never creates a conversation or model run.
  final timeCapsuleService = TimeCapsuleService(
    database: storage.database,
    cipher: storage.cipher,
    store: messages,
    clock: clock,
    writeAudit: SqliteAuditLog.recordInTransaction,
  );
  // CR-01 灵魂画布：服务端分配笔画 seq 的差集同步源，AI 参与默认 off，导出只存
  // 带“共创”标注的清单；无实时推送、无模型自动作画（端口不装配）。
  final canvasService = CanvasService(
    database: storage.database,
    cipher: storage.cipher,
    clock: clock,
    writeAudit: SqliteAuditLog.recordInTransaction,
  );
  // CR-11 语音信箱：本人留言与 AI 主动留言（日限+静默窗闸门）。转写端口未配置
  // 时保持 pending/失败降级，绝不伪造转写；附件归属在留言事务内用 Tx 直接
  // 校验（仅本人上传的 voice/audio 附件可作为留言音频；事务 Zone 内不能再调
  // 外层 Database）。
  final voicemailService = VoicemailService(
    database: storage.database,
    cipher: storage.cipher,
    clock: clock,
    writeAudit: SqliteAuditLog.recordInTransaction,
    attachmentExists:
        (
          tx, {
          required String ownerAccountId,
          required String attachmentId,
        }) async {
          final rows = await tx.query(
            'SELECT owner_account_id, kind, mime FROM attachments WHERE id=?',
            [attachmentId],
          );
          if (rows.isEmpty) return false;
          final row = rows.single;
          return row['owner_account_id'] == ownerAccountId &&
              row['kind'] == 'voice' &&
              (row['mime']! as String).startsWith('audio/');
        },
  );
  // CR-04 情绪天气：双方今日天气手选/可选推断；AI 关怀只做闸门评估与事件
  // 记录（默认关闭、每日 1 次、静默窗），不接生产主动发言链。
  final moodService = MoodService(
    database: storage.database,
    cipher: storage.cipher,
    clock: clock,
    writeAudit: SqliteAuditLog.recordInTransaction,
  );
  // CR-08 AI 群主持人：复用 M04 group_ai_settings，开启即按口径 A-4 联动自主
  // 插话；≥30s 间隔、每日上限、关闭立即生效，实际发言仍由既有群触发链负责。
  final hostingService = HostingService(
    database: storage.database,
    cipher: storage.cipher,
    clock: clock,
    writeAudit: SqliteAuditLog.recordInTransaction,
  );
  // CR-09 生成式礼物：approvalRequired 固定开启，批准才送达，转赠需对方接受，
  // 全部标注“生成”；本片不生图、不投递消息（FR-59 生成与内容审核在生成侧）。
  final giftsService = GiftsService(
    database: storage.database,
    cipher: storage.cipher,
    clock: clock,
    writeAudit: SqliteAuditLog.recordInTransaction,
  );
  // CR-10 记忆博物馆：AI 提议一律待人批准才上墙，ownerOnly/both 隐私分级，
  // 可撤下；生产记忆/相册授权源未接，sourceConfirmed 只是声明并如实标注。
  final museumService = MuseumService(
    database: storage.database,
    cipher: storage.cipher,
    clock: clock,
    writeAudit: SqliteAuditLog.recordInTransaction,
  );
  // CR-05 双人小剧场：剧本/世界书、加密回合、存档快照续玩、带“生成”标注的
  // 集锦与人工审查后才生效的呈现层风格预设；Narrator 未配置时回合如实返回
  // modelUnavailable，剧场内容不写人格卡或正式记忆。
  final theaterService = TheaterService(
    database: storage.database,
    cipher: storage.cipher,
    clock: clock,
    writeAudit: SqliteAuditLog.recordInTransaction,
  );
  // M08 阶段七：同一组语音实例同时供给 HTTP 路由与实时会话（1v1 通话/群语音房），
  // 保证某 AI 的音色档案在朗读、试听与通话中是同一份。厂商适配器未配置时保持
  // 既有的“只降文字”语义，宿主照常启动。
  final voiceProfiles = SqliteVoiceProfiles(
    database: storage.database,
    clock: clock,
  );
  final voiceGateway = VoiceGateway(
    profiles: voiceProfiles,
    tts: ttsAdapter ?? const UnavailableTtsAdapter(),
    asr: asrAdapter ?? const UnavailableAsrAdapter(),
    clock: clock,
    defaultBinding: defaultVoice,
  );
  final voiceCalls = SqliteCallService(
    database: storage.database,
    clock: clock,
  );
  final callBrain = runtime == null
      ? null
      : buildCallBrain(
          database: storage.database,
          cipher: storage.cipher,
          clock: clock,
          chat: statelessChat,
        );
  final callMedia = CallMediaService(
    database: storage.database,
    clock: clock,
    voice: voiceGateway,
    profiles: voiceProfiles,
    calls: voiceCalls,
    messages: messages,
    cipher: storage.cipher,
    brain: callBrain,
    vision: buildVisionUnderstanding(),
  );
  Future<String?> voiceRoomDisplayName(String accountId) async {
    final rows = await storage.database.query(
      'SELECT display_name FROM account WHERE id = ? AND disabled = 0',
      [accountId],
    );
    if (rows.isEmpty) return null;
    final value = rows.single['display_name'];
    return value is String ? value : null;
  }

  voiceRooms = VoiceRoomService(
    database: storage.database,
    clock: clock,
    cipher: storage.cipher,
    voice: voiceGateway,
    messages: messages,
    displayName: voiceRoomDisplayName,
    brain: callBrain,
  );
  return [
    SystemModule(
      config: config,
      clock: clock,
      audit: storage.auditLog,
      urlGuard: urlGuard,
    ),
    storage,
    AccountsModule(domain: accounts),
    AdminAuditModule(
      reader: AdminAuditReader(database: storage.database, clock: clock),
    ),
    AdminUsageModule(
      reader: AdminUsageReader(database: storage.database, clock: clock),
    ),
    MessagesModule(
      store: messages,
      appendIncoming: ownerIncoming.append,
      authenticate: DbAuthenticator(accounts).call,
      scheduled: scheduledMessages,
      reactions: reactions,
      search: messageSearch,
      pins: pins,
      blind: blindIndex,
      favorites: favorites,
      attachments: attachments,
      flash: flashPhotos,
      clock: clock,
    ),
    AttachmentsModule(attachments: attachments),
    SocialModule(
      direct: direct,
      conversations: conversations,
      database: storage.database,
      clock: clock,
    ),
    // 阶段六 FR-24：群投票/接龙/待办/群相册/群文件/群日历。
    GroupToolsModule(
      database: storage.database,
      cipher: storage.cipher,
      clock: clock,
      accounts: accounts,
      audit: storage.auditLog,
      attachments: attachments,
      mediaDir: '${config.dataDir}/media',
    ),
    MomentsModule(moments: moments, accounts: accounts),
    WorldModule(
      layouts: SqliteSpaceLayoutStore(database: storage.database, clock: clock),
      presence: presenceService,
      avatars: SqliteAvatarRegistry(database: storage.database, clock: clock),
      clock: clock,
    ),
    ModelsModule(
      runtime: runtime,
      providerDiscoveryRequest: providerDiscoveryRequest,
      db: storage.database,
      cipher: storage.cipher,
      urlGuard: urlGuard,
      clock: clock,
    ),
    VoiceModule.explicit(
      profiles: voiceProfiles,
      gateway: voiceGateway,
      calls: voiceCalls,
      ownership: DatabaseVoiceOwnership(storage.database),
      vendorStatus: vendorStatus,
    ),
    VoiceSessionsModule(
      callMedia: callMedia,
      rooms: voiceRooms,
      database: storage.database,
      authenticate: DbAuthenticator(accounts).call,
      gateway: voiceGateway,
    ),
    SocialLevelModule(
      service: levels,
      authenticate: DbAuthenticator(accounts).call,
      clock: clock,
    ),
    groupRules,
    OwnerAiReplyStatusModule(database: storage.database),
    OwnerReplyPreferencesModule(
      ownerReplyPreferences,
      DbAuthenticator(accounts).call,
    ),
    OwnerMemoryNotesModule(ownerMemoryNotes, DbAuthenticator(accounts).call),
    OwnerAutoMemoryModule(ownerAutoMemory, DbAuthenticator(accounts).call),
    CompanionModule(
      aboutMe: aboutMeService,
      diary: diaryService,
      commitments: commitmentService,
      inbox: companionInbox,
      authenticate: DbAuthenticator(accounts).call,
    ),
    StickyNoteModule(
      service: stickyNoteService,
      authenticate: DbAuthenticator(accounts).call,
    ),
    // M07 活人感默认装配：settings capability + the owner-direct reply adapter
    // (already wired above), no timer and no model work of its own.
    BrainLivenessModule(
      database: storage.database,
      clock: clock,
      settings: brainSettings,
      liveness: brainLiveness,
    ),
    AndroidPrivateChatModule(),
    OwnerRuleGreetingModule(
      OwnerRuleGreeting(
        database: storage.database,
        messages: messages,
        clock: clock,
      ),
    ),
    // Model-driven proactive contact. Without a model runtime the settings and
    // global-stop routes still work, but every due slot ends silently as
    // modelUnavailable: no model call, no append, no watermark, no token.
    OwnerModelProactiveModule(
      runtime == null
          ? OwnerModelProactive.withoutModel(
              database: storage.database,
              messages: messages,
              clock: clock,
              lifeContext: proactiveLife,
              history: proactiveHistory,
            )
          : OwnerModelProactive(
              database: storage.database,
              messages: messages,
              clock: clock,
              chat: runtime.chat,
              lifeContext: proactiveLife,
              history: proactiveHistory,
            ),
    ),
    PersonaModule(
      database: storage.database,
      cipher: storage.cipher,
      clock: clock,
      authenticate: DbAuthenticator(accounts).call,
    ),
    // M06 持续生活引擎默认装配：60s rule heartbeat, durable state and the
    // read-only life route; the P2 persona sync is bounded and best-effort.
    LifeModule(
      database: storage.database,
      clock: clock,
      service: lifeService,
      personaSync: lifePersonaSync,
      scheduler: lifeScheduler,
      presenceBridge: lifePresence,
    ),
    CreativeAuthorizationModule(
      store: creativeAuthorization,
      activityWriter: creativeActivityWriter,
    ),
    GoalsModule(
      service: goalsService,
      authenticate: DbAuthenticator(accounts).call,
    ),
    ReportsModule(service: reportsService, enableTimer: false),
    RadioModule(service: radioService, enableTimer: false),
    // 30s due-delivery tick; without an existing consented private chat the
    // capsule stays sealed and is retried, never delivered elsewhere.
    TimeCapsulesModule(
      service: timeCapsuleService,
      authenticate: DbAuthenticator(accounts).call,
    ),
    CanvasModule(
      service: canvasService,
      authenticate: DbAuthenticator(accounts).call,
    ),
    VoicemailModule(
      service: voicemailService,
      authenticate: DbAuthenticator(accounts).call,
    ),
    MoodModule(
      service: moodService,
      authenticate: DbAuthenticator(accounts).call,
    ),
    HostingModule(
      service: hostingService,
      authenticate: DbAuthenticator(accounts).call,
    ),
    GiftsModule(
      service: giftsService,
      authenticate: DbAuthenticator(accounts).call,
    ),
    MuseumModule(
      service: museumService,
      authenticate: DbAuthenticator(accounts).call,
    ),
    TheaterModule(
      service: theaterService,
      authenticate: DbAuthenticator(accounts).call,
    ),
    LifecycleModule(
      clock: clock,
      audit: storage.auditLog,
      exportService: chatExport,
      quota: QuotaService(
        store: SqliteQuotaStore(database: storage.database, clock: clock),
      ),
      cleanup: CleanupService(
        store: SqliteCleanupStore(database: storage.database, clock: clock),
        clock: clock,
        audit: storage.auditLog,
      ),
      importService: ImportService(newId: _randomImportId),
      importSink: SqliteImportSink(
        database: storage.database,
        cipher: storage.cipher,
        clock: clock,
      ),
      departure: DepartureService(
        store: SqliteDepartureStore(
          database: storage.database,
          // 独占附件 blob 在事务提交后从真实媒体目录删除。
          mediaDir: '${config.dataDir}/media',
        ),
        clock: clock,
        audit: storage.auditLog,
      ),
    ),
  ];
}

/// 审计 A-02：导入冲突时生成的新 id 用安全随机值，避免进程内计数器在重启后
/// 重复导致主键冲突。
String _randomImportId(String kind) {
  final random = Random.secure();
  final bytes = List<int>.generate(12, (_) => random.nextInt(256));
  return '$kind-${base64UrlEncode(bytes).replaceAll('=', '')}';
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
  final registry = Registry();
  final DoubaoVoiceVendorConfig? voiceVendor = modules != null
      ? null
      : await DoubaoVoiceVendorConfig.load(
          dataDir: config.dataDir,
          environment: environment,
          onWarning: onVoiceConfigWarning,
        );
  final list =
      modules ?? defaultModules(config, clock, voiceVendor: voiceVendor);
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
  return Host._(registry, pipeline, auth, voiceStreams: voiceStreams);
}
