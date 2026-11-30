import 'dart:convert';
import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/accounts/accounts_migrations.dart';
import 'package:jingyu_host/src/accounts/accounts_sql_store.dart';
import 'package:jingyu_host/src/accounts/db_authenticator.dart';
import 'package:jingyu_host/src/accounts/device_service.dart';
import 'package:jingyu_host/src/accounts/password_hasher.dart';
import 'package:jingyu_host/src/ai/persona/persona_migrations.dart';
import 'package:jingyu_host/src/ai/persona/persona_module.dart';
import 'package:jingyu_host/src/ai/persona/skipped_messages.dart';
import 'package:jingyu_host/src/models/ai_identity.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
import 'package:jingyu_host/src/storage/migrations.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:test/test.dart';

/// W1：回不回开关与“她略过的消息”HTTP 契约（旧卡默认 judge、CAS 写历史、隔离）。
class _FastHasher extends PasswordHasher {
  @override
  Future<String> hashAsync(String value) async => 'test:$value';
  @override
  Future<bool> verifyAsync(String value, String hash) async =>
      hash == 'test:$value';
}

void main() {
  late Directory directory;
  late SqliteDatabase db;
  late AesGcmColumnCipher cipher;
  late FakeClock clock;
  late AccountsDomain accounts;
  late Map<String, AccountId> ids;
  late Map<String, DeviceTokens> tokens;
  late AiId ai;
  late Router router;
  late Pipeline pipeline;
  const password = 'reply-policy-route-test-password';

  Future<void> open() async {
    db = await SqliteDatabase.open(
      '${directory.path}/host.sqlite',
      migrations: [
        ...allMigrations,
        ...accountsMigrations,
        aiIdentityMigration,
        ...personaMigrations,
      ],
    );
    accounts = AccountsDomain(
      store: SqlAccountsStore(db),
      clock: clock,
      hasher: _FastHasher(),
    );
    final module = PersonaModule(
      database: db,
      cipher: cipher,
      clock: clock,
      authenticate: DbAuthenticator(accounts).call,
    );
    router = Router();
    module.mount(router);
    pipeline = Pipeline(
      router: router,
      authenticate: DbAuthenticator(accounts).call,
    );
  }

  Future<HostResponse> call(
    String method, {
    String suffix = '/reply-policy',
    Object? body,
    String actor = 'owner',
    bool anonymous = false,
    Map<String, String> query = const {},
    String? profile,
  }) => pipeline.handle(
    HostRequest(
      method: method,
      path:
          '/api/v1/ai-profiles/${profile ?? ai.value}$suffix',
      body: body,
      query: query,
      headers: {
        if (!anonymous)
          'authorization': 'Bearer ${tokens[actor]!.accessToken}',
      },
    ),
  );

  Map<String, Object?> json(HostResponse response) {
    expect(response.status, 200, reason: response.encodeBody());
    return (response.json as Map).cast<String, Object?>();
  }

  Future<void> initialize({bool v2 = false}) async {
    final response = await call(
      'POST',
      suffix: '/persona/initialize',
      body: {
        'p0': {'name': 'Nora'},
        'p1': {'style': 'warm'},
        'p2': {'mood': 'calm'},
        if (v2)
          'v2': {
            'version': 2,
            'reply': {'policy': 'judge', 'force_after_skips': true},
          },
      },
    );
    expect(response.status, 200, reason: response.encodeBody());
  }

  Future<String> ownerId() async => ids['owner']!.value;

  Future<void> seedSkips(int count) async {
    final owner = ids['owner']!.value;
    final store = SkippedMessagesStore.forOwner(
      ownerId: owner,
      database: db,
      cipher: cipher,
      clock: clock,
    );
    for (var i = 0; i < count; i++) {
      await db.transaction(
        (tx) => store.recordInTx(
          tx,
          ai: ai,
          conversationId: 'direct_1',
          senderAccountId: owner,
          policy: ReplyPolicy.judge,
          reason: '理由$i',
          excerpt: '哈哈哈',
        ),
      );
    }
  }

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('reply-policy-http-');
    clock = FakeClock(DateTime.utc(2026, 11, 30, 9));
    cipher = AesGcmColumnCipher(List.generate(32, (i) => i + 7));
    await open();
    ids = {};
    tokens = {};
    ids['admin'] = (await accounts.bootstrapAdmin(
      displayName: 'Admin',
      password: password,
    )).value;
    tokens['admin'] = (await accounts.login(
      ids['admin']!,
      password,
      deviceName: 'admin',
    )).value;
    final admin = (await accounts.scope(tokens['admin']!.accessToken)).value;
    for (final name in ['owner', 'other']) {
      ids[name] = (await admin.accounts.createHuman(
        displayName: name,
        password: password,
      )).value;
      tokens[name] = (await accounts.login(
        ids[name]!,
        password,
        deviceName: name,
      )).value;
    }
    final owner = (await accounts.scope(tokens['owner']!.accessToken)).value;
    final aiAccount = (await owner.accounts.createAi(
      operator: ids['owner']!,
      displayName: 'AI',
    )).value;
    ai = (await AiIdentityResolver.forOwner(
      ownerId: ids['owner']!.value,
      db: db,
    ).register(aiAccount)).value.profileId;
  });

  tearDown(() async {
    await db.close();
    cipher.dispose();
    await directory.delete(recursive: true);
  });

  test('未初始化 404；旧卡默认 judge + 强制回；PUT 写 v2 与 reply-policy 历史', () async {
    expect((await call('GET')).status, 404);
    await initialize();
    final initial = json(await call('GET'));
    expect(initial, {
      'policy': 'judge',
      'forceAfterSkips': true,
      'revision': 1,
      'skippedSinceReply': 0,
    });
    final written = json(
      await call(
        'PUT',
        body: {
          'policy': 'always',
          'forceAfterSkips': false,
          'expectedRevision': 1,
        },
      ),
    );
    expect(written, {
      'policy': 'always',
      'forceAfterSkips': false,
      'revision': 2,
      'skippedSinceReply': 0,
    });
    expect(json(await call('GET')), written);
    final card = json(await call('GET', suffix: '/persona'));
    final layers = (card['layers'] as Map).cast<String, Object?>();
    final v2 = (layers['v2'] as Map).cast<String, Object?>();
    expect((v2['reply'] as Map)['policy'], 'always');
    expect((v2['reply'] as Map)['force_after_skips'], false);
    final history = json(await call('GET', suffix: '/persona/history'));
    final changes = (history['changes'] as List)
        .map((e) => (e as Map).cast<String, Object?>())
        .toList();
    expect(changes.last['kind'], 'edit');
    expect(changes.last['reason'], 'reply-policy');
  });

  test('PUT CAS 冲突 409、非法输入 400、缺省 force 保留当前值、同值幂等', () async {
    await initialize();
    expect(
      (await call(
        'PUT',
        body: {
          'policy': 'judge',
          'forceAfterSkips': true,
          'expectedRevision': 3,
        },
      )).status,
      409,
    );
    for (final body in <Object?>[
      {'policy': 'sometimes', 'expectedRevision': 1},
      {'policy': 'judge'},
      {'policy': 'judge', 'forceAfterSkips': 'no', 'expectedRevision': 1},
      {'policy': 'judge', 'expectedRevision': 0},
      {'expectedRevision': 1},
      {'policy': 'judge', 'expectedRevision': 1, 'extra': 1},
    ]) {
      expect(
        (await call('PUT', body: body)).status,
        400,
        reason: jsonEncode(body),
      );
    }
    // 先把 force 关掉，再只给 policy，force 保持 false（PATCH 语义）。
    json(
      await call(
        'PUT',
        body: {
          'policy': 'judge',
          'forceAfterSkips': false,
          'expectedRevision': 1,
        },
      ),
    );
    final kept = json(
      await call(
        'PUT',
        body: {'policy': 'always', 'expectedRevision': 2},
      ),
    );
    expect(kept['forceAfterSkips'], false);
    expect(kept['revision'], 3);
    // 同值 + 同 revision 幂等，不新增版本/历史。
    final idempotent = json(
      await call(
        'PUT',
        body: {
          'policy': 'always',
          'forceAfterSkips': false,
          'expectedRevision': 3,
        },
      ),
    );
    expect(idempotent['revision'], 3);
    final history = json(await call('GET', suffix: '/persona/history'));
    expect((history['changes'] as List), hasLength(3));
  });

  test('略过记录：GET 列表/limit 校验/skippedSinceReply/DELETE 清空/跨 owner 404', () async {
    await initialize(v2: true);
    await seedSkips(3);
    final policyView = json(await call('GET'));
    expect(policyView['skippedSinceReply'], 3);
    final page = json(await call('GET', suffix: '/skipped-messages'));
    expect(page['total'], 3);
    final items = (page['items'] as List)
        .map((e) => (e as Map).cast<String, Object?>())
        .toList();
    expect(items.map((item) => item['reason']), ['理由2', '理由1', '理由0']);
    expect(items.first['policy'], 'judge');
    expect(items.first['conversationId'], 'direct_1');
    expect(items.first['senderAccountId'], await ownerId());
    expect(DateTime.parse(items.first['at'] as String), clock.now().toUtc());
    expect(items.first['id'], isA<int>());
    expect(
      json(await call('GET', suffix: '/skipped-messages', query: {'limit': '2'}))['items'],
      hasLength(2),
    );
    for (final value in ['0', '101', 'x']) {
      expect(
        (await call(
          'GET',
          suffix: '/skipped-messages',
          query: {'limit': value},
        )).status,
        400,
      );
    }
    expect(
      (await call(
        'GET',
        suffix: '/skipped-messages',
        query: {'limit': '2', 'extra': '1'},
      )).status,
      400,
    );
    // 其他 owner 看不了这个 AI 的略过记录与回不回策略。
    expect(
      (await call('GET', suffix: '/skipped-messages', actor: 'other')).status,
      404,
    );
    expect((await call('GET', actor: 'other')).status, 404);
    // 匿名与 AI 伪造。
    expect((await call('GET', anonymous: true)).status, 401);
    expect(
      (await call('DELETE', suffix: '/skipped-messages', anonymous: true))
          .status,
      401,
    );
    final cleared = json(await call('DELETE', suffix: '/skipped-messages'));
    expect(cleared, {'cleared': 3});
    expect(json(await call('GET', suffix: '/skipped-messages'))['total'], 0);
    expect(json(await call('GET'))['skippedSinceReply'], 0);
  });

  test('v2 卡初始化：既有 v2 的 voice/life 在回不回写入后保留', () async {
    final response = await call(
      'POST',
      suffix: '/persona/initialize',
      body: {
        'p0': {'name': 'Nora'},
        'p1': {'style': 'warm'},
        'p2': {'mood': 'calm'},
        'v2': {
          'version': 2,
          'voice': {
            'samples': [
              for (var i = 0; i < 5; i++) {'user': 'u$i', 'ai': 'a$i'},
            ],
            'habits': ['句尾爱用“呀”'],
          },
          'reply': {'policy': 'judge'},
        },
      },
    );
    expect(response.status, 200, reason: response.encodeBody());
    // 非法 v2（samples 少于 5）初始化 400，不落库。
    expect(
      (await call(
        'POST',
        suffix: '/persona/initialize',
        body: {
          'p0': {'name': 'Nora'},
          'p1': {'style': 'warm'},
          'p2': {'mood': 'calm'},
          'v2': {
            'version': 2,
            'voice': {
              'samples': [
                {'user': 'u', 'ai': 'a'},
              ],
            },
          },
        },
      )).status,
      400,
    );
    final written = json(
      await call(
        'PUT',
        body: {'policy': 'always', 'expectedRevision': 1},
      ),
    );
    expect(written['policy'], 'always');
    final card = json(await call('GET', suffix: '/persona'));
    final v2 = ((card['layers'] as Map)['v2'] as Map).cast<String, Object?>();
    expect(((v2['voice'] as Map)['habits'] as List), ['句尾爱用“呀”']);
    expect((v2['reply'] as Map)['policy'], 'always');
  });
}