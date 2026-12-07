/// 阶段二「记忆与陪伴」认证 HTTP 路由测试。
///
/// 使用真实默认宿主装配（buildHost）、真实认证（DbAuthenticator）与真实
/// SQLite/AES 存储，覆盖：
/// * 401/400/404/409 边界与跨 owner 隔离（AC-01、FR-67）；
/// * FR-51 关于我：空态、保存、历史、回滚、乐观并发、AI 提议 → 收件箱审批；
/// * FR-52 日记：未配置 writer 时如实 modelUnavailable，不伪造正文；
/// * FR-53 约定：创建/状态机/候选、默认提醒位点与静默窗顺延、提醒回执；
/// * FR-56 收件箱：三类待决事项聚合、逐条裁决、过期失效；
/// * 迁移 612 已应用且重复启动不重跑。
library;

import 'dart:convert';
import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/jingyu_host.dart';
import 'package:jingyu_host/src/accounts/accounts_sql_store.dart';
import 'package:jingyu_host/src/accounts/password_hasher.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
import 'package:jingyu_host/src/storage/database.dart';
import 'package:jingyu_host/src/storage/sqlite_audit_log.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:test/test.dart';

class _FastHasher extends PasswordHasher {
  @override
  Future<String> hashAsync(String password) async => 'test:$password';
  @override
  Future<bool> verifyAsync(String password, String encodedHash) async =>
      encodedHash == 'test:$password';
}

void main() {
  const password = 'companion-routes-test-password';
  late Directory directory;
  late Host host;
  late Database db;
  late AccountsDomain accounts;
  late FakeClock clock;
  late String ownerToken;
  late String otherToken;
  late String ownerId;
  late String otherId;
  late String ownerAiId;
  late String otherAiId;

  Future<HostResponse> call(
    String method,
    String path, {
    String? token,
    Object? body,
    Map<String, String>? query,
  }) => host.pipeline.handle(
    HostRequest(
      method: method,
      path: path,
      headers: {if (token != null) 'authorization': 'Bearer $token'},
      body: body,
      query: query ?? const {},
    ),
  );

  String aiPath(String pattern, String aiId) =>
      pattern.replaceFirst('{aiId}', Uri.encodeComponent(aiId));

  Future<Map<String, Object?>> expectOk(
    HostResponse response, {
    int status = 200,
  }) async {
    expect(response.status, status, reason: response.encodeBody());
    if (response.json == null) return const <String, Object?>{};
    return response.json! as Map<String, Object?>;
  }

  Future<void> createAccounts() async {
    accounts = AccountsDomain(
      store: SqlAccountsStore(db),
      clock: clock,
      hasher: _FastHasher(),
    );
    ownerId = (await accounts.bootstrapAdmin(
      displayName: 'Owner',
      password: password,
    )).value.value;
    ownerToken = (await accounts.login(
      AccountId.parse(ownerId),
      password,
      deviceName: 'owner-device',
    )).value.accessToken;
    final ownerSession = (await accounts.scope(ownerToken)).value;
    otherId = (await ownerSession.accounts.createHuman(
      displayName: 'Other',
      password: password,
    )).value.value;
    ownerAiId = (await ownerSession.accounts.createAi(
      operator: AccountId.parse(ownerId),
      displayName: '小鲸',
    )).value.value;
    otherToken = (await accounts.login(
      AccountId.parse(otherId),
      password,
      deviceName: 'other-device',
    )).value.accessToken;
    final otherSession = (await accounts.scope(otherToken)).value;
    otherAiId = (await otherSession.accounts.createAi(
      operator: AccountId.parse(otherId),
      displayName: '别的AI',
    )).value.value;
  }

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('companion-routes-');
    clock = FakeClock(DateTime.utc(2026, 11, 29, 2));
    host = await buildHost(
      config: HostConfig(dataDir: directory.path),
      clock: clock,
    );
    db = host.registry.services.get<Database>();
    // Rate-limit state and the account hash use the injected hasher only in the
    // test harness; the real host keeps the production hasher.
    await createAccounts();
  });

  tearDown(() async {
    await host.shutdown();
    await directory.delete(recursive: true);
  });

  /// Access tokens live for one hour; tests that move the FakeClock across days
  /// must explicitly log in again instead of reusing an expired bearer.
  Future<void> relogin() async {
    ownerToken = (await accounts.login(
      AccountId.parse(ownerId),
      password,
      deviceName: 'owner-device',
    )).value.accessToken;
    otherToken = (await accounts.login(
      AccountId.parse(otherId),
      password,
      deviceName: 'other-device',
    )).value.accessToken;
  }

  test(
    'AC-12 companion migrations are applied and image approval is decided via inbox',
    () async {
      expect(await db.schemaVersion(), greaterThanOrEqualTo(621));
      for (final version in [620, 621]) {
        final rows = await db.query(
          'SELECT version FROM schema_migrations WHERE version = ?',
          [version],
        );
        expect(rows, hasLength(1), reason: 'migration $version');
      }
      final approvals = ImageApprovalService(
        database: db,
        cipher: host.registry.services.get<ColumnCipher>(),
        clock: clock,
        writeAudit: SqliteAuditLog.recordInTransaction,
        applier:
            (
              tx, {
              required ownerAccountId,
              required aiAccountId,
              required generationId,
              required scene,
              required targetKind,
              String? targetId,
              required payload,
            }) async => const Ok<void>(null),
      );
      final created = await approvals.create(
        ownerAccountId: ownerId,
        aiAccountId: ownerAiId,
        generationId: 'gen-route-approval',
        scene: 'moment_illustration',
        targetKind: 'moment',
        targetId: null,
        title: '她想发一条带配图的朋友圈',
        detail: '她画了一张傍晚的插画',
        payload: const {
          'text': '她画了一张傍晚的插画',
          'visibility': 'friends',
          'topics': <String>[],
          'attachmentId': 'att-route-approval',
        },
      );
      expect(created.isOk, isTrue, reason: '${created.failureOrNull}');
      final approvalId = created.value;
      final inboxPath = aiPath(Routes.aiProposalInbox, ownerAiId);
      final inbox = await expectOk(
        await call('GET', inboxPath, token: ownerToken),
      );
      final item = (inbox['items']! as List).single as Map<String, Object?>;
      expect(item['type'], 'image_approval');
      expect(item['itemId'], 'image_approval:$approvalId');
      expect((item['metadata']! as Map)['generationId'], 'gen-route-approval');
      expect((item['metadata']! as Map)['attachmentId'], 'att-route-approval');
      final itemPath = aiPath(Routes.aiProposalInboxItem, ownerAiId)
          .replaceFirst(
            '{itemId}',
            Uri.encodeComponent('image_approval:$approvalId'),
          );
      final approved = await expectOk(
        await call(
          'POST',
          itemPath,
          token: ownerToken,
          body: {'decision': 'reject'},
        ),
      );
      expect(approved, {
        'id': approvalId,
        'status': 'rejected',
        'applied': false,
      });
      expect(
        (await call(
          'POST',
          itemPath,
          token: ownerToken,
          body: {'decision': 'reject'},
        )).status,
        409,
      );
      final stored = (await db.query(
        'SELECT title, detail, payload FROM companion_image_approvals WHERE id = ?',
        [approvalId],
      )).single;
      expect(stored['title'], startsWith('v1:'));
      expect(stored['detail'], startsWith('v1:'));
      expect(stored['payload'], startsWith('v1:'));
    },
  );

  test(
    'migration 612 is applied once and a restart does not rerun it',
    () async {
      expect(await db.schemaVersion(), greaterThanOrEqualTo(612));
      await host.shutdown();
      final restarted = await buildHost(
        config: HostConfig(dataDir: directory.path),
        clock: clock,
      );
      addTearDown(restarted.shutdown);
      final restartedDb = restarted.registry.services.get<Database>();
      expect(await restartedDb.schemaVersion(), greaterThanOrEqualTo(612));
      final rows = await restartedDb.query(
        'SELECT version FROM schema_migrations WHERE version = 612',
      );
      expect(rows.length, 1);
    },
  );

  test('about-me: auth, empty state, save, encryption at rest, history and '
      'rollback', () async {
    final aboutMe = aiPath(Routes.aiAboutMe, ownerAiId);
    expect((await call('GET', aboutMe)).status, 401);
    expect((await call('GET', aboutMe, token: ownerToken)).status, 200);
    expect(
      (await call(
        'GET',
        aiPath(Routes.aiAboutMe, 'missing-ai'),
        token: ownerToken,
      )).status,
      404,
    );
    // Cross-owner AI is answered as 404, never as a different owner's data.
    expect(
      (await call(
        'GET',
        aiPath(Routes.aiAboutMe, otherAiId),
        token: ownerToken,
      )).status,
      404,
    );

    final tombstone = '她绝对不能外传的雷区-7f3a';
    final saved = await expectOk(
      await call(
        'PUT',
        aboutMe,
        token: ownerToken,
        body: {
          'profile': {
            'addressTerm': '小宝',
            'birthday': '06-15',
            'likes': '热牛奶、雨声',
            'taboos': tombstone,
            'routine': '晚睡晚起',
            'importantDays': [
              {'label': '在一起的第一天', 'date': '11-29', 'calendar': 'gregorian'},
              {'label': '她的生日', 'date': '06-01', 'calendar': 'lunar'},
            ],
            'timezoneOffsetMinutes': 480,
          },
        },
      ),
    );
    expect(saved['revision'], 1);
    final profile = saved['profile']! as Map<String, Object?>;
    expect(profile['addressTerm'], '小宝');
    expect((profile['importantDays']! as List).length, 2);

    // 敏感正文只以密文列存在：数据库文件里搜不到明文。
    final fileBytes = File('${directory.path}/host.sqlite').readAsBytesSync();
    final needle = utf8.encode(tombstone);
    var found = false;
    for (var i = 0; i + needle.length <= fileBytes.length; i++) {
      var match = true;
      for (var j = 0; j < needle.length; j++) {
        if (fileBytes[i + j] != needle[j]) {
          match = false;
          break;
        }
      }
      if (match) {
        found = true;
        break;
      }
    }
    expect(
      found,
      isFalse,
      reason: 'taboos must not appear in plaintext on disk',
    );

    // Optimistic concurrency: stale expected revision is a conflict.
    expect(
      (await call(
        'PUT',
        aboutMe,
        token: ownerToken,
        body: {
          'profile': {'likes': '咖啡'},
          'expectedRevision': 0,
        },
      )).status,
      409,
    );
    final updated = await expectOk(
      await call(
        'PUT',
        aboutMe,
        token: ownerToken,
        body: {
          'profile': {'likes': '咖啡、热牛奶'},
          'expectedRevision': 1,
          'reason': '本人修改',
        },
      ),
    );
    expect(updated['revision'], 2);
    expect((updated['profile']! as Map)['likes'], '咖啡、热牛奶');

    final history = await expectOk(
      await call('GET', '$aboutMe/history', token: ownerToken),
    );
    final items = history['items']! as List;
    expect(items.length, 2);
    expect((items.first as Map)['revision'], 2);
    expect((items.first as Map)['actor'], 'owner');
    expect(((items.first as Map)['fields'] as List), contains('likes'));

    final rolled = await expectOk(
      await call(
        'POST',
        '$aboutMe/rollback',
        token: ownerToken,
        body: {'revision': 1},
      ),
    );
    expect(rolled['revision'], 3);
    expect((rolled['profile']! as Map)['likes'], '热牛奶、雨声');
    final rolledHistory = await expectOk(
      await call('GET', '$aboutMe/history', token: ownerToken),
    );
    expect(
      ((rolledHistory['items']! as List).first as Map)['actor'],
      'rollback',
    );

    // Strict body validation.
    expect(
      (await call(
        'PUT',
        aboutMe,
        token: ownerToken,
        body: {
          'profile': {'unknownField': 'x'},
        },
      )).status,
      400,
    );
    expect(
      (await call(
        'PUT',
        aboutMe,
        token: ownerToken,
        body: {
          'profile': {'timezoneOffsetMinutes': 5000},
        },
      )).status,
      400,
    );
  });

  test('about-me proposal goes through the unified inbox and applies or '
      'expires', () async {
    final aboutMe = aiPath(Routes.aiAboutMe, ownerAiId);
    await expectOk(
      await call(
        'PUT',
        aboutMe,
        token: ownerToken,
        body: {
          'profile': {'addressTerm': '小宝'},
        },
      ),
    );
    final proposal = await expectOk(
      await call(
        'POST',
        Routes.aiAboutMeProposals.replaceFirst(
          '{aiId}',
          Uri.encodeComponent(ownerAiId),
        ),
        token: ownerToken,
        body: {
          'changes': {'addressTerm': '宝贝'},
          'reason': '她注意到你更喜欢被这样叫',
        },
      ),
    );
    expect(proposal['status'], 'pending');
    final proposalId = proposal['id']! as String;

    final inboxPath = aiPath(Routes.aiProposalInbox, ownerAiId);
    final inbox = await expectOk(
      await call('GET', inboxPath, token: ownerToken),
    );
    final items = inbox['items']! as List;
    expect(items.length, 1);
    final item = items.single as Map<String, Object?>;
    expect(item['type'], 'about_me');
    expect(item['itemId'], 'about_me:$proposalId');
    expect(item['detail'], '她注意到你更喜欢被这样叫');

    final approved = await expectOk(
      await call(
        'POST',
        aiPath(
          Routes.aiProposalInboxItem,
          ownerAiId,
        ).replaceFirst('{itemId}', Uri.encodeComponent('about_me:$proposalId')),
        token: ownerToken,
        body: {'decision': 'approve'},
      ),
    );
    expect(approved['status'], 'approved');
    expect(approved['applied'], true);
    final after = await expectOk(await call('GET', aboutMe, token: ownerToken));
    expect((after['profile']! as Map)['addressTerm'], '宝贝');
    final history = await expectOk(
      await call('GET', '$aboutMe/history', token: ownerToken),
    );
    expect(((history['items']! as List).first as Map)['actor'], 'ai_proposal');

    // Repeated decision is a conflict, not a silent success.
    expect(
      (await call(
        'POST',
        aiPath(
          Routes.aiProposalInboxItem,
          ownerAiId,
        ).replaceFirst('{itemId}', Uri.encodeComponent('about_me:$proposalId')),
        token: ownerToken,
        body: {'decision': 'reject'},
      )).status,
      409,
    );

    // Expired proposals represent nothing pending and cannot be approved.
    final second = await expectOk(
      await call(
        'POST',
        Routes.aiAboutMeProposals.replaceFirst(
          '{aiId}',
          Uri.encodeComponent(ownerAiId),
        ),
        token: ownerToken,
        body: {
          'changes': {'likes': '海边'},
          'reason': '旧提议',
        },
      ),
    );
    final secondId = second['id']! as String;
    clock.advance(const Duration(days: 31));
    await relogin();
    final expiredInbox = await expectOk(
      await call('GET', inboxPath, token: ownerToken),
    );
    expect((expiredInbox['items']! as List), isEmpty);
    expect(
      (await call(
        'POST',
        aiPath(
          Routes.aiProposalInboxItem,
          ownerAiId,
        ).replaceFirst('{itemId}', Uri.encodeComponent('about_me:$secondId')),
        token: ownerToken,
        body: {'decision': 'approve'},
      )).status,
      409,
    );
  });

  test('diary: without a model writer the host answers modelUnavailable and '
      'never fabricates content', () async {
    final diary = aiPath(Routes.aiDiary, ownerAiId);
    expect((await call('GET', diary)).status, 401);
    expect((await call('GET', diary, token: ownerToken)).status, 200);
    final empty = await expectOk(await call('GET', diary, token: ownerToken));
    expect(empty['items'], isEmpty);
    final generate = await call(
      'POST',
      aiPath(Routes.aiDiaryGenerate, ownerAiId),
      token: ownerToken,
      body: {'utcOffsetMinutes': 480},
    );
    expect(generate.status, 503);
    final after = await expectOk(await call('GET', diary, token: ownerToken));
    expect(after['items'], isEmpty);
  });

  test('commitments: confirmed schedule, state machine, alert points and '
      'reminder acknowledgement', () async {
    final commitments = aiPath(Routes.aiCommitments, ownerAiId);
    // 2026-12-05 10:00 +08:00 = 02:00Z.
    final created = await expectOk(
      await call(
        'POST',
        commitments,
        token: ownerToken,
        body: {
          'title': '一起看晚场电影',
          'startsAt': '2026-12-05T02:00:00.000Z',
          'utcOffsetMinutes': 480,
          'detail': '她选的片子',
        },
      ),
    );
    final commitment = created['commitment']! as Map<String, Object?>;
    final commitmentId = commitment['id']! as String;
    expect(commitment['status'], 'confirmed');
    expect(commitment['title'], '一起看晚场电影');
    final reminders = commitment['reminders']! as List;
    expect(reminders.length, 2);
    final dueByKind = <String, String>{
      for (final raw in reminders)
        (raw as Map)['kind'] as String: raw['dueAt'] as String,
    };
    // 当天 09:00 本地（+08）＝01:00Z；提前 3 天 09:00 本地＝2026-12-02T01:00:00Z。
    expect(dueByKind['same_day'], '2026-12-05T01:00:00.000Z');
    expect(dueByKind['three_days_before'], '2026-12-02T01:00:00.000Z');

    final list = await expectOk(
      await call('GET', commitments, token: ownerToken),
    );
    expect(((list['items']! as List).single as Map)['id'], commitmentId);

    final remindersPath = aiPath(Routes.aiCommitmentReminders, ownerAiId);
    // Nothing due at 2026-11-29T02:00Z.
    expect(
      ((await expectOk(
            await call('GET', remindersPath, token: ownerToken),
          ))['items']!
          as List),
      isEmpty,
    );
    clock.set(DateTime.utc(2026, 12, 2, 1)); // 提前 3 天 09:00 本地
    await relogin();
    final due = await expectOk(
      await call('GET', remindersPath, token: ownerToken),
    );
    final dueItems = due['items']! as List;
    expect(dueItems.length, 1);
    expect((dueItems.single as Map)['kind'], 'three_days_before');
    expect((dueItems.single as Map)['title'], '一起看晚场电影');

    final ackPath = aiPath(Routes.aiCommitmentReminderAck, ownerAiId)
        .replaceFirst('{commitmentId}', Uri.encodeComponent(commitmentId))
        .replaceFirst('{kind}', 'three_days_before');
    final acked = await expectOk(
      await call('POST', ackPath, token: ownerToken, body: const {}),
    );
    expect(acked['acknowledged'], true);
    expect(
      ((await expectOk(
            await call('GET', remindersPath, token: ownerToken),
          ))['items']!
          as List),
      isEmpty,
    );
    final repeatAck = await expectOk(
      await call('POST', ackPath, token: ownerToken, body: const {}),
    );
    expect(repeatAck['acknowledged'], false);

    clock.set(DateTime.utc(2026, 12, 5, 1));
    await relogin();
    final sameDay = await expectOk(
      await call('GET', remindersPath, token: ownerToken),
    );
    expect((sameDay['items']! as List).length, 1);
    expect(((sameDay['items']! as List).single as Map)['kind'], 'same_day');

    final completed = await expectOk(
      await call(
        'PATCH',
        aiPath(
          Routes.aiCommitment,
          ownerAiId,
        ).replaceFirst('{commitmentId}', Uri.encodeComponent(commitmentId)),
        token: ownerToken,
        body: {'status': 'completed'},
      ),
    );
    expect((completed['commitment']! as Map)['status'], 'completed');
    // A closed commitment cannot be reopened by a second transition.
    expect(
      (await call(
        'PATCH',
        aiPath(
          Routes.aiCommitment,
          ownerAiId,
        ).replaceFirst('{commitmentId}', Uri.encodeComponent(commitmentId)),
        token: ownerToken,
        body: {'status': 'cancelled'},
      )).status,
      409,
    );
    // Cross-owner AI: answered as not found.
    expect(
      (await call(
        'GET',
        aiPath(Routes.aiCommitments, otherAiId),
        token: ownerToken,
      )).status,
      404,
    );
  });

  test('commitment candidate is only a pending proposal until the owner '
      'approves it in the inbox', () async {
    final candidates = aiPath(Routes.aiCommitmentCandidates, ownerAiId);
    final created = await expectOk(
      await call(
        'POST',
        candidates,
        token: ownerToken,
        body: {
          'title': '周六下午整理房间',
          'startsAt': '2026-12-05T06:00:00.000Z',
          'utcOffsetMinutes': 480,
          'evidenceLevel': 'model_claim',
          'source': 'model_extract',
          'confidence': 55,
          'quote': '原话引用',
        },
      ),
    );
    final candidate = created['commitment']! as Map<String, Object?>;
    expect(candidate['status'], 'candidate');
    expect(candidate['evidenceLevel'], 'model_claim');
    final candidateId = candidate['id']! as String;

    // Candidates do not appear as confirmed schedules.
    final list = await expectOk(
      await call(
        'GET',
        aiPath(Routes.aiCommitments, ownerAiId),
        token: ownerToken,
      ),
    );
    expect(((list['items']! as List).single as Map)['status'], 'candidate');

    final inbox = await expectOk(
      await call(
        'GET',
        aiPath(Routes.aiProposalInbox, ownerAiId),
        token: ownerToken,
      ),
    );
    final item = (inbox['items']! as List).single as Map<String, Object?>;
    expect(item['type'], 'commitment_candidate');
    expect(item['itemId'], 'commitment_candidate:$candidateId');

    final approved = await expectOk(
      await call(
        'POST',
        aiPath(Routes.aiProposalInboxItem, ownerAiId).replaceFirst(
          '{itemId}',
          Uri.encodeComponent('commitment_candidate:$candidateId'),
        ),
        token: ownerToken,
        body: {'decision': 'approve'},
      ),
    );
    expect((approved['commitment']! as Map)['status'], 'confirmed');
    final after = await expectOk(
      await call(
        'GET',
        aiPath(Routes.aiCommitments, ownerAiId),
        token: ownerToken,
      ),
    );
    expect(((after['items']! as List).single as Map)['status'], 'confirmed');
    final reminderRows = await db.query(
      'SELECT reminder_kind FROM companion_commitment_reminders '
      'WHERE commitment_id = ?',
      [candidateId],
    );
    expect(reminderRows.length, 2);

    // Strict validation: unknown evidence level is rejected.
    expect(
      (await call(
        'POST',
        candidates,
        token: ownerToken,
        body: {
          'title': 'x',
          'startsAt': '2026-12-05T06:00:00.000Z',
          'utcOffsetMinutes': 480,
          'evidenceLevel': 'i_made_this_up',
        },
      )).status,
      400,
    );
  });

  test('inbox: rejects malformed decisions, unknown items and other owners; '
      'rejecting a candidate cancels it', () async {
    final candidate = await expectOk(
      await call(
        'POST',
        aiPath(Routes.aiCommitmentCandidates, ownerAiId),
        token: ownerToken,
        body: {
          'title': '一起去吃火锅',
          'startsAt': '2026-12-06T04:00:00.000Z',
          'utcOffsetMinutes': 480,
          'evidenceLevel': 'user_stated',
        },
      ),
    );
    final id = (candidate['commitment']! as Map)['id']! as String;
    final inboxPath = aiPath(Routes.aiProposalInbox, ownerAiId);
    final itemPath = aiPath(
      Routes.aiProposalInboxItem,
      ownerAiId,
    ).replaceFirst('{itemId}', Uri.encodeComponent('commitment_candidate:$id'));
    expect(
      (await call(
        'POST',
        itemPath,
        token: ownerToken,
        body: {'decision': 'maybe'},
      )).status,
      400,
    );
    expect(
      (await call(
        'POST',
        aiPath(
          Routes.aiProposalInboxItem,
          ownerAiId,
        ).replaceFirst('{itemId}', Uri.encodeComponent('no_such_type:x')),
        token: ownerToken,
        body: {'decision': 'approve'},
      )).status,
      400,
    );
    expect(
      (await call(
        'POST',
        itemPath,
        token: otherToken,
        body: {'decision': 'approve'},
      )).status,
      404,
    );
    final rejected = await expectOk(
      await call(
        'POST',
        itemPath,
        token: ownerToken,
        body: {'decision': 'reject'},
      ),
    );
    expect(rejected['status'], 'cancelled');
    final after = await expectOk(
      await call(
        'GET',
        aiPath(Routes.aiCommitments, ownerAiId),
        token: ownerToken,
      ),
    );
    expect(((after['items']! as List).single as Map)['status'], 'cancelled');
    final mode = await expectOk(
      await call('GET', inboxPath, token: ownerToken),
    );
    expect((mode['items']! as List), isEmpty);
  });

  test('inbox items expire automatically with an audit trail', () async {
    final candidate = await expectOk(
      await call(
        'POST',
        aiPath(Routes.aiCommitmentCandidates, ownerAiId),
        token: ownerToken,
        body: {
          'title': '候选人过期测试',
          'startsAt': '2026-12-06T04:00:00.000Z',
          'utcOffsetMinutes': 480,
          'evidenceLevel': 'model_claim',
        },
      ),
    );
    final id = (candidate['commitment']! as Map)['id']! as String;
    clock.advance(const Duration(days: 8));
    await relogin();
    final inbox = await expectOk(
      await call(
        'GET',
        aiPath(Routes.aiProposalInbox, ownerAiId),
        token: ownerToken,
      ),
    );
    expect((inbox['items']! as List), isEmpty);
    final row = (await db.query(
      'SELECT status FROM companion_commitments WHERE id = ?',
      [id],
    )).single;
    expect(row['status'], 'cancelled');
    final audit = await db.query(
      "SELECT action FROM audit_log WHERE target_id = ? "
      "AND action = 'commitment.candidateExpire'",
      [id],
    );
    expect(audit.length, 1);
  });
}
