import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/ai/attention/attention_loop.dart';
import 'package:jingyu_host/src/ai/context/activity_evidence.dart';
import 'package:jingyu_host/src/ai/context/attention_decision.dart';
import 'package:jingyu_host/src/ai/life/life_scheduler.dart';
import 'package:jingyu_host/src/ai/organism/organism_events.dart';
import 'package:jingyu_host/src/composition/attention_modules.dart';
import 'package:jingyu_host/src/composition/migration_plan.dart';
import 'package:jingyu_host/src/models/model_gateway.dart';
import 'package:jingyu_host/src/models/openai_chat_adapter.dart';
import 'package:jingyu_host/src/social/owner_ai_direct_consent.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:test/test.dart';

const _owner = 'attention-owner';
const _aiAccount = 'attention-ai';
const _profile = 'attention-profile';

void main() {
  late SqliteDatabase db;
  late FakeClock clock;
  late _FakeAttentionEvidence evidence;
  late OrganismAttentionDecisionJournal journal;
  late AttentionLoop loop;

  setUp(() async {
    db = await SqliteDatabase.open(':memory:', migrations: defaultMigrationPlan());
    clock = FakeClock(DateTime.utc(2026, 12, 25, 4));
    await db.execute(
      "INSERT INTO account VALUES (?, ?, 'human', 0, 0, 'fixture', 0, 0)",
      [_owner, _owner],
    );
    await db.execute(
      "INSERT INTO account VALUES (?, ?, 'ai', 0, 0, NULL, 0, 0)",
      [_aiAccount, _aiAccount],
    );
    await db.execute('INSERT INTO ai_operator VALUES (?, ?)', [_aiAccount, _owner]);
    await db.execute('INSERT INTO ai_profile VALUES (?, ?)', [_profile, _aiAccount]);
    await _openGrant(db, clock);
    evidence = _FakeAttentionEvidence(_validEvidence(clock));
    journal = OrganismAttentionDecisionJournal(database: db, clock: clock);
    loop = AttentionLoop(evidence: evidence, journal: journal, clock: clock);
  });

  tearDown(() async => db.close());

  test('valid activity with real activity_log progress continues and repeat is idempotent', () async {
    final turn = (await loop.beforeOwnerReply(
      ownerId: _owner,
      aiProfileId: _profile,
      aiAccountId: _aiAccount,
      triggerId: 'reply-1',
    ))!;

    clock.advance(const Duration(seconds: 2));
    final decision = await loop.afterOwnerReplyCommitted(
      turn,
      replyMessageId: 'message-reply-1',
    );

    expect(decision.choice, AttentionChoice.continueActivity);
    expect(decision.progress, AttentionProgress.observed);
    expect(decision.previousVersion, 2);
    expect(decision.version, 2);
    expect(decision.worldRevision, 7);
    expect(decision.evidenceRefs, contains('world/action:reading-1@2'));
    expect(decision.progressRefs, ['activity_log:progress-1']);
    expect(decision.replyMessageId, 'message-reply-1');
    final readCount = evidence.reads;

    // A repeated delivery callback returns the recorded choice. It neither
    // re-reads a changed world nor starts/resumes anything.
    evidence.value = _evidence(
      clock,
      current: _activity(clock, state: 'cancelled', phase: 'cancelled', performing: false),
      actions: [_projected(clock, state: 'failed', revision: 4)],
      progress: const [],
    );
    final repeated = await loop.afterOwnerReplyCommitted(
      turn,
      replyMessageId: 'message-reply-1',
    );
    expect(repeated.toJson(), decision.toJson());
    expect(repeated.choice, AttentionChoice.continueActivity);
    expect(evidence.reads, readCount);

    final events = await _attentionEvents(db);
    expect(events, hasLength(1));
    expect(events.single.sourceRevision, 1);
    expect(events.single.audience, 'owner_private');
    expect(events.single.authEpoch, 1);
    expect(events.single.payload['choice'], 'continue');
    expect(events.single.payload['progress'], 'observed');
  });

  test('cancellation during the reply abandons old activity despite old progress', () async {
    final turn = (await loop.beforeOwnerReply(
      ownerId: _owner,
      aiProfileId: _profile,
      aiAccountId: _aiAccount,
      triggerId: 'reply-cancelled',
    ))!;
    evidence.value = _evidence(
      clock,
      current: _activity(clock, state: 'cancelled', phase: 'cancelled', performing: false),
      actions: [_projected(clock, state: 'failed', revision: 4)],
    );

    final decision = await loop.afterOwnerReplyCommitted(
      turn,
      replyMessageId: 'message-cancelled',
    );

    expect(decision.choice, AttentionChoice.abandonActivity);
    expect(decision.reason, 'cancelled');
    expect(decision.progress, AttentionProgress.unknown);
    expect(decision.version, 4);
    expect(decision.progressRefs, isEmpty);
  });

  test('replacement during the reply abandons the original action version', () async {
    final turn = (await loop.beforeOwnerReply(
      ownerId: _owner,
      aiProfileId: _profile,
      aiAccountId: _aiAccount,
      triggerId: 'reply-replaced',
    ))!;
    evidence.value = _evidence(
      clock,
      current: _activity(
        clock,
        actionId: 'reading-2',
        state: 'acting',
        phase: 'acting',
      ),
      actions: [
        _projected(clock, state: 'failed', revision: 4),
        _projected(
          clock,
          stableSourceId: 'action:reading-2',
          state: 'in_progress',
          revision: 2,
        ),
      ],
    );

    final decision = await loop.afterOwnerReplyCommitted(
      turn,
      replyMessageId: 'message-replaced',
    );

    expect(decision.choice, AttentionChoice.abandonActivity);
    expect(decision.reason, 'replaced');
    expect(decision.actionId, 'reading-1');
    expect(decision.version, 4);
  });

  test('authorization revocation abandons and records the current auth epoch', () async {
    final turn = (await loop.beforeOwnerReply(
      ownerId: _owner,
      aiProfileId: _profile,
      aiAccountId: _aiAccount,
      triggerId: 'reply-revoked',
    ))!;
    await OwnerAiDirectConsent(database: db, clock: clock).revoke(
      ownerId: _owner,
      aiProfileId: _profile,
      expectedRevision: 1,
    );
    evidence.value = _evidence(
      clock,
      authorized: false,
      authEpoch: 2,
      current: null,
      actions: const [],
      progress: const [],
    );

    final decision = await loop.afterOwnerReplyCommitted(
      turn,
      replyMessageId: 'message-revoked',
    );

    expect(decision.choice, AttentionChoice.abandonActivity);
    expect(decision.reason, 'authorization_revoked');
    expect(decision.authEpoch, 2);
    expect((await _attentionEvents(db)).single.authEpoch, 2);
  });

  test('plan-only evidence remains unknown and never invents continuation progress', () async {
    evidence.value = _evidence(
      clock,
      current: _activity(
        clock,
        state: 'reserved',
        phase: 'beforeDeparture',
        currentActivity: null,
        performing: false,
        noActingAt: true,
      ),
      actions: [_projected(clock, state: 'planned', revision: 1)],
      progress: const [],
    );
    final turn = (await loop.beforeOwnerReply(
      ownerId: _owner,
      aiProfileId: _profile,
      aiAccountId: _aiAccount,
      triggerId: 'reply-plan-only',
    ))!;

    final decision = await loop.afterOwnerReplyCommitted(
      turn,
      replyMessageId: 'message-plan-only',
    );

    expect(decision.choice, AttentionChoice.unknown);
    expect(decision.reason, 'plan_without_progress');
    expect(decision.progress, AttentionProgress.unknown);
    expect(decision.progressRefs, isEmpty);
    expect(decision.version, 1);
    expect(decision.toJson().containsKey('progressPercent'), isFalse);
  });

  test('acting without a real progress row defers instead of continuing', () async {
    evidence.value = _evidence(clock, progress: const []);
    final turn = (await loop.beforeOwnerReply(
      ownerId: _owner,
      aiProfileId: _profile,
      aiAccountId: _aiAccount,
      triggerId: 'reply-no-progress',
    ))!;

    final decision = await loop.afterOwnerReplyCommitted(
      turn,
      replyMessageId: 'message-no-progress',
    );

    expect(decision.choice, AttentionChoice.deferActivity);
    expect(decision.reason, 'progress_not_observed');
    expect(decision.progress, AttentionProgress.unknown);
    expect(decision.progressRefs, isEmpty);
  });

  test('scheduler consumption preserves original choices and only continue+observed is eligible', () async {
    final cipher = AesGcmColumnCipher(List<int>.generate(32, (i) => i));
    addTearDown(cipher.dispose);
    final scheduler = LifeScheduler(
      database: db,
      cipher: cipher,
      clock: clock,
      chat: _unusedChat,
      attentionDecisions: journal,
    );
    final ai = AiId.parse(_profile);

    Future<AttentionSchedulingResult?> run(
      String actionId,
      String triggerId,
      AttentionEvidenceSnapshot baseline,
      AttentionEvidenceSnapshot after,
    ) async {
      evidence.value = baseline;
      final turn = (await loop.beforeOwnerReply(
        ownerId: _owner,
        aiProfileId: _profile,
        aiAccountId: _aiAccount,
        triggerId: triggerId,
      ))!;
      evidence.value = after;
      final decision = await loop.afterOwnerReplyCommitted(
        turn,
        replyMessageId: 'message-$triggerId',
      );
      expect(
        decision.actionId,
        actionId,
        reason: 'the captured turn must be the scenario action',
      );
      return scheduler.attentionSchedulingForActivity(_owner, ai, actionId);
    }

    final continued = await run(
      'reading-c',
      'scheduler-continue',
      _evidence(
        clock,
        current: _activity(clock, actionId: 'reading-c'),
        actions: [_projected(clock, stableSourceId: 'action:reading-c')],
        progress: [_progress(clock)],
      ),
      _evidence(
        clock,
        current: _activity(clock, actionId: 'reading-c'),
        actions: [_projected(clock, stableSourceId: 'action:reading-c')],
        progress: [_progress(clock)],
      ),
    );
    expect(continued!.choice, AttentionChoice.continueActivity);
    expect(continued.canContinueExisting, isTrue);

    // The loop's baseline has real progress for reading-d; after the reply no
    // progress row exists, so the decision is defer with progress unknown.
    evidence.value = _evidence(
      clock,
      current: _activity(clock, actionId: 'reading-d'),
      actions: [_projected(clock, stableSourceId: 'action:reading-d')],
      progress: [_progress(clock)],
    );
    final deferTurn = (await loop.beforeOwnerReply(
      ownerId: _owner,
      aiProfileId: _profile,
      aiAccountId: _aiAccount,
      triggerId: 'scheduler-defer',
    ))!;
    evidence.value = _evidence(
      clock,
      current: _activity(clock, actionId: 'reading-d'),
      actions: [_projected(clock, stableSourceId: 'action:reading-d')],
      progress: const [],
    );
    await loop.afterOwnerReplyCommitted(
      deferTurn,
      replyMessageId: 'message-scheduler-defer',
    );
    final deferred = await scheduler.attentionSchedulingForActivity(
      _owner,
      ai,
      'reading-d',
    );
    expect(deferred!.choice, AttentionChoice.deferActivity);
    expect(deferred.canContinueExisting, isFalse);

    // Abandon: original action gets a failed revision during the reply.
    evidence.value = _evidence(
      clock,
      current: _activity(clock, actionId: 'reading-a'),
      actions: [_projected(clock, stableSourceId: 'action:reading-a')],
    );
    final abandonTurn = (await loop.beforeOwnerReply(
      ownerId: _owner,
      aiProfileId: _profile,
      aiAccountId: _aiAccount,
      triggerId: 'scheduler-abandon',
    ))!;
    evidence.value = _evidence(
      clock,
      current: _activity(
        clock,
        actionId: 'reading-a',
        state: 'cancelled',
        phase: 'cancelled',
        performing: false,
      ),
      actions: [
        _projected(
          clock,
          stableSourceId: 'action:reading-a',
          state: 'failed',
          revision: 4,
        ),
      ],
    );
    await loop.afterOwnerReplyCommitted(
      abandonTurn,
      replyMessageId: 'message-scheduler-abandon',
    );
    final abandoned = await scheduler.attentionSchedulingForActivity(
      _owner,
      ai,
      'reading-a',
    );
    expect(abandoned!.choice, AttentionChoice.abandonActivity);
    expect(abandoned.canContinueExisting, isFalse);

    // Unknown: plan-only evidence.
    evidence.value = _evidence(
      clock,
      current: _activity(
        clock,
        actionId: 'reading-u',
        state: 'reserved',
        phase: 'beforeDeparture',
        currentActivity: null,
        performing: false,
        noActingAt: true,
      ),
      actions: [
        _projected(
          clock,
          stableSourceId: 'action:reading-u',
          state: 'planned',
          revision: 1,
        ),
      ],
      progress: const [],
    );
    final unknownTurn = (await loop.beforeOwnerReply(
      ownerId: _owner,
      aiProfileId: _profile,
      aiAccountId: _aiAccount,
      triggerId: 'scheduler-unknown',
    ))!;
    await loop.afterOwnerReplyCommitted(
      unknownTurn,
      replyMessageId: 'message-scheduler-unknown',
    );
    final unknown = await scheduler.attentionSchedulingForActivity(
      _owner,
      ai,
      'reading-u',
    );
    expect(unknown!.choice, AttentionChoice.unknown);
    expect(unknown.canContinueExisting, isFalse);

    // A continue without observed progress is never eligible.
    await journal.record(
      AttentionDecision(
        ownerId: _owner,
        aiProfileId: _profile,
        triggerId: 'scheduler-unverified',
        replyMessageId: 'message-unverified',
        choice: AttentionChoice.continueActivity,
        reason: 'manual_unverified',
        progress: AttentionProgress.unknown,
        actionId: 'reading-x',
        activity: 'reading',
        authEpoch: 1,
        previousVersion: 2,
        version: 2,
        worldRevision: 7,
        decidedAt: clock.now(),
        evidenceRefs: const ['world/action:reading-x@2'],
        progressRefs: const [],
      ),
    );
    final unverified = await scheduler.attentionSchedulingForActivity(
      _owner,
      ai,
      'reading-x',
    );
    expect(unverified!.choice, AttentionChoice.continueActivity);
    expect(unverified.canContinueExisting, isFalse);
  });
}

Future<void> _openGrant(SqliteDatabase db, FakeClock clock) async {
  final result = await OwnerAiDirectConsent(database: db, clock: clock).open(
    ownerId: _owner,
    aiProfileId: _profile,
    expectedRevision: 0,
  );
  expect(result.isOk, isTrue, reason: '${result.failureOrNull}');
}

Future<List<OrganismEvent>> _attentionEvents(SqliteDatabase db) =>
    OrganismEventStore(database: db, clock: FakeClock(DateTime.utc(2026))).listEvents(
      ownerId: _owner,
      aiProfileId: _profile,
      sourceDomain: 'attention',
    );

final class _FakeAttentionEvidence implements AttentionEvidencePort {
  _FakeAttentionEvidence(this.value);
  AttentionEvidenceSnapshot value;
  int reads = 0;

  @override
  Future<AttentionEvidenceSnapshot> read({
    required String ownerId,
    required String aiProfileId,
    required String aiAccountId,
  }) async {
    reads++;
    return value;
  }
}

AttentionEvidenceSnapshot _validEvidence(FakeClock clock) => _evidence(clock);

AttentionEvidenceSnapshot _evidence(
  FakeClock clock, {
  bool authorized = true,
  int authEpoch = 1,
  CurrentActivityEvidence? current,
  List<PresenceActionEvidence>? actions,
  List<ActivityProgressEvidence>? progress,
}) => AttentionEvidenceSnapshot(
  authorized: authorized,
  authEpoch: authEpoch,
  current: current ?? _activity(clock),
  actions: actions ?? [_projected(clock)],
  progress: progress ?? [_progress(clock)],
);

CurrentActivityEvidence _activity(
  FakeClock clock, {
  String actionId = 'reading-1',
  String state = 'acting',
  String phase = 'acting',
  String? currentActivity = 'reading',
  bool performing = true,
  DateTime? actingAt,
  bool noActingAt = false,
}) => CurrentActivityEvidence(
  actionId: actionId,
  activity: 'reading',
  state: state,
  phase: phase,
  currentActivity: currentActivity,
  publicLabel: '看书',
  performing: performing,
  redacted: false,
  revision: 7,
  windowStart: clock.now().subtract(const Duration(minutes: 5)),
  windowEnd: clock.now().add(const Duration(minutes: 25)),
  actingAt: noActingAt ? null : (actingAt ?? clock.now().subtract(const Duration(minutes: 4))),
  updatedAt: clock.now(),
);

PresenceActionEvidence _projected(
  FakeClock clock, {
  String stableSourceId = 'action:reading-1',
  String state = 'in_progress',
  int revision = 2,
}) => PresenceActionEvidence(
  stableSourceId: stableSourceId,
  operation: 'action',
  activity: 'reading',
  state: state,
  sourceRevision: revision,
  instanceSeq: 9,
  occurredAt: clock.now().subtract(const Duration(minutes: 4)),
);

ActivityProgressEvidence _progress(FakeClock clock) => ActivityProgressEvidence(
  id: 'progress-1',
  activity: 'reading',
  occurredAt: clock.now().subtract(const Duration(minutes: 1)),
);

Future<Result<ChatCompletion>> _unusedChat({
  required String ownerId,
  required AiId ai,
  required List<ChatTurn> turns,
  required String requestId,
  required BudgetLayer layer,
  required TrustedChatContext context,
  int? maxTokens,
  String? expectedProviderId,
  String? expectedModel,
}) async => err(FailureCode.modelUnavailable, 'unused');
