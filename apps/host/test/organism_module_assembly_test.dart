/// 有机体 O6：`OrganismModule` 在默认宿主中的 HostServices 接线、启动回填、
/// 重复启动幂等与零外部副作用验收。
library;

import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_core/organism_capabilities.dart';
import 'package:jingyu_host/jingyu_host.dart';
import 'package:jingyu_host/src/composition/migration_plan.dart';
import 'package:jingyu_host/src/social/owner_ai_direct_consent.dart';
import 'package:jingyu_host/src/storage/database.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:test/test.dart';

Future<void> _seedLegacyAi(
  Database db, {
  required String owner,
  required String ai,
  required String profile,
}) async {
  await db.execute(
    "INSERT OR IGNORE INTO account (id, display_name, kind, is_admin, disabled, password_hash, failed_passwords, locked_until) VALUES (?, ?, 'human', 0, 0, 'hash', 0, 0)",
    [owner, owner],
  );
  await db.execute(
    "INSERT OR IGNORE INTO account (id, display_name, kind, is_admin, disabled, password_hash, failed_passwords, locked_until) VALUES (?, ?, 'ai', 0, 0, NULL, 0, 0)",
    [ai, ai],
  );
  await db.execute(
    'INSERT INTO ai_operator (ai_id, operator_id) VALUES (?, ?)',
    [ai, owner],
  );
  await db.execute('INSERT INTO ai_profile (id, account_id) VALUES (?, ?)', [
    profile,
    ai,
  ]);
}

Future<Map<String, int>> _externalEffectCounts(Database db) async => {
  'messages':
      ((await db.query('SELECT COUNT(*) AS c FROM messages')).single['c']!
              as num)
          .toInt(),
  'organism_events':
      ((await db.query(
                'SELECT COUNT(*) AS c FROM organism_events',
              )).single['c']!
              as num)
          .toInt(),
  'durable_tasks':
      ((await db.query('SELECT COUNT(*) AS c FROM durable_tasks')).single['c']!
              as num)
          .toInt(),
  'encrypted_memory':
      ((await db.query(
                'SELECT COUNT(*) AS c FROM encrypted_memory',
              )).single['c']!
              as num)
          .toInt(),
};

Future<int> _headCount(Database db) async =>
    ((await db.query('SELECT COUNT(*) AS c FROM ai_state_heads')).single['c']!
            as num)
        .toInt();

Future<int> _receiptCount(Database db) async =>
    ((await db.query(
              'SELECT COUNT(*) AS c FROM ai_instance_init_receipts',
            )).single['c']!
            as num)
        .toInt();

void main() {
  test('默认宿主 HostServices 装配四个 O6 服务；旧库启动回填幂等且零外部写入', () async {
    expect(
      defaultModules(const HostConfig(), const SystemClock())
          .map((module) => module.name)
          .toList()
          .reversed
          .take(3),
      ['client_diagnostics', 'organism', 'push'],
      reason: 'O6 仍在推送模块之后，诊断模块只在末尾追加',
    );

    final dataDir = await Directory.systemTemp.createTemp('o6-host-');
    try {
      final preMigrations = defaultMigrationPlan()
          .where((m) => m.version < 1338)
          .toList();
      final legacy = await SqliteDatabase.open(
        '${dataDir.path}/host.sqlite',
        migrations: preMigrations,
      );
      await _seedLegacyAi(
        legacy,
        owner: 'asm-owner-a',
        ai: 'asm-ai-a',
        profile: 'asm-prof-a',
      );
      await _seedLegacyAi(
        legacy,
        owner: 'asm-owner-a',
        ai: 'asm-ai-b',
        profile: 'asm-prof-b',
      );
      await legacy.close();

      var host = await buildHost(config: HostConfig(dataDir: dataDir.path));
      late int headsAfterBoot1;
      late int receiptsAfterBoot1;
      try {
        final services = host.registry.services;
        final instances = services.get<OrganismInstanceService>();
        final heads = services.get<OrganismStateHeadStore>();
        final preferences = services.get<OrganismActionPreferenceStore>();
        final upgrade = services.get<OrganismStorageUpgradeService>();
        final describe = services.describe();
        for (final type in [
          'OrganismInstanceService',
          'OrganismStateHeadStore',
          'OrganismActionPreferenceStore',
          'OrganismStorageUpgradeService',
        ]) {
          expect(describe[type], 'organism', reason: '$type 由 organism 模块登记');
        }

        final db = services.get<Database>();
        expect(
          await db.query(
            "SELECT action FROM audit_log WHERE action = 'organism.state_upgrade'",
          ),
          isEmpty,
          reason: '启动回填不写共享管理员审计',
        );
        headsAfterBoot1 = await _headCount(db);
        expect(headsAfterBoot1, 2, reason: '启动回填为两个旧档案各建一份状态');
        expect(
          await heads.read(ownerId: 'asm-owner-a', aiProfileId: 'asm-prof-a'),
          isNotNull,
        );
        final upState = await upgrade.state();
        expect(upState, isNotNull);
        expect(upState!.status.name, 'verified');
        expect(upState.writerEnabled, isTrue);
        receiptsAfterBoot1 = await _receiptCount(db);

        // 运行期 O6 服务读写：不触发任何消息/账本/长任务/记忆外部写入。
        final beforeEffects = await _externalEffectCounts(db);
        final consent = OwnerAiDirectConsent(
          database: db,
          clock: const SystemClock(),
        );
        final opened = await consent.open(
          ownerId: 'asm-owner-a',
          aiProfileId: 'asm-prof-a',
          expectedRevision: 0,
        );
        expect(opened.isOk, isTrue, reason: '${opened.failureOrNull}');
        final epoch = opened.value['revision']! as int;
        final init = await instances.initializeInstance(
          ownerId: 'asm-owner-a',
          aiProfileId: 'asm-prof-a',
          requestId: 'user-init',
        );
        expect(init.isOk, isTrue);
        final w = await preferences.write(
          ownerId: 'asm-owner-a',
          aiProfileId: 'asm-prof-a',
          actionId: 'voice.read',
          scopeId: 'owner_private',
          preference: Preference.allow,
          expectedRevision: 0,
          expectedAuthEpoch: epoch,
        );
        expect(w.isOk, isTrue);
        expect(await _externalEffectCounts(db), beforeEffects);
        receiptsAfterBoot1 = await _receiptCount(db);

        // 检查 schema_migrations 有 1338。
        expect(
          await db.query(
            'SELECT version FROM schema_migrations WHERE version = 1338',
          ),
          hasLength(1),
        );
      } finally {
        await host.shutdown();
      }

      // 第二次启动：重复启动只产生一份状态，既有状态不被重置。
      host = await buildHost(config: HostConfig(dataDir: dataDir.path));
      try {
        final db = host.registry.services.get<Database>();
        expect(await _headCount(db), headsAfterBoot1);
        expect(await _receiptCount(db), receiptsAfterBoot1);
        final heads = host.registry.services.get<OrganismStateHeadStore>();
        final preferences = host.registry.services
            .get<OrganismActionPreferenceStore>();
        expect(
          await heads.read(ownerId: 'asm-owner-a', aiProfileId: 'asm-prof-a'),
          isNotNull,
        );
        final prefView = await preferences.read(
          ownerId: 'asm-owner-a',
          aiProfileId: 'asm-prof-a',
          actionId: 'voice.read',
          scopeId: 'owner_private',
        );
        expect(prefView.value.preference, Preference.allow);
      } finally {
        await host.shutdown();
      }
    } finally {
      if (await dataDir.exists()) await dataDir.delete(recursive: true);
    }
  }, timeout: const Timeout(Duration(minutes: 3)));
}
