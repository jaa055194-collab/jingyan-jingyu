/// A-01 回归：用户离开必须真实、事务化地删除各域资源，而不是只写台账。
///
/// 审计第 7 节：本文件使用默认生产装配 + 真实 SQLite（临时 dataDir），通过
/// 真实 HTTP 路由完成离开，再逐表断言数据库状态；token 必须立即失效。
/// 不可绕过的跨模块不可变数据（persona_history 触发器）必须整体回滚并显式拒绝。
/// 默认装配启动 + 真实 HTTP + 逐表断言在 CI/负载下可能超过默认 30s：
/// 宿主启动含 4×PBKDF2(600k) 与 ~150 个迁移。
@Timeout(Duration(minutes: 5))
library;

import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/jingyu_host.dart';
import 'package:jingyu_host/src/lifecycle/departure.dart';
import 'package:jingyu_host/src/lifecycle/lifecycle_migrations.dart';
import 'package:jingyu_host/src/lifecycle/sqlite_departure_store.dart';
import 'package:jingyu_host/src/storage/database.dart';
import 'package:jingyu_host/src/storage/migrations.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:test/test.dart';

import 'lifecycle_test_support.dart';

Map<String, Object?> receiptOf(HostResponse response) {
  expect(response.status, 200, reason: '${response.json}');
  return objectOf(response.json);
}

Future<HostResponse> depart(
  Host host,
  String token,
  String disposition,
) => lifecyclePost(
  host,
  Routes.lifecycleDepartureReceipt,
  token: token,
  body: {'aiDisposition': disposition},
);

/// 播种 A-01 命名域的真实行（消息/群聊走真实 HTTP，其余域直接写真实 SQLite）。
Future<({
  String aiAccountId,
  String aiProfileId,
  String groupId,
  String adminMessageId,
  List<String> userMessageIds,
})>
seedDepartureFixture(
  Host host, {
  required String adminId,
  required String adminToken,
  required String userToken,
  required String userId,
}) async {
  final database = lifecycleDatabase(host);
  // 用户自己的 AI（operator 关系 + 真实 ai_profile 行）。
  final aiResponse = await lifecyclePost(
    host,
    Routes.ownAiAccounts,
    token: userToken,
    body: {'displayName': '生命周期的 AI'},
  );
  final aiAccountId = (await okObject(aiResponse))['accountId']! as String;
  final aiProfileId = 'profile-$aiAccountId';
  await database.execute(
    'INSERT INTO ai_profile (id, account_id) VALUES (?, ?)',
    [aiProfileId, aiAccountId],
  );

  // 真实群聊：用户发 2 条，管理员 1 条。
  final groupId = await createLifecycleGroup(host, userToken, name: '离开测试群');
  await lifecyclePost(
    host,
    lifecyclePath(Routes.conversationMembers, {'conversationId': groupId}),
    token: userToken,
    body: {'accountId': adminId},
  );
  final userMessageIds = [
    await sendLifecycleMessage(host, userToken, groupId, 'u-1', '用户消息 1'),
    await sendLifecycleMessage(host, userToken, groupId, 'u-2', '用户消息 2'),
  ];
  final adminMessageId = await sendLifecycleMessage(
    host,
    adminToken,
    groupId,
    'a-1',
    '管理员消息',
  );

  const now = '2026-12-04T01:00:00.000Z';
  await database.execute(
    '''INSERT INTO attachments
       (id, owner_account_id, conversation_id, kind, mime, size, sha256, rel_path,
        extraction_status, created_at)
       VALUES ('att-1', ?, ?, 'image', 'image/png', 3, 'sha', 'att-1.png',
               'done', ?)''',
    [userId, groupId, now],
  );
  await database.execute(
    '''INSERT INTO encrypted_memory
       (id, owning_operator_id, ai_profile_id, source_account_id,
        about_account_id, scope_key, tier, status, evidence, encrypted_body,
        created_at)
       VALUES ('mem-1', ?, ?, ?, ?, 'chat', 't1', 'active', 'userStated',
               'sealed-body', ?)''',
    [userId, aiProfileId, userId, userId, now],
  );
  await database.execute(
    '''INSERT INTO moments
       (id, author_account_id, visibility, body, seq, created_at,
        client_moment_id)
       VALUES ('moment-1', ?, 'all', 'sealed-moment', 1, 1, NULL)''',
    [userId],
  );
  await database.execute(
    '''INSERT INTO providers
       (owner_id, id, name, base_url, encrypted_key, key_mask, enabled,
        capabilities)
       VALUES (?, 'prov-1', 'Provider', 'https://example.invalid/v1',
               'sealed', 'sk-***', 1, '[]')''',
    [userId],
  );
  await database.execute(
    '''INSERT INTO model_bindings
       (owner_id, ai_profile_id, capability, provider_id, model)
       VALUES (?, ?, 'chat', 'prov-1', 'model-x')''',
    [userId, aiProfileId],
  );
  await database.execute(
    '''INSERT INTO usage_ledger
       (owner_id, ai_id, request_id, budget_day, offset_minutes, layer,
        capability, input_tokens, output_tokens, total_tokens,
        source_usage_unknown)
       VALUES (?, ?, 'req-1', '2026-12-04', 480, 'default', 'chat', '1', '2',
               '3', 0)''',
    [userId, aiProfileId],
  );
  // R3/T4 accounting history for the departing owner (attempt + child rows).
  await database.execute(
    '''INSERT INTO usage_attempts
       (owner_id, ai_id, request_id, request_digest, digest_version, capability,
        budget_layer, origin, executor, backend, started_at_utc, budget_day,
        offset_minutes, dispatch_state, state, revision)
       VALUES (?, ?, 'req-attempt', 'digest', 'v1', 'chat', 'b2DeepChat',
               'owner', 'host', 'cloud', '2026-12-04T01:00:00.000Z',
               '2026-12-04', 480, 'finished', 'settled', 1)''',
    [userId, aiProfileId],
  );
  final attemptPk = (await database.query(
    "SELECT attempt_pk FROM usage_attempts WHERE owner_id=? AND request_id='req-attempt'",
    [userId],
  )).single['attempt_pk'];
  await database.execute(
    '''INSERT INTO usage_items(attempt_pk, item_key, metric, unit, actual, status)
       VALUES (?, 'total_tokens', 'tokens', 'token', '3', 'known')''',
    [attemptPk],
  );
  await database.execute(
    '''INSERT INTO usage_allocations
       (attempt_pk, bucket_id, bucket_kind, scope, period, initial_bound,
        remaining_hold, charged, proof_kind, proof_version, state)
       VALUES (?, 'dailyTokens|2026-12-04', 'dailyTokens', ?, '2026-12-04',
               '3', '0', '3', 'provider_cap', 'v1', 'settled')''',
    [attemptPk, aiProfileId],
  );
  await database.execute(
    '''INSERT INTO usage_receipts
       (attempt_pk, evidence_source, event_id, revision, payload_digest, kind,
        received_at, actor, prior_revision)
       VALUES (?, 'adapter', 'evt-1', 1, 'digest', 'settle',
               '2026-12-04T01:00:00.000Z', 'adapter', NULL)''',
    [attemptPk],
  );
  await database.execute(
    '''INSERT INTO life_state
       (owner_id, ai_profile_id, last_heartbeat_at, last_activity_at, activity,
        location, energy, mood, presence, focus)
       VALUES (?, ?, ?, ?, 'reading', 'home', 50, 'calm', 'available', 50)''',
    [userId, aiProfileId, now, now],
  );
  await database.execute(
    '''INSERT INTO voice_profiles
       (ai_id, provider, model, voice_id, params_json, revision, consent_ref,
        activated_at)
       VALUES (?, 'doubao', 'm', 'v', '{}', 1, 'c', ?)''',
    [aiAccountId, now],
  );
  await database.execute(
    '''INSERT INTO voice_calls
       (call_id, ai_id, peer_account_id, state, started_at, ended_at)
       VALUES ('call-1', ?, ?, 'ended', ?, ?)''',
    [aiAccountId, userId, now, now],
  );
  await database.execute(
    '''INSERT INTO flash_photos
       (message_id, conversation_id, sender_id, attachment_id, created_at,
        expires_at)
       VALUES ('${userMessageIds.first}', ?, ?, 'att-1', ?, ?)''',
    [groupId, userId, now, now],
  );
  await database.execute(
    '''INSERT INTO media_asset_holders (asset_id, account_id, message_id)
       VALUES ('asset-1', ?, ?)''',
    [userId, userMessageIds.first],
  );
  return (
    aiAccountId: aiAccountId,
    aiProfileId: aiProfileId,
    groupId: groupId,
    adminMessageId: adminMessageId,
    userMessageIds: userMessageIds,
  );
}

/// 播种 persona 卡片 + 不可变历史（真实 schema；历史删除会被触发器拒绝）。
Future<void> seedPersonaHistory(
  Database database, {
  required String ownerId,
  required String aiProfileId,
}) async {
  await database.execute(
    '''INSERT INTO persona_cards
       (ai_profile_id, owner_id, version, locked, encrypted_card)
       VALUES (?, ?, 1, 0, 'sealed-card')''',
    [aiProfileId, ownerId],
  );
  await database.execute(
    '''INSERT INTO persona_history
       (id, owner_id, ai_profile_id, version, kind, actor_id, at,
        locked_before, locked_after, reverts_change_id, encrypted_before,
        encrypted_after, encrypted_diff, encrypted_reason, encrypted_evidence)
       VALUES ('ph-1', ?, ?, 1, 'initialize', ?, '2026-12-04T01:00:00.000Z',
               NULL, 0, NULL, 'sealed', 'sealed', 'sealed', 'sealed',
               'sealed')''',
    [ownerId, aiProfileId, ownerId],
  );
}

void main() {
  late Directory directory;
  late Host host;
  late AccountId adminId;
  late String adminToken;
  late AccountId userId;
  late String userToken;

  Future<void> startHost() async {
    directory = await Directory.systemTemp.createTemp('jingyu-departure-');
    host = await buildLifecycleTestHost(directory);
    (adminId, adminToken) = await bootstrapLifecycleAdmin(host);
    (userId, userToken) = await createLifecycleHuman(host, adminToken, '离开用户');
  }

  setUp(startHost);
  tearDown(() async {
    await host.shutdown();
    await directory.delete(recursive: true);
  });

  group('A-01 删除处置真实删除', () {
    test('离开后逐表数据消失、token 立即失效、回执计数真实', () async {
      final seeded = await seedDepartureFixture(
        host,
        adminId: adminId.value,
        adminToken: adminToken,
        userToken: userToken,
        userId: userId.value,
      );
      final database = lifecycleDatabase(host);

      // survey 只读且计数真实。
      final survey = await okObject(
        await lifecycleGet(host, Routes.lifecycleDepartureSurvey, token: userToken),
      );
      final surveyCounts = objectOf(survey['objectCounts']);
      expect(surveyCounts['devices'], 1);
      expect(surveyCounts['messages'], 2);
      expect(surveyCounts['attachments'], 1);
      expect(surveyCounts['memories'], 1);
      expect(survey['momentsToAnonymize'], 1);
      expect(
        await rowCount(database, 'messages', where: 'sender_id = ?', args: [userId.value]),
        2,
        reason: 'survey 不得改变数据',
      );

      final receipt = receiptOf(await depart(host, userToken, 'delete'));
      expect(receipt['accountId'], userId.value);
      expect(receipt['aiDisposition'], 'delete');
      expect(receipt['momentsAnonymized'], 1);
      expect((receipt['objectCounts']! as Map)['messages'], 2);
      expect((receipt['objectCounts']! as Map)['devices'], 1);
      expect((receipt['objectCounts']! as Map)['aiAccounts'], 1);
      expect((receipt['notice']! as String).contains('轮转后清除'), isTrue);

      // token 立即失效（设备与 refresh token 已吊销）。
      final after = await lifecycleGet(
        host,
        Routes.lifecycleDepartureSurvey,
        token: userToken,
      );
      expect(after.status, 401);

      // 逐表断言：账号、设备、令牌、消息、附件、动态、记忆、AI、衍生域。
      Future<void> expectZero(String table, String where, List<Object?> args) async {
        expect(
          await rowCount(database, table, where: where, args: args),
          0,
          reason: '$table 应无残留行',
        );
      }

      await expectZero('account', 'id = ?', [userId.value]);
      await expectZero('device', 'account_id = ?', [userId.value]);
      await expectZero('refresh_token', '''
        device_id IN (SELECT id FROM device WHERE account_id = ?)''', [userId.value]);
      await expectZero('messages', 'sender_id = ?', [userId.value]);
      await expectZero('attachments', 'owner_account_id = ?', [userId.value]);
      await expectZero('encrypted_memory', 'owning_operator_id = ?', [userId.value]);
      await expectZero('encrypted_memory', 'source_account_id = ?', [userId.value]);
      await expectZero('moments', 'author_account_id = ?', [userId.value]);
      await expectZero('providers', 'owner_id = ?', [userId.value]);
      await expectZero('model_bindings', 'owner_id = ?', [userId.value]);
      await expectZero('usage_ledger', 'owner_id = ?', [userId.value]);
      // R3/T4: attempts are owner-scoped and their item/allocation/receipt
      // children cascade, so no accounting row may survive a departure.
      await expectZero('usage_attempts', 'owner_id = ?', [userId.value]);
      await expectZero('usage_items', '1 = 1', const []);
      await expectZero('usage_allocations', '1 = 1', const []);
      await expectZero('usage_receipts', '1 = 1', const []);
      await expectZero('life_state', 'owner_id = ?', [userId.value]);
      await expectZero('voice_profiles', 'ai_id = ?', [seeded.aiAccountId]);
      await expectZero('voice_calls', 'peer_account_id = ?', [userId.value]);
      await expectZero('flash_photos', 'sender_id = ?', [userId.value]);
      await expectZero('media_asset_holders', 'account_id = ?', [userId.value]);
      await expectZero('ai_operator', 'operator_id = ?', [userId.value]);
      await expectZero('ai_profile', 'account_id = ?', [seeded.aiAccountId]);
      await expectZero('account', 'id = ?', [seeded.aiAccountId]);
      await expectZero('social_members', 'account_id = ?', [userId.value]);

      // 群保留并转交给管理员；管理员的既有消息仍可读回。
      final owner = await database.query(
        'SELECT owner_account_id FROM social_conversations WHERE id = ?',
        [seeded.groupId],
      );
      expect(owner.single['owner_account_id'], adminId.value);
      final remaining = await lifecycleGet(
        host,
        lifecyclePath(Routes.sync, {'conversationId': seeded.groupId}),
        token: adminToken,
        query: const {'afterSeq': '0'},
      );
      final remainingJson = await okObject(remaining);
      final remainingMessages = (remainingJson['messages']! as List)
          .map((row) => objectOf(row)['messageId'])
          .toList();
      expect(remainingMessages, [seeded.adminMessageId]);

      // 审计只记元数据，不含正文。
      final audit = await database.query(
        "SELECT meta FROM audit_log WHERE action = 'account.departure' AND target_id = ?",
        [userId.value],
      );
      expect(audit, hasLength(1));
      expect(audit.single['meta']! as String, isNot(contains('用户消息')));
    });

    test('persona 不可变历史阻塞删除时整体回滚并显式拒绝', () async {
      final seeded = await seedDepartureFixture(
        host,
        adminId: adminId.value,
        adminToken: adminToken,
        userToken: userToken,
        userId: userId.value,
      );
      final database = lifecycleDatabase(host);
      await seedPersonaHistory(
        database,
        ownerId: userId.value,
        aiProfileId: seeded.aiProfileId,
      );

      final response = await depart(host, userToken, 'delete');
      expect(response.status, 409, reason: '必须显式拒绝，不能返回删除回执');
      expect((response.json! as Map)['error'], 'conflict');

      // 整个事务回滚：消息、设备、token、AI 全部保留。
      expect(
        await rowCount(database, 'messages', where: 'sender_id = ?', args: [userId.value]),
        2,
      );
      expect(
        await rowCount(database, 'device', where: 'account_id = ?', args: [userId.value]),
        1,
      );
      expect(
        await rowCount(database, 'account', where: 'id = ?', args: [userId.value]),
        1,
      );
      final stillValid = await lifecycleGet(
        host,
        Routes.lifecycleQuota,
        token: userToken,
      );
      expect(stillValid.status, 200, reason: '失败的离开不得部分吊销 token');
      expect(
        await rowCount(
          database,
          'audit_log',
          where: "action = 'account.departure'",
        ),
        0,
        reason: '拒绝时不得写删除回执审计',
      );
    });

    test('transfer 把 AI 转交管理员、保留人格历史并匿名化账号', () async {
      final seeded = await seedDepartureFixture(
        host,
        adminId: adminId.value,
        adminToken: adminToken,
        userToken: userToken,
        userId: userId.value,
      );
      final database = lifecycleDatabase(host);
      await seedPersonaHistory(
        database,
        ownerId: userId.value,
        aiProfileId: seeded.aiProfileId,
      );

      final receipt = receiptOf(await depart(host, userToken, 'transfer'));
      expect(receipt['aiDisposition'], 'transfer');

      final operators = await database.query(
        'SELECT operator_id FROM ai_operator WHERE ai_id = ?',
        [seeded.aiAccountId],
      );
      expect(operators.single['operator_id'], adminId.value);
      expect(
        await rowCount(database, 'persona_history', where: 'owner_id = ?', args: [userId.value]),
        1,
        reason: 'transfer 保留 AI 的人格历史',
      );
      // 账号以匿名化墓碑保留（persona 历史仍引用该账号），但不可登录。
      final account = await database.query(
        'SELECT display_name, disabled, password_hash FROM account WHERE id = ?',
        [userId.value],
      );
      expect(account, hasLength(1));
      expect(account.single['disabled'], 1);
      expect(account.single['display_name'], isNot('离开用户'));
      expect(
        await rowCount(database, 'device', where: 'account_id = ?', args: [userId.value]),
        0,
      );
      expect(
        (await lifecycleGet(host, Routes.lifecycleQuota, token: userToken)).status,
        401,
      );
      // 用户个人内容已删除。
      expect(
        await rowCount(database, 'messages', where: 'sender_id = ?', args: [userId.value]),
        0,
      );
    });

    test('retain 转交管理员并停用被保留的 AI', () async {
      final database = lifecycleDatabase(host);
      final aiResponse = await lifecyclePost(
        host,
        Routes.ownAiAccounts,
        token: userToken,
        body: {'displayName': '保留的 AI'},
      );
      final aiAccountId = (await okObject(aiResponse))['accountId']! as String;

      final receipt = receiptOf(await depart(host, userToken, 'retain'));
      expect(receipt['aiDisposition'], 'retain');
      final ai = await database.query(
        'SELECT a.disabled, o.operator_id FROM account a '
        'JOIN ai_operator o ON o.ai_id = a.id WHERE a.id = ?',
        [aiAccountId],
      );
      expect(ai.single['operator_id'], adminId.value);
      expect(ai.single['disabled'], 1, reason: 'retain 保留但停用 AI');
      expect(
        await rowCount(database, 'account', where: 'id = ?', args: [userId.value]),
        0,
      );
    });

    test('唯一管理员没有可接管运营者：transfer 显式拒绝且无回执', () async {
      final database = lifecycleDatabase(host);
      await lifecyclePost(
        host,
        Routes.ownAiAccounts,
        token: adminToken,
        body: {'displayName': '管理员的 AI'},
      );
      // survey 也走同一删除计划：管理员带 AI 时必须以干净的 409 拒绝，
      // 不能 500 或伪造清点结果。
      final survey = await lifecycleGet(
        host,
        Routes.lifecycleDepartureSurvey,
        token: adminToken,
      );
      expect(survey.status, 409);
      expect((survey.json! as Map)['error'], 'conflict');
      final response = await depart(host, adminToken, 'transfer');
      expect(response.status, 409);
      expect(
        await rowCount(database, 'account', where: 'id = ?', args: [adminId.value]),
        1,
      );
      expect(await rowCount(database, 'ai_operator'), 1);
      expect(
        (await lifecycleGet(host, Routes.lifecycleQuota, token: adminToken)).status,
        200,
      );
    });
  });

  group('A-01 fail-closed 存储缺失', () {
    test('缺少生产表时 survey/purge 显式拒绝而不是用台账冒充删除', () async {
      final missingDir = await Directory.systemTemp.createTemp(
        'jingyu-departure-missing-',
      );
      addTearDown(() => missingDir.delete(recursive: true));
      // 只有 lifecycle 迁移：生产域的账号/消息等表不存在。
      final database = await SqliteDatabase.open(
        '${missingDir.path}/host.sqlite',
        migrations: [...allMigrations, ...lifecycleMigrations],
      );
      addTearDown(database.close);
      final store = SqliteDepartureStore(database: database);

      await expectLater(
        store.survey('u1'),
        throwsA(isA<DepartureRefused>()),
      );
      await expectLater(
        store.purge('u1', aiDisposition: AiDisposition.delete),
        throwsA(isA<DepartureRefused>()),
      );
      final service = DepartureService(store: store);
      final result = await service.depart(
        accountId: 'u1',
        aiDisposition: AiDisposition.delete,
      );
      expect(result.isErr, isTrue);
      expect(result.failureOrNull!.code, FailureCode.conflict);
      // 不得留下任何"删除回执"式台账行。
      expect(
        await rowCount(database, 'departure_ledger'),
        0,
        reason: '不得再以 departure_ledger 冒充删除',
      );
    });
  });
}
