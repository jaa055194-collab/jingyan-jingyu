/// [SqliteDepartureStore] 真实 SQLite 语义测试（审计 A-01）。
///
/// 旧测试只验证 `departure_ledger` 台账行；审计指出那正是"假删除"的来源。
/// 本文件改为在真实 schema 上播种真实行，断言逐表删除/移交，并验证缺少必要
/// 存储时显式拒绝（fail-closed，不再用台账冒充删除）。
library;

import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/accounts/accounts_migrations.dart';
import 'package:jingyu_host/src/ai/life/life_migrations.dart';
import 'package:jingyu_host/src/ai/memory/memory_migrations.dart';
import 'package:jingyu_host/src/ai/persona/persona_migrations.dart';
import 'package:jingyu_host/src/lifecycle/departure.dart';
import 'package:jingyu_host/src/lifecycle/lifecycle_migrations.dart';
import 'package:jingyu_host/src/lifecycle/sqlite_departure_store.dart';
import 'package:jingyu_host/src/messages/flash_migrations.dart';
import 'package:jingyu_host/src/messages/messages_migrations.dart';
import 'package:jingyu_host/src/models/ai_identity.dart';
import 'package:jingyu_host/src/models/binding_migrations.dart';
import 'package:jingyu_host/src/models/models_migrations.dart';
import 'package:jingyu_host/src/models/usage_migrations.dart';
import 'package:jingyu_host/src/moments/moments_migration.dart';
import 'package:jingyu_host/src/social/private_conversation_migration.dart';
import 'package:jingyu_host/src/social/social_migrations.dart';
import 'package:jingyu_host/src/storage/delete_watermark_migration.dart';
import 'package:jingyu_host/src/storage/migrations.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:test/test.dart';

/// A-01 删除计划依赖的最小生产 schema（与默认装配相同的表集合）。
List<Migration> departureTestMigrations() => [
  ...allMigrations,
  ...accountsMigrations,
  aiIdentityMigration,
  ...messagesMigrations,
  flashPhotoMigration,
  ...socialMigrations,
  privateConversationMigration,
  momentsMigration,
  ...memoryMigrations,
  ...personaMigrations,
  ...modelsMigrations,
  ...usageMigrations,
  bindingMigration,
  ...lifeMigrations,
  ...lifecycleMigrations,
  deleteWatermarkMigration,
];

void main() {
  late Directory dir;
  late String path;
  late SqliteDatabase database;

  Future<SqliteDatabase> openDatabase() =>
      SqliteDatabase.open(path, migrations: departureTestMigrations());

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('jingyu-departure-store-');
    path = '${dir.path}/host.sqlite';
    database = await openDatabase();
  });
  tearDown(() async {
    await database.close();
    await dir.delete(recursive: true);
  });

  Future<void> seedAccount(String id, {bool admin = false}) async {
    await database.execute(
      '''INSERT INTO account
         (id, display_name, kind, is_admin, disabled, password_hash,
          failed_passwords, locked_until)
         VALUES (?, ?, 'human', ?, 0, 'synthetic-hash', 0, 0)''',
      [id, '测试账号 $id', admin ? 1 : 0],
    );
  }

  Future<int> count(String table, [String? where, List<Object?> args = const []]) async {
    final rows = await database.query(
      'SELECT COUNT(*) AS c FROM $table${where == null ? '' : ' WHERE $where'}',
      args,
    );
    return rows.single['c']! as int;
  }

  test('真实逐表删除：消息/附件/动态/记忆/设备全部消失，计数真实', () async {
    await seedAccount('admin', admin: true);
    await seedAccount('u1');
    await database.execute(
      "INSERT INTO device (id, account_id, device_name, access_hash, access_expires, last_used_at) VALUES ('d1','u1','dev','hash',0,0)",
    );
    await database.execute(
      "INSERT INTO refresh_token (device_id, token_hash, expires_at) VALUES ('d1','rhash',0)",
    );
    await database.execute(
      "INSERT INTO social_conversations (id, owner_account_id, name, history_visibility, created_at) VALUES ('g1','u1','群','all',0)",
    );
    await database.execute(
      "INSERT INTO social_members (conversation_id, account_id, joined_at, first_visible_seq) VALUES ('g1','u1',0,1)",
    );
    await database.execute(
      "INSERT INTO social_members (conversation_id, account_id, joined_at, first_visible_seq) VALUES ('g1','admin',0,1)",
    );
    await database.execute(
      "INSERT INTO messages (message_id, conversation_id, seq, sender_id, client_msg_id, kind, body, sent_at) VALUES ('m1','g1',1,'u1','c1','text','sealed','2026-12-04T00:00:00.000Z')",
    );
    await database.execute(
      "INSERT INTO message_heads (conversation_id, seq) VALUES ('g1',1)",
    );
    await database.execute(
      "INSERT INTO attachments (id, owner_account_id, conversation_id, kind, mime, size, sha256, rel_path, extraction_status, created_at) VALUES ('a1','u1','g1','image','image/png',3,'sha','a1.png','done','2026-12-04T00:00:00.000Z')",
    );
    await database.execute(
      "INSERT INTO moments (id, author_account_id, visibility, body, seq, created_at) VALUES ('mo1','u1','all','sealed',1,0)",
    );
    // 需要一个 AI 账号供 ai_profile 引用。
    await database.execute(
      '''INSERT INTO account
         (id, display_name, kind, is_admin, disabled, password_hash,
          failed_passwords, locked_until)
         VALUES ('admin-ai-account', 'AI', 'ai', 0, 0, NULL, 0, 0)''',
    );
    await database.execute(
      "INSERT INTO ai_profile (id, account_id) VALUES (?, ?)",
      ['profile-1', 'admin-ai-account'],
    );
    await database.execute(
      '''INSERT INTO ai_operator (ai_id, operator_id)
         VALUES ('admin-ai-account', 'admin')''',
    );
    await database.execute(
      "INSERT INTO encrypted_memory (id, owning_operator_id, ai_profile_id, source_account_id, scope_key, tier, status, evidence, encrypted_body, created_at) VALUES ('mem1','u1',?,'u1','chat','t1','active','userStated','sealed',?)",
      ['profile-1', '2026-12-04T00:00:00.000Z'],
    );

    final store = SqliteDepartureStore(database: database);
    final survey = await store.survey('u1');
    expect(survey.objectCounts['messages'], 1);
    expect(survey.objectCounts['devices'], 1);
    expect(survey.objectCounts['attachments'], 1);
    expect(survey.objectCounts['memories'], 1);
    expect(survey.momentsToAnonymize, 1);
    expect(await count('messages'), 1, reason: 'survey 不改变数据');

    final purged = await store.purge(
      'u1',
      aiDisposition: AiDisposition.delete,
    );
    expect(purged.objectCounts['messages'], 1);
    expect(purged.objectCounts['attachments'], 1);
    expect(purged.objectCounts['memories'], 1);
    expect(purged.objectCounts['devices'], 1);
    expect(purged.momentsToAnonymize, 1);

    expect(await count('account', 'id = ?', ['u1']), 0);
    expect(await count('device', 'account_id = ?', ['u1']), 0);
    expect(await count('messages', 'sender_id = ?', ['u1']), 0);
    expect(await count('attachments', 'owner_account_id = ?', ['u1']), 0);
    expect(await count('moments', 'author_account_id = ?', ['u1']), 0);
    expect(await count('encrypted_memory', 'owning_operator_id = ?', ['u1']), 0);
    expect(await count('social_members', 'account_id = ?', ['u1']), 0);
    // 群保留并移交管理员。
    final owner = await database.query(
      'SELECT owner_account_id FROM social_conversations WHERE id = ?',
      ['g1'],
    );
    expect(owner.single['owner_account_id'], 'admin');

    // 636: 离场删除必须在同一事务里留下独立水位 + 墓碑，供恢复重放。
    final tombstones = await database.query(
      'SELECT kind, item_id FROM owner_delete_tombstones '
      'WHERE owner_id = ? ORDER BY kind, item_id',
      ['u1'],
    );
    expect(
      tombstones.map((row) => '${row['kind']}:${row['item_id']}'),
      containsAll(<String>['message:m1', 'memory:mem1']),
      reason: '离场删掉的每一条消息/记忆都要有墓碑',
    );
    final watermarks = await database.query(
      'SELECT kind, scope_key, sequence FROM owner_delete_watermarks '
      'WHERE owner_id = ?',
      ['u1'],
    );
    expect(watermarks, isNotEmpty, reason: '离场必须推进独立删除水位');
    expect(
      watermarks.any((row) => row['kind'] == 'owner'),
      isTrue,
      reason: 'owner 级水位标记整账号已删除',
    );
  });

  test('记忆来源边先于消息删除：离场不报外键错且无残留', () async {
    await seedAccount('admin', admin: true);
    await seedAccount('u1');
    await database.execute(
      "INSERT INTO social_conversations (id, owner_account_id, name, history_visibility, created_at) VALUES ('g1','u1','群','all',0)",
    );
    await database.execute(
      "INSERT INTO social_members (conversation_id, account_id, joined_at, first_visible_seq) VALUES ('g1','u1',0,1)",
    );
    await database.execute(
      "INSERT INTO social_members (conversation_id, account_id, joined_at, first_visible_seq) VALUES ('g1','admin',0,1)",
    );
    // m1 正常、m2 已撤回、m3 属于他人；m2 覆盖撤回后仍被离场删除的路径。
    for (final row in [
      ('m1', 1, 'u1', 'c1', null),
      ('m2', 2, 'u1', 'c2', '2026-12-04T00:00:01.000Z'),
      ('m3', 3, 'admin', 'c3', null),
    ]) {
      await database.execute(
        '''INSERT INTO messages (message_id, conversation_id, seq, sender_id,
           client_msg_id, kind, body, sent_at, recalled_at)
           VALUES (?, 'g1', ?, ?, ?, 'text', 'sealed',
                   '2026-12-04T00:00:00.000Z', ?)''',
        [row.$1, row.$2, row.$3, row.$4, row.$5],
      );
    }
    await database.execute(
      "INSERT INTO message_heads (conversation_id, seq) VALUES ('g1',3)",
    );
    for (final ai in ['u1-ai', 'admin-ai']) {
      await database.execute(
        '''INSERT INTO account
           (id, display_name, kind, is_admin, disabled, password_hash,
            failed_passwords, locked_until)
           VALUES (?, ?, 'ai', 0, 0, NULL, 0, 0)''',
        [ai, 'AI $ai'],
      );
      await database.execute(
        'INSERT INTO ai_profile (id, account_id) VALUES (?, ?)',
        ['profile-$ai', ai],
      );
      await database.execute(
        'INSERT INTO ai_operator (ai_id, operator_id) VALUES (?, ?)',
        [ai, ai == 'u1-ai' ? 'u1' : 'admin'],
      );
    }
    // 离场用户自己的记忆（来源=自己的正常/撤回消息）；另一账号的记忆
    // （来源=自己的消息 + 一条指向离场用户消息的跨账号边，只有按来源消息
    // 清理的子语句能覆盖它，否则删父行仍会外键失败）。
    await database.execute(
      '''INSERT INTO encrypted_memory
         (id, owning_operator_id, ai_profile_id, source_account_id, scope_key,
          tier, status, evidence, encrypted_body, created_at)
         VALUES ('mem-u1','u1','profile-u1-ai','u1','chat','t1','active',
                 'userStated','sealed','2026-12-04T00:00:00.000Z')''',
    );
    await database.execute(
      '''INSERT INTO encrypted_memory
         (id, owning_operator_id, ai_profile_id, source_account_id, scope_key,
          tier, status, evidence, encrypted_body, created_at)
         VALUES ('mem-admin','admin','profile-admin-ai','admin','chat','t1',
                 'active','userStated','sealed','2026-12-04T00:00:00.000Z')''',
    );
    for (final edge in [
      ('mem-u1', 'm1'),
      ('mem-u1', 'm2'),
      ('mem-admin', 'm3'),
      ('mem-admin', 'm1'),
    ]) {
      await database.execute(
        'INSERT INTO memory_source_messages (memory_id, source_message_id) VALUES (?, ?)',
        [edge.$1, edge.$2],
      );
    }

    final store = SqliteDepartureStore(database: database);
    // 修复前：DELETE FROM messages 执行时 memory_source_messages 仍引用这些行，
    // FOREIGN KEY constraint failed 会让整个离场事务回滚。
    await store.purge('u1', aiDisposition: AiDisposition.delete);

    expect(await count('messages', 'sender_id = ?', ['u1']), 0);
    expect(await count('encrypted_memory', 'owning_operator_id = ?', ['u1']), 0);
    expect(
      await count(
        'memory_source_messages',
        'memory_id = ?',
        ['mem-u1'],
      ),
      0,
    );
    // 他人记忆保留；指向离场用户消息的跨账号边已清除，只留自己的来源边。
    expect(await count('encrypted_memory', "id = 'mem-admin'"), 1);
    expect(await count('memory_source_messages', "memory_id = 'mem-admin'"), 1);
    expect(
      await count(
        'memory_source_messages',
        "memory_id = 'mem-admin' AND source_message_id = 'm3'",
      ),
      1,
    );
  });

  test('缺少生产表时显式拒绝（fail-closed），不写台账', () async {
    final missingPath = '${dir.path}/missing.sqlite';
    final missing = await SqliteDatabase.open(
      missingPath,
      migrations: [...allMigrations, ...lifecycleMigrations],
    );
    addTearDown(missing.close);
    final store = SqliteDepartureStore(database: missing);
    await expectLater(store.survey('u1'), throwsA(isA<DepartureRefused>()));
    await expectLater(
      store.purge('u1', aiDisposition: AiDisposition.retain),
      throwsA(isA<DepartureRefused>()),
    );
    final rows = await missing.query(
      'SELECT COUNT(*) AS c FROM departure_ledger',
    );
    expect(rows.single['c'], 0);
  });

  test('对象计数跨重启保留（真实行，survey 只读）', () async {
    await seedAccount('u1');
    await database.execute(
      "INSERT INTO device (id, account_id, device_name, access_hash, access_expires, last_used_at) VALUES ('d1','u1','dev','hash',0,0)",
    );
    await database.close();
    database = await openDatabase();
    final store = SqliteDepartureStore(database: database);
    final survey = await store.survey('u1');
    expect(survey.objectCounts['devices'], 1);
  });

  test('审计行保留：不按 actor 全量删除 audit_log', () async {
    await seedAccount('admin', admin: true);
    await seedAccount('u1');
    await database.execute(
      '''INSERT INTO audit_log (at, actor_id, action, target_kind, target_id, meta)
         VALUES ('2026-12-04T00:00:00.000Z', 'u1', 'test.action', 'account', 'u1', '{}')''',
    );
    final store = SqliteDepartureStore(database: database);
    await store.purge('u1', aiDisposition: AiDisposition.delete);
    // REQ-046 管理员审计留存：审计行保留（表无外键，不阻塞账号删除）。
    expect(await count('audit_log', 'actor_id = ?', ['u1']), 1);
    expect(await count('account', 'id = ?', ['u1']), 0);
  });

  test('AI 没有 profile 时按 AI 键取 profile，不发生下标错配', () async {
    await seedAccount('admin', admin: true);
    await seedAccount('u1');
    // 第一个 AI 没有 ai_profile，第二个有；旧实现用下标会错配。
    for (final aiId in ['ai-no-profile', 'ai-with-profile']) {
      await database.execute(
        '''INSERT INTO account
           (id, display_name, kind, is_admin, disabled, password_hash,
            failed_passwords, locked_until)
           VALUES (?, ?, 'ai', 0, 0, NULL, 0, 0)''',
        [aiId, 'AI $aiId'],
      );
      await database.execute(
        'INSERT INTO ai_operator (ai_id, operator_id) VALUES (?, ?)',
        [aiId, 'u1'],
      );
    }
    await database.execute(
      "INSERT INTO ai_profile (id, account_id) VALUES ('profile-ai-2', 'ai-with-profile')",
    );

    final store = SqliteDepartureStore(database: database);
    final purged = await store.purge(
      'u1',
      aiDisposition: AiDisposition.delete,
    );
    expect(purged.objectCounts['aiAccounts'], 2);
    expect(
      await count('account', 'kind = ?', ['ai']),
      0,
      reason: '两个 AI 账号都应被删除',
    );
    expect(await count('account', 'id = ?', ['ai-no-profile']), 0);
    expect(await count('account', 'id = ?', ['ai-with-profile']), 0);
    expect(await count('ai_operator'), 0);
    expect(await count('ai_profile'), 0);
  });

  test('管理员带 AI 时 survey 显式拒绝（route 可映射为 409）', () async {
    await seedAccount('admin', admin: true);
    await database.execute(
      '''INSERT INTO account
         (id, display_name, kind, is_admin, disabled, password_hash,
          failed_passwords, locked_until)
         VALUES ('admin-ai', 'AI', 'ai', 0, 0, NULL, 0, 0)''',
    );
    await database.execute(
      "INSERT INTO ai_operator (ai_id, operator_id) VALUES ('admin-ai', 'admin')",
    );
    final store = SqliteDepartureStore(database: database);
    await expectLater(store.survey('admin'), throwsA(isA<DepartureRefused>()));
    final result = await DepartureService(store: store).survey('admin');
    expect(result.isErr, isTrue);
    expect(result.failureOrNull!.code, FailureCode.conflict);
  });
}
