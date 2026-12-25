import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import '../../message_event_publisher.dart';
import '../agent/agent_broker.dart';
import '../ai/context/attention_decision.dart';
import '../ai/context/request_time_snapshot.dart';
import '../ai/context/short_term_p2.dart';
import '../ai/memory/owner_auto_memory.dart';
import '../ai/image/image_vision_service.dart';
import '../ai/memory/kurolace_runtime.dart';
import '../ai/memory/local_kurolace_embedder.dart';
import '../ai/memory/memory_embedding_store.dart';
import '../ai/memory/memory_recall_log.dart';
import '../ai/memory/memory_recall_ports.dart';
import '../ai/memory/memory_recall_service.dart';
import '../ai/memory/memory_recall_types.dart';
import '../ai/memory/owner_recall_authorization.dart';
import '../ai/memory/owner_memory_notes.dart';
import '../ai/memory/owner_reply_preferences.dart';
import '../brain/owner_about_me_context_port.dart';
import '../brain/owner_direct_history.dart';
import '../brain/owner_history_context_port.dart';
import '../ai/persona/reply_prompt_templates.dart';
import '../ai/prediction/reply_decision.dart';
import '../ai/social_level/sqlite_social_level_store.dart';
import '../brain/brain_liveness_settings.dart';
import '../brain/brain_module.dart';
import '../brain/group_rules_module.dart';
import '../brain/owner_ai_direct_reply_observer.dart';
import '../brain/owner_ai_reply_status_module.dart';
import '../brain/owner_direct_admission.dart';
import '../brain/owner_reply_liveness.dart';
import '../brain/owner_s1_dispatch.dart';
import '../brain/semantic_memory.dart';
import '../creative/sticky/sticky_observer.dart';
import '../messages/accepted_message_observer.dart';
import '../messages/blind_index.dart';
import '../storage/message_append_port.dart';
import '../messages/sqlite_message_store.dart';
import '../models/binding_matrix.dart';
import '../models/budget_gate.dart';
import '../models/model_runtime.dart';
import '../social/owner_ai_direct_consent.dart';
import '../models/provider_registry.dart';
import '../models/stateless_owner_chat.dart';
import '../models/usage_meter.dart';
import '../social/group_ai_policy.dart';
import '../storage/database.dart';
import 'composition_inputs.dart';
import 'agent_modules.dart';
import 'memory_recall_adapter.dart';
import 'image_vision_context_adapter.dart';

typedef BrainInputs = ({
  StoragePorts storage,
  Clock clock,
  ModelRuntime? runtime,
  BudgetGate budgetGate,
  StatelessOwnerChat? statelessChat,
  SqliteMessageStore messages,
  BlindIndexService blindIndex,
  SqliteSocialLevelStore levels,
  OwnerReplyPreferences preferences,
  OwnerMemoryNotes memoryNotes,
  OwnerAutoMemory autoMemory,
  OwnerSemanticMemory? semanticMemory,
  OwnerAboutMeContextPort? aboutMeContext,
  OwnerHistoryContextPort? historyContext,
  OwnerDirectHistory? history,
  ImageVisionService? imageVision,
  StickyNoteObserver stickyObserver,
  MessageEventPublisher? publisher,
  AgentBroker? agentBroker,
  AgentPlainReplyFallbackSlot? agentFallback,
  ShortTermP2Slot? shortTermP2,

  /// PR-2C-3：可选最小注意力闭环（只读捕获 + 提交后决定记录）。null 保持旧路径。
  OwnerReplyAttentionHook? attention,

  /// Shared local Kurolace runtime (same instance as the agent semantic memory).
  /// Null (or a missing model) keeps the semantic channels off and falls back to
  /// lexical recall — never a remote/provider embedding.
  KurolaceRuntime? kurolaceRuntime,

  /// Recall preset limits for ordinary S2 turns. Null uses [RecallLimits]'
  /// calibrated production defaults; the three shipped presets are resolved by
  /// the composition root so the brain layer never reads settings itself.
  RecallLimits? recallLimits,
});

typedef BrainComposition = ({
  GroupRulesModule groupRulesModule,
  OwnerAiReplyStatusModule ownerAiReplyStatusModule,
  BrainLivenessModule brainLivenessModule,
});

/// R3/M4 shared atomic group AI commit: gate → canonical append → admission in
/// one transaction, with M1 index/event lanes registered by the appender.
/// [mentioned] selects the S1 mention reply or the autonomous interjection
/// branch of the same policy; a duplicate append never consumes a second slot.
S1CommitPost groupAiCommitPost({
  required Database database,
  required Clock clock,
  required SqliteMessageStore messages,
}) {
  return ({
    required conversationId,
    required roundId,
    required actorAccountId,
    required day,
    required clientMsgId,
    required body,
    required mentioned,
  }) async {
    final policy = GroupAiPolicy(
      actorId: AccountId.parse(actorAccountId),
      database: database,
      clock: clock,
      budgetDay: (_) => day as BudgetDay,
    );
    final group = ConversationId.parse(conversationId);
    // P2-09: the gate, the message and the admission slot share one
    // transaction, so a failed append (or a crash before commit) never
    // spends a group AI posting slot. M1: the same transaction also
    // registers the `group_ai` index and event lanes, so the accepted
    // reply owns its post-commit fan-out with independent receipts.
    return database.transaction<S1AppendResult?>((tx) async {
      final gate = await policy.mayPostInTransaction(
        tx,
        group,
        roundId: roundId,
        mentioned: mentioned,
      );
      if (gate.isErr) return null;
      final appended = await messages.appendInTransaction(
        tx,
        conversationId: conversationId,
        senderId: actorAccountId,
        clientMsgId: clientMsgId,
        kind: MessageKind.text,
        body: body,
        origin: MessageOrigin.groupAi,
      );
      if (appended.isErr) {
        return (ok: false, duplicate: false, messageId: null, body: null);
      }
      if (appended.value.duplicate) {
        // A replay of an already-stored reply must not spend another
        // slot, even when the round cap would allow a new post.
        return (
          ok: true,
          duplicate: true,
          messageId: appended.value.message.messageId,
          body: appended.value.message.body,
        );
      }
      final consumed = await policy.tryConsumePostInTransaction(
        tx,
        group,
        roundId: roundId,
        mentioned: mentioned,
      );
      if (consumed.isErr) {
        // The gate just passed inside this serialized transaction; any
        // denial still rolls the appended message back rather than
        // committing a message without its slot.
        throw StateError('Group AI post admission changed before commit');
      }
      return (
        ok: true,
        duplicate: false,
        messageId: appended.value.message.messageId,
        body: appended.value.message.body,
      );
    });
  };
}

/// Canonical, active AI members of the source group, in join order. Only groups
/// whose shared settings enable autonomous interjection yield candidates; the
/// per-target resolve/budget/gate still re-verify everything at commit time.
S1InterjectTargets groupAiInterjectionTargets(Database database) {
  return (incoming) async {
    final rows = await database.query(
      '''
SELECT a.id AS id FROM group_ai_settings s
JOIN social_conversations g ON g.id=s.group_id AND g.id=?
JOIN social_members m ON m.conversation_id=g.id
JOIN account a ON a.id=m.account_id AND a.kind='ai' AND a.disabled=0
JOIN ai_operator o ON o.ai_id=a.id
JOIN account h ON h.id=o.operator_id AND h.kind='human' AND h.disabled=0
JOIN ai_profile p ON p.account_id=a.id
WHERE s.autonomous_interjection=1
ORDER BY m.rowid, a.id
''',
      [incoming.conversationId],
    );
    return [for (final row in rows) row['id']! as String];
  };
}

/// Production autonomous-interjection dispatch, also used by integration tests
/// so the real composition wiring is exercised rather than a test-only copy.
OwnerGroupInterjectionDispatch composeGroupInterjection({
  required Database database,
  required Clock clock,
  required SqliteMessageStore messages,
  required BudgetGate budgetGate,
  required OwnerDirectAdmission admission,
}) {
  return OwnerGroupInterjectionDispatch((
    targets: groupAiInterjectionTargets(database),
    resolve: admission.resolve,
    budget: budgetGate.inspect,
    commitPost: groupAiCommitPost(
      database: database,
      clock: clock,
      messages: messages,
    ),
    indexMessage: null,
  ));
}

/// Reply policy and S1 dispatch are composed only after their model,
/// conversation, identity and companion predecessors exist. The fanout is still
/// deferred by GroupRulesModule until registry.boot().
BrainComposition composeBrain(BrainInputs inputs) {
  final storage = inputs.storage;
  final clock = inputs.clock;
  final admission = OwnerDirectAdmission(
    database: storage.database,
    socialLevel: ({required owner, required ai}) async {
      final result = await inputs.levels.get(owner: owner, ai: ai);
      return result.valueOrNull?.level?.wire;
    },
  );
  final budgetGate = inputs.budgetGate;
  final budget = budgetGate.inspect;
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
  final replyDecision = OwnerReplyDecisionService.forHost(
    database: storage.database,
    cipher: storage.cipher,
    clock: clock,
    runtime: inputs.runtime,
  );
  // P1-4b ordinary-S2 recall. Per-AI recall authorization must be explicitly
  // enabled by the owner and the live grant must still match the captured
  // identity and revision; no row, disabled, revoked or re-bound grants deny.
  final recallBlindIndex = BlindIndexService(
    database: storage.database,
    cipher: storage.cipher,
  );
  final recallAuthorization = OwnerRecallAuthorization(
    database: storage.database,
    clock: clock,
  );
  final recallService = MemoryRecallService(
    database: storage.database,
    cipher: storage.cipher,
    tokenizer: BlindIndexService.tokensFor,
    tokenHasher: recallBlindIndex.tokenHmacs,
    embeddings: MemoryEmbeddingStore(
      database: storage.database,
      cipher: storage.cipher,
      modelKey: 'kurolace:embed-small-zh-v1.1:512:v1',
      clock: clock,
    ),
    // Shared local Kurolace embedder: the same model instance as the agent
    // semantic memory. Missing model => null embedder, lexical fallback; no
    // remote provider is ever called from this path.
    embedder:
        localKurolaceEmbedderFor(inputs.kurolaceRuntime) ??
        (String _) async => null,
    grantVerifier: (tx, request) async {
      final grant = await OwnerAiDirectConsent.resolveInTx(
        tx,
        ownerAccountId: request.ownerAccountId,
        conversationId: request.conversationId,
      );
      if (grant == null ||
          grant.aiProfileId != request.aiProfileId ||
          grant.aiAccountId != request.aiAccountId ||
          grant.revision != request.grantRevision) {
        return RecallGrantCheck.stale;
      }
      return RecallGrantCheck.allowed;
    },
    authorizer: (tx, request) => recallAuthorization.isAuthorizedInTx(
      tx,
      ownerAccountId: request.ownerAccountId,
      aiProfileId: request.aiProfileId,
    ),
    log: MemoryRecallLog(database: storage.database, clock: clock),
  );
  final ownerReplies = OwnerAiDirectReplyObserver(
    database: storage.database,
    cipher: storage.cipher,
    messages: inputs.messages,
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
    preferences: inputs.preferences,
    memoryNotes: inputs.memoryNotes,
    autoMemory: inputs.autoMemory,
    semanticMemory: inputs.semanticMemory,
    aboutMeContext: inputs.aboutMeContext,
    historyContext: inputs.historyContext,
    history: inputs.history,
    memoryRecall: memoryRecallPortFor(
      recallService,
      authorization: recallAuthorization,
    ),
    imageVisionContext: inputs.imageVision == null
        ? null
        : imageVisionContextPortFor(inputs.imageVision!),
    liveness: brainLiveness,
    replyDecision: replyDecision,
    chat: inputs.statelessChat,
    publisher: inputs.publisher,
    agentBroker: inputs.agentBroker,
    // R3/T1: one shared request clock for direct replies. Each request captures
    // an immutable UTC/IANA/interval/cutoff/authorization snapshot once.
    requestTimeClock: RequestTimeClock(clock: clock),
    shortTermP2: inputs.shortTermP2,
    attention: inputs.attention,
  );
  inputs.agentFallback?.delegate = ownerReplies.onAcceptedPlain;
  final commitPost = groupAiCommitPost(
    database: storage.database,
    clock: clock,
    messages: inputs.messages,
  );
  final s1Dispatch = OwnerS1Dispatch((
    resolve: admission.resolve,
    budget: budgetGate.inspect,
    commitPost: commitPost,
    // The durable per-destination queue indexes and publishes group AI replies
    // after commit; the S1-specific inline index hook stays for custom callers.
    indexMessage: null,
  ));
  // R3/M4: real autonomous-interjection entry. It shares the S1 resolve/budget
  // and the exact same atomic commit, but posts with mentioned:false.
  final interjectionDispatch = OwnerGroupInterjectionDispatch((
    targets: groupAiInterjectionTargets(storage.database),
    resolve: admission.resolve,
    budget: budgetGate.inspect,
    commitPost: commitPost,
    indexMessage: null,
  ));
  return (
    groupRulesModule: GroupRulesModule(
      composeObservers: (rules) => [
        AcceptedMessageObserverEntry('rules', rules),
        AcceptedMessageObserverEntry('ownerReplies', ownerReplies),
        AcceptedMessageObserverEntry('autoMemory', inputs.autoMemory),
        AcceptedMessageObserverEntry('sticky', inputs.stickyObserver),
      ],
      interject: (incoming, reply) => interjectionDispatch.dispatch((
        messageId: incoming.messageId,
        conversationId: incoming.conversationId,
        senderId: incoming.senderId,
        seq: incoming.seq,
      ), reply),
      dispatch: (incoming, target, reply) => s1Dispatch.dispatch(
        (
          messageId: incoming.messageId,
          conversationId: incoming.conversationId,
          senderId: incoming.senderId,
          seq: incoming.seq,
        ),
        target,
        reply,
      ),
    ),
    ownerAiReplyStatusModule: OwnerAiReplyStatusModule(
      database: storage.database,
      directHistory: inputs.history,
    ),
    brainLivenessModule: BrainLivenessModule(
      database: storage.database,
      clock: clock,
      settings: brainSettings,
      liveness: brainLiveness,
    ),
  );
}
