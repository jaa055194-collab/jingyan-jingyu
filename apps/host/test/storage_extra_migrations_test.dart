import 'dart:convert';
import 'dart:io';

import 'package:jingyu_host/src/composition/migration_plan.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
import 'package:jingyu_host/src/storage/key_provider.dart';
import 'package:jingyu_host/src/storage/migrations.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:jingyu_host/src/storage/storage_module.dart';
import 'package:test/test.dart';

void main() {
  test('write idempotency migrations preserve legacy encrypted rows', () async {
    final dir = await Directory.systemTemp.createTemp('write-key-upgrade-');
    addTearDown(() => dir.delete(recursive: true));
    final path = '${dir.path}/host.sqlite';
    final plan = defaultMigrationPlan();
    // The legacy database predates the write-idempotency migrations (219, 623)
    // and the comparable due-time migration (220), so the positional inserts
    // below still describe the historical 8-column scheduled_messages row.
    final old = await SqliteDatabase.open(path,
        migrations: plan
            .where((m) => m.version != 219 && m.version != 220 && m.version != 623)
            .toList());
    final cipher = AesGcmColumnCipher(List.filled(32, 9));
    addTearDown(cipher.dispose);
    const scheduleAad = 'scheduled_messages:body:old-schedule';
    const memoryAad = '["owner","profile","private:profile:owner","old-memory"]';
    try {
      for (final id in ['owner', 'ai']) {
        await old.execute(
          'INSERT INTO account(id,display_name,kind,is_admin,disabled,password_hash,failed_passwords,locked_until) '
          'VALUES (?,?,?,0,0,?,0,0)', [id, id, id == 'ai' ? 'ai' : 'human', id == 'ai' ? null : 'fixture']);
      }
      await old.execute("INSERT INTO ai_profile VALUES ('profile','ai')");
      await old.execute("INSERT INTO scheduled_messages VALUES "
          "('old-schedule','room','owner','text',?,'2026-12-13T09:00:00.000Z','pending','2026-12-12')",
          [cipher.encrypt('{"text":"tea"}', aad: scheduleAad)]);
      await old.execute("INSERT INTO encrypted_memory VALUES "
          "('old-memory','owner','profile','owner',NULL,'private:profile:owner','t0','pending','modelClaim',?,'2026-12-12')",
          [cipher.encrypt('tea', aad: memoryAad)]);
    } finally {
      await old.close();
    }
    final db = await SqliteDatabase.open(path, migrations: plan);
    addTearDown(db.close);
    for (final (table, key, index, body, aad, plaintext, columns) in [
      ('scheduled_messages', 'client_scheduled_id', 'scheduled_client_id', 'body', scheduleAad, '{"text":"tea"}', ['conversation_id','sender_id','client_scheduled_id']),
      ('encrypted_memory', 'capture_key', 'memory_capture_key', 'encrypted_body', memoryAad, 'tea', ['owning_operator_id','ai_profile_id','capture_key']),
    ]) {
      final row = (await db.query('SELECT * FROM $table')).single;
      expect(row, containsPair(key, isNull));
      expect(cipher.decrypt(row[body]! as String, aad: aad).value, plaintext);
      final indexes = await db.query('PRAGMA index_list($table)');
      expect(indexes, contains(allOf(containsPair('name', index), containsPair('unique', 1), containsPair('partial', 1))));
      expect((await db.query('PRAGMA index_info($index)')).map((r) => r['name']), columns);
    }
    expect(await db.integrityCheck(), 'ok');
  });

  test(
    'StorageModule accepts module migrations without changing M01 defaults',
    () async {
      final dir = await Directory.systemTemp.createTemp(
        'jingyu-module-migration-',
      );
      final storage = StorageModule(
        databasePath: '${dir.path}/host.sqlite',
        keyProvider: EnvKeyProvider(base64Encode(List<int>.filled(32, 4))),
        migrations: [
          ...allMigrations,
          const Migration(
            200,
            'probe',
            'CREATE TABLE module_probe (id TEXT PRIMARY KEY);',
          ),
        ],
      );
      addTearDown(() async {
        await storage.stop();
        await dir.delete(recursive: true);
      });
      await storage.start();
      expect(await storage.database.schemaVersion(), 200);
      await storage.database.execute('INSERT INTO module_probe VALUES (?)', [
        'saved',
      ]);
      expect(
        (await storage.database.query(
          'SELECT id FROM module_probe',
        )).single['id'],
        'saved',
      );
    },
  );
}
