import 'dart:io';

import 'package:jingyu_host/src/storage/database_observer.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:test/test.dart';

void main() {
  late Directory dir;
  late String path;
  final opened = <SqliteDatabase>[];

  Future<SqliteDatabase> open({DatabaseObserver? observer}) async {
    final db = await SqliteDatabase.open(path, observer: observer);
    opened.add(db);
    return db;
  }

  Future<void> probe(SqliteDatabase db) async {
    await db.execute('CREATE TABLE IF NOT EXISTS probe (value TEXT NOT NULL)');
    await db.execute('INSERT INTO probe(value) VALUES (?)', ['one']);
    final rows = await db.query('SELECT value FROM probe');
    await db.transaction((tx) async {
      await tx.execute('INSERT INTO probe(value) VALUES (?)', ['two']);
      await tx.query('SELECT value FROM probe');
    });
    expect(rows.map((row) => row['value']), ['one']);
  }

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('jingyu-observer-');
    path = '${dir.path}/observer.sqlite';
  });
  tearDown(() async {
    for (final db in opened.reversed) {
      await db.close();
    }
    opened.clear();
    await dir.delete(recursive: true);
  });

  test('observer is off by default and behavior is unchanged', () async {
    final db = await open();
    await probe(db);
    expect((await db.query('SELECT COUNT(*) AS n FROM probe')).single['n'], 2);
    expect(await db.schemaVersion(), 1);
    expect(await db.integrityCheck(), 'ok');
  });

  test('observer records query execute transaction exactly once', () async {
    final events = <DatabaseOpEvent>[];
    final db = await open(observer: events.add);
    await probe(db);

    // Tx-internal operations and the open-time migrations add no events.
    expect(events.map((event) => event.op), [
      'execute',
      'execute',
      'query',
      'transaction',
    ]);
    for (final event in events) {
      expect(event.queueWait, greaterThanOrEqualTo(Duration.zero));
      expect(event.duration, greaterThanOrEqualTo(Duration.zero));
      expect(event.busy, isFalse);
    }
  });

  test('concurrent mixed operations are each observed exactly once', () async {
    final events = <DatabaseOpEvent>[];
    final db = await open(observer: events.add);
    await db.execute('CREATE TABLE probe (value TEXT NOT NULL)');
    events.clear();

    const perKind = 25;
    final operations = <Future<Object?>>[
      for (var i = 0; i < perKind; i++) ...[
        db.execute('INSERT INTO probe(value) VALUES (?)', ['v$i']),
        db.query('SELECT value FROM probe WHERE value = ?', ['v$i']),
        db.transaction((tx) async {
          await tx.execute('INSERT INTO probe(value) VALUES (?)', ['t$i']);
          return tx.query('SELECT COUNT(*) FROM probe');
        }),
      ],
    ];
    await Future.wait(operations);

    expect(events, hasLength(perKind * 3));
    for (final op in ['execute', 'query', 'transaction']) {
      expect(events.where((event) => event.op == op), hasLength(perKind));
    }
    expect(events.every((event) => !event.busy), isTrue);
    // One serialized connection: queued callers must have waited.
    expect(events.any((event) => event.queueWait > Duration.zero), isTrue);
    expect(
      (await db.query('SELECT COUNT(*) AS n FROM probe')).single['n'],
      perKind * 2,
    );
  });

  test('a throwing observer cannot break operations or close', () async {
    var calls = 0;
    final db = await open(
      observer: (event) {
        calls++;
        throw StateError('observer bug');
      },
    );
    await probe(db);
    expect(calls, 4);
    expect((await db.query('SELECT COUNT(*) AS n FROM probe')).single['n'], 2);
    expect(calls, 5);
    await expectLater(
      db.transaction((tx) async => throw StateError('rollback')),
      throwsStateError,
    );
    expect(calls, 6);
    await db.close();
    await expectLater(db.query('SELECT 1'), throwsStateError);
  });

  test('transaction Zone guard still rejects outer Database calls', () async {
    final events = <DatabaseOpEvent>[];
    final db = await open(observer: events.add);
    await expectLater(
      db.transaction((tx) async {
        await tx.query('SELECT 1');
        await db.query('SELECT 1');
      }),
      throwsStateError,
    );
    // Only the enclosing transaction is observed; the rejected outer call
    // never reaches the serial queue.
    expect(events, hasLength(1));
    expect(events.single.op, 'transaction');
    expect(events.single.busy, isFalse);
    await expectLater(
      db.transaction((tx) => db.execute('SELECT 1')),
      throwsStateError,
    );
    expect(events, hasLength(2));
    expect((await db.query('SELECT 1')).single.values.single, 1);
    expect(events, hasLength(3));
  });
}
