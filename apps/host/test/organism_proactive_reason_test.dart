/// PR-4A：普通主动由头、生成准入、延迟投递重验、投递去重与失效传播。
///
/// 真实 SQLite（defaultMigrationPlan）+ 真实 AES + 固定时钟 + 真实授权。
/// 生成/消息/回执/配额用可计数确定性替身，覆盖 GPT 2026-12-26 03:11 批准的阻断条件。
library;

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/ai/companion/companion_support.dart';
import 'package:jingyu_host/src/ai/organism/commitment_followup_projection.dart';
import 'package:jingyu_host/src/ai/organism/organism_events.dart';
import 'package:jingyu_host/src/ai/organism/organism_memory_models.dart';
import 'package:jingyu_host/src/ai/organism/organism_memory_store.dart';
import 'package:jingyu_host/src/ai/organism/organism_memory_switch.dart';
import 'package:jingyu_host/src/ai/organism/organism_proactive_reason.dart';
import 'package:jingyu_host/src/composition/migration_plan.dart';
import 'package:jingyu_host/src/social/owner_ai_direct_consent.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
import 'package:jingyu_host/src/storage/delete_watermark.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:test/test.dart';

const _owner = 'pro-owner';
const _ai = 'pro-ai';
const _profile = 'pro-profile';
const _otherOwner = 'pro-other-owner';
const _otherAi = 'pro-other-ai';
const _otherProfile = 'pro-other-profile';
const _pilot = 'pilot:$_owner:$_profile';

Future<void> _seedAccount(SqliteDatabase db, String id, String kind) async {
  final role = kind == 'ai' ? null : 'fixture';
  await db.execute(
    'INSERT OR IGNORE INTO account VALUES (?, ?, ?, 0, 0, ?, 0, 0)',
    [id, id, kind, role],
  );
}

final class _ProactiveHarness {
  _ProactiveHarness(this.db, this.clock, this.cipher);

  final SqliteDatabase db;
  final FakeClock clock;
  final AesGcmColumnCipher cipher;

  OrganismMemoryStore memory({String switchValue = 'off'}) =>
      OrganismMemoryStore(
        database: db,
        cipher: cipher,
        clock: clock,
        config: OrganismMemorySwitch.parse(switchValue),
      );

  OrganismProactiveReasonService service({
    String switchValue = _pilot,
    ProactiveGenerator? generator,
  }) {
    final gen =
        generator ??
        (reason) async => ProactiveDraftContent(
          body: '想问问你近况如何',
          modelUsage: <String, Object?>{
            'promptTokens': 12,
            'completionTokens': 4,
          },
        );
    return OrganismProactiveReasonService(
      database: db,
      cipher: cipher,
      clock: clock,
      config: ProactiveReasonSwitch.parse(switchValue),
      generator: gen,
      messageSink: messageSink,
      receiptSink: receiptSink,
      quotaSink: quotaSink,
    );
  }

  int messages = 0;
  int receipts = 0;
  int quotas = 0;
  int modelCalls = 0;
  bool sinkThrows = false;

  Future<String> messageSink({
    required String ownerId,
    required String aiProfileId,
    required String body,
    required String reasonKey,
  }) async {
    if (sinkThrows) throw StateError('sink interrupted');
    messages++;
    return 'msg-$messages';
  }

  Future<String> receiptSink({
    required String attemptId,
    required String messageId,
    required DateTime deliveredAt,
  }) async {
    receipts++;
    return 'rcpt-$receipts';
  }

  Future<void> quotaSink({
    required String attemptId,
    required Map<String, Object?> modelUsage,
  }) async {
    quotas++;
  }

  Future<List<OrganismEvent>> events([String? domain]) => OrganismEventStore(
    database: db,
    clock: clock,
  ).listEvents(ownerId: _owner, aiProfileId: _profile, sourceDomain: domain);

  Future<List<Map<String, Object?>>> attempts() =>
      service().attemptsFor(ownerId: _owner, aiProfileId: _profile);

  Future<int> openGrant() async {
    final opened = await OwnerAiDirectConsent(
      database: db,
      clock: clock,
    ).open(ownerId: _owner, aiProfileId: _profile, expectedRevision: 0);
    expect(opened.isOk, isTrue, reason: '${opened.failureOrNull}');
    return opened.value['revision']! as int;
  }

  Future<void> revokeGrant(int revision) async {
    final revoked = await OwnerAiDirectConsent(database: db, clock: clock)
        .revoke(
          ownerId: _owner,
          aiProfileId: _profile,
          expectedRevision: revision,
        );
    expect(revoked.isOk, isTrue, reason: '${revoked.failureOrNull}');
  }

  Future<void> insertCommitment({
    required String id,
    required String startsAt,
    String? endsAt,
    String status = 'confirmed',
    int scheduleGeneration = 1,
    int revision = 1,
  }) async {
    final now = clock.now().toUtc().toIso8601String();
    await db.execute(
      '''INSERT OR REPLACE INTO companion_commitments
(id, ai_account_id, owner_account_id, title, detail, starts_at, ends_at,
 utc_offset_minutes, status, evidence_level, source, confidence, quote,
 source_message_ids, dedupe_key, reminder_offsets_minutes, created_at, updated_at,
 decided_at, completed_at, candidate_expires_at, revision, schedule_generation)
VALUES (?, ?, ?, ?, NULL, ?, ?, 480, ?, 'user_stated', 'owner_manual', 100, NULL,
 '[]', ?, '[4320,0]', ?, ?, NULL, NULL, NULL, ?, ?)''',
      [
        id,
        _ai,
        _owner,
        cipher.encrypt(
          '约定',
          aad: companionAad('companion_commitments', 'title', [
            _owner,
            _ai,
            id,
          ]),
        ),
        startsAt,
        endsAt ?? startsAt,
        status,
        id,
        now,
        now,
        revision,
        scheduleGeneration,
      ],
    );
  }

  Future<void> emitCommitmentEvent({
    required String id,
    required String status,
    required String startsAt,
    String? endsAt,
    int scheduleGeneration = 1,
    int revision = 1,
    int authEpoch = 1,
  }) async {
    final store = OrganismEventStore(database: db, clock: clock);
    final result = await store.recordEvent(
      ownerId: _owner,
      aiProfileId: _profile,
      sourceDomain: 'companion',
      stableSourceId: id,
      sourceRevision: revision,
      kind: 'commitment.$status',
      occurredAt: clock.now().toUtc(),
      evidenceLevel: 'owner_action',
      audience: 'owner_private',
      authEpoch: authEpoch,
      payload: commitmentEventPayload(
        status: status,
        revision: revision,
        scheduleGeneration: scheduleGeneration,
        scheduleId: '$id-g$scheduleGeneration',
        startsAt: startsAt,
        endsAt: endsAt ?? startsAt,
        utcOffsetMinutes: 480,
        sourceMessageIds: const <String>['msg-1'],
      ),
    );
    expect(result.isOk, isTrue, reason: '${result.failureOrNull}');
  }

  Future<ProactiveReason> reasonForCommitment(String id) async {
    final evaluation = await service().evaluateReason(
      ownerId: _owner,
      aiProfileId: _profile,
    );
    expect(evaluation.outcome, 'allowed', reason: evaluation.outcome);
    expect(evaluation.reason!.stableSourceId, id);
    return evaluation.reason!;
  }

  Future<ProactiveDraft> draftFor(ProactiveReason reason) async {
    final generated = await service().generate(
      ownerId: _owner,
      aiProfileId: _profile,
      settingsRevision: 1,
      personaVersion: 1,
    );
    expect(generated.allowed, isTrue, reason: generated.reasonCode);
    return generated.draft!;
  }
}

void main() {
  late SqliteDatabase db;
  late AesGcmColumnCipher cipher;
  late FakeClock clock;
  late _ProactiveHarness harness;

  setUp(() async {
    db = await SqliteDatabase.open(
      ':memory:',
      migrations: defaultMigrationPlan(),
    );
    cipher = AesGcmColumnCipher(List<int>.generate(32, (i) => i));
    clock = FakeClock(DateTime.utc(2026, 12, 25, 4));
    await _seedAccount(db, _owner, 'human');
    await _seedAccount(db, _ai, 'ai');
    await db.execute('INSERT INTO ai_operator VALUES (?, ?)', [_ai, _owner]);
    await db.execute('INSERT INTO ai_profile VALUES (?, ?)', [_profile, _ai]);
    await _seedAccount(db, _otherOwner, 'human');
    await _seedAccount(db, _otherAi, 'ai');
    await db.execute('INSERT INTO ai_operator VALUES (?, ?)', [
      _otherAi,
      _otherOwner,
    ]);
    await db.execute('INSERT INTO ai_profile VALUES (?, ?)', [
      _otherProfile,
      _otherAi,
    ]);
    harness = _ProactiveHarness(db, clock, cipher);
  });

  tearDown(() async {
    await db.close();
    cipher.dispose();
  });

  group('开关与授权隔离', () {
    test('off 零生成零投递零事件；shadow 只算不生效；无授权零候选', () async {
      await harness.insertCommitment(
        id: 'commit-1',
        startsAt: '2026-12-25T03:00:00.000Z',
      );
      await harness.emitCommitmentEvent(
        id: 'commit-1',
        status: 'confirmed',
        startsAt: '2026-12-25T03:00:00.000Z',
      );
      final off = await harness
          .service(switchValue: 'off')
          .evaluateReason(ownerId: _owner, aiProfileId: _profile);
      expect(off.outcome, 'switch_off');
      final offGenerate = await harness
          .service(switchValue: 'off')
          .generate(
            ownerId: _owner,
            aiProfileId: _profile,
            settingsRevision: 1,
            personaVersion: 1,
          );
      expect(offGenerate.allowed, isFalse);

      final ungranted = await harness.service().evaluateReason(
        ownerId: _owner,
        aiProfileId: _profile,
      );
      expect(ungranted.outcome, 'no_grant');

      await harness.openGrant();
      final shadow = await harness
          .service(switchValue: 'shadow')
          .evaluateReason(ownerId: _owner, aiProfileId: _profile);
      expect(shadow.outcome, 'shadow');
      expect(shadow.reason, isNotNull);
      final shadowGenerate = await harness
          .service(switchValue: 'shadow')
          .generate(
            ownerId: _owner,
            aiProfileId: _profile,
            settingsRevision: 1,
            personaVersion: 1,
          );
      expect(shadowGenerate.allowed, isFalse);
    });
  });

  group('由头准入与新进展', () {
    test('无由头→no_reason；仅旧记忆无新进展→no_new_progress；有效约定→可生成', () async {
      await harness.openGrant();
      final empty = await harness.service().evaluateReason(
        ownerId: _owner,
        aiProfileId: _profile,
      );
      expect(empty.outcome, 'no_reason');

      await harness.insertCommitment(
        id: 'commit-1',
        startsAt: '2026-12-25T03:00:00.000Z',
      );
      await harness.emitCommitmentEvent(
        id: 'commit-1',
        status: 'confirmed',
        startsAt: '2026-12-25T03:00:00.000Z',
      );
      final allowed = await harness.service().evaluateReason(
        ownerId: _owner,
        aiProfileId: _profile,
      );
      expect(allowed.outcome, 'allowed');
      expect(allowed.reason!.stableSourceId, 'commit-1');
      expect(allowed.reason!.kind, ProactiveReasonKind.commitmentFollowup);

      final noProgress = await harness.service().evaluateReason(
        ownerId: _owner,
        aiProfileId: _profile,
        lastContactAt: clock.now().toUtc().add(const Duration(hours: 1)),
      );
      expect(noProgress.outcome, 'no_new_progress');

      final generated = await harness.service().generate(
        ownerId: _owner,
        aiProfileId: _profile,
        settingsRevision: 1,
        personaVersion: 1,
      );
      expect(generated.allowed, isTrue);
      expect(generated.draft, isNotNull);
      expect(generated.draft!.reason.stableSourceId, 'commit-1');
    });

    test('仅有效旧记忆但无新进展不足以主动联系', () async {
      await harness.openGrant();
      final store = harness.memory(switchValue: _pilot);
      await store.writeMemory(
        ownerId: _owner,
        aiProfileId: _profile,
        draft: MemoryDraft(
          id: 'mem-1',
          kind: MemoryKind.experience,
          status: OrganismMemoryStatus.active,
          evidence: MemoryEvidence.hostDecision,
          lossability: MemoryLossability.durable,
          salience: 3,
          content: '我昨天完成了读诗。',
          subjectKey: 'self',
          sceneKey: 'owner_private',
          origin: 'test',
          sources: <MemorySourceInput>[
            MemorySourceInput(
              domain: 'world',
              stableId: 'action:poem-1',
              revision: 5,
              evidence: MemoryEvidence.hostReceipt,
              occurredAt: clock.now().toUtc(),
            ),
          ],
        ),
      );
      final stale = await harness.service().evaluateReason(
        ownerId: _owner,
        aiProfileId: _profile,
        lastContactAt: clock.now().toUtc(),
      );
      expect(stale.outcome, 'no_new_progress');
      final allowed = await harness.service().evaluateReason(
        ownerId: _owner,
        aiProfileId: _profile,
      );
      expect(allowed.outcome, 'allowed');
      expect(allowed.reason!.kind, ProactiveReasonKind.memory);
    });

    test('注意力未结事项也能成为由头', () async {
      await harness.openGrant();
      final store = OrganismEventStore(database: db, clock: clock);
      await store.recordEvent(
        ownerId: _owner,
        aiProfileId: _profile,
        sourceDomain: 'attention',
        stableSourceId: 'owner_reply:req-1',
        sourceRevision: 1,
        kind: 'attention.owner_reply',
        occurredAt: clock.now().toUtc(),
        evidenceLevel: 'host_decision',
        audience: 'owner_private',
        authEpoch: 1,
        payload: <String, Object?>{
          'actionId': 'act-1',
          'choice': 'continue',
          'activityVersion': 2,
          'decidedAt': clock.now().toUtc().toIso8601String(),
          'replyMessageId': 'msg-reply-1',
          'progress': 'observed',
        },
      );
      final evaluation = await harness.service().evaluateReason(
        ownerId: _owner,
        aiProfileId: _profile,
      );
      expect(evaluation.outcome, 'allowed');
      expect(evaluation.reason!.kind, ProactiveReasonKind.openItem);
      expect(evaluation.reason!.stableSourceId, 'act-1');
    });
  });

  group('延迟投递重验与失效', () {
    Future<ProactiveDraft> generateCommitment() async {
      final reason = await harness.reasonForCommitment('commit-1');
      return harness.draftFor(reason);
    }

    test('生成期间取消 → discarded、零消息零配额、用量如实记账', () async {
      await harness.openGrant();
      await harness.insertCommitment(
        id: 'commit-1',
        startsAt: '2026-12-25T03:00:00.000Z',
      );
      await harness.emitCommitmentEvent(
        id: 'commit-1',
        status: 'confirmed',
        startsAt: '2026-12-25T03:00:00.000Z',
      );
      final draft = await generateCommitment();
      await harness.insertCommitment(
        id: 'commit-1',
        startsAt: '2026-12-25T03:00:00.000Z',
        status: 'cancelled',
        revision: 2,
      );
      await harness.emitCommitmentEvent(
        id: 'commit-1',
        status: 'cancelled',
        startsAt: '2026-12-25T03:00:00.000Z',
        revision: 2,
      );
      final outcome = await harness.service().commit(
        ownerId: _owner,
        aiProfileId: _profile,
        draft: draft,
        settingsRevision: 1,
        personaVersion: 1,
      );
      expect(outcome.status, 'discarded');
      expect(outcome.reasonCode, 'cancelled');
      expect(harness.messages, 0);
      expect(harness.quotas, 0);
      expect(outcome.modelUsage['promptTokens'], 12);
      final attempts = await harness.service().attemptsFor(
        ownerId: _owner,
        aiProfileId: _profile,
      );
      expect(attempts, hasLength(1));
      expect(attempts.single['status'], 'discarded');
      expect(attempts.single['reason_code'], 'cancelled');
      expect(attempts.single['model_usage_json'], contains('promptTokens'));
    });

    test('生成期间改期 → discarded（rescheduled），旧稿失效', () async {
      await harness.openGrant();
      await harness.insertCommitment(
        id: 'commit-1',
        startsAt: '2026-12-25T03:00:00.000Z',
      );
      await harness.emitCommitmentEvent(
        id: 'commit-1',
        status: 'confirmed',
        startsAt: '2026-12-25T03:00:00.000Z',
      );
      final draft = await generateCommitment();
      await harness.insertCommitment(
        id: 'commit-1',
        startsAt: '2026-12-25T03:00:00.000Z',
        scheduleGeneration: 2,
        revision: 2,
      );
      await harness.emitCommitmentEvent(
        id: 'commit-1',
        status: 'rescheduled',
        startsAt: '2026-12-25T03:00:00.000Z',
        scheduleGeneration: 2,
        revision: 2,
      );
      final outcome = await harness.service().commit(
        ownerId: _owner,
        aiProfileId: _profile,
        draft: draft,
        settingsRevision: 1,
        personaVersion: 1,
      );
      expect(outcome.status, 'discarded');
      expect(outcome.reasonCode, 'rescheduled');
      expect(harness.messages, 0);
      expect(harness.quotas, 0);
    });

    test('生成期间撤权 → discarded（revoked）', () async {
      await harness.openGrant();
      await harness.insertCommitment(
        id: 'commit-1',
        startsAt: '2026-12-25T03:00:00.000Z',
      );
      await harness.emitCommitmentEvent(
        id: 'commit-1',
        status: 'confirmed',
        startsAt: '2026-12-25T03:00:00.000Z',
      );
      final draft = await generateCommitment();
      await harness.revokeGrant(1);
      final revoked = await harness.service().commit(
        ownerId: _owner,
        aiProfileId: _profile,
        draft: draft,
        settingsRevision: 1,
        personaVersion: 1,
      );
      expect(revoked.status, 'discarded');
      expect(revoked.reasonCode, 'revoked');
      expect(harness.messages, 0);
    });

    test('生成期间删源 → discarded（source_deleted）', () async {
      await harness.openGrant();
      await harness.insertCommitment(
        id: 'commit-1',
        startsAt: '2026-12-25T03:00:00.000Z',
      );
      await harness.emitCommitmentEvent(
        id: 'commit-1',
        status: 'confirmed',
        startsAt: '2026-12-25T03:00:00.000Z',
      );
      final draft = await generateCommitment();
      await DeleteWatermarkStore(database: db, clock: clock).recordDeletion(
        ownerId: _owner,
        scopeKey: 'organism_initiative',
        kind: DeleteWatermarkKind.memory,
        itemId: memorySourceTombstoneKey('commitment', 'commit-1'),
        sequence: 1,
      );
      final deleted = await harness.service().commit(
        ownerId: _owner,
        aiProfileId: _profile,
        draft: draft,
        settingsRevision: 1,
        personaVersion: 1,
      );
      expect(deleted.status, 'discarded');
      expect(deleted.reasonCode, 'source_deleted');
      expect(harness.messages, 0);
    });

    test('静默/滚动 24h/主人停止/锁定回退 → 不生成或旧稿失效', () async {
      await harness.openGrant();
      await harness.insertCommitment(
        id: 'commit-1',
        startsAt: '2026-12-25T03:00:00.000Z',
      );
      await harness.emitCommitmentEvent(
        id: 'commit-1',
        status: 'confirmed',
        startsAt: '2026-12-25T03:00:00.000Z',
      );
      clock.advance(const Duration(hours: 11, minutes: 30));
      final quiet = await harness.service().generate(
        ownerId: _owner,
        aiProfileId: _profile,
        settingsRevision: 1,
        personaVersion: 1,
      );
      expect(quiet.allowed, isFalse);
      expect(quiet.reasonCode, 'quiet_hours');

      clock.set(DateTime.utc(2026, 12, 25, 4));
      final stopped = await harness.service().generate(
        ownerId: _owner,
        aiProfileId: _profile,
        settingsRevision: 1,
        personaVersion: 1,
        ownerStopped: true,
      );
      expect(stopped.allowed, isFalse);
      expect(stopped.reasonCode, 'owner_stopped');

      final draft = await generateCommitment();
      final settingsChanged = await harness.service().commit(
        ownerId: _owner,
        aiProfileId: _profile,
        draft: draft,
        settingsRevision: 2,
        personaVersion: 1,
      );
      expect(settingsChanged.status, 'discarded');
      expect(settingsChanged.reasonCode, 'settings_changed');
      final personaChanged = await harness.service().commit(
        ownerId: _owner,
        aiProfileId: _profile,
        draft: draft,
        settingsRevision: 1,
        personaVersion: 2,
      );
      expect(personaChanged.status, 'discarded');
      expect(personaChanged.reasonCode, 'persona_changed');
      expect(harness.messages, 0);
    });
  });

  group('投递事务、去重与重启', () {
    Future<ProactiveDraft> generateCommitment() async {
      await harness.openGrant();
      await harness.insertCommitment(
        id: 'commit-1',
        startsAt: '2026-12-25T03:00:00.000Z',
      );
      await harness.emitCommitmentEvent(
        id: 'commit-1',
        status: 'confirmed',
        startsAt: '2026-12-25T03:00:00.000Z',
      );
      final reason = await harness.reasonForCommitment('commit-1');
      return harness.draftFor(reason);
    }

    test('同事务：唯一占位+消息+回执+配额+事件+约定占位一次写入；重启与重复提交不重复', () async {
      final draft = await generateCommitment();
      final first = await harness.service().commit(
        ownerId: _owner,
        aiProfileId: _profile,
        draft: draft,
        settingsRevision: 1,
        personaVersion: 1,
      );
      expect(first.delivered, isTrue);
      expect(first.messageId, 'msg-1');
      expect(first.receiptId, 'rcpt-1');
      expect(harness.messages, 1);
      expect(harness.receipts, 1);
      expect(harness.quotas, 1);
      final attempts = await harness.service().attemptsFor(
        ownerId: _owner,
        aiProfileId: _profile,
      );
      expect(attempts, hasLength(1));
      expect(attempts.single['status'], 'delivered');
      expect(
        await db.query(
          'SELECT 1 FROM organism_commitment_followups WHERE root_commitment_id=?',
          ['commit-1'],
        ),
        hasLength(1),
      );
      expect(
        (await harness.events('proactive_reason')).length,
        greaterThanOrEqualTo(1),
      );

      final restarted = harness.service();
      final duplicate = await restarted.commit(
        ownerId: _owner,
        aiProfileId: _profile,
        draft: draft,
        settingsRevision: 1,
        personaVersion: 1,
      );
      expect(duplicate.status, 'discarded');
      expect(duplicate.reasonCode, 'duplicate');
      expect(harness.messages, 1);

      final duplicateGenerate = await harness.service().generate(
        ownerId: _owner,
        aiProfileId: _profile,
        settingsRevision: 1,
        personaVersion: 1,
      );
      expect(duplicateGenerate.allowed, isFalse);
      expect(<String>{
        'no_reason',
        'no_new_progress',
        'duplicate',
      }, contains(duplicateGenerate.reasonCode));

      final recent = await harness.service().rolling24hDeliveredCount(
        ownerId: _owner,
        aiProfileId: _profile,
      );
      expect(recent, 1);
      clock.advance(const Duration(hours: 1));
      await harness.insertCommitment(
        id: 'commit-2',
        startsAt: '2026-12-25T04:30:00.000Z',
      );
      await harness.emitCommitmentEvent(
        id: 'commit-2',
        status: 'confirmed',
        startsAt: '2026-12-25T04:30:00.000Z',
      );
      final otherReason = await harness.service().generate(
        ownerId: _owner,
        aiProfileId: _profile,
        settingsRevision: 1,
        personaVersion: 1,
      );
      expect(otherReason.allowed, isFalse);
      expect(otherReason.reasonCode, 'recently_contacted');
    });

    test('双槽竞争：同一 reason_key 只有一条 delivered 与一条可见消息', () async {
      final draft = await generateCommitment();
      final first = harness.service().commit(
        ownerId: _owner,
        aiProfileId: _profile,
        draft: draft,
        settingsRevision: 1,
        personaVersion: 1,
      );
      final second = harness.service().commit(
        ownerId: _owner,
        aiProfileId: _profile,
        draft: draft,
        settingsRevision: 1,
        personaVersion: 1,
      );
      final outcomes = await Future.wait([first, second]);
      expect(outcomes.where((o) => o.delivered), hasLength(1));
      expect(harness.messages, 1);
      final attempts = await harness.service().attemptsFor(
        ownerId: _owner,
        aiProfileId: _profile,
      );
      expect(attempts.where((a) => a['status'] == 'delivered'), hasLength(1));
    });

    test('提交中断（sink 抛错）→ 全回滚，零消息零配额零投递', () async {
      final draft = await generateCommitment();
      harness.sinkThrows = true;
      final outcome = await harness.service().commit(
        ownerId: _owner,
        aiProfileId: _profile,
        draft: draft,
        settingsRevision: 1,
        personaVersion: 1,
      );
      expect(outcome.status, 'failed');
      expect(harness.messages, 0);
      expect(harness.quotas, 0);
      final attempts = await harness.service().attemptsFor(
        ownerId: _owner,
        aiProfileId: _profile,
      );
      expect(attempts.where((a) => a['status'] == 'delivered'), isEmpty);
    });

    test('重复回执幂等', () async {
      final draft = await generateCommitment();
      final first = await harness.service().commit(
        ownerId: _owner,
        aiProfileId: _profile,
        draft: draft,
        settingsRevision: 1,
        personaVersion: 1,
      );
      expect(first.delivered, isTrue);
      expect(
        await harness.service().recordReceipt(
          attemptId: first.attemptId!,
          receiptId: 'rcpt-1',
          kind: 'delivered',
        ),
        'recorded',
      );
      expect(
        await harness.service().recordReceipt(
          attemptId: first.attemptId!,
          receiptId: 'rcpt-1',
          kind: 'delivered',
        ),
        'duplicate',
      );
      expect(
        await harness.service().receiptsFor(first.attemptId!),
        hasLength(1),
      );
    });

    test('A→B→A：改回原时间但代次已变，旧稿仍失效', () async {
      final draft = await generateCommitment();
      await harness.insertCommitment(
        id: 'commit-1',
        startsAt: '2026-12-25T03:00:00.000Z',
        scheduleGeneration: 2,
        revision: 2,
      );
      await harness.emitCommitmentEvent(
        id: 'commit-1',
        status: 'rescheduled',
        startsAt: '2026-12-25T03:00:00.000Z',
        scheduleGeneration: 2,
        revision: 2,
      );
      await harness.insertCommitment(
        id: 'commit-1',
        startsAt: '2026-12-25T03:00:00.000Z',
        scheduleGeneration: 3,
        revision: 3,
      );
      await harness.emitCommitmentEvent(
        id: 'commit-1',
        status: 'rescheduled',
        startsAt: '2026-12-25T03:00:00.000Z',
        scheduleGeneration: 3,
        revision: 3,
      );
      final outcome = await harness.service().commit(
        ownerId: _owner,
        aiProfileId: _profile,
        draft: draft,
        settingsRevision: 1,
        personaVersion: 1,
      );
      expect(outcome.status, 'discarded');
      expect(outcome.reasonCode, 'rescheduled');
      expect(harness.messages, 0);
    });
  });
}
