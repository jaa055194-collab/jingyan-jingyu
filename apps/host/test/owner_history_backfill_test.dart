import 'dart:convert';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_host/src/accounts/accounts_migrations.dart';
import 'package:jingyu_host/src/ai/history/owner_history_backfill.dart';
import 'package:jingyu_host/src/ai/history/owner_history_backfill_migration.dart';
import 'package:jingyu_host/src/ai/history/owner_history_backfill_module.dart';
import 'package:jingyu_host/src/ai/memory/memory_migrations.dart';
import 'package:jingyu_host/src/brain/owner_ai_direct_source_migration.dart';
import 'package:jingyu_host/src/brain/owner_reply_attempts_migration.dart';
import 'package:jingyu_host/src/messages/message_store.dart';
import 'package:jingyu_host/src/messages/messages_migrations.dart';
import 'package:jingyu_host/src/messages/sqlite_message_store.dart';
import 'package:jingyu_host/src/models/ai_identity.dart';
import 'package:jingyu_host/src/models/binding_migrations.dart';
import 'package:jingyu_host/src/models/models_migrations.dart';
import 'package:jingyu_host/src/social/friendship_migrations.dart';
import 'package:jingyu_host/src/social/owner_ai_direct_migration.dart';
import 'package:jingyu_host/src/social/private_conversation_migration.dart';
import 'package:jingyu_host/src/social/social_migrations.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
import 'package:jingyu_host/src/storage/migrations.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:test/test.dart';

const _owner = 'backfill-owner';
const _other = 'backfill-other';
const _ai = 'backfill-ai';
const _profile = 'backfill-profile';
const _conv = 'backfill-direct';
const _path = '/api/v1/ai-profiles/$_profile/owner-history-backfill';

void main() {
  late _Fixture f;
  setUp(() async => f = await _Fixture.create());
  tearDown(() async {
    await f.db.close();
  });

  test('default is unconfigured and reading writes no row', () async {
    final read = await f.service.status(owner: _owner, aiId: _profile);
    expect(read.isOk, isTrue, reason: read.failureOrNull?.message);
    expect(read.value, {
      'configured': false,
      'consumed': false,
      'revision': 0,
      'rangeDays': null,
      'maxMessages': null,
      'maxBytes': null,
      'createdAt': null,
      'consumedAt': null,
      'targetMatches': false,
    });
    expect(await f.db.query('SELECT * FROM owner_history_backfill'), isEmpty);
  });

  test('estimate excludes recalled, edited, group, third-party, T2 and images',
      () async {
    await f.pair(ownerText: 'old pair', aiText: 'old reply');
    f.clock.advance(const Duration(days: 40));
    await f.pair(ownerText: 'kept a', aiText: 'reply a');
    await f.pair(ownerText: 'kept b', aiText: 'reply b');
    final recalled = await f.pair(
      ownerText: 'recalled owner',
      aiText: 'recalled reply',
    );
    await f.store.recall(
      conversationId: _conv,
      messageId: recalled.owner.messageId,
      senderId: _owner,
    );
    final edited = await f.pair(
      ownerText: 'edited owner',
      aiText: 'edited reply',
    );
    await f.store.edit(
      conversationId: _conv,
      messageId: edited.owner.messageId,
      senderId: _owner,
      body: const {'text': 'edited owner v2'},
    );
    await f.pair(
      ownerText: 'image owner',
      aiText: 'image reply',
      ownerKind: MessageKind.image,
      ownerBody: const {'attachmentId': 'att-1'},
    );
    await f.pair(
      ownerText: 'group owner',
      aiText: 'group reply',
      conversationId: 'backfill-group',
      group: true,
    );
    final t2 = await f.pair(ownerText: 't2 owner', aiText: 't2 reply');
    await f.markT2(t2.owner.messageId);
    final thirdParty = await f.pair(
      ownerText: 'third-party owner',
      aiText: 'third-party reply',
    );
    await f.db.execute(
      'UPDATE owner_ai_direct_sources SET owner_account_id=? WHERE source_message_id=?',
      [_other, thirdParty.owner.messageId],
    );

    final all = await f.estimate(rangeDays: null);
    expect(all.isOk, isTrue, reason: all.failureOrNull?.message);
    expect(all.value['messages'], 6, reason: '3 valid pairs x2, old included');
    expect(all.value['rangeDays'], isNull);
    expect(all.value['magnitude'], isA<String>());
    expect((all.value['storedBytes'] as int), greaterThan(0));
    expect((all.value['approxBytes'] as int), greaterThan(0));

    final lastSeven = await f.estimate(rangeDays: 7);
    expect(lastSeven.isOk, isTrue,
        reason: lastSeven.failureOrNull?.message);
    expect(lastSeven.value['messages'], 4, reason: '2 recent pairs x2');
  });

  test('zero or omitted range needs explicit confirmation and stores NULL',
      () async {
    final denied = await f.service.create(
      owner: _owner,
      aiId: _profile,
      expectedRevision: 0,
      rangeDays: 0,
      maxMessages: 50,
      maxBytes: 4096,
    );
    expect(denied.failureOrNull?.code, FailureCode.invalidArgument);
    expect(await f.db.query('SELECT * FROM owner_history_backfill'), isEmpty);

    final created = await f.service.create(
      owner: _owner,
      aiId: _profile,
      expectedRevision: 0,
      rangeDays: 0,
      maxMessages: 50,
      maxBytes: 4096,
      confirmAllHistory: true,
    );
    expect(created.isOk, isTrue, reason: created.failureOrNull?.message);
    expect(created.value['configured'], isTrue);
    expect(created.value['rangeDays'], isNull);
    expect(created.value['maxMessages'], 50);
    expect(created.value['maxBytes'], 4096);
    expect(created.value['consumed'], false);
    final row = (await f.db.query('SELECT * FROM owner_history_backfill'))
        .single;
    expect(row['range_days'], isNull);
    expect(row['consumed'], 0);
  });

  test('create is CAS-bound and idempotent by request key', () async {
    final first = await f.service.create(
      owner: _owner,
      aiId: _profile,
      expectedRevision: 0,
      rangeDays: 7,
      maxMessages: 20,
      maxBytes: 2048,
      requestKey: 'req-1',
    );
    expect(first.isOk, isTrue, reason: first.failureOrNull?.message);
    expect(first.value['revision'], 1);

    final replay = await f.service.create(
      owner: _owner,
      aiId: _profile,
      expectedRevision: 0,
      rangeDays: 7,
      maxMessages: 20,
      maxBytes: 2048,
      requestKey: 'req-1',
    );
    expect(replay.isOk, isTrue, reason: replay.failureOrNull?.message);
    expect(replay.value['revision'], 1);
    expect(replay.value['idempotent'], isTrue);
    expect(
      (await f.db.query('SELECT * FROM owner_history_backfill')).length,
      1,
    );

    final conflicting = await f.service.create(
      owner: _owner,
      aiId: _profile,
      expectedRevision: 0,
      rangeDays: 30,
      maxMessages: 20,
      maxBytes: 2048,
      requestKey: 'req-1',
    );
    expect(conflicting.failureOrNull?.code, FailureCode.conflict);

    final stale = await f.service.create(
      owner: _owner,
      aiId: _profile,
      expectedRevision: 0,
      rangeDays: 30,
      maxMessages: 20,
      maxBytes: 2048,
    );
    expect(stale.failureOrNull?.code, FailureCode.conflict);

    final replaced = await f.service.create(
      owner: _owner,
      aiId: _profile,
      expectedRevision: 1,
      rangeDays: 30,
      maxMessages: 30,
      maxBytes: 3072,
    );
    expect(replaced.isOk, isTrue, reason: replaced.failureOrNull?.message);
    expect(replaced.value['revision'], 2);
    expect(replaced.value['rangeDays'], 30);
  });

  test('consume is one-time, idempotent and target-bound', () async {
    await f.createPending();
    final first = await f.service.consume(
      owner: _owner,
      aiId: _profile,
      expectedRevision: 1,
    );
    expect(first.isOk, isTrue, reason: first.failureOrNull?.message);
    expect(first.value['consumed'], isTrue);
    expect(first.value['revision'], 2);
    expect(first.value['consumedAt'], isNotNull);
    expect(first.value['alreadyConsumed'], isFalse);

    final replay = await f.service.consume(
      owner: _owner,
      aiId: _profile,
      expectedRevision: 2,
    );
    expect(replay.isOk, isTrue, reason: replay.failureOrNull?.message);
    expect(replay.value['consumed'], isTrue);
    expect(replay.value['revision'], 2, reason: 'replay must not bump revision');
    expect(replay.value['alreadyConsumed'], isTrue);

    // A new authorization can be created after the previous one was used.
    final again = await f.service.create(
      owner: _owner,
      aiId: _profile,
      expectedRevision: 2,
      rangeDays: 7,
      maxMessages: 10,
      maxBytes: 1024,
    );
    expect(again.isOk, isTrue, reason: again.failureOrNull?.message);
    expect(again.value['consumed'], false);
    await f.db.execute(
      "UPDATE providers SET base_url='https://192.0.2.9/v1' WHERE owner_id=? AND id='prov'",
      [_owner],
    );
    final stale = await f.service.consume(
      owner: _owner,
      aiId: _profile,
      expectedRevision: again.value['revision']! as int,
    );
    expect(stale.failureOrNull?.code, FailureCode.conflict);
  });

  test('revoke removes pending authorization and refuses consumed', () async {
    await f.createPending();
    final revoked = await f.service.revoke(
      owner: _owner,
      aiId: _profile,
      expectedRevision: 1,
    );
    expect(revoked.isOk, isTrue, reason: revoked.failureOrNull?.message);
    expect(revoked.value['revoked'], isTrue);
    expect(await f.db.query('SELECT * FROM owner_history_backfill'), isEmpty);

    final replay = await f.service.revoke(
      owner: _owner,
      aiId: _profile,
      expectedRevision: 2,
    );
    expect(replay.isOk, isTrue, reason: replay.failureOrNull?.message);
    expect(replay.value['revoked'], isTrue);

    await f.createPending();
    await f.service.consume(
      owner: _owner,
      aiId: _profile,
      expectedRevision: 1,
    );
    final consumed = await f.service.revoke(
      owner: _owner,
      aiId: _profile,
      expectedRevision: 2,
    );
    expect(consumed.failureOrNull?.code, FailureCode.conflict);
  });

  test('authorization never writes messages, memory or summaries', () async {
    final before = await f.counts();
    await f.estimate(rangeDays: 7);
    await f.createPending();
    await f.service.consume(
      owner: _owner,
      aiId: _profile,
      expectedRevision: 1,
    );
    final after = await f.counts();
    expect(after, before);

    final audit = await f.db.query(
      'SELECT * FROM audit_log WHERE action LIKE ?',
      ['owner_history_backfill.%'],
    );
    expect(audit.length, greaterThanOrEqualTo(2));
    expect(jsonEncode(audit), isNot(contains('kept a')));
    expect(jsonEncode(audit), isNot(contains('reply a')));
  });

  test('ai account id resolves, foreign owners are not found', () async {
    final byAccount = await f.service.status(owner: _owner, aiId: _ai);
    expect(byAccount.isOk, isTrue, reason: byAccount.failureOrNull?.message);
    final foreign = await f.service.status(owner: _other, aiId: _profile);
    expect(foreign.failureOrNull?.code, FailureCode.notFound);
    final unknown = await f.service.status(owner: _owner, aiId: 'missing-ai');
    expect(unknown.failureOrNull?.code, FailureCode.notFound);
  });

  test('HTTP route is owner-only, strict and CAS-bound', () async {
    final router = Router();
    OwnerHistoryBackfillModule(f.service, f.auth).mount(router);
    final pipeline = Pipeline(router: router, authenticate: f.auth);
    Future<HostResponse> call(
      String method,
      String path, {
      Object? body,
      String? actor = _owner,
    }) => pipeline.handle(
      HostRequest(
        method: method,
        path: path,
        body: body,
        headers: {
          if (actor != null) 'authorization': 'Bearer ${f.tokens[actor]}',
        },
      ),
    );

    expect((await call('GET', _path, actor: null)).status, 401);
    expect((await call('GET', _path, actor: _other)).status, 404);
    expect((await call('GET', _path, body: const {'a': 1})).status, 400);
    expect(
      (await call('POST', _path, body: const {'action': 'estimate'})).status,
      400,
    );
    final estimate = await call(
      'POST',
      _path,
      body: const {
        'action': 'estimate',
        'rangeDays': 7,
        'maxMessages': 50,
        'maxBytes': 4096,
      },
    );
    expect(estimate.status, 200);
    expect((estimate.json as Map)['messages'], 0);

    final create = await call(
      'POST',
      _path,
      body: const {
        'action': 'create',
        'expectedRevision': 0,
        'rangeDays': 7,
        'maxMessages': 50,
        'maxBytes': 4096,
      },
    );
    expect(create.status, 200);
    expect((create.json as Map)['configured'], true);
    expect((create.json as Map)['revision'], 1);

    expect(
      (await call(
        'POST',
        _path,
        body: const {
          'action': 'create',
          'expectedRevision': 0,
          'rangeDays': 7,
          'maxMessages': 50,
          'maxBytes': 4096,
        },
      )).status,
      409,
    );
    expect(
      (await call(
        'POST',
        _path,
        body: const {
          'action': 'revoke',
          'expectedRevision': 1,
          'extra': true,
        },
      )).status,
      400,
    );
    final revoke = await call(
      'POST',
      _path,
      body: const {'action': 'revoke', 'expectedRevision': 1},
    );
    expect(revoke.status, 200);
    expect((revoke.json as Map)['revoked'], true);
  });
}

final class _Pair {
  const _Pair(this.owner, this.ai);
  final StoredMessage owner;
  final StoredMessage ai;
}

final class _Fixture {
  _Fixture(this.db, this.cipher, this.clock, this.tokens);
  final SqliteDatabase db;
  final AesGcmColumnCipher cipher;
  final FakeClock clock;
  final Map<String, String> tokens;
  late SqliteMessageStore store;
  late OwnerHistoryBackfill service;
  int _seq = 0;

  static Future<_Fixture> create() async {
    final db = await SqliteDatabase.open(
      ':memory:',
      migrations: [
        ...allMigrations,
        ...accountsMigrations,
        ...messagesMigrations,
        ownerAiDirectSourceMigration,
        ownerReplyAttemptsMigration,
        ...socialMigrations,
        friendshipMigration,
        privateConversationMigration,
        ownerAiDirectMigration,
        ...modelsMigrations,
        aiIdentityMigration,
        bindingMigration,
        ...memoryMigrations,
        ownerHistoryBackfillMigration,
      ],
    );
    final cipher = AesGcmColumnCipher(List<int>.generate(32, (i) => i));
    final clock = FakeClock(DateTime.utc(2026, 11, 20, 9));
    final tokens = <String, String>{};

    for (final human in [_owner, _other]) {
      await db.execute(
        "INSERT INTO account VALUES(?,?,'human',0,0,'test-only',0,0)",
        [human, human],
      );
    }
    await db.execute("INSERT INTO account VALUES(?,?,'ai',0,0,NULL,0,0)", [
      _ai,
      'Backfill AI',
    ]);
    await db.execute('INSERT INTO ai_operator VALUES(?,?)', [_ai, _owner]);
    await db.execute('INSERT INTO ai_profile VALUES(?,?)', [_profile, _ai]);
    await db.execute(
      'INSERT INTO providers(owner_id,id,name,base_url,encrypted_key,key_mask,enabled,capabilities)'
      " VALUES(?,?,?,?,?,?,1,'[\"chat\"]')",
      [_owner, 'prov', 'Synthetic', 'https://192.0.2.1/v1', 'v1:test', '****'],
    );
    await db.execute(
      'INSERT INTO model_bindings(owner_id,ai_profile_id,capability,provider_id,model)'
      " VALUES(?,?,'chat',?,?)",
      [_owner, _profile, 'prov', 'fixture-model'],
    );

    final random = Random.secure();
    String hash(String raw) => sha256.convert(utf8.encode(raw)).toString();
    for (final actor in [_owner, _other]) {
      final token = base64UrlEncode(
        List.generate(16, (_) => random.nextInt(256)),
      ).replaceAll('=', '');
      tokens[actor] = token;
      final now = clock.now();
      final expires = now.add(const Duration(days: 30)).millisecondsSinceEpoch;
      await db.execute('INSERT INTO device VALUES(?,?,?,?,?,?)', [
        '$actor-device',
        actor,
        'Test device',
        hash(token),
        expires,
        now.millisecondsSinceEpoch,
      ]);
      await db.execute('INSERT INTO refresh_token VALUES(?,?,?)', [
        '$actor-device',
        hash('refresh-$token'),
        expires,
      ]);
    }

    final fixture = _Fixture(db, cipher, clock, tokens);
    fixture.store = SqliteMessageStore(
      database: db,
      cipher: cipher,
      clock: clock,
    );
    fixture.service = OwnerHistoryBackfill(
      database: db,
      clock: clock,
    );
    return fixture;
  }

  Future<Principal?> auth(HostRequest request) async {
    final header = request.headers['authorization'];
    if (header == null || !header.startsWith('Bearer ')) return null;
    final bearer = header.substring(7).trim();
    for (final entry in tokens.entries) {
      if (entry.value == bearer) {
        return Principal(accountId: entry.key, deviceId: '${entry.key}-device');
      }
    }
    return null;
  }

  Future<Result<Map<String, Object?>>> estimate({required int? rangeDays}) =>
      service.estimate(
        owner: _owner,
        aiId: _profile,
        rangeDays: rangeDays,
        maxMessages: 50,
        maxBytes: 4096,
      );

  Future<void> createPending() async {
    final created = await service.create(
      owner: _owner,
      aiId: _profile,
      expectedRevision: 0,
      rangeDays: 7,
      maxMessages: 50,
      maxBytes: 4096,
      requestKey: 'pending-1',
    );
    expect(created.isOk, isTrue, reason: created.failureOrNull?.message);
  }

  Future<_Pair> pair({
    required String ownerText,
    required String aiText,
    String conversationId = _conv,
    MessageKind ownerKind = MessageKind.text,
    Map<String, Object?>? ownerBody,
    bool group = false,
  }) async {
    _seq++;
    final suffix = '$_seq';
    if (group) {
      await db.execute(
        'INSERT OR IGNORE INTO social_conversations VALUES(?,?,?,?,?)',
        [conversationId, _owner, 'Group', 'all', 0],
      );
    }
    final ownerMessage = (await store.append(
      conversationId: conversationId,
      senderId: _owner,
      clientMsgId: 'c-$suffix',
      kind: ownerKind,
      body: ownerBody ?? {'text': ownerText},
    ))
        .value
        .message;
    final aiMessage = (await store.append(
      conversationId: conversationId,
      senderId: _ai,
      clientMsgId: 'r-$suffix',
      kind: MessageKind.text,
      body: {'text': aiText},
    ))
        .value
        .message;
    await db.execute(
      'INSERT INTO owner_ai_direct_sources(source_message_id,owner_account_id,ai_profile_id,ai_account_id,conversation_id,grant_revision)'
      ' VALUES(?,?,?,?,?,?)',
      [
        ownerMessage.messageId,
        _owner,
        _profile,
        _ai,
        conversationId,
        1,
      ],
    );
    await db.execute(
      'INSERT INTO owner_reply_attempts(source_message_id,ai_profile_id,owner_account_id,ai_account_id,conversation_id,grant_revision,request_id,status,reply_id)'
      " VALUES(?,?,?,?,?,?,?,'completed',?)",
      [
        ownerMessage.messageId,
        _profile,
        _owner,
        _ai,
        conversationId,
        1,
        'req-$suffix',
        aiMessage.messageId,
      ],
    );
    return _Pair(ownerMessage, aiMessage);
  }

  Future<void> markT2(String messageId) async {
    final aad = jsonEncode([_owner, _profile, 'private:$_profile:$_owner', 'm-t2']);
    await db.execute(
      '''INSERT INTO encrypted_memory
(id,owning_operator_id,ai_profile_id,source_account_id,about_account_id,
scope_key,tier,status,evidence,encrypted_body,created_at)
VALUES(?,?,?,?,?,?,?,?,?,?,?)''',
      [
        'm-t2',
        _owner,
        _profile,
        _owner,
        _owner,
        'private:$_profile:$_owner',
        't2',
        'active',
        'userStated',
        cipher.encrypt('private', aad: aad),
        clock.now().toUtc().toIso8601String(),
      ],
    );
    await db.execute(
      'INSERT INTO memory_source_messages VALUES(?,?)',
      ['m-t2', messageId],
    );
  }

  Future<Map<String, int>> counts() async {    Future<int> count(String table) async {
      return (await db.query('SELECT COUNT(*) AS n FROM $table')).single['n']!
          as int;
    }

    return {
      'messages': await count('messages'),
      'encrypted_memory': await count('encrypted_memory'),
      'memory_source_messages': await count('memory_source_messages'),
      'message_edits': await count('message_edits'),
    };
  }
}
