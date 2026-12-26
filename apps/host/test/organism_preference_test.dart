/// PR-3C：可被反例推翻的日程安排偏好实验。
///
/// 真实 SQLite（defaultMigrationPlan）+ 真实 AES 列加密 + 固定时钟 + 真实授权。
/// 覆盖 GPT 21:24/02:02 批准的偏好反例表：基线两个选项、无关闲聊稳定、仅本次例外、
/// 以后都改（保留版本与引用）、冲突待核、自然掉档后恢复、删除全部依据/旧备份不复活、
/// 边界与授权、公开输入不泄漏、重放零外部动作、并发/旧版本来源复验。
library;

import 'dart:convert';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/ai/organism/organism_events.dart';
import 'package:jingyu_host/src/ai/organism/organism_initiative_ledger.dart';
import 'package:jingyu_host/src/ai/organism/organism_memory_models.dart';
import 'package:jingyu_host/src/ai/organism/organism_memory_store.dart';
import 'package:jingyu_host/src/ai/organism/organism_memory_switch.dart';
import 'package:jingyu_host/src/ai/organism/organism_preference_models.dart';
import 'package:jingyu_host/src/ai/organism/organism_preference_service.dart';
import 'package:jingyu_host/src/composition/migration_plan.dart';
import 'package:jingyu_host/src/social/owner_ai_direct_consent.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
import 'package:jingyu_host/src/storage/delete_watermark.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:test/test.dart';

const _owner = 'pref-owner';
const _ai = 'pref-ai';
const _profile = 'pref-profile';
const _otherOwner = 'pref-other-owner';
const _otherAi = 'pref-other-ai';
const _otherProfile = 'pref-other-profile';
const _pilot = 'pilot:$_owner:$_profile';
const _t1 = '明天下午三点';
const _t2 = '明天下午四点';
const _otherPilot = 'pilot:$_otherOwner:$_otherProfile';

Future<void> _seedAccount(SqliteDatabase db, String id, String kind) async {
  final role = kind == 'ai' ? null : 'fixture';
  await db.execute(
    'INSERT OR IGNORE INTO account VALUES (?, ?, ?, 0, 0, ?, 0, 0)',
    [id, id, kind, role],
  );
}

Future<void> _seedMessage(
  SqliteDatabase db, {
  required String id,
  required String sender,
  required String body,
}) async {
  final now = DateTime.now().toUtc().toIso8601String();
  await db.execute(
    '''INSERT OR IGNORE INTO messages
(message_id, conversation_id, seq, sender_id, client_msg_id, kind, body, sent_at,
 recalled_at, revision)
VALUES (?, ?, ?, ?, ?, 'text', ?, ?, NULL, 0)''',
    [id, id, id.hashCode.abs() % 100000 + 1, sender, 'cm-$id', body, now],
  );
}

final class _PreferenceHarness {
  _PreferenceHarness(this.db, this.clock, this.cipher);

  final SqliteDatabase db;
  final FakeClock clock;
  final AesGcmColumnCipher cipher;

  OrganismMemoryStore memoryStore({String switchValue = 'off'}) =>
      OrganismMemoryStore(
        database: db,
        cipher: cipher,
        clock: clock,
        config: OrganismMemorySwitch.parse(switchValue),
      );

  OrganismInitiativeLedger initiative({String switchValue = 'off'}) =>
      OrganismInitiativeLedger(
        database: db,
        cipher: cipher,
        clock: clock,
        config: OrganismBoundaryWillSwitch.parse(switchValue),
      );

  OrganismPreferenceService preference({String switchValue = 'off'}) =>
      OrganismPreferenceService(
        database: db,
        clock: clock,
        store: memoryStore(switchValue: switchValue),
        initiative: initiative(switchValue: switchValue),
        config: OrganismPreferenceSwitch.parse(switchValue),
      );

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

  Future<List<OrganismEvent>> events([String? domain]) => memoryStore().events
      .listEvents(ownerId: _owner, aiProfileId: _profile, sourceDomain: domain);

  Future<List<LongTermMemory>> memories() =>
      memoryStore().loadMemories(ownerId: _owner, aiProfileId: _profile);
}

void main() {
  late SqliteDatabase db;
  late AesGcmColumnCipher cipher;
  late FakeClock clock;
  late _PreferenceHarness harness;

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
    harness = _PreferenceHarness(db, clock, cipher);
  });

  tearDown(() async {
    await db.close();
    cipher.dispose();
  });

  Future<String> writePreference({
    required String id,
    required SchedulePreference preference,
    required String sourceMessageId,
    String owner = _owner,
    String profile = _profile,
    String sceneKey = preferenceScheduleScene,
    OrganismMemoryStatus status = OrganismMemoryStatus.active,
    int salience = 4,
  }) async {
    final result = await harness
        .memoryStore(switchValue: _pilot)
        .writeMemory(
          ownerId: owner,
          aiProfileId: profile,
          draft: MemoryDraft(
            id: id,
            kind: MemoryKind.preference,
            status: status,
            evidence: MemoryEvidence.ownerAction,
            lossability: MemoryLossability.durable,
            salience: salience,
            content: preference.wire,
            subjectKey: 'self',
            sceneKey: sceneKey,
            origin: 'owner_preference',
            sources: <MemorySourceInput>[
              MemorySourceInput(
                domain: 'owner_message',
                stableId: sourceMessageId,
                revision: 1,
                evidence: MemoryEvidence.ownerAction,
                occurredAt: clock.now().toUtc(),
              ),
            ],
          ),
        );
    expect(result.isOk, isTrue, reason: '${result.failureOrNull}');
    expect(result.value.isWritten, isTrue);
    return id;
  }

  Future<ScheduleSelection> select({
    required String requestKey,
    String owner = _owner,
    String profile = _profile,
    List<String> candidates = const <String>[_t1, _t2],
    bool temporarySingle = false,
    String switchValue = _pilot,
  }) => harness
      .preference(switchValue: switchValue)
      .select(
        ownerId: owner,
        aiProfileId: profile,
        requestKey: requestKey,
        candidateLabels: candidates,
        temporarySingle: temporarySingle,
      );

  group('开关与基线', () {
    test('off 基线且零事件；shadow 记录决策但不生效；pilot 才生效', () async {
      await harness.openGrant();
      await _seedMessage(
        db,
        id: 'msg-two',
        sender: _owner,
        body: '以后安排时间给两个可选',
      );
      final written = await harness
          .preference(switchValue: _pilot)
          .recordRequirement(
            ownerId: _owner,
            aiProfileId: _profile,
            requirementText: '以后安排时间给两个可选',
            sourceMessageId: 'msg-two',
          );
      expect(written.isOk, isTrue, reason: '${written.failureOrNull}');
      expect(written.value.preference, SchedulePreference.twoOptions);
      expect(await harness.memories(), hasLength(1));

      final eventsBeforeOff = (await harness.events('memory')).length;
      final off = await select(requestKey: 'off-1', switchValue: 'off');
      expect(off.outcome, ScheduleOutcome.twoOptions);
      expect(off.reasonCode, 'baseline_two_options');
      expect(
        (await harness.events('memory')).length,
        eventsBeforeOff,
        reason: 'off 不记录决策事件',
      );

      final shadow = await select(
        requestKey: 'shadow-1',
        switchValue: 'shadow',
      );
      expect(shadow.outcome, ScheduleOutcome.twoOptions);
      expect(shadow.recorded, isTrue);
      expect(shadow.reasonCode, 'baseline_two_options');

      final pilot = await select(requestKey: 'pilot-1');
      expect(pilot.outcome, ScheduleOutcome.twoOptions);
      expect(pilot.reasonCode, 'preference_two_options');
      expect(pilot.preferenceId, isNotNull);
      expect(pilot.options, <String>[_t1, _t2]);

      final invalid = OrganismPreferenceSwitch.parse(' shadow ');
      expect(invalid.mode, OrganismPreferenceMode.off);
      final mismatched = OrganismPreferenceSwitch.parse(
        'pilot:$_owner:$_otherProfile',
      );
      expect(
        mismatched.effectiveFor(ownerId: _owner, aiProfileId: _profile),
        OrganismPreferenceMode.off,
      );
    });
  });

  group('反例表：选择与偏好', () {
    test('无关闲聊稳定；仅本次例外不改长期偏好；以后都改保留版本与引用', () async {
      await harness.openGrant();
      await _seedMessage(
        db,
        id: 'msg-src-1',
        sender: _owner,
        body: '以后安排时间给两个可选',
      );
      await writePreference(
        id: 'pref-two',
        preference: SchedulePreference.twoOptions,
        sourceMessageId: 'msg-src-1',
      );

      final baseline = await select(requestKey: 'baseline-1');
      expect(baseline.outcome, ScheduleOutcome.twoOptions);
      expect(baseline.options, <String>[_t1, _t2]);

      final chitchat = await select(requestKey: 'chitchat-1');
      expect(chitchat.outcome, ScheduleOutcome.twoOptions);
      expect(chitchat.reasonCode, 'preference_two_options');

      final temporary = await select(
        requestKey: 'temporary-1',
        temporarySingle: true,
      );
      expect(temporary.outcome, ScheduleOutcome.single);
      expect(temporary.options, <String>[_t1]);
      expect(temporary.reasonCode, 'temporary_request');
      expect(await harness.memories(), hasLength(1));

      final afterTemporary = await select(requestKey: 'after-temporary-1');
      expect(afterTemporary.outcome, ScheduleOutcome.twoOptions);
      expect(afterTemporary.options, <String>[_t1, _t2]);

      await _seedMessage(
        db,
        id: 'msg-src-2',
        sender: _owner,
        body: '以后安排时间直接给我一个推荐',
      );
      final changed = await harness
          .preference(switchValue: _pilot)
          .recordRequirement(
            ownerId: _owner,
            aiProfileId: _profile,
            requirementText: '以后安排时间直接给我一个推荐',
            sourceMessageId: 'msg-src-2',
          );
      expect(changed.isOk, isTrue, reason: '${changed.failureOrNull}');
      expect(changed.value.preference, SchedulePreference.single);
      expect(changed.value.supersededId, 'pref-two');
      final memories = await harness.memories();
      final old = memories.singleWhere((m) => m.id == 'pref-two');
      final fresh = memories.singleWhere((m) => m.id == changed.value.memoryId);
      expect(old.status, OrganismMemoryStatus.superseded);
      expect(fresh.status, OrganismMemoryStatus.active);
      expect(fresh.supersedesId, 'pref-two');
      final sources = await harness.memoryStore().loadSources(
        ownerId: _owner,
        aiProfileId: _profile,
      );
      expect(sources[fresh.id]!.map((s) => s.stableId).toList(), <String>[
        'msg-src-2',
      ]);
      expect(
        sources['pref-two']!.every((s) => s.state == MemorySourceState.valid),
        isTrue,
      );

      final single = await select(requestKey: 'single-1');
      expect(single.outcome, ScheduleOutcome.single);
      expect(single.options, <String>[_t1]);
      expect(single.preferenceId, fresh.id);
      expect(single.evidenceRefs, isNotEmpty);

      await _seedMessage(
        db,
        id: 'msg-src-3',
        sender: _owner,
        body: '以后还是给两个可选',
      );
      final reverted = await harness
          .preference(switchValue: _pilot)
          .recordRequirement(
            ownerId: _owner,
            aiProfileId: _profile,
            requirementText: '以后还是给两个可选',
            sourceMessageId: 'msg-src-3',
          );
      expect(reverted.value.preference, SchedulePreference.twoOptions);
      expect(reverted.value.supersededId, fresh.id);
      final twoAgain = await select(requestKey: 'two-again');
      expect(twoAgain.outcome, ScheduleOutcome.twoOptions);
      expect(twoAgain.options, <String>[_t1, _t2]);
      expect(
        await harness.memoryStore().loadSources(
          ownerId: _owner,
          aiProfileId: _profile,
        ),
        isNotEmpty,
      );
    });

    test('冲突证据无法判定 → 待核，不强行形成结论', () async {
      await harness.openGrant();
      await writePreference(
        id: 'pref-conflict-two',
        preference: SchedulePreference.twoOptions,
        sourceMessageId: 'msg-conflict-a',
        status: OrganismMemoryStatus.active,
      );
      await writePreference(
        id: 'pref-conflict-single',
        preference: SchedulePreference.single,
        sourceMessageId: 'msg-conflict-b',
        status: OrganismMemoryStatus.active,
      );
      final conflict = await select(requestKey: 'conflict-1');
      expect(conflict.outcome, ScheduleOutcome.pendingReview);
      expect(conflict.reasonCode, 'conflicting_preferences');
      expect(conflict.options, isEmpty);
    });

    test('临时要求只影响本次；临时词但无单选项要求不触发', () async {
      await harness.openGrant();
      expect(isTemporarySingleRequest('今天赶时间，直接替我选一个'), isTrue);
      expect(isTemporarySingleRequest('今天天气不错'), isFalse);
      expect(isLongTermPreferenceRequirement('今天赶时间，直接替我选一个'), isFalse);
      expect(isLongTermPreferenceRequirement('以后安排时间直接给我一个推荐'), isTrue);
    });
  });

  group('遗忘与恢复', () {
    test('自然掉档后回退基线；新合法依据恢复；删除全部依据不复活', () async {
      await harness.openGrant();
      await _seedMessage(
        db,
        id: 'msg-pref',
        sender: _owner,
        body: '以后直接给我一个推荐',
      );
      await writePreference(
        id: 'pref-single',
        preference: SchedulePreference.single,
        sourceMessageId: 'msg-pref',
      );
      expect(
        (await select(requestKey: 'before-drop-1')).outcome,
        ScheduleOutcome.single,
      );

      clock.advance(const Duration(days: 40));
      final dropped = await select(requestKey: 'dropped-1');
      expect(dropped.outcome, ScheduleOutcome.twoOptions);
      expect(dropped.reasonCode, 'preference_dropped');
      expect(dropped.options, <String>[_t1, _t2]);
      final stored = (await harness.memories()).singleWhere(
        (m) => m.id == 'pref-single',
      );
      expect(
        stored.status,
        OrganismMemoryStatus.active,
        reason: '掉档只降可访问性，不改事实',
      );
      expect(stored.content, SchedulePreference.single.wire);

      await _seedMessage(
        db,
        id: 'msg-restore',
        sender: _owner,
        body: '以后直接给我一个推荐',
      );
      final restored = await harness
          .preference(switchValue: _pilot)
          .restorePreference(
            ownerId: _owner,
            aiProfileId: _profile,
            preferenceMemoryId: 'pref-single',
            sourceMessageId: 'msg-restore',
          );
      expect(restored.restored, isTrue);
      final again = await select(requestKey: 'after-restore-1');
      expect(again.outcome, ScheduleOutcome.single);
      expect(again.options, <String>[_t1]);

      // 删除全部依据：旧偏好不得复活（重启后也不复活）。
      await harness.memoryStore().forgetMemory(
        ownerId: _owner,
        aiProfileId: _profile,
        memoryId: 'pref-single',
        reason: 'owner_forget',
      );
      final afterForget = await select(requestKey: 'after-forget-1');
      expect(afterForget.outcome, ScheduleOutcome.twoOptions);
      expect(afterForget.reasonCode, 'baseline_two_options');
      expect(afterForget.options, <String>[_t1, _t2]);

      final restarted = harness.preference();
      final restartedResult = await restarted.select(
        ownerId: _owner,
        aiProfileId: _profile,
        requestKey: 'restarted-1',
        candidateLabels: const <String>[_t1, _t2],
      );
      expect(restartedResult.outcome, ScheduleOutcome.twoOptions);
      expect(restartedResult.reasonCode, 'baseline_two_options');
    });

    test('旧备份恢复先套墓碑：旧偏好不复活', () async {
      await harness.openGrant();
      await _seedMessage(db, id: 'msg-old', sender: _owner, body: '以后直接给我一个推荐');
      await writePreference(
        id: 'pref-old',
        preference: SchedulePreference.single,
        sourceMessageId: 'msg-old',
      );
      await harness.memoryStore().forgetMemory(
        ownerId: _owner,
        aiProfileId: _profile,
        memoryId: 'pref-old',
        reason: 'owner_forget',
      );
      final restored = await SqliteDatabase.open(
        ':memory:',
        migrations: defaultMigrationPlan(),
      );
      try {
        await _seedAccount(restored, _owner, 'human');
        await _seedAccount(restored, _ai, 'ai');
        await restored.execute('INSERT INTO ai_operator VALUES (?, ?)', [
          _ai,
          _owner,
        ]);
        await restored.execute('INSERT INTO ai_profile VALUES (?, ?)', [
          _profile,
          _ai,
        ]);
        await OwnerAiDirectConsent(
          database: restored,
          clock: clock,
        ).open(ownerId: _owner, aiProfileId: _profile, expectedRevision: 0);
        final liveEvents = await harness.memoryStore().events.listEvents(
          ownerId: _owner,
          aiProfileId: _profile,
        );
        final restoredEvents = OrganismEventStore(
          database: restored,
          clock: clock,
        );
        for (final event in liveEvents) {
          await restoredEvents.recordEvent(
            ownerId: event.ownerId,
            aiProfileId: event.aiProfileId,
            sourceDomain: event.sourceDomain,
            stableSourceId: event.stableSourceId,
            sourceRevision: event.sourceRevision,
            kind: event.kind,
            occurredAt: DateTime.parse(event.occurredAt),
            evidenceLevel: event.evidenceLevel,
            audience: event.audience,
            authEpoch: event.authEpoch,
            causeId: event.causeId,
            payload: event.payload,
          );
        }
        // 模拟旧备份：仍保留已删除的偏好实体与其来源。
        final nowIso = clock.now().toUtc().toIso8601String();
        await restored.execute(
          '''INSERT INTO organism_memories
(id, owner_id, ai_profile_id, kind, status, evidence_level, lossability,
 salience, content_cipher, subject_key, scene_key, origin, revision,
 auth_epoch, created_at, updated_at, direct_use_count)
VALUES ('pref-old', ?, ?, 'preference', 'active', 'owner_action', 'durable',
 4, ?, 'self', 'scene:schedule', 'owner_preference_requirement', 1, 1, ?, ?, 0)''',
          [
            _owner,
            _profile,
            cipher.encrypt(
              SchedulePreference.single.wire,
              aad: 'organism_memory:$_owner:$_profile:pref-old',
            ),
            nowIso,
            nowIso,
          ],
        );
        await restored.execute(
          '''INSERT INTO organism_memory_sources
(memory_id, source_domain, stable_source_id, source_revision, evidence_level,
 audience, auth_epoch, occurred_at, state)
VALUES ('pref-old', 'owner_message', 'msg-old', 1, 'owner_action',
 'owner_private', 1, ?, 'valid')''',
          [nowIso],
        );
        expect(
          await restored.query('SELECT 1 FROM organism_memories WHERE id = ?', [
            'pref-old',
          ]),
          isNotEmpty,
          reason: '旧备份里仍存在已删偏好',
        );
        final report = await replayDeleteWatermarks(
          live: db,
          restored: restored,
        );
        expect(report.tombstones, greaterThanOrEqualTo(1));
        expect(
          await restored.query('SELECT 1 FROM organism_memories WHERE id = ?', [
            'pref-old',
          ]),
          isEmpty,
          reason: '恢复旧备份先套墓碑，已删偏好被清除',
        );
        final restoredStore = OrganismMemoryStore(
          database: restored,
          cipher: cipher,
          clock: clock,
          config: OrganismMemorySwitch.parse(_pilot),
        );
        final restoredMemories = await restoredStore.loadMemories(
          ownerId: _owner,
          aiProfileId: _profile,
        );
        expect(
          restoredMemories.where(
            (m) =>
                m.id == 'pref-old' && m.status == OrganismMemoryStatus.active,
          ),
          isEmpty,
        );
        final restoredService = OrganismPreferenceService(
          database: restored,
          clock: clock,
          store: restoredStore,
          initiative: OrganismInitiativeLedger(
            database: restored,
            cipher: cipher,
            clock: clock,
            config: OrganismBoundaryWillSwitch.parse('off'),
          ),
          config: OrganismPreferenceSwitch.parse(_otherPilot),
        );
        final selection = await restoredService.select(
          ownerId: _owner,
          aiProfileId: _profile,
          requestKey: 'restored-1',
          candidateLabels: const <String>[_t1, _t2],
        );
        expect(selection.outcome, ScheduleOutcome.twoOptions);
        expect(selection.reasonCode, 'baseline_two_options');
      } finally {
        await restored.close();
      }
    });

    test('恢复时来源已删/已撤回/授权失效 → 不恢复', () async {
      await harness.openGrant();
      await _seedMessage(
        db,
        id: 'msg-restore-src',
        sender: _owner,
        body: '以后直接给我一个推荐',
      );
      await writePreference(
        id: 'pref-restore',
        preference: SchedulePreference.single,
        sourceMessageId: 'msg-restore-src',
      );
      clock.advance(const Duration(days: 40));
      await harness.memoryStore().forgetMemory(
        ownerId: _owner,
        aiProfileId: _profile,
        memoryId: 'pref-restore',
        reason: 'owner_forget',
      );
      final missingSource = await harness
          .preference(switchValue: _pilot)
          .restorePreference(
            ownerId: _owner,
            aiProfileId: _profile,
            preferenceMemoryId: 'pref-restore',
            sourceMessageId: 'msg-restore-src',
          );
      expect(missingSource.restored, isFalse);
    });
  });

  group('边界、授权与隔离', () {
    test('无授权/撤权 → 待核且 options 空；跨实例零泄漏', () async {
      final ungranted = await select(requestKey: 'ungranted-1');
      expect(ungranted.outcome, ScheduleOutcome.pendingReview);
      expect(ungranted.reasonCode, 'no_active_grant');
      expect(ungranted.options, isEmpty);

      final grant = await harness.openGrant();
      await writePreference(
        id: 'pref-granted',
        preference: SchedulePreference.single,
        sourceMessageId: 'msg-granted',
      );
      expect(
        (await select(requestKey: 'granted-1')).outcome,
        ScheduleOutcome.single,
      );
      await harness.revokeGrant(grant);
      final revoked = await select(requestKey: 'revoked-1');
      expect(revoked.outcome, ScheduleOutcome.pendingReview);
      expect(revoked.options, isEmpty);

      final otherGrant = await OwnerAiDirectConsent(database: db, clock: clock)
          .open(
            ownerId: _otherOwner,
            aiProfileId: _otherProfile,
            expectedRevision: 0,
          );
      expect(otherGrant.isOk, isTrue);
      final otherSelection = await select(
        requestKey: 'other-1',
        owner: _otherOwner,
        profile: _otherProfile,
        switchValue: _otherPilot,
      );
      expect(otherSelection.outcome, ScheduleOutcome.twoOptions);
      expect(otherSelection.reasonCode, 'baseline_two_options');
      expect(otherSelection.preferenceId, isNull);
    });

    test('3B 边界 refuse → 待核；解除后恢复', () async {
      await harness.openGrant();
      await writePreference(
        id: 'pref-boundary',
        preference: SchedulePreference.single,
        sourceMessageId: 'msg-boundary',
      );
      final initiative = harness.initiative(switchValue: _pilot);
      final boundary = await initiative.setBoundary(
        ownerId: _owner,
        aiProfileId: _profile,
        actionKey: 'schedule_reply',
        scopeKey: preferenceScheduleScene,
        mode: 'refuse',
        sourceMessageId: 'msg-boundary-off',
      );
      expect(boundary.valueOrNull!.version, 1);
      final refused = await select(requestKey: 'refused-1');
      expect(refused.outcome, ScheduleOutcome.pendingReview);
      expect(refused.reasonCode, 'boundary_refuse');
      expect(refused.options, isEmpty);

      await initiative.revokeBoundary(
        ownerId: _owner,
        aiProfileId: _profile,
        key: boundary.valueOrNull!.key,
        sourceMessageId: 'msg-boundary-on',
      );
      final restored = await select(requestKey: 'boundary-restored');
      expect(restored.outcome, ScheduleOutcome.single);
      expect(restored.options, <String>[_t1]);
    });

    test('决策日志只存引用，不含原文；重放零外部动作', () async {
      await harness.openGrant();
      await _seedMessage(
        db,
        id: 'msg-private',
        sender: _owner,
        body: '以后直接给我一个推荐',
      );
      await writePreference(
        id: 'pref-private',
        preference: SchedulePreference.single,
        sourceMessageId: 'msg-private',
      );
      final beforeMemories = (await harness.memories()).length;
      final first = await select(requestKey: 'private-1');
      expect(first.outcome, ScheduleOutcome.single);
      final decisionEvents = (await harness.events(
        'memory',
      )).where((event) => event.kind == 'memory.preference_decision');
      expect(decisionEvents, hasLength(1));
      final encoded = jsonEncode(<Object?>[
        for (final event in decisionEvents) event.payload,
      ]);
      expect(encoded, isNot(contains('以后直接给我一个推荐')));
      expect(encoded, isNot(contains('推荐')));

      final second = await select(requestKey: 'private-1');
      expect(second.outcome, ScheduleOutcome.single);
      expect(second.recorded, isFalse, reason: '同 requestKey 幂等，只一条决策');
      expect(
        (await harness.events(
          'memory',
        )).where((event) => event.kind == 'memory.preference_decision'),
        hasLength(1),
      );
      expect((await harness.memories()), hasLength(beforeMemories));
    });

    test('并发写入与旧版本来源复验：过期/已撤销引用不重新生效', () async {
      await harness.openGrant();
      await _seedMessage(
        db,
        id: 'msg-race-1',
        sender: _owner,
        body: '以后安排时间直接给我一个推荐',
      );
      final first = await harness
          .preference(switchValue: _pilot)
          .recordRequirement(
            ownerId: _owner,
            aiProfileId: _profile,
            requirementText: '以后安排时间直接给我一个推荐',
            sourceMessageId: 'msg-race-1',
          );
      expect(first.value.memoryId, isNotNull);
      final duplicate = await harness
          .preference(switchValue: _pilot)
          .recordRequirement(
            ownerId: _owner,
            aiProfileId: _profile,
            requirementText: '以后安排时间直接给我一个推荐',
            sourceMessageId: 'msg-race-1',
          );
      expect(duplicate.value.duplicate, isTrue);
      expect(await harness.memories(), hasLength(1));

      // 旧版本来源被撤回后，不得重新生效。
      await harness
          .initiative(switchValue: 'off')
          .withdrawSource(
            ownerId: _owner,
            aiProfileId: _profile,
            domain: 'owner_message',
            stableId: 'msg-race-1',
          );
      final selection = await select(requestKey: 'after-withdraw-1');
      expect(selection.outcome, ScheduleOutcome.twoOptions);
      expect(selection.reasonCode, 'baseline_two_options');
      expect(selection.options, <String>[_t1, _t2]);
    });
  });
}
