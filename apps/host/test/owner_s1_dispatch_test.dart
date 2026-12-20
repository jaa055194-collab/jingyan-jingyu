@Timeout(Duration(seconds: 120))
library;

import 'dart:convert';
import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/jingyu_host.dart';
import 'package:jingyu_host/src/ai/social_level/sqlite_social_level_store.dart';
import 'package:jingyu_host/src/brain/owner_direct_admission.dart';
import 'package:jingyu_host/src/brain/owner_s1_dispatch.dart';
import 'package:jingyu_host/src/brain/router.dart';
import 'package:jingyu_host/src/messages/blind_index.dart';
import 'package:jingyu_host/src/messages/sqlite_message_store.dart';
import 'package:jingyu_host/src/models/budget_gate.dart';
import 'package:jingyu_host/src/models/usage_meter.dart';
import 'package:jingyu_host/src/social/group_ai_policy.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
import 'package:jingyu_host/src/storage/database.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:test/test.dart';

void main() {
  late Directory dir;
  late Host host;
  late Database db;
  late MessageStore messages;
  late BlindIndexService blindIndex;
  late OwnerDirectAdmission admission;
  late BudgetGate budget;
  late OwnerS1Dispatch dispatch;
  late StoredMessage incoming;
  late OwnerDirectSource source;
  late OutgoingPiece reply;
  final clock = FakeClock(DateTime.utc(2026, 11, 16, 20));

  setUp(() async {
    clock.set(DateTime.utc(2026, 11, 16, 20));
    dir = await Directory.systemTemp.createTemp('owner-s1-dispatch-');
    host = await buildHost(
      config: HostConfig(dataDir: dir.path),
      clock: clock,
    );
    db = host.registry.services.get<Database>();
    messages = host.registry.services.get<MessageStore>();
    blindIndex = BlindIndexService(
      database: db,
      cipher: host.registry.services.get<ColumnCipher>(),
    );
    for (final row in [
      "INSERT INTO account VALUES('owner','Synthetic owner','human',1,0,'fixture',0,0)",
      "INSERT INTO account VALUES('human','Synthetic human','human',0,0,'fixture',0,0)",
      "INSERT INTO account VALUES('ai','Synthetic AI','ai',0,0,NULL,0,0)",
    ]) {
      await db.execute(row);
    }
    await db.execute("INSERT INTO ai_operator VALUES('ai','owner')");
    await db.execute("INSERT INTO ai_profile VALUES('profile','ai')");
    await db.execute(
      "INSERT INTO social_conversations VALUES('group','owner','Synthetic group','all',0)",
    );
    for (final member in ['owner', 'human', 'ai']) {
      await db.execute('INSERT INTO social_members VALUES(?,?,0,1)', [
        'group',
        member,
      ]);
    }
    await db.execute(
      "INSERT INTO group_ai_settings VALUES('group',30000,1,10,0,600000,0,0)",
    );
    await db.execute('INSERT INTO ai_social_levels VALUES(?,?,?,?)', [
      'owner',
      'profile',
      'L1',
      clock.now().toIso8601String(),
    ]);
    await db.execute(
      'INSERT INTO usage_budget(owner_id,ai_id,daily_tokens,layer_limits,capability_limits,offset_minutes) VALUES(?,?,?,?,?,?)',
      [
        'owner',
        'profile',
        '100',
        jsonEncode({for (final l in BudgetLayer.values) l.name: '0'}),
        jsonEncode({
          for (final c in [
            'chat',
            'chatFast',
            'vision',
            'imageGen',
            'tts',
            'asr',
            'embedding',
          ])
            c: c == 'chatFast' ? '100' : '0',
        }),
        480,
      ],
    );
    incoming = (await messages.append(
      conversationId: 'group',
      senderId: 'human',
      clientMsgId: 'one',
      kind: MessageKind.text,
      body: {'text': '你好', 'mentionAccountIds': ['ai']},
    )).value.message;
    source = (
      messageId: incoming.messageId,
      conversationId: incoming.conversationId,
      senderId: incoming.senderId,
      seq: incoming.seq,
    );
    reply = OutgoingPiece(text: '你好呀', source: 's1');
    final levels = SqliteSocialLevelStore(database: db, clock: clock);
    admission = OwnerDirectAdmission(
      database: db,
      socialLevel: ({required owner, required ai}) async {
        final result = await levels.get(owner: owner, ai: ai);
        return result.valueOrNull?.level?.wire;
      },
    );
    budget = BudgetGate(database: db, clock: clock);

    OwnerS1DispatchDependencies resolveAdapter() {
      return (
        resolve: admission.resolve,
        budget: budget.inspect,
        commitPost:
            ({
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
                database: db,
                clock: clock,
                budgetDay: (_) => day as BudgetDay,
              );
              final group = ConversationId.parse(conversationId);
              final store = messages as SqliteMessageStore;
              return db.transaction<S1AppendResult?>((tx) async {
                final gate = await policy.mayPostInTransaction(
                  tx,
                  group,
                  roundId: roundId,
                  mentioned: mentioned,
                );
                if (gate.isErr) return null;
                final appended = await store.appendInTransaction(
                  tx,
                  conversationId: conversationId,
                  senderId: actorAccountId,
                  clientMsgId: clientMsgId,
                  kind: MessageKind.text,
                  body: body,
                );
                if (appended.isErr) {
                  return (
                    ok: false,
                    duplicate: false,
                    messageId: null,
                    body: null,
                  );
                }
                if (appended.value.duplicate) {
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
                  throw StateError('S1 post admission changed before commit');
                }
                return (
                  ok: true,
                  duplicate: false,
                  messageId: appended.value.message.messageId,
                  body: appended.value.message.body,
                );
              });
            },
        indexMessage: blindIndex.indexMessage,
      );
    }

    dispatch = OwnerS1Dispatch(resolveAdapter());
  });

  tearDown(() async {
    await host.shutdown();
    await dir.delete(recursive: true);
  });


  test('dispatch appends and indexes one idempotent S1 reply', () async {
    await dispatch.dispatch(source, 'ai', reply);
    await dispatch.dispatch(source, 'ai', reply);

    final page = await messages.since(
      conversationId: 'group',
      afterSeq: 0,
      limit: 10,
    );
    expect(page.value.messages.length, 2);
    expect(page.value.messages.last.senderId, 'ai');
    expect(page.value.messages.last.body, {
      'text': '你好呀',
      'source': 's1',
      'activityRefs': [],
    });
    expect((await db.query('SELECT * FROM group_ai_admissions')).length, 1);
    expect((await db.query('SELECT * FROM message_search_tokens')).isNotEmpty, isTrue);
  });

  test('append failure spends no slot, leaves no message or index, and a retry admits exactly once', () async {
    await db.execute(
      "CREATE TRIGGER reject_ai BEFORE INSERT ON messages WHEN NEW.sender_id='ai' BEGIN SELECT RAISE(ABORT,'synthetic failure'); END",
    );

    await expectLater(dispatch.dispatch(source, 'ai', reply), throwsA(anything));

    expect(await db.query('SELECT * FROM group_ai_admissions'), isEmpty);
    expect(await messages.headSeq('group'), 1);
    expect((await messages.since(conversationId: 'group', afterSeq: 0, limit: 10)).value.messages.length, 1);
    expect(await db.query('SELECT * FROM message_search_tokens'), isEmpty);

    await db.execute('DROP TRIGGER reject_ai');
    await dispatch.dispatch(source, 'ai', reply);
    await dispatch.dispatch(source, 'ai', reply);

    expect((await db.query('SELECT * FROM group_ai_admissions')).length, 1);
    final page = await messages.since(
      conversationId: 'group',
      afterSeq: 0,
      limit: 10,
    );
    expect(page.value.messages.length, 2);
    expect(page.value.messages.last.senderId, 'ai');
    expect(page.value.messages.last.body, {
      'text': '你好呀',
      'source': 's1',
      'activityRefs': [],
    });
    expect(await db.query('SELECT * FROM message_search_tokens'), isNotEmpty);
  });

  test('best-effort index failure does not undo the S1 append', () async {
    await db.execute(
      "CREATE TRIGGER reject_index BEFORE INSERT ON message_search_tokens BEGIN SELECT RAISE(ABORT,'synthetic index failure'); END",
    );

    await dispatch.dispatch(source, 'ai', reply);

    final page = await messages.since(
      conversationId: 'group',
      afterSeq: 0,
      limit: 10,
    );
    expect(page.value.messages.length, 2);
    expect((await db.query('SELECT * FROM message_search_tokens')), isEmpty);
    expect((await db.query('SELECT * FROM group_ai_admissions')).length, 1);
  });

  test('duplicate dispatch stays one message and one slot when the round cap allows retries', () async {
    await db.execute(
      "UPDATE group_ai_settings SET max_per_round=2 WHERE group_id='group'",
    );

    await dispatch.dispatch(source, 'ai', reply);
    clock.advance(const Duration(seconds: 30));
    await dispatch.dispatch(source, 'ai', reply);

    final page = await messages.since(
      conversationId: 'group',
      afterSeq: 0,
      limit: 10,
    );
    expect(page.value.messages.where((m) => m.senderId == 'ai').length, 1);
    expect((await db.query('SELECT * FROM group_ai_admissions')).length, 1);
  });

  test('minimum interval still rejects a new round after a failed attempt recovers', () async {
    await db.execute(
      "CREATE TRIGGER reject_ai BEFORE INSERT ON messages WHEN NEW.sender_id='ai' BEGIN SELECT RAISE(ABORT,'synthetic failure'); END",
    );

    await expectLater(dispatch.dispatch(source, 'ai', reply), throwsA(anything));
    await db.execute('DROP TRIGGER reject_ai');
    await dispatch.dispatch(source, 'ai', reply);

    final second = (await messages.append(
      conversationId: 'group',
      senderId: 'human',
      clientMsgId: 'two',
      kind: MessageKind.text,
      body: {'text': '在吗', 'mentionAccountIds': ['ai']},
    )).value.message;
    final secondSource = (
      messageId: second.messageId,
      conversationId: second.conversationId,
      senderId: second.senderId,
      seq: second.seq,
    );

    clock.advance(const Duration(seconds: 29));
    await dispatch.dispatch(secondSource, 'ai', reply);
    expect((await db.query('SELECT * FROM group_ai_admissions')).length, 1);
    expect(
      (await messages.since(conversationId: 'group', afterSeq: 0, limit: 10)).value.messages.where((m) => m.senderId == 'ai').length,
      1,
    );

    clock.advance(const Duration(seconds: 1));
    await dispatch.dispatch(secondSource, 'ai', reply);
    expect((await db.query('SELECT * FROM group_ai_admissions')).length, 2);
    expect(
      (await messages.since(conversationId: 'group', afterSeq: 0, limit: 10)).value.messages.where((m) => m.senderId == 'ai').length,
      2,
    );
  });

  test('admission write failure rolls the appended message back', () async {
    await db.execute(
      "CREATE TRIGGER reject_admission BEFORE INSERT ON group_ai_admissions BEGIN SELECT RAISE(ABORT,'synthetic admission failure'); END",
    );

    await expectLater(dispatch.dispatch(source, 'ai', reply), throwsA(anything));

    expect(await db.query('SELECT * FROM group_ai_admissions'), isEmpty);
    expect(await messages.headSeq('group'), 1);
    expect((await messages.since(conversationId: 'group', afterSeq: 0, limit: 10)).value.messages.length, 1);
    expect(await db.query('SELECT * FROM message_search_tokens'), isEmpty);

    await db.execute('DROP TRIGGER reject_admission');
    await dispatch.dispatch(source, 'ai', reply);

    expect((await db.query('SELECT * FROM group_ai_admissions')).length, 1);
    expect((await messages.since(conversationId: 'group', afterSeq: 0, limit: 10)).value.messages.length, 2);
  });

  test('concurrent dispatches cannot exceed the daily cap', () async {
    await db.execute(
      "UPDATE group_ai_settings SET daily_cap=1 WHERE group_id='group'",
    );
    final second = (await messages.append(
      conversationId: 'group',
      senderId: 'human',
      clientMsgId: 'two',
      kind: MessageKind.text,
      body: {'text': '在吗', 'mentionAccountIds': ['ai']},
    )).value.message;
    final secondSource = (
      messageId: second.messageId,
      conversationId: second.conversationId,
      senderId: second.senderId,
      seq: second.seq,
    );

    await Future.wait([
      dispatch.dispatch(source, 'ai', reply),
      dispatch.dispatch(secondSource, 'ai', reply),
    ]);

    expect((await db.query('SELECT * FROM group_ai_admissions')).length, 1);
    final page = await messages.since(
      conversationId: 'group',
      afterSeq: 0,
      limit: 10,
    );
    expect(page.value.messages.where((m) => m.senderId == 'ai').length, 1);
  });

  test('a source changed between admission rechecks stops before consumption', () async {
    var first = true;
    final guarded = OwnerS1Dispatch((
      resolve: (incoming, target) async {
        if (first) {
          first = false;
          return admission.resolve(incoming, target);
        }
        await messages.edit(
          conversationId: incoming.conversationId,
          messageId: incoming.messageId,
          senderId: incoming.senderId,
          body: {'text': 'edited'},
        );
        return admission.resolve(incoming, target);
      },
      budget: budget.inspect,
      commitPost: dispatch.commitPost,
      indexMessage: dispatch.indexMessage,
    ));

    await guarded.dispatch(source, 'ai', reply);

    expect((await db.query('SELECT * FROM group_ai_admissions')), isEmpty);
    expect((await messages.since(conversationId: 'group', afterSeq: 0, limit: 10)).value.messages.length, 1);
  });
}
