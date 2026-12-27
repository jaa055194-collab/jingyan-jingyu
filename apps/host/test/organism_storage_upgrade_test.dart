/// 有机体 O6：迁移与回填验收（空库、旧库、升级中断、重复启动、撤权切号、回退）。
library;

import 'dart:io';

import 'package:jingyu_core/organism_capabilities.dart';
import 'package:jingyu_host/src/ai/organism/organism_action_preference_store.dart';
import 'package:jingyu_host/src/ai/organism/organism_instance_service.dart';
import 'package:jingyu_host/src/ai/organism/organism_state_head_store.dart';
import 'package:jingyu_host/src/ai/organism/organism_storage_upgrade.dart';
import 'package:jingyu_host/src/composition/migration_plan.dart';
import 'package:jingyu_host/src/composition/organism_modules.dart';
import 'package:jingyu_host/src/social/owner_ai_direct_consent.dart';
import 'package:jingyu_host/src/storage/migrations.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:test/test.dart';

import 'package:jingyu_core/jingyu_core.dart';

final List<Migration> pre1338Plan = defaultMigrationPlan()
    .where((m) => m.version < 1338)
    .toList();

final class _Stores {
  _Stores(this.db)
    : clock = FakeClock(DateTime.utc(2026, 12, 27, 6)),
      auth = const HostOrganismAuthorization() {
    upgrade = SqliteOrganismStorageUpgradeService(
      database: db,
      clock: clock,
      authorization: auth,
      batchSize: 2,
    );
    instances = SqliteOrganismInstanceService(
      database: db,
      clock: clock,
      authorization: auth,
    );
    heads = SqliteOrganismStateHeadStore(
      database: db,
      clock: clock,
      authorization: auth,
    );
    preferences = SqliteOrganismActionPreferenceStore(
      database: db,
      clock: clock,
      authorization: auth,
    );
  }

  final SqliteDatabase db;
  final FakeClock clock;
  final HostOrganismAuthorization auth;
  late final OrganismStorageUpgradeService upgrade;
  late final OrganismInstanceService instances;
  late final OrganismStateHeadStore heads;
  late final OrganismActionPreferenceStore preferences;

  OwnerAiDirectConsent get consent =>
      OwnerAiDirectConsent(database: db, clock: clock);

  Future<void> seedAccount(String id, String kind) => db.execute(
    'INSERT OR IGNORE INTO account VALUES (?, ?, ?, 0, 0, ?, 0, 0)',
    [id, id, kind, kind == 'ai' ? null : 'fixture'],
  );

  Future<void> seedAi(
    String owner,
    String ai,
    String profile, {
    bool operator = true,
  }) async {
    await seedAccount(owner, 'human');
    await seedAccount(ai, 'ai');
    if (operator) {
      await db.execute('INSERT OR IGNORE INTO ai_operator VALUES (?, ?)', [
        ai,
        owner,
      ]);
    }
    await db.execute('INSERT OR IGNORE INTO ai_profile VALUES (?, ?)', [
      profile,
      ai,
    ]);
  }

  Future<int> count(String table) async {
    final rows = await db.query('SELECT COUNT(*) AS c FROM $table');
    return (rows.single['c']! as num).toInt();
  }
}

void main() {
  late Directory tmp;
  late String dbPath;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('o6-upgrade-');
    dbPath = '${tmp.path}/host.sqlite';
  });

  tearDown(() async {
    if (await tmp.exists()) await tmp.delete(recursive: true);
  });

  test('空库：verify/cutover 全过；重复 cutover 与重复启动幂等', () async {
    final db = await SqliteDatabase.open(
      dbPath,
      migrations: defaultMigrationPlan(),
    );
    try {
      final s = _Stores(db);
      final report = await s.upgrade.runAndCutover();
      expect(report.cutover, isTrue, reason: '${report.reason}');
      expect(report.state!.writerEnabled, isTrue);

      final eventsBefore = (await db.query(
        'SELECT COUNT(*) AS c FROM storage_upgrade_events WHERE name = ?',
        [OrganismStorageUpgradeService.upgradeName],
      )).single['c'];
      for (var i = 0; i < 3; i++) {
        final again = await s.upgrade.runAndCutover();
        expect(again.cutover, isTrue);
        final c = await s.upgrade.cutover();
        expect(c.writerEnabled, isTrue);
      }
      final eventsAfter = (await db.query(
        'SELECT COUNT(*) AS c FROM storage_upgrade_events WHERE name = ?',
        [OrganismStorageUpgradeService.upgradeName],
      )).single['c'];
      expect(eventsAfter, eventsBefore, reason: '重复 cutover 不新增升级事件');
      expect(await s.count('ai_state_heads'), 0);
    } finally {
      await db.close();
    }
  });

  test('旧库 + 批次中断续跑 + 重复启动：游标与已提交行一致，只产生一份状态', () async {
    final legacy = await SqliteDatabase.open(dbPath, migrations: pre1338Plan);
    final ls = _Stores(legacy);
    await ls.seedAi('l-owner-a', 'l-ai-a', 'l-p-a');
    await ls.seedAi('l-owner-b', 'l-ai-b', 'l-p-b');
    await ls.seedAi('l-owner-c', 'l-ai-c', 'l-p-c');
    // 缺 operator 的孤立 profile 与已停用 AI 不建初始头。
    await ls.seedAi('l-owner-d', 'l-ai-d', 'l-p-d', operator: false);
    await ls.seedAi('l-owner-e', 'l-ai-e', 'l-p-e');
    await legacy.execute("UPDATE account SET disabled = 1 WHERE id = 'l-ai-e'");
    await legacy.close();

    // 正常重开触发 1338 迁移；分批回填跑第一批后模拟中断（关闭连接）。
    final db1 = await SqliteDatabase.open(
      dbPath,
      migrations: defaultMigrationPlan(),
    );
    final s1 = _Stores(db1);
    expect(
      (await db1.query(
        'SELECT version FROM schema_migrations WHERE version = 1338',
      )).length,
      1,
    );
    final firstBatch = await s1.upgrade.run(maxBatches: 1);
    expect(firstBatch.status.name, 'running');
    expect(firstBatch.processed, 2);
    expect(firstBatch.cursor, 'l-p-b');
    expect(await s1.count('ai_state_heads'), 2);
    await db1.close();

    // 重开继续：迁移不重跑，回填从已提交游标继续。
    final db2 = await SqliteDatabase.open(
      dbPath,
      migrations: defaultMigrationPlan(),
    );
    try {
      final s2 = _Stores(db2);
      expect(await s2.count('ai_state_heads'), 2, reason: '中断前已提交批次不重复');
      final report = await s2.upgrade.runAndCutover();
      expect(report.cutover, isTrue, reason: '${report.reason}');
      expect(report.state!.processed, 5, reason: '5 个 ai_profile 行全部按游标访问一次');
      expect(report.state!.cursor, 'l-p-e');

      // 只有 3 个有效实例有头，每个恰好一份。
      expect(await s2.count('ai_state_heads'), 3);
      expect(await s2.count('ai_instance_init_receipts'), 3);
      final orphans = await db2.query(
        'SELECT COUNT(*) AS c FROM ai_state_heads WHERE ai_profile_id IN (?, ?)',
        ['l-p-d', 'l-p-e'],
      );
      expect(orphans.single['c'], 0);

      // 重复启动（再次 runAndCutover）不新增 head / 回执。
      final repeat = await s2.upgrade.runAndCutover();
      expect(repeat.cutover, isTrue);
      expect(await s2.count('ai_state_heads'), 3);
      expect(await s2.count('ai_instance_init_receipts'), 3);
    } finally {
      await db2.close();
    }
  });

  test('迁移 DDL 失败整段回滚，不留半张表或版本行；重复迁移号直接拒绝', () async {
    final legacy = await SqliteDatabase.open(dbPath, migrations: pre1338Plan);
    await legacy.close();

    final broken = <Migration>[
      ...pre1338Plan,
      const Migration(
        1338,
        'broken o6',
        'CREATE TABLE o6_half (id TEXT); BROKEN SQL;',
      ),
    ];
    await expectLater(
      () => SqliteDatabase.open(dbPath, migrations: broken),
      throwsA(anything),
    );

    final reopened = await SqliteDatabase.open(dbPath, migrations: pre1338Plan);
    try {
      expect(
        await reopened.query(
          "SELECT name FROM sqlite_master WHERE name = 'o6_half'",
        ),
        isEmpty,
      );
      expect(
        await reopened.query(
          'SELECT version FROM schema_migrations WHERE version = 1338',
        ),
        isEmpty,
      );
    } finally {
      await reopened.close();
    }

    final duplicate = [...defaultMigrationPlan(), defaultMigrationPlan().last];
    expect(
      () => SqliteDatabase.open(dbPath, migrations: duplicate),
      throwsArgumentError,
    );
  });

  test('回填期间新增档案（主键排在游标之前）自动补齐，游标与计数收敛', () async {
    final db = await SqliteDatabase.open(
      dbPath,
      migrations: defaultMigrationPlan(),
    );
    try {
      final s = _Stores(db);
      for (var i = 1; i <= 6; i++) {
        final n = i.toString().padLeft(2, '0');
        await s.seedAi('bf-owner', 'bf-ai-$n', 'bf-p-$n');
      }
      await s.upgrade.register();
      await s.upgrade.run(maxBatches: 1);
      final cursor = (await s.upgrade.state())!.cursor!;
      expect(cursor, 'bf-p-02');

      // 新档案 id 'aa-new' 排在已提交游标 'bf-p-02' 之前，纯游标批次会漏掉。
      await s.seedAi('bf-owner', 'bf-ai-aa', 'aa-new');
      final report = await s.upgrade.runAndCutover();
      expect(report.cutover, isTrue, reason: '${report.reason}');
      expect(report.repairPasses, greaterThanOrEqualTo(1));
      expect(await s.count('ai_state_heads'), 7);
      final newHead = await s.heads.read(
        ownerId: 'bf-owner',
        aiProfileId: 'aa-new',
      );
      expect(newHead, isNotNull);
      expect(report.state!.cursor, 'bf-p-06');
      expect(report.state!.processed, 7);
    } finally {
      await db.close();
    }
  });

  test('回填期间归属变化：新归属建头，旧归属残留头在 verify 中 fail closed', () async {
    final db = await SqliteDatabase.open(
      dbPath,
      migrations: defaultMigrationPlan(),
    );
    try {
      final s = _Stores(db);
      await s.seedAi('mv-a', 'mv-ai-a', 'mv-p-a');
      await s.seedAi('mv-a', 'mv-ai-b', 'mv-p-b');
      await s.seedAi('mv-a', 'mv-ai-c', 'mv-p-c');
      await s.upgrade.register();
      await s.upgrade.run(maxBatches: 1);

      // 把尚未处理的 p-c 改绑给另一个 owner。
      await s.seedAccount('mv-b', 'human');
      await db.execute(
        "UPDATE ai_operator SET operator_id = 'mv-b' WHERE ai_id = 'mv-ai-c'",
      );
      final first = await s.upgrade.runAndCutover();
      expect(first.cutover, isTrue, reason: '${first.reason}');
      final bHead = await s.heads.read(ownerId: 'mv-b', aiProfileId: 'mv-p-c');
      final aHead = await s.heads.read(ownerId: 'mv-a', aiProfileId: 'mv-p-c');
      expect(bHead, isNotNull, reason: '新归属应建自己的头');
      expect(aHead, isNull, reason: '旧归属不得建头');
      expect(await s.count('ai_state_heads'), 3);

      // 回滚后的升级不允许被 runAndCutover 自动切回（上面测过）；现在测另一种
      // 归属变化：cutover 前已建头的实例改绑 → 旧头成为孤儿，verify fail closed。
      final db2Path = '${tmp.path}/orphan.sqlite';
      final db2 = await SqliteDatabase.open(
        db2Path,
        migrations: defaultMigrationPlan(),
      );
      final s2 = _Stores(db2);
      try {
        await s2.seedAi('o-a', 'o-ai-a', 'o-p-a');
        await s2.seedAi('o-a', 'o-ai-b', 'o-p-b');
        await s2.instances.initializeInstance(
          ownerId: 'o-a',
          aiProfileId: 'o-p-a',
          requestId: 'user-init',
        );
        await s2.upgrade.register();
        await s2.upgrade.run(maxBatches: 1);
        await db2.execute(
          "INSERT OR IGNORE INTO account VALUES ('o-b','o-b','human',0,0,'fixture',0,0)",
        );
        await db2.execute(
          "UPDATE ai_operator SET operator_id = 'o-b' WHERE ai_id = 'o-ai-a'",
        );
        final failed = await s2.upgrade.runAndCutover(maxRepairPasses: 1);
        // 修复重扫后 (o-a,o-p-a) 旧头仍在 → 孤儿不为 0 → 不通过校验，不 cutover。
        expect(failed.cutover, isFalse);
        expect(failed.state!.writerEnabled, isFalse);
        // 清理孤儿头后重新校验 → 通过（新归属已有自己的头）。
        await db2.execute("DELETE FROM ai_state_heads WHERE owner_id = 'o-a'");
        final cleaned = await s2.upgrade.runAndCutover();
        expect(cleaned.cutover, isTrue, reason: '${cleaned.reason}');
      } finally {
        await db2.close();
      }
    } finally {
      await db.close();
    }
  });

  test('撤权切号后重启：撤权保留；回滚后读可用且撤权不被放宽', () async {
    final db1 = await SqliteDatabase.open(
      dbPath,
      migrations: defaultMigrationPlan(),
    );
    final s1 = _Stores(db1);
    await s1.seedAi('rp-owner', 'rp-ai', 'rp-profile');
    final open1 = await s1.consent.open(
      ownerId: 'rp-owner',
      aiProfileId: 'rp-profile',
      expectedRevision: 0,
    );
    final epoch1 = open1.value['revision']! as int;
    await s1.preferences.write(
      ownerId: 'rp-owner',
      aiProfileId: 'rp-profile',
      actionId: 'voice.read',
      scopeId: 'owner_private',
      preference: Preference.allow,
      expectedRevision: 0,
      expectedAuthEpoch: epoch1,
    );
    // 同一 epoch 内收紧为 disabled（走触发器留证）。
    await s1.preferences.write(
      ownerId: 'rp-owner',
      aiProfileId: 'rp-profile',
      actionId: 'voice.read',
      scopeId: 'owner_private',
      preference: Preference.disabled,
      expectedRevision: 1,
      expectedAuthEpoch: epoch1,
    );
    await s1.upgrade.runAndCutover();
    await db1.close();

    // 重启后读取：撤权（disabled）行仍在且生效。
    final db2 = await SqliteDatabase.open(
      dbPath,
      migrations: defaultMigrationPlan(),
    );
    final s2 = _Stores(db2);
    try {
      final view = await s2.preferences.read(
        ownerId: 'rp-owner',
        aiProfileId: 'rp-profile',
        actionId: 'voice.read',
        scopeId: 'owner_private',
      );
      expect(view.value.availability.name, 'ownerDisabled');
      expect(view.value.readOnly, isFalse);

      final rolledBack = await s2.upgrade.rollback();
      expect(rolledBack!.status.name, 'rolledBack');
      final afterRollback = await s2.preferences.read(
        ownerId: 'rp-owner',
        aiProfileId: 'rp-profile',
        actionId: 'voice.read',
        scopeId: 'owner_private',
      );
      expect(afterRollback.value.availability.name, 'ownerDisabled');
      expect(afterRollback.value.readOnly, isTrue);

      // 另一人（切号）不可见该实例偏好行。
      await s2.seedAi('rp-owner-2', 'rp-ai-2', 'rp-profile-2');
      final cross = await s2.preferences.read(
        ownerId: 'rp-owner-2',
        aiProfileId: 'rp-profile',
        actionId: 'voice.read',
        scopeId: 'owner_private',
      );
      expect(cross.failureOrNull?.code.name, 'notFound');
    } finally {
      await db2.close();
    }
  });
}
