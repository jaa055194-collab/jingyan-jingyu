import 'dart:io';

import 'package:jingyu_host/src/composition/migration_plan.dart';
import 'package:jingyu_host/src/storage/database.dart';
import 'package:jingyu_host/src/storage/migrations.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:jingyu_host/src/storage/storage_upgrader.dart';
import 'package:test/test.dart';

import 'support/b1_upgrade_fixture.dart';

void main() {
  late Directory dir;
  late String path;
  final opened = <SqliteDatabase>[];

  List<Migration> oldPlan() =>
      defaultMigrationPlan().where((m) => m.version <= 1309).toList();

  Future<SqliteDatabase> open([List<Migration>? migrations]) async {
    final db = await SqliteDatabase.open(
      path,
      migrations: migrations ?? defaultMigrationPlan(),
    );
    opened.add(db);
    return db;
  }

  Future<SqliteDatabase> openWithFixture() async {
    final db = await open();
    await ensureUpgradeFixtureSchema(db);
    return db;
  }

  Future<void> closeAll() async {
    for (final db in opened.reversed) {
      await db.close();
    }
    opened.clear();
  }

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('b1-upgrade-');
    path = '${dir.path}/host.sqlite';
  });

  tearDown(() async {
    await closeAll();
    await dir.delete(recursive: true);
  });

  test('empty database receives append-only upgrade schema', () async {
    final db = await open();
    final plan = defaultMigrationPlan();
    expect(plan.map((m) => m.version), contains(1310));
    expect(await db.schemaVersion(), greaterThanOrEqualTo(1310));
    final tables = (await db.query(
      "SELECT name FROM sqlite_master WHERE type = 'table'",
    )).map((r) => r['name']).toSet();
    expect(
      tables,
      containsAll([
        'storage_upgrades',
        'storage_upgrade_events',
        'key_store',
        'schema_migrations',
      ]),
    );
    expect(await db.integrityCheck(), 'ok');
  });

  test(
    'register validates identifiers and versions without SQL injection',
    () async {
      final db = await open();
      await ensureUpgradeFixtureSchema(db);
      final upgrader = StorageUpgrader(db);
      Future<BackfillEvidence> evidence() async => const BackfillEvidence(
        effectiveRows: 0,
        observedRows: 0,
        orphanCount: 0,
        referencesOk: true,
        queryPlan: ['SCAN'],
        sampleDigest: 'sample',
      );
      final badTable = UpgradeDefinition(
        name: 'bad',
        sourceTable: 'b1_items; DROP TABLE key_store',
        keyColumn: 'id',
        fromVersion: 1,
        toVersion: 2,
        batchSize: 1,
        apply: (_, _) async {},
        verify: (_, _) => evidence(),
      );
      await expectLater(
        upgrader.register(badTable),
        throwsA(
          isA<UpgradeException>().having(
            (e) => e.code,
            'code',
            'invalid_definition',
          ),
        ),
      );
      expect(
        (await db.query(
          "SELECT COUNT(*) AS n FROM sqlite_master WHERE name = 'key_store'",
        )).single['n'],
        1,
      );
      await expectLater(
        upgrader.register(
          UpgradeDefinition(
            name: 'noop',
            sourceTable: 'b1_items',
            keyColumn: 'id',
            fromVersion: 2,
            toVersion: 2,
            batchSize: 1,
            apply: (_, _) async {},
            verify: (_, _) => evidence(),
          ),
        ),
        throwsA(
          isA<UpgradeException>().having(
            (e) => e.code,
            'code',
            'invalid_definition',
          ),
        ),
      );
    },
  );

  test(
    'registration is bound to one source table and single-column primary key',
    () async {
      final db = await openWithFixture();
      await db.execute('CREATE TABLE b1_not_pk (id INTEGER, label TEXT)');
      await db.execute('INSERT INTO b1_not_pk VALUES (1, ?)', ['dup-a']);
      await db.execute('INSERT INTO b1_not_pk VALUES (1, ?)', ['dup-b']);
      await db.execute(
        'CREATE TABLE b1_composite (a INTEGER, b INTEGER, label TEXT, '
        'PRIMARY KEY(a, b))',
      );
      await db.execute(
        'CREATE TABLE b1_nullable_key (id TEXT PRIMARY KEY, label TEXT)',
      );
      final upgrader = StorageUpgrader(db);
      Future<BackfillEvidence> evidence() async => const BackfillEvidence(
        effectiveRows: 0,
        observedRows: 0,
        orphanCount: 0,
        referencesOk: true,
        queryPlan: ['SCAN'],
        sampleDigest: 'sample',
      );
      Future<void> noop(Tx _, List<Map<String, Object?>> _) async {}
      UpgradeDefinition def(String table, String key, {String name = 'bad'}) =>
          UpgradeDefinition(
            name: name,
            sourceTable: table,
            keyColumn: key,
            fromVersion: 1,
            toVersion: 2,
            batchSize: 1,
            apply: noop,
            verify: (_, _) => evidence(),
          );
      for (final bad in [
        def('b1_not_pk', 'id', name: 'no-pk'),
        def('b1_composite', 'a', name: 'composite'),
        def('b1_nullable_key', 'id', name: 'nullable'),
        def('missing_table', 'id', name: 'missing'),
        def('b1_items', 'label', name: 'not-pk-column'),
      ]) {
        await expectLater(
          upgrader.register(bad),
          throwsA(
            isA<UpgradeException>().having(
              (e) => e.code,
              'code',
              'invalid_definition',
            ),
          ),
          reason: bad.name,
        );
      }
      expect(
        (await db.query(
          'SELECT COUNT(*) AS n FROM storage_upgrades',
        )).single['n'],
        0,
      );

      final registered = await upgrader.register(
        def('b1_items', 'id', name: 'items'),
      );
      expect(registered.sourceTable, 'b1_items');
      expect(registered.keyColumn, 'id');
      expect(registered.revision, 0);
      await expectLater(
        upgrader.register(def('b1_item_views', 'item_id', name: 'items')),
        throwsA(
          isA<UpgradeException>().having(
            (e) => e.code,
            'code',
            'definition_mismatch',
          ),
        ),
      );
    },
  );

  test('empty source registers, verifies and cuts over exactly once', () async {
    final db = await openWithFixture();
    final upgrader = StorageUpgrader(db);
    final def = itemsDefinition();
    final registered = await upgrader.register(def);
    expect(registered.status, UpgradeStatus.pending);
    expect(registered.sourceTable, 'b1_items');
    expect(registered.keyColumn, 'id');
    expect(registered.readVersion, 1);
    expect(registered.writeVersion, 2);
    expect(registered.previousReadVersion, 1);
    expect(registered.writerEnabled, isFalse);
    expect(registered.cursor, isNull);
    expect(registered.processed, 0);
    expect(registered.errorCount, 0);

    final backfilled = await upgrader.run(def);
    expect(backfilled.status, UpgradeStatus.backfilled);
    expect(backfilled.processed, 0);
    expect(backfilled.writerEnabled, isFalse);

    final verified = await upgrader.verify(def);
    expect(verified.status, UpgradeStatus.verified);
    expect(verified.evidence?.effectiveRows, 0);
    expect(verified.evidence?.observedRows, 0);
    expect(
      verified.evidence?.passed,
      isTrue,
      reason: verified.evidence?.toJson().toString(),
    );

    // Repeating verify after success is a no-op, not another error or event.
    final verifiedAgain = await upgrader.verify(def);
    expect(verifiedAgain.status, UpgradeStatus.verified);
    expect(verifiedAgain.errorCount, 0);

    final cut = await upgrader.cutover(def);
    expect(cut.status, UpgradeStatus.verified);
    expect(cut.readVersion, 2);
    expect(cut.writeVersion, 2);
    expect(cut.previousReadVersion, 1);
    expect(cut.writerEnabled, isTrue);
    final cutAgain = await upgrader.cutover(def);
    expect(cutAgain.readVersion, 2);
    expect(cutAgain.writerEnabled, isTrue);
    final events = await upgrader.events(def.name);
    expect(
      events.map((e) => e.event),
      containsAllInOrder(['registered', 'verified', 'cutover']),
    );
    expect(events.where((e) => e.event == 'cutover'), hasLength(1));
  });

  test(
    'old database backfills bounded batches and cuts read over only after verification',
    () async {
      // A 1309 database with real legacy data.
      final old = await open(oldPlan());
      await old.execute(
        "INSERT INTO key_store(id, wrapped_dek) VALUES ('legacy', 'sealed')",
      );
      await old.close();
      opened.clear();

      final db = await openWithFixture();
      await seedUpgradeItems(db, 5);
      final upgrader = StorageUpgrader(db);
      final def = itemsDefinition();

      final registered = await upgrader.register(def);
      expect(registered.processed, 0);
      expect(registered.readVersion, 1);

      final partial = await upgrader.run(def, maxBatches: 2);
      expect(partial.status, UpgradeStatus.running);
      expect(partial.processed, 4);
      expect(partial.batchCount, 2);
      expect(partial.cursor, '4');
      expect(partial.readVersion, 1);
      expect(partial.writerEnabled, isFalse);
      expect(
        (await db.query('SELECT COUNT(*) AS n FROM b1_item_views')).single['n'],
        4,
      );
      await expectLater(
        upgrader.cutover(def),
        throwsA(
          isA<UpgradeException>().having(
            (e) => e.code,
            'code',
            'invalid_state',
          ),
        ),
      );
      await db.close();
      opened.clear();

      // Restart resumes at the committed cursor.
      final reopened = await open();
      final upgrader2 = StorageUpgrader(reopened);
      final resumed = await upgrader2.run(def);
      expect(resumed.status, UpgradeStatus.backfilled);
      expect(resumed.processed, 5);
      expect(resumed.batchCount, 3);
      expect(resumed.cursor, '5');
      expect(
        (await reopened.query(
          'SELECT COUNT(*) AS n FROM b1_item_views',
        )).single['n'],
        5,
      );
      expect(
        (await reopened.query(
          'SELECT COUNT(*) AS n FROM b1_apply_counts WHERE attempts != 1',
        )).single['n'],
        0,
      );

      // A second run after backfill does not reapply rows or advance batches.
      final repeated = await upgrader2.run(def);
      expect(repeated.processed, 5);
      expect(repeated.batchCount, 3);
      expect(
        (await reopened.query(
          'SELECT COUNT(*) AS n FROM b1_apply_counts',
        )).single['n'],
        5,
      );

      final verified = await upgrader2.verify(def);
      expect(verified.status, UpgradeStatus.verified);
      expect(verified.evidence?.effectiveRows, 5);
      expect(verified.evidence?.observedRows, 5);
      expect(verified.evidence?.orphanCount, 0);
      expect(verified.evidence?.queryPlan, isNotEmpty);
      expect(verified.evidence?.sampleDigest, hasLength(64));
      expect(verified.readVersion, 1, reason: 'verify must not switch readers');
      expect(verified.writerEnabled, isFalse);

      final cut = await upgrader2.cutover(def);
      expect(cut.readVersion, 2);
      expect(cut.writerEnabled, isTrue);
      expect(
        (await reopened.query(
          "SELECT wrapped_dek FROM key_store WHERE id = 'legacy'",
        )).single['wrapped_dek'],
        'sealed',
      );
      expect(await reopened.integrityCheck(), 'ok');
    },
  );

  test(
    'failed batch rolls back rows and cursor, counts the error, and retries cleanly',
    () async {
      final db = await openWithFixture();
      await seedUpgradeItems(db, 5);
      final upgrader = StorageUpgrader(db);
      var fail = true;
      final def = itemsDefinition(
        apply: (tx, rows) async {
          for (final row in rows) {
            final id = row['id']! as int;
            await tx.execute(
              'INSERT INTO b1_item_views(item_id, label) VALUES (?, ?) '
              'ON CONFLICT(item_id) DO UPDATE SET label = excluded.label',
              [id, row['label']],
            );
            await tx.execute(
              'INSERT INTO b1_apply_counts(item_id, attempts) VALUES (?, 1) '
              'ON CONFLICT(item_id) DO UPDATE SET attempts = attempts + 1',
              [id],
            );
            if (fail && id == 3) {
              throw StateError('injected batch failure');
            }
          }
        },
      );
      await upgrader.register(def);
      await expectLater(
        upgrader.run(def),
        throwsA(isA<UpgradeBatchException>()),
      );
      final failed = await upgrader.state(def.name);
      expect(failed.status, UpgradeStatus.failed);
      expect(failed.processed, 2);
      expect(failed.cursor, '2');
      expect(failed.errorCount, 1);
      expect(failed.lastErrorCode, 'StateError');
      // Row 3 was written inside the failed transaction and must be gone; cursor
      // must stay on row 2 so retry starts at row 3.
      expect(
        (await db.query(
          'SELECT item_id FROM b1_item_views ORDER BY item_id',
        )).map((r) => r['item_id']),
        [1, 2],
      );
      expect(
        (await db.query(
          'SELECT item_id FROM b1_apply_counts ORDER BY item_id',
        )).map((r) => r['item_id']),
        [1, 2],
      );
      final eventsAfterFailure = await upgrader.events(def.name);
      expect(eventsAfterFailure.last.event, 'failed');

      fail = false;
      final recovered = await upgrader.run(def);
      expect(recovered.status, UpgradeStatus.backfilled);
      expect(recovered.processed, 5);
      expect(recovered.errorCount, 1, reason: 'error count is cumulative');
      expect(recovered.lastErrorCode, isNull);
      expect(
        (await db.query(
          'SELECT COUNT(*) AS n FROM b1_apply_counts WHERE attempts != 1',
        )).single['n'],
        0,
      );
      final verified = await upgrader.verify(def);
      expect(verified.status, UpgradeStatus.verified);
      final cut = await upgrader.cutover(def);
      expect(cut.readVersion, 2);
    },
  );

  test(
    'verification failure blocks cutover and can be retried after fixing evidence',
    () async {
      final db = await openWithFixture();
      await seedUpgradeItems(db, 3);
      final upgrader = StorageUpgrader(db);
      await upgrader.run(itemsDefinition());
      var bad = true;
      final def = itemsDefinition(
        verify: (tx, state) async {
          final evidence = await verifyItemRows(tx, state);
          if (!bad) return evidence;
          return BackfillEvidence(
            effectiveRows: evidence.effectiveRows - 1,
            observedRows: evidence.observedRows,
            orphanCount: evidence.orphanCount + 1,
            referencesOk: false,
            queryPlan: evidence.queryPlan,
            sampleDigest: evidence.sampleDigest,
          );
        },
      );
      final rejected = await upgrader.verify(def);
      expect(rejected.status, UpgradeStatus.failed);
      expect(rejected.lastErrorCode, 'verification_failed');
      expect(rejected.errorCount, 1);
      expect(rejected.readVersion, 1);
      expect(rejected.writerEnabled, isFalse);
      expect(rejected.evidence?.passed, isFalse);
      expect(rejected.evidence?.evidenceDigest, isNotEmpty);
      await expectLater(
        upgrader.cutover(def),
        throwsA(
          isA<UpgradeException>().having(
            (e) => e.code,
            'code',
            'invalid_state',
          ),
        ),
      );

      bad = false;
      final accepted = await upgrader.verify(def);
      expect(accepted.status, UpgradeStatus.verified);
      expect(accepted.errorCount, 1);
      expect(accepted.evidence?.passed, isTrue);
      final cut = await upgrader.cutover(def);
      expect(cut.readVersion, 2);
      expect(cut.writerEnabled, isTrue);
    },
  );

  test(
    'source writes after verification are caught by re-verification at cutover',
    () async {
      final db = await openWithFixture();
      await seedUpgradeItems(db, 3);
      final upgrader = StorageUpgrader(db);
      final def = itemsDefinition();
      await upgrader.run(def);
      final verified = await upgrader.verify(def);
      expect(verified.status, UpgradeStatus.verified);

      // A legacy writer inserts a new source row between verify and cutover.
      await db.execute("INSERT INTO b1_items(id, label) VALUES (4, 'item-4')");
      await expectLater(
        upgrader.cutover(def),
        throwsA(
          isA<UpgradeException>().having(
            (e) => e.code,
            'code',
            'verification_failed',
          ),
        ),
      );
      final blocked = await upgrader.state(def.name);
      expect(blocked.status, UpgradeStatus.failed);
      expect(blocked.lastErrorCode, 'verification_failed');
      expect(blocked.errorCount, 1);
      expect(blocked.readVersion, 1);
      expect(blocked.writerEnabled, isFalse);
      expect(blocked.evidence?.passed, isFalse);

      // Re-running the backfill picks up the new row from the saved cursor.
      final resumed = await upgrader.run(def);
      expect(resumed.status, UpgradeStatus.backfilled);
      expect(resumed.processed, 4);
      final reverified = await upgrader.verify(def);
      expect(reverified.status, UpgradeStatus.verified);
      final cut = await upgrader.cutover(def);
      expect(cut.readVersion, 2);
      expect(cut.writerEnabled, isTrue);
      expect(
        (await db.query('SELECT COUNT(*) AS n FROM b1_item_views')).single['n'],
        4,
      );
    },
  );

  test(
    'separate connections resume batches and a delayed runner cannot revert cutover',
    () async {
      final a = await openWithFixture();
      final b = await openWithFixture();
      await seedUpgradeItems(a, 5);
      final ua = StorageUpgrader(a);
      final ub = StorageUpgrader(b);
      final def = itemsDefinition();
      await ua.register(def);
      final first = await ua.run(def, maxBatches: 1);
      expect(first.status, UpgradeStatus.running);
      expect(first.processed, 2);
      expect(first.cursor, '2');
      final second = await ub.run(def, maxBatches: 1);
      expect(second.status, UpgradeStatus.running);
      expect(second.processed, 4);
      expect(second.cursor, '4');
      final done = await ub.run(def);
      expect(done.status, UpgradeStatus.backfilled);
      expect(done.processed, 5);
      expect(done.cursor, '5');
      expect(
        (await a.query(
          'SELECT COUNT(*) AS n FROM b1_apply_counts WHERE attempts != 1',
        )).single['n'],
        0,
      );
      expect(
        (await a.query(
          'SELECT item_id FROM b1_item_views ORDER BY item_id',
        )).map((r) => r['item_id']),
        [1, 2, 3, 4, 5],
      );
      await ub.verify(def);
      final cut = await ua.cutover(def);
      expect(cut.readVersion, 2);
      expect(cut.status, UpgradeStatus.verified);
      // A delayed runner on the old connection cannot revert verified state.
      final delayed = await ub.run(def);
      expect(delayed.status, UpgradeStatus.verified);
      expect(delayed.readVersion, 2);
      expect(delayed.writerEnabled, isTrue);
      expect((await ua.rollback(def.name)).status, UpgradeStatus.rolledBack);
    },
  );

  test(
    'rollback stops new writers, restores previous read version, and preserves revocations and receipts',
    () async {
      final db = await openWithFixture();
      await seedUpgradeItems(db, 3);
      final upgrader = StorageUpgrader(db);
      final def = itemsDefinition();
      await upgrader.run(def);
      await upgrader.verify(def);
      await upgrader.cutover(def);
      final delayed = await upgrader.run(def);
      expect(delayed.status, UpgradeStatus.verified);
      expect(delayed.readVersion, 2);
      expect(delayed.writerEnabled, isTrue);

      await db.execute(
        "INSERT INTO b1_revocations(id, revoked_at) VALUES ('grant:a', '2026-12-16T00:00:00.000Z')",
      );
      await db.execute(
        "INSERT INTO b1_receipts(id, payload) VALUES ('receipt:1', '{\"delivered\":true}')",
      );

      final rolledBack = await upgrader.rollback(def.name);
      expect(rolledBack.status, UpgradeStatus.rolledBack);
      expect(rolledBack.readVersion, 1);
      expect(rolledBack.writeVersion, 2);
      expect(rolledBack.previousReadVersion, 1);
      expect(rolledBack.writerEnabled, isFalse);
      expect(rolledBack.processed, 3);
      expect(rolledBack.evidence?.passed, isTrue);
      expect((await db.query('SELECT id FROM b1_revocations')), [
        {'id': 'grant:a'},
      ]);
      expect(
        (await db.query('SELECT payload FROM b1_receipts WHERE id = ?', [
          'receipt:1',
        ])).single['payload'],
        '{"delivered":true}',
      );
      expect(
        (await db.query('SELECT COUNT(*) AS n FROM b1_item_views')).single['n'],
        3,
        reason:
            'rollback keeps the built read model and cursor for reconciliation',
      );
      final events = await upgrader.events(def.name);
      expect(events.last.event, 'rollback');
      expect(events.last.fromVersion, 2);
      expect(events.last.toVersion, 1);
      expect(events.where((e) => e.event == 'rollback'), hasLength(1));

      // Repeating rollback is idempotent; new writers remain stopped.
      final again = await upgrader.rollback(def.name);
      expect(again.writerEnabled, isFalse);
      expect(
        (await upgrader.events(def.name)).where((e) => e.event == 'rollback'),
        hasLength(1),
      );
      await expectLater(
        upgrader.cutover(def),
        throwsA(isA<UpgradeException>()),
      );
      await expectLater(upgrader.run(def), throwsA(isA<UpgradeException>()));
    },
  );

  test(
    'new schema remains readable and writable by the previous application version',
    () async {
      // Old application creates its database and rows.
      final old = await open(oldPlan());
      await old.execute(
        "INSERT INTO key_store(id, wrapped_dek) VALUES ('old', 'one')",
      );
      await old.close();
      opened.clear();

      // New application upgrades and switches readers.
      final fresh = await openWithFixture();
      await seedUpgradeItems(fresh, 3);
      final upgrader = StorageUpgrader(fresh);
      final def = itemsDefinition();
      await upgrader.run(def);
      await upgrader.verify(def);
      await upgrader.cutover(def);
      await fresh.execute(
        "INSERT INTO key_store(id, wrapped_dek) VALUES ('new', 'two')",
      );
      await fresh.close();
      opened.clear();

      // Old application opens the same file with its old migration list. It
      // never touches newer tables and still reads/writes legacy tables.
      final downgraded = await open(oldPlan());
      expect(
        (await downgraded.query(
          'SELECT id FROM key_store ORDER BY id',
        )).map((r) => r['id']),
        ['new', 'old'],
      );
      await downgraded.execute(
        "INSERT INTO key_store(id, wrapped_dek) VALUES ('old-write', 'three')",
      );
      await downgraded.close();
      opened.clear();

      // New application reopens: old writes and new upgrade state both survive.
      final latest = await open();
      expect(await latest.schemaVersion(), greaterThanOrEqualTo(1310));
      expect(
        (await latest.query(
          'SELECT id FROM key_store ORDER BY id',
        )).map((r) => r['id']),
        ['new', 'old', 'old-write'],
      );
      expect((await upgraderState(latest, def.name)).readVersion, 2);
      expect(
        (await latest.query(
          'SELECT COUNT(*) AS n FROM b1_item_views',
        )).single['n'],
        3,
      );
      expect(await latest.integrityCheck(), 'ok');
    },
  );

  test(
    'power loss inside a batch leaves only the committed prefix, then resumes cleanly',
    () async {
      final db = await openWithFixture();
      await seedUpgradeItems(db, 5);
      final upgrader = StorageUpgrader(db);
      final def = itemsDefinition();
      await upgrader.register(def);
      final first = await upgrader.run(def, maxBatches: 1);
      expect(first.status, UpgradeStatus.running);
      expect(first.processed, 2);
      await db.close();
      opened.clear();

      final marker = '${dir.path}/crash-marker';
      final childTest = File(
        'test/fixtures/b1_power_loss_child_test.dart',
      ).absolute.path;
      final crashed = await Process.run(
        Platform.resolvedExecutable,
        ['test', '--reporter', 'compact', childTest],
        workingDirectory: Directory.current.path,
        environment: {
          ...Platform.environment,
          'B1_POWER_LOSS_DB': path,
          'B1_POWER_LOSS_MARKER': marker,
        },
        stdoutEncoding: const SystemEncoding(),
        stderrEncoding: const SystemEncoding(),
      ).timeout(const Duration(seconds: 90));
      expect(
        crashed.exitCode,
        9,
        reason: '${crashed.stdout}\n${crashed.stderr}',
      );
      expect(
        File(marker).existsSync(),
        isTrue,
        reason: 'child must reach uncommitted writes',
      );

      final reopened = await open();
      final upgrader2 = StorageUpgrader(reopened);
      final recovered = await upgrader2.state(def.name);
      expect(recovered.status, UpgradeStatus.running);
      expect(recovered.processed, 2);
      expect(recovered.cursor, '2');
      expect(recovered.errorCount, 0);
      // Uncommitted rows from the killed transaction must not exist.
      expect(
        (await reopened.query(
          'SELECT item_id FROM b1_item_views ORDER BY item_id',
        )).map((r) => r['item_id']),
        [1, 2],
      );
      expect(
        (await reopened.query(
          'SELECT item_id FROM b1_apply_counts ORDER BY item_id',
        )).map((r) => r['item_id']),
        [1, 2],
      );
      expect(await reopened.integrityCheck(), 'ok');

      final resumed = await upgrader2.run(def);
      expect(resumed.status, UpgradeStatus.backfilled);
      expect(resumed.processed, 5);
      expect(resumed.cursor, '5');
      expect(
        (await reopened.query(
          'SELECT COUNT(*) AS n FROM b1_apply_counts WHERE attempts != 1',
        )).single['n'],
        0,
      );
      await upgrader2.verify(def);
      expect((await upgrader2.cutover(def)).readVersion, 2);
    },
  );

  test(
    'restoring a pre-upgrade backup recovers legacy rows and re-applies additive migrations',
    () async {
      // Pre-upgrade database and backup.
      final old = await open(oldPlan());
      await old.execute(
        "INSERT INTO key_store(id, wrapped_dek) VALUES ('before-backup', 'sealed')",
      );
      await old.execute('PRAGMA wal_checkpoint(TRUNCATE)');
      await old.close();
      opened.clear();
      final backup = File('${dir.path}/pre-upgrade.sqlite');
      await File(path).copy(backup.path);

      // Upgrade, then simulate that the live file is lost and the old backup is restored.
      final live = await openWithFixture();
      await seedUpgradeItems(live, 2);
      final upgrader = StorageUpgrader(live);
      final def = itemsDefinition();
      await upgrader.run(def);
      await live.execute(
        "INSERT INTO key_store(id, wrapped_dek) VALUES ('after-upgrade', 'new')",
      );
      await live.close();
      opened.clear();
      for (final suffix in ['', '-wal', '-shm']) {
        final file = File('$path$suffix');
        if (file.existsSync()) await file.delete();
      }
      await backup.copy(path);

      // A backup predates B1 tables and new rows. Reopening applies the additive
      // migrations, keeps the old data, and leaves the app ready to reconcile.
      final restored = await open();
      expect(await restored.schemaVersion(), greaterThanOrEqualTo(1310));
      expect(
        (await restored.query('SELECT id FROM key_store')).map((r) => r['id']),
        ['before-backup'],
      );
      expect(
        (await restored.query(
          "SELECT name FROM sqlite_master WHERE name = 'storage_upgrades'",
        )),
        isNotEmpty,
      );
      expect(
        (await restored.query(
          'SELECT COUNT(*) AS n FROM storage_upgrades',
        )).single['n'],
        0,
        reason: 'a restored pre-B1 backup needs its backfills registered again',
      );
      expect(await restored.integrityCheck(), 'ok');
    },
  );
}

Future<UpgradeState> upgraderState(Database db, String name) =>
    StorageUpgrader(db).state(name);
