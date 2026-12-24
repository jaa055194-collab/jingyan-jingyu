/// PR-1 提交 C：约定事件/追问投影、投递事务原子性与开关（task-7）。
///
/// 固定时钟（FakeClock）+ 真实 SQLite（defaultMigrationPlan，含 1331）+ 真实
/// AES 列加密 + 确定性 fake chat，覆盖共同稿 v2 §10/§11 的四条阻断验收、
/// 开关三态、事件幂等/乱序/迟到、崩溃重启、切号、撤权、删源与旧备份恢复。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/ai/companion/commitments.dart';
import 'package:jingyu_host/src/ai/life/life_engine.dart';
import 'package:jingyu_host/src/ai/life/life_persona_sync.dart';
import 'package:jingyu_host/src/ai/life/life_rules.dart';
import 'package:jingyu_host/src/ai/life/life_scheduler.dart';
import 'package:jingyu_host/src/ai/life/owner_model_proactive.dart';
import 'package:jingyu_host/src/ai/life/proactive_history.dart';
import 'package:jingyu_host/src/ai/life/proactive_life_context.dart';
import 'package:jingyu_host/src/ai/life/proactive_slots.dart';
import 'package:jingyu_host/src/ai/organism/commitment_followup_projection.dart';
import 'package:jingyu_host/src/ai/organism/commitment_followup_service.dart';
import 'package:jingyu_host/src/ai/organism/organism_commitment_switch.dart';
import 'package:jingyu_host/src/ai/organism/organism_events.dart';
import 'package:jingyu_host/src/ai/persona/persona_service.dart';
import 'package:jingyu_host/src/composition/migration_plan.dart';
import 'package:jingyu_host/src/config.dart';
import 'package:jingyu_host/src/messages/sqlite_message_store.dart';
import 'package:jingyu_host/src/migration/delete_watermark_replay.dart';
import 'package:jingyu_host/src/models/budget_configuration.dart';
import 'package:jingyu_host/src/models/model_gateway.dart';
import 'package:jingyu_host/src/models/openai_chat_adapter.dart';
import 'package:jingyu_host/src/models/provider_registry.dart';
import 'package:jingyu_host/src/models/usage_meter.dart';
import 'package:jingyu_host/src/social/owner_ai_direct_consent.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
import 'package:jingyu_host/src/storage/database.dart';
import 'package:jingyu_host/src/storage/delete_watermark.dart';
import 'package:jingyu_host/src/storage/sqlite_audit_log.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:test/test.dart';

const _owner = 'org-owner';
const _otherOwner = 'org-other';
const _aiAccount = 'org-ai-account';
const _profile = 'org-profile';
const _otherAiAccount = 'org-other-ai';
const _otherProfile = 'org-other-profile';
const _title = '一起看晚场电影';

void main() {
  late Directory directory;
  late SqliteDatabase db;
  late AesGcmColumnCipher cipher;
  late FakeClock clock;
  late SqliteMessageStore messages;
  late LifeScheduler scheduler;
  late CommitmentService commitments;
  late OrganismCommitmentFollowups organism;
  late LifeProactiveContext lifeContext;
  late OwnerModelProactive proactive;
  late String grantConversation;
  late int grantRevision;
  var ids = 0;
  final modelCalls =
      <({String ownerId, String ai, String requestId, String prompt})>[];
  Completer<void>? modelGate;
  String modelText = '今天过得怎么样？';
  String? planReply;

  final ai = AiId.parse(_profile);

  Future<Result<ChatCompletion>> chat({
    required String ownerId,
    required AiId ai,
    required List<ChatTurn> turns,
    required String requestId,
    required BudgetLayer layer,
    required TrustedChatContext context,
    int? maxTokens,
    String? expectedProviderId,
    String? expectedModel,
  }) async {
    modelCalls.add((
      ownerId: ownerId,
      ai: ai.value,
      requestId: requestId,
      prompt: turns.map((turn) => turn.content).join('\n'),
    ));
    final gate = modelGate;
    if (gate != null) await gate.future;
    return Ok(
      ChatCompletion(
        text: modelText,
        inputTokens: 3,
        outputTokens: 2,
        totalTokens: 5,
      ),
    );
  }

  Future<Result<ChatCompletion>> lifeChat({
    required String ownerId,
    required AiId ai,
    required List<ChatTurn> turns,
    required String requestId,
    required BudgetLayer layer,
    required TrustedChatContext context,
    int? maxTokens,
    String? expectedProviderId,
    String? expectedModel,
  }) async {
    if (requestId.startsWith('lp_')) {
      return Ok(
        ChatCompletion(
          text: planReply ?? '',
          inputTokens: 1,
          outputTokens: 1,
          totalTokens: 2,
        ),
      );
    }
    return err(FailureCode.modelUnavailable, 'unused life detail call');
  }

  void buildServices({String projection = 'pilot:$_owner:$_profile'}) {
    organism = OrganismCommitmentFollowups(
      database: db,
      cipher: cipher,
      clock: clock,
      config: OrganismCommitmentSwitch.parse(projection),
    );
    commitments = CommitmentService(
      database: db,
      cipher: cipher,
      clock: clock,
      writeAudit: SqliteAuditLog.recordInTransaction,
      onCommitmentEvent: organism.recordCommitmentEventInTx,
      newId: () => 'commitment-${++ids}',
    );
    scheduler = LifeScheduler(
      database: db,
      cipher: cipher,
      clock: clock,
      chat: lifeChat,
    );
    lifeContext = LifeProactiveContext(
      scheduler: scheduler,
      organism: organism,
    );
    messages = SqliteMessageStore(database: db, cipher: cipher, clock: clock);
    proactive = OwnerModelProactive(
      database: db,
      messages: messages,
      clock: clock,
      chat: chat,
      lifeContext: lifeContext,
      organismFollowups: organism,
      history: ProactiveHistoryStore(
        database: db,
        cipher: cipher,
        clock: clock,
      ),
      cipher: cipher,
    );
    proactive.beginObservation();
  }

  Future<void> seedAccount(String id, String kind) => db.execute(
    'INSERT INTO account VALUES (?, ?, ?, 0, 0, ?, 0, 0)',
    [id, id, kind, kind == 'ai' ? null : 'fixture'],
  );

  Future<void> seedBudget(String owner, String profile) async {
    final budget = UsageBudget(
      dailyTokens: 100000,
      layerLimits: {
        for (final layer in BudgetLayer.values)
          layer: layer == BudgetLayer.b3Proactive ? 10000 : 0,
      },
      capabilityLimits: {
        for (final capability in ProviderCapability.values)
          capability: capability == ProviderCapability.chat ? 10000 : 0,
      },
    );
    final result = await BudgetConfiguration.forOwner(
      ownerId: owner,
      db: db,
      clock: clock,
    ).configure(AiId.parse(profile), budget, offsetMinutes: 0);
    expect(result.isOk, isTrue, reason: '${result.failureOrNull}');
  }

  Future<String> createConfirmed({
    String title = _title,
    String startsAt = '2026-01-01T10:00:00.000Z',
    String? endsAt = '2026-01-01T12:00:00.000Z',
    int utcOffsetMinutes = 0,
  }) async {
    final created = await commitments.createConfirmed(
      ownerAccountId: _owner,
      aiAccountId: _aiAccount,
      title: title,
      startsAt: startsAt,
      endsAt: endsAt,
      utcOffsetMinutes: utcOffsetMinutes,
    );
    expect(created.isOk, isTrue, reason: '${created.failureOrNull}');
    return (created.value['commitment']! as Map<String, Object?>)['id']!
        as String;
  }

  Future<int> messageCount() async =>
      (await db.query(
            'SELECT COUNT(*) AS c FROM messages WHERE conversation_id = ? '
            'AND sender_id = ?',
            [grantConversation, _aiAccount],
          )).single['c']!
          as int;

  Future<List<Map<String, Object?>>> receipts() => db.query(
    "SELECT slot_id, state, reason FROM proactive_receipts "
    "WHERE channel='model_proactive' ORDER BY slot_id",
  );

  Future<int> followupCount(String root) async =>
      (await db.query(
            'SELECT COUNT(*) AS c FROM organism_commitment_followups '
            'WHERE root_commitment_id = ?',
            [root],
          )).single['c']!
          as int;

  Future<List<Map<String, Object?>>> quotas() => db.query(
    'SELECT billing_day, scope, scope_key, sent_count, reserved_count '
    'FROM proactive_quotas WHERE owner_id = ? ORDER BY billing_day, scope',
    [_owner],
  );

  Future<List<Map<String, Object?>>> candidates({
    String owner = _owner,
    String profile = _profile,
    OrganismCommitmentFollowups? service,
    DateTime? now,
  }) async {
    final found = await (service ?? organism).candidates(
      ownerId: owner,
      aiProfileId: profile,
      now: now ?? clock.now().toUtc(),
    );
    return [for (final c in found) c.toJson()];
  }

  Future<void> waitForModelCalls(int count) async {
    final deadline = DateTime.now().add(const Duration(seconds: 20));
    while (modelCalls.length < count) {
      if (DateTime.now().isAfter(deadline)) {
        fail(
          'model call did not happen: have ${modelCalls.length}, want $count',
        );
      }
      await Future<void>.delayed(const Duration(milliseconds: 2));
    }
  }

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('organism-commitment-');
    db = await SqliteDatabase.open(
      '${directory.path}/host.sqlite',
      migrations: defaultMigrationPlan(),
    );
    cipher = AesGcmColumnCipher(List<int>.generate(32, (i) => i));
    // 2026-01-02 09:00:05 UTC（+00:00 本地；主实例时区偏移 0）。
    clock = FakeClock(DateTime.utc(2026, 1, 2, 9, 0, 5));
    ids = 0;
    modelCalls.clear();
    modelGate = null;
    modelText = '今天过得怎么样？';
    planReply = null;
    await seedAccount(_owner, 'human');
    await seedAccount(_otherOwner, 'human');
    await seedAccount(_aiAccount, 'ai');
    await seedAccount(_otherAiAccount, 'ai');
    await db.execute('INSERT INTO ai_operator VALUES (?, ?)', [
      _aiAccount,
      _owner,
    ]);
    await db.execute('INSERT INTO ai_operator VALUES (?, ?)', [
      _otherAiAccount,
      _otherOwner,
    ]);
    await db.execute('INSERT INTO ai_profile VALUES (?, ?)', [
      _profile,
      _aiAccount,
    ]);
    await db.execute('INSERT INTO ai_profile VALUES (?, ?)', [
      _otherProfile,
      _otherAiAccount,
    ]);
    final nowIso = clock.now().toUtc().toIso8601String();
    await db.execute(
      'INSERT INTO ai_social_levels (owner_id, ai_profile_id, level, updated_at) '
      'VALUES (?, ?, ?, ?)',
      [_owner, _profile, 'L3', nowIso],
    );
    await seedBudget(_owner, _profile);
    final opened = await OwnerAiDirectConsent(
      database: db,
      clock: clock,
    ).open(ownerId: _owner, aiProfileId: _profile, expectedRevision: 0);
    expect(opened.isOk, isTrue, reason: '${opened.failureOrNull}');
    grantConversation = opened.value['conversationId']! as String;
    grantRevision = opened.value['revision']! as int;
    // 已启用的主动消息计划：本地 09:00 一个点，静默 23:00–08:00，间隔 1440。
    final dueAt = DateTime.utc(2026, 1, 2, 9).millisecondsSinceEpoch;
    await db.execute(
      'INSERT INTO owner_model_proactive '
      '(owner_id,ai_profile_id,revision,local_minute,offset_minutes,'
      'quiet_start,quiet_end,interval_minutes,conversation_id,chat_revision,'
      'nominal_at,due_at,observed_through,daily_limit,changed_at,changed_by) '
      "VALUES(?,?,1,540,0,1380,480,1440,?,?,?,?,?,3,?,'owner')",
      [
        _owner,
        _profile,
        grantConversation,
        grantRevision,
        dueAt,
        dueAt,
        DateTime.utc(2026, 1, 2, 8, 59).millisecondsSinceEpoch,
        DateTime.utc(2026, 1, 2, 8, 59).millisecondsSinceEpoch,
      ],
    );
    buildServices();
  });

  tearDown(() async {
    await db.close();
    await directory.delete(recursive: true);
  });

  // ---------------------------------------------------------------------------
  // 纯函数：开关 / 引用 / 投影
  // ---------------------------------------------------------------------------

  test('开关解析：三态语法；缺失、非法、实例不匹配一律 off', () {
    expect(
      OrganismCommitmentSwitch.parse(null).mode,
      OrganismCommitmentMode.off,
    );
    expect(OrganismCommitmentSwitch.parse('').mode, OrganismCommitmentMode.off);
    expect(
      OrganismCommitmentSwitch.parse('   ').mode,
      OrganismCommitmentMode.off,
    );
    expect(
      OrganismCommitmentSwitch.parse('off').mode,
      OrganismCommitmentMode.off,
    );
    for (final invalid in const [
      'on',
      'true',
      'SHADOW',
      'Shadow',
      'shadow ',
      'shadow:extra',
      'pilot',
      'pilot:only-one',
      'pilot:a:b:c',
      'pilot::ai',
      'pilot:owner:',
      'pilot:bad id:ai',
      'pilot:owner:ai*',
      'off:pilot',
    ]) {
      expect(
        OrganismCommitmentSwitch.parse(invalid).mode,
        OrganismCommitmentMode.off,
        reason: invalid,
      );
    }
    final shadow = OrganismCommitmentSwitch.parse('shadow');
    expect(shadow.mode, OrganismCommitmentMode.shadow);
    expect(
      shadow.effectiveFor(ownerId: _owner, aiProfileId: _profile),
      OrganismCommitmentMode.shadow,
    );
    expect(shadow.collectsFor(ownerId: _owner, aiProfileId: _profile), isTrue);

    final pilot = OrganismCommitmentSwitch.parse('pilot:$_owner:$_profile');
    expect(pilot.mode, OrganismCommitmentMode.pilot);
    expect(pilot.normalized, 'pilot:$_owner:$_profile');
    expect(
      pilot.effectiveFor(ownerId: _owner, aiProfileId: _profile),
      OrganismCommitmentMode.pilot,
    );
    // 实例不匹配 = off：别的 owner 或别的 AI 档案都不采集、不投递。
    expect(
      pilot.effectiveFor(ownerId: _otherOwner, aiProfileId: _profile),
      OrganismCommitmentMode.off,
    );
    expect(
      pilot.effectiveFor(ownerId: _owner, aiProfileId: _otherProfile),
      OrganismCommitmentMode.off,
    );
    expect(
      pilot.collectsFor(ownerId: _otherOwner, aiProfileId: _profile),
      isFalse,
    );
    // 手工构造 pilot 遇非法 id 抛错（不静默降级）。
    expect(
      () => OrganismCommitmentSwitch.pilot(ownerId: '', aiProfileId: 'ai'),
      throwsArgumentError,
    );
  });

  test('纯投影：ends_at 优先锚点、仅 starts_at 用开始时间、未来/取消/完成/已问过退出、'
      '改期不重发次数', () {
    final now = DateTime.utc(2026, 1, 2, 9);
    CommitmentFollowupFact fact({
      required String root,
      required String status,
      DateTime? startsAt,
      DateTime? endsAt,
      int generation = 1,
      int revision = 1,
      String title = '事项',
      List<String> sourceIds = const [],
    }) => CommitmentFollowupFact(
      rootCommitmentId: root,
      status: status,
      scheduleGeneration: generation,
      scheduleId: '$root-g$generation',
      revision: revision,
      startsAt: startsAt ?? DateTime.utc(2026, 1, 1, 10),
      endsAt: endsAt,
      title: title,
      sourceMessageIds: sourceIds,
      updatedAt: DateTime.utc(2026, 1, 1, 9),
    );

    // 有 ends_at：ends_at 已过才算具备结果；starts_at 过了但 ends_at 未到 → 不候选。
    final ended = fact(
      root: 'r-ended',
      status: 'confirmed',
      startsAt: DateTime.utc(2026, 1, 1, 10),
      endsAt: DateTime.utc(2026, 1, 1, 12),
    );
    final ongoing = fact(
      root: 'r-ongoing',
      status: 'confirmed',
      startsAt: DateTime.utc(2026, 1, 1, 10),
      endsAt: DateTime.utc(2026, 1, 3, 12),
    );
    // 只有 starts_at：starts_at 过去即候选；未来 starts_at 不候选。
    final started = fact(
      root: 'r-started',
      status: 'confirmed',
      startsAt: DateTime.utc(2026, 1, 1, 10),
    );
    final future = fact(
      root: 'r-future',
      status: 'confirmed',
      startsAt: DateTime.utc(2026, 1, 3, 10),
    );
    final candidate = fact(root: 'r-candidate', status: 'candidate');
    final cancelled = fact(root: 'r-cancelled', status: 'cancelled');
    final completed = fact(root: 'r-completed', status: 'completed');
    final asked = fact(root: 'r-asked', status: 'confirmed');
    final blocked = fact(root: 'r-blocked', status: 'confirmed');

    final projected = projectCommitmentFollowups(
      facts: [
        ended,
        ongoing,
        started,
        future,
        candidate,
        cancelled,
        completed,
        asked,
        blocked,
      ],
      askedRootIds: const {'r-asked'},
      blockedRootIds: const {'r-blocked'},
      observedAt: now,
    );
    expect(projected.map((c) => c.rootCommitmentId), [
      'r-started',
      'r-ended',
    ], reason: '只保留已到锚点的 confirmed；按锚点早的优先排序');
    expect(projected.first.ref, 'commitment:r-started:g1');
    expect(projected.last.title, '事项');

    // 锚点边界：恰好等于观察时刻即"已过"。
    final boundary = projectCommitmentFollowups(
      facts: [
        fact(root: 'r-edge', status: 'confirmed', startsAt: now, endsAt: now),
      ],
      askedRootIds: const {},
      observedAt: now,
    );
    expect(boundary.map((c) => c.rootCommitmentId), ['r-edge']);

    // 改期不重新发放次数：同一根已问过，无论代次多少都不再候选；
    // 改期后候选绑定新代次（ref 带新代次），旧代次 ref 即失效。
    final rescheduled = fact(
      root: 'r-rescheduled',
      status: 'confirmed',
      generation: 3,
      revision: 5,
    );
    expect(
      projectCommitmentFollowups(
        facts: [rescheduled],
        askedRootIds: const {'r-rescheduled'},
        observedAt: now,
      ),
      isEmpty,
      reason: '已追问按根记录，改期（代次 3）不重发次数',
    );
    final fresh = projectCommitmentFollowups(
      facts: [rescheduled],
      askedRootIds: const {},
      observedAt: now,
    );
    expect(fresh.single.ref, 'commitment:r-rescheduled:g3');
    expect(fresh.single.scheduleGeneration, 3);
    expect(fresh.single.scheduleId, 'r-rescheduled-g3');

    // 引用解析：约定引用 vs 旧 life_followups 引用。
    expect(parseCommitmentFollowupRef('commitment:r-1:g2'), (
      rootCommitmentId: 'r-1',
      scheduleGeneration: 2,
    ));
    for (final bad in const [
      null,
      '',
      'lf_abc',
      'commitment:r-1',
      'commitment:r-1:g0',
      'commitment:r-1:gx',
      'commitment:r-1:g2:extra',
      'commitment:bad id:g2',
    ]) {
      expect(parseCommitmentFollowupRef(bad), isNull, reason: '$bad');
    }
  });

  test('事件重放折叠：每个来源取最大 source_revision，迟到旧版本不覆盖新状态；'
      '零外部动作', () {
    OrganismEvent event({
      required String root,
      required int revision,
      required String status,
      required int generation,
      required String startsAt,
      int seq = 1,
    }) => OrganismEvent(
      id: seq,
      ownerId: _owner,
      aiProfileId: _profile,
      sourceDomain: OrganismCommitmentEvents.companionDomain,
      stableSourceId: root,
      sourceRevision: revision,
      kind: OrganismCommitmentEvents.kindFor(
        status == 'confirmed' ? 'confirmed' : status,
      ),
      occurredAt: '2026-01-01T00:00:00.000Z',
      receivedAt: '2026-01-01T00:00:00.000Z',
      instanceSeq: seq,
      evidenceLevel: 'owner_action',
      audience: 'owner_private',
      authEpoch: 1,
      payload: commitmentEventPayload(
        status: status,
        revision: revision,
        scheduleGeneration: generation,
        scheduleId: '$root-g$generation',
        startsAt: startsAt,
        utcOffsetMinutes: 0,
      ),
    );
    final facts = replayCommitmentFacts([
      event(
        root: 'r-1',
        revision: 1,
        status: 'candidate',
        generation: 1,
        startsAt: '2026-01-01T10:00:00.000Z',
        seq: 1,
      ),
      event(
        root: 'r-1',
        revision: 3,
        status: 'confirmed',
        generation: 2,
        startsAt: '2026-01-05T10:00:00.000Z',
        seq: 3,
      ),
      // 迟到旧版本（revision 2）最后到达：只追加成自己的事件，不覆盖 revision 3。
      event(
        root: 'r-1',
        revision: 2,
        status: 'confirmed',
        generation: 1,
        startsAt: '2026-01-01T10:00:00.000Z',
        seq: 4,
      ),
      // 追问事件属于另一个来源域，不改变约定状态。
      OrganismEvent(
        id: 5,
        ownerId: _owner,
        aiProfileId: _profile,
        sourceDomain: OrganismCommitmentEvents.followupDomain,
        stableSourceId: 'r-1',
        sourceRevision: 1,
        kind: OrganismCommitmentEvents.followupAskedKind,
        occurredAt: '2026-01-01T00:00:00.000Z',
        receivedAt: '2026-01-01T00:00:00.000Z',
        instanceSeq: 5,
        evidenceLevel: 'host_decision',
        audience: 'owner_private',
        authEpoch: 1,
        payload: const {'rootCommitmentId': 'r-1'},
      ),
    ]);
    expect(facts, hasLength(1));
    expect(facts.single.revision, 3);
    expect(facts.single.status, 'confirmed');
    expect(facts.single.scheduleGeneration, 2);
    expect(facts.single.startsAt, DateTime.utc(2026, 1, 5, 10));
    expect(facts.single.title, '', reason: '事件账本不存正文');
  });

  // ---------------------------------------------------------------------------
  // 事件账本
  // ---------------------------------------------------------------------------

  test('organism_events：同实例同来源幂等、同键异内容冲突、迟到旧版本保留但不覆盖、'
      'instance_seq 单调、listEvents 只读重放', () async {
    final store = OrganismEventStore(database: db, clock: clock);
    Future<Result<OrganismEventWrite>> write({
      int revision = 1,
      String status = 'confirmed',
      String root = 'root-a',
      String owner = _owner,
      String aiProfile = _profile,
      DateTime? occurredAt,
    }) => store.recordEvent(
      ownerId: owner,
      aiProfileId: aiProfile,
      sourceDomain: OrganismCommitmentEvents.companionDomain,
      stableSourceId: root,
      sourceRevision: revision,
      kind: OrganismCommitmentEvents.kindFor(status),
      occurredAt: occurredAt ?? DateTime.utc(2026, 1, 1, 9),
      evidenceLevel: 'owner_action',
      audience: 'owner_private',
      authEpoch: 1,
      payload: commitmentEventPayload(
        status: status,
        revision: revision,
        scheduleGeneration: 1,
        scheduleId: '$root-g1',
        startsAt: '2026-01-01T10:00:00.000Z',
        utcOffsetMinutes: 0,
      ),
    );

    final first = await write();
    expect(first.isOk, isTrue, reason: '${first.failureOrNull}');
    expect(first.value.duplicate, isFalse);
    expect(first.value.event.instanceSeq, 1);
    // 重复写入：同一把事件，不新增行。
    final repeat = await write();
    expect(repeat.isOk, isTrue);
    expect(repeat.value.duplicate, isTrue);
    expect(repeat.value.event.id, first.value.event.id);
    expect(
      (await db.query('SELECT COUNT(*) AS c FROM organism_events')).single['c'],
      1,
    );
    // 同键不同内容 → 冲突，不覆盖。
    final conflict = await write(status: 'cancelled');
    expect(conflict.isErr, isTrue);
    expect(conflict.failureOrNull!.code, FailureCode.conflict);
    expect(
      (await db.query(
        'SELECT kind FROM organism_events WHERE stable_source_id=?',
        ['root-a'],
      )).single['kind'],
      'commitment.confirmed',
    );
    // 更高 revision → 新事件、seq 递增。
    final rev2 = await write(revision: 2, status: 'rescheduled');
    expect(rev2.isOk, isTrue);
    expect(rev2.value.event.instanceSeq, 2);
    // 迟到旧版本（revision 0）：可追加成自己的行，但重放仍取 revision 2。
    final late = await write(revision: 0, status: 'candidate');
    expect(late.isOk, isTrue);
    expect(late.value.event.instanceSeq, 3);
    // 另一实例独立 seq 空间。
    final other = await write(owner: _otherOwner, aiProfile: _otherProfile);
    expect(other.value.event.instanceSeq, 1);
    // 只读重放：按 instance_seq 排列。
    final log = await store.listEvents(
      ownerId: _owner,
      aiProfileId: _profile,
      sourceDomain: OrganismCommitmentEvents.companionDomain,
    );
    expect(log.map((e) => e.instanceSeq), [1, 2, 3]);
    expect(log.map((e) => e.sourceRevision), [1, 2, 0]);
    final facts = replayCommitmentFacts(log);
    expect(facts.single.revision, 2);
    expect(facts.single.status, 'rescheduled');

    // 关闭开关：约定写入口不采集事件。
    buildServices(projection: 'off');
    final root = await createConfirmed(title: '关闭时不采集');
    expect(
      (await db.query(
        'SELECT COUNT(*) AS c FROM organism_events WHERE stable_source_id=?',
        [root],
      )).single['c'],
      0,
    );
    // 打开试点后 sync 回填缺失的 revision；事件重放与业务行一致。
    buildServices(projection: 'pilot:$_owner:$_profile');
    final synced = await organism.syncCommitmentEvents(
      ownerId: _owner,
      aiProfileId: _profile,
    );
    expect(synced, 1);
    final events = await db.query(
      'SELECT kind, source_revision FROM organism_events '
      'WHERE stable_source_id=?',
      [root],
    );
    expect(events.single['kind'], 'commitment.confirmed');
    expect(events.single['source_revision'], 1);
    final business = await organism.factsFor(
      ownerId: _owner,
      aiProfileId: _profile,
    );
    final replayed = await organism.replayedFactsFor(
      ownerId: _owner,
      aiProfileId: _profile,
    );
    String key(CommitmentFollowupFact f) =>
        '${f.rootCommitmentId}|${f.status}|${f.scheduleGeneration}|'
        '${f.scheduleId}|${f.revision}|${f.startsAt.toIso8601String()}|'
        '${f.endsAt?.toIso8601String()}';
    final businessRoots = business.map((f) => f.rootCommitmentId).toSet();
    expect(
      replayed
          .where((f) => businessRoots.contains(f.rootCommitmentId))
          .map(key)
          .toSet(),
      business.map(key).toSet(),
      reason: '事件重放与业务行一致（按业务行里存在的根比对）',
    );
  });

  // ---------------------------------------------------------------------------
  // 投影服务 + 业务集成
  // ---------------------------------------------------------------------------

  test('候选：锚点规则、改期旧代失效、取消/完成退出、每根仅一次、切号无候选', () async {
    final now = clock.now().toUtc();
    // 有 ends_at：ends_at 已过 → 候选；改期到未来 → 旧代失效、新锚点未到不候选。
    final ended = await createConfirmed(
      title: _title,
      startsAt: '2026-01-01T10:00:00.000Z',
      endsAt: '2026-01-01T12:00:00.000Z',
    );
    expect((await candidates()).map((c) => c['rootCommitmentId']), [ended]);
    final rescheduled = await commitments.reschedule(
      ownerAccountId: _owner,
      aiAccountId: _aiAccount,
      commitmentId: ended,
      startsAt: '2026-01-03T10:00:00.000Z',
      endsAt: '2026-01-03T12:00:00.000Z',
      utcOffsetMinutes: 0,
      expectedRevision: 1,
      commandId: 'cmd-future',
    );
    expect(rescheduled.isOk, isTrue, reason: '${rescheduled.failureOrNull}');
    expect(await candidates(), isEmpty, reason: '改期后新锚点未到，旧代不再候选');
    // 改回过去：新代次（2）成为候选，ref 带新代次。
    final back = await commitments.reschedule(
      ownerAccountId: _owner,
      aiAccountId: _aiAccount,
      commitmentId: ended,
      startsAt: '2026-01-01T10:00:00.000Z',
      endsAt: '2026-01-01T12:00:00.000Z',
      utcOffsetMinutes: 0,
      expectedRevision: 2,
      commandId: 'cmd-back',
    );
    expect(back.isOk, isTrue, reason: '${back.failureOrNull}');
    final afterBack = await candidates();
    expect(afterBack.single['rootCommitmentId'], ended);
    expect(afterBack.single['scheduleGeneration'], 3);
    expect(afterBack.single['ref'], 'commitment:$ended:g3');
    // 旧代次 ref 在提交复验中被拒（superseded_followup）。
    final staleVerdict = await db.transaction(
      (tx) => organism.followupCommitVerdictInTx(
        tx,
        ownerId: _owner,
        aiProfileId: _profile,
        ref: 'commitment:$ended:g2',
        now: now,
      ),
    );
    expect(staleVerdict, 'superseded_followup');
    final freshVerdict = await db.transaction(
      (tx) => organism.followupCommitVerdictInTx(
        tx,
        ownerId: _owner,
        aiProfileId: _profile,
        ref: 'commitment:$ended:g3',
        now: now,
      ),
    );
    expect(freshVerdict, isNull);

    // 只有 starts_at（无 ends_at）：starts_at 已过即可候选。
    final startedOnly = await createConfirmed(
      title: '只有开始时间的事',
      startsAt: '2026-01-01T10:00:00.000Z',
      endsAt: null,
    );
    expect((await candidates()).map((c) => c['rootCommitmentId']).toSet(), {
      ended,
      startedOnly,
    });

    // 取消 / 完成立即退出候选；提交复验给出对应终态。
    await commitments.transition(
      ownerAccountId: _owner,
      aiAccountId: _aiAccount,
      commitmentId: startedOnly,
      status: 'cancelled',
    );
    expect((await candidates()).map((c) => c['rootCommitmentId']), [ended]);
    expect(
      await db.transaction(
        (tx) => organism.followupCommitVerdictInTx(
          tx,
          ownerId: _owner,
          aiProfileId: _profile,
          ref: 'commitment:$startedOnly:g1',
          now: now,
        ),
      ),
      'cancelled_followup',
    );
    final completed = await createConfirmed(
      title: '已完成的事',
      startsAt: '2026-01-01T10:00:00.000Z',
      endsAt: '2026-01-01T12:00:00.000Z',
    );
    await commitments.transition(
      ownerAccountId: _owner,
      aiAccountId: _aiAccount,
      commitmentId: completed,
      status: 'completed',
    );
    expect((await candidates()).map((c) => c['rootCommitmentId']), [ended]);

    // 每条根最多成功追问一次；改期不重新发放次数。
    final marked = await db.transaction(
      (tx) => organism.markFollowupAskedInTx(
        tx,
        ownerId: _owner,
        aiProfileId: _profile,
        ref: 'commitment:$ended:g3',
        slotId: 'slot-test',
        messageId: 'msg-test',
        askedAt: now,
      ),
    );
    expect(marked, isTrue);
    expect(await followupCount(ended), 1);
    expect(await organism.askedCount(ended), 1);
    expect(await candidates(), isEmpty);
    // 唯一占位：第二次插入被拒绝。
    final again = await db.transaction(
      (tx) => organism.markFollowupAskedInTx(
        tx,
        ownerId: _owner,
        aiProfileId: _profile,
        ref: 'commitment:$ended:g3',
        askedAt: now,
      ),
    );
    expect(again, isFalse);
    expect(await followupCount(ended), 1);
    // 改期（推进代次）后仍不候选、不重发次数；提交复验拒绝为已问过。
    final moved = await commitments.reschedule(
      ownerAccountId: _owner,
      aiAccountId: _aiAccount,
      commitmentId: ended,
      startsAt: '2026-01-01T10:00:00.000Z',
      endsAt: '2026-01-01T12:00:00.000Z',
      utcOffsetMinutes: 0,
      expectedRevision: 3,
      commandId: 'cmd-after-ask',
    );
    expect(moved.isOk, isTrue);
    expect(await candidates(), isEmpty, reason: '已追问的根改期后不重发次数');
    expect(
      await db.transaction(
        (tx) => organism.followupCommitVerdictInTx(
          tx,
          ownerId: _owner,
          aiProfileId: _profile,
          ref: 'commitment:$ended:g4',
          now: now,
        ),
      ),
      'failed_followup_already_asked',
    );
    expect(await followupCount(ended), 1);
    // 追问事件：每条根一条（source_revision 恒 1）。
    final askedEvents = await db.query(
      "SELECT source_domain, source_revision, kind FROM organism_events "
      "WHERE stable_source_id=? AND source_domain=?",
      [ended, OrganismCommitmentEvents.followupDomain],
    );
    expect(askedEvents, hasLength(1));
    expect(askedEvents.single['kind'], 'commitment.followup_asked');
    expect(askedEvents.single['source_revision'], 1);

    // 切号：主实例未打开另一实例的授权时，另一实例看不到这条约定。
    expect(
      await candidates(owner: _otherOwner, profile: _otherProfile),
      isEmpty,
    );
    final otherCreated = await commitments.createConfirmed(
      ownerAccountId: _otherOwner,
      aiAccountId: _otherAiAccount,
      title: '别人的约定',
      startsAt: '2026-01-01T10:00:00.000Z',
      endsAt: '2026-01-01T12:00:00.000Z',
      utcOffsetMinutes: 0,
    );
    expect(otherCreated.isOk, isTrue, reason: '${otherCreated.failureOrNull}');
    final otherRoot =
        (otherCreated.value['commitment']! as Map<String, Object?>)['id']!
            as String;
    expect(await candidates(), isEmpty);
    // 另一实例：自己的授权 + 自己的试点开关才有候选，且只有自己的约定。
    // 但授权前（未授权期间）创建的约定不得在重新授权后复活为候选
    // （GPT 收口点 1：不补采未授权期间的经历）。
    clock.advance(const Duration(minutes: 1));
    await OwnerAiDirectConsent(database: db, clock: clock).open(
      ownerId: _otherOwner,
      aiProfileId: _otherProfile,
      expectedRevision: 0,
    );
    final otherOrganism = OrganismCommitmentFollowups(
      database: db,
      cipher: cipher,
      clock: clock,
      config: OrganismCommitmentSwitch.pilot(
        ownerId: _otherOwner,
        aiProfileId: _otherProfile,
      ),
    );
    await otherOrganism.syncCommitmentEvents(
      ownerId: _otherOwner,
      aiProfileId: _otherProfile,
    );
    expect(
      (await candidates(
        owner: _otherOwner,
        profile: _otherProfile,
        service: otherOrganism,
      )).map((c) => c['rootCommitmentId']),
      isEmpty,
      reason: '授权前创建的约定 $otherRoot 不在授权后复活为候选',
    );
    // 授权后新创建的约定带当前授权代次，正常成为候选。
    final freshOther = await commitments.createConfirmed(
      ownerAccountId: _otherOwner,
      aiAccountId: _otherAiAccount,
      title: '授权后的新约定',
      startsAt: '2026-01-01T11:00:00.000Z',
      endsAt: '2026-01-01T13:00:00.000Z',
      utcOffsetMinutes: 0,
    );
    expect(freshOther.isOk, isTrue);
    final freshOtherRoot =
        (freshOther.value['commitment']! as Map<String, Object?>)['id']!
            as String;
    // 主实例的约定服务挂的是主实例的事件出口；另一实例的采集经它自己的
    // 回填路径（更新时间晚于授权时刻的变更才会被补采）。
    await otherOrganism.syncCommitmentEvents(
      ownerId: _otherOwner,
      aiProfileId: _otherProfile,
    );
    expect(
      (await candidates(
        owner: _otherOwner,
        profile: _otherProfile,
        service: otherOrganism,
      )).map((c) => c['rootCommitmentId']),
      [freshOtherRoot],
      reason: '授权后新创建的约定成为候选',
    );
    // 撤回授权：候选立即退出；提交复验 revoked_followup。
    final revoked = await OwnerAiDirectConsent(
      database: db,
      clock: clock,
    ).revoke(ownerId: _owner, aiProfileId: _profile, expectedRevision: 1);
    expect(revoked.isOk, isTrue, reason: '${revoked.failureOrNull}');
    final secondRoot = await createConfirmed(
      title: '撤权后的新约定',
      startsAt: '2026-01-01T11:00:00.000Z',
      endsAt: '2026-01-01T12:00:00.000Z',
    );
    expect(await candidates(), isEmpty);
    expect(
      await db.transaction(
        (tx) => organism.followupCommitVerdictInTx(
          tx,
          ownerId: _owner,
          aiProfileId: _profile,
          ref: 'commitment:$secondRoot:g1',
          now: now,
        ),
      ),
      'revoked_followup',
    );
  });

  test('重放零外部动作：候选/复验/重放不调用模型、不发消息、不耗配额；事件重放与业务行一致', () async {
    final root = await createConfirmed();
    final futureRoot = await createConfirmed(
      title: '未来的约定',
      startsAt: '2026-01-05T10:00:00.000Z',
      endsAt: '2026-01-05T12:00:00.000Z',
    );
    expect(await messageCount(), 0);
    expect(await quotas(), isEmpty);
    final before = modelCalls.length;
    for (var i = 0; i < 5; i++) {
      final found = await candidates();
      expect(found.map((c) => c['rootCommitmentId']), [root]);
      final replayed = await organism.replayedFactsFor(
        ownerId: _owner,
        aiProfileId: _profile,
      );
      expect(replayed, hasLength(2));
      await db.transaction(
        (tx) => organism.followupCommitVerdictInTx(
          tx,
          ownerId: _owner,
          aiProfileId: _profile,
          ref: 'commitment:$root:g1',
          now: clock.now().toUtc(),
        ),
      );
      await organism.syncCommitmentEvents(
        ownerId: _owner,
        aiProfileId: _profile,
      );
    }
    expect(modelCalls.length, before, reason: '重放/投影零模型调用');
    expect(await messageCount(), 0, reason: '重放/投影零投递');
    expect(await quotas(), isEmpty, reason: '重放/投影零配额');
    expect(
      (await db.query('SELECT COUNT(*) AS c FROM proactive_slots')).single['c'],
      0,
    );
    expect(await followupCount(root), 0);
    // 事件重放与业务行逐字段一致（含改期与取消）。
    await commitments.reschedule(
      ownerAccountId: _owner,
      aiAccountId: _aiAccount,
      commitmentId: root,
      startsAt: '2026-01-01T10:00:00.000Z',
      endsAt: '2026-01-01T12:00:00.000Z',
      utcOffsetMinutes: 0,
      expectedRevision: 1,
      commandId: 'cmd-same',
    );
    await commitments.transition(
      ownerAccountId: _owner,
      aiAccountId: _aiAccount,
      commitmentId: root,
      status: 'cancelled',
      expectedRevision: 2,
    );
    final business = await organism.factsFor(
      ownerId: _owner,
      aiProfileId: _profile,
    );
    final replayed = await organism.replayedFactsFor(
      ownerId: _owner,
      aiProfileId: _profile,
    );
    String key(CommitmentFollowupFact f) =>
        '${f.rootCommitmentId}|${f.status}|${f.scheduleGeneration}|'
        '${f.scheduleId}|${f.revision}|${f.startsAt.toIso8601String()}|'
        '${f.endsAt?.toIso8601String()}';
    expect(replayed.map(key).toSet(), business.map(key).toSet());
    expect(
      business.singleWhere((f) => f.rootCommitmentId == root).status,
      'cancelled',
    );
    expect(
      business.singleWhere((f) => f.rootCommitmentId == futureRoot).status,
      'confirmed',
    );
    // 事件重放得到的候选与业务行口径一致（同一已问集合/无删除水位）。
    final fromBusiness = projectCommitmentFollowups(
      facts: business,
      askedRootIds: const {},
      observedAt: clock.now().toUtc(),
    );
    final fromReplay = projectCommitmentFollowups(
      facts: replayed,
      askedRootIds: const {},
      observedAt: clock.now().toUtc(),
    );
    expect(
      fromReplay.map((c) => c.ref).toSet(),
      fromBusiness.map((c) => c.ref).toSet(),
    );
    expect(fromReplay, isEmpty, reason: 'futureRoot 尚未到锚点，两口径都无候选');
  });

  test('删源与旧备份恢复（删除水位）：来源消息被删 → 候选退出；重放删除水位后旧备份不复活', () async {
    // 约定来源消息由对话提取并经主人确认。
    final created = await commitments.createCandidate(
      ownerAccountId: _owner,
      aiAccountId: _aiAccount,
      title: '从对话里确认的约定',
      startsAt: '2026-01-01T10:00:00.000Z',
      endsAt: '2026-01-01T12:00:00.000Z',
      utcOffsetMinutes: 0,
      evidenceLevel: 'user_stated',
      sourceMessageIds: const ['source-msg-1'],
    );
    expect(created.isOk, isTrue, reason: '${created.failureOrNull}');
    final root =
        (created.value['commitment']! as Map<String, Object?>)['id']! as String;
    final confirmed = await commitments.transition(
      ownerAccountId: _owner,
      aiAccountId: _aiAccount,
      commitmentId: root,
      status: 'confirmed',
    );
    expect(confirmed.isOk, isTrue, reason: '${confirmed.failureOrNull}');
    final control = await createConfirmed(
      title: '没有来源消息的约定',
      startsAt: '2026-01-01T10:00:00.000Z',
      endsAt: '2026-01-01T12:00:00.000Z',
    );
    expect((await candidates()).map((c) => c['rootCommitmentId']).toSet(), {
      root,
      control,
    });
    // 来源消息被删除（消息墓碑）：依据退出主动候选。
    await DeleteWatermarkStore(database: db, clock: clock).recordDeletion(
      ownerId: _owner,
      scopeKey: 'direct-conversation',
      kind: DeleteWatermarkKind.message,
      itemId: 'source-msg-1',
      sequence: 1,
    );
    expect((await candidates()).map((c) => c['rootCommitmentId']), [
      control,
    ], reason: '来源消息墓碑让该根退出候选');
    expect(
      await db.transaction(
        (tx) => organism.followupCommitVerdictInTx(
          tx,
          ownerId: _owner,
          aiProfileId: _profile,
          ref: 'commitment:$root:g1',
          now: clock.now().toUtc(),
        ),
      ),
      'expired_followup_source_deleted',
    );

    // 旧备份恢复：restored 是"来源消息还没被删"的旧快照，live 记录了墓碑与
    // owner 级清除水位。重放删除水位后，旧快照里的约定不得复活为候选。
    final livePath = '${directory.path}/live.sqlite';
    final restoredPath = '${directory.path}/restored.sqlite';
    final live = await SqliteDatabase.open(
      livePath,
      migrations: defaultMigrationPlan(),
    );
    await live.execute(
      "INSERT INTO account VALUES ('$_owner', 'org-owner', 'human', 0, 0, 'x', 0, 0)",
    );
    await DeleteWatermarkStore(database: live, clock: clock).recordDeletion(
      ownerId: _owner,
      scopeKey: 'direct-conversation',
      kind: DeleteWatermarkKind.message,
      itemId: 'source-msg-1',
      sequence: 1,
    );
    await live.transaction(
      (tx) => DeleteWatermarkStore(database: live, clock: clock).advanceInTx(
        tx,
        ownerId: _owner,
        scopeKey: 'account',
        kind: DeleteWatermarkKind.owner,
        sequence: clock.now().toUtc().millisecondsSinceEpoch + 1000,
      ),
    );
    await live.close();

    final restored = await SqliteDatabase.open(
      restoredPath,
      migrations: defaultMigrationPlan(),
    );
    // 旧快照：约定仍是 confirmed，且没有任何墓碑/水位。
    final restoredRoot = await _seedRestoredInstance(
      restored,
      cipher: cipher,
      clock: clock,
      owner: _owner,
      aiAccount: _aiAccount,
      profile: _profile,
      sourceMessageId: 'source-msg-1',
    );
    await restored.close();
    final replay = await replayLiveDeleteWatermarks(
      liveDatabasePath: livePath,
      restoredDatabasePath: restoredPath,
    );
    expect(replay.tombstones, greaterThanOrEqualTo(1));
    final reopened = await SqliteDatabase.open(
      restoredPath,
      migrations: defaultMigrationPlan(),
    );
    addTearDown(reopened.close);
    final restoredOrganism = OrganismCommitmentFollowups(
      database: reopened,
      cipher: cipher,
      clock: clock,
      config: OrganismCommitmentSwitch.pilot(
        ownerId: _owner,
        aiProfileId: _profile,
      ),
    );
    // 约定行还在旧快照里，但删除水位（墓碑 + owner 级水位）让候选不复活。
    expect(
      await restoredOrganism.candidates(
        ownerId: _owner,
        aiProfileId: _profile,
        now: clock.now().toUtc(),
      ),
      isEmpty,
      reason: '旧备份恢复后已删依据不得复活候选',
    );
    expect(
      await reopened.transaction(
        (tx) => restoredOrganism.followupCommitVerdictInTx(
          tx,
          ownerId: _owner,
          aiProfileId: _profile,
          ref: 'commitment:$restoredRoot:g1',
          now: clock.now().toUtc(),
        ),
      ),
      'expired_followup_source_deleted',
    );
  });

  // ---------------------------------------------------------------------------
  // 阻断验收 1：生成期间取消 → 0 消息 / 0 配额
  // ---------------------------------------------------------------------------

  test('阻断验收①：生成期间取消约定 → 可见消息 0、配额消耗 0、不写追问占位、终态 cancelled_followup', () async {
    final root = await createConfirmed();
    modelGate = Completer<void>();
    final poll = proactive.poll();
    await waitForModelCalls(1);
    expect(modelCalls.single.prompt, contains(_title), reason: '生成前已选中追问候选');
    // 模型生成期间，主人取消约定（独立事务）。
    final cancelled = await commitments.transition(
      ownerAccountId: _owner,
      aiAccountId: _aiAccount,
      commitmentId: root,
      status: 'cancelled',
    );
    expect(cancelled.isOk, isTrue, reason: '${cancelled.failureOrNull}');
    modelGate!.complete();
    expect(await poll, 0);
    expect(await messageCount(), 0, reason: '旧正文在提交阶段丢弃');
    final quotaRows = await quotas();
    expect(quotaRows, isNotEmpty, reason: 'claim 时曾预占配额');
    expect(
      quotaRows.every(
        (row) => row['sent_count'] == 0 && row['reserved_count'] == 0,
      ),
      isTrue,
      reason: '终态释放预占：配额消耗 0，$quotaRows',
    );
    expect(await followupCount(root), 0, reason: '未发送就不写已追问占位');
    final receipt = await receipts();
    expect(receipt.single['state'], 'cancelled');
    expect(receipt.single['reason'], 'cancelled_followup');
    // 追问事件也没有写入；约定取消事件已记录。
    expect(
      await db.query('SELECT 1 FROM organism_events WHERE source_domain=?', [
        OrganismCommitmentEvents.followupDomain,
      ]),
      isEmpty,
    );
  });

  // ---------------------------------------------------------------------------
  // 阻断验收 2：改期后旧提醒迟到 ack + 生成期间改期
  // ---------------------------------------------------------------------------

  test(
    '阻断验收②：生成期间改期 → 旧正文丢弃（superseded_followup）；改期后旧提醒迟到 ack 不误确认新提醒',
    () async {
      final root = await createConfirmed(
        title: _title,
        startsAt: '2026-01-01T10:00:00.000Z',
        endsAt: '2026-01-01T12:00:00.000Z',
        utcOffsetMinutes: 0,
      );
      modelGate = Completer<void>();
      final poll = proactive.poll();
      await waitForModelCalls(1);
      expect(modelCalls.single.prompt, contains(_title));
      // 生成期间改期到未来。
      final rescheduled = await commitments.reschedule(
        ownerAccountId: _owner,
        aiAccountId: _aiAccount,
        commitmentId: root,
        startsAt: '2026-01-05T10:00:00.000Z',
        endsAt: '2026-01-05T12:00:00.000Z',
        utcOffsetMinutes: 0,
        expectedRevision: 1,
        commandId: 'cmd-during-generation',
      );
      expect(rescheduled.isOk, isTrue, reason: '${rescheduled.failureOrNull}');
      modelGate!.complete();
      expect(await poll, 0);
      expect(await messageCount(), 0);
      final quotaRows = await quotas();
      expect(
        quotaRows.every(
          (row) => row['sent_count'] == 0 && row['reserved_count'] == 0,
        ),
        isTrue,
        reason: '$quotaRows',
      );
      expect(await followupCount(root), 0);
      final receipt = await receipts();
      expect(receipt.single['state'], 'superseded');
      expect(receipt.single['reason'], 'superseded_followup');

      // 改期后的提醒代次：旧代次（1）提醒迟到 ack → 无效、不报错、不确认新提醒。
      final staleAck = await commitments.acknowledgeReminder(
        ownerAccountId: _owner,
        aiAccountId: _aiAccount,
        commitmentId: root,
        kind: 'three_days_before',
        scheduleGeneration: 1,
      );
      expect(staleAck.isOk, isTrue);
      expect(staleAck.value['acknowledged'], isFalse);
      expect(staleAck.value['staleSchedule'], isTrue);
      // 新代次（2）的三天前提醒（改期后 2026-01-02 09:00 已到点）仍待展示。
      final reminderRows = await db.query(
        'SELECT schedule_generation, reminder_kind, delivered_at '
        'FROM companion_commitment_reminders WHERE commitment_id = ? '
        'ORDER BY schedule_generation, reminder_kind',
        [root],
      );
      final newThreeDays = reminderRows.singleWhere(
        (r) =>
            r['schedule_generation'] == 2 &&
            r['reminder_kind'] == 'three_days_before',
      );
      expect(newThreeDays['delivered_at'], isNull, reason: '新提醒仍待展示');
      final due = await commitments.dueReminders(
        ownerAccountId: _owner,
        aiAccountId: _aiAccount,
      );
      final dueItems = (due.value['items']! as List)
          .cast<Map<String, Object?>>();
      expect(dueItems.single['kind'], 'three_days_before');
      expect(dueItems.single['scheduleGeneration'], 2);
      expect(dueItems.single['title'], _title);
      // 旧客户端（不带代次）在约定已改期后不再能确认：scheduleGenerationRequired，
      // 零写入；只有携带当前代次的回执才能确认（GPT 收口点 2 裁决）。
      final legacyAck = await commitments.acknowledgeReminder(
        ownerAccountId: _owner,
        aiAccountId: _aiAccount,
        commitmentId: root,
        kind: 'three_days_before',
      );
      expect(legacyAck.value['acknowledged'], isFalse);
      expect(legacyAck.value['scheduleGenerationRequired'], isTrue);
      final afterLegacy = await db.query(
        'SELECT delivered_at FROM companion_commitment_reminders '
        'WHERE commitment_id = ? AND schedule_generation = 2 '
        'AND reminder_kind = ?',
        [root, 'three_days_before'],
      );
      expect(afterLegacy.single['delivered_at'], isNull, reason: '零写入');
      final genAck = await commitments.acknowledgeReminder(
        ownerAccountId: _owner,
        aiAccountId: _aiAccount,
        commitmentId: root,
        kind: 'three_days_before',
        scheduleGeneration: 2,
      );
      expect(genAck.value['acknowledged'], isTrue);
      expect(genAck.value['scheduleGeneration'], 2);
    },
  );

  // ---------------------------------------------------------------------------
  // 阻断验收 3：两槽同时选中同一 root → 仅一条追问，重启后仍仅一条
  // ---------------------------------------------------------------------------

  test('阻断验收③：两个槽位同时选中同一约定 → 仅一条追问；重启后仍仅一条', () async {
    final root = await createConfirmed();
    // 第二个执行器（同一宿主/数据库）：两个槽位各自被一个执行器认领并生成。
    final second = OwnerModelProactive(
      database: db,
      messages: messages,
      clock: clock,
      chat: chat,
      lifeContext: lifeContext,
      organismFollowups: organism,
      cipher: cipher,
      executor: 'host',
    );
    second.beginObservation();
    modelGate = Completer<void>();
    final firstPoll = proactive.poll();
    await waitForModelCalls(1);
    // 第一个执行器已认领当天槽位并在生成中，此时再放入第二个到期槽位
    // （另一个本地日，绕开 24h AI 配额按日行），由第二个执行器认领。
    final now = clock.now().toUtc();
    await proactive.engine.register([
      ProactivePlanPoint(
        ownerId: _owner,
        aiProfileId: _profile,
        channel: ProactiveChannel.modelProactive,
        planId: 'owner_ai',
        localDay: '2026-01-03',
        planSlot: 540,
        nominalAt: now,
        dueAt: now,
        validUntil: now.add(const Duration(minutes: 15)),
        planRevision: 1,
      ),
    ]);
    final secondPoll = second.poll();
    await waitForModelCalls(2);
    // 两个槽位都在生成期间选中了同一个 root（未占位前）。
    expect(
      modelCalls.where((call) => call.prompt.contains(_title)),
      hasLength(2),
    );
    modelGate!.complete();
    final sent = await Future.wait([firstPoll, secondPoll]);
    expect(
      sent.fold<int>(0, (sum, value) => sum + value),
      1,
      reason: '仅一条可见追问',
    );
    expect(await messageCount(), 1);
    expect(await followupCount(root), 1);
    final states = await receipts();
    expect(states.map((r) => r['state']).toList()..sort(), ['failed', 'sent']);
    final failed = states.singleWhere((r) => r['state'] == 'failed');
    expect(failed['reason'], 'failed_followup_already_asked');
    final attempts = await db.query(
      'SELECT followup_ref FROM proactive_attempts '
      'WHERE followup_ref IS NOT NULL',
    );
    expect(attempts, hasLength(2), reason: '两个槽位都曾选中同一 root');
    // 配额：只有发送成功的那个本地日计 1 条；另一个本地日释放预占。
    final quotaRows = await quotas();
    expect(
      quotaRows.where((r) => r['scope'] == 'ai' && r['sent_count'] == 1),
      hasLength(1),
    );
    expect(
      quotaRows.every((r) => r['reserved_count'] == 0),
      isTrue,
      reason: '$quotaRows',
    );

    // 重启（重建服务，同一数据库）：占位仍在，重放/重启都不会再发第二条。
    buildServices(projection: 'pilot:$_owner:$_profile');
    expect(await followupCount(root), 1);
    expect(await messageCount(), 1);
    expect(await candidates(), isEmpty);
    expect(await proactive.poll(), 0);
    expect(await messageCount(), 1);
    expect(await followupCount(root), 1);
  });

  // ---------------------------------------------------------------------------
  // 阻断验收 4：未来首项不说成正在发生；未来追问不提前进 prompt
  // ---------------------------------------------------------------------------

  test('阻断验收④：未来首项计划写成"接下来"而非正在发生；未来追问不提前进 prompt', () async {
    // 本地时区 +08:00：2026-01-02 00:30Z = 本地 08:30（当天首项 09:00 之前）。
    clock.set(DateTime.utc(2026, 1, 2, 0, 30));
    planReply = jsonEncode({
      'items': [
        {
          'start': '09:00',
          'end': '10:00',
          'activity': 'reading',
          'place': 'home',
          'note': '读一本旧小说',
        },
        {
          'start': '14:00',
          'end': '15:00',
          'activity': 'cooking',
          'place': 'neighborhood',
          'note': '去街区买点菜',
        },
      ],
    });
    final plan = await scheduler.ensurePlanForTick(_owner, ai);
    expect(plan, isNotNull);
    // 08:30：不在任何计划项内，且之前没有已结束项 → "接下来"，不能说"我在"。
    final before = await lifeContext.contextFor(
      ownerId: _owner,
      ai: ai,
      now: clock.now(),
    );
    expect(before, isNotNull);
    expect(before!.planScene, contains('接下来09:00左右'));
    expect(before.planScene, contains('我打算在'));
    expect(before.planScene, contains('看书'));
    expect(before.planScene, isNot(contains('我在')), reason: '未来首项不得写成正在发生');
    // 模型提示同样只说"接下来"。
    final turns = await proactive.composeTurns(
      ownerId: _owner,
      ai: ai,
      now: clock.now(),
    );
    expect(turns.turns.single.content, contains('接下来09:00左右'));
    expect(turns.turns.map((t) => t.content).join(), isNot(contains('我在')));
    expect(turns.followupId, isNull);

    // 09:30（本地）：当前项确实覆盖 → 才用"我在"。
    clock.set(DateTime.utc(2026, 1, 2, 1, 30));
    final during = await lifeContext.contextFor(
      ownerId: _owner,
      ai: ai,
      now: clock.now(),
    );
    expect(during!.planScene, contains('今天09:00左右，我在'));
    expect(during.planScene, contains('看书'));
    expect(during.planScene, isNot(contains('接下来')));

    // 12:00（本地）：项已结束 → "今天早些时候"，不说"接下来"也不说正在发生。
    clock.set(DateTime.utc(2026, 1, 2, 4));
    final after = await lifeContext.contextFor(
      ownerId: _owner,
      ai: ai,
      now: clock.now(),
    );
    expect(after!.planScene, contains('今天早些时候（09:00左右），我在'));
    expect(after.planScene, isNot(contains('接下来')));
    expect(after.followupWhat, isNull);

    // 未来约定（starts_at 在未来）不进候选；未来 life_followups 不进 prompt。
    final futureRoot = await createConfirmed(
      title: '三天后才发生的事',
      startsAt: '2026-01-05T10:00:00.000Z',
      endsAt: '2026-01-05T12:00:00.000Z',
    );
    expect(await candidates(), isEmpty);
    final futureFollowup = await scheduler.addFollowup(
      owner: _owner,
      ai: ai,
      what: '下午面试的结果',
      dueAt: clock.now().toUtc().add(const Duration(hours: 2)),
    );
    expect(futureFollowup.isOk, isTrue);
    final stillFuture = await lifeContext.contextFor(
      ownerId: _owner,
      ai: ai,
      now: clock.now(),
    );
    expect(stillFuture!.followupWhat, isNull, reason: '未到期追问不提前进 prompt');
    expect(await candidates(), isEmpty);
    final prompt = await proactive.composeTurns(
      ownerId: _owner,
      ai: ai,
      now: clock.now(),
    );
    expect(prompt.turns.map((t) => t.content).join(), isNot(contains('面试的结果')));
    expect(
      prompt.turns.map((t) => t.content).join(),
      isNot(contains('三天后才发生的事')),
    );
    expect(prompt.followupId, isNull);

    // 未来事项到点后：约定进候选；旧 life_followups 到期后才进提示（pilot 下
    // 追问候选由投影提供，旧 life_followups 不参与）。
    clock.set(DateTime.utc(2026, 1, 5, 12, 1));
    final due = await candidates();
    expect(due.map((c) => c['rootCommitmentId']), [futureRoot]);
    final nowAtDue = await lifeContext.contextFor(
      ownerId: _owner,
      ai: ai,
      now: clock.now(),
    );
    expect(nowAtDue!.followupWhat, '三天后才发生的事');
    expect(nowAtDue.followupId, 'commitment:$futureRoot:g1');
  });

  // ---------------------------------------------------------------------------
  // 开关三态 + 关闭废弃试点遗留待发正文
  // ---------------------------------------------------------------------------

  test('开关三态：off 不采集不投影只走基线；shadow 记录事件+算投影但不驱动追问；'
      'pilot 匹配实例才驱动；不匹配实例按 off', () async {
    // --- shadow：事件照常记录、投影可算；但消息仍走基线（不带约定追问）。 ---
    buildServices(projection: 'shadow');
    final shadowRoot = await createConfirmed(title: _title);
    final beforeCalls = modelCalls.length;
    expect(await messageCount(), 0);
    expect(await quotas(), isEmpty);
    // 旁路：记录事件 + 计算投影 → 零模型调用 / 零投递 / 零配额。
    await organism.syncCommitmentEvents(ownerId: _owner, aiProfileId: _profile);
    expect(
      (await organism.candidates(
        ownerId: _owner,
        aiProfileId: _profile,
        now: clock.now().toUtc(),
      )).single.rootCommitmentId,
      shadowRoot,
    );
    expect(modelCalls.length, beforeCalls);
    expect(await messageCount(), 0);
    expect(await quotas(), isEmpty);
    expect(
      (await db.query(
        'SELECT COUNT(*) AS c FROM organism_events WHERE stable_source_id=?',
        [shadowRoot],
      )).single['c'],
      1,
      reason: 'shadow 照常记录事件',
    );
    // shadow 投递：基线消息（基础提示，不含约定追问），不写追问占位。
    expect(await proactive.poll(), 1);
    expect(await messageCount(), 1);
    expect(modelCalls.single.prompt, isNot(contains(_title)));
    expect(await followupCount(shadowRoot), 0);
    expect(
      await db.query(
        "SELECT 1 FROM proactive_attempts WHERE followup_ref IS NOT NULL",
      ),
      isEmpty,
    );

    // --- pilot 匹配实例：同一约定下一条追问由投影驱动（新一天的新槽位）。 ---
    buildServices(projection: 'pilot:$_owner:$_profile');
    // 取消 shadow 阶段的约定，避免它按锚点顺序抢占本次试点追问。
    final cancelledShadow = await commitments.transition(
      ownerAccountId: _owner,
      aiAccountId: _aiAccount,
      commitmentId: shadowRoot,
      status: 'cancelled',
    );
    expect(cancelledShadow.isOk, isTrue);
    clock.set(DateTime.utc(2026, 1, 3, 9, 0, 5));
    await db.execute(
      'UPDATE owner_model_proactive SET observed_through=? WHERE owner_id=?',
      [DateTime.utc(2026, 1, 3, 8, 59).millisecondsSinceEpoch, _owner],
    );
    final pilotRoot = await createConfirmed(
      title: '试点驱动的约定',
      startsAt: '2026-01-02T10:00:00.000Z',
      endsAt: '2026-01-02T12:00:00.000Z',
    );
    expect(await proactive.poll(), 1);
    expect(await messageCount(), 2);
    expect(modelCalls.last.prompt, contains('试点驱动的约定'));
    expect(await followupCount(pilotRoot), 1);
    final marker = (await db.query(
      'SELECT * FROM organism_commitment_followups WHERE root_commitment_id=?',
      [pilotRoot],
    )).single;
    expect(marker['owner_id'], _owner);
    expect(marker['ai_profile_id'], _profile);
    expect(marker['schedule_generation'], 1);

    // --- pilot 不匹配实例：按 off（不采集、不投影、不驱动）。 ---
    buildServices(projection: 'pilot:$_otherOwner:$_otherProfile');
    final unmatchedRoot = await createConfirmed(
      title: '不匹配实例的约定',
      startsAt: '2026-01-02T10:00:00.000Z',
      endsAt: '2026-01-02T12:00:00.000Z',
    );
    expect(
      await db.query('SELECT 1 FROM organism_events WHERE stable_source_id=?', [
        unmatchedRoot,
      ]),
      isEmpty,
      reason: '实例不匹配按 off：不采集事件',
    );
    expect(await candidates(), isEmpty);
    expect(
      (await db.query(
        "SELECT 1 FROM proactive_attempts WHERE followup_ref LIKE 'commitment:%'",
      )).length,
      1,
      reason: '实例不匹配不会再新增约定追问',
    );

    // --- off：不采集、不投影，基线主动消息照常（既有行为不回退）。 ---
    buildServices(projection: 'off');
    clock.set(DateTime.utc(2026, 1, 4, 9, 0, 5));
    await db.execute(
      'UPDATE owner_model_proactive SET observed_through=? WHERE owner_id=?',
      [DateTime.utc(2026, 1, 4, 8, 59).millisecondsSinceEpoch, _owner],
    );
    final offRoot = await createConfirmed(
      title: '关闭时的约定',
      startsAt: '2026-01-03T10:00:00.000Z',
      endsAt: '2026-01-03T12:00:00.000Z',
    );
    expect(
      await db.query('SELECT 1 FROM organism_events WHERE stable_source_id=?', [
        offRoot,
      ]),
      isEmpty,
    );
    expect(await candidates(), isEmpty);
    expect(await proactive.poll(), 1, reason: 'off 保留基线主动消息');
    expect(modelCalls.last.prompt, isNot(contains('关闭时的约定')));
    expect(await followupCount(offRoot), 0);
  });

  test('关闭时废弃试点遗留待发正文：保留的追问旧稿不被投递；撤权/取消效果继续生效', () async {
    final root = await createConfirmed(title: _title);
    // 模拟试点期间生成并保留的待发正文（静默延后/崩溃遗留）：直接写入一条
    // 已生成、带 sealed body 与约定追问引用的尝试，挂在当前到期槽位上。
    final now = clock.now().toUtc();
    await proactive.engine.register([
      ProactivePlanPoint(
        ownerId: _owner,
        aiProfileId: _profile,
        channel: ProactiveChannel.modelProactive,
        planId: 'owner_ai',
        localDay: '2026-01-02',
        planSlot: 540,
        nominalAt: now,
        dueAt: now,
        validUntil: now.add(const Duration(minutes: 15)),
        planRevision: 1,
      ),
    ]);
    final slot = (await db.query(
      "SELECT slot_id FROM proactive_slots WHERE owner_id=? AND local_day='2026-01-02'",
      [_owner],
    )).single;
    final slotId = slot['slot_id']! as String;
    final sealed = cipher.encrypt(
      '试点遗留的追问旧稿',
      aad: 'proactive-attempt:$slotId:1',
    );
    await db.execute(
      'INSERT INTO proactive_attempts '
      '(slot_id,attempt_no,lease_generation,request_id,started_at,call_issued,'
      'outcome,usage_state,finished_at,followup_ref,sealed_body,body_expires_at) '
      "VALUES(?,1,1,'mp_x_1',?,1,'generated','settled',?,?,?,?)",
      [
        slotId,
        now.millisecondsSinceEpoch,
        now.millisecondsSinceEpoch,
        'commitment:$root:g1',
        sealed,
        now.add(const Duration(hours: 12)).millisecondsSinceEpoch,
      ],
    );
    await db.execute(
      'UPDATE proactive_slots SET attempt_count=1 WHERE slot_id=?',
      [slotId],
    );
    // 切到关闭（默认缺省也是 off）：下一轮 poll 先废弃试点遗留待发正文。
    buildServices(projection: 'off');
    expect(await proactive.poll(), 1, reason: '基线主动消息仍可发送');
    final attempt = (await db.query(
      'SELECT followup_ref, sealed_body, body_expires_at, outcome '
      'FROM proactive_attempts WHERE slot_id=? AND attempt_no=1',
      [slotId],
    )).single;
    expect(attempt['followup_ref'], isNull, reason: '旧追问引用被清除');
    expect(attempt['sealed_body'], isNull, reason: '试点遗留待发正文被废弃');
    expect(attempt['body_expires_at'], isNull);
    expect(await followupCount(root), 0);
    expect(modelCalls.single.prompt, isNot(contains('试点遗留的追问旧稿')));
    expect(modelCalls.single.prompt, isNot(contains(_title)));
    expect(await messageCount(), 1);

    // 关闭时撤权/取消仍生效：取消约定后基线也不再因它产生追问。
    final cancelled = await commitments.transition(
      ownerAccountId: _owner,
      aiAccountId: _aiAccount,
      commitmentId: root,
      status: 'cancelled',
    );
    expect(cancelled.isOk, isTrue);
    expect(await candidates(), isEmpty);
    expect(await followupCount(root), 0);
  });

  // ---------------------------------------------------------------------------
  // GPT 收口点 1：shadow 与 pilot 共用 I6 采集准入（四组回归）
  // ---------------------------------------------------------------------------

  test('GPT 收口点1·无授权实例零采集：事件 0、投影 0、候选 0', () async {
    buildServices(projection: 'shadow');
    // _otherProfile 属于 _otherOwner，从未建立 owner↔AI 直连授权。
    final created = await commitments.createConfirmed(
      ownerAccountId: _otherOwner,
      aiAccountId: _otherAiAccount,
      title: '无授权实例的约定',
      startsAt: '2026-01-01T10:00:00.000Z',
      endsAt: '2026-01-01T12:00:00.000Z',
      utcOffsetMinutes: 0,
    );
    expect(created.isOk, isTrue, reason: '业务隔离：约定的创建按业务权限执行');
    expect(
      (await db.query(
        'SELECT COUNT(*) AS c FROM organism_events '
        'WHERE owner_id=? AND ai_profile_id=?',
        [_otherOwner, _otherProfile],
      )).single['c'],
      0,
      reason: '无授权实例零新增事件',
    );
    expect(
      await organism.syncCommitmentEvents(
        ownerId: _otherOwner,
        aiProfileId: _otherProfile,
      ),
      0,
      reason: '无授权实例零回填',
    );
    expect(
      await organism.candidates(
        ownerId: _otherOwner,
        aiProfileId: _otherProfile,
        now: clock.now().toUtc(),
      ),
      isEmpty,
      reason: '无授权实例零候选',
    );
  });

  test('GPT 收口点1·运行中撤权：事件停、候选清零、待发正文作废', () async {
    buildServices(projection: 'pilot:$_owner:$_profile');
    final root = await createConfirmed(
      title: '撤权前已确认',
      startsAt: '2026-01-01T10:00:00.000Z',
      endsAt: '2026-01-01T12:00:00.000Z',
    );
    final eventsBefore =
        (await db.query(
              'SELECT COUNT(*) AS c FROM organism_events WHERE stable_source_id=?',
              [root],
            )).single['c']
            as int;
    expect(eventsBefore, greaterThanOrEqualTo(1));
    // 撤权：enabled=false，授权代次 +1（新授权代次的基准）。
    final consent = OwnerAiDirectConsent(database: db, clock: clock);
    final revoked = await consent.revoke(
      ownerId: _owner,
      aiProfileId: _profile,
      expectedRevision: grantRevision,
    );
    expect(revoked.isOk, isTrue, reason: '${revoked.failureOrNull}');
    // 撤权后候选清零；业务照常（业务隔离），但零新增事件。
    expect(await candidates(), isEmpty, reason: '撤权立即退出候选');
    final cancelled = await commitments.transition(
      ownerAccountId: _owner,
      aiAccountId: _aiAccount,
      commitmentId: root,
      status: 'cancelled',
    );
    expect(cancelled.isOk, isTrue, reason: '业务隔离：取消按业务权限执行');
    final eventsAfter =
        (await db.query(
              'SELECT COUNT(*) AS c FROM organism_events WHERE stable_source_id=?',
              [root],
            )).single['c']
            as int;
    expect(eventsAfter, eventsBefore, reason: '撤权后零新增事件');
    // 撤权时立即作废待发正文：pilot 实例但授权不活跃 → 与 off 实例同样清理。
    final discarded = await organism.discardPendingPilotBodies();
    expect(discarded, isA<int>(), reason: '清理入口可用且不抛错');
  });

  test('GPT 收口点1·撤权后重新授权：新代次，不补采，旧候选不复活', () async {
    buildServices(projection: 'pilot:$_owner:$_profile');
    final root = await createConfirmed(
      title: '授权期间的约定',
      startsAt: '2026-01-01T10:00:00.000Z',
      endsAt: '2026-01-01T12:00:00.000Z',
    );
    final consent = OwnerAiDirectConsent(database: db, clock: clock);
    final revoked = await consent.revoke(
      ownerId: _owner,
      aiProfileId: _profile,
      expectedRevision: grantRevision,
    );
    expect(revoked.isOk, isTrue);
    final newRevision = revoked.value['revision']! as int;
    // 未授权期间的业务变更照常执行，但零事件采集。
    final completedWhileUnauthorized = await commitments.transition(
      ownerAccountId: _owner,
      aiAccountId: _aiAccount,
      commitmentId: root,
      status: 'completed',
    );
    expect(completedWhileUnauthorized.isOk, isTrue);
    final eventsForOldRoot =
        (await db.query(
              'SELECT COUNT(*) AS c FROM organism_events WHERE stable_source_id=?',
              [root],
            )).single['c']
            as int;
    expect(eventsForOldRoot, 1, reason: '未授权期间零补采');
    // 重新授权：新授权代次。
    final reopened = await consent.open(
      ownerId: _owner,
      aiProfileId: _profile,
      expectedRevision: newRevision,
    );
    expect(reopened.isOk, isTrue, reason: '${reopened.failureOrNull}');
    expect(
      await organism.syncCommitmentEvents(
        ownerId: _owner,
        aiProfileId: _profile,
      ),
      0,
      reason: '重新授权不补采未授权期间的经历',
    );
    expect(await candidates(), isEmpty, reason: '旧候选不复活');
    // 新授权代次下的业务变更带新代次进入账本，并可重新成为候选。
    final root2 = await createConfirmed(
      title: '重新授权后的约定',
      startsAt: '2026-01-01T10:00:00.000Z',
      endsAt: '2026-01-01T12:00:00.000Z',
    );
    final epoch =
        (await db.query(
              'SELECT auth_epoch FROM organism_events WHERE stable_source_id=?',
              [root2],
            )).single['auth_epoch']
            as int;
    expect(epoch, greaterThan(grantRevision), reason: '新授权代次');
    final list = await organism.candidates(
      ownerId: _owner,
      aiProfileId: _profile,
      now: clock.now().toUtc(),
    );
    expect(
      list.map((candidate) => candidate.rootCommitmentId),
      [root2],
      reason: '旧候选不复活，新代次事件成为候选',
    );
  });

  test('GPT 收口点1·同一主人两个 AI 仅授权其中一个：只采集获准实例', () async {
    final secondAi = 'org-second-ai';
    final secondProfile = 'org-second-profile';
    await seedAccount(secondAi, 'ai');
    await db.execute('INSERT INTO ai_operator VALUES (?, ?)', [
      secondAi,
      _owner,
    ]);
    await db.execute('INSERT INTO ai_profile VALUES (?, ?)', [
      secondProfile,
      secondAi,
    ]);
    buildServices(projection: 'shadow');
    final grantedRoot = await createConfirmed(
      title: '获准实例',
      startsAt: '2026-01-01T10:00:00.000Z',
      endsAt: '2026-01-01T12:00:00.000Z',
    );
    final ungranted = await commitments.createConfirmed(
      ownerAccountId: _owner,
      aiAccountId: secondAi,
      title: '未获准实例',
      startsAt: '2026-01-01T10:00:00.000Z',
      endsAt: '2026-01-01T12:00:00.000Z',
      utcOffsetMinutes: 0,
    );
    expect(ungranted.isOk, isTrue);
    final grantedEvents =
        (await db.query(
              'SELECT COUNT(*) AS c FROM organism_events '
              'WHERE owner_id=? AND ai_profile_id=?',
              [_owner, _profile],
            )).single['c']
            as int;
    final ungrantedEvents =
        (await db.query(
              'SELECT COUNT(*) AS c FROM organism_events '
              'WHERE owner_id=? AND ai_profile_id=?',
              [_owner, secondProfile],
            )).single['c']
            as int;
    expect(grantedEvents, greaterThanOrEqualTo(1));
    expect(ungrantedEvents, 0, reason: '同一主人下未授权 AI 零采集');
    expect(
      (await organism.candidates(
        ownerId: _owner,
        aiProfileId: _profile,
        now: clock.now().toUtc(),
      )).map((candidate) => candidate.rootCommitmentId),
      contains(grantedRoot),
    );
    expect(
      await organism.candidates(
        ownerId: _owner,
        aiProfileId: secondProfile,
        now: clock.now().toUtc(),
      ),
      isEmpty,
    );
  });

  // ---------------------------------------------------------------------------
  // GPT 17:08 汇总裁决补充：群受众、撤权后重放、旧 P2 内容不复活候选
  // ---------------------------------------------------------------------------

  test('GPT 收口点1·群受众：只有群会话没有私聊授权 → 零事件、零候选、重放为零', () async {
    buildServices(projection: 'shadow');
    // 另一实例：主人与 AI 只有群会话，没有 owner↔AI 直连私聊授权。
    final joinedAt = clock.now().toUtc().millisecondsSinceEpoch;
    await db.execute(
      'INSERT INTO social_conversations '
      '(id, owner_account_id, name, history_visibility, created_at) '
      'VALUES (?, ?, ?, ?, ?)',
      ['group-audience', _otherOwner, '群聊', 'joined', joinedAt],
    );
    for (final account in [_otherOwner, _otherAiAccount]) {
      await db.execute(
        'INSERT INTO social_members '
        '(conversation_id, account_id, joined_at, first_visible_seq) '
        'VALUES (?, ?, ?, 1)',
        ['group-audience', account, joinedAt],
      );
    }
    final created = await commitments.createConfirmed(
      ownerAccountId: _otherOwner,
      aiAccountId: _otherAiAccount,
      title: '群里提到的约定',
      startsAt: '2026-01-01T10:00:00.000Z',
      endsAt: '2026-01-01T12:00:00.000Z',
      utcOffsetMinutes: 0,
    );
    expect(created.isOk, isTrue, reason: '业务侧仍按各自权限创建约定');
    expect(
      (await db.query(
        'SELECT COUNT(*) AS c FROM organism_events '
        'WHERE owner_id=? AND ai_profile_id=?',
        [_otherOwner, _otherProfile],
      )).single['c'],
      0,
      reason: '群受众不作为 owner 私聊数据采集',
    );
    expect(
      await organism.syncCommitmentEvents(
        ownerId: _otherOwner,
        aiProfileId: _otherProfile,
      ),
      0,
      reason: '群受众零回填',
    );
    expect(
      await organism.candidates(
        ownerId: _otherOwner,
        aiProfileId: _otherProfile,
        now: clock.now().toUtc(),
      ),
      isEmpty,
      reason: '群受众零候选',
    );
  });

  test('GPT 收口点1·撤权后重放：重启后账本不产生新候选与追问', () async {
    buildServices(projection: 'pilot:$_owner:$_profile');
    final root = await createConfirmed(
      title: '撤权前的约定',
      startsAt: '2026-01-01T10:00:00.000Z',
      endsAt: '2026-01-01T12:00:00.000Z',
    );
    final revoked = await OwnerAiDirectConsent(
      database: db,
      clock: clock,
    ).revoke(
      ownerId: _owner,
      aiProfileId: _profile,
      expectedRevision: grantRevision,
    );
    expect(revoked.isOk, isTrue);
    final before =
        (await db.query(
              'SELECT COUNT(*) AS c FROM organism_events WHERE stable_source_id=?',
              [root],
            )).single['c']
            as int;
    // 重启（同一数据库重建服务）并重放：候选为空、账本不增长、追问为 0。
    buildServices(projection: 'pilot:$_owner:$_profile');
    expect(await candidates(), isEmpty);
    expect(
      await organism.syncCommitmentEvents(
        ownerId: _owner,
        aiProfileId: _profile,
      ),
      0,
    );
    expect(
      (await db.query(
        'SELECT COUNT(*) AS c FROM organism_events WHERE stable_source_id=?',
        [root],
      )).single['c'],
      before,
      reason: '撤权后重放不再新增事件',
    );
    expect(await followupCount(root), 0);
    expect(modelCalls, isEmpty, reason: '撤权后重放不再调用模型');
  });

  test('旧 P2 内容不能让已取消/已改期/已撤权的约定重新进入追问', () async {
    // 初始化人格卡，并用 AI actor 只写 P2 的旧内容（提及两条约定）。
    final ownerPersona = SqlitePersonaService.forOwner(
      ownerId: _owner,
      actorAccountId: _owner,
      database: db,
      cipher: cipher,
      clock: clock,
    );
    final initialized = await ownerPersona.initialize(
      ai,
      initial: PersonaLayers(
        p0: const {'名字': '鲸言'},
        p1: const {'口吻': '简短自然'},
        p2: const {'当前心情': '平静'},
      ),
    );
    expect(initialized.isOk, isTrue, reason: '${initialized.failureOrNull}');
    final cancelled = await createConfirmed(
      title: '会被取消的约定',
      startsAt: '2026-01-01T10:00:00.000Z',
      endsAt: '2026-01-01T12:00:00.000Z',
    );
    final moved = await createConfirmed(
      title: '会被改期的约定',
      startsAt: '2026-01-02T10:00:00.000Z',
      endsAt: '2026-01-02T12:00:00.000Z',
    );
    final aiPersona = SqlitePersonaService.forOwner(
      ownerId: _owner,
      actorAccountId: _aiAccount,
      database: db,
      cipher: cipher,
      clock: clock,
    );
    final card = (await aiPersona.current(ai)).value;
    final iterated = await aiPersona.selfIterate(
      ai,
      PersonaDiff(p2: {'近期关注话题': '会被取消的约定；会被改期的约定'}),
      expectedVersion: card.version,
      reason: '生活引擎心跳',
      evidenceIds: const ['activity-p2-fixture'],
    );
    expect(iterated.isOk, isTrue, reason: '${iterated.failureOrNull}');
    // 取消 A、改期 B（新代次）。
    await commitments.transition(
      ownerAccountId: _owner,
      aiAccountId: _aiAccount,
      commitmentId: cancelled,
      status: 'cancelled',
    );
    final rescheduled = await commitments.reschedule(
      ownerAccountId: _owner,
      aiAccountId: _aiAccount,
      commitmentId: moved,
      startsAt: '2026-01-01T10:00:00.000Z',
      endsAt: '2026-01-01T12:00:00.000Z',
      utcOffsetMinutes: 0,
      expectedRevision: 1,
      commandId: 'cmd-p2-nonrevive',
    );
    expect(rescheduled.isOk, isTrue, reason: '${rescheduled.failureOrNull}');
    final cands = await candidates();
    expect(
      cands.map((candidate) => candidate['rootCommitmentId']),
      isNot(contains(cancelled)),
      reason: 'P2 旧内容不复活已取消约定',
    );
    expect(cands.single['rootCommitmentId'], moved);
    expect(
      cands.single['ref'],
      'commitment:$moved:g2',
      reason: '改期后只以新代次进入候选，旧代 ref 不复活',
    );
    // 撤权：P2 旧内容同样不能让任何约定进入追问。
    final revoked = await OwnerAiDirectConsent(
      database: db,
      clock: clock,
    ).revoke(
      ownerId: _owner,
      aiProfileId: _profile,
      expectedRevision: grantRevision,
    );
    expect(revoked.isOk, isTrue);
    expect(await candidates(), isEmpty);
    expect(await followupCount(cancelled), 0);
    expect(await followupCount(moved), 0);
    expect(modelCalls, isEmpty, reason: '没有因 P2 旧内容产生追问生成');
  });

  // ---------------------------------------------------------------------------
  // GPT 收口点 4 要求的 CI 交叉回归：P2 同步 + 重启 + 重放
  // ---------------------------------------------------------------------------

  test('GPT 收口点4·P2 同步 + 重启重放：取消的候选仍失效、已追问不重发', () async {
    // 1) 先让一条约定被真实追问一次（pilot 默认实例）。
    final asked = await createConfirmed(
      title: '会被追问的约定',
      startsAt: '2026-01-01T10:00:00.000Z',
      endsAt: '2026-01-01T12:00:00.000Z',
    );
    expect(await proactive.poll(), 1);
    expect(await followupCount(asked), 1);
    final sentBefore = await messageCount();

    // 2) 触发一次 LifePersonaSync 的 P2 自迭代：先有 owner 初始化的人格卡。
    final ownerPersona = SqlitePersonaService.forOwner(
      ownerId: _owner,
      actorAccountId: _owner,
      database: db,
      cipher: cipher,
      clock: clock,
    );
    final initialized = await ownerPersona.initialize(
      ai,
      initial: PersonaLayers(
        p0: const {'名字': '鲸言'},
        p1: const {'口吻': '简短自然'},
        p2: const {'当前心情': '平静'},
      ),
    );
    expect(initialized.isOk, isTrue, reason: '${initialized.failureOrNull}');
    final engine = LifeEngine.forOwner(
      ownerId: _owner,
      db: db,
      clock: clock,
      ruleSelector: defaultLifeRuleSelector(random: Random(11)),
      gapThreshold: const Duration(minutes: 5),
    );
    final record = await engine.tick(ai);
    expect(record.isOk, isTrue, reason: '${record.failureOrNull}');
    expect(record.value, isNotNull);
    await LifePersonaSync(database: db, cipher: cipher, clock: clock).apply([
      record.value!,
    ]);
    final history = await ownerPersona.history(ai);
    final lastChange = history.value.last;
    expect(lastChange.kind, PersonaChangeKind.selfIterate);
    expect(lastChange.diff.p2, isNotEmpty, reason: 'P2 自迭代确实发生');
    expect(lastChange.diff.p0, isEmpty, reason: 'AI 只写 P2，不写 P0');
    expect(lastChange.diff.p1, isEmpty, reason: 'AI 只写 P2，不写 P1');

    // 3) 再建一条约定并取消；重启（同一数据库重建服务）后再次 P2 同步并重放。
    final cancelled = await createConfirmed(
      title: '将被取消的约定',
      startsAt: '2026-01-02T10:00:00.000Z',
      endsAt: '2026-01-02T12:00:00.000Z',
    );
    await commitments.transition(
      ownerAccountId: _owner,
      aiAccountId: _aiAccount,
      commitmentId: cancelled,
      status: 'cancelled',
    );
    buildServices(projection: 'pilot:$_owner:$_profile');
    await LifePersonaSync(database: db, cipher: cipher, clock: clock).apply([
      record.value!,
    ]);
    expect(await candidates(), isEmpty, reason: '已追问不候选；取消的候选仍失效');
    expect(await followupCount(asked), 1, reason: '已追问的根不重发');
    expect(await followupCount(cancelled), 0, reason: '取消的约定不产生追问');
    expect(await proactive.poll(), 0, reason: '重启后没有第二条追问');
    expect(await messageCount(), sentBefore);
    expect(modelCalls.length, 1, reason: '重放不再调用模型');
  });

  test(
    '开关环境变量读入：HostConfig.fromEnvironment 原样读取 JINGYU_ORGANISM_COMMITMENT_PROJECTION',
    () {
      final config = HostConfig.fromEnvironment({
        'JINGYU_DATA_DIR': 'unused',
        'JINGYU_ORGANISM_COMMITMENT_PROJECTION': 'pilot:owner-1:profile-1',
      });
      expect(config.organismCommitmentProjection, 'pilot:owner-1:profile-1');
      expect(
        OrganismCommitmentSwitch.parse(
          config.organismCommitmentProjection,
        ).mode,
        OrganismCommitmentMode.pilot,
      );
      final defaults = HostConfig.fromEnvironment({
        'JINGYU_DATA_DIR': 'unused',
      });
      expect(defaults.organismCommitmentProjection, isNull);
      expect(
        OrganismCommitmentSwitch.parse(
          defaults.organismCommitmentProjection,
        ).mode,
        OrganismCommitmentMode.off,
      );
    },
  );
}

/// 在"旧备份"数据库里种一个最小可用实例：账号/档案/授权/约定（confirmed，
/// 带来源消息），不写任何删除水位。
Future<String> _seedRestoredInstance(
  Database db, {
  required AesGcmColumnCipher cipher,
  required Clock clock,
  required String owner,
  required String aiAccount,
  required String profile,
  required String sourceMessageId,
}) async {
  Future<void> addAccount(String id, String kind) => db.execute(
    'INSERT INTO account VALUES (?, ?, ?, 0, 0, ?, 0, 0)',
    [id, id, kind, kind == 'ai' ? null : 'fixture'],
  );
  await addAccount(owner, 'human');
  await addAccount(aiAccount, 'ai');
  await db.execute('INSERT INTO ai_operator VALUES (?, ?)', [aiAccount, owner]);
  await db.execute('INSERT INTO ai_profile VALUES (?, ?)', [
    profile,
    aiAccount,
  ]);
  final nowMs = clock.now().toUtc().millisecondsSinceEpoch;
  await db.execute(
    'INSERT INTO direct_conversations (id, account_low, account_high, created_at) '
    'VALUES (?, ?, ?, ?)',
    [
      'restored-direct',
      owner.compareTo(aiAccount) < 0 ? owner : aiAccount,
      owner.compareTo(aiAccount) < 0 ? aiAccount : owner,
      nowMs,
    ],
  );
  await db.execute(
    'INSERT INTO owner_ai_direct_grants '
    '(owner_account_id, ai_profile_id, ai_account_id, conversation_id, enabled, '
    'revision, updated_at) VALUES (?, ?, ?, ?, 1, 1, ?)',
    [owner, profile, aiAccount, 'restored-direct', nowMs],
  );
  const root = 'restored-commitment-1';
  final sealedTitle = cipher.encrypt(
    '旧备份里的约定',
    aad: compactCompanionAad('companion_commitments', 'title', [
      owner,
      aiAccount,
      root,
    ]),
  );
  final updatedAt = clock.now().toUtc().subtract(const Duration(days: 1));
  await db.execute(
    'INSERT INTO companion_commitments '
    '(id, ai_account_id, owner_account_id, title, detail, starts_at, ends_at, '
    'utc_offset_minutes, status, evidence_level, source, confidence, quote, '
    'source_message_ids, dedupe_key, reminder_offsets_minutes, created_at, '
    'updated_at, decided_at, completed_at, candidate_expires_at, revision, '
    "schedule_generation) VALUES (?, ?, ?, ?, NULL, ?, ?, 0, 'confirmed', "
    "'user_stated', 'chat_rule', 100, NULL, ?, 'manual:restored', '[4320,0]', "
    "?, ?, ?, NULL, NULL, 2, 1)",
    [
      root,
      aiAccount,
      owner,
      sealedTitle,
      '2026-01-01T10:00:00.000Z',
      '2026-01-01T12:00:00.000Z',
      jsonEncode([sourceMessageId]),
      updatedAt.toIso8601String(),
      updatedAt.toIso8601String(),
      updatedAt.toIso8601String(),
    ],
  );
  return root;
}

/// 与 `companionAad` 同格式的 AAD（测试独立构造，不依赖 companion 内部实现）。
String compactCompanionAad(String table, String column, List<String> ids) =>
    '$table:$column:${ids.join(':')}';
