@Timeout(Duration(seconds: 120))
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/jingyu_host.dart';
import 'package:jingyu_host/src/accounts/accounts_migrations.dart';
import 'package:jingyu_host/src/brain/owner_direct_admission.dart';
import 'package:jingyu_host/src/brain/owner_s1_dispatch.dart';
import 'package:jingyu_host/src/brain/router.dart';
import 'package:jingyu_host/src/composition/brain_modules.dart';
import 'package:jingyu_host/src/messages/message_dispatch.dart';
import 'package:jingyu_host/src/messages/messages_migrations.dart';
import 'package:jingyu_host/src/messages/sqlite_message_store.dart';
import 'package:jingyu_host/src/models/ai_identity.dart';
import 'package:jingyu_host/src/models/budget_timezone_migration.dart';
import 'package:jingyu_host/src/models/budget_gate.dart';
import 'package:jingyu_host/src/models/usage_accounting_migrations.dart';
import 'package:jingyu_host/src/models/usage_migrations.dart';
import 'package:jingyu_host/src/social/group_ai_migrations.dart';
import 'package:jingyu_host/src/social/private_conversation_migration.dart';
import 'package:jingyu_host/src/social/social_migrations.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
import 'package:jingyu_host/src/storage/database.dart';
import 'package:jingyu_host/src/storage/message_append_port.dart';
import 'package:jingyu_host/src/storage/migrations.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:test/test.dart';

import 'dispatch_idle_support.dart';

void main() {
  group('production host autonomous entry', () {
    late Directory dir;
    late Host host;
    late Database db;
    late HttpServer server;
    late HttpClient http;
    late String origin, token;
    final clock = FakeClock(DateTime.utc(2026, 11, 16, 12));

    Future<Map<String, Object?>> call(
      String method,
      String path, {
      Map<String, Object?>? body,
      int status = 200,
    }) async {
      final r = await http.openUrl(method, Uri.parse('$origin$path'));
      r.headers.contentType = ContentType.json;
      r.headers.set('authorization', 'Bearer $token');
      if (body != null) r.write(jsonEncode(body));
      final response = await r.close();
      final text = await utf8.decoder.bind(response).join();
      expect(response.statusCode, status, reason: text);
      return text.isEmpty
          ? {}
          : (jsonDecode(text) as Map).cast<String, Object?>();
    }

    Future<void> send(
      String id, {
      String text = '你好',
      Object? mention,
      bool included = false,
    }) async {
      await call(
        'POST',
        Routes.messages.replaceFirst('{conversationId}', 'group'),
        body: {
          'clientMsgId': id,
          'kind': 'text',
          'body': {'text': text, if (included) 'mentionAccountIds': mention},
        },
      );
    }

    Future<List<dynamic>> sync() async =>
        (await call(
              'GET',
              Routes.sync.replaceFirst('{conversationId}', 'group'),
            ))['messages']
            as List;

    Future<List<Map<String, Object?>>> admissions() =>
        db.query('SELECT * FROM group_ai_admissions ORDER BY id');

    setUp(() async {
      clock.set(DateTime.utc(2026, 11, 16, 12));
      dir = await Directory.systemTemp.createTemp('group-autonomous-host-');
      host = await buildHost(
        config: HostConfig(dataDir: dir.path),
        clock: clock,
      );
      db = host.registry.services.get<Database>();
      await db.execute(
        "INSERT INTO account VALUES('owner','Synthetic owner','human',1,0,'fixture',0,0)",
      );
      await db.execute(
        "INSERT INTO account VALUES('human','Synthetic human','human',0,0,'fixture',0,0)",
      );
      await db.execute(
        "INSERT INTO account VALUES('ai','Synthetic AI','ai',0,0,NULL,0,0)",
      );
      await db.execute("INSERT INTO ai_operator VALUES('ai','owner')");
      await db.execute("INSERT INTO ai_profile VALUES('profile','ai')");
      // AccountsDomain bearer tokens must be exactly 22 characters.
      token = 'abcdefghijklmnopqrstuv';
      await db.execute('INSERT INTO device VALUES(?,?,?,?,?,?)', [
        'device',
        'human',
        'synthetic',
        sha256.convert(utf8.encode(token)).toString(),
        clock.now().add(const Duration(hours: 1)).millisecondsSinceEpoch,
        clock.now().millisecondsSinceEpoch,
      ]);
      await db.execute('INSERT INTO refresh_token VALUES(?,?,?)', [
        'device',
        sha256.convert(utf8.encode('synthetic-refresh')).toString(),
        clock.now().add(const Duration(days: 1)).millisecondsSinceEpoch,
      ]);
      await db.execute(
        "INSERT INTO social_conversations VALUES('group','owner','Synthetic group','all',0)",
      );
      for (final member in ['owner', 'human', 'ai']) {
        await db.execute('INSERT INTO social_members VALUES(?,?,0,1)', [
          'group',
          member,
        ]);
      }
      // Autonomous interjection enabled, hosting off, 30s baseline, 600s gap.
      await db.execute(
        "INSERT INTO group_ai_settings VALUES('group',30000,1,10,1,600000,0,0)",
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
      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      origin = 'http://127.0.0.1:${server.port}';
      http = HttpClient();
      serve(server, host.pipeline);
    });

    tearDown(() async {
      http.close(force: true);
      await server.close(force: true);
      await host.shutdown();
      await dir.delete(recursive: true);
    });

    test(
      'unmentioned supported group text posts a real mentioned:false AI message',
      () async {
        await send('one');
        await waitForDispatchIdle(host);
        final messages = await sync();
        expect(messages.length, 2);
        expect(messages.last['senderId'], 'ai');
        expect(messages.last['body'], {
          'text': '你好呀',
          'source': 's1_autonomous',
          'activityRefs': [],
        });
        final rows = await admissions();
        expect(rows, hasLength(1));
        expect(rows.single['mentioned'], 0);
        expect(rows.single['ai_id'], 'ai');
        expect(rows.single['round_id'], messages.first['messageId']);
        // Rule-only interjection: no model call, no usage of any kind.
        expect(await db.query('SELECT * FROM usage_ledger'), isEmpty);
        expect(await db.query('SELECT * FROM usage_attempts'), isEmpty);
        // M1 lanes are registered for the AI message, not observer re-entry.
        final jobs = await db.query(
          'SELECT destination,origin,state FROM message_dispatch_jobs WHERE message_id=?',
          [messages.last['messageId']],
        );
        expect(jobs.map((j) => j['destination']).toSet(), {
          DispatchDestination.index,
          DispatchDestination.event,
          // R3/N2: push is an independent destination for group AI replies.
          DispatchDestination.push,
        });
        expect(jobs.every((j) => j['origin'] == MessageOrigin.groupAi), isTrue);
        expect(jobs.every((j) => j['state'] == 'done'), isTrue);
      },
    );

    test('autonomous disabled spends nothing', () async {
      await db.execute(
        "UPDATE group_ai_settings SET autonomous_interjection=0 WHERE group_id='group'",
      );
      await send('one');
      await waitForDispatchIdle(host);
      expect((await sync()).length, 1);
      expect(await admissions(), isEmpty);
      expect(await db.query('SELECT * FROM usage_attempts'), isEmpty);
    });

    test('mute denies autonomous interjection without spending', () async {
      await db.execute("INSERT INTO group_ai_mutes VALUES('group','ai',1)");
      await send('one');
      await waitForDispatchIdle(host);
      expect((await sync()).length, 1);
      expect(await admissions(), isEmpty);
    });

    test('daily cap denies autonomous interjection without spending', () async {
      await db.execute(
        "UPDATE group_ai_settings SET daily_cap=0 WHERE group_id='group'",
      );
      await send('one');
      await waitForDispatchIdle(host);
      expect((await sync()).length, 1);
      expect(await admissions(), isEmpty);
    });

    test(
      '600s group gap blocks the second interjection until the exact boundary',
      () async {
        await send('one');
        await waitForDispatchIdle(host);
        expect((await admissions()), hasLength(1));

        clock.advance(const Duration(seconds: 599));
        await send('two');
        await waitForDispatchIdle(host);
        expect((await admissions()), hasLength(1));
        expect((await sync()).where((m) => m['senderId'] == 'ai').length, 1);

        clock.advance(const Duration(seconds: 1));
        await send('three');
        await waitForDispatchIdle(host);
        final rows = await admissions();
        expect(rows, hasLength(2));
        expect(rows.every((r) => r['mentioned'] == 0), isTrue);
        expect((await sync()).where((m) => m['senderId'] == 'ai').length, 2);
      },
    );

    test(
      'S1 mention reply stays mentioned:true next to autonomous entry',
      () async {
        await send('one');
        await waitForDispatchIdle(host);
        clock.advance(const Duration(seconds: 30));
        await send('two', included: true, mention: ['ai']);
        await waitForDispatchIdle(host);
        final rows = await admissions();
        expect(rows, hasLength(2));
        expect(rows.map((r) => r['mentioned']), [0, 1]);
        final messages = await sync();
        expect(messages.last['body'], {
          'text': '你好呀',
          'source': 's1',
          'activityRefs': [],
        });
      },
    );

    test(
      'unsupported or complex unmentioned text does not interject',
      () async {
        await send('one', text: '任意未知长一点内容');
        await send('two', text: '你好，怎么做？');
        await waitForDispatchIdle(host);
        expect((await sync()).length, 2);
        expect(await admissions(), isEmpty);
      },
    );

    test(
      'a foreign mention never becomes an autonomous interjection',
      () async {
        // The messages API accepts at most one mention per text message.
        await send('one', included: true, mention: ['foreign']);
        await waitForDispatchIdle(host);
        expect((await sync()).length, 1);
        expect(await admissions(), isEmpty);
      },
    );
  });

  group('autonomous service boundary with real composition', () {
    late Directory dir;
    late SqliteDatabase db;
    late AesGcmColumnCipher cipher;
    late SqliteMessageStore store;
    late OwnerGroupInterjectionDispatch dispatch;
    late StoredMessage incoming;
    late OwnerDirectSource source;
    final clock = FakeClock(DateTime.utc(2026, 11, 16, 20));
    final reply = OutgoingPiece(text: '你好呀', source: 's1');
    var messageSerial = 0;

    String budgetDay() =>
        dayKey(clock.now().toUtc().add(const Duration(minutes: 480)));

    Future<void> insertAttempt({
      required String requestId,
      required String state,
    }) async {
      await db.execute(
        '''
INSERT INTO usage_attempts(
  owner_id,ai_id,request_id,request_digest,digest_version,capability,
  budget_layer,origin,executor,backend,started_at_utc,budget_day,
  offset_minutes,dispatch_state,state,revision)
VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)
''',
        [
          'owner',
          'profile',
          requestId,
          'digest-$requestId',
          'v1',
          'chatFast',
          'b1FastBrain',
          'group',
          'host',
          'cloud',
          clock.now().toUtc().toIso8601String(),
          budgetDay(),
          480,
          'finished',
          state,
          1,
        ],
      );
    }

    Future<int> aiMessageCount() async =>
        (await db.query(
              "SELECT COUNT(*) AS n FROM messages WHERE sender_id='ai'",
            )).single['n']!
            as int;

    setUp(() async {
      clock.set(DateTime.utc(2026, 11, 16, 20));
      messageSerial = 0;
      dir = await Directory.systemTemp.createTemp('group-autonomous-service-');
      db = await SqliteDatabase.open(
        '${dir.path}/host.sqlite',
        migrations: [
          ...allMigrations,
          ...accountsMigrations,
          ...messagesMigrations,
          ...socialMigrations,
          privateConversationMigration,
          aiIdentityMigration,
          groupAiMigration,
          ...usageMigrations,
          budgetTimezoneMigration,
          usageAccountingMigration,
        ],
      );
      cipher = AesGcmColumnCipher(List<int>.generate(32, (i) => i + 3));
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
        "INSERT INTO group_ai_settings VALUES('group',30000,1,10,1,600000,0,0)",
      );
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
      store = SqliteMessageStore(
        database: db,
        cipher: cipher,
        clock: clock,
        newId: () => 'message-${++messageSerial}',
      );
      final admission = OwnerDirectAdmission(
        database: db,
        socialLevel: ({required owner, required ai}) async => 'L1',
      );
      dispatch = composeGroupInterjection(
        database: db,
        clock: clock,
        messages: store,
        budgetGate: BudgetGate(database: db, clock: clock),
        admission: admission,
      );
      incoming = (await store.append(
        conversationId: 'group',
        senderId: 'human',
        clientMsgId: 'one',
        kind: MessageKind.text,
        body: {'text': '你好'},
      )).value.message;
      source = (
        messageId: incoming.messageId,
        conversationId: incoming.conversationId,
        senderId: incoming.senderId,
        seq: incoming.seq,
      );
    });

    tearDown(() async {
      cipher.dispose();
      await db.close();
      await dir.delete(recursive: true);
    });

    test(
      'duplicate dispatch/replay is idempotent: one message, one admission, no charge',
      () async {
        await dispatch.dispatch(source, reply);
        await dispatch.dispatch(source, reply);
        expect(await aiMessageCount(), 1);
        var rows = await db.query('SELECT * FROM group_ai_admissions');
        expect(rows, hasLength(1));
        expect(rows.single['mentioned'], 0);
        expect(await db.query('SELECT * FROM usage_attempts'), isEmpty);
        expect(await db.query('SELECT * FROM usage_ledger'), isEmpty);

        // Even after the gap/interval elapse, replaying the same source message
        // hits the idempotent append and never consumes a second slot.
        clock.advance(const Duration(seconds: 600));
        await dispatch.dispatch(source, reply);
        expect(await aiMessageCount(), 1);
        rows = await db.query('SELECT * FROM group_ai_admissions');
        expect(rows, hasLength(1));
      },
    );

    test(
      'simulated model attempt with unknown usage + failed append: success 0, attempt stays pending',
      () async {
        await insertAttempt(requestId: 'group-model-1', state: 'pendingReview');
        await db.execute(
          "CREATE TRIGGER reject_ai BEFORE INSERT ON messages WHEN NEW.sender_id='ai' BEGIN SELECT RAISE(ABORT,'synthetic failure'); END",
        );
        await expectLater(dispatch.dispatch(source, reply), throwsA(anything));
        expect(await aiMessageCount(), 0);
        expect(await db.query('SELECT * FROM group_ai_admissions'), isEmpty);
        final attempts = await db.query('SELECT * FROM usage_attempts');
        expect(attempts, hasLength(1));
        expect(attempts.single['state'], 'pendingReview');

        // Recovery commits the message but never rewrites or zeroes the attempt.
        await db.execute('DROP TRIGGER reject_ai');
        await dispatch.dispatch(source, reply);
        expect(await aiMessageCount(), 1);
        expect(
          await db.query('SELECT * FROM group_ai_admissions'),
          hasLength(1),
        );
        expect(await db.query('SELECT * FROM usage_attempts'), hasLength(1));
        expect(
          (await db.query('SELECT state FROM usage_attempts')).single['state'],
          'pendingReview',
        );
      },
    );

    test(
      'revoked after model call: success 0, settled usage is retained',
      () async {
        await insertAttempt(requestId: 'group-model-2', state: 'settled');
        await db.execute(
          "DELETE FROM social_members WHERE conversation_id='group' AND account_id='ai'",
        );
        await dispatch.dispatch(source, reply);
        expect(await aiMessageCount(), 0);
        expect(await db.query('SELECT * FROM group_ai_admissions'), isEmpty);
        final attempts = await db.query('SELECT * FROM usage_attempts');
        expect(attempts, hasLength(1));
        expect(attempts.single['state'], 'settled');
      },
    );

    test('gate denial spends no admission and creates no usage', () async {
      await db.execute(
        "UPDATE group_ai_settings SET daily_cap=0 WHERE group_id='group'",
      );
      await dispatch.dispatch(source, reply);
      expect(await aiMessageCount(), 0);
      expect(await db.query('SELECT * FROM group_ai_admissions'), isEmpty);
      expect(await db.query('SELECT * FROM usage_attempts'), isEmpty);
      expect(await db.query('SELECT * FROM usage_ledger'), isEmpty);
    });
  });
}
