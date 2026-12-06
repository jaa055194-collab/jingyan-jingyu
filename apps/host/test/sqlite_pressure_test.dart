@Timeout(Duration(minutes: 2))
library;

import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';

import '../tool/sqlite_pressure.dart' hide main;

void main() {
  test('tiny mixed run writes a complete report without host paths', () async {
    final directory = await Directory.systemTemp.createTemp(
      'jingyu-pressure-smoke-',
    );
    addTearDown(() async {
      await directory.delete(recursive: true);
    });
    final out = '${directory.path}/pressure-report.json';
    final report = await runSqlitePressure(
      SqlitePressureConfig(
        messages: 200,
        conversations: 2,
        durationSeconds: 2,
        writers: 2,
        syncReaders: 2,
        searchers: 1,
        exportIntervalSeconds: 1,
        usageIntervalSeconds: 1,
        backupIntervalSeconds: 1,
        out: out,
        label: 'smoke',
      ),
    );

    final file = File(out);
    expect(await file.exists(), isTrue);
    final text = await file.readAsString();
    final decoded = (jsonDecode(text) as Map).cast<String, Object?>();
    expect(decoded['schema'], 1);
    expect(decoded['label'], 'smoke');
    expect(decoded['seededMessages'], 200);
    expect(decoded['sqliteVersion'], isNotEmpty);
    expect(decoded['durationSeconds'], greaterThanOrEqualTo(2));

    final workloads = (decoded['workloads'] as Map).cast<String, Object?>();
    expect(
      workloads.keys,
      containsAll(['append', 'sync', 'search', 'export', 'usage', 'backup']),
    );
    const statKeys = ['count', 'errors', 'p50Ms', 'p95Ms', 'p99Ms', 'maxMs'];
    for (final entry in workloads.entries) {
      final stats = (entry.value as Map).cast<String, Object?>();
      expect(stats.keys, containsAll(statKeys), reason: entry.key);
      expect(stats['count'], greaterThanOrEqualTo(0), reason: entry.key);
    }
    for (final name in ['append', 'sync']) {
      final stats = (workloads[name] as Map).cast<String, Object?>();
      expect(stats['count'], greaterThan(0), reason: name);
      expect(stats['errors'], 0, reason: name);
    }
    // Enabled periodic workloads run immediately, so even a two second run
    // covers export, the admin usage summary and the online backup.
    for (final name in ['search', 'export', 'usage', 'backup']) {
      final stats = (workloads[name] as Map).cast<String, Object?>();
      expect(stats['count'], greaterThan(0), reason: name);
    }

    final database = (decoded['database'] as Map).cast<String, Object?>();
    expect(database.keys, containsAll(['query', 'execute', 'transaction']));
    const dbKeys = [
      'count',
      'busyCount',
      'queueWaitP50Ms',
      'queueWaitP95Ms',
      'queueWaitP99Ms',
      'queueWaitMaxMs',
      'durationP95Ms',
      'durationMaxMs',
    ];
    for (final entry in database.entries) {
      final stats = (entry.value as Map).cast<String, Object?>();
      expect(stats.keys, containsAll(dbKeys), reason: entry.key);
      // This workload mix writes through transactions and reads with plain
      // queries; a bare execute() may legitimately not occur, and the
      // observer unit tests already cover execute events directly.
      if (entry.key != 'execute') {
        expect(stats['count'], greaterThan(0), reason: entry.key);
      }
    }

    final rss = (decoded['rssBytes'] as Map).cast<String, Object?>();
    expect(rss.keys, containsAll(['start', 'max', 'end']));
    expect(rss['start'], greaterThan(0));
    expect(rss['max'], greaterThanOrEqualTo(rss['start'] as num));

    // Synthetic report only: no temp dir, drive letters or absolute paths.
    expect(text, isNot(contains(directory.path)));
    expect(RegExp(r'[A-Za-z]:[\\/]').hasMatch(text), isFalse);
    for (final prefix in ['/tmp/', '/home/', '/Users/', '/var/', '\\\\']) {
      expect(text, isNot(contains(prefix)));
    }
    expect(text, isNot(contains(Platform.localHostname)));

    // The returned map is the same document that was written.
    expect(report['label'], decoded['label']);
    expect(
      (report['workloads'] as Map<String, Object?>)['append'],
      workloads['append'],
    );
  });

  test('argument parsing keeps defaults and rejects bad input', () {
    final config = parseSqlitePressureArgs(const [
      '--out=result.json',
      '--messages=50',
      '--duration=3',
      '--backup-interval=0',
      '--label=pool',
    ]);
    expect(config.messages, 50);
    expect(config.conversations, 8);
    expect(config.durationSeconds, 3);
    expect(config.writers, 4);
    expect(config.syncReaders, 4);
    expect(config.searchers, 1);
    expect(config.exportIntervalSeconds, 15);
    expect(config.backupIntervalSeconds, 0);
    expect(config.label, 'pool');
    expect(config.toJson().containsKey('out'), isFalse);

    expect(() => parseSqlitePressureArgs(const []), throwsArgumentError);
    expect(
      () => parseSqlitePressureArgs(const ['--out=x.json', '--writers=-1']),
      throwsArgumentError,
    );
    expect(
      () => parseSqlitePressureArgs(const ['--out=x.json', '--unknown=1']),
      throwsArgumentError,
    );
    expect(
      () => parseSqlitePressureArgs(const ['--out=x.json', '--label=a/b']),
      throwsArgumentError,
    );
  });
}
