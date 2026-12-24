import 'package:jingyu_core/jingyu_core.dart';

import '../ai/companion/about_me.dart';
import '../ai/companion/commitments.dart';
import '../ai/companion/companion_module.dart';
import '../ai/companion/diary.dart';
import '../ai/companion/image_approval.dart';
import '../ai/companion/owner_about_me_context.dart';
import '../ai/companion/owner_about_me_context_module.dart';
import '../ai/companion/owner_diary_material_settings.dart';
import '../ai/companion/owner_diary_material_settings_module.dart';
import '../ai/companion/proposal_inbox.dart';
import '../ai/history/owner_history_backfill.dart';
import '../ai/history/owner_history_backfill_module.dart';
import '../ai/memory/kurolace_assets.dart';
import '../ai/memory/kurolace_runtime.dart';
import '../ai/memory/owner_auto_memory.dart';
import '../ai/memory/owner_auto_memory_module.dart';
import '../ai/memory/owner_history_context.dart';
import '../ai/memory/owner_history_context_module.dart';
import '../ai/memory/owner_memory_notes.dart';
import '../ai/memory/owner_memory_notes_module.dart';
import '../ai/memory/owner_recall_authorization.dart';
import '../ai/memory/owner_recall_authorization_module.dart';
import '../ai/memory/owner_memory_library.dart';
import '../ai/memory/owner_memory_library_module.dart';
import '../ai/memory/owner_memory_authorization.dart';
import '../ai/summary/owner_conversation_summary.dart';
import '../ai/summary/owner_conversation_summary_module.dart';
import '../ai/visibility/owner_visibility.dart';
import '../ai/visibility/owner_visibility_module.dart';
import '../ai/noreply/owner_noreply.dart';
import '../ai/noreply/owner_noreply_module.dart';
import '../ai/meme/owner_meme_library.dart';
import '../ai/meme/owner_meme_library_module.dart';
import '../ai/memory/owner_reply_preferences.dart';
import '../ai/memory/owner_reply_preferences_module.dart';
import '../ai/organism/commitment_followup_service.dart';
import '../ai/organism/organism_commitment_switch.dart';
import '../brain/semantic_memory.dart';
import '../brain/semantic_memory_module.dart';
import '../creative/sticky/sticky_module.dart';
import '../creative/sticky/sticky_observer.dart';
import '../creative/sticky/sticky_service.dart';
import '../messages/attachments.dart';
import '../models/model_runtime.dart';
import '../moments/moments_service.dart';
import '../social/owner_ai_direct_consent.dart';
import '../storage/sqlite_audit_log.dart';
import 'companion_ports.dart';
import 'composition_inputs.dart';
import 'image_approval_applier.dart';
import 'media_ports.dart';
import 'usage_recording.dart';

typedef CompanionInputs = ({
  StoragePorts storage,
  Clock clock,
  AuthPorts auth,
  MomentService moments,
  AttachmentService attachments,

  /// 模型工作进程已装配时提供；日记 writer 经 B0 chat 绑定生成正文。
  /// 为 null 时日记保持 modelUnavailable 诚实路径，不伪造模板日记。
  ModelRuntime? runtime,

  /// 组合根共享的本地 Kurolace 运行时；null 时本 composer 自建一个。
  KurolaceRuntime? kurolaceRuntime,

  /// PR-1 开关原值（`JINGYU_ORGANISM_COMMITMENT_PROJECTION`）：约定状态变更
  /// 事件只在开关非 off 时采集进 organism 事件账本。缺失/非法/不匹配 = off。
  String? organismCommitmentProjection,
});

typedef CompanionComposition = ({
  OwnerReplyPreferences preferences,
  OwnerMemoryNotes memoryNotes,
  OwnerAutoMemory autoMemory,
  OwnerSemanticMemory semanticMemory,
  OwnerHistoryBackfill historyBackfill,
  OwnerAboutMeContext aboutMeContext,
  OwnerMemoryLibrary memoryLibrary,
  OwnerConversationSummary conversationSummary,
  OwnerVisibility visibility,
  OwnerNoReply noreply,
  OwnerMemeLibrary memeLibrary,
  OwnerHistoryContext historyContext,
  OwnerRecallAuthorization recallAuthorization,
  StickyNoteObserver stickyObserver,
  KurolaceRuntime kurolaceRuntime,
  OwnerReplyPreferencesModule ownerReplyPreferencesModule,
  OwnerMemoryNotesModule ownerMemoryNotesModule,
  OwnerAutoMemoryModule ownerAutoMemoryModule,
  OwnerSemanticMemoryModule ownerSemanticMemoryModule,
  OwnerHistoryBackfillModule ownerHistoryBackfillModule,
  OwnerAboutMeContextModule ownerAboutMeContextModule,
  OwnerMemoryLibraryModule ownerMemoryLibraryModule,
  OwnerConversationSummaryModule ownerConversationSummaryModule,
  OwnerVisibilityModule ownerVisibilityModule,
  OwnerNoReplyModule ownerNoReplyModule,
  OwnerMemeLibraryModule ownerMemeLibraryModule,
  OwnerHistoryContextModule ownerHistoryContextModule,
  OwnerRecallAuthorizationModule ownerRecallAuthorizationModule,
  OwnerDiaryMaterialSettings diaryMaterial,
  OwnerDiaryMaterialSettingsModule ownerDiaryMaterialModule,
  CompanionModule companionModule,
  StickyNoteModule stickyNoteModule,
  ImageApprovalService imageApprovals,
});

/// Companion and sticky notes belong together: sticky candidates call the real
/// commitment service, and their observer feeds the later brain fanout.
CompanionComposition composeCompanion(CompanionInputs inputs) {
  final storage = inputs.storage;
  final clock = inputs.clock;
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
  final ownerAutoMemory = OwnerAutoMemory(
    database: storage.database,
    cipher: storage.cipher,
    clock: clock,
  );
  final kurolaceRoot = resolveKurolaceAssetRoot();
  final kurolaceRuntime =
      inputs.kurolaceRuntime ??
      KurolaceRuntime(
        embedModelDir: '$kurolaceRoot/kurolace-embed-small-zh-v1.1',
        rerankerModelDir: '$kurolaceRoot/kurolace-reranker-tiny-zh-v1',
      );
  final kurolaceRanker = kurolaceRuntime.rank;
  // T4: recorder resolver for provider embedding attempts. Noop without a
  // complete budget configuration (legacy unmetered fallback).
  recorder({required String ownerId, required AiId ai}) => usageRecorderFor(
    db: storage.database,
    clock: clock,
    ownerId: ownerId,
    ai: ai,
  );
  final semanticMemory = OwnerSemanticMemory(
    database: storage.database,
    cipher: storage.cipher,
    clock: clock,
    // 旧路径：内置 Kurolace；contextualTaskRanker 提供时优先（有 embedding 绑定走
    // Provider 向量检索，无绑定/失败回退 Kurolace，均不可用则保持最新优先）。
    // T4: task-aware ranker receives the trusted source-message task/attempt id
    // so the provider attempt is metered under the original AI; budget denial
    // or unknown usage returns Err and falls back to Kurolace like any failure.
    // P0-C：云端 embedding 是明文外发，必须另有独立远程授权；在 M2 的每 AI
    // 召回授权落地前不注入 remoteAuthorized，默认拒绝云端出站，仅走本机路径。
    ranker: kurolaceRanker,
    contextualTaskRanker: embeddingRankFor(
      database: storage.database,
      cipher: storage.cipher,
      urlGuard: storage.urlGuard,
      clock: clock,
      localFallback: kurolaceRanker,
      usageRecorderFor: recorder,
    ),
  );
  final aboutMeService = AboutMeService(
    database: storage.database,
    cipher: storage.cipher,
    clock: clock,
    writeAudit: SqliteAuditLog.recordInTransaction,
  );
  final historyBackfill = OwnerHistoryBackfill(
    database: storage.database,
    clock: clock,
  );
  final ownerAboutMeContext = OwnerAboutMeContext(
    database: storage.database,
    clock: clock,
    aboutMe: aboutMeService,
  );
  final memoryLibrary = OwnerMemoryLibrary(
    database: storage.database,
    cipher: storage.cipher,
    resolveGrant: (tx, {required ownerAccountId, required aiProfileId}) async {
      final grant = await OwnerAiDirectConsent.resolveForAiInTx(
        tx,
        ownerAccountId: ownerAccountId,
        aiProfileId: aiProfileId,
      );
      if (grant == null) return null;
      final target = await OwnerAutoMemoryTarget.targetInTx(tx, grant);
      return (
        conversationId: grant.conversationId,
        revision: grant.revision,
        targetToken: target?.token,
      );
    },
  );
  final conversationSummary = OwnerConversationSummary(
    database: storage.database,
    cipher: storage.cipher,
    clock: clock,
    resolveGrant: (tx, {required ownerAccountId, required aiProfileId}) async {
      final grant = await OwnerAiDirectConsent.resolveForAiInTx(
        tx,
        ownerAccountId: ownerAccountId,
        aiProfileId: aiProfileId,
      );
      if (grant == null) return null;
      return (conversationId: grant.conversationId, revision: grant.revision);
    },
  );
  final visibility = OwnerVisibility(
    database: storage.database,
    cipher: storage.cipher,
  );
  final noreply = OwnerNoReply(database: storage.database, clock: clock);
  final memeLibrary = OwnerMemeLibrary(
    database: storage.database,
    clock: clock,
  );
  final ownerHistoryContext = OwnerHistoryContext(
    database: storage.database,
    clock: clock,
  );
  final ownerRecallAuthorization = OwnerRecallAuthorization(
    database: storage.database,
    clock: clock,
  );
  final diaryMaterial = OwnerDiaryMaterialSettings(
    database: storage.database,
    clock: clock,
  );
  final diaryService = DiaryService(
    database: storage.database,
    cipher: storage.cipher,
    clock: clock,
    writeAudit: SqliteAuditLog.recordInTransaction,
    writer: inputs.runtime == null
        ? null
        : diaryWriterFor(
            runtime: inputs.runtime!,
            database: storage.database,
            clock: clock,
            cipher: storage.cipher,
            materialSettings: diaryMaterial,
          ),
    materialScope: ({required ownerAccountId, required aiAccountId}) async {
      final rows = await storage.database.query(
        'SELECT id FROM ai_profile WHERE account_id = ?',
        [aiAccountId],
      );
      if (rows.length != 1) return (itinerary: false, chat: false);
      final switches = await diaryMaterial.switchesFor(
        owner: ownerAccountId,
        aiProfileId: rows.single['id'] as String,
      );
      return (itinerary: switches.readItinerary, chat: switches.readChat);
    },
  );
  // PR-1 约定事件挂点：只在开关非 off 的实例上采集；关闭时事件出口是 no-op，
  // 约定域既有审计/状态机不变。
  final organismCommitments = OrganismCommitmentFollowups(
    database: storage.database,
    cipher: storage.cipher,
    clock: clock,
    config: OrganismCommitmentSwitch.parse(inputs.organismCommitmentProjection),
  );
  final commitmentService = CommitmentService(
    database: storage.database,
    cipher: storage.cipher,
    clock: clock,
    writeAudit: SqliteAuditLog.recordInTransaction,
    onCommitmentEvent: organismCommitments.recordCommitmentEventInTx,
  );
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
  final stickyObserver = StickyNoteObserver(service: stickyNoteService);
  // AC-12: generated-image approvals live in the same owner inbox. The applier
  // is composed with the real diary/moment/attachment services, never HTTP.
  final approvalComposition = ImageApprovalComposition(
    diary: diaryService,
    moments: inputs.moments,
    attachments: inputs.attachments,
  );
  final imageApprovals = ImageApprovalService(
    database: storage.database,
    cipher: storage.cipher,
    clock: clock,
    writeAudit: SqliteAuditLog.recordInTransaction,
    applier: approvalComposition.apply,
    prepareMomentAttachment: approvalComposition.prepareMomentAttachment,
  );
  final companionInbox = ProposalInboxService(
    database: storage.database,
    aboutMe: aboutMeService,
    diary: diaryService,
    commitments: commitmentService,
    sticky: stickyNoteService,
    imageApprovals: imageApprovals,
    clock: clock,
    writeAudit: SqliteAuditLog.recordInTransaction,
  );
  return (
    preferences: ownerReplyPreferences,
    memoryNotes: ownerMemoryNotes,
    autoMemory: ownerAutoMemory,
    semanticMemory: semanticMemory,
    historyBackfill: historyBackfill,
    aboutMeContext: ownerAboutMeContext,
    memoryLibrary: memoryLibrary,
    conversationSummary: conversationSummary,
    visibility: visibility,
    noreply: noreply,
    historyContext: ownerHistoryContext,
    recallAuthorization: ownerRecallAuthorization,
    memeLibrary: memeLibrary,
    stickyObserver: stickyObserver,
    kurolaceRuntime: kurolaceRuntime,
    ownerReplyPreferencesModule: OwnerReplyPreferencesModule(
      ownerReplyPreferences,
      inputs.auth.authenticate,
    ),
    ownerMemoryNotesModule: OwnerMemoryNotesModule(
      ownerMemoryNotes,
      inputs.auth.authenticate,
    ),
    ownerAutoMemoryModule: OwnerAutoMemoryModule(
      ownerAutoMemory,
      inputs.auth.authenticate,
    ),
    ownerSemanticMemoryModule: OwnerSemanticMemoryModule(
      semanticMemory,
      inputs.auth.authenticate,
    ),
    ownerHistoryBackfillModule: OwnerHistoryBackfillModule(
      historyBackfill,
      inputs.auth.authenticate,
    ),
    ownerAboutMeContextModule: OwnerAboutMeContextModule(
      ownerAboutMeContext,
      inputs.auth.authenticate,
    ),
    ownerMemoryLibraryModule: OwnerMemoryLibraryModule(
      memoryLibrary,
      inputs.auth.authenticate,
    ),
    ownerConversationSummaryModule: OwnerConversationSummaryModule(
      conversationSummary,
      inputs.auth.authenticate,
    ),
    ownerVisibilityModule: OwnerVisibilityModule(
      visibility,
      inputs.auth.authenticate,
    ),
    ownerNoReplyModule: OwnerNoReplyModule(noreply, inputs.auth.authenticate),
    ownerMemeLibraryModule: OwnerMemeLibraryModule(
      memeLibrary,
      inputs.auth.authenticate,
    ),
    ownerHistoryContextModule: OwnerHistoryContextModule(
      ownerHistoryContext,
      inputs.auth.authenticate,
    ),
    ownerRecallAuthorizationModule: OwnerRecallAuthorizationModule(
      ownerRecallAuthorization,
      inputs.auth.authenticate,
    ),
    diaryMaterial: diaryMaterial,
    ownerDiaryMaterialModule: OwnerDiaryMaterialSettingsModule(
      diaryMaterial,
      inputs.auth.authenticate,
    ),
    companionModule: CompanionModule(
      aboutMe: aboutMeService,
      diary: diaryService,
      commitments: commitmentService,
      inbox: companionInbox,
      authenticate: inputs.auth.authenticate,
      imageApprovals: imageApprovals,
    ),
    stickyNoteModule: StickyNoteModule(
      service: stickyNoteService,
      authenticate: inputs.auth.authenticate,
    ),
    imageApprovals: imageApprovals,
  );
}
