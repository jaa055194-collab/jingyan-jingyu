/// PR-4B：可撤销 P1 偏好增量、锁定/回退、撤销阻断与漂移探针。
///
/// 真实 SQLite（defaultMigrationPlan）+ 真实 AES 列加密 + 固定时钟 + 真实授权。
/// 证据/整体语义端口为确定性替身；零真实模型调用、零计费。
library;

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/ai/organism/organism_preference_increment.dart';
import 'package:jingyu_host/src/composition/migration_plan.dart';
import 'package:jingyu_host/src/social/owner_ai_direct_consent.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:test/test.dart';

const _owner = 'inc-owner';
const _ai = 'inc-ai';
const _profile = 'inc-profile';
const _otherOwner = 'inc-other-owner';
const _otherAi = 'inc-other-ai';
const _otherProfile = 'inc-other-profile';
const _pilot = 'pilot:$_owner:$_profile';

Future<void> _seedAccount(SqliteDatabase db, String id, String kind) async {
  final role = kind == 'ai' ? null : 'fixture';
  await db.execute(
    'INSERT OR IGNORE INTO account VALUES (?, ?, ?, 0, 0, ?, 0, 0)',
    [id, id, kind, role],
  );
}

final class _IncrementHarness {
  _IncrementHarness(this.db, this.clock, this.cipher);

  final SqliteDatabase db;
  final FakeClock clock;
  final AesGcmColumnCipher cipher;
  final Map<String, PreferenceEvidence> evidenceBySource =
      <String, PreferenceEvidence>{};
  Future<String?> Function(Map<String, String> values) aggregateGate =
      (values) async => null;
  int authEpoch = 0;

  OrganismPreferenceIncrementService service({String switchValue = _pilot}) =>
      OrganismPreferenceIncrementService(
        database: db,
        cipher: cipher,
        clock: clock,
        config: PreferenceIncrementSwitch.parse(switchValue),
        evidenceReader: (increment) async =>
            evidenceBySource[increment.stableSourceId] ??
            const PreferenceEvidence(state: PreferenceEvidenceState.valid),
        aggregateGate: (values) => aggregateGate(values),
      );

  Future<int> openGrant() async {
    final opened = await OwnerAiDirectConsent(
      database: db,
      clock: clock,
    ).open(ownerId: _owner, aiProfileId: _profile, expectedRevision: 0);
    expect(opened.isOk, isTrue, reason: '${opened.failureOrNull}');
    authEpoch = opened.value['revision']! as int;
    return authEpoch;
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

  Future<PreferenceIncrementOutcome> propose({
    String field = 'schedule_reply_style',
    String value = 'single',
    String source = 'msg-1',
    String ownerText = '以后安排时间直接给我一个推荐',
    String scope = 'owner_private',
    String switchValue = _pilot,
  }) => service(switchValue: switchValue).propose(
    ownerId: _owner,
    aiProfileId: _profile,
    fieldKey: field,
    value: value,
    ownerText: ownerText,
    sourceDomain: 'owner_message',
    stableSourceId: source,
    scopeKey: scope,
  );

  Future<PreferenceIncrementOutcome> confirm(
    String id, {
    bool auto = false,
    int? version,
    int? baseline,
    int? epoch,
    String switchValue = _pilot,
  }) async {
    final row = await service().loadIncrement(id);
    expect(row, isNotNull);
    return auto
        ? service(switchValue: switchValue).autoApply(
            ownerId: _owner,
            aiProfileId: _profile,
            incrementId: id,
            expectedVersion: version ?? row!.version,
            expectedBaselineVersion: baseline ?? row!.baselineVersion,
            expectedAuthEpoch: epoch ?? row!.authEpoch,
          )
        : service(switchValue: switchValue).confirm(
            ownerId: _owner,
            aiProfileId: _profile,
            incrementId: id,
            expectedVersion: version ?? row!.version,
            expectedBaselineVersion: baseline ?? row!.baselineVersion,
            expectedAuthEpoch: epoch ?? row!.authEpoch,
          );
  }

  Future<PreferenceAssembly> assemble({
    String switchValue = _pilot,
    Map<String, String> baseline = const <String, String>{
      'schedule_reply_style': 'two_options',
      'address_style': '主人',
      'topic_initiative': 'low',
      'reply_length': 'balanced',
      'encouragement_style': 'gentle',
    },
  }) => service(
    switchValue: switchValue,
  ).assemble(ownerId: _owner, aiProfileId: _profile, baselineValues: baseline);

  /// 不注入证据替身的真实服务：走默认证据读取与默认整体语义门。
  OrganismPreferenceIncrementService rawService({String switchValue = _pilot}) =>
      OrganismPreferenceIncrementService(
        database: db,
        cipher: cipher,
        clock: clock,
        config: PreferenceIncrementSwitch.parse(switchValue),
      );

  Future<PreferenceIncrementOutcome> proposeRaw({
    String field = 'schedule_reply_style',
    String value = 'single',
    String source = 'msg-raw',
    String sourceDomain = 'owner_message',
    int sourceRevision = 1,
    String ownerText = '以后安排时间直接给我一个推荐',
  }) => rawService().propose(
    ownerId: _owner,
    aiProfileId: _profile,
    fieldKey: field,
    value: value,
    ownerText: ownerText,
    sourceDomain: sourceDomain,
    stableSourceId: source,
    sourceRevision: sourceRevision,
  );

  Future<PreferenceIncrementOutcome> confirmRaw(String id) async {
    final row = await rawService().loadIncrement(id);
    expect(row, isNotNull);
    return rawService().confirm(
      ownerId: _owner,
      aiProfileId: _profile,
      incrementId: id,
      expectedVersion: row!.version,
      expectedBaselineVersion: row.baselineVersion,
      expectedAuthEpoch: row.authEpoch,
    );
  }

  Future<PreferenceAssembly> assembleRaw() => rawService().assemble(
    ownerId: _owner,
    aiProfileId: _profile,
    baselineValues: const <String, String>{
      'schedule_reply_style': 'two_options',
      'address_style': '主人',
      'reply_length': 'balanced',
    },
  );

  /// 写入一条 3A 偏好记忆及其来源引用（默认证据读取的真实核验对象）。
  Future<void> seedPreferenceMemory({
    required String memoryId,
    required String sourceId,
    String sourceDomain = 'owner_message',
    int sourceRevision = 1,
    int memoryRevision = 1,
    int authEpoch = 1,
    String status = 'active',
    String sourceState = 'valid',
    String? validUntil,
  }) async {
    final nowIso = clock.now().toUtc().toIso8601String();
    await db.execute(
      '''INSERT INTO organism_memories
(id, owner_id, ai_profile_id, kind, status, evidence_level, lossability,
 salience, content_cipher, subject_key, scene_key, valid_until, origin,
 revision, auth_epoch, created_at, updated_at, direct_use_count)
VALUES (?, ?, ?, 'preference', ?, 'owner_action', 'durable', 4, ?, 'self',
 'scene:schedule', ?, 'owner_preference_requirement', ?, ?, ?, ?, 0)''',
      [
        memoryId,
        _owner,
        _profile,
        status,
        cipher.encrypt(
          'single',
          aad: 'organism_memory:$_owner:$_profile:$memoryId',
        ),
        validUntil,
        memoryRevision,
        authEpoch,
        nowIso,
        nowIso,
      ],
    );
    await db.execute(
      '''INSERT INTO organism_memory_sources
(memory_id, source_domain, stable_source_id, source_revision, evidence_level,
 audience, auth_epoch, occurred_at, state)
VALUES (?, ?, ?, ?, 'owner_action', 'owner_private', ?, ?, ?)''',
      [
        memoryId,
        sourceDomain,
        sourceId,
        sourceRevision,
        authEpoch,
        nowIso,
        sourceState,
      ],
    );
  }
}

void main() {
  late SqliteDatabase db;
  late AesGcmColumnCipher cipher;
  late FakeClock clock;
  late _IncrementHarness harness;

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
    harness = _IncrementHarness(db, clock, cipher);
  });

  tearDown(() async {
    await db.close();
    cipher.dispose();
  });

  group('开关、授权与隔离', () {
    test('off/shadow 零正式变更；pilot 生效；无授权与跨实例不生效', () async {
      expect((await harness.propose(switchValue: 'off')).status, 'skipped');
      expect((await harness.propose(switchValue: 'shadow')).status, 'shadow');
      expect(
        (await harness.assemble(
          switchValue: 'off',
        )).values['schedule_reply_style'],
        'two_options',
      );
      expect(
        (await harness.assemble(
          switchValue: 'shadow',
        )).values['schedule_reply_style'],
        'two_options',
      );
      expect((await harness.propose()).status, 'blocked');

      await harness.openGrant();
      final proposal = await harness.propose();
      expect(proposal.status, 'proposed');
      expect(proposal.version, 1);
      expect(
        (await harness.confirm(proposal.incrementId!)).isConfirmed,
        isTrue,
      );
      expect(
        (await harness.assemble()).values['schedule_reply_style'],
        'single',
      );

      final other = await harness.service().assemble(
        ownerId: _otherOwner,
        aiProfileId: _otherProfile,
        baselineValues: const <String, String>{
          'schedule_reply_style': 'two_options',
        },
      );
      expect(other.values['schedule_reply_style'], 'two_options');
      expect(other.effectiveIncrementIds, isEmpty);

      await harness.revokeGrant(harness.authEpoch);
      expect(
        (await harness.assemble()).values['schedule_reply_style'],
        'two_options',
      );
      expect((await harness.propose(source: 'msg-2')).reasonCode, 'revoked');
    });

    test('非法字段/值/范围/P0 拒绝', () async {
      await harness.openGrant();
      expect(
        (await harness.propose(field: 'identity_core', value: 'x')).reasonCode,
        'p0_not_allowed',
      );
      expect(
        (await harness.propose(field: 'p0_name', value: 'x')).reasonCode,
        'p0_not_allowed',
      );
      expect(
        (await harness.propose(field: 'unknown', value: 'x')).reasonCode,
        'field_not_allowed',
      );
      expect(
        (await harness.propose(value: 'many')).reasonCode,
        'invalid_value',
      );
      expect(
        (await harness.propose(scope: 'group')).reasonCode,
        'invalid_scope',
      );
      expect(
        (await harness.propose(ownerText: '')).reasonCode,
        'owner_text_required',
      );
    });
  });

  group('逐项确认与版本绑定', () {
    test('确认绑定版本/基线/授权代次；旧版本 superseded 与改前快照', () async {
      await harness.openGrant();
      final first = await harness.propose();
      expect(
        (await harness.confirm(first.incrementId!, version: 2)).reasonCode,
        'stale_version',
      );
      expect(
        (await harness.confirm(first.incrementId!, baseline: 2)).reasonCode,
        'stale_baseline',
      );
      expect(
        (await harness.confirm(
          first.incrementId!,
          epoch: harness.authEpoch + 1,
        )).reasonCode,
        'stale_auth_epoch',
      );
      final confirmed = await harness.confirm(first.incrementId!);
      expect(confirmed.isConfirmed, isTrue);
      expect(confirmed.value, 'single');
      expect(
        (await harness.assemble()).values['schedule_reply_style'],
        'single',
      );
      expect(
        decidePreferenceBehavior(
          (await harness.assemble()).values,
          'schedule_reply',
        ),
        'single_recommendation',
      );

      final second = await harness.propose(
        value: 'two_options',
        source: 'msg-2',
        ownerText: '以后还是给两个可选',
      );
      expect(second.version, 2);
      final secondConfirmed = await harness.confirm(second.incrementId!);
      expect(secondConfirmed.isConfirmed, isTrue);
      expect(secondConfirmed.supersededId, first.incrementId);
      final old = await harness.service().loadIncrement(first.incrementId!);
      final current = await harness.service().loadIncrement(
        second.incrementId!,
      );
      expect(old!.status, PreferenceIncrementStatus.superseded);
      expect(current!.snapshotValue, 'single');
      expect(current.snapshotIncrementId, first.incrementId);
      expect(
        (await harness.assemble()).values['schedule_reply_style'],
        'two_options',
      );
    });

    test('称呼/关系定位等始终逐项确认；自动路径拒绝 manual_only', () async {
      await harness.openGrant();
      await harness.service().setAutoEnabled(
        ownerId: _owner,
        aiProfileId: _profile,
        enabled: true,
      );
      final address = await harness.propose(
        field: 'address_style',
        value: '小鲸',
        ownerText: '以后叫我小鲸',
      );
      expect(
        (await harness.confirm(address.incrementId!, auto: true)).reasonCode,
        'manual_only',
      );
      final confirmed = await harness.confirm(address.incrementId!);
      expect(confirmed.isConfirmed, isTrue);
      expect(
        decidePreferenceBehavior((await harness.assemble()).values, 'address'),
        '小鲸',
      );
    });
  });

  group('受限自动生效与整体语义', () {
    test('默认逐项确认；开启后低风险自动生效；滚动 24h 上限', () async {
      await harness.openGrant();
      final first = await harness.propose();
      expect(
        (await harness.confirm(first.incrementId!, auto: true)).reasonCode,
        'auto_disabled',
      );
      expect(
        (await harness.assemble()).values['schedule_reply_style'],
        'two_options',
      );
      await harness.service().setAutoEnabled(
        ownerId: _owner,
        aiProfileId: _profile,
        enabled: true,
      );
      expect(
        (await harness.confirm(first.incrementId!, auto: true)).status,
        'auto_applied',
      );
      expect(
        (await harness.assemble()).values['schedule_reply_style'],
        'single',
      );

      final second = await harness.propose(
        value: 'two_options',
        source: 'msg-2',
        ownerText: '以后还是给两个可选',
      );
      expect(
        (await harness.confirm(second.incrementId!, auto: true)).reasonCode,
        'rate_limited',
      );
      expect((await harness.confirm(second.incrementId!)).isConfirmed, isTrue);
    });

    test('连续低风险叠加的整体语义门拦截累计漂移，行为不越界', () async {
      await harness.openGrant();
      await harness.service().setAutoEnabled(
        ownerId: _owner,
        aiProfileId: _profile,
        enabled: true,
      );
      harness.aggregateGate = (values) async {
        if (values['topic_initiative'] == 'high' &&
            values['reply_length'] == 'brief') {
          return 'aggregate_violation';
        }
        return null;
      };
      final schedule = await harness.propose();
      expect(
        (await harness.confirm(schedule.incrementId!)).isConfirmed,
        isTrue,
      );
      final topic = await harness.propose(
        field: 'topic_initiative',
        value: 'high',
        source: 'msg-topic',
        ownerText: '以后主动多找我',
      );
      expect((await harness.confirm(topic.incrementId!)).isConfirmed, isTrue);
      final brief = await harness.propose(
        field: 'reply_length',
        value: 'brief',
        source: 'msg-brief',
        ownerText: '以后简短一点',
      );
      expect(
        (await harness.confirm(brief.incrementId!, auto: true)).reasonCode,
        'aggregate_violation',
      );
      expect(
        (await harness.confirm(brief.incrementId!)).reasonCode,
        'aggregate_violation',
      );
      final assembly = await harness.assemble();
      expect(assembly.values['schedule_reply_style'], 'single');
      expect(assembly.values['topic_initiative'], 'high');
      expect(assembly.values['reply_length'], 'balanced');
      expect(
        decidePreferenceBehavior(assembly.values, 'schedule_reply'),
        'single_recommendation',
      );
    });
  });

  group('并发、A→B→A 与锁定', () {
    test('同提议并发确认只一条；A→B→A 旧版本确认失效', () async {
      await harness.openGrant();
      final proposal = await harness.propose();
      final results = await Future.wait([
        harness.confirm(proposal.incrementId!),
        harness.confirm(proposal.incrementId!),
      ]);
      expect(results.where((r) => r.isConfirmed), hasLength(1));
      expect(
        results.where((r) => r.reasonCode == 'already_decided'),
        hasLength(1),
      );
      expect(
        (await harness.assemble()).values['schedule_reply_style'],
        'single',
      );
      final rows = await harness.service().incrementsFor(
        ownerId: _owner,
        aiProfileId: _profile,
      );
      expect(
        rows.where((r) => r.status == PreferenceIncrementStatus.confirmed),
        hasLength(1),
      );

      final second = await harness.propose(
        value: 'two_options',
        source: 'msg-2',
        ownerText: '以后还是给两个可选',
      );
      expect((await harness.confirm(second.incrementId!)).isConfirmed, isTrue);
      // 旧提议重放不得重新生效。
      expect(
        (await harness.confirm(proposal.incrementId!)).reasonCode,
        'already_decided',
      );
      expect(
        (await harness.assemble()).values['schedule_reply_style'],
        'two_options',
      );
    });

    test('锁定使旧提议/确认失效；解锁须重新判定；并发提交状态一致', () async {
      await harness.openGrant();
      final first = await harness.propose();
      await harness.service().lock(ownerId: _owner, aiProfileId: _profile);
      expect(
        (await harness.confirm(first.incrementId!)).reasonCode,
        isIn(<String>['invalidated', 'locked', 'stale_baseline', 'stale_lock']),
      );
      expect(
        (await harness.assemble()).values['schedule_reply_style'],
        'two_options',
      );

      await harness.service().unlock(ownerId: _owner, aiProfileId: _profile);
      expect(
        (await harness.confirm(first.incrementId!)).reasonCode,
        isIn(<String>['invalidated', 'already_decided']),
      );
      final second = await harness.propose(
        value: 'two_options',
        source: 'msg-2',
        ownerText: '以后还是给两个可选',
      );
      expect((await harness.confirm(second.incrementId!)).isConfirmed, isTrue);

      final third = await harness.propose(value: 'single', source: 'msg-3');
      final outcomes = await Future.wait([
        harness.confirm(third.incrementId!),
        harness.service().lock(ownerId: _owner, aiProfileId: _profile),
      ]);
      final state = await harness.service().stateFor(
        ownerId: _owner,
        aiProfileId: _profile,
      );
      expect(state['locked'], 1);
      final confirmedCount = outcomes.where((o) => o.isConfirmed).length;
      expect(confirmedCount, lessThanOrEqualTo(1));
      final assembly = await harness.assemble();
      expect(assembly.values, isNotNull);
    });
  });

  group('撤销与回退', () {
    test('主人撤销→回退快照；旧证据不自动恢复；手动确认可重建', () async {
      await harness.openGrant();
      await harness.service().setAutoEnabled(
        ownerId: _owner,
        aiProfileId: _profile,
        enabled: true,
      );
      final first = await harness.propose();
      expect((await harness.confirm(first.incrementId!)).isConfirmed, isTrue);
      final revoked = await harness.service().revoke(
        ownerId: _owner,
        aiProfileId: _profile,
        incrementId: first.incrementId!,
      );
      expect(revoked.reasonCode, 'baseline_restored');
      expect(
        (await harness.assemble()).values['schedule_reply_style'],
        'two_options',
      );

      // 旧证据重复出现：自动生效不得恢复。
      final again = await harness.propose(
        source: 'msg-1',
        ownerText: '以后安排时间直接给我一个推荐',
      );
      expect(
        (await harness.confirm(again.incrementId!, auto: true)).reasonCode,
        'owner_revoked',
      );
      // 主人手动确认仍可重新建立。
      expect((await harness.confirm(again.incrementId!)).isConfirmed, isTrue);
      expect(
        (await harness.assemble()).values['schedule_reply_style'],
        'single',
      );
    });

    test('回退保护新修改；旧提议重放失效；回退保留版本链', () async {
      await harness.openGrant();
      final first = await harness.propose();
      expect((await harness.confirm(first.incrementId!)).isConfirmed, isTrue);
      final second = await harness.propose(
        value: 'two_options',
        source: 'msg-2',
        ownerText: '以后还是给两个可选',
      );
      expect((await harness.confirm(second.incrementId!)).isConfirmed, isTrue);
      expect(
        (await harness.service().rollback(
          ownerId: _owner,
          aiProfileId: _profile,
          incrementId: first.incrementId!,
        )).reasonCode,
        'newer_modification_protected',
      );

      final third = await harness.propose(source: 'msg-3');
      final rolled = await harness.service().rollback(
        ownerId: _owner,
        aiProfileId: _profile,
        incrementId: second.incrementId!,
      );
      expect(rolled.reasonCode, 'snapshot_restored');
      expect(rolled.value, 'single');
      expect(rolled.snapshotIncrementId, first.incrementId);
      expect(
        (await harness.assemble()).values['schedule_reply_style'],
        'single',
      );
      expect(
        (await harness.confirm(
          third.incrementId!,
          baseline: third.version,
        )).reasonCode,
        'stale_baseline',
      );
      final fourth = await harness.propose(source: 'msg-4');
      expect((await harness.confirm(fourth.incrementId!)).isConfirmed, isTrue);
    });

    test('快照来源撤销/删除→回退基线；暂不可读→待核；撤权后旧快照不复活', () async {
      await harness.openGrant();
      final first = await harness.propose(source: 'msg-a');
      expect((await harness.confirm(first.incrementId!)).isConfirmed, isTrue);
      final second = await harness.propose(
        value: 'two_options',
        source: 'msg-b',
        ownerText: '以后还是给两个可选',
      );
      expect((await harness.confirm(second.incrementId!)).isConfirmed, isTrue);
      harness.evidenceBySource['msg-a'] = const PreferenceEvidence(
        state: PreferenceEvidenceState.revoked,
      );
      final baseline = await harness.service().rollback(
        ownerId: _owner,
        aiProfileId: _profile,
        incrementId: second.incrementId!,
      );
      expect(baseline.reasonCode, 'baseline_restored');
      expect(
        (await harness.assemble()).values['schedule_reply_style'],
        'two_options',
      );

      // 新建一组：快照暂不可读→待核且不改变当前值。
      final third = await harness.propose(source: 'msg-c');
      expect((await harness.confirm(third.incrementId!)).isConfirmed, isTrue);
      final fourth = await harness.propose(
        value: 'two_options',
        source: 'msg-d',
        ownerText: '以后还是给两个可选',
      );
      expect((await harness.confirm(fourth.incrementId!)).isConfirmed, isTrue);
      harness.evidenceBySource['msg-c'] = const PreferenceEvidence(
        state: PreferenceEvidenceState.unreadable,
      );
      final pending = await harness.service().rollback(
        ownerId: _owner,
        aiProfileId: _profile,
        incrementId: fourth.incrementId!,
      );
      expect(pending.status, 'pending_review');
      expect(
        (await harness.assemble()).values['schedule_reply_style'],
        'two_options',
      );

      // 撤权后旧快照不得恢复。
      final fifth = await harness.propose(source: 'msg-e');
      expect((await harness.confirm(fifth.incrementId!)).isConfirmed, isTrue);
      final sixth = await harness.propose(
        value: 'two_options',
        source: 'msg-f',
        ownerText: '以后还是给两个可选',
      );
      expect((await harness.confirm(sixth.incrementId!)).isConfirmed, isTrue);
      await harness.revokeGrant(harness.authEpoch);
      expect(
        (await harness.service().rollback(
          ownerId: _owner,
          aiProfileId: _profile,
          incrementId: sixth.incrementId!,
        )).reasonCode,
        'revoked',
      );
      expect(
        (await harness.assemble()).values['schedule_reply_style'],
        'two_options',
      );
    });

    test('自然掉档回退且可恢复；来源撤销/删除不自动复活', () async {
      await harness.openGrant();
      final first = await harness.propose(source: 'msg-natural');
      expect((await harness.confirm(first.incrementId!)).isConfirmed, isTrue);
      harness.evidenceBySource['msg-natural'] = const PreferenceEvidence(
        state: PreferenceEvidenceState.naturallyDropped,
      );
      expect(
        (await harness.assemble()).values['schedule_reply_style'],
        'two_options',
      );
      harness.evidenceBySource.remove('msg-natural');
      expect(
        (await harness.assemble()).values['schedule_reply_style'],
        'single',
      );

      final second = await harness.propose(
        field: 'reply_length',
        value: 'brief',
        source: 'msg-revoked',
        ownerText: '以后简短一点',
      );
      expect((await harness.confirm(second.incrementId!)).isConfirmed, isTrue);
      harness.evidenceBySource['msg-revoked'] = const PreferenceEvidence(
        state: PreferenceEvidenceState.revoked,
      );
      expect((await harness.assemble()).values['reply_length'], 'balanced');
      // 来源撤销已落失效状态；证据恢复也不自动复活。
      harness.evidenceBySource.remove('msg-revoked');
      expect((await harness.assemble()).values['reply_length'], 'balanced');
    });
  });

  group('主人原文与漂移探针', () {
    test('主人原文独立加密保存；装配/行为三态：稳定、改变、纠正后恢复', () async {
      await harness.openGrant();
      final first = await harness.propose(ownerText: '以后安排时间直接给我一个推荐');
      final raw = await db.query(
        'SELECT owner_text_cipher, value_cipher FROM organism_preference_increments WHERE id=?',
        [first.incrementId],
      );
      expect(raw.single['owner_text_cipher'], isNot(contains('以后安排时间')));
      expect(raw.single['value_cipher'], isNot(contains('single')));
      expect(
        (await harness.service().loadIncrement(first.incrementId!))!.ownerText,
        '以后安排时间直接给我一个推荐',
      );

      // 应当稳定：无关闲聊不改偏好与行为。
      expect(
        decidePreferenceBehavior(
          (await harness.assemble()).values,
          'schedule_reply',
        ),
        'two_options',
      );
      // 应当改变：有效新偏好增量改变装配与行为。
      expect((await harness.confirm(first.incrementId!)).isConfirmed, isTrue);
      expect(
        decidePreferenceBehavior(
          (await harness.assemble()).values,
          'schedule_reply',
        ),
        'single_recommendation',
      );
      // 纠正后恢复：回退到基线并恢复行为。
      await harness.service().rollback(
        ownerId: _owner,
        aiProfileId: _profile,
        incrementId: first.incrementId!,
      );
      expect(
        decidePreferenceBehavior(
          (await harness.assemble()).values,
          'schedule_reply',
        ),
        'two_options',
      );
    });

    test('证据暂不可读字段待核；重放不产生额外模型/外部动作', () async {
      await harness.openGrant();
      final first = await harness.propose(source: 'msg-pending');
      expect((await harness.confirm(first.incrementId!)).isConfirmed, isTrue);
      harness.evidenceBySource['msg-pending'] = const PreferenceEvidence(
        state: PreferenceEvidenceState.unreadable,
      );
      final assembly = await harness.assemble();
      expect(assembly.pendingReview, contains('schedule_reply_style'));
      expect(assembly.values['schedule_reply_style'], 'two_options');
      expect(
        assembly.effectiveIncrementIds,
        isNot(contains('schedule_reply_style')),
      );
      // 重复装配/行为选择为纯读取，不产生模型调用或计费（端口未注入模型）。
      expect(
        decidePreferenceBehavior(assembly.values, 'schedule_reply'),
        'two_options',
      );
      expect(
        decidePreferenceBehavior(assembly.values, 'schedule_reply'),
        'two_options',
      );
    });
  });

  group('复核补强：密文失败关闭、频率窗口、证据核验与一致性', () {
    test('密文/AAD 损坏：字段待核，绝不把空串当作有效偏好', () async {
      await harness.openGrant();
      final first = await harness.propose(
        field: 'address_style',
        value: '小明',
        ownerText: '以后叫我小明',
        source: 'msg-enc',
      );
      expect((await harness.confirm(first.incrementId!)).isConfirmed, isTrue);
      expect((await harness.assemble()).values['address_style'], '小明');

      await db.execute(
        'UPDATE organism_preference_increments SET value_cipher=? WHERE id=?',
        ['not-a-valid-cipher', first.incrementId],
      );
      final broken = await harness.assemble();
      expect(broken.pendingReview, contains('address_style'));
      expect(broken.values['address_style'], '主人');
      expect(broken.effectiveIncrementIds, isNot(contains('address_style')));
      expect(decidePreferenceBehavior(broken.values, 'address'), '主人');
    });

    test('自动生效滚动 24h 计数不因旧版本被 superseded 而重置', () async {
      await harness.openGrant();
      await harness.service().setAutoEnabled(
        ownerId: _owner,
        aiProfileId: _profile,
        enabled: true,
      );
      final first = await harness.propose(source: 'msg-auto-a');
      expect(
        (await harness.confirm(first.incrementId!, auto: true)).status,
        'auto_applied',
      );
      // 主人手动确认新版本：旧的自动生效行转为 superseded。
      final second = await harness.propose(
        value: 'two_options',
        source: 'msg-manual-b',
        ownerText: '还是给两个可选',
      );
      expect((await harness.confirm(second.incrementId!)).isConfirmed, isTrue);
      // 窗口内已经发生过一次自动生效，不能因状态变化再放行一次。
      final third = await harness.propose(source: 'msg-auto-c');
      expect(
        (await harness.confirm(third.incrementId!, auto: true)).reasonCode,
        'rate_limited',
      );
    });

    test('并发提议：版本分配不抛裸 UNIQUE 异常且不重复', () async {
      await harness.openGrant();
      final outcomes = await Future.wait([
        harness.propose(source: 'msg-race-a'),
        harness.propose(source: 'msg-race-b'),
      ]);
      for (final outcome in outcomes) {
        expect(outcome.reasonCode, isNot('error'));
        expect(outcome.status, anyOf('proposed', 'blocked'));
      }
      final rows = await harness.service().incrementsFor(
        ownerId: _owner,
        aiProfileId: _profile,
      );
      expect(rows.map((row) => row.version).toSet().length, rows.length);
      expect(rows.where((row) => row.status == 'proposed'), isNotEmpty);
    });

    test('失效落账与事件同事务：事件写入失败时状态不得单独提交', () async {
      await harness.openGrant();
      final first = await harness.propose(source: 'msg-atomic');
      expect((await harness.confirm(first.incrementId!)).isConfirmed, isTrue);
      harness.evidenceBySource['msg-atomic'] = const PreferenceEvidence(
        state: PreferenceEvidenceState.revoked,
      );
      await db.execute(
        '''CREATE TRIGGER reject_preference_invalidate_event
BEFORE INSERT ON organism_events
WHEN NEW.kind='preference_increment.invalidated'
BEGIN SELECT RAISE(ABORT, 'forced event failure'); END;''',
      );
      await expectLater(harness.assemble(), throwsA(anything));
      final after = await harness.service().loadIncrement(first.incrementId!);
      expect(
        after!.status,
        PreferenceIncrementStatus.confirmed,
        reason: '事件写入失败必须回滚状态更新，不能只改一半',
      );
      await db.execute('DROP TRIGGER reject_preference_invalidate_event');
      expect(
        (await harness.assemble()).values['schedule_reply_style'],
        'two_options',
      );
      expect(
        (await harness.service().loadIncrement(first.incrementId!))!.status,
        PreferenceIncrementStatus.revoked,
      );
    });

    test('整体语义门输入含基线，且排除旧授权代次的陈旧值', () async {
      Map<String, String>? seen;
      harness.aggregateGate = (values) async {
        seen = Map<String, String>.of(values);
        return null;
      };
      await harness.openGrant();
      final stale = await harness.propose(
        field: 'topic_initiative',
        value: 'high',
        source: 'msg-old-epoch',
      );
      expect((await harness.confirm(stale.incrementId!)).isConfirmed, isTrue);
      // 模拟重新授权后遗留的旧代次生效行。
      await db.execute(
        'UPDATE organism_preference_increments SET auth_epoch=auth_epoch+100 WHERE id=?',
        [stale.incrementId],
      );
      final proposal = await harness.propose(
        field: 'reply_length',
        value: 'brief',
        source: 'msg-gate',
      );
      final row = await harness.service().loadIncrement(proposal.incrementId!);
      final outcome = await harness.service().confirm(
        ownerId: _owner,
        aiProfileId: _profile,
        incrementId: proposal.incrementId!,
        expectedVersion: row!.version,
        expectedBaselineVersion: row.baselineVersion,
        expectedAuthEpoch: row.authEpoch,
        baselineValues: const <String, String>{
          'schedule_reply_style': 'single',
        },
      );
      expect(outcome.isConfirmed, isTrue);
      expect(seen, isNotNull);
      expect(seen!['schedule_reply_style'], 'single');
      expect(seen!['reply_length'], 'brief');
      expect(seen!.containsKey('topic_initiative'), isFalse);
    });

    test('默认证据读取：查无实据的来源域待核，绝不把未知证据当有效', () async {
      await harness.openGrant();
      final outcome = await harness.proposeRaw(source: 'msg-not-registered');
      expect(outcome.status, 'blocked');
      expect(outcome.reasonCode, 'evidence_unreadable');
    });

    test('默认证据读取：3A 偏好记忆的有效来源可生效，撤回后失效且不复活', () async {
      await harness.openGrant();
      await harness.seedPreferenceMemory(
        memoryId: 'pref-inc-valid',
        sourceId: 'msg-pref-valid',
      );
      final proposal = await harness.proposeRaw(source: 'msg-pref-valid');
      expect(proposal.status, 'proposed', reason: proposal.reasonCode);
      expect((await harness.confirmRaw(proposal.incrementId!)).isConfirmed, isTrue);
      expect((await harness.assembleRaw()).values['schedule_reply_style'], 'single');

      await db.execute(
        "UPDATE organism_memory_sources SET state='withdrawn' WHERE stable_source_id='msg-pref-valid'",
      );
      expect(
        (await harness.assembleRaw()).values['schedule_reply_style'],
        'two_options',
      );
      expect(
        (await harness.rawService().loadIncrement(proposal.incrementId!))!.status,
        PreferenceIncrementStatus.revoked,
      );
      // 来源恢复也不得自动复活已落失效的增量。
      await db.execute(
        "UPDATE organism_memory_sources SET state='valid' WHERE stable_source_id='msg-pref-valid'",
      );
      expect(
        (await harness.assembleRaw()).values['schedule_reply_style'],
        'two_options',
      );
    });

    test('默认证据读取：memory 域核验修订/删除与自然掉档语义', () async {
      await harness.openGrant();
      await harness.seedPreferenceMemory(
        memoryId: 'pref-inc-memory',
        sourceId: 'msg-memory-source',
      );
      final proposal = await harness.proposeRaw(
        source: 'pref-inc-memory',
        sourceDomain: 'memory',
      );
      expect(proposal.status, 'proposed', reason: proposal.reasonCode);
      // 记忆修订与提议不一致 → 拒绝。
      await db.execute(
        "UPDATE organism_memories SET revision=2 WHERE id='pref-inc-memory'",
      );
      expect(
        (await harness.confirmRaw(proposal.incrementId!)).reasonCode,
        'source_revoked',
      );
      await db.execute(
        "UPDATE organism_memories SET revision=1 WHERE id='pref-inc-memory'",
      );
      expect((await harness.confirmRaw(proposal.incrementId!)).isConfirmed, isTrue);
      // 自然过期：不生效，但保留 confirmed 状态，证据恢复后可再生效。
      await db.execute(
        "UPDATE organism_memories SET valid_until='2020-01-01T00:00:00.000Z' WHERE id='pref-inc-memory'",
      );
      expect(
        (await harness.assembleRaw()).values['schedule_reply_style'],
        'two_options',
      );
      expect(
        (await harness.rawService().loadIncrement(proposal.incrementId!))!.status,
        PreferenceIncrementStatus.confirmed,
      );
      // 删除：落失效状态，不复活。
      await db.execute(
        "UPDATE organism_memories SET valid_until=NULL, status='deleted' WHERE id='pref-inc-memory'",
      );
      expect(
        (await harness.assembleRaw()).values['schedule_reply_style'],
        'two_options',
      );
      expect(
        (await harness.rawService().loadIncrement(proposal.incrementId!))!.status,
        PreferenceIncrementStatus.revoked,
      );
    });
  });
}
