/// PR-3A：长期记忆三载体、经历写入、检索、L1 整理、纠正与删除传播。
///
/// 真实 SQLite（defaultMigrationPlan）+ 真实 AES 列加密 + 固定时钟 + 真实
/// owner/AI 直连授权。覆盖 GPT 2026-12-25 21:24 批准的阻断验收项：授权隔离、
/// 证据真实性、整理一致性、纠正与遗忘、边界与恢复、一致性与回退。
library;

import 'dart:convert';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/ai/organism/organism_events.dart';
import 'package:jingyu_host/src/ai/organism/organism_experience_writer.dart';
import 'package:jingyu_host/src/ai/organism/organism_memory_consolidation.dart';
import 'package:jingyu_host/src/ai/organism/organism_memory_models.dart';
import 'package:jingyu_host/src/ai/organism/organism_memory_retrieval.dart';
import 'package:jingyu_host/src/ai/organism/organism_memory_store.dart';
import 'package:jingyu_host/src/ai/organism/organism_memory_switch.dart';
import 'package:jingyu_host/src/composition/migration_plan.dart';
import 'package:jingyu_host/src/social/owner_ai_direct_consent.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
import 'package:jingyu_host/src/storage/database.dart';
import 'package:jingyu_host/src/storage/delete_watermark.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:test/test.dart';

const _owner = 'mem-owner';
const _ai = 'mem-ai';
const _profile = 'mem-profile';
const _otherOwner = 'mem-other-owner';
const _otherAi = 'mem-other-ai';
const _otherProfile = 'mem-other-profile';
const _pilot = 'pilot:$_owner:$_profile';

Future<void> _seedAccount(Database db, String id, String kind) => db.execute(
  'INSERT OR IGNORE INTO account VALUES (?, ?, ?, 0, 0, ?, 0, 0)',
  [id, id, kind, kind == 'ai' ? null : 'fixture'],
);

final class _MemoryHarness {
  _MemoryHarness(this.db, this.clock, this.cipher, {String switchValue = 'off'})
    : store = OrganismMemoryStore(
        database: db,
        cipher: cipher,
        clock: clock,
        config: OrganismMemorySwitch.parse(switchValue),
      ) {
    writer = OrganismExperienceWriter(
      database: db,
      cipher: cipher,
      clock: clock,
      config: store.config,
      store: store,
    );
    retrieval = OrganismMemoryRetrieval(
      database: db,
      clock: clock,
      store: store,
    );
    consolidation = OrganismMemoryConsolidation(
      database: db,
      cipher: cipher,
      clock: clock,
      store: store,
      config: store.config,
      port: port,
      ownerMessageVersion: () async => ownerVersion,
    );
  }

  final SqliteDatabase db;
  final FakeClock clock;
  final AesGcmColumnCipher cipher;
  final OrganismMemoryStore store;
  final _ConsolidationPortStub port = _ConsolidationPortStub();
  late final OrganismExperienceWriter writer;
  late final OrganismMemoryRetrieval retrieval;
  late final OrganismMemoryConsolidation consolidation;
  int ownerVersion = 0;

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

  Future<int> grantRevision() async {
    final grant = await store.activeGrant(
      ownerId: _owner,
      aiProfileId: _profile,
    );
    expect(grant, isNotNull, reason: 'active grant required');
    return grant!.revision;
  }

  Future<List<OrganismEvent>> events([String? domain]) => store.events
      .listEvents(ownerId: _owner, aiProfileId: _profile, sourceDomain: domain);

  Future<List<LongTermMemory>> memories() =>
      store.loadMemories(ownerId: _owner, aiProfileId: _profile);

  Future<MemoryCarriers> carriers() =>
      store.projectCarriers(ownerId: _owner, aiProfileId: _profile);
}

final class _ConsolidationPortStub implements MemoryConsolidationPort {
  final List<ConsolidationDraft?> drafts = <ConsolidationDraft?>[];
  int calls = 0;
  Future<void> Function()? onCall;

  @override
  Future<ConsolidationDraft?> compress(MemoryConsolidationInput input) async {
    calls++;
    final callback = onCall;
    onCall = null;
    if (callback != null) await callback();
    return drafts.isEmpty ? null : drafts.removeAt(0);
  }
}

MemoryDraft _draft({
  required String id,
  required String content,
  required String sourceStableId,
  MemoryKind kind = MemoryKind.experience,
  OrganismMemoryStatus status = OrganismMemoryStatus.active,
  MemoryEvidence evidence = MemoryEvidence.hostDecision,
  MemoryLossability lossability = MemoryLossability.durable,
  int salience = 3,
  String subjectKey = 'self',
  String sceneKey = 'owner_private',
  String sourceDomain = 'life',
  DateTime? validUntil,
  String? supersedesId,
}) => MemoryDraft(
  id: id,
  kind: kind,
  status: status,
  evidence: evidence,
  lossability: lossability,
  salience: salience,
  content: content,
  subjectKey: subjectKey,
  sceneKey: sceneKey,
  origin: 'test',
  validUntil: validUntil,
  supersedesId: supersedesId,
  sources: <MemorySourceInput>[
    MemorySourceInput(
      domain: sourceDomain,
      stableId: sourceStableId,
      revision: 1,
      evidence: evidence,
      occurredAt: DateTime.utc(2026, 12, 25, 10),
    ),
  ],
);

Future<LongTermMemory> _writeFact(
  _MemoryHarness harness, {
  required String id,
  required String content,
  required String sourceStableId,
  MemoryKind kind = MemoryKind.fact,
  MemoryEvidence evidence = MemoryEvidence.hostDecision,
  int salience = 3,
  String subjectKey = 'self',
  String sceneKey = 'owner_private',
  OrganismMemoryStatus status = OrganismMemoryStatus.active,
  String sourceDomain = 'life',
  DateTime? validUntil,
}) async {
  final result = await harness.store.writeMemory(
    ownerId: _owner,
    aiProfileId: _profile,
    draft: _draft(
      id: id,
      content: content,
      sourceStableId: sourceStableId,
      kind: kind,
      evidence: evidence,
      salience: salience,
      subjectKey: subjectKey,
      sceneKey: sceneKey,
      status: status,
      sourceDomain: sourceDomain,
      validUntil: validUntil,
    ),
  );
  expect(result.isOk, isTrue, reason: '${result.failureOrNull}');
  expect(
    result.value.isWritten,
    isTrue,
    reason: '${result.value.status} ${result.value.reason}',
  );
  return result.value.memory!;
}

Future<void> _worldEvent(
  _MemoryHarness harness, {
  required int authEpoch,
  required String stableId,
  required String state,
  required int revision,
  required String evidence,
  String operation = 'action',
}) async {
  final result = await harness.store.events.recordEvent(
    ownerId: _owner,
    aiProfileId: _profile,
    sourceDomain: 'world',
    stableSourceId: stableId,
    sourceRevision: revision,
    kind: 'world.$operation.$state',
    occurredAt: harness.clock.now().toUtc(),
    evidenceLevel: evidence,
    audience: 'owner_private',
    authEpoch: authEpoch,
    payload: <String, Object?>{'operation': operation},
  );
  expect(result.isOk, isTrue, reason: '${result.failureOrNull}');
}

Future<void> _seedExperience(
  _MemoryHarness harness, {
  String content = '我昨天完成了读诗。',
}) async {
  await _writeFact(
    harness,
    id: 'poem-memory',
    content: content,
    sourceStableId: 'action:poem-1',
    kind: MemoryKind.experience,
    evidence: MemoryEvidence.hostReceipt,
    salience: 4,
    sourceDomain: 'world',
  );
}

ConsolidationDraft _validDraft({
  List<ConsolidationClaim>? claims,
  String summary = '我最近完成了读诗，并记下了未结事项。',
}) => ConsolidationDraft(
  summary: summary,
  claims:
      claims ??
      <ConsolidationClaim>[
        const ConsolidationClaim(
          text: '我昨天完成了读诗。',
          sourceMemoryIds: <String>['poem-memory'],
          subjectKeys: <String>['self'],
        ),
      ],
);

void main() {
  late SqliteDatabase db;
  late AesGcmColumnCipher cipher;
  late FakeClock clock;
  late _MemoryHarness harness;

  Future<_MemoryHarness> reconfigure({String switchValue = 'off'}) async {
    harness = _MemoryHarness(db, clock, cipher, switchValue: switchValue);
    return harness;
  }

  setUp(() async {
    db = await SqliteDatabase.open(
      ':memory:',
      migrations: defaultMigrationPlan(),
    );
    cipher = AesGcmColumnCipher(List<int>.generate(32, (i) => i));
    clock = FakeClock(DateTime.utc(2026, 12, 25, 10));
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
    harness = _MemoryHarness(db, clock, cipher);
  });

  tearDown(() async {
    await db.close();
    cipher.dispose();
  });

  group('开关与数据落点', () {
    test('off：零事件、零长期记忆、零检索注入', () async {
      await harness.openGrant();
      final revision = await harness.grantRevision();
      await _worldEvent(
        harness,
        authEpoch: revision,
        stableId: 'action:a1',
        state: 'completed',
        revision: 5,
        evidence: 'host_receipt',
      );
      final sync = await harness.writer.syncExperiences(
        ownerId: _owner,
        aiProfileId: _profile,
      );
      expect(sync.valueOrNull!.reason, 'switch_off');
      expect(await harness.events('experience'), isEmpty);
      expect(await harness.memories(), isEmpty);
      final retrieval = await harness.retrieval.retrieve(
        ownerId: _owner,
        aiProfileId: _profile,
        query: '读诗',
        requestKey: 'off-1',
      );
      expect(retrieval.outcome, MemoryRetrievalOutcome.noEvidence);
      expect(retrieval.injected, isEmpty);
    });

    test('shadow：I6 授权下只登记 experience 事件，不写正式记忆、不注入', () async {
      await harness.openGrant();
      final revision = await harness.grantRevision();
      await _worldEvent(
        harness,
        authEpoch: revision,
        stableId: 'action:a1',
        state: 'completed',
        revision: 5,
        evidence: 'host_receipt',
      );
      await reconfigure(switchValue: 'shadow');
      final sync = await harness.writer.syncExperiences(
        ownerId: _owner,
        aiProfileId: _profile,
      );
      expect(sync.valueOrNull!.observedEvents, 1);
      expect(await harness.events('experience'), hasLength(1));
      expect(await harness.memories(), isEmpty);
      final retrieval = await harness.retrieval.retrieve(
        ownerId: _owner,
        aiProfileId: _profile,
        query: '读诗',
        requestKey: 'shadow-1',
      );
      expect(retrieval.outcome, MemoryRetrievalOutcome.noEvidence);
      expect(retrieval.injected, isEmpty);
    });

    test('pilot 匹配实例才生效；非法/不匹配一律按 off', () async {
      expect(
        OrganismMemorySwitch.parse(' shadow '),
        same(OrganismMemorySwitch.off),
      );
      expect(
        OrganismMemorySwitch.parse('pilot:$_owner'),
        same(OrganismMemorySwitch.off),
      );
      expect(
        OrganismMemorySwitch.parse('pilot:$_owner:$_profile'),
        isNot(same(OrganismMemorySwitch.off)),
      );
      final pilot = OrganismMemorySwitch.parse(_pilot);
      expect(pilot.mode, OrganismMemoryMode.pilot);
      expect(
        pilot.effectiveFor(ownerId: _owner, aiProfileId: _otherProfile),
        OrganismMemoryMode.off,
      );
      await harness.openGrant();
      final revision = await harness.grantRevision();
      await _worldEvent(
        harness,
        authEpoch: revision,
        stableId: 'action:a1',
        state: 'completed',
        revision: 5,
        evidence: 'host_receipt',
      );
      await reconfigure(switchValue: _pilot);
      final sync = await harness.writer.syncExperiences(
        ownerId: _owner,
        aiProfileId: _profile,
      );
      expect(sync.valueOrNull!.archived, 1);
      expect(await harness.memories(), hasLength(1));
    });
  });

  group('授权隔离', () {
    test('未授权、跨实例、跨受众：零事件、零记忆、零注入', () async {
      await reconfigure(switchValue: _pilot);
      final mismatch = await harness.writer.syncExperiences(
        ownerId: _owner,
        aiProfileId: _otherProfile,
      );
      expect(mismatch.valueOrNull!.reason, 'instance_mismatch');
      final ungranted = await harness.writer.syncExperiences(
        ownerId: _owner,
        aiProfileId: _profile,
      );
      expect(ungranted.valueOrNull!.reason, 'no_grant');
      expect(await harness.events(), isEmpty);
      expect(await harness.memories(), isEmpty);
      final retrieval = await harness.retrieval.retrieve(
        ownerId: _owner,
        aiProfileId: _profile,
        query: '读诗',
        requestKey: 'ungranted-1',
      );
      expect(retrieval.outcome, MemoryRetrievalOutcome.forbidden);
      expect(retrieval.injected, isEmpty);
    });

    test('跨受众来源不落库；公开/群检索零注入', () async {
      await harness.openGrant();
      await reconfigure(switchValue: _pilot);
      final result = await harness.store.writeMemory(
        ownerId: _owner,
        aiProfileId: _profile,
        draft: MemoryDraft(
          id: 'group-source-1',
          kind: MemoryKind.fact,
          status: OrganismMemoryStatus.active,
          evidence: MemoryEvidence.hostDecision,
          lossability: MemoryLossability.durable,
          salience: 2,
          content: '群里的公开事实。',
          subjectKey: 'self',
          sceneKey: 'owner_private',
          origin: 'test',
          sources: <MemorySourceInput>[
            MemorySourceInput(
              domain: 'group',
              stableId: 'group-msg-1',
              revision: 1,
              evidence: MemoryEvidence.hostDecision,
              occurredAt: clock.now().toUtc(),
              audience: 'group',
            ),
          ],
        ),
      );
      expect(result.valueOrNull!.status, MemoryWriteStatus.skipped);
      expect(result.valueOrNull!.reason, 'audience_not_allowed');
      expect(await harness.memories(), isEmpty);
    });

    test('撤权后重放/检索不复活；撤权后整理作废上一版', () async {
      final grant = await harness.openGrant();
      await reconfigure(switchValue: _pilot);
      await _seedExperience(harness);
      expect(await harness.memories(), hasLength(1));
      await harness.revokeGrant(grant);
      final carriers = await harness.carriers();
      expect(carriers.longTerm, isEmpty);
      expect(carriers.presence.latestExperienceId, isNull);
      final retrieval = await harness.retrieval.retrieve(
        ownerId: _owner,
        aiProfileId: _profile,
        query: '读诗',
        requestKey: 'revoked-1',
      );
      expect(retrieval.outcome, MemoryRetrievalOutcome.forbidden);
      expect(retrieval.injected, isEmpty);
      final consolidation = await harness.consolidation.consolidate(
        ownerId: _owner,
        aiProfileId: _profile,
      );
      expect(
        consolidation.status,
        ConsolidationOutcomeStatus.authorizationInvalidated,
      );
      expect(
        await harness.consolidation.latestValidatedVersion(
          ownerId: _owner,
          aiProfileId: _profile,
        ),
        isNull,
      );
    });
  });

  group('经历写入与证据真实性', () {
    test('只有权威完成回执才说完成；计划/失败/未知保留原语义', () async {
      await harness.openGrant();
      final revision = await harness.grantRevision();
      await reconfigure(switchValue: _pilot);
      // poem-1：计划 → 执行中 → 未知 → 失败 → 权威完成。
      await _worldEvent(
        harness,
        authEpoch: revision,
        stableId: 'action:poem-1',
        state: 'planned',
        revision: 1,
        evidence: 'host_decision',
      );
      await _worldEvent(
        harness,
        authEpoch: revision,
        stableId: 'action:poem-1',
        state: 'in_progress',
        revision: 2,
        evidence: 'host_decision',
      );
      await _worldEvent(
        harness,
        authEpoch: revision,
        stableId: 'action:poem-1',
        state: 'result_unknown',
        revision: 3,
        evidence: 'host_decision',
      );
      await _worldEvent(
        harness,
        authEpoch: revision,
        stableId: 'action:poem-1',
        state: 'failed',
        revision: 4,
        evidence: 'host_decision',
      );
      await _worldEvent(
        harness,
        authEpoch: revision,
        stableId: 'action:poem-1',
        state: 'completed',
        revision: 5,
        evidence: 'host_receipt',
      );
      // read-1：失败；walk-1：只有执行中。
      await _worldEvent(
        harness,
        authEpoch: revision,
        stableId: 'action:read-1',
        state: 'failed',
        revision: 4,
        evidence: 'host_decision',
      );
      await _worldEvent(
        harness,
        authEpoch: revision,
        stableId: 'action:walk-1',
        state: 'in_progress',
        revision: 2,
        evidence: 'host_decision',
      );

      final sync = await harness.writer.syncExperiences(
        ownerId: _owner,
        aiProfileId: _profile,
      );
      expect(sync.valueOrNull!.observedEvents, 3);
      final memories = await harness.memories();
      final poem = memories.singleWhere(
        (m) => m.id == 'exp:world:${memoryContentDigest('action:poem-1')}@5',
      );
      expect(poem.content, contains('完成了世界动作'));
      expect(poem.evidence, MemoryEvidence.hostReceipt);
      final read = memories.singleWhere(
        (m) => m.id == 'exp:world:${memoryContentDigest('action:read-1')}@4',
      );
      expect(read.content, contains('未完成'));
      expect(read.content, contains('失败'));
      expect(read.content, isNot(contains('我完成了')));
      expect(read.evidence, MemoryEvidence.hostDecision);
      expect(
        memories.where(
          (m) => m.id.contains(memoryContentDigest('action:walk-1')),
        ),
        isEmpty,
        reason: '执行中不产生完成或未完成事实',
      );
      final again = await harness.writer.syncExperiences(
        ownerId: _owner,
        aiProfileId: _profile,
      );
      expect(again.valueOrNull!.duplicates, 2);
      expect(await harness.memories(), hasLength(2));
    });

    test('PR-1 约定追问以实际发出的消息为准；未发出零经历', () async {
      await harness.openGrant();
      await reconfigure(switchValue: _pilot);
      await db.execute(
        '''INSERT INTO organism_commitment_followups
(root_commitment_id, owner_id, ai_profile_id, schedule_generation, schedule_id, slot_id, message_id, asked_at)
VALUES (?, ?, ?, 1, 'schedule-1', NULL, NULL, ?)''',
        ['root-1', _owner, _profile, clock.now().toUtc().toIso8601String()],
      );
      await harness.writer.syncExperiences(
        ownerId: _owner,
        aiProfileId: _profile,
      );
      expect(await harness.memories(), isEmpty);
      expect(await harness.events('experience'), isEmpty);

      await db.execute(
        "UPDATE organism_commitment_followups SET message_id='msg-1'",
      );
      final sync = await harness.writer.syncExperiences(
        ownerId: _owner,
        aiProfileId: _profile,
      );
      expect(sync.valueOrNull!.archived, 1);
      expect(await harness.memories(), hasLength(1));
      expect((await harness.memories()).single.content, contains('向主人追问了约定进展'));
    });

    test('来源墓碑阻止“别记”后从旧事件重建经历', () async {
      await harness.openGrant();
      final revision = await harness.grantRevision();
      await reconfigure(switchValue: _pilot);
      await _worldEvent(
        harness,
        authEpoch: revision,
        stableId: 'action:poem-1',
        state: 'completed',
        revision: 5,
        evidence: 'host_receipt',
      );
      await harness.writer.syncExperiences(
        ownerId: _owner,
        aiProfileId: _profile,
      );
      expect(await harness.memories(), hasLength(1));
      final forgotten = await harness.store.forgetBySource(
        ownerId: _owner,
        aiProfileId: _profile,
        domain: 'world',
        stableId: 'action:poem-1',
        reason: 'owner_forget',
      );
      expect(forgotten.valueOrNull, hasLength(1));
      final again = await harness.writer.syncExperiences(
        ownerId: _owner,
        aiProfileId: _profile,
      );
      expect(again.valueOrNull!.archived, 0);
      expect(again.valueOrNull!.skippedForgotten, greaterThanOrEqualTo(1));
      final active = (await harness.memories())
          .where((m) => m.status == OrganismMemoryStatus.active)
          .toList();
      expect(active, isEmpty);
    });
  });

  group('三载体', () {
    test('presence 只留最新且 TTL；长期记忆带来源与有效期；关系只认最新', () async {
      await harness.openGrant();
      final revision = await harness.grantRevision();
      await reconfigure(switchValue: _pilot);
      await harness.store.events.recordEvent(
        ownerId: _owner,
        aiProfileId: _profile,
        sourceDomain: 'life',
        stableSourceId: 'activity-1',
        sourceRevision: 1,
        kind: 'life.activity',
        occurredAt: clock.now().toUtc(),
        evidenceLevel: 'host_decision',
        audience: 'owner_private',
        authEpoch: revision,
        payload: <String, Object?>{'activity': '画画', 'mood': '平静', 'energy': 3},
      );
      await _writeFact(
        harness,
        id: 'exp-1',
        content: '我刚刚画完一幅画。',
        sourceStableId: 'activity-1',
        kind: MemoryKind.experience,
      );
      clock.advance(const Duration(minutes: 2));
      await _writeFact(
        harness,
        id: 'exp-2',
        content: '我刚刚开始读诗。',
        sourceStableId: 'activity-2',
        kind: MemoryKind.experience,
      );
      var carriers = await harness.carriers();
      expect(carriers.presence.shortTerm['近期关注话题'], '画画');
      expect(carriers.presence.latestExperienceId, 'exp-2');
      expect(
        carriers.longTerm.map((v) => v.id),
        containsAll(<String>['exp-1', 'exp-2']),
      );

      // 只留最新一条在场经历：过 TTL 后省略；长期记忆仍保留。
      clock.advance(const Duration(minutes: 31));
      carriers = await harness.carriers();
      expect(carriers.presence.latestExperienceId, isNull);
      expect(carriers.presence.shortTerm, isEmpty);
      expect(carriers.longTerm, isNotEmpty);

      // 关系状态：覆盖；最新来源被删后未知，不回退旧称呼。
      await harness.store.setRelationshipState(
        ownerId: _owner,
        aiProfileId: _profile,
        addressTerm: '姐姐',
        sourceDomain: 'owner_message',
        sourceStableId: 'msg-1',
      );
      await harness.store.setRelationshipState(
        ownerId: _owner,
        aiProfileId: _profile,
        addressTerm: '小雨',
        sourceDomain: 'owner_message',
        sourceStableId: 'msg-2',
      );
      expect((await harness.carriers()).relationship.addressTerm, '小雨');
      await harness.store.forgetBySource(
        ownerId: _owner,
        aiProfileId: _profile,
        domain: 'owner_message',
        stableId: 'msg-2',
        reason: 'owner_forget',
      );
      final relationship = (await harness.carriers()).relationship;
      expect(relationship.isKnown, isFalse);
      expect(relationship.addressTerm, isNull);
    });
  });

  group('检索与强化', () {
    test('无证据不注入；跨人同名/跨场景/跨受众不串；预算整项取舍；日志幂等无正文', () async {
      await harness.openGrant();
      await reconfigure(switchValue: _pilot);
      await _seedExperience(harness);
      await _writeFact(
        harness,
        id: 'person-coworker',
        content: '小周喜欢喝美式。',
        sourceStableId: 'act-c',
        subjectKey: 'person:小周#coworker',
      );
      await _writeFact(
        harness,
        id: 'person-neighbor',
        content: '小周住在城东。',
        sourceStableId: 'act-n',
        subjectKey: 'person:小周#neighbor',
      );
      await _writeFact(
        harness,
        id: 'scene-study',
        content: '我在书房读诗。',
        sourceStableId: 'act-s',
        sceneKey: 'scene:study',
      );
      await _writeFact(
        harness,
        id: 'pending-1',
        content: '我猜主人喜欢喝茶。',
        sourceStableId: 'act-p',
        status: OrganismMemoryStatus.pending,
      );
      await _writeFact(
        harness,
        id: 'expired-1',
        content: '我昨天完成了读诗，但这条已过期。',
        sourceStableId: 'act-e',
        validUntil: clock.now().toUtc().subtract(const Duration(minutes: 1)),
      );

      final empty = await harness.retrieval.retrieve(
        ownerId: _owner,
        aiProfileId: _profile,
        query: '今天天气怎么样',
        requestKey: 'empty-1',
      );
      expect(empty.outcome, MemoryRetrievalOutcome.noEvidence);
      expect(empty.injected, isEmpty);

      final hit = await harness.retrieval.retrieve(
        ownerId: _owner,
        aiProfileId: _profile,
        query: '读诗',
        requestKey: 'hit-1',
      );
      expect(hit.outcome, MemoryRetrievalOutcome.injected);
      expect(hit.injected.map((c) => c.memoryId), <String>['poem-memory']);
      expect(hit.citationGuard.canCite('poem-memory'), isTrue);
      expect(hit.citationGuard.canCite('scene-study'), isFalse);
      expect(hit.citationGuard.rejected(<String>['scene-study']), <String>[
        'scene-study',
      ]);

      final coworker = await harness.retrieval.retrieve(
        ownerId: _owner,
        aiProfileId: _profile,
        query: '小周',
        requestKey: 'coworker-1',
        subjectKey: 'person:小周#coworker',
      );
      expect(coworker.outcome, MemoryRetrievalOutcome.injected);
      expect(coworker.injected.map((c) => c.memoryId), <String>[
        'person-coworker',
      ]);
      final coworkerJson = jsonEncode(coworker.toJson());
      expect(coworkerJson, contains('美式'));
      expect(coworkerJson, isNot(contains('城东')));

      final stranger = await harness.retrieval.retrieve(
        ownerId: _owner,
        aiProfileId: _profile,
        query: '小周',
        requestKey: 'stranger-1',
        subjectKey: 'person:小周#stranger',
      );
      expect(stranger.outcome, MemoryRetrievalOutcome.forbidden);
      expect(stranger.injected, isEmpty);
      final strangerJson = jsonEncode(stranger.toJson());
      expect(strangerJson, isNot(contains('美式')));
      expect(strangerJson, isNot(contains('城东')));

      final study = await harness.retrieval.retrieve(
        ownerId: _owner,
        aiProfileId: _profile,
        query: '读诗',
        requestKey: 'study-1',
        sceneKey: 'scene:study',
      );
      expect(study.outcome, MemoryRetrievalOutcome.injected);
      expect(
        study.injected.map((c) => c.memoryId),
        containsAll(<String>['poem-memory', 'scene-study']),
      );
      expect(
        study.injected.map((c) => c.memoryId),
        isNot(contains('pending-1')),
      );
      expect(
        study.injected.map((c) => c.memoryId),
        isNot(contains('expired-1')),
      );

      final work = await harness.retrieval.retrieve(
        ownerId: _owner,
        aiProfileId: _profile,
        query: '读诗',
        requestKey: 'work-1',
        sceneKey: 'scene:work',
      );
      expect(work.outcome, MemoryRetrievalOutcome.injected);
      expect(work.injected.map((c) => c.memoryId), <String>['poem-memory']);

      final group = await harness.retrieval.retrieve(
        ownerId: _owner,
        aiProfileId: _profile,
        query: '读诗',
        requestKey: 'group-1',
        audience: 'group',
      );
      expect(group.outcome, MemoryRetrievalOutcome.forbidden);
      expect(group.injected, isEmpty);

      final oneItem = await harness.retrieval.retrieve(
        ownerId: _owner,
        aiProfileId: _profile,
        query: '读诗',
        requestKey: 'budget-items',
        sceneKey: 'scene:study',
        maxItems: 1,
      );
      expect(oneItem.injected, hasLength(1));

      final noBytes = await harness.retrieval.retrieve(
        ownerId: _owner,
        aiProfileId: _profile,
        query: '读诗',
        requestKey: 'budget-bytes',
        sceneKey: 'scene:study',
        maxBytes: 2,
      );
      expect(noBytes.outcome, MemoryRetrievalOutcome.noEvidence);
      expect(noBytes.reasons, contains('budget_exhausted'));

      // 日志幂等、无原 query 正文；检索不强化。
      await harness.retrieval.retrieve(
        ownerId: _owner,
        aiProfileId: _profile,
        query: '读诗',
        requestKey: 'hit-1',
      );
      final logs = await db.query(
        'SELECT * FROM organism_memory_retrieval_log WHERE owner_id=? AND ai_profile_id=?',
        [_owner, _profile],
      );
      expect(logs.where((row) => row['request_key'] == 'hit-1'), hasLength(1));
      expect(
        logs.any((row) => (row.values.join(' ')).contains('读诗')),
        isFalse,
        reason: '日志只存 query 摘要，不存原 query',
      );
      final memory = (await harness.memories()).singleWhere(
        (m) => m.id == 'poem-memory',
      );
      expect(memory.lastDirectUseAt, isNull);
      expect(memory.directUseCount, 0);
      expect(
        await harness.events('memory'),
        hasLength(5),
        reason: '检索没有新增任何记忆事件（仅写入期 5 条 fact 写入事件）',
      );

      // 删除后日志引用清除、检索不复活。
      await harness.store.forgetMemory(
        ownerId: _owner,
        aiProfileId: _profile,
        memoryId: 'poem-memory',
        reason: 'owner_forget',
      );
      final afterForget = await db.query(
        'SELECT * FROM organism_memory_retrieval_log WHERE owner_id=? AND ai_profile_id=?',
        [_owner, _profile],
      );
      expect(
        afterForget.any(
          (row) => (row['injected_ids'] as String).contains('poem-memory'),
        ),
        isFalse,
      );
      final post = await harness.retrieval.retrieve(
        ownerId: _owner,
        aiProfileId: _profile,
        query: '读诗',
        requestKey: 'after-forget',
        sceneKey: 'scene:study',
      );
      expect(
        post.injected.map((c) => c.memoryId),
        isNot(contains('poem-memory')),
      );
      expect(jsonEncode(post.toJson()), isNot(contains('我昨天完成了读诗')));
    });

    test('检索不强化；显式直接命中才有限提升且幂等封顶', () async {
      await harness.openGrant();
      await reconfigure(switchValue: _pilot);
      await _seedExperience(harness);
      await harness.retrieval.retrieve(
        ownerId: _owner,
        aiProfileId: _profile,
        query: '读诗',
        requestKey: 'no-reinforce',
      );
      final before = (await harness.memories()).single;
      expect(before.lastDirectUseAt, isNull);
      expect(before.directUseCount, 0);
      expect(await harness.events('memory'), isEmpty);

      for (var i = 0; i < memoryMaxDirectUseBoost + 2; i++) {
        final result = await harness.store.markDirectlyUsed(
          ownerId: _owner,
          aiProfileId: _profile,
          memoryId: 'poem-memory',
          requestKey: 'use-$i',
        );
        expect(result.isOk, isTrue, reason: '${result.failureOrNull}');
      }
      final after = (await harness.memories()).single;
      expect(after.directUseCount, memoryMaxDirectUseBoost);
      expect(after.salience, before.salience + memoryMaxDirectUseBoost);
      expect(after.lastDirectUseAt, clock.now().toUtc());
      expect(
        await harness.events('memory'),
        hasLength(memoryMaxDirectUseBoost),
      );
    });
  });

  group('纠正、撤回、删除与恢复', () {
    test('纠正后旧结论退出当前事实，重复提及/检索不复活', () async {
      await harness.openGrant();
      await reconfigure(switchValue: _pilot);
      await _seedExperience(harness);
      final corrected = await harness.store.correctMemory(
        ownerId: _owner,
        aiProfileId: _profile,
        oldMemoryId: 'poem-memory',
        replacement: MemoryDraft(
          id: 'poem-memory-v2',
          kind: MemoryKind.experience,
          status: OrganismMemoryStatus.active,
          evidence: MemoryEvidence.hostReceipt,
          lossability: MemoryLossability.durable,
          salience: 4,
          content: '我昨天完成了读诗，但只完成了一半。',
          subjectKey: 'self',
          sceneKey: 'owner_private',
          origin: 'world_completed',
          supersedesId: 'poem-memory',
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
        requestKey: 'fix-1',
      );
      expect(corrected.valueOrNull!.isWritten, isTrue);
      final carriers = await harness.carriers();
      expect(carriers.longTerm.map((v) => v.id), <String>['poem-memory-v2']);
      final retrieval = await harness.retrieval.retrieve(
        ownerId: _owner,
        aiProfileId: _profile,
        query: '读诗',
        requestKey: 'after-fix',
      );
      expect(retrieval.injected.single.memoryId, 'poem-memory-v2');
      expect(retrieval.injected.single.content, contains('一半'));
      final again = await harness.retrieval.retrieve(
        ownerId: _owner,
        aiProfileId: _profile,
        query: '昨天读诗',
        requestKey: 'after-fix-2',
      );
      expect(again.injected.map((c) => c.memoryId), <String>['poem-memory-v2']);
    });

    test('撤回单一来源后按剩余有效证据重算', () async {
      await harness.openGrant();
      await reconfigure(switchValue: _pilot);
      final result = await harness.store.writeMemory(
        ownerId: _owner,
        aiProfileId: _profile,
        draft: MemoryDraft(
          id: 'multi-1',
          kind: MemoryKind.experience,
          status: OrganismMemoryStatus.active,
          evidence: MemoryEvidence.hostDecision,
          lossability: MemoryLossability.durable,
          salience: 3,
          content: '我昨天读诗，也整理了书架。',
          subjectKey: 'self',
          sceneKey: 'owner_private',
          origin: 'test',
          sources: <MemorySourceInput>[
            MemorySourceInput(
              domain: 'life',
              stableId: 'activity-1',
              revision: 1,
              evidence: MemoryEvidence.hostDecision,
              occurredAt: clock.now().toUtc(),
            ),
            MemorySourceInput(
              domain: 'life',
              stableId: 'activity-2',
              revision: 1,
              evidence: MemoryEvidence.hostDecision,
              occurredAt: clock.now().toUtc(),
            ),
          ],
        ),
      );
      expect(result.valueOrNull!.isWritten, isTrue);
      final first = await harness.store.withdrawSource(
        ownerId: _owner,
        aiProfileId: _profile,
        domain: 'life',
        stableId: 'activity-1',
        reason: 'owner_recalled',
      );
      expect(first.valueOrNull, 1);
      expect(
        (await harness.memories()).single.status,
        OrganismMemoryStatus.active,
        reason: '仍有剩余有效来源，保持 active',
      );
      final carriers = await harness.carriers();
      expect(carriers.longTerm.single.sources, hasLength(1));
      expect(carriers.longTerm.single.sources.single.stableId, 'activity-2');
      final second = await harness.store.withdrawSource(
        ownerId: _owner,
        aiProfileId: _profile,
        domain: 'life',
        stableId: 'activity-2',
        reason: 'owner_recalled',
      );
      expect(second.valueOrNull, 1);
      expect(
        (await harness.memories()).single.status,
        OrganismMemoryStatus.retired,
      );
      expect((await harness.carriers()).longTerm, isEmpty);
      final retrieval = await harness.retrieval.retrieve(
        ownerId: _owner,
        aiProfileId: _profile,
        query: '读诗',
        requestKey: 'after-withdraw',
      );
      expect(retrieval.injected, isEmpty);
    });

    test('“别记”后检索/整理/关系不复活；旧备份恢复套墓碑', () async {
      await harness.openGrant();
      await reconfigure(switchValue: _pilot);
      await _seedExperience(harness);
      await harness.retrieval.retrieve(
        ownerId: _owner,
        aiProfileId: _profile,
        query: '读诗',
        requestKey: 'log-before-forget',
      );
      final forgotten = await harness.store.forgetMemory(
        ownerId: _owner,
        aiProfileId: _profile,
        memoryId: 'poem-memory',
        reason: 'owner_forget',
      );
      expect(forgotten.valueOrNull, isTrue);
      final row = (await harness.memories()).single;
      expect(row.status, OrganismMemoryStatus.deleted);
      expect(row.content, isEmpty, reason: '删除优先：正文清除');
      expect(
        await db.query(
          'SELECT 1 FROM organism_memory_sources WHERE memory_id=?',
          ['poem-memory'],
        ),
        isEmpty,
      );
      final retrieval = await harness.retrieval.retrieve(
        ownerId: _owner,
        aiProfileId: _profile,
        query: '读诗',
        requestKey: 'log-after-forget',
      );
      expect(retrieval.injected, isEmpty);

      // 旧备份恢复：把被删记忆/来源/检索日志放回“旧备份”，套墓碑后不得复活。
      final restored = await SqliteDatabase.open(
        ':memory:',
        migrations: defaultMigrationPlan(),
      );
      try {
        final now = clock.now().toUtc().toIso8601String();
        await restored.execute(
          '''INSERT INTO organism_memories
(id, owner_id, ai_profile_id, kind, status, evidence_level, lossability,
 salience, content_cipher, subject_key, scene_key, origin, revision,
 auth_epoch, created_at, updated_at, direct_use_count)
VALUES (?, ?, ?, 'experience', 'active', 'host_receipt', 'durable', 4,
 'v1:old-backup', 'self', 'owner_private', 'world_completed', 1, 1, ?, ?, 0)''',
          ['poem-memory', _owner, _profile, now, now],
        );
        await restored.execute(
          '''INSERT INTO organism_memory_sources
(memory_id, source_domain, stable_source_id, source_revision, evidence_level,
 audience, auth_epoch, occurred_at, state)
VALUES ('poem-memory', 'world', 'action:poem-1', 5, 'host_receipt',
 'owner_private', 1, ?, 'valid')''',
          [now],
        );
        await restored.execute(
          '''INSERT INTO organism_memory_retrieval_log
(owner_id, ai_profile_id, request_key, outcome, injected_ids, query_digest, created_at)
VALUES (?, ?, 'old-request', 'injected', ?, 'digest', ?)''',
          [
            _owner,
            _profile,
            jsonEncode(<String>['poem-memory']),
            now,
          ],
        );
        final report = await replayDeleteWatermarks(
          live: db,
          restored: restored,
        );
        expect(report.tombstones, greaterThanOrEqualTo(1));
        expect(report.removedRows, greaterThanOrEqualTo(2));
        expect(
          await restored.query('SELECT 1 FROM organism_memories WHERE id=?', [
            'poem-memory',
          ]),
          isEmpty,
        );
        expect(
          await restored.query(
            'SELECT 1 FROM organism_memory_sources WHERE memory_id=?',
            ['poem-memory'],
          ),
          isEmpty,
        );
        expect(
          await restored.query(
            'SELECT 1 FROM organism_memory_retrieval_log WHERE request_key=?',
            ['old-request'],
          ),
          isEmpty,
        );
      } finally {
        await restored.close();
      }

      // 来源墓碑阻止经历写入器从旧事件重建。
      final rebuild = await harness.writer.syncExperiences(
        ownerId: _owner,
        aiProfileId: _profile,
      );
      expect(rebuild.valueOrNull!.archived, 0);
    });
  });

  group('L1 整理', () {
    test('校验失败保留上一版；可空；重放不再调用模型', () async {
      await harness.openGrant();
      await reconfigure(switchValue: _pilot);
      await _seedExperience(harness);
      harness.port.drafts.add(null);
      final empty = await harness.consolidation.consolidate(
        ownerId: _owner,
        aiProfileId: _profile,
      );
      expect(empty.status, ConsolidationOutcomeStatus.empty);
      expect(empty.portCalls, 1);
      expect(
        await harness.consolidation.listVersions(
          ownerId: _owner,
          aiProfileId: _profile,
        ),
        isEmpty,
      );

      // 第一次成功校验：v1。
      harness.port.drafts.add(_validDraft());
      final validated = await harness.consolidation.consolidate(
        ownerId: _owner,
        aiProfileId: _profile,
      );
      expect(validated.status, ConsolidationOutcomeStatus.validated);
      expect(validated.version!.version, 1);
      expect(validated.version!.summary, contains('读诗'));

      // 人物不符：整版拒绝，保留 v1。
      harness.port.drafts.add(
        _validDraft(
          claims: <ConsolidationClaim>[
            const ConsolidationClaim(
              text: '我昨天完成了读诗。',
              sourceMemoryIds: <String>['poem-memory'],
              subjectKeys: <String>['person:小周#neighbor'],
            ),
          ],
        ),
      );
      final rejected = await harness.consolidation.consolidate(
        ownerId: _owner,
        aiProfileId: _profile,
      );
      expect(rejected.status, ConsolidationOutcomeStatus.rejectedValidation);
      expect(rejected.reasons, contains('person_mismatch'));
      final kept = await harness.consolidation.latestValidatedVersion(
        ownerId: _owner,
        aiProfileId: _profile,
      );
      expect(kept, isNotNull);
      expect(kept!.version, 1);
      expect(
        await harness.consolidation.listVersions(
          ownerId: _owner,
          aiProfileId: _profile,
        ),
        hasLength(1),
      );

      // 重放只读已校验版本，不再调用模型。
      final callsBefore = harness.port.calls;
      final replay = await harness.consolidation.latestValidatedVersion(
        ownerId: _owner,
        aiProfileId: _profile,
      );
      expect(replay!.version, 1);
      expect(harness.port.calls, callsBefore);
    });

    test('逐项校验：否定词/日期/人物/未决条件/来源/推断升级/内部推理/来源支持', () async {
      await harness.openGrant();
      await reconfigure(switchValue: _pilot);
      await _seedExperience(harness);
      await _writeFact(
        harness,
        id: 'neg-1',
        content: '明天不去面试。',
        sourceStableId: 'act-neg',
      );
      await _writeFact(
        harness,
        id: 'cond-1',
        content: '如果下雨就改到周四。',
        sourceStableId: 'act-cond',
      );

      Future<ConsolidationOutcome> run(ConsolidationDraft draft) async {
        harness.port.drafts.add(draft);
        return harness.consolidation.consolidate(
          ownerId: _owner,
          aiProfileId: _profile,
        );
      }

      ConsolidationClaim claim(
        String text, {
        required List<String> sources,
        List<String> subjects = const <String>['self'],
        MemoryEvidence evidence = MemoryEvidence.hostDecision,
      }) => ConsolidationClaim(
        text: text,
        sourceMemoryIds: sources,
        subjectKeys: subjects,
        evidence: evidence,
      );

      // 基线：两条合法声明通过。
      final ok = await run(
        ConsolidationDraft(
          summary: '明天不去面试；我昨天完成了读诗。',
          claims: <ConsolidationClaim>[
            claim('我昨天完成了读诗。', sources: <String>['poem-memory']),
            claim('明天不去面试。', sources: <String>['neg-1']),
          ],
        ),
      );
      expect(ok.status, ConsolidationOutcomeStatus.validated);

      final cases = <String, (ConsolidationDraft, String)>{
        'negation_lost': (
          ConsolidationDraft(
            summary: '明天去面试。',
            claims: <ConsolidationClaim>[
              claim('明天去面试。', sources: <String>['neg-1']),
            ],
          ),
          'negation_lost',
        ),
        'date_added': (
          ConsolidationDraft(
            summary: '后天不去面试。',
            claims: <ConsolidationClaim>[
              claim('后天不去面试。', sources: <String>['neg-1']),
            ],
          ),
          'date_added',
        ),
        'condition_lost': (
          ConsolidationDraft(
            summary: '周四见面。',
            claims: <ConsolidationClaim>[
              claim('周四见面。', sources: <String>['cond-1']),
            ],
          ),
          'condition_lost',
        ),
        'source_missing_or_invalid': (
          ConsolidationDraft(
            summary: '我昨天完成了读诗。',
            claims: <ConsolidationClaim>[
              claim('我昨天完成了读诗。', sources: <String>['no-such-memory']),
            ],
          ),
          'source_missing_or_invalid',
        ),
        'inference_upgrade': (
          ConsolidationDraft(
            summary: '我昨天完成了读诗。',
            claims: <ConsolidationClaim>[
              claim(
                '我昨天完成了读诗。',
                sources: <String>['poem-memory'],
                evidence: MemoryEvidence.ownerConfirmed,
              ),
            ],
          ),
          'inference_upgrade',
        ),
        'internal_reasoning': (
          ConsolidationDraft(
            summary: '我昨天完成了读诗。',
            claims: <ConsolidationClaim>[
              claim('我认为我昨天完成了读诗。', sources: <String>['poem-memory']),
            ],
          ),
          'internal_reasoning',
        ),
        'unsupported_claim': (
          ConsolidationDraft(
            summary: '我昨天完成了读诗。',
            claims: <ConsolidationClaim>[
              claim('我昨天完成了读诗。', sources: <String>['neg-1']),
            ],
          ),
          'unsupported_claim',
        ),
      };
      for (final entry in cases.entries) {
        final outcome = await run(entry.value.$1);
        expect(
          outcome.status,
          ConsolidationOutcomeStatus.rejectedValidation,
          reason: entry.key,
        );
        expect(outcome.reasons, contains(entry.value.$2), reason: entry.key);
      }
      final latest = await harness.consolidation.latestValidatedVersion(
        ownerId: _owner,
        aiProfileId: _profile,
      );
      expect(latest!.version, 1, reason: '所有失败尝试都保留仍合法的上一版');
    });

    test('并发新消息使旧整理结果作废；整理期间撤权不提交', () async {
      await harness.openGrant();
      await reconfigure(switchValue: _pilot);
      await _seedExperience(harness);
      harness.ownerVersion = 0;
      harness.port.drafts.add(_validDraft());
      harness.port.onCall = () async {
        harness.ownerVersion = 1;
      };
      final stale = await harness.consolidation.consolidate(
        ownerId: _owner,
        aiProfileId: _profile,
      );
      expect(stale.status, ConsolidationOutcomeStatus.discardedStaleInput);
      expect(stale.reasons, contains('owner_message_arrived'));
      expect(
        await harness.consolidation.latestValidatedVersion(
          ownerId: _owner,
          aiProfileId: _profile,
        ),
        isNull,
      );

      // 整理期间撤权：不提交，并作废已有版本。
      final grant = await harness.grantRevision();
      harness.port.drafts.add(_validDraft());
      harness.port.onCall = () async {
        await harness.revokeGrant(grant);
      };
      final revoked = await harness.consolidation.consolidate(
        ownerId: _owner,
        aiProfileId: _profile,
      );
      expect(
        revoked.status,
        ConsolidationOutcomeStatus.authorizationInvalidated,
      );
      expect(revoked.reasons, contains('grant_revoked_during_consolidation'));
      expect(
        await harness.consolidation.listVersions(
          ownerId: _owner,
          aiProfileId: _profile,
        ),
        isEmpty,
      );
    });

    test('撤回/删除来源使已校验整理版本失效', () async {
      await harness.openGrant();
      await reconfigure(switchValue: _pilot);
      await _seedExperience(harness);
      harness.port.drafts.add(_validDraft());
      final first = await harness.consolidation.consolidate(
        ownerId: _owner,
        aiProfileId: _profile,
      );
      expect(first.status, ConsolidationOutcomeStatus.validated);

      await harness.store.withdrawSource(
        ownerId: _owner,
        aiProfileId: _profile,
        domain: 'world',
        stableId: 'action:poem-1',
        reason: 'owner_recalled',
      );
      final versions = await harness.consolidation.listVersions(
        ownerId: _owner,
        aiProfileId: _profile,
      );
      expect(versions.single.status, 'invalidated');
      expect(
        await harness.consolidation.latestValidatedVersion(
          ownerId: _owner,
          aiProfileId: _profile,
        ),
        isNull,
      );
    });
  });

  group('容量与回退', () {
    test('满额停止自动归档、保护已确认项、清理过期候选腾位', () async {
      await harness.openGrant();
      await reconfigure(switchValue: _pilot);
      for (var i = 0; i < memoryMaxLongTerm; i++) {
        final result = await harness.writer.proposeCandidate(
          ownerId: _owner,
          aiProfileId: _profile,
          id: 'cand-$i',
          content: '待确认候选 $i：今天完成了一些安排。',
          kind: MemoryKind.fact,
          subjectKey: 'self',
          sceneKey: 'owner_private',
          sources: <MemorySourceInput>[
            MemorySourceInput(
              domain: 'life',
              stableId: 'act-$i',
              revision: 1,
              evidence: MemoryEvidence.hostDecision,
              occurredAt: clock.now().toUtc(),
            ),
          ],
        );
        expect(result.valueOrNull!.isWritten, isTrue, reason: 'cand-$i');
      }
      await harness.store.confirmMemory(
        ownerId: _owner,
        aiProfileId: _profile,
        memoryId: 'cand-0',
      );
      await harness.store.confirmMemory(
        ownerId: _owner,
        aiProfileId: _profile,
        memoryId: 'cand-1',
      );
      var capacity = await harness.store.capacity(
        ownerId: _owner,
        aiProfileId: _profile,
      );
      expect(capacity.full, isTrue);
      expect(capacity.confirmed, 2);

      final blocked = await harness.store.writeMemory(
        ownerId: _owner,
        aiProfileId: _profile,
        draft: _draft(
          id: 'auto-new',
          content: '新经历，已满额。',
          sourceStableId: 'act-new',
        ),
      );
      expect(blocked.valueOrNull!.status, MemoryWriteStatus.capacityFull);
      expect(
        (await harness.memories()).where(
          (m) => m.evidence == MemoryEvidence.ownerConfirmed,
        ),
        hasLength(2),
        reason: '已确认项永不被淘汰',
      );

      clock.advance(const Duration(days: 8));
      final cleaned = await harness.store.cleanupCandidates(
        ownerId: _owner,
        aiProfileId: _profile,
      );
      expect(cleaned, 48, reason: '48 条未确认候选过期清理；2 条已确认保留');
      capacity = await harness.store.capacity(
        ownerId: _owner,
        aiProfileId: _profile,
      );
      expect(capacity.full, isFalse);
      expect(capacity.confirmed, 2);
      expect(capacity.active, 2);
      final written = await harness.store.writeMemory(
        ownerId: _owner,
        aiProfileId: _profile,
        draft: _draft(
          id: 'auto-new',
          content: '新经历，腾位后归档。',
          sourceStableId: 'act-new',
        ),
      );
      expect(written.valueOrNull!.isWritten, isTrue);
    });

    test('重复候选清理只动 pending，不碰已确认/active', () async {
      await harness.openGrant();
      await reconfigure(switchValue: _pilot);
      for (final id in <String>['dup-1', 'dup-2']) {
        await harness.writer.proposeCandidate(
          ownerId: _owner,
          aiProfileId: _profile,
          id: id,
          content: '待确认：主人喜欢喝乌龙茶。',
          kind: MemoryKind.fact,
          subjectKey: 'owner',
          sceneKey: 'owner_private',
          sources: <MemorySourceInput>[
            MemorySourceInput(
              domain: 'owner_message',
              stableId: 'msg-$id',
              revision: 1,
              evidence: MemoryEvidence.hostDecision,
              occurredAt: clock.now().toUtc(),
            ),
          ],
        );
      }
      await _writeFact(
        harness,
        id: 'active-1',
        content: '待确认：主人喜欢喝乌龙茶。',
        sourceStableId: 'act-active',
      );
      final cleaned = await harness.store.cleanupCandidates(
        ownerId: _owner,
        aiProfileId: _profile,
      );
      expect(cleaned, 1);
      final rows = await harness.memories();
      expect(
        rows.where((m) => m.id == 'active-1').single.status,
        OrganismMemoryStatus.active,
      );
      expect(
        rows.where(
          (m) =>
              m.id.startsWith('dup-') &&
              m.status == OrganismMemoryStatus.pending,
        ),
        hasLength(1),
      );
    });

    test('跨天掉档只降可访问性；重放幂等零外部动作', () async {
      await harness.openGrant();
      final revision = await harness.grantRevision();
      await reconfigure(switchValue: _pilot);
      await _seedExperience(harness);
      final before = (await harness.memories()).single;
      expect(before.tierAt(clock.now()), OrganismMemoryTier.hot);
      clock.advance(const Duration(days: 10));
      final warm = (await harness.memories()).single;
      expect(warm.tierAt(clock.now()), OrganismMemoryTier.warm);
      expect(
        warm.accessibilityAt(clock.now()),
        before.salience - 1,
        reason: '掉档只降可访问性，不改事实/显著性',
      );
      expect(warm.content, before.content);
      expect(warm.salience, before.salience);
      clock.advance(const Duration(days: 30));
      expect(
        (await harness.memories()).single.tierAt(clock.now()),
        OrganismMemoryTier.cold,
      );

      // 重放：同一世界完成事实重复同步不新增事件/记忆，也不调用模型。
      await _worldEvent(
        harness,
        authEpoch: revision,
        stableId: 'action:poem-1',
        state: 'completed',
        revision: 5,
        evidence: 'host_receipt',
      );
      final first = await harness.writer.syncExperiences(
        ownerId: _owner,
        aiProfileId: _profile,
      );
      expect(first.valueOrNull!.archived, 1);
      final eventCount = (await harness.events()).length;
      final memoryCount = (await harness.memories()).length;
      final second = await harness.writer.syncExperiences(
        ownerId: _owner,
        aiProfileId: _profile,
      );
      expect(second.valueOrNull!.observedEvents, 0);
      expect(second.valueOrNull!.archived, 0);
      expect((await harness.events()).length, eventCount);
      expect((await harness.memories()).length, memoryCount);
      expect(await harness.events('memory'), isEmpty);

      // 时钟回拨（未来锚点）只按 hot 处理，不崩溃、不改事实。
      final futureAnchor = before.copyWith(
        lastDirectUseAt: clock.now().add(const Duration(days: 2)),
      );
      expect(futureAnchor.tierAt(clock.now()), OrganismMemoryTier.hot);
    });

    test('L0 独处：主人消息待处理立即让位；无新在场可空；有新活动才归档且幂等', () async {
      await harness.openGrant();
      final revision = await harness.grantRevision();
      await reconfigure(switchValue: _pilot);
      final yielded = await harness.writer.runL0(
        ownerId: _owner,
        aiProfileId: _profile,
        ownerMessagePending: true,
      );
      expect(yielded.valueOrNull!.yielded, isTrue);
      expect(yielded.valueOrNull!.archived, 0);
      expect(await harness.events(), isEmpty);
      expect(await harness.memories(), isEmpty);

      final empty = await harness.writer.runL0(
        ownerId: _owner,
        aiProfileId: _profile,
        ownerMessagePending: false,
      );
      expect(empty.valueOrNull!.isEmpty, isTrue);
      expect(await harness.memories(), isEmpty);

      await harness.store.events.recordEvent(
        ownerId: _owner,
        aiProfileId: _profile,
        sourceDomain: 'life',
        stableSourceId: 'activity-idle-1',
        sourceRevision: 1,
        kind: 'life.activity',
        occurredAt: clock.now().toUtc(),
        evidenceLevel: 'host_decision',
        audience: 'owner_private',
        authEpoch: revision,
        payload: <String, Object?>{'activity': '画画', 'mood': '平静', 'energy': 3},
      );
      final archived = await harness.writer.runL0(
        ownerId: _owner,
        aiProfileId: _profile,
        ownerMessagePending: false,
      );
      expect(archived.valueOrNull!.archived, 1);
      expect((await harness.memories()).single.content, contains('画画'));
      expect(
        (await harness.events(
          'experience',
        )).where((event) => event.kind == 'experience.observed'),
        hasLength(1),
      );
      final again = await harness.writer.runL0(
        ownerId: _owner,
        aiProfileId: _profile,
        ownerMessagePending: false,
      );
      expect(again.valueOrNull!.archived, 0);
      expect(again.valueOrNull!.duplicates, 1);
      expect(await harness.memories(), hasLength(1));
    });

    test('跨实例隔离；重启后从存储读取；开关回退不复活已删信息', () async {
      await harness.openGrant();
      await reconfigure(switchValue: _pilot);
      await _seedExperience(harness);
      await harness.retrieval.retrieve(
        ownerId: _owner,
        aiProfileId: _profile,
        query: '读诗',
        requestKey: 'restart-1',
      );
      final restarted = _MemoryHarness(db, clock, cipher, switchValue: _pilot);
      final afterRestart = await restarted.carriers();
      expect(afterRestart.longTerm.map((v) => v.id), contains('poem-memory'));
      final restartHit = await restarted.retrieval.retrieve(
        ownerId: _owner,
        aiProfileId: _profile,
        query: '读诗',
        requestKey: 'restart-2',
      );
      expect(restartHit.injected.single.memoryId, 'poem-memory');

      // 另一实例（其他 owner/AI）不共享长期记忆。
      final otherOpened = await OwnerAiDirectConsent(database: db, clock: clock)
          .open(
            ownerId: _otherOwner,
            aiProfileId: _otherProfile,
            expectedRevision: 0,
          );
      expect(otherOpened.isOk, isTrue, reason: '${otherOpened.failureOrNull}');
      final other = _MemoryHarness(
        db,
        clock,
        cipher,
        switchValue: 'pilot:$_otherOwner:$_otherProfile',
      );
      await _writeFactFor(
        other,
        ownerId: _otherOwner,
        aiProfileId: _otherProfile,
        id: 'other-memory',
        content: '小周喜欢喝美式。',
      );
      expect(
        (await harness.carriers()).longTerm.map((v) => v.id),
        isNot(contains('other-memory')),
      );
      final crossRetrieval = await harness.retrieval.retrieve(
        ownerId: _owner,
        aiProfileId: _profile,
        query: '小周美式',
        requestKey: 'cross-instance-1',
      );
      expect(crossRetrieval.injected, isEmpty);
      final otherHit = await other.retrieval.retrieve(
        ownerId: _otherOwner,
        aiProfileId: _otherProfile,
        query: '小周美式',
        requestKey: 'other-1',
      );
      expect(otherHit.injected.single.memoryId, 'other-memory');

      // 删除后开关回退再恢复：已删信息不复活。
      await harness.store.forgetMemory(
        ownerId: _owner,
        aiProfileId: _profile,
        memoryId: 'poem-memory',
        reason: 'owner_forget',
      );
      await reconfigure(switchValue: 'off');
      expect((await harness.carriers()).longTerm, isEmpty);
      await reconfigure(switchValue: _pilot);
      expect(
        (await harness.carriers()).longTerm.map((v) => v.id),
        isNot(contains('poem-memory')),
      );
      final afterRollback = await harness.retrieval.retrieve(
        ownerId: _owner,
        aiProfileId: _profile,
        query: '读诗',
        requestKey: 'rollback-1',
      );
      expect(afterRollback.injected, isEmpty);
    });
  });
}

Future<void> _writeFactFor(
  _MemoryHarness harness, {
  required String ownerId,
  required String aiProfileId,
  required String id,
  required String content,
}) async {
  final result = await harness.store.writeMemory(
    ownerId: ownerId,
    aiProfileId: aiProfileId,
    draft: MemoryDraft(
      id: id,
      kind: MemoryKind.fact,
      status: OrganismMemoryStatus.active,
      evidence: MemoryEvidence.hostDecision,
      lossability: MemoryLossability.durable,
      salience: 3,
      content: content,
      subjectKey: 'self',
      sceneKey: 'owner_private',
      origin: 'test',
      sources: <MemorySourceInput>[
        MemorySourceInput(
          domain: 'owner_message',
          stableId: 'msg-$id',
          revision: 1,
          evidence: MemoryEvidence.hostDecision,
          occurredAt: harness.clock.now().toUtc(),
        ),
      ],
    ),
  );
  expect(result.isOk, isTrue, reason: '${result.failureOrNull}');
  expect(
    result.value.isWritten,
    isTrue,
    reason: '${result.value.status} ${result.value.reason}',
  );
}
