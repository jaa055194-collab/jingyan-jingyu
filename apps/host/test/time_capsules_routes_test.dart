/// CR-02 时间胶囊认证 HTTP 路由测试：真实 AccountsDomain + DbAuthenticator +
/// Router/Pipeline（不依赖传输层），覆盖 401/404/400/409 与正常往返。
library;

import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/accounts/accounts_migrations.dart';
import 'package:jingyu_host/src/accounts/accounts_sql_store.dart';
import 'package:jingyu_host/src/accounts/db_authenticator.dart';
import 'package:jingyu_host/src/accounts/password_hasher.dart';
import 'package:jingyu_host/src/creative/capsules/time_capsule_service.dart';
import 'package:jingyu_host/src/creative/capsules/time_capsules_migration.dart';
import 'package:jingyu_host/src/creative/capsules/time_capsules_module.dart';
import 'package:jingyu_host/src/messages/messages_migrations.dart';
import 'package:jingyu_host/src/messages/sqlite_message_store.dart';
import 'package:jingyu_host/src/models/ai_identity.dart';
import 'package:jingyu_host/src/social/conversation_preferences_migration.dart';
import 'package:jingyu_host/src/social/friendship_migrations.dart';
import 'package:jingyu_host/src/social/owner_ai_direct_consent.dart';
import 'package:jingyu_host/src/social/owner_ai_direct_migration.dart';
import 'package:jingyu_host/src/social/private_conversation_migration.dart';
import 'package:jingyu_host/src/social/social_migrations.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
import 'package:jingyu_host/src/storage/migrations.dart';
import 'package:jingyu_host/src/storage/sqlite_audit_log.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:test/test.dart';

class _FastHasher extends PasswordHasher {
  @override
  Future<String> hashAsync(String value) async => 'test:$value';

  @override
  Future<bool> verifyAsync(String value, String encodedHash) async =>
      encodedHash == 'test:$value';
}

const _migrations = [
  ...allMigrations,
  ...accountsMigrations,
  ...messagesMigrations,
  ...socialMigrations,
  friendshipMigration,
  privateConversationMigration,
  conversationPreferencesMigration,
  aiIdentityMigration,
  ownerAiDirectMigration,
  ownerAiProfileInvalidationMigration,
  timeCapsulesMigration,
];

void main() {
  late Directory directory;
  late SqliteDatabase db;
  late AesGcmColumnCipher cipher;
  late AccountsDomain accounts;
  late FakeClock clock;
  late TimeCapsuleService service;
  late OwnerAiDirectConsent consent;
  late SqliteMessageStore messages;
  late Pipeline pipeline;
  late Map<String, AccountId> ids;
  late Map<String, String> tokens;
  late AccountId aiId;
  late String aiProfileId;
  late String aiConversationId;
  const password = 'time-capsule-route-password';
  const text = '到期后请替我看看海。';

  Future<HostResponse> request(
    String method,
    String path, {
    required String? bearer,
    Object? body,
    Map<String, String> query = const {},
  }) => pipeline.handle(
    HostRequest(
      method: method,
      path: path,
      query: query,
      headers: {if (bearer != null) 'authorization': 'Bearer $bearer'},
      body: body,
    ),
  );

  String capsulePath(String id) =>
      Routes.timeCapsule.replaceFirst('{capsuleId}', id);
  String contentPath(String id) =>
      Routes.timeCapsuleContent.replaceFirst('{capsuleId}', id);

  Future<HostResponse> create({
    String? bearer,
    String ai = '',
    String content = text,
    String? openAt,
    Map<String, Object?>? extra,
  }) => request(
    'POST',
    Routes.timeCapsules,
    bearer: bearer,
    body: {
      'aiAccountId': ai.isEmpty ? aiId.value : ai,
      'content': content,
      'openAt':
          openAt ??
          clock.now().add(const Duration(minutes: 5)).toIso8601String(),
      ...?extra,
    },
  );

  String createdId(HostResponse response) {
    expect(response.status, 200);
    final capsule =
        ((response.json! as Map<String, Object?>)['capsule']!
            as Map<String, Object?>);
    return capsule['id']! as String;
  }

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('time-capsules-routes-');
    db = await SqliteDatabase.open(
      '${directory.path}/host.sqlite',
      migrations: _migrations,
    );
    cipher = AesGcmColumnCipher(List<int>.generate(32, (i) => i));
    clock = FakeClock(DateTime.utc(2026, 11, 29, 12));
    accounts = AccountsDomain(
      store: SqlAccountsStore(db),
      clock: clock,
      hasher: _FastHasher(),
    );
    messages = SqliteMessageStore(database: db, cipher: cipher, clock: clock);
    consent = OwnerAiDirectConsent(database: db, clock: clock);
    service = TimeCapsuleService(
      database: db,
      cipher: cipher,
      store: messages,
      clock: clock,
      writeAudit: SqliteAuditLog.recordInTransaction,
    );

    ids = {};
    tokens = {};
    ids['admin'] = (await accounts.bootstrapAdmin(
      displayName: 'Admin',
      password: password,
    )).value;
    final adminLogin = (await accounts.login(
      ids['admin']!,
      password,
      deviceName: 'admin device',
    )).value;
    final admin = (await accounts.scope(adminLogin.accessToken)).value;
    ids['owner'] = (await admin.accounts.createHuman(
      displayName: 'Owner',
      password: password,
    )).value;
    ids['other'] = (await admin.accounts.createHuman(
      displayName: 'Other',
      password: password,
    )).value;
    for (final name in ['owner', 'other']) {
      tokens[name] = (await accounts.login(
        ids[name]!,
        password,
        deviceName: '$name device',
      )).value.accessToken;
    }
    // 真实 accounts domain 创建 AI 账户（写入 account + ai_operator）。
    final ownerSession = (await accounts.scope(tokens['owner']!)).value;
    aiId = (await ownerSession.accounts.createAi(
      operator: ids['owner']!,
      displayName: '小鲸',
    )).value;
    aiProfileId = 'profile-owner-ai';
    await db.execute('INSERT INTO ai_profile(id,account_id) VALUES(?,?)', [
      aiProfileId,
      aiId.value,
    ]);
    final granted = await consent.open(
      ownerId: ids['owner']!.value,
      aiProfileId: aiProfileId,
      expectedRevision: 0,
    );
    expect(granted.isOk, isTrue);
    aiConversationId = granted.value['conversationId'] as String;

    final router = Router();
    final module = TimeCapsulesModule(
      service: service,
      authenticate: DbAuthenticator(accounts).call,
      enableTimer: false,
    );
    await module.configure(HostServices());
    module.mount(router);
    pipeline = Pipeline(
      router: router,
      authenticate: DbAuthenticator(accounts).call,
      onError: (error, stack, request) =>
          Error.throwWithStackTrace(error, stack),
    );
  });

  tearDown(() async {
    cipher.dispose();
    await db.close();
    await directory.delete(recursive: true);
  });

  test('all capsule routes require authentication', () async {
    final responses = [
      await request('GET', Routes.timeCapsules, bearer: null),
      await create(bearer: null),
      await request('DELETE', capsulePath('capsule-1'), bearer: null),
      await request('GET', contentPath('capsule-1'), bearer: null),
    ];
    expect(responses.map((response) => response.status), everyElement(401));
    expect(await db.query('SELECT * FROM time_capsules'), isEmpty);
  });

  test('create validates strictly and never echoes the plaintext', () async {
    final unknown = await request(
      'POST',
      Routes.timeCapsules,
      bearer: tokens['owner'],
      body: {
        'aiAccountId': aiId.value,
        'content': text,
        'openAt': clock.now().add(const Duration(days: 1)).toIso8601String(),
        'ownerAccountId': ids['owner']!.value,
      },
    );
    expect(unknown.status, 400);

    final badTime = await create(bearer: tokens['owner'], openAt: 'tomorrow');
    expect(badTime.status, 400);
    final past = await create(
      bearer: tokens['owner'],
      openAt: clock
          .now()
          .subtract(const Duration(minutes: 1))
          .toIso8601String(),
    );
    expect(past.status, 400);
    final missing = await request(
      'POST',
      Routes.timeCapsules,
      bearer: tokens['owner'],
      body: {'aiAccountId': aiId.value, 'content': text},
    );
    expect(missing.status, 400);
    final badType = await request(
      'POST',
      Routes.timeCapsules,
      bearer: tokens['owner'],
      body: {
        'aiAccountId': aiId.value,
        'content': 42,
        'openAt': clock.now().add(const Duration(days: 1)).toIso8601String(),
      },
    );
    expect(badType.status, 400);
    final query = await request(
      'POST',
      Routes.timeCapsules,
      bearer: tokens['owner'],
      query: {'debug': '1'},
      body: {
        'aiAccountId': aiId.value,
        'content': text,
        'openAt': clock.now().add(const Duration(days: 1)).toIso8601String(),
      },
    );
    expect(query.status, 400);
    expect(await db.query('SELECT * FROM time_capsules'), isEmpty);

    // 目标 AI 必须归属当前人类：他人 AI / 人类账户一律 404。
    final foreignAi = await request(
      'POST',
      Routes.timeCapsules,
      bearer: tokens['other'],
      body: {
        'aiAccountId': aiId.value,
        'content': text,
        'openAt': clock.now().add(const Duration(days: 1)).toIso8601String(),
      },
    );
    expect(foreignAi.status, 404);
    final humanTarget = await create(
      bearer: tokens['owner'],
      ai: ids['other']!.value,
    );
    expect(humanTarget.status, 404);

    final ok = await create(bearer: tokens['owner']);
    final id = createdId(ok);
    final encoded = ok.encodeBody();
    expect(encoded, isNot(contains('鲸落')));
    expect(encoded, isNot(contains(text)));
    expect(
      ((ok.json! as Map<String, Object?>)['capsule']! as Map<String, Object?>),
      allOf(
        containsPair('id', id),
        containsPair('aiAccountId', aiId.value),
        containsPair('status', 'sealed'),
        containsPair('openAt', isA<String>()),
        containsPair('createdAt', isA<String>()),
      ),
    );
    // 响应中不得出现正文。
    final raw = await db.query('SELECT content FROM time_capsules WHERE id=?', [
      id,
    ]);
    expect(raw.single['content']! as String, isNot(contains('海')));
  });

  test('list is metadata-only and scoped to the caller', () async {
    final id = createdId(await create(bearer: tokens['owner']));
    final mine = await request(
      'GET',
      Routes.timeCapsules,
      bearer: tokens['owner'],
    );
    expect(mine.status, 200);
    final body = mine.json! as Map;
    expect(body['now'], isA<String>());
    final capsules = (body['capsules']! as List).cast<Map<String, Object?>>();
    expect(capsules, hasLength(1));
    expect(capsules.single.keys.toSet(), timeCapsuleViewFields);
    expect(capsules.single['id'], id);
    expect(mine.encodeBody(), isNot(contains('海')));

    final theirs = await request(
      'GET',
      Routes.timeCapsules,
      bearer: tokens['other'],
    );
    expect(theirs.status, 200);
    expect((theirs.json! as Map)['capsules'], isEmpty);

    final withQuery = await request(
      'GET',
      Routes.timeCapsules,
      bearer: tokens['owner'],
      query: {'limit': '1'},
    );
    expect(withQuery.status, 400);
  });

  test(
    'content stays locked until open_at, then the owner can read it',
    () async {
      final id = createdId(await create(bearer: tokens['owner']));

      final locked = await request(
        'GET',
        contentPath(id),
        bearer: tokens['owner'],
      );
      expect(locked.status, 409);
      expect((locked.json! as Map)['error'], 'conflict');

      final foreign = await request(
        'GET',
        contentPath(id),
        bearer: tokens['other'],
      );
      expect(foreign.status, 404);
      final missing = await request(
        'GET',
        contentPath('does-not-exist'),
        bearer: tokens['owner'],
      );
      expect(missing.status, 404);
      final badId = await request(
        'GET',
        contentPath('bad%2Fid'),
        bearer: tokens['owner'],
      );
      expect(badId.status, 400);
      final withBody = await request(
        'GET',
        contentPath(id),
        bearer: tokens['owner'],
        body: const {'x': 1},
      );
      expect(withBody.status, 400);

      clock.advance(const Duration(minutes: 5));
      final unlocked = await request(
        'GET',
        contentPath(id),
        bearer: tokens['owner'],
      );
      expect(unlocked.status, 200);
      final json = unlocked.json! as Map;
      expect(json['content'], text);
      expect(json['status'], 'sealed');
      expect(json['deliveredAt'], isNull);

      // 到期后不可再取消。
      final cancelDue = await request(
        'DELETE',
        capsulePath(id),
        bearer: tokens['owner'],
      );
      expect(cancelDue.status, 409);
    },
  );

  test('cancel works only while sealed and not due; others get 404', () async {
    final id = createdId(await create(bearer: tokens['owner']));

    final foreign = await request(
      'DELETE',
      capsulePath(id),
      bearer: tokens['other'],
    );
    expect(foreign.status, 404);
    final missing = await request(
      'DELETE',
      capsulePath('does-not-exist'),
      bearer: tokens['owner'],
    );
    expect(missing.status, 404);
    final badId = await request(
      'DELETE',
      capsulePath('bad%2Fid'),
      bearer: tokens['owner'],
    );
    expect(badId.status, 400);
    final body = await request(
      'DELETE',
      capsulePath(id),
      bearer: tokens['owner'],
      body: const {'x': 1},
    );
    expect(body.status, 400);

    final cancelled = await request(
      'DELETE',
      capsulePath(id),
      bearer: tokens['owner'],
    );
    expect(cancelled.status, 200);
    expect(cancelled.json, {'id': id, 'status': 'cancelled'});
    final again = await request(
      'DELETE',
      capsulePath(id),
      bearer: tokens['owner'],
    );
    expect(again.status, 409);
    final lockedContent = await request(
      'GET',
      contentPath(id),
      bearer: tokens['owner'],
    );
    expect(lockedContent.status, 409);
    final list = await request(
      'GET',
      Routes.timeCapsules,
      bearer: tokens['owner'],
    );
    expect(
      ((list.json! as Map)['capsules'] as List).single,
      containsPair('status', 'cancelled'),
    );
  });

  test(
    'due capsule is delivered to the consented chat and readable through routes',
    () async {
      final id = createdId(
        await create(
          bearer: tokens['owner'],
          openAt: clock.now().add(const Duration(minutes: 1)).toIso8601String(),
        ),
      );
      expect(await service.deliverDue(), 0);
      clock.advance(const Duration(minutes: 1));
      expect(await service.deliverDue(), 1);

      final list = await request(
        'GET',
        Routes.timeCapsules,
        bearer: tokens['owner'],
      );
      expect(
        ((list.json! as Map)['capsules'] as List).single,
        containsPair('status', 'delivered'),
      );
      final content = await request(
        'GET',
        contentPath(id),
        bearer: tokens['owner'],
      );
      expect(content.status, 200);
      expect((content.json! as Map)['content'], text);
      expect((content.json! as Map)['deliveredAt'], isA<String>());

      final storedMessages = await messages.since(
        conversationId: aiConversationId,
        afterSeq: 0,
      );
      expect(storedMessages.value.messages, hasLength(1));
      expect(storedMessages.value.messages.single.clientMsgId, 'capsule:$id');
      expect(storedMessages.value.messages.single.senderId, aiId.value);
      expect(storedMessages.value.messages.single.body, {
        'text': text,
        'source': 'time_capsule',
        'capsuleId': id,
      });
      // 幂等：重复 tick 不新增消息。
      expect(await service.deliverDue(), 0);
      expect(
        (await messages.since(
          conversationId: aiConversationId,
          afterSeq: 0,
        )).value.messages,
        hasLength(1),
      );
    },
  );
}
