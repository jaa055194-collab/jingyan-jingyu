/// R3/E1 PR2：迁移 1332（import_batches / import_object_map）登记、升级与约束。
library;

import 'dart:io';

import 'package:jingyu_host/src/composition/migration_plan.dart';
import 'package:jingyu_host/src/lifecycle/import_package_migrations.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:test/test.dart';

Future<bool> _tableExists(SqliteDatabase db, String name) async {
  final rows = await db.query(
    "SELECT 1 FROM sqlite_master WHERE type = 'table' AND name = ?",
    [name],
  );
  return rows.isNotEmpty;
}

void main() {
  test('1332 在默认迁移计划中唯一，且不早于既有最大迁移', () {
    final plan = defaultMigrationPlan();
    final versions = plan.map((m) => m.version).toList();
    expect(versions.length, versions.toSet().length, reason: '迁移版本不可重复');
    expect(versions.where((v) => v == 1332), hasLength(1));
    expect(importPackageMigrations.version, 1332);
    expect(importPackageMigrations.name.trim(), isNotEmpty);
    expect(
      versions.where((v) => v > 1332),
      isEmpty,
      reason: '1332 应为当前最大迁移号（推送前再核对 main/在途 PR）',
    );
  });

  test('从 1331 升级到 1332：旧库没有导入批次表，升级后建表且约束生效', () async {
    final dir = await Directory.systemTemp.createTemp('e1-migration-');
    addTearDown(() async {
      if (await dir.exists()) await dir.delete(recursive: true);
    });
    final path = '${dir.path}/host.db';
    final plan = defaultMigrationPlan();
    final older = plan.where((m) => m.version < 1332).toList();
    expect(older, isNotEmpty);

    final old = await SqliteDatabase.open(path, migrations: older);
    expect(await old.schemaVersion(), lessThan(1332));
    expect(await _tableExists(old, 'import_batches'), isFalse);
    expect(await _tableExists(old, 'import_object_map'), isFalse);
    await old.close();

    final upgraded = await SqliteDatabase.open(path, migrations: plan);
    addTearDown(upgraded.close);
    expect(await upgraded.schemaVersion(), 1332);
    expect(await _tableExists(upgraded, 'import_batches'), isTrue);
    expect(await _tableExists(upgraded, 'import_object_map'), isTrue);

    Future<void> insertBatch(String id, int mappingVersion) => upgraded.execute(
      '''INSERT INTO import_batches
         (id, owner_account_id, package_digest, mapping_version, state,
          manifest_json, sha256sums, files_json, source_ai_profiles_json,
          declared_missing_json, staging_dir, created_at, updated_at)
         VALUES (?, 'owner-1', 'digest-1', ?, 'staged', '{}', '', '{}', '[]', '[]', '/tmp/x',
                 '2026-12-24T00:00:00Z', '2026-12-24T00:00:00Z')''',
      [id, mappingVersion],
    );

    await insertBatch('b1', 0);
    // 同 (owner, packageDigest, mappingVersion) 唯一。
    await expectLater(insertBatch('b2', 0), throwsA(anything));
    // 不同 mappingVersion 允许并存。
    await insertBatch('b3', 1);

    await upgraded.execute(
      '''INSERT INTO import_object_map (batch_id, kind, source_id, target_id)
         VALUES ('b1', 'aiProfile', 'profile-src', 'ai_target')''',
    );
    // 同批次同类型同来源唯一。
    await expectLater(
      upgraded.execute(
        '''INSERT INTO import_object_map (batch_id, kind, source_id, target_id)
           VALUES ('b1', 'aiProfile', 'profile-src', 'ai_other')''',
      ),
      throwsA(anything),
    );
    // 引用不存在的批次被外键拒绝（PRAGMA foreign_keys=ON）。
    await expectLater(
      upgraded.execute(
        '''INSERT INTO import_object_map (batch_id, kind, source_id, target_id)
           VALUES ('missing', 'aiProfile', 's', 't')''',
      ),
      throwsA(anything),
    );
  });
}
