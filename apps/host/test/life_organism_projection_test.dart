/// PR-2B：生活域事实进入 organism 事件账本、短期投影只读人格、旧卡动态键过滤。
///
/// 固定时钟 + 真实 SQLite（defaultMigrationPlan）+ 真实 AES 列加密；覆盖：
/// * shadow/pilot 心跳每条活动行恰一条事件、幂等与 instance_seq 单调；
/// * 开关 off / 无授权 / 已撤权 → 零事件；
/// * 重复心跳不再写任何 persona revision；
/// * 投影新鲜度（新鲜 / 超窗 / 只有 gap）；
/// * 固定时钟重放零模型调用、零消息；
/// * 旧卡动态 P2 键不进任一提示路径，投影值进、个人偏好保留；
/// * 环境变量 JINGYU_ORGANISM_LIFE_PROJECTION 原样读入。
library;

import 'dart:math';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/ai/context/short_term_p2.dart';
import 'package:jingyu_host/src/ai/life/life_engine.dart';
import 'package:jingyu_host/src/ai/life/life_persona_sync.dart';
import 'package:jingyu_host/src/ai/life/life_rules.dart';
import 'package:jingyu_host/src/ai/organism/life_fact_events.dart';
import 'package:jingyu_host/src/ai/organism/life_short_term_projection.dart';
import 'package:jingyu_host/src/ai/organism/organism_commitment_switch.dart';
import 'package:jingyu_host/src/ai/organism/organism_events.dart';
import 'package:jingyu_host/src/ai/persona/persona_service.dart';
import 'package:jingyu_host/src/ai/prediction/reply_decision.dart';
import 'package:jingyu_host/src/ai/prediction/reply_prediction.dart';
import 'package:jingyu_host/src/brain/owner_ai_direct_reply_observer.dart';
import 'package:jingyu_host/src/composition/migration_plan.dart';
import 'package:jingyu_host/src/config.dart';
import 'package:jingyu_host/src/messages/sqlite_message_store.dart';
import 'package:jingyu_host/src/models/binding_matrix.dart';
import 'package:jingyu_host/src/models/openai_chat_adapter.dart';
import 'package:jingyu_host/src/models/provider_registry.dart';
import 'package:jingyu_host/src/models/stateless_owner_chat.dart';
import 'package:jingyu_host/src/social/owner_ai_direct_consent.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:test/test.dart';

const _owner = 'life-org-owner';
const _aiAccount = 'life-org-ai';
const _profile = 'life-org-profile';

void main() {
  late SqliteDatabase db;
  late AesGcmColumnCipher cipher;
  late FakeClock clock;

  LifeEngine engine({LifeFactEventRecorder? factRecorder}) =>
      LifeEngine.forOwner(
        ownerId: _owner,
        db: db,
        clock: clock,
        ruleSelector: defaultLifeRuleSelector(random: Random(7)),
        gapThreshold: const Duration(minutes: 5),
        factRecorder: factRecorder,
      );

  LifeFactEventRecorder recorder(OrganismCommitmentSwitch config) =>
      LifeFactEventRecorder(
        database: db,
        clock: clock,
        config: config,
        grantActiveInTx:
            (tx, {required String ownerId, required String aiProfileId}) async =>
                await OwnerAiDirectConsent.resolveForAiInTx(
                  tx,
                  ownerAccountId: ownerId,
                  aiProfileId: aiProfileId,
                ) !=
                null,
      );

  OrganismEventStore store() =>
      OrganismEventStore(database: db, clock: clock);

  Future<List<OrganismEvent>> lifeEvents() => store().listEvents(
    ownerId: _owner,
    aiProfileId: _profile,
    sourceDomain: OrganismLifeEvents.lifeDomain,
  );

  LifePersonaSync sync([OrganismCommitmentSwitch? config]) => LifePersonaSync(
    database: db,
    cipher: cipher,
    clock: clock,
    config: config ?? OrganismCommitmentSwitch.parse('pilot:$_owner:$_profile'),
  );

  Future<void> revokeGrant(int revision) async {
    final revoked = await OwnerAiDirectConsent(
      database: db,
      clock: clock,
    ).revoke(ownerId: _owner, aiProfileId: _profile, expectedRevision: revision);
    expect(revoked.isOk, isTrue, reason: '${revoked.failureOrNull}');
  }

  setUp(() async {
    db = await SqliteDatabase.open(':memory:', migrations: defaultMigrationPlan());
    cipher = AesGcmColumnCipher(List<int>.generate(32, (i) => i));
    clock = FakeClock(DateTime.utc(2026, 12, 24, 10));
    await db.execute(
      "INSERT INTO account VALUES (?, ?, 'human', 0, 0, 'fixture', 0, 0)",
      [_owner, _owner],
    );
    await db.execute(
      "INSERT INTO account VALUES (?, ?, 'ai', 0, 0, NULL, 0, 0)",
      [_aiAccount, _aiAccount],
    );
    await db.execute('INSERT INTO ai_operator VALUES (?, ?)', [
      _aiAccount,
      _owner,
    ]);
    await db.execute('INSERT INTO ai_profile VALUES (?, ?)', [
      _profile,
      _aiAccount,
    ]);
    // 结构化提示路径的绑定新鲜度复验（`_fresh`）要求模型绑定与 provider 行存在。
    await db.execute(
      "INSERT INTO providers "
      "(owner_id,id,name,base_url,encrypted_key,key_mask,enabled,capabilities) "
      "VALUES(?,'provider','P','https://example.invalid','opaque','masked',1,'[\"chat\"]')",
      [_owner],
    );
    await db.execute(
      "INSERT INTO model_bindings VALUES(?,?,'chat','provider','model')",
      [_owner, _profile],
    );
  });

  tearDown(() async {
    await db.close();
    cipher.dispose();
  });

  Future<int> openGrant() async {
    final opened = await OwnerAiDirectConsent(
      database: db,
      clock: clock,
    ).open(ownerId: _owner, aiProfileId: _profile, expectedRevision: 0);
    expect(opened.isOk, isTrue, reason: '${opened.failureOrNull}');
    return opened.value['revision']! as int;
  }

  test('shadow 心跳：每条活动行恰一条 life 事件，幂等且 instance_seq 单调', () async {
    await openGrant();
    final facts = engine(factRecorder: recorder(OrganismCommitmentSwitch.shadow));
    final first = await facts.tick(AiId.parse(_profile));
    expect(first.isOk, isTrue, reason: '${first.failureOrNull}');
    expect(first.value, isNotNull);

    var events = await lifeEvents();
    expect(events, hasLength(1));
    final event = events.single;
    expect(event.sourceDomain, 'life');
    expect(event.stableSourceId, first.value!.id);
    expect(event.sourceRevision, 1);
    expect(event.kind, 'life.activity');
    expect(event.evidenceLevel, 'host_decision');
    expect(event.audience, 'owner_private');
    expect(event.authEpoch, greaterThanOrEqualTo(1));
    expect(event.instanceSeq, 1);
    // 只含结构化标签：无叙事文本、无位置/房间字段。
    expect(event.payload.keys, containsAll(<String>['activity', 'mood', 'energy']));
    expect(event.payload.containsKey('location'), isFalse);
    expect(event.payload.containsKey('narrative'), isFalse);
    expect(event.payload['activity'], isA<String>());
    expect(event.payload['mood'], isA<String>());
    expect(event.payload['energy'], isA<int>());

    // 第二条活动行（61 秒后）追加成第二行，序号单调递增。
    clock.advance(const Duration(seconds: 61));
    final second = await facts.tick(AiId.parse(_profile));
    expect(second.value, isNotNull);
    events = await lifeEvents();
    expect(events, hasLength(2));
    expect(events.last.instanceSeq, 2);
    expect(events.last.stableSourceId, second.value!.id);
    // 幂等键：重复登记同一行不新增事件（recordLifeFactInTx 内部幂等命中）。
    await db.transaction((tx) async {
      await recorder(
        OrganismCommitmentSwitch.shadow,
      ).recordLifeFactInTx(
        tx,
        ownerId: _owner,
        aiProfileId: _profile,
        record: second.value!,
      );
    });
    expect(await lifeEvents(), hasLength(2));
  });

  test('pilot 只对匹配实例采集；开关 off → 零事件', () async {
    await openGrant();
    // 不匹配实例 = off：零事件。
    final offInstance = engine(
      factRecorder: recorder(
        OrganismCommitmentSwitch.parse('pilot:other-owner:other-ai'),
      ),
    );
    expect((await offInstance.tick(AiId.parse(_profile))).isOk, isTrue);
    expect(await lifeEvents(), isEmpty);

    // 显式 off：零事件。
    final off = engine(
      factRecorder: recorder(OrganismCommitmentSwitch.off),
    );
    clock.advance(const Duration(seconds: 61));
    expect((await off.tick(AiId.parse(_profile))).isOk, isTrue);
    expect(await lifeEvents(), isEmpty);

    // 匹配 pilot：一条事件。
    final pilot = engine(
      factRecorder: recorder(
        OrganismCommitmentSwitch.parse('pilot:$_owner:$_profile'),
      ),
    );
    clock.advance(const Duration(seconds: 61));
    expect((await pilot.tick(AiId.parse(_profile))).isOk, isTrue);
    expect(await lifeEvents(), hasLength(1));
  });

  test('无授权 / 已撤权 → 零事件，心跳本身不受影响', () async {
    // 从未授权。
    final facts = engine(factRecorder: recorder(OrganismCommitmentSwitch.shadow));
    final first = await facts.tick(AiId.parse(_profile));
    expect(first.isOk, isTrue, reason: '${first.failureOrNull}');
    expect(await lifeEvents(), isEmpty);

    // 授权后撤权：同样零事件。
    final revision = await openGrant();
    await revokeGrant(revision);
    clock.advance(const Duration(seconds: 61));
    final second = await facts.tick(AiId.parse(_profile));
    expect(second.isOk, isTrue, reason: '${second.failureOrNull}');
    expect(second.value, isNotNull, reason: '撤权只影响采集，不影响生活心跳行');
    expect(await lifeEvents(), isEmpty);
  });

  test('gap 行同样登记为 life.gap 事件（开关打开且有授权时）', () async {
    await openGrant();
    final facts = engine(factRecorder: recorder(OrganismCommitmentSwitch.shadow));
    expect((await facts.tick(AiId.parse(_profile))).value, isNotNull);
    clock.advance(const Duration(minutes: 10));
    final gap = await facts.tick(AiId.parse(_profile));
    expect(gap.value!.kind, LifeRecordKind.gap);
    final events = await lifeEvents();
    expect(events, hasLength(2));
    expect(events.last.kind, 'life.gap');
    expect(events.last.stableSourceId, gap.value!.id);
    expect(events.last.instanceSeq, 2);
  });

  test('连续心跳不再写任何 persona revision（LifePersonaSync 只读）', () async {
    final revision = await openGrant();
    expect(revision, greaterThanOrEqualTo(1));
    final persona = SqlitePersonaService.forOwner(
      ownerId: _owner,
      actorAccountId: _owner,
      database: db,
      cipher: cipher,
      clock: clock,
    );
    final initialized = await persona.initialize(
      AiId.parse(_profile),
      initial: PersonaLayers(
        p0: const {'名字': '鲸言'},
        p1: const {'口吻': '简短自然'},
        p2: const {'偏好': '喜欢下雨天'},
      ),
    );
    expect(initialized.isOk, isTrue, reason: '${initialized.failureOrNull}');
    final facts = engine(factRecorder: recorder(OrganismCommitmentSwitch.shadow));
    final first = await facts.tick(AiId.parse(_profile));
    expect(first.value, isNotNull);
    clock.advance(const Duration(seconds: 61));
    final second = await facts.tick(AiId.parse(_profile));
    expect(second.value, isNotNull);

    final history = await persona.history(AiId.parse(_profile));
    expect(
      history.value,
      hasLength(1),
      reason: '初始化之后不再出现任何心跳写入的人格修订',
    );
    final card = (await persona.current(AiId.parse(_profile))).value;
    expect(card.version, 1);
    // 存储层 P2 只有人工写过的偏好；动态短期键完全不落库。
    expect(card.layers.p2, {'偏好': '喜欢下雨天'});
    // 心跳事件本身正常采集。
    expect(await lifeEvents(), hasLength(2));
  });

  test('投影：窗口内最新活动给出心情/能量/关注话题；超窗或只有 gap 为未知', () async {
    final now = DateTime.utc(2026, 12, 24, 12);
    final fresh = OrganismEvent(
      id: 1,
      ownerId: _owner,
      aiProfileId: _profile,
      sourceDomain: 'life',
      stableSourceId: 'activity_a',
      sourceRevision: 1,
      kind: 'life.activity',
      occurredAt: now.subtract(const Duration(minutes: 20)).toIso8601String(),
      receivedAt: now.toIso8601String(),
      instanceSeq: 1,
      evidenceLevel: 'host_decision',
      audience: 'owner_private',
      authEpoch: 1,
      payload: const {'activity': '看书', 'mood': '专注', 'energy': 72},
    );
    final facts = replayLifeFacts([fresh]);
    expect(facts, hasLength(1));
    final projected = projectLifeShortTerm(facts: facts, observedAt: now);
    expect(projected['当前心情'], '专注');
    expect(projected['能量'], '72');
    expect(projected['近期关注话题'], '看书');
    expect(projected.containsKey('当前所在'), isFalse);

    // 超出有效期（初始标定 30 分钟）：未知，不编造。
    final stale = projectLifeShortTerm(
      facts: facts,
      observedAt: now.add(const Duration(minutes: 31)),
    );
    expect(stale, isEmpty);

    // 只有 gap：什么都不改变，短期状态未知。
    final gapEvent = OrganismEvent(
      id: 2,
      ownerId: _owner,
      aiProfileId: _profile,
      sourceDomain: 'life',
      stableSourceId: 'gap_a',
      sourceRevision: 1,
      kind: 'life.gap',
      occurredAt: now.toIso8601String(),
      receivedAt: now.toIso8601String(),
      instanceSeq: 2,
      evidenceLevel: 'host_decision',
      audience: 'owner_private',
      authEpoch: 1,
      payload: const {},
    );
    final gapOnly = replayLifeFacts([gapEvent]);
    expect(projectLifeShortTerm(facts: gapOnly, observedAt: now), isEmpty);
    // gap 不遮蔽更早的新鲜事实；窗口内仍以最新活动为准。
    final mixed = projectLifeShortTerm(
      facts: replayLifeFacts([fresh, gapEvent]),
      observedAt: now.add(const Duration(minutes: 10)),
    );
    expect(mixed['当前心情'], '专注');
  });

  test('LifePersonaSync.projectedShortTerm：账本重放 + 固定时钟，零模型零消息', () async {
    await openGrant();
    final facts = engine(factRecorder: recorder(OrganismCommitmentSwitch.shadow));
    expect((await facts.tick(AiId.parse(_profile))).value, isNotNull);
    final reader = sync();
    final projected = await reader.projectedShortTerm(
      ownerId: _owner,
      aiProfileId: _profile,
    );
    expect(projected['当前心情'], isNotNull);
    expect(projected['能量'], isNotNull);
    expect(projected['近期关注话题'], isNotNull);
    // 无世界快照端口：当前所在一律省略（未知不编造）。
    expect(projected.containsKey('当前所在'), isFalse);

    // 开关 off：空投影，即使账本里已有事件。
    final off = sync(OrganismCommitmentSwitch.off);
    expect(
      await off.projectedShortTerm(ownerId: _owner, aiProfileId: _profile),
      isEmpty,
    );
    // shadow：只登记事件、可重放，不注入提示（提示侧动态键保持未知）。
    final shadow = sync(OrganismCommitmentSwitch.shadow);
    expect(
      await shadow.projectedShortTerm(ownerId: _owner, aiProfileId: _profile),
      isEmpty,
    );
    // pilot 未匹配实例：按 off 处理。
    final otherPilot = sync(
      OrganismCommitmentSwitch.parse('pilot:other-owner:other-ai'),
    );
    expect(
      await otherPilot.projectedShortTerm(
        ownerId: _owner,
        aiProfileId: _profile,
      ),
      isEmpty,
    );

    // 撤权后：存量事件不许复活为投影（授权代次校验）。
    final events = await lifeEvents();
    expect(events.single.authEpoch, 1);
    await revokeGrant(1);
    final afterRevoke = await reader.projectedShortTerm(
      ownerId: _owner,
      aiProfileId: _profile,
    );
    expect(afterRevoke, isEmpty);
    // 重放是纯计算：宿主没有任何模型调用或消息发送接口挂在这条路径上，
    // 本测试内 model/message 设施不存在，可证明零调用。
  });

  test('环境变量：JINGYU_ORGANISM_LIFE_PROJECTION 原样读入并独立解析', () {
    final config = HostConfig.fromEnvironment({
      'JINGYU_DATA_DIR': 'unused',
      'JINGYU_ORGANISM_LIFE_PROJECTION': 'pilot:owner-1:profile-1',
      'JINGYU_ORGANISM_COMMITMENT_PROJECTION': 'off',
    });
    expect(config.organismLifeProjection, 'pilot:owner-1:profile-1');
    expect(
      OrganismCommitmentSwitch.parse(config.organismLifeProjection).mode,
      OrganismCommitmentMode.pilot,
    );
    // 约定域试点不自动扩展到生活域：commitment off 时 life 仍按其自身开关。
    expect(
      OrganismCommitmentSwitch.parse(config.organismCommitmentProjection).mode,
      OrganismCommitmentMode.off,
    );
    final defaults = HostConfig.fromEnvironment({'JINGYU_DATA_DIR': 'unused'});
    expect(defaults.organismLifeProjection, isNull);
  });

  // ---------------------------------------------------------------------------
  // 旧卡动态键过滤 + 投影注入：raw-JSON 回退与结构化组装两条提示路径
  // ---------------------------------------------------------------------------

  const oldMood = 'OLD_MOOD_SENTINEL';
  const oldEnergy = 'OLD_ENERGY_SENTINEL';
  const oldTopic = 'OLD_TOPIC_SENTINEL';
  const oldLocation = 'OLD_LOCATION_SENTINEL';
  const preference = 'PREFERENCE_KEEP_SENTINEL';

  Future<String> seedOldCard() async {
    final revision = await openGrant();
    expect(revision, greaterThanOrEqualTo(1));
    final persona = SqlitePersonaService.forOwner(
      ownerId: _owner,
      actorAccountId: _owner,
      database: db,
      cipher: cipher,
      clock: clock,
    );
    final initialized = await persona.initialize(
      AiId.parse(_profile),
      initial: PersonaLayers(
        p0: const {'名字': 'Nora'},
        p1: const {'口吻': '温和'},
        p2: const {
          '当前心情': oldMood,
          '能量': oldEnergy,
          '近期关注话题': oldTopic,
          '当前所在': oldLocation,
          '偏好': preference,
        },
      ),
    );
    expect(initialized.isOk, isTrue, reason: '${initialized.failureOrNull}');
    final rows = await db.query(
      'SELECT conversation_id FROM owner_ai_direct_grants '
      'WHERE owner_account_id=? AND ai_profile_id=? AND enabled=1',
      [_owner, _profile],
    );
    return rows.single['conversation_id']! as String;
  }

  Future<void> recordFreshFocusedFact() async {
    final facts = LifeEngine.forOwner(
      ownerId: _owner,
      db: db,
      clock: clock,
      ruleSelector: (ai, now, previous) => const LifeState(
        activity: LifeActivity.reading,
        location: LifeLocation.home,
        energy: 70,
        mood: LifeMood.focused,
        presence: LifePresence.available,
        focus: 80,
      ),
      gapThreshold: const Duration(minutes: 5),
      factRecorder: recorder(OrganismCommitmentSwitch.shadow),
    );
    expect((await facts.tick(AiId.parse(_profile))).value, isNotNull);
  }

  test('raw-JSON 回退：旧卡动态键全部滤除、投影值进入、个人偏好保留', () async {
    final conversation = await seedOldCard();
    await recordFreshFocusedFact();
    final slot = ShortTermP2Slot()..reader = sync().projectedShortTerm;
    final prompts = <String>[];
    final facade = StatelessOwnerChat(
      db: db,
      cipher: cipher,
      clock: clock,
      shortTermP2: slot,
      chat:
          ({
            required ownerId,
            required ai,
            required turns,
            required requestId,
            required layer,
            required context,
            maxTokens,
            expectedProviderId,
            expectedModel,
          }) async {
            prompts.add(turns.first.content);
            return Ok(
              ChatCompletion(
                text: '答复',
                inputTokens: 2,
                outputTokens: 3,
                totalTokens: 5,
              ),
            );
          },
    );
    final result = await facade.chat(
      ownerId: _owner,
      ai: AiId.parse(_profile),
      conversationId: conversation,
      requestId: 'raw-projection-1',
      system: 'System.',
      input: '你好',
      expectedProviderId: 'provider',
      expectedModel: 'model',
      maxTokens: 32,
    );
    expect(result.isOk, isTrue, reason: '${result.failureOrNull}');
    final system = prompts.single;
    for (final sentinel in [oldMood, oldEnergy, oldTopic, oldLocation]) {
      expect(system.contains(sentinel), isFalse, reason: sentinel);
    }
    expect(system, contains('专注'));
    expect(system, contains('看书'));
    expect(system, contains('"能量":"70"'));
    expect(system, contains(preference));
    // 无世界快照：当前所在整体省略（未知不编造）。
    expect(system.contains('当前所在'), isFalse);

    // 无投影可注入时（开关 off）：动态键仍全部滤除，偏好仍保留。
    final offFacade = StatelessOwnerChat(
      db: db,
      cipher: cipher,
      clock: clock,
      chat:
          ({
            required ownerId,
            required ai,
            required turns,
            required requestId,
            required layer,
            required context,
            maxTokens,
            expectedProviderId,
            expectedModel,
          }) async {
            prompts.add(turns.first.content);
            return Ok(
              ChatCompletion(
                text: '答复',
                inputTokens: 2,
                outputTokens: 3,
                totalTokens: 5,
              ),
            );
          },
    );
    final off = await offFacade.chat(
      ownerId: _owner,
      ai: AiId.parse(_profile),
      conversationId: conversation,
      requestId: 'raw-projection-2',
      system: 'System.',
      input: '你好',
      expectedProviderId: 'provider',
      expectedModel: 'model',
      maxTokens: 32,
    );
    expect(off.isOk, isTrue, reason: '${off.failureOrNull}');
    final offSystem = prompts.last;
    for (final sentinel in [
      oldMood,
      oldEnergy,
      oldTopic,
      oldLocation,
      '当前心情',
      '能量',
      '近期关注话题',
      '当前所在',
    ]) {
      expect(offSystem.contains(sentinel), isFalse, reason: sentinel);
    }
    expect(offSystem, contains(preference));
  });

  test('结构化组装：旧卡动态键滤除、投影值进入、偏好保留且不重复附加 JSON', () async {
    final conversation = await seedOldCard();
    await recordFreshFocusedFact();
    final slot = ShortTermP2Slot()..reader = sync().projectedShortTerm;
    final messages = SqliteMessageStore(
      database: db,
      cipher: cipher,
      clock: clock,
    );
    final capturedTurns = <ChatTurn>[];
    final chat = StatelessOwnerChat(
      db: db,
      cipher: cipher,
      clock: clock,
      shortTermP2: slot,
      chat:
          ({
            required ownerId,
            required ai,
            required turns,
            required requestId,
            required layer,
            required context,
            maxTokens,
            expectedProviderId,
            expectedModel,
          }) async {
            capturedTurns.addAll(turns);
            return Ok(
              ChatCompletion(
                text: '好的。',
                inputTokens: 2,
                outputTokens: 3,
                totalTokens: 5,
              ),
            );
          },
    );
    final observer = OwnerAiDirectReplyObserver(
      database: db,
      cipher: cipher,
      messages: messages,
      system: 'ENGINE RULES: reply as the persona.',
      maxTokens: 512,
      admitS1: (_) async => true,
      resolveBinding: (_) async => Ok(
        ResolvedBinding(
          ownerId: _owner,
          aiProfileId: AiId.parse(_profile),
          aiAccountId: AccountId.parse(_aiAccount),
          capability: ProviderCapability.chat,
          providerId: 'provider',
          model: 'model',
        ),
      ),
      chat: chat,
      replyDecision: OwnerReplyDecisionService.forHost(
        database: db,
        cipher: cipher,
        clock: clock,
        predictions: _AlwaysReplyPrediction(),
        mergeWait: false,
      ),
      shortTermP2: slot,
    );
    final source = await db.transaction((tx) async {
      final appended = await messages.appendInTransaction(
        tx,
        conversationId: conversation,
        senderId: _owner,
        clientMsgId: 'structured-projection-1',
        kind: MessageKind.text,
        body: const {'text': '为什么这样？'},
      );
      final grant = await OwnerAiDirectConsent.resolveInTx(
        tx,
        ownerAccountId: _owner,
        conversationId: conversation,
      );
      await tx.execute(
        'INSERT INTO owner_ai_direct_sources VALUES(?,?,?,?,?,?)',
        [
          appended.value.message.messageId,
          grant!.ownerAccountId,
          grant.aiProfileId,
          grant.aiAccountId,
          grant.conversationId,
          grant.revision,
        ],
      );
      return appended.value.message;
    });
    await observer.onAccepted(source);
    expect(capturedTurns, isNotEmpty);
    final system = capturedTurns.first.content;
    for (final sentinel in [oldMood, oldEnergy, oldTopic, oldLocation]) {
      expect(system.contains(sentinel), isFalse, reason: sentinel);
    }
    expect(system, contains('当前心情：专注'));
    expect(system, contains('能量：70'));
    expect(system, contains('近期关注话题：看书'));
    expect(system, contains(preference));
    expect(system.contains('当前所在'), isFalse);
    expect(system.contains('Saved persona (JSON)'), isFalse);
  });
}

final class _AlwaysReplyPrediction implements ReplyPredictionSource {
  @override
  Future<ReplyPrediction?> predict({
    required String ownerId,
    required AiId ai,
    required String conversationId,
    required String requestId,
    required String text,
    List<String> recentLines = const [],
  }) async => const ReplyPrediction(shouldReply: true, mood: '平静');
}
