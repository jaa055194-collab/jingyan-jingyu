/// FR-37 真实 VisitAccessPolicy（只读 social 关系表 + 持久接待开关）契约测试。
///
/// 覆盖好友、拉黑（含 AI→operator 继承）、账号可用性，以及按主人持久化的
/// AI 接待开关（默认开、可关，跨数据库重开仍生效）。
library;

import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/accounts/accounts_migrations.dart';
import 'package:jingyu_host/src/social/friendship_migrations.dart';
import 'package:jingyu_host/src/storage/migrations.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:jingyu_host/src/world/database_visit_access_policy.dart';
import 'package:jingyu_host/src/world/sqlite_reception_settings_store.dart';
import 'package:jingyu_host/src/world/world_migrations.dart';
import 'package:test/test.dart';

void main() {
  late Directory directory;
  late SqliteDatabase database;
  late DatabaseVisitAccessPolicy policy;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('world-policy-');
    database = await SqliteDatabase.open(
      '${directory.path}/host.sqlite',
      migrations: [
        ...allMigrations,
        ...accountsMigrations,
        friendshipMigration,
        ...worldMigrations,
      ],
    );
    policy = DatabaseVisitAccessPolicy(database: database);
  });

  tearDown(() async {
    await database.close();
    await directory.delete(recursive: true);
  });

  Future<void> addHuman(String id, {int disabled = 0}) => database.execute(
    "INSERT INTO account VALUES (?,?,'human',0,?,'h',0,0)",
    [id, id, disabled],
  );

  Future<void> addAi(String id, String operator) async {
    await database.execute(
      "INSERT INTO account VALUES (?,?,'ai',0,0,NULL,0,0)",
      [id, id],
    );
    await database.execute('INSERT INTO ai_operator VALUES (?,?)', [
      id,
      operator,
    ]);
  }

  Future<void> befriend(String a, String b) async {
    final pair = a.compareTo(b) < 0 ? [a, b] : [b, a];
    await database.execute('INSERT INTO friendships VALUES (?,?,0)', pair);
  }

  Future<void> block(String blocker, String target) => database.execute(
    'INSERT INTO account_blocks VALUES (?,?,0)',
    [blocker, target],
  );

  test('好友关系来自 friendships 表', () async {
    await addHuman('a');
    await addHuman('b');
    expect(await policy.areFriends('a', 'b'), isFalse);
    await befriend('a', 'b');
    expect(await policy.areFriends('a', 'b'), isTrue);
    expect(await policy.areFriends('b', 'a'), isTrue);
  });

  test('拉黑：isBlocked 双向可见，且好友关系失效', () async {
    await addHuman('a');
    await addHuman('b');
    await befriend('a', 'b');
    await block('b', 'a');
    expect(await policy.isBlocked('a', 'b'), isTrue);
    expect(await policy.isBlocked('b', 'a'), isTrue);
    expect(await policy.areFriends('a', 'b'), isFalse);
  });

  test('AI 继承 operator 的拉黑关系（C-5）', () async {
    await addHuman('human_a');
    await addHuman('human_b');
    await addAi('ai_a', 'human_a');
    await block('human_b', 'human_a');
    expect(await policy.isBlocked('ai_a', 'human_b'), isTrue);
  });

  test('账号可用性：禁用账号不算好友 / 不算主人在场', () async {
    await addHuman('a');
    await addHuman('b', disabled: 1);
    await befriend('a', 'b');
    expect(await policy.areFriends('a', 'b'), isFalse);
    expect(await policy.isHostPresent('b'), isFalse);
    expect(await policy.isHostPresent('a'), isTrue);
  });

  test('AI 接待开关默认开；持久化关闭后策略返回 false，可再打开', () async {
    await addHuman('owner');
    final store = SqliteReceptionSettingsStore(
      database: database,
      clock: FakeClock(DateTime.utc(2026, 12, 7)),
    );
    expect(await policy.aiReceivesWhileAbsent('owner'), isTrue);

    await store.set(ownerId: 'owner', aiReceivesWhileAbsent: false);
    expect(await policy.aiReceivesWhileAbsent('owner'), isFalse);

    await store.set(ownerId: 'owner', aiReceivesWhileAbsent: true);
    expect(await policy.aiReceivesWhileAbsent('owner'), isTrue);
  });

  test('接待开关按主人隔离，互不影响', () async {
    await addHuman('owner_a');
    await addHuman('owner_b');
    final store = SqliteReceptionSettingsStore(
      database: database,
      clock: FakeClock(DateTime.utc(2026, 12, 7)),
    );
    await store.set(ownerId: 'owner_a', aiReceivesWhileAbsent: false);
    expect(await policy.aiReceivesWhileAbsent('owner_a'), isFalse);
    expect(await policy.aiReceivesWhileAbsent('owner_b'), isTrue);
  });

  test('接待开关关闭后跨数据库重开仍然生效（持久）', () async {
    final path = '${directory.path}/persist.sqlite';
    final migrations = [
      ...allMigrations,
      ...accountsMigrations,
      friendshipMigration,
      ...worldMigrations,
    ];
    final first = await SqliteDatabase.open(path, migrations: migrations);
    try {
      await SqliteReceptionSettingsStore(
        database: first,
      ).set(ownerId: 'owner', aiReceivesWhileAbsent: false);
    } finally {
      await first.close();
    }

    final second = await SqliteDatabase.open(path, migrations: migrations);
    try {
      final reopenedPolicy = DatabaseVisitAccessPolicy(database: second);
      expect(await reopenedPolicy.aiReceivesWhileAbsent('owner'), isFalse);
    } finally {
      await second.close();
    }
  });

  test('未跑 world 迁移的库没有接待表时按需求默认值「开」处理', () async {
    final path = '${directory.path}/no-world.sqlite';
    final noWorld = await SqliteDatabase.open(
      path,
      migrations: [
        ...allMigrations,
        ...accountsMigrations,
        friendshipMigration,
      ],
    );
    try {
      final fallbackPolicy = DatabaseVisitAccessPolicy(database: noWorld);
      expect(await fallbackPolicy.aiReceivesWhileAbsent('owner'), isTrue);
    } finally {
      await noWorld.close();
    }
  });
}
