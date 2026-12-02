/// CR-08 AI 群主持人服务契约测试：A-4 公开策略联动、真实 SQLite、
/// 行为枚举、间隔/日限额/@ 闸门、关闭即时生效、权限与重启持久化。
library;

import 'dart:convert';
import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/accounts/accounts_migrations.dart';
import 'package:jingyu_host/src/accounts/accounts_sql_store.dart';
import 'package:jingyu_host/src/accounts/db_authenticator.dart';
import 'package:jingyu_host/src/accounts/password_hasher.dart';
import 'package:jingyu_host/src/creative/hosting/hosting_migrations.dart';
import 'package:jingyu_host/src/creative/hosting/hosting_service.dart';
import 'package:jingyu_host/src/messages/messages_migrations.dart';
import 'package:jingyu_host/src/social/group_ai_migrations.dart';
import 'package:jingyu_host/src/social/group_ai_policy.dart';
import 'package:jingyu_host/src/social/social_migrations.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
import 'package:jingyu_host/src/storage/migrations.dart';
import 'package:jingyu_host/src/storage/sqlite_audit_log.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:test/test.dart';

class _FastHasher extends PasswordHasher {
  @override
  Future<String> hashAsync(String value) async => 'test:$value';

  @override
  Future<bool> verifyAsync(String value, String encodedHash) async =>
      encodedHash == 'test:$value';
}

void main() {
  const secret = 'hosting-service-test-secret';
  const groupId = 'group-a';
  late Directory directory;
  late SqliteDatabase db;
  late AesGcmColumnCipher cipher;
  late FakeClock clock;
  late HostingService service;
  late AccountId owner;
  late AccountId other;
  late AccountId ai;
  var nextId = 0;

  HostingService createService() => HostingService(
    database: db,
    cipher: cipher,
    clock: clock,
    newId: () => 'hosting-${++nextId}',
    writeAudit: SqliteAuditLog.recordInTransaction,
  );

  GroupAiPolicy ownerPolicy() =>
      GroupAiPolicy.configuration(actorId: owner, database: db, clock: clock);

  Future<Result<Map<String, Object?>>> configure({
    bool? enabled,
    int? dailyCap,
    int? minIntervalSeconds,
    AccountId? actor,
  }) => service.updateSettings(
    ownerAccountId: (actor ?? owner).value,
    conversationId: groupId,
    enabled: enabled,
    dailyCap: dailyCap,
    minIntervalSeconds: minIntervalSeconds,
  );

  Future<Result<Map<String, Object?>>> evaluate({
    String type = 'daily_topic',
    bool mentioned = false,
    int offset = 480,
    String aiId = '',
  }) => service.evaluateAction(
    conversationId: groupId,
    aiAccountId: aiId.isEmpty ? ai.value : aiId,
    actionType: type,
    mentioned: mentioned,
    utcOffsetMinutes: offset,
  );

  Future<Result<Map<String, Object?>>> record({
    String type = 'daily_topic',
    bool mentioned = false,
    int offset = 480,
  }) => service.recordAction(
    conversationId: groupId,
    aiAccountId: ai.value,
    actionType: type,
    mentioned: mentioned,
    utcOffsetMinutes: offset,
  );

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('hosting-service-');
    db = await SqliteDatabase.open(
      '${directory.path}/hosting.sqlite',
      migrations: [
        ...allMigrations,
        ...accountsMigrations,
        ...messagesMigrations,
        ...socialMigrations,
        groupAiMigration,
        hostingMigration,
      ],
    );
    cipher = AesGcmColumnCipher(List<int>.generate(32, (i) => i + 7));
    clock = FakeClock(DateTime.utc(2026, 11, 29, 2));
    final accounts = AccountsDomain(
      store: SqlAccountsStore(db),
      clock: clock,
      hasher: _FastHasher(),
    );
    owner = (await accounts.bootstrapAdmin(
      displayName: 'Owner',
      password: secret,
    )).value;
    final ownerToken = (await accounts.login(
      owner,
      secret,
      deviceName: 'owner device',
    )).value.accessToken;
    final ownerSession = (await accounts.scope(ownerToken)).value;
    other = (await ownerSession.accounts.createHuman(
      displayName: 'Other',
      password: secret,
    )).value;
    ai = (await ownerSession.accounts.createAi(
      operator: owner,
      displayName: '小鲸',
    )).value;
    await db.execute(
      "INSERT INTO social_conversations VALUES (?, ?, 'Group', 'all', 0)",
      [groupId, owner.value],
    );
    for (final member in [owner, other, ai]) {
      await db.execute('INSERT INTO social_members VALUES (?, ?, 0, 1)', [
        groupId,
        member.value,
      ]);
    }
    nextId = 0;
    service = createService();
  });

  tearDown(() async {
    cipher.dispose();
    await db.close();
    await directory.delete(recursive: true);
  });

  test(
    'owner enable invokes A-4, records a topic and survives restart',
    () async {
      final enabled = await configure(
        enabled: true,
        dailyCap: 2,
        minIntervalSeconds: 45,
      );
      expect(enabled.isOk, isTrue, reason: '${enabled.failureOrNull}');
      expect(enabled.value, {
        'enabled': true,
        'dailyCap': 2,
        'minIntervalSeconds': 45,
        'autonomousInterjection': true,
      });
      final linked = await ownerPolicy().getSettings(
        ConversationId.parse(groupId),
      );
      expect(linked.value.hosting, isTrue);
      expect(linked.value.autonomousInterjection, isTrue);
      expect(linked.value.minInterval, const Duration(seconds: 45));

      expect((await evaluate()).value['allowed'], isTrue);
      final recorded = await record();
      expect(recorded.isOk, isTrue, reason: '${recorded.failureOrNull}');
      expect(recorded.value['id'], 'hosting-1');
      expect(recorded.value['actionType'], 'daily_topic');
      expect(recorded.value['status'], 'intent_recorded');
      final raw = (await db.query(
        'SELECT * FROM hosting_action_records',
      )).single;
      expect(raw['action_type'], 'daily_topic');
      expect(raw['mentioned'], 0);
      expect(
        await db.query(
          'SELECT version FROM schema_migrations WHERE version=807',
        ),
        hasLength(1),
      );

      await db.close();
      db = await SqliteDatabase.open(
        '${directory.path}/hosting.sqlite',
        migrations: [
          ...allMigrations,
          ...accountsMigrations,
          ...messagesMigrations,
          ...socialMigrations,
          groupAiMigration,
          hostingMigration,
        ],
      );
      service = createService();
      final listed = await service.listRecords(
        ownerAccountId: owner.value,
        conversationId: groupId,
      );
      expect((listed.value['items']! as List), hasLength(1));
      expect(
        ((listed.value['items']! as List).single as Map)['id'],
        'hosting-1',
      );
    },
  );

  test(
    'recordAction enforces the configured interval including the 30s floor',
    () async {
      expect(
        (await configure(minIntervalSeconds: 29)).failureOrNull!.code,
        FailureCode.invalidArgument,
      );
      await configure(enabled: true, dailyCap: 10, minIntervalSeconds: 30);
      expect((await record()).isOk, isTrue);
      final immediate = await evaluate();
      expect(immediate.value['allowed'], isFalse);
      expect(immediate.value['reason'], 'minInterval');
      expect((await record()).failureOrNull!.code, FailureCode.rateLimited);
      clock.advance(const Duration(seconds: 29));
      expect((await evaluate()).value['allowed'], isFalse);
      clock.advance(const Duration(seconds: 1));
      expect((await evaluate()).value['allowed'], isTrue);
    },
  );

  test(
    'daily cap rejects later hosting intents even after interval elapses',
    () async {
      await configure(enabled: true, dailyCap: 1, minIntervalSeconds: 30);
      expect((await record()).isOk, isTrue);
      clock.advance(const Duration(seconds: 31));
      final limited = await evaluate();
      expect(limited.value['allowed'], isFalse);
      expect(limited.value['reason'], 'dailyCap');
      expect((await record()).failureOrNull!.code, FailureCode.rateLimited);
      expect(
        await db.query('SELECT * FROM hosting_action_records'),
        hasLength(1),
      );
    },
  );

  test('disable takes effect immediately for evaluate and record', () async {
    await configure(enabled: true, dailyCap: 3);
    expect((await evaluate()).value['allowed'], isTrue);
    final disabled = await configure(enabled: false);
    expect(disabled.value['enabled'], isFalse);
    expect(disabled.value['autonomousInterjection'], isFalse);
    final decision = await evaluate(mentioned: true);
    expect(decision.value['allowed'], isFalse);
    expect(decision.value['reason'], 'disabled');
    expect(
      (await record(mentioned: true)).failureOrNull!.code,
      FailureCode.conflict,
    );
    expect(await db.query('SELECT * FROM hosting_action_records'), isEmpty);
  });

  test(
    'unmentioned intent needs autonomous interjection while mention bypasses it',
    () async {
      await configure(enabled: true, dailyCap: 3);
      await db.execute(
        'UPDATE group_ai_settings SET autonomous_interjection=0 WHERE group_id=?',
        [groupId],
      );
      final blocked = await evaluate();
      expect(blocked.value['allowed'], isFalse);
      expect(blocked.value['reason'], 'autonomousInterjection');
      expect((await record()).failureOrNull!.code, FailureCode.forbidden);
      expect((await evaluate(mentioned: true)).value['allowed'], isTrue);
      expect((await record(mentioned: true)).isOk, isTrue);
    },
  );

  test(
    'all five hosting behavior types persist as bounded intent records',
    () async {
      await configure(enabled: true, dailyCap: 5);
      const types = [
        'daily_topic',
        'icebreaker_question',
        'organize_poll',
        'chain_reminder',
        'group_highlights',
      ];
      for (var index = 0; index < types.length; index++) {
        if (index > 0) clock.advance(const Duration(seconds: 31));
        final result = await record(type: types[index], mentioned: true);
        expect(
          result.isOk,
          isTrue,
          reason: '${types[index]}: ${result.failureOrNull}',
        );
      }
      final listed = await service.listRecords(
        ownerAccountId: owner.value,
        conversationId: groupId,
      );
      final items = listed.value['items']! as List;
      expect(items, hasLength(5));
      expect(
        items.map((row) => (row as Map)['actionType']).toSet(),
        types.toSet(),
      );
      expect(
        (await evaluate(type: 'unknown')).failureOrNull!.code,
        FailureCode.invalidArgument,
      );
    },
  );

  test(
    'real AI messages and existing admissions both start the interval clock',
    () async {
      await configure(enabled: true, dailyCap: 5);
      await db.execute(
        'INSERT INTO messages(message_id,conversation_id,seq,sender_id,client_msg_id,kind,body,sent_at) VALUES(?,?,?,?,?,?,?,?)',
        [
          'message-1',
          groupId,
          1,
          ai.value,
          'client-1',
          'text',
          'sealed',
          clock.now().toUtc().toIso8601String(),
        ],
      );
      expect((await evaluate(mentioned: true)).value['reason'], 'minInterval');
      clock.advance(const Duration(seconds: 30));
      expect((await evaluate(mentioned: true)).value['allowed'], isTrue);
      await db.execute(
        'INSERT INTO group_ai_admissions(group_id,ai_id,round_id,mentioned,posted_at,budget_day,offset_minutes) VALUES(?,?,?,?,?,?,?)',
        [
          groupId,
          ai.value,
          'round-1',
          1,
          clock.now().toUtc().millisecondsSinceEpoch,
          '2026-11-29',
          480,
        ],
      );
      expect((await evaluate(mentioned: true)).value['reason'], 'minInterval');
      expect(await db.query('SELECT * FROM hosting_action_records'), isEmpty);
    },
  );

  test(
    'only the active human group owner manages/reads and bad input is rejected',
    () async {
      expect(
        (await configure(actor: other, enabled: true)).failureOrNull!.code,
        FailureCode.forbidden,
      );
      expect(
        (await service.getSettings(
          ownerAccountId: other.value,
          conversationId: groupId,
        )).failureOrNull!.code,
        FailureCode.forbidden,
      );
      expect(
        (await service.listRecords(
          ownerAccountId: other.value,
          conversationId: groupId,
        )).failureOrNull!.code,
        FailureCode.forbidden,
      );
      expect(
        (await service.getSettings(
          ownerAccountId: owner.value,
          conversationId: 'missing',
        )).failureOrNull!.code,
        FailureCode.notFound,
      );
      for (final result in [
        await configure(dailyCap: -1),
        await configure(minIntervalSeconds: 29),
        await evaluate(offset: 841),
        await evaluate(aiId: other.value),
      ]) {
        expect(
          result.failureOrNull!.code,
          anyOf(FailureCode.invalidArgument, FailureCode.notFound),
        );
      }
    },
  );

  test(
    'public policy supports successive shared intervals and legacy omission',
    () async {
      final group = ConversationId.parse(groupId);
      final policy = ownerPolicy();
      final first = await policy.updateSettings(
        group,
        const GroupAiSettings(
          dailyCap: 4,
          minInterval: Duration(seconds: 45),
          hosting: true,
        ),
      );
      expect(first.isOk, isTrue, reason: '${first.failureOrNull}');
      expect(
        (await policy.getSettings(group)).value.minInterval,
        const Duration(seconds: 45),
      );

      final second = await policy.updateSettings(
        group,
        const GroupAiSettings(
          dailyCap: 5,
          minInterval: Duration(seconds: 60),
          hosting: true,
        ),
      );
      expect(second.isOk, isTrue, reason: '${second.failureOrNull}');
      final afterSecond = (await policy.getSettings(group)).value;
      expect(afterSecond.dailyCap, 5);
      expect(afterSecond.minInterval, const Duration(seconds: 60));
      expect(afterSecond.autonomousInterjection, isTrue);

      final legacy = await policy.updateSettings(
        group,
        const GroupAiSettings(dailyCap: 6, hosting: true),
      );
      expect(legacy.isOk, isTrue, reason: '${legacy.failureOrNull}');
      expect(
        (await policy.getSettings(group)).value.minInterval,
        const Duration(seconds: 60),
      );

      final rejected = await policy.updateSettings(
        group,
        const GroupAiSettings(
          dailyCap: 99,
          minInterval: Duration(seconds: 29),
          hosting: false,
        ),
      );
      expect(rejected.failureOrNull?.code, FailureCode.invalidArgument);
      final afterRejected = (await policy.getSettings(group)).value;
      expect(afterRejected.dailyCap, 6);
      expect(afterRejected.minInterval, const Duration(seconds: 60));
      expect(afterRejected.hosting, isTrue);
      expect(afterRejected.autonomousInterjection, isTrue);
    },
  );

  test(
    'invalid interval cannot partially replace existing hosting settings',
    () async {
      await configure(enabled: true, dailyCap: 4, minIntervalSeconds: 45);
      final before = (await db.query(
        'SELECT * FROM group_ai_settings WHERE group_id=?',
        [groupId],
      )).single;

      final rejected = await configure(
        enabled: false,
        dailyCap: 99,
        minIntervalSeconds: 29,
      );
      expect(rejected.failureOrNull?.code, FailureCode.invalidArgument);
      expect(
        (await db.query('SELECT * FROM group_ai_settings WHERE group_id=?', [
          groupId,
        ])).single,
        before,
      );
    },
  );

  test('settings audit failure rolls back every updated field', () async {
    await configure(enabled: true, dailyCap: 4, minIntervalSeconds: 45);
    final before = (await db.query(
      'SELECT * FROM group_ai_settings WHERE group_id=?',
      [groupId],
    )).single;
    service = HostingService(
      database: db,
      cipher: cipher,
      clock: clock,
      newId: () => 'hosting-${++nextId}',
      writeAudit: (tx, entry) async {
        if (entry.action == 'hosting.settings.update') {
          throw StateError('injected settings audit failure');
        }
        await SqliteAuditLog.recordInTransaction(tx, entry);
      },
    );

    await expectLater(
      configure(enabled: false, dailyCap: 9, minIntervalSeconds: 60),
      throwsStateError,
    );
    expect(
      (await db.query('SELECT * FROM group_ai_settings WHERE group_id=?', [
        groupId,
      ])).single,
      before,
    );
    expect(
      await db.query(
        "SELECT * FROM audit_log WHERE action='hosting.settings.update'",
      ),
      hasLength(1),
    );
  });

  test(
    'concurrent partial updates serialize without interval regression',
    () async {
      await configure(enabled: true, dailyCap: 4, minIntervalSeconds: 45);
      final results = await Future.wait([
        configure(minIntervalSeconds: 60),
        configure(enabled: false),
      ]);
      for (final result in results) {
        expect(result.isOk, isTrue, reason: '${result.failureOrNull}');
      }

      final effective = (await ownerPolicy().getSettings(
        ConversationId.parse(groupId),
      )).value;
      expect(effective.dailyCap, 4);
      expect(effective.minInterval, const Duration(seconds: 60));
      expect(effective.autonomousInterjection, effective.hosting);
    },
  );

  test('accepted intent audit contains only its id and action', () async {
    await configure(enabled: true, dailyCap: 1);
    await record(mentioned: true);
    final audit = (await db.query(
      "SELECT * FROM audit_log WHERE action='hosting.action.record'",
    )).single;
    expect(audit['target_kind'], 'hosting_action');
    expect(audit['target_id'], 'hosting-1');
    expect(jsonDecode(audit['meta']! as String), isEmpty);
  });
}
