import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/jingyu_host.dart';
import 'package:jingyu_host/src/ai/life/owner_model_proactive.dart';
import 'package:jingyu_host/src/ai/life/proactive_history.dart';
import 'package:jingyu_host/src/ai/life/proactive_life_context.dart';
import 'package:jingyu_host/src/messages/sqlite_message_store.dart';
import 'package:jingyu_host/src/models/model_gateway.dart';
import 'package:jingyu_host/src/models/openai_chat_adapter.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:jingyu_host/src/storage/storage_module.dart';
import 'package:test/test.dart';

const _owner = 'owner';
const _other = 'other';
const _ai = 'ai';
const _profile = 'profile';
const _conversation = 'owner-ai-direct-conversation';

void main() {
  late Directory directory;
  late SqliteDatabase db;
  late FakeClock clock;
  late AesGcmColumnCipher cipher;
  late ProactiveHistoryStore history;
  late OwnerModelProactive proactive;
  late String token;
  final ai = AiId.parse(_profile);

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('proactive-v2-');
    clock = FakeClock(DateTime.utc(2026, 1, 2, 9));
    final config = HostConfig(dataDir: directory.path);
    final storage = defaultModules(
      config,
      clock,
    ).whereType<StorageModule>().single;
    db = await SqliteDatabase.open(
      storage.databasePath,
      migrations: storage.migrations,
    );
    cipher = AesGcmColumnCipher(List.generate(32, (i) => 31 - i));
    token = base64UrlEncode(
      List<int>.generate(16, (i) => i + 1),
    ).replaceAll('=', '');
    for (final id in [_owner, _other, _ai]) {
      await db.execute(
        '''INSERT INTO account
(id,display_name,kind,is_admin,disabled,password_hash,failed_passwords,locked_until)
VALUES (?,?,?,0,0,?,0,0)''',
        [id, id, id == _ai ? 'ai' : 'human', id == _ai ? null : 'fixture'],
      );
    }
    await db.execute("INSERT INTO ai_operator VALUES (?,?)", [_ai, _owner]);
    await db.execute("INSERT INTO ai_profile VALUES (?,?)", [_profile, _ai]);
    final expires = clock
        .now()
        .add(const Duration(days: 30))
        .millisecondsSinceEpoch;
    final hash = sha256.convert(utf8.encode(token)).toString();
    await db.execute('INSERT INTO device VALUES(?,?,?,?,?,?)', [
      'owner-device',
      _owner,
      'Test device',
      hash,
      expires,
      clock.now().millisecondsSinceEpoch,
    ]);
    await db.execute('INSERT INTO refresh_token VALUES(?,?,?)', [
      'owner-device',
      sha256.convert(utf8.encode('refresh-$token')).toString(),
      expires,
    ]);
    // A configured-but-not-enabled row so self-adjust has a revision to work on.
    await db.execute(
      '''INSERT INTO owner_model_proactive
(owner_id,ai_profile_id,revision,local_minute,offset_minutes,quiet_start,quiet_end,interval_minutes,conversation_id,chat_revision,nominal_at,due_at,observed_through,daily_limit,changed_at,changed_by)
VALUES(?,?,1,540,0,1380,480,1440,?,1,?,?,?,3,?,?)''',
      [
        _owner,
        _profile,
        _conversation,
        clock.now().millisecondsSinceEpoch,
        clock.now().millisecondsSinceEpoch,
        clock.now().millisecondsSinceEpoch,
        clock.now().toIso8601String(),
        'owner',
      ],
    );
    history = ProactiveHistoryStore(database: db, cipher: cipher, clock: clock);
    proactive = OwnerModelProactive(
      database: db,
      messages: SqliteMessageStore(database: db, cipher: cipher, clock: clock),
      clock: clock,
      chat: _unusedChat,
      history: history,
    );
  });

  tearDown(() async {
    await db.close();
    await directory.delete(recursive: true);
  });

  test('她自改主动消息设置受护栏约束：每天1–3条、间隔60–1440、静默≥6h', () async {
    Future<FailureCode?> codeFor(Map<String, Object?> update) async {
      final result = await proactive.selfAdjust(
        owner: _owner,
        ai: ai,
        expectedRevision: 1,
        reason: '想调整一下',
        dailyLimit: update['dailyLimit'] as int?,
        intervalMinutes: update['intervalMinutes'] as int?,
        quietStartMinute: update['quietStartMinute'] as int?,
        quietEndMinute: update['quietEndMinute'] as int?,
        localMinute: update['localMinute'] as int?,
      );
      return result.failureOrNull?.code;
    }

    expect(await codeFor({'dailyLimit': 0}), FailureCode.invalidArgument);
    expect(await codeFor({'dailyLimit': 4}), FailureCode.invalidArgument);
    expect(await codeFor({'intervalMinutes': 59}), FailureCode.invalidArgument);
    expect(
      await codeFor({'intervalMinutes': 1441}),
      FailureCode.invalidArgument,
    );
    expect(await codeFor({'localMinute': 1440}), FailureCode.invalidArgument);
    expect(
      await codeFor({'quietStartMinute': 600, 'quietEndMinute': 660}),
      FailureCode.invalidArgument,
    );
    expect(
      await codeFor({'expectedRevisionIsStale': true}),
      isNull,
      reason: 'unknown fields are ignored, valid update still applies',
    );
    // The valid update above already advanced the revision: stale CAS conflicts.
    final stale = await proactive.selfAdjust(
      owner: _owner,
      ai: ai,
      expectedRevision: 1,
      reason: '晚了一步',
      dailyLimit: 2,
    );
    expect(stale.failureOrNull?.code, FailureCode.conflict);
  });

  test('她的自改写入 actor=self 历史，主人可回滚到历史 revision', () async {
    final adjusted = await proactive.selfAdjust(
      owner: _owner,
      ai: ai,
      expectedRevision: 1,
      reason: '想多一点白天的小消息',
      dailyLimit: 2,
      intervalMinutes: 60,
      localMinute: 600,
      quietStartMinute: 1320,
      quietEndMinute: 420,
    );
    expect(adjusted.isOk, isTrue);
    expect(adjusted.value['revision'], 2);
    expect(adjusted.value['actor'], 'self');
    expect(adjusted.value['dailyLimit'], 2);
    final row = (await db.query(
      'SELECT daily_limit,interval_minutes,local_minute,changed_by FROM owner_model_proactive',
    )).single;
    expect(row['daily_limit'], 2);
    expect(row['interval_minutes'], 60);
    expect(row['local_minute'], 600);
    expect(row['changed_by'], 'self');

    final caller = (owner: _owner, device: 'owner-device', bearer: token);
    final listed = await proactive.historySettings(caller, ai);
    final items = (listed.value['items']! as List).cast<Map<String, Object?>>();
    expect(items.length, 1);
    expect(items.single['actor'], 'self');
    expect(items.single['revision'], 2);
    expect(items.single['reason'], '想多一点白天的小消息');
    expect((items.single['before']! as Map)['localMinute'], 540);
    expect((items.single['after']! as Map)['localMinute'], 600);

    final reverted = await proactive.revert(
      caller,
      ai,
      targetRevision: 2,
      expectedRevision: 2,
    );
    expect(reverted.isOk, isTrue);
    expect(reverted.value['revision'], 3);
    expect(reverted.value['localMinute'], 600);
    expect(reverted.value['actor'], 'owner');
    final after = await proactive.historySettings(caller, ai);
    final afterItems = (after.value['items']! as List)
        .cast<Map<String, Object?>>();
    expect(afterItems.length, 2);
    expect(afterItems.first['actor'], 'owner');
    expect(afterItems.first['reason'], '回滚到版本 2');

    final conflict = await proactive.revert(
      caller,
      ai,
      targetRevision: 2,
      expectedRevision: 2,
    );
    expect(conflict.failureOrNull?.code, FailureCode.conflict);
    final missing = await proactive.revert(
      caller,
      ai,
      targetRevision: 99,
      expectedRevision: 3,
    );
    expect(missing.failureOrNull?.code, FailureCode.notFound);
    final unauth = await proactive.historySettings((
      owner: _owner,
      device: 'owner-device',
      bearer: 'wrong-token-wrong-len',
    ), ai);
    expect(unauth.failureOrNull?.code, FailureCode.unauthenticated);
    final otherCaller = await proactive.historySettings((
      owner: _other,
      device: 'owner-device',
      bearer: token,
    ), ai);
    expect(otherCaller.failureOrNull?.code, FailureCode.unauthenticated);
  });

  test('T2 取消未回停发：未回不再阻断，courtesyGate 只看授权/开关/等级', () async {
    final caller = (owner: _owner, device: 'owner-device', bearer: token);
    Future<void> send({
      required int seq,
      required DateTime at,
      String? sender,
    }) => db.execute(
      '''INSERT INTO messages
(message_id,conversation_id,seq,sender_id,client_msg_id,kind,body,sent_at)
VALUES(?,?,?,?,?,?,?,?)''',
      [
        'm$seq',
        _conversation,
        seq,
        sender ?? _ai,
        sender == null ? 'mp_$seq' : 'owner_$seq',
        'text',
        'encrypted-body',
        at.toIso8601String(),
      ],
    );

    expect((await proactive.courtesyGate(caller, ai)).value, isTrue);
    // Two silent days and an unanswered message today no longer block.
    await send(seq: 1, at: DateTime.utc(2025, 12, 31, 9));
    await send(seq: 2, at: DateTime.utc(2026, 1, 1, 9));
    await send(seq: 3, at: DateTime.utc(2026, 1, 2, 9));
    expect((await proactive.courtesyGate(caller, ai)).value, isTrue);
    // The owner reply does not change admission either.
    await send(seq: 4, at: DateTime.utc(2026, 1, 2, 9, 5), sender: _owner);
    expect((await proactive.courtesyGate(caller, ai)).value, isTrue);

    // Only the real permit gates still close it: global stop revokes the plan.
    final blocked = await proactive.stopSettings(
      caller,
      update: (expectedRevision: 0, blocked: true),
    );
    expect(blocked.isOk, isTrue);
    expect((await proactive.courtesyGate(caller, ai)).value, isFalse);
    await proactive.stopSettings(
      caller,
      update: (expectedRevision: 1, blocked: false),
    );
    // Lifting the stop revives nothing; a fresh reviewed plan is required.
    expect((await proactive.courtesyGate(caller, ai)).value, isFalse);
    await db.execute(
      "UPDATE owner_model_proactive SET conversation_id=?,chat_revision=1,nominal_at=0,due_at=0,offset_minutes=0 WHERE owner_id=? AND ai_profile_id=?",
      [_conversation, _owner, _profile],
    );
    expect((await proactive.courtesyGate(caller, ai)).value, isTrue);
    // Disabling the plan also closes it without touching history.
    await db.execute(
      'UPDATE owner_model_proactive SET conversation_id=NULL,chat_revision=NULL,nominal_at=NULL,due_at=NULL WHERE owner_id=? AND ai_profile_id=?',
      [_owner, _profile],
    );
    expect((await proactive.courtesyGate(caller, ai)).value, isFalse);
  });

  test('T2 取消自动降频：poll 不再写自改历史也不再改日限', () async {
    Future<void> send(int seq, DateTime at) => db.execute(
      '''INSERT INTO messages
(message_id,conversation_id,seq,sender_id,client_msg_id,kind,body,sent_at)
VALUES(?,?,?,?,?,?,?,?)''',
      [
        'm$seq',
        _conversation,
        seq,
        _ai,
        'mp_$seq',
        'text',
        'encrypted-body',
        at.toIso8601String(),
      ],
    );
    // Two unanswered local days (offset 0) and an enabled plan whose scan
    // window includes today's 09:00 point.
    await send(1, DateTime.utc(2025, 12, 31, 9));
    await send(2, DateTime.utc(2026, 1, 1, 9));
    await db.execute(
      'UPDATE owner_model_proactive SET observed_through=? WHERE owner_id=? AND ai_profile_id=?',
      [DateTime.utc(2026, 1, 1, 9).millisecondsSinceEpoch, _owner, _profile],
    );
    proactive.beginObservation();
    clock.set(DateTime.utc(2026, 1, 2, 9, 0, 5));
    await proactive.poll();
    final row = (await db.query(
      'SELECT revision,daily_limit,changed_by FROM owner_model_proactive',
    )).single;
    expect(row['revision'], 1);
    expect(row['daily_limit'], 3);
    expect(row['changed_by'], 'owner');
    expect((await history.history(_owner, ai)).value, isEmpty);
    // No grant/level exists in this fixture, so the reached slot ends as a
    // revoked terminal receipt and never produces a message.
    expect(await db.query('SELECT * FROM messages WHERE seq > 2'), isEmpty);
    expect(
      (await db.query(
        "SELECT state FROM proactive_receipts WHERE channel='model_proactive'",
      )).single['state'],
      'revoked',
    );
  });

  test('lifeContext 注入但当天无计划/无跟进时回退基础提示，不阻断发送', () async {
    OwnerModelProactive withLife(ProactiveLifeContext context) =>
        OwnerModelProactive(
          database: db,
          messages: SqliteMessageStore(
            database: db,
            cipher: cipher,
            clock: clock,
          ),
          clock: clock,
          chat: _unusedChat,
          history: history,
          lifeContext: context,
        );

    final empty = await withLife(
      const _NoLifeContext(),
    ).composeTurns(ownerId: _owner, ai: ai, now: clock.now());
    expect(empty.turns, hasLength(1));
    expect(empty.turns.single.role, 'system');
    expect(empty.turns.single.content, contains('简短主动问候'));
    expect(empty.turns.single.content, contains('不要编造事实'));
    expect(empty.turns.single.content, isNot(contains('今天她的事')));
    expect(empty.followupId, isNull);

    final scene = await withLife(
      const _SceneLifeContext(),
    ).composeTurns(ownerId: _owner, ai: ai, now: clock.now());
    expect(scene.turns.single.content, contains('今天她的事'));
    expect(scene.turns.single.content, contains('我在家里看书'));
    expect(scene.turns.single.content, contains('面试结果怎么样'));
    expect(scene.followupId, 'lf_1');
  });

  test('主动提示包含世界快照段（worldScene 注入，带措辞纪律）', () async {
    final proactive = OwnerModelProactive(
      database: db,
      messages: SqliteMessageStore(
        database: db,
        cipher: cipher,
        clock: clock,
      ),
      clock: clock,
      chat: _unusedChat,
      history: history,
      lifeContext: const _WorldSceneLifeContext(),
    );
    final turns = await proactive.composeTurns(
      ownerId: _owner,
      ai: ai,
      now: clock.now(),
    );
    expect(turns.turns.single.content, contains('今天她的事'));
    expect(turns.turns.single.content, contains('【世界快照'));
    expect(turns.turns.single.content, contains('措辞纪律'));
  });
}

final class _WorldSceneLifeContext implements ProactiveLifeContext {
  const _WorldSceneLifeContext();

  @override
  Future<ProactiveMessageContext?> contextFor({
    required String ownerId,
    required AiId ai,
    required DateTime now,
  }) async => const ProactiveMessageContext(
    planScene: '今天09:00左右，我在家里看书',
    worldScene: '【世界快照 asOf=2026-01-02T01:00:00Z】\n事实：家里有房间 客厅(room-1)。\n措辞纪律：未知不得补全。',
  );

  @override
  Future<void> markFollowupAsked({
    required String ownerId,
    required AiId ai,
    required String followupId,
  }) async {}
}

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
}) async => err(FailureCode.modelUnavailable, 'not used in this test');

final class _NoLifeContext implements ProactiveLifeContext {
  const _NoLifeContext();

  @override
  Future<ProactiveMessageContext?> contextFor({
    required String ownerId,
    required AiId ai,
    required DateTime now,
  }) async => null;

  @override
  Future<void> markFollowupAsked({
    required String ownerId,
    required AiId ai,
    required String followupId,
  }) async {}
}

final class _SceneLifeContext implements ProactiveLifeContext {
  const _SceneLifeContext();

  @override
  Future<ProactiveMessageContext?> contextFor({
    required String ownerId,
    required AiId ai,
    required DateTime now,
  }) async => const ProactiveMessageContext(
    planScene: '今天09:00左右，我在家里看书',
    followupWhat: '面试结果怎么样',
    followupId: 'lf_1',
  );

  @override
  Future<void> markFollowupAsked({
    required String ownerId,
    required AiId ai,
    required String followupId,
  }) async {}
}
