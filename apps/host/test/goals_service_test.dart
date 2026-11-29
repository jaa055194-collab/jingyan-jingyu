/// CR-06 共同目标（习惯打卡）service 契约测试：真实 SQLite + AES-GCM 存储，
/// 覆盖创建归属校验、AI 目标独立、streak 连续/断档/跨 offset、同日幂等、
/// 归档、跨 owner 隔离、库内无明文标题/备注、审计不含正文与坏输入。
library;

import 'dart:convert';
import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/accounts/accounts_migrations.dart';
import 'package:jingyu_host/src/accounts/accounts_sql_store.dart';
import 'package:jingyu_host/src/accounts/db_authenticator.dart';
import 'package:jingyu_host/src/accounts/password_hasher.dart';
import 'package:jingyu_host/src/creative/goals/goal_migrations.dart';
import 'package:jingyu_host/src/creative/goals/goal_service.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
import 'package:jingyu_host/src/storage/migrations.dart';
import 'package:jingyu_host/src/storage/sqlite_audit_log.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:test/test.dart';

class _FastHasher extends PasswordHasher {
  @override
  Future<String> hashAsync(String password) async => 'test:$password';
  @override
  Future<bool> verifyAsync(String password, String encodedHash) async =>
      encodedHash == 'test:$password';
}

void main() {
  const password = 'goals-service-test-password';
  late Directory directory;
  late SqliteDatabase db;
  late AesGcmColumnCipher cipher;
  late AccountsDomain accounts;
  late FakeClock clock;
  late GoalService service;
  late AccountId owner;
  late AccountId other;
  late AccountId ownerAi;
  late AccountId otherAi;
  var nextId = 0;

  Future<Map<String, Object?>> createGoal({
    AccountId? asOwner,
    AccountId? subject,
    String title = '每日晨跑',
    String? note = '沿江五公里',
    int utcOffsetMinutes = 480,
  }) async {
    final result = await service.create(
      ownerAccountId: (asOwner ?? owner).value,
      subjectAccountId: (subject ?? owner).value,
      title: title,
      note: note,
      utcOffsetMinutes: utcOffsetMinutes,
    );
    expect(result.isOk, isTrue, reason: '${result.failureOrNull}');
    return result.value;
  }

  List<String> recentDays(Map<String, Object?> item) => [
    for (final row in item['recentDays']! as List)
      (row as Map)['day'] as String,
  ];

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('goals-service-');
    db = await SqliteDatabase.open(
      '${directory.path}/goals.sqlite',
      migrations: [...allMigrations, ...accountsMigrations, goalMigration],
    );
    cipher = AesGcmColumnCipher(List<int>.generate(32, (i) => i + 1));
    // 2026-11-29T02:00Z is 2026-11-29 10:00 at +08:00.
    clock = FakeClock(DateTime.utc(2026, 11, 29, 2));
    accounts = AccountsDomain(
      store: SqlAccountsStore(db),
      clock: clock,
      hasher: _FastHasher(),
    );
    owner = (await accounts.bootstrapAdmin(
      displayName: 'Owner',
      password: password,
    )).value;
    final ownerToken = (await accounts.login(
      owner,
      password,
      deviceName: 'owner-device',
    )).value.accessToken;
    final ownerSession = (await accounts.scope(ownerToken)).value;
    other = (await ownerSession.accounts.createHuman(
      displayName: 'Other',
      password: password,
    )).value;
    ownerAi = (await ownerSession.accounts.createAi(
      operator: owner,
      displayName: '小鲸',
    )).value;
    final otherToken = (await accounts.login(
      other,
      password,
      deviceName: 'other-device',
    )).value.accessToken;
    final otherSession = (await accounts.scope(otherToken)).value;
    otherAi = (await otherSession.accounts.createAi(
      operator: other,
      displayName: '别的AI',
    )).value;
    nextId = 0;
    service = GoalService(
      database: db,
      cipher: cipher,
      clock: clock,
      newId: () => 'goal-${++nextId}',
      writeAudit: SqliteAuditLog.recordInTransaction,
    );
  });

  tearDown(() async {
    cipher.dispose();
    await db.close();
    await directory.delete(recursive: true);
  });

  test(
    'create encrypts title/note, returns server streak shape, audits ids only',
    () async {
      final item = await createGoal();
      expect(item['id'], 'goal-1');
      expect(item['subjectAccountId'], owner.value);
      expect(item['subjectDisplayName'], 'Owner');
      expect(item['title'], '每日晨跑');
      expect(item['note'], '沿江五公里');
      expect(item['cadence'], 'daily');
      expect(item['utcOffsetMinutes'], 480);
      expect(item['archivedAt'], isNull);
      expect(item['checkDay'], '2026-11-29');
      expect(item['checkedToday'], isFalse);
      expect(item['currentStreak'], 0);
      expect(item['bestStreak'], 0);
      final days = recentDays(item);
      expect(days, [
        '2026-11-23',
        '2026-11-24',
        '2026-11-25',
        '2026-11-26',
        '2026-11-27',
        '2026-11-28',
        '2026-11-29',
      ]);
      expect(item['recentDays'], [
        for (final day in days) {'day': day, 'checked': false},
      ]);

      final raw = (await db.query('SELECT * FROM goals')).single;
      final storedTitle = raw['title'] as String;
      final storedNote = raw['note'] as String;
      expect(storedTitle, startsWith('v1:'));
      expect(storedNote, startsWith('v1:'));
      expect(storedTitle, isNot(contains('每日晨跑')));
      expect(storedNote, isNot(contains('沿江五公里')));
      // AAD binds owner + id: a title copied to another row cannot decrypt.
      expect(
        cipher
            .decrypt(storedTitle, aad: 'goals:title:${owner.value}:goal-1')
            .value,
        '每日晨跑',
      );
      expect(
        cipher
            .decrypt(storedTitle, aad: 'goals:title:${owner.value}:goal-2')
            .isErr,
        isTrue,
      );

      final audit = await db.query('SELECT * FROM audit_log');
      expect(audit, hasLength(1));
      expect(audit.single['action'], 'goal.create');
      expect(audit.single['target_kind'], 'goal');
      expect(audit.single['target_id'], 'goal-1');
      expect(audit.single['actor_id'], owner.value);
      final serialized = jsonEncode(audit);
      expect(serialized, isNot(contains('每日晨跑')));
      expect(serialized, isNot(contains('沿江五公里')));
    },
  );

  test('rejects invalid or non-owned subjects without writing', () async {
    for (final subject in [other, otherAi, AccountId.parse('nobody')]) {
      final result = await service.create(
        ownerAccountId: owner.value,
        subjectAccountId: subject.value,
        title: '目标',
        utcOffsetMinutes: 480,
      );
      expect(result.isErr, isTrue);
      expect(result.failureOrNull!.code, FailureCode.notFound);
    }
    // An AI removed from the owner's management list is not a valid subject.
    final ownerToken = (await accounts.login(
      owner,
      password,
      deviceName: 'owner-device-2',
    )).value.accessToken;
    final session = (await accounts.scope(ownerToken)).value;
    expect((await session.accounts.disable(ownerAi)).isOk, isTrue);
    final disabled = await service.create(
      ownerAccountId: owner.value,
      subjectAccountId: ownerAi.value,
      title: '目标',
      utcOffsetMinutes: 480,
    );
    expect(disabled.isErr, isTrue);
    expect(disabled.failureOrNull!.code, FailureCode.notFound);
    expect(await db.query('SELECT id FROM goals'), isEmpty);
  });

  test('rejects out-of-range title/note/offset and bad ids', () async {
    final cases = <({String title, String? note, int offset})>[
      (title: '', note: null, offset: 480),
      (title: '   ', note: null, offset: 480),
      (title: 'x' * 101, note: null, offset: 480),
      (title: 'ok', note: 'n' * 501, offset: 480),
      (title: 'ok', note: null, offset: -721),
      (title: 'ok', note: null, offset: 841),
    ];
    for (final one in cases) {
      final result = await service.create(
        ownerAccountId: owner.value,
        subjectAccountId: owner.value,
        title: one.title,
        note: one.note,
        utcOffsetMinutes: one.offset,
      );
      expect(result.isErr, isTrue, reason: '${one.title}/${one.note}');
      expect(result.failureOrNull!.code, FailureCode.invalidArgument);
    }
    final badId = await service.create(
      ownerAccountId: 'bad/id',
      subjectAccountId: owner.value,
      title: 'ok',
      utcOffsetMinutes: 480,
    );
    expect(badId.failureOrNull!.code, FailureCode.invalidArgument);
    expect(await db.query('SELECT id FROM goals'), isEmpty);
  });

  test(
    'AI subject goal is independent, lists with display name and owns its streak',
    () async {
      final aiGoal = await createGoal(subject: ownerAi, title: '每日喝水');
      final mine = await createGoal(title: '每日晨跑');
      expect(aiGoal['subjectAccountId'], ownerAi.value);
      expect(aiGoal['subjectDisplayName'], '小鲸');
      expect(mine['subjectAccountId'], owner.value);

      clock.advance(const Duration(days: 1));
      final checked = await service.checkIn(
        ownerAccountId: owner.value,
        goalId: aiGoal['id']! as String,
      );
      expect(checked.isOk, isTrue);
      expect((checked.value['goal']! as Map)['currentStreak'], 1);

      final listed = await service.list(ownerAccountId: owner.value);
      expect(listed.isOk, isTrue);
      final byId = {for (final row in listed.value) row['id']: row};
      expect(byId.keys.toSet(), {'goal-1', 'goal-2'});
      expect(byId['goal-1']!['currentStreak'], 1);
      expect(byId['goal-2']!['currentStreak'], 0);
      expect(byId['goal-2']!['checkedToday'], isFalse);
    },
  );

  test(
    'unchecked today keeps the streak ending yesterday; a gap breaks it',
    () async {
      final goal = await createGoal();
      for (var day = 0; day < 3; day++) {
        if (day > 0) clock.advance(const Duration(days: 1));
        final result = await service.checkIn(
          ownerAccountId: owner.value,
          goalId: goal['id']! as String,
        );
        expect(result.isOk, isTrue);
      }
      // 11-29, 11-30, 12-01 are checked; move to 12-02 with no check yet.
      clock.advance(const Duration(days: 1));
      final fresh = await service.list(ownerAccountId: owner.value);
      expect(fresh.value.single['checkedToday'], isFalse);
      expect(fresh.value.single['checkDay'], '2026-12-02');
      expect(fresh.value.single['currentStreak'], 3);
      expect(fresh.value.single['bestStreak'], 3);
      final checkedDays = [
        for (final row in fresh.value.single['recentDays']! as List)
          if ((row as Map)['checked'] == true) row['day'],
      ];
      expect(checkedDays, ['2026-11-29', '2026-11-30', '2026-12-01']);

      // Skip 12-02 and check 12-03: the run is broken.
      clock.advance(const Duration(days: 1));
      final broken = await service.checkIn(
        ownerAccountId: owner.value,
        goalId: goal['id']! as String,
      );
      expect((broken.value['goal']! as Map)['currentStreak'], 1);
      expect((broken.value['goal']! as Map)['bestStreak'], 3);

      // Best streak uses the longest historical run, not only the latest.
      clock.advance(const Duration(days: 1));
      await service.checkIn(
        ownerAccountId: owner.value,
        goalId: goal['id']! as String,
      );
      clock.advance(const Duration(days: 1));
      final longest = await service.checkIn(
        ownerAccountId: owner.value,
        goalId: goal['id']! as String,
      );
      expect((longest.value['goal']! as Map)['currentStreak'], 3);
      expect((longest.value['goal']! as Map)['bestStreak'], 3);
    },
  );

  test(
    'check_day is computed from the goal explicit UTC offset, not host locale',
    () async {
      // 2026-11-29T22:30Z: +14:00 is already 11-30, -12:00 is still 11-29 10:30.
      clock.set(DateTime.utc(2026, 11, 29, 22, 30));
      final east = await createGoal(
        title: '东十四区',
        utcOffsetMinutes: 840,
        note: null,
      );
      final west = await createGoal(
        title: '西十二区',
        utcOffsetMinutes: -720,
        note: null,
      );
      expect(east['checkDay'], '2026-11-30');
      expect(west['checkDay'], '2026-11-29');

      final eastCheck = await service.checkIn(
        ownerAccountId: owner.value,
        goalId: east['id']! as String,
      );
      final westCheck = await service.checkIn(
        ownerAccountId: owner.value,
        goalId: west['id']! as String,
      );
      expect((eastCheck.value['goal']! as Map)['checkDay'], '2026-11-30');
      expect((westCheck.value['goal']! as Map)['checkDay'], '2026-11-29');
      final raw = await db.query(
        'SELECT goal_id, check_day FROM goal_checks ORDER BY goal_id',
      );
      expect(raw, [
        {'goal_id': 'goal-1', 'check_day': '2026-11-30'},
        {'goal_id': 'goal-2', 'check_day': '2026-11-29'},
      ]);
      // Recent 7 days also follow each goal's own offset.
      expect(recentDays(east).last, '2026-11-30');
      expect(recentDays(west).last, '2026-11-29');
    },
  );

  test(
    'same-day check-in is idempotent; the client cannot pass a date',
    () async {
      final goal = await createGoal();
      final first = await service.checkIn(
        ownerAccountId: owner.value,
        goalId: goal['id']! as String,
      );
      expect(first.value['duplicate'], isFalse);
      final second = await service.checkIn(
        ownerAccountId: owner.value,
        goalId: goal['id']! as String,
      );
      expect(second.value['duplicate'], isTrue);
      expect((second.value['goal']! as Map)['currentStreak'], 1);
      expect(await db.query('SELECT * FROM goal_checks'), hasLength(1));
      final audits = await db.query(
        "SELECT action FROM audit_log WHERE action = 'goal.check'",
      );
      expect(audits, hasLength(1));

      final undo = await service.undoCheck(
        ownerAccountId: owner.value,
        goalId: goal['id']! as String,
      );
      expect(undo.isOk, isTrue);
      expect(undo.value['removed'], isTrue);
      expect((undo.value['goal']! as Map)['checkedToday'], isFalse);
      expect(await db.query('SELECT * FROM goal_checks'), isEmpty);
      final undoAgain = await service.undoCheck(
        ownerAccountId: owner.value,
        goalId: goal['id']! as String,
      );
      expect(undoAgain.value['removed'], isFalse);
      final undoAudits = await db.query(
        "SELECT action FROM audit_log WHERE action = 'goal.checkUndo'",
      );
      expect(undoAudits, hasLength(1));
    },
  );

  test(
    'archive/unarchive preserves history and blocks new check-ins',
    () async {
      final goal = await createGoal();
      await service.checkIn(
        ownerAccountId: owner.value,
        goalId: goal['id']! as String,
      );
      final archived = await service.patch(
        ownerAccountId: owner.value,
        goalId: goal['id']! as String,
        archived: true,
      );
      expect(archived.isOk, isTrue);
      expect(archived.value['archivedAt'], isNotNull);
      expect(archived.value['currentStreak'], 1);

      final blocked = await service.checkIn(
        ownerAccountId: owner.value,
        goalId: goal['id']! as String,
      );
      expect(blocked.isErr, isTrue);
      expect(blocked.failureOrNull!.code, FailureCode.conflict);

      final listed = await service.list(ownerAccountId: owner.value);
      expect(listed.value.single['archivedAt'], isNotNull);
      expect(listed.value.single['currentStreak'], 1);

      final restored = await service.patch(
        ownerAccountId: owner.value,
        goalId: goal['id']! as String,
        archived: false,
      );
      expect(restored.value['archivedAt'], isNull);
      final allowed = await service.checkIn(
        ownerAccountId: owner.value,
        goalId: goal['id']! as String,
      );
      expect(allowed.isOk, isTrue);
    },
  );

  test(
    'patch updates encrypted title/note and cannot touch another owner',
    () async {
      final goal = await createGoal();
      final patched = await service.patch(
        ownerAccountId: owner.value,
        goalId: goal['id']! as String,
        replaceTitle: true,
        title: '晚间阅读',
        replaceNote: true,
        note: null,
      );
      expect(patched.isOk, isTrue);
      expect(patched.value['title'], '晚间阅读');
      expect(patched.value['note'], isNull);
      final raw = (await db.query('SELECT * FROM goals')).single;
      expect(raw['title'] as String, isNot(contains('晚间阅读')));
      expect(raw['note'], isNull);

      final foreign = await service.patch(
        ownerAccountId: other.value,
        goalId: 'goal-1',
        replaceTitle: true,
        title: 'hijack',
      );
      expect(foreign.isErr, isTrue);
      expect(foreign.failureOrNull!.code, FailureCode.notFound);
      expect(
        (await db.query('SELECT title FROM goals')).single['title'],
        isNot(contains('hijack')),
      );
    },
  );

  test('cross-owner list, check-in and undo stay isolated', () async {
    final goal = await createGoal();
    final otherList = await service.list(ownerAccountId: other.value);
    expect(otherList.value, isEmpty);

    final otherCheck = await service.checkIn(
      ownerAccountId: other.value,
      goalId: goal['id']! as String,
    );
    expect(otherCheck.failureOrNull!.code, FailureCode.notFound);
    final otherUndo = await service.undoCheck(
      ownerAccountId: other.value,
      goalId: goal['id']! as String,
    );
    expect(otherUndo.failureOrNull!.code, FailureCode.notFound);
    expect(await db.query('SELECT * FROM goal_checks'), isEmpty);
  });

  test('unknown goal ids and archived undo are answered honestly', () async {
    expect(
      (await service.checkIn(
        ownerAccountId: owner.value,
        goalId: 'missing',
      )).failureOrNull!.code,
      FailureCode.notFound,
    );
    expect(
      (await service.patch(
        ownerAccountId: owner.value,
        goalId: 'missing',
        archived: true,
      )).failureOrNull!.code,
      FailureCode.notFound,
    );
    final goal = await createGoal();
    await service.checkIn(
      ownerAccountId: owner.value,
      goalId: goal['id']! as String,
    );
    await service.patch(
      ownerAccountId: owner.value,
      goalId: goal['id']! as String,
      archived: true,
    );
    // Correcting a mistaken check on an archived goal is still allowed; it
    // never creates a new check-in.
    final undo = await service.undoCheck(
      ownerAccountId: owner.value,
      goalId: goal['id']! as String,
    );
    expect(undo.isOk, isTrue);
    expect(undo.value['removed'], isTrue);
  });

  test(
    'corrupted stored ciphertext fails closed instead of leaking partial data',
    () async {
      final goal = await createGoal();
      await db.execute('UPDATE goals SET title = ? WHERE id = ?', [
        'v1:AAAA',
        goal['id'],
      ]);
      final listed = await service.list(ownerAccountId: owner.value);
      expect(listed.isErr, isTrue);
      expect(listed.failureOrNull!.code, FailureCode.internal);
    },
  );
}
