/// PR-3B：承诺候选提取与确认、边界与意愿账、她自己的承诺、撤回与恢复。
///
/// 真实 SQLite（defaultMigrationPlan）+ 真实 AES 列加密 + 固定时钟 + 真实授权。
/// 覆盖 GPT 2026-12-26 00:31 批准的阻断验收：授权隔离、版本绑定、否定/假设/
/// 引用/试探/歧义不形成候选、重复与并发确认只一条、撤回与恢复、边界决策、
/// 承诺状态机、删除水位与旧备份不复活、公开输入不泄漏私密经历。
library;

import 'dart:convert';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/ai/companion/companion_support.dart';
import 'package:jingyu_host/src/ai/organism/organism_events.dart';
import 'package:jingyu_host/src/ai/organism/organism_initiative_ledger.dart';
import 'package:jingyu_host/src/ai/organism/organism_initiative_models.dart';
import 'package:jingyu_host/src/composition/migration_plan.dart';
import 'package:jingyu_host/src/social/owner_ai_direct_consent.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
import 'package:jingyu_host/src/storage/database.dart';
import 'package:jingyu_host/src/storage/delete_watermark.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:test/test.dart';

const _owner = 'ini-owner';
const _ai = 'ini-ai';
const _profile = 'ini-profile';
const _otherOwner = 'ini-other-owner';
const _otherAi = 'ini-other-ai';
const _otherProfile = 'ini-other-profile';
const _pilot = 'pilot:$_owner:$_profile';

Future<void> _seedAccount(Database db, String id, String kind) => db.execute(
  'INSERT OR IGNORE INTO account VALUES (?, ?, ?, 0, 0, ?, 0, 0)',
  [id, id, kind, (kind == 'ai' ? null : 'fixture')],
);

final class _InitiativeHarness {
  _InitiativeHarness(this.db, this.clock, this.cipher);

  final SqliteDatabase db;
  final FakeClock clock;
  final AesGcmColumnCipher cipher;

  OrganismInitiativeLedger ledger({String switchValue = _pilot}) =>
      OrganismInitiativeLedger(
        database: db,
        cipher: cipher,
        clock: clock,
        config: OrganismBoundaryWillSwitch.parse(switchValue),
      );

  Future<int> openGrant({
    String owner = _owner,
    String profile = _profile,
  }) async {
    final opened = await OwnerAiDirectConsent(
      database: db,
      clock: clock,
    ).open(ownerId: owner, aiProfileId: profile, expectedRevision: 0);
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

  Future<InitiativeCandidateOutcome> candidate(
    String text, {
    String messageId = 'msg-1',
    int messageRevision = 1,
    DateTime? occurredAt,
    String switchValue = _pilot,
    String audience = 'owner_private',
  }) async {
    final result = await ledger(switchValue: switchValue)
        .createCandidateFromMessage(
          ownerId: _owner,
          aiProfileId: _profile,
          messageId: messageId,
          text: text,
          occurredAt: occurredAt ?? clock.now().toUtc(),
          messageRevision: messageRevision,
          audience: audience,
        );
    expect(result.isOk, isTrue, reason: '${result.failureOrNull}');
    return result.value;
  }

  Future<List<Map<String, Object?>>> companionRows() => db.query(
    'SELECT * FROM companion_commitments WHERE owner_account_id=? AND ai_account_id=?',
    [_owner, _ai],
  );

  Future<List<OrganismEvent>> events([String? domain]) => OrganismEventStore(
    database: db,
    clock: clock,
  ).listEvents(ownerId: _owner, aiProfileId: _profile, sourceDomain: domain);
}

void main() {
  late SqliteDatabase db;
  late AesGcmColumnCipher cipher;
  late FakeClock clock;
  late _InitiativeHarness harness;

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
    harness = _InitiativeHarness(db, clock, cipher);
  });

  tearDown(() async {
    await db.close();
    cipher.dispose();
  });

  group('开关与授权隔离', () {
    test('off 零候选零事件；shadow 只观察不生成可生效候选；跨受众/撤权/跨实例零候选', () async {
      final off = await harness.candidate('明天下午三点面试', switchValue: 'off');
      expect(off.kind, 'skipped');
      expect(off.reason, 'switch_off');
      expect(await harness.companionRows(), isEmpty);
      expect(await harness.events(), isEmpty);

      await harness.openGrant();
      final shadow = await harness.candidate('明天下午三点面试', switchValue: 'shadow');
      expect(shadow.kind, 'observed');
      expect(await harness.companionRows(), isEmpty);
      final shadowEvents = await harness.events('commitment_candidate');
      expect(shadowEvents, hasLength(1));
      expect(shadowEvents.single.kind, 'commitment_candidate.observed');
      expect(
        shadowEvents.any((e) => e.kind == 'commitment_candidate.proposed'),
        isFalse,
      );

      final group = await harness.candidate('明天下午三点面试', audience: 'group');
      expect(group.kind, 'skipped');
      expect(group.reason, 'audience_not_allowed');
      expect(await harness.companionRows(), isEmpty);

      final mismatch = await harness.ledger().createCandidateFromMessage(
        ownerId: _owner,
        aiProfileId: _otherProfile,
        messageId: 'msg-x',
        text: '明天下午三点面试',
        occurredAt: clock.now().toUtc(),
      );
      expect(mismatch.valueOrNull!.kind, 'skipped');
      expect(mismatch.valueOrNull!.reason, 'instance_mismatch');
    });
  });

  group('确定性提取', () {
    test('正例：面试/复诊/聚餐的标题、时间、动作与幂等', () async {
      await harness.openGrant();
      final interview = await harness.candidate('明天下午三点面试');
      expect(interview.kind, 'proposed');
      expect(interview.actionKey, 'interview');
      expect(interview.candidateId, isNotNull);
      expect(interview.contentVersion, isNotEmpty);
      expect(interview.topicKey, isNotEmpty);
      final row = (await harness.companionRows()).single;
      expect(row['starts_at'], '2026-12-26T07:00:00.000Z');
      expect(row['status'], 'candidate');
      final title = cipher.decrypt(
        row['title']! as String,
        aad: companionAad('companion_commitments', 'title', [
          _owner,
          _ai,
          row['id']! as String,
        ]),
      );
      expect(title.valueOrNull, '面试');
      final eventPayload = (await harness.events(
        'commitment_candidate',
      )).singleWhere((e) => e.kind == 'commitment_candidate.proposed').payload;
      expect(eventPayload['contentVersion'], interview.contentVersion);
      expect(eventPayload['sourceMessageId'], 'msg-1');
      expect(eventPayload['sourceMessageRevision'], 1);
      expect(eventPayload.containsKey('quote'), isFalse);
      expect(
        jsonEncode(eventPayload).contains('明天下午三点面试'),
        isFalse,
        reason: '事件只保留引用与元数据，不保存原文',
      );

      final duplicate = await harness.candidate('明天下午三点面试');
      expect(duplicate.kind, 'duplicate');
      expect(duplicate.candidateId, interview.candidateId);
      expect(await harness.companionRows(), hasLength(1));
      expect(
        (await harness.events(
          'commitment_candidate',
        )).where((e) => e.kind == 'commitment_candidate.proposed'),
        hasLength(1),
      );

      final medical = await harness.candidate(
        '周四上午十点去医院复诊',
        messageId: 'msg-2',
      );
      expect(medical.kind, 'proposed');
      expect(medical.actionKey, 'medical');
      final medicalRow = (await harness.companionRows()).singleWhere(
        (row) => row['id'] == medical.candidateId,
      );
      expect(medicalRow['starts_at'], '2026-12-31T02:00:00.000Z');
      final medicalTitle = cipher.decrypt(
        medicalRow['title']! as String,
        aad: companionAad('companion_commitments', 'title', [
          _owner,
          _ai,
          medical.candidateId!,
        ]),
      );
      expect(medicalTitle.valueOrNull, '去医院复诊');

      final dinner = await harness.candidate(
        '12月30日晚上七点和朋友聚餐',
        messageId: 'msg-3',
      );
      expect(dinner.actionKey, 'meetup');
      final dinnerRow = (await harness.companionRows()).singleWhere(
        (row) => row['id'] == dinner.candidateId,
      );
      expect(dinnerRow['starts_at'], '2026-12-30T11:00:00.000Z');
      final dinnerTitle = cipher.decrypt(
        dinnerRow['title']! as String,
        aad: companionAad('companion_commitments', 'title', [
          _owner,
          _ai,
          dinner.candidateId!,
        ]),
      );
      expect(dinnerTitle.valueOrNull, '和朋友聚餐');
    });

    test('否定/假设/引用/第三人/试探/歧义/过去时不形成候选', () async {
      await harness.openGrant();
      final cases = <String, String>{
        '明天不去面试': 'negated',
        '如果明天下雨就不去面试': 'hypothetical',
        '他可能明天面试': 'tentative',
        '改天找时间聚聚': 'tentative',
        '他说周四下午开会': 'third_party_or_quoted',
        '你觉得我该不该去面试': 'ambiguous_question',
        '明天下午三点面试，但可能改期': 'tentative',
        '不要提醒我明天下午三点面试': 'negated',
        '昨天面试了': 'past_time',
      };
      for (final entry in cases.entries) {
        final outcome = await harness.candidate(
          entry.key,
          messageId: 'msg-${entry.key}',
        );
        expect(
          outcome.kind,
          'none',
          reason: '${entry.key} -> ${outcome.reason}',
        );
        expect(outcome.reason, entry.value, reason: entry.key);
      }
      final chitchat = await harness.candidate('今天天气不错', messageId: 'msg-chit');
      expect(chitchat.kind, 'short_term');
      expect(await harness.companionRows(), isEmpty);

      // 提醒语义（别忘记）仍形成候选。
      final reminder = await harness.candidate(
        '别忘记提醒我明天下午三点面试',
        messageId: 'msg-reminder',
      );
      expect(reminder.kind, 'proposed');
      expect(await harness.companionRows(), hasLength(1));
    });
  });

  group('候选版本绑定与确认', () {
    test('错误版本确认失败；正确版本确认；并发/重复确认只一条', () async {
      await harness.openGrant();
      final candidate = await harness.candidate('明天下午三点面试');
      final wrong = await harness.ledger().confirmCandidateVersion(
        ownerId: _owner,
        aiProfileId: _profile,
        candidateId: candidate.candidateId!,
        expectedVersion: 'stale-version',
        requestKey: 'confirm-wrong',
      );
      expect(wrong.isErr, isTrue);
      expect(wrong.failureOrNull!.message, contains('candidate_version_stale'));
      expect((await harness.companionRows()).single['status'], 'candidate');

      final confirmed = await harness.ledger().confirmCandidateVersion(
        ownerId: _owner,
        aiProfileId: _profile,
        candidateId: candidate.candidateId!,
        expectedVersion: candidate.contentVersion!,
        requestKey: 'confirm-1',
      );
      expect(confirmed.isOk, isTrue, reason: '${confirmed.failureOrNull}');
      expect(confirmed.value['status'], 'confirmed');
      expect((await harness.companionRows()).single['status'], 'confirmed');
      expect(
        await db.query(
          'SELECT reminder_kind FROM companion_commitment_reminders WHERE commitment_id=?',
          [candidate.candidateId],
        ),
        hasLength(2),
      );

      final duplicate = await harness.ledger().confirmCandidateVersion(
        ownerId: _owner,
        aiProfileId: _profile,
        candidateId: candidate.candidateId!,
        expectedVersion: candidate.contentVersion!,
        requestKey: 'confirm-1',
      );
      expect(duplicate.value['status'], 'duplicate');
      expect(
        (await harness.events(
          'commitment_candidate',
        )).where((e) => e.kind == 'commitment_candidate.confirmed'),
        hasLength(1),
      );

      final second = await harness.ledger().confirmCandidateVersion(
        ownerId: _owner,
        aiProfileId: _profile,
        candidateId: candidate.candidateId!,
        expectedVersion: candidate.contentVersion!,
        requestKey: 'confirm-2',
      );
      expect(second.isErr, isTrue);
      expect(second.failureOrNull!.message, contains('already decided'));
      expect(
        (await harness.events(
          'commitment_candidate',
        )).where((e) => e.kind == 'commitment_candidate.confirmed'),
        hasLength(1),
      );
    });

    test('候选更新与来源撤回使旧版本确认失效', () async {
      await harness.openGrant();
      final candidate = await harness.candidate('明天下午三点面试');
      await harness.ledger().supersedeCandidate(
        ownerId: _owner,
        aiProfileId: _profile,
        oldCandidateId: candidate.candidateId!,
        newCandidateId: 'new-candidate-1',
        newContentVersion: 'new-version-1',
      );
      final stale = await harness.ledger().confirmCandidateVersion(
        ownerId: _owner,
        aiProfileId: _profile,
        candidateId: candidate.candidateId!,
        expectedVersion: candidate.contentVersion!,
        requestKey: 'confirm-superseded',
      );
      expect(stale.isErr, isTrue);
      expect(stale.failureOrNull!.message, contains('candidate_superseded'));

      final other = await harness.candidate(
        '周四上午十点去医院复诊',
        messageId: 'msg-med',
      );
      final withdrawn = await harness.ledger().withdrawSource(
        ownerId: _owner,
        aiProfileId: _profile,
        domain: 'owner_message',
        stableId: 'msg-med',
      );
      expect(
        (withdrawn.value['affectedCandidates'] as List).cast<String>(),
        <String>[other.candidateId!],
      );
      final afterWithdraw = await harness.ledger().confirmCandidateVersion(
        ownerId: _owner,
        aiProfileId: _profile,
        candidateId: other.candidateId!,
        expectedVersion: other.contentVersion!,
        requestKey: 'confirm-withdrawn',
      );
      expect(afterWithdraw.isErr, isTrue);
      expect(
        afterWithdraw.failureOrNull!.message,
        contains('candidate_withdrawn'),
      );
      final projection = await harness.ledger().projectForInstance(
        ownerId: _owner,
        aiProfileId: _profile,
      );
      expect(
        projection.candidates
            .singleWhere((c) => c.id == other.candidateId)
            .state,
        'withdrawn',
      );
    });

    test('候选过期按现有 TTL 失效', () async {
      await harness.openGrant();
      final candidate = await harness.candidate('明天下午三点面试');
      clock.advance(const Duration(days: 8));
      final expired = await harness.ledger().confirmCandidateVersion(
        ownerId: _owner,
        aiProfileId: _profile,
        candidateId: candidate.candidateId!,
        expectedVersion: candidate.contentVersion!,
        requestKey: 'confirm-expired',
      );
      expect(expired.isErr, isTrue);
      expect(expired.failureOrNull!.message, contains('expired'));
    });
  });

  group('边界与意愿决策', () {
    test('refuse/defer/allow 与执行后果：真不做、真变短、真不打扰', () async {
      await harness.openGrant();
      final ledger = harness.ledger();
      final boundary = await ledger.setBoundary(
        ownerId: _owner,
        aiProfileId: _profile,
        actionKey: 'proactive_contact',
        mode: 'refuse',
        sourceMessageId: 'msg-b1',
      );
      expect(boundary.valueOrNull!.version, 1);
      final decision = await ledger.decideForInstance(
        ownerId: _owner,
        aiProfileId: _profile,
        actionKey: 'proactive_contact',
      );
      expect(decision.outcome, 'refuse');
      final execution = enforceInitiative(decision);
      expect(execution.execute, isFalse);
      expect(execution.suppressProactive, isTrue);
      expect(execution.shortenReply, isTrue);
      expect(execution.noDisturb, isTrue);

      final otherAction = await ledger.decideForInstance(
        ownerId: _owner,
        aiProfileId: _profile,
        actionKey: 'read_poem',
      );
      expect(otherAction.outcome, 'allow');
      expect(enforceInitiative(otherAction).execute, isTrue);

      final otherObject = await ledger.decideForInstance(
        ownerId: _owner,
        aiProfileId: _profile,
        actionKey: 'proactive_contact',
        objectKey: 'person:小周#coworker',
      );
      expect(otherObject.outcome, 'allow');

      final groupScope = await ledger.decideForInstance(
        ownerId: _owner,
        aiProfileId: _profile,
        actionKey: 'proactive_contact',
        scopeKey: 'group',
      );
      expect(groupScope.outcome, 'allow', reason: '群场景不混用私聊边界');

      // 暂缓到期只解除该项暂停；行动仍受授权约束。
      await ledger.setBoundary(
        ownerId: _owner,
        aiProfileId: _profile,
        actionKey: 'proactive_contact',
        mode: 'defer',
        validUntil: clock.now().toUtc().add(const Duration(hours: 1)),
        sourceMessageId: 'msg-b2',
      );
      final deferred = await ledger.decideForInstance(
        ownerId: _owner,
        aiProfileId: _profile,
        actionKey: 'proactive_contact',
      );
      expect(deferred.outcome, 'defer');
      expect(deferred.deferUntil, isNotNull);
      expect(enforceInitiative(deferred).execute, isFalse);
      clock.advance(const Duration(hours: 2));
      expect(
        (await ledger.decideForInstance(
          ownerId: _owner,
          aiProfileId: _profile,
          actionKey: 'proactive_contact',
        )).outcome,
        'allow',
      );

      // 主人解除边界。
      await ledger.revokeBoundary(
        ownerId: _owner,
        aiProfileId: _profile,
        key: boundary.valueOrNull!.key,
        sourceMessageId: 'msg-b3',
      );
      expect(
        (await ledger.decideForInstance(
          ownerId: _owner,
          aiProfileId: _profile,
          actionKey: 'proactive_contact',
        )).outcome,
        'allow',
      );
    });

    test('她的意愿：拒绝→新明确许可恢复；同 key 新版本来源重算', () async {
      await harness.openGrant();
      final ledger = harness.ledger();
      final will = await ledger.setWill(
        ownerId: _owner,
        aiProfileId: _profile,
        actionKey: 'read_poem',
        mode: 'refuse',
        sourceMessageId: 'ai-msg-w1',
      );
      expect(
        (await ledger.decideForInstance(
          ownerId: _owner,
          aiProfileId: _profile,
          actionKey: 'read_poem',
        )).outcome,
        'refuse',
      );
      await ledger.reinstateWill(
        ownerId: _owner,
        aiProfileId: _profile,
        key: will.valueOrNull!.key,
        sourceMessageId: 'msg-permit',
      );
      expect(
        (await ledger.decideForInstance(
          ownerId: _owner,
          aiProfileId: _profile,
          actionKey: 'read_poem',
        )).outcome,
        'allow',
      );

      // 同 key 新版本：最新来源仍有效则保持；撤回旧来源不误伤仍有效的新版本。
      await ledger.setWill(
        ownerId: _owner,
        aiProfileId: _profile,
        actionKey: 'read_poem',
        mode: 'defer',
        validUntil: clock.now().toUtc().add(const Duration(hours: 2)),
        sourceMessageId: 'ai-msg-w2',
      );
      await ledger.setWill(
        ownerId: _owner,
        aiProfileId: _profile,
        actionKey: 'read_poem',
        mode: 'defer',
        validUntil: clock.now().toUtc().add(const Duration(hours: 3)),
        sourceMessageId: 'ai-msg-w3',
      );
      await ledger.withdrawSource(
        ownerId: _owner,
        aiProfileId: _profile,
        domain: 'owner_message',
        stableId: 'ai-msg-w2',
      );
      expect(
        (await ledger.decideForInstance(
          ownerId: _owner,
          aiProfileId: _profile,
          actionKey: 'read_poem',
        )).outcome,
        'defer',
        reason: '旧版本来源撤回不影响仍有效的新版本',
      );
      await ledger.withdrawSource(
        ownerId: _owner,
        aiProfileId: _profile,
        domain: 'owner_message',
        stableId: 'ai-msg-w3',
      );
      expect(
        (await ledger.decideForInstance(
          ownerId: _owner,
          aiProfileId: _profile,
          actionKey: 'read_poem',
        )).outcome,
        'allow',
      );
    });

    test('跨人同名不混；撤权后 authorization_required', () async {
      await harness.openGrant();
      final ledger = harness.ledger();
      await ledger.setWill(
        ownerId: _owner,
        aiProfileId: _profile,
        actionKey: 'read_poem',
        objectKey: 'person:小周#coworker',
        mode: 'refuse',
        sourceMessageId: 'ai-msg-person',
      );
      expect(
        (await ledger.decideForInstance(
          ownerId: _owner,
          aiProfileId: _profile,
          actionKey: 'read_poem',
          objectKey: 'person:小周#coworker',
        )).outcome,
        'refuse',
      );
      expect(
        (await ledger.decideForInstance(
          ownerId: _owner,
          aiProfileId: _profile,
          actionKey: 'read_poem',
          objectKey: 'person:小周#neighbor',
        )).outcome,
        'allow',
      );
      await harness.revokeGrant(1);
      final revoked = await ledger.decideForInstance(
        ownerId: _owner,
        aiProfileId: _profile,
        actionKey: 'read_poem',
        objectKey: 'person:小周#coworker',
      );
      expect(revoked.outcome, 'authorization_required');
      expect(enforceInitiative(revoked).execute, isFalse);
      expect(enforceInitiative(revoked).noDisturb, isTrue);
      final projection = await ledger.projectForInstance(
        ownerId: _owner,
        aiProfileId: _profile,
      );
      expect(projection.candidates, isEmpty);
      expect(projection.wills, isEmpty);
    });
  });

  group('她自己的承诺', () {
    test('未发出零承诺；sent→todo；unknown→pending_review；重复回执不重复建待办', () async {
      await harness.openGrant();
      final ledger = harness.ledger();
      final unsent = await ledger.recordPromise(
        ownerId: _owner,
        aiProfileId: _profile,
        messageId: 'ai-msg-unsent',
        text: '我明天下午三点提醒你面试',
        occurredAt: clock.now().toUtc(),
        deliveryEvidence: 'unsent',
      );
      expect(unsent.valueOrNull!.reason, 'unsent_reply');
      expect(
        (await ledger.projectForInstance(
          ownerId: _owner,
          aiProfileId: _profile,
        )).promises,
        isEmpty,
      );

      final sent = await ledger.recordPromise(
        ownerId: _owner,
        aiProfileId: _profile,
        messageId: 'ai-msg-1',
        text: '我明天下午三点提醒你面试',
        occurredAt: clock.now().toUtc(),
        deliveryEvidence: 'sent',
      );
      expect(sent.valueOrNull!.state, 'todo');
      final duplicate = await ledger.recordPromise(
        ownerId: _owner,
        aiProfileId: _profile,
        messageId: 'ai-msg-1',
        text: '我明天下午三点提醒你面试',
        occurredAt: clock.now().toUtc(),
        deliveryEvidence: 'sent',
      );
      expect(duplicate.valueOrNull!.duplicate, isTrue);
      expect(
        (await ledger.projectForInstance(
          ownerId: _owner,
          aiProfileId: _profile,
        )).promises,
        hasLength(1),
      );

      final unknown = await ledger.recordPromise(
        ownerId: _owner,
        aiProfileId: _profile,
        messageId: 'ai-msg-2',
        text: '我明天下午三点提醒你面试',
        occurredAt: clock.now().toUtc(),
        deliveryEvidence: 'unknown',
      );
      expect(unknown.valueOrNull!.state, 'pending_review');

      final noPromise = await ledger.recordPromise(
        ownerId: _owner,
        aiProfileId: _profile,
        messageId: 'ai-msg-3',
        text: '今天天气不错',
        occurredAt: clock.now().toUtc(),
        deliveryEvidence: 'sent',
      );
      expect(noPromise.valueOrNull!.reason, 'no_explicit_promise');
    });

    test('到期无回执待核不失信；明确失败才 failed；cancel/unknown 不失信', () async {
      await harness.openGrant();
      final ledger = harness.ledger();
      final made = await ledger.recordPromise(
        ownerId: _owner,
        aiProfileId: _profile,
        messageId: 'ai-msg-due',
        text: '我明天下午三点提醒你面试',
        occurredAt: clock.now().toUtc(),
        deliveryEvidence: 'sent',
        dueAt: clock.now().toUtc().subtract(const Duration(hours: 1)),
      );
      final promiseId = made.valueOrNull!.promiseId!;
      var promises = (await ledger.projectForInstance(
        ownerId: _owner,
        aiProfileId: _profile,
      )).promises;
      expect(promises.single.state, 'pending_review');
      expect(promises.single.state, isNot('failed'));

      await ledger.cancelPromise(
        ownerId: _owner,
        aiProfileId: _profile,
        promiseId: promiseId,
      );
      promises = (await ledger.projectForInstance(
        ownerId: _owner,
        aiProfileId: _profile,
      )).promises;
      expect(promises.single.state, 'cancelled');

      await ledger.failPromise(
        ownerId: _owner,
        aiProfileId: _profile,
        promiseId: promiseId,
        reasonCode: 'explicit_failure',
      );
      promises = (await ledger.projectForInstance(
        ownerId: _owner,
        aiProfileId: _profile,
      )).promises;
      expect(promises.single.state, 'failed');

      await ledger.markPromiseUnknown(
        ownerId: _owner,
        aiProfileId: _profile,
        promiseId: promiseId,
      );
      promises = (await ledger.projectForInstance(
        ownerId: _owner,
        aiProfileId: _profile,
      )).promises;
      expect(promises.single.state, 'unknown');
    });

    test('明确回执才能 fulfilled', () async {
      await harness.openGrant();
      final ledger = harness.ledger();
      final made = await ledger.recordPromise(
        ownerId: _owner,
        aiProfileId: _profile,
        messageId: 'ai-msg-fulfill',
        text: '我明天下午三点提醒你面试',
        occurredAt: clock.now().toUtc(),
        deliveryEvidence: 'sent',
      );
      final promiseId = made.valueOrNull!.promiseId!;
      await ledger.fulfillPromise(
        ownerId: _owner,
        aiProfileId: _profile,
        promiseId: promiseId,
        sourceMessageId: 'receipt-1',
      );
      final promises = (await ledger.projectForInstance(
        ownerId: _owner,
        aiProfileId: _profile,
      )).promises;
      expect(promises.single.state, 'fulfilled');
    });
  });

  group('撤回与删除水位', () {
    test('旧备份恢复先套墓碑：派生候选/边界/意愿/承诺不复活', () async {
      await harness.openGrant();
      final ledger = harness.ledger();
      final candidate = await harness.candidate(
        '明天下午三点面试',
        messageId: 'msg-del',
      );
      await ledger.setBoundary(
        ownerId: _owner,
        aiProfileId: _profile,
        actionKey: 'proactive_contact',
        mode: 'refuse',
        sourceMessageId: 'msg-del-boundary',
      );
      await ledger.setWill(
        ownerId: _owner,
        aiProfileId: _profile,
        actionKey: 'read_poem',
        mode: 'refuse',
        sourceMessageId: 'msg-del-will',
      );
      await ledger.recordPromise(
        ownerId: _owner,
        aiProfileId: _profile,
        messageId: 'msg-del-promise',
        text: '我明天下午三点提醒你面试',
        occurredAt: clock.now().toUtc(),
        deliveryEvidence: 'sent',
      );
      for (final stableId in <String>[
        'msg-del',
        'msg-del-boundary',
        'msg-del-will',
        'msg-del-promise',
      ]) {
        await ledger.withdrawSource(
          ownerId: _owner,
          aiProfileId: _profile,
          domain: 'owner_message',
          stableId: stableId,
        );
      }
      final liveProjection = await ledger.projectForInstance(
        ownerId: _owner,
        aiProfileId: _profile,
      );
      expect(
        liveProjection.candidates.every((c) => c.state != 'proposed'),
        isTrue,
      );
      expect(liveProjection.boundaries, isEmpty);
      expect(liveProjection.wills, isEmpty);
      expect(liveProjection.promises, isEmpty);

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
        final liveEvents = await OrganismEventStore(
          database: db,
          clock: clock,
        ).listEvents(ownerId: _owner, aiProfileId: _profile);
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
        final report = await replayDeleteWatermarks(
          live: db,
          restored: restored,
        );
        expect(report.tombstones, greaterThanOrEqualTo(4));
        final restoredLedger = OrganismInitiativeLedger(
          database: restored,
          cipher: cipher,
          clock: clock,
          config: OrganismBoundaryWillSwitch.parse(_pilot),
        );
        final restoredProjection = await restoredLedger.projectForInstance(
          ownerId: _owner,
          aiProfileId: _profile,
        );
        expect(
          restoredProjection.candidates.every((c) => c.state != 'proposed'),
          isTrue,
          reason: '旧备份恢复后，被删来源的候选不得复活',
        );
        expect(restoredProjection.boundaries, isEmpty);
        expect(restoredProjection.wills, isEmpty);
        expect(restoredProjection.promises, isEmpty);
        expect(candidate.candidateId, isNotNull);
      } finally {
        await restored.close();
      }
    });
  });
}
