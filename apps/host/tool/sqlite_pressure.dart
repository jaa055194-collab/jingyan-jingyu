/// SQLite 单连接压力测试工具（合成数据，进程内运行，不起 HTTP 服务）。
///
/// 用法：`dart run tool/sqlite_pressure.dart --out=report.json`。
/// 指标说明见 tool/sqlite_pressure.md。结果 JSON 不含文件路径、主机名或 IP。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/accounts/accounts_migrations.dart';
import 'package:jingyu_host/src/lifecycle/chat_history_export_source.dart';
import 'package:jingyu_host/src/messages/messages_migrations.dart';
import 'package:jingyu_host/src/messages/search.dart';
import 'package:jingyu_host/src/messages/sqlite_message_store.dart';
import 'package:jingyu_host/src/models/admin_usage_reader.dart';
import 'package:jingyu_host/src/models/ai_identity.dart';
import 'package:jingyu_host/src/models/usage_migrations.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
import 'package:jingyu_host/src/storage/database_observer.dart';
import 'package:jingyu_host/src/storage/migrations.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:sqlite3/sqlite3.dart' as sqlite;

const String _usage = '''
SQLite pressure harness. Synthetic data only; no HTTP, no network.
dart run tool/sqlite_pressure.dart --out=report.json [options]
  --messages=N          seeded messages (default 10000)
  --conversations=C     conversations (default 8)
  --duration=S          mixed phase seconds (default 60)
  --writers=W           append workers (default 4)
  --sync-readers=R      sync page readers (default 4)
  --searchers=S         search workers (default 1)
  --export-interval=S   chat history export seconds, 0=off (default 15)
  --usage-interval=S    admin usage summary seconds, 0=off (default 15)
  --backup-interval=S   online backup seconds, 0=off (default 45)
  --pause-ms=MS         per-iteration pause for continuous workers (default 0)
                        (0 still yields via a timer so the isolate never
                        starves its own event loop)
  --out=path            JSON output file (required)
  --label=string        report label [A-Za-z0-9._-]{1,64} (default baseline)
''';

/// Fixed 64-char synthetic padding for message bodies.
const String _padding =
    '0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef';

/// Search needle present in every seeded body.
const String _searchTerm = 'perf message';

final RegExp _labelPattern = RegExp(r'^[A-Za-z0-9._-]{1,64}$');

/// Harness knobs. [out] is the only filesystem input and is never copied into
/// the report; everything else is a count, an interval or a plain label.
class SqlitePressureConfig {
  const SqlitePressureConfig({
    this.messages = 10000,
    this.conversations = 8,
    this.durationSeconds = 60,
    this.writers = 4,
    this.syncReaders = 4,
    this.searchers = 1,
    this.exportIntervalSeconds = 15,
    this.usageIntervalSeconds = 15,
    this.backupIntervalSeconds = 45,
    this.pauseMs = 0,
    required this.out,
    this.label = 'baseline',
  });

  final int messages;
  final int conversations;
  final int durationSeconds;
  final int writers;
  final int syncReaders;
  final int searchers;
  final int exportIntervalSeconds;
  final int usageIntervalSeconds;
  final int backupIntervalSeconds;

  /// Pause between continuous worker iterations. `0` still yields to the
  /// event loop through a zero-duration timer: the SQLite FFI calls are
  /// synchronous, so a pure `await`-chain would otherwise starve timers and
  /// freeze the whole isolate (deadline, test timeouts and logs included).
  final int pauseMs;

  final String out;
  final String label;

  void validate() {
    if (messages < 0 || conversations < 1 || durationSeconds < 1) {
      throw ArgumentError(
        'messages >= 0, conversations >= 1 and duration >= 1 are required',
      );
    }
    for (final value in [
      writers,
      syncReaders,
      searchers,
      exportIntervalSeconds,
      usageIntervalSeconds,
      backupIntervalSeconds,
      pauseMs,
    ]) {
      if (value < 0) {
        throw ArgumentError('Worker counts and intervals must be >= 0');
      }
    }
    if (out.isEmpty) throw ArgumentError('--out is required');
    if (!_labelPattern.hasMatch(label)) {
      throw ArgumentError('--label must match [A-Za-z0-9._-]{1,64}');
    }
  }

  /// Reported configuration: no output path, so no host layout can leak.
  Map<String, Object?> toJson() => {
    'messages': messages,
    'conversations': conversations,
    'durationSeconds': durationSeconds,
    'writers': writers,
    'syncReaders': syncReaders,
    'searchers': searchers,
    'exportIntervalSeconds': exportIntervalSeconds,
    'usageIntervalSeconds': usageIntervalSeconds,
    'backupIntervalSeconds': backupIntervalSeconds,
    'pauseMs': pauseMs,
  };
}

int _intOption(String? value, String name) {
  final parsed = value == null ? null : int.tryParse(value);
  if (parsed == null || parsed < 0) {
    throw ArgumentError('$name requires a non-negative integer');
  }
  return parsed;
}

/// Manual argument parsing: no extra dependencies.
SqlitePressureConfig parseSqlitePressureArgs(List<String> args) {
  final config = <String, int>{};
  String? out;
  var label = 'baseline';
  for (final arg in args) {
    final split = arg.indexOf('=');
    final name = split < 0 ? arg : arg.substring(0, split);
    final value = split < 0 ? null : arg.substring(split + 1);
    switch (name) {
      case '--messages':
        config['messages'] = _intOption(value, name);
      case '--conversations':
        config['conversations'] = _intOption(value, name);
      case '--duration':
        config['durationSeconds'] = _intOption(value, name);
      case '--writers':
        config['writers'] = _intOption(value, name);
      case '--sync-readers':
        config['syncReaders'] = _intOption(value, name);
      case '--searchers':
        config['searchers'] = _intOption(value, name);
      case '--export-interval':
        config['exportIntervalSeconds'] = _intOption(value, name);
      case '--usage-interval':
        config['usageIntervalSeconds'] = _intOption(value, name);
      case '--backup-interval':
        config['backupIntervalSeconds'] = _intOption(value, name);
      case '--pause-ms':
        config['pauseMs'] = _intOption(value, name);
      case '--out':
        if (value == null || value.isEmpty) {
          throw ArgumentError('--out requires a file path');
        }
        out = value;
      case '--label':
        if (value == null || value.isEmpty) {
          throw ArgumentError('--label requires a value');
        }
        label = value;
      default:
        throw ArgumentError('Unknown argument: $arg');
    }
  }
  if (out == null) throw ArgumentError('--out is required');
  final parsed = SqlitePressureConfig(
    messages: config['messages'] ?? 10000,
    conversations: config['conversations'] ?? 8,
    durationSeconds: config['durationSeconds'] ?? 60,
    writers: config['writers'] ?? 4,
    syncReaders: config['syncReaders'] ?? 4,
    searchers: config['searchers'] ?? 1,
    exportIntervalSeconds: config['exportIntervalSeconds'] ?? 15,
    usageIntervalSeconds: config['usageIntervalSeconds'] ?? 15,
    backupIntervalSeconds: config['backupIntervalSeconds'] ?? 45,
    pauseMs: config['pauseMs'] ?? 0,
    out: out,
    label: label,
  );
  parsed.validate();
  return parsed;
}

Future<void> main(List<String> args) async {
  if (args.contains('--help') || args.contains('-h')) {
    stdout.write(_usage);
    return;
  }
  final SqlitePressureConfig config;
  try {
    config = parseSqlitePressureArgs(args);
  } on ArgumentError catch (error) {
    stderr.writeln(error.message);
    stderr.write(_usage);
    exitCode = 64;
    return;
  }
  final report = await runSqlitePressure(config);
  stdout.write(sqlitePressureSummary(report));
  // Only the file name is printed: host directory layout stays out of logs.
  stdout.writeln('report: ${File(config.out).uri.pathSegments.last}');
}

/// Runs the whole harness in-process, writes the JSON report to
/// [SqlitePressureConfig.out] and returns the same map.
Future<Map<String, Object?>> runSqlitePressure(
  SqlitePressureConfig config,
) async {
  config.validate();
  final directory = await Directory.systemTemp.createTemp(
    'jingyu-sqlite-pressure-',
  );
  try {
    return await _PressureRun(config, directory.path).run();
  } finally {
    try {
      await directory.delete(recursive: true);
    } catch (_) {
      // Best effort: the report already lives outside this directory.
    }
  }
}

/// Nearest-rank percentile over ascending microseconds, in milliseconds.
double _percentileMs(List<int> sortedMicros, int percentile) {
  if (sortedMicros.isEmpty) return 0;
  final rank = (percentile * sortedMicros.length + 99) ~/ 100;
  final index = (rank < 1 ? 1 : rank) - 1;
  return sortedMicros[min(index, sortedMicros.length - 1)] / 1000;
}

double _maxMs(List<int> sortedMicros) =>
    sortedMicros.isEmpty ? 0 : sortedMicros.last / 1000;

bool _looksBusy(Object error) {
  if (error is sqlite.SqliteException) {
    // SQLITE_BUSY == 5; some builds only surface the lock message.
    return error.resultCode == 5 ||
        error.message.contains('database is locked');
  }
  return error.toString().contains('database is locked');
}

/// Per-workload attempt latencies (microseconds) plus error counters.
class _OpStats {
  final List<int> _micros = <int>[];
  int count = 0;
  int errors = 0;
  int busyErrors = 0;

  void record(Duration elapsed, Object? error) {
    _micros.add(elapsed.inMicroseconds);
    count++;
    if (error != null) {
      errors++;
      if (_looksBusy(error)) busyErrors++;
    }
  }

  Map<String, Object?> toJson() {
    final sorted = List<int>.of(_micros)..sort();
    return {
      'count': count,
      'errors': errors,
      'busyErrors': busyErrors,
      'p50Ms': _percentileMs(sorted, 50),
      'p95Ms': _percentileMs(sorted, 95),
      'p99Ms': _percentileMs(sorted, 99),
      'maxMs': _maxMs(sorted),
    };
  }
}

/// Observer samples for one public Database op kind.
class _KindStats {
  final List<int> _queueWait = <int>[];
  final List<int> _duration = <int>[];
  int count = 0;
  int busyCount = 0;

  void record(DatabaseOpEvent event) {
    count++;
    if (event.busy) busyCount++;
    _queueWait.add(event.queueWait.inMicroseconds);
    _duration.add(event.duration.inMicroseconds);
  }

  Map<String, Object?> toJson() {
    final queueWait = List<int>.of(_queueWait)..sort();
    final duration = List<int>.of(_duration)..sort();
    return {
      'count': count,
      'busyCount': busyCount,
      'queueWaitP50Ms': _percentileMs(queueWait, 50),
      'queueWaitP95Ms': _percentileMs(queueWait, 95),
      'queueWaitP99Ms': _percentileMs(queueWait, 99),
      'queueWaitMaxMs': _maxMs(queueWait),
      'durationP95Ms': _percentileMs(duration, 95),
      'durationMaxMs': _maxMs(duration),
    };
  }
}

class _PressureRun {
  _PressureRun(this.config, String directory)
    : dbPath = '$directory/pressure.sqlite',
      backupPath = '$directory/pressure-backup.sqlite';

  final SqlitePressureConfig config;
  final String dbPath;
  final String backupPath;
  final conversationIds = <String>[];
  final stats = <String, _OpStats>{
    'append': _OpStats(),
    'sync': _OpStats(),
    'search': _OpStats(),
    'export': _OpStats(),
    'usage': _OpStats(),
    'backup': _OpStats(),
  };
  final databaseStats = <String, _KindStats>{
    'query': _KindStats(),
    'execute': _KindStats(),
    'transaction': _KindStats(),
  };

  late final SqliteDatabase db;
  late final SqliteMessageStore store;
  late final AdminUsageReader usageReader;
  late final ChatHistoryExportSource exportSource;

  var _stopped = false;
  final _timers = <Timer>{};
  final _sleeps = <Completer<void>>{};
  var _appendCounter = 0;
  var _seedElapsedMs = 0;
  var _sqliteVersion = '';
  var _mixedSeconds = 0.0;
  var _rssStart = 0;
  var _rssMax = 0;
  var _rssEnd = 0;

  /// Synthetic admin fixture credentials (not real secrets): the reader
  /// requires a 22-char bearer and stores only its SHA-256 digest.
  static const _bearer = 'perf-admin-token-00001';
  static const _adminAccount = 'perf-admin';
  static const _adminDevice = 'perf-device';
  static const _ownerAccount = 'perf-owner';

  Future<Map<String, Object?>> run() async {
    for (var i = 0; i < config.conversations; i++) {
      conversationIds.add('perf-conv-$i');
    }
    final cipher = AesGcmColumnCipher(List<int>.filled(32, 7));
    try {
      db = await SqliteDatabase.open(
        dbPath,
        migrations: [
          ...allMigrations,
          ...accountsMigrations,
          ...messagesMigrations,
          aiIdentityMigration,
          ...usageMigrations,
        ],
        observer: _observe,
      );
      store = SqliteMessageStore(database: db, cipher: cipher);
      usageReader = AdminUsageReader(database: db, clock: const SystemClock());
      exportSource = ChatHistoryExportSource(
        listConversationIds: (owner) async => List.of(conversationIds),
        firstVisibleSeq: (owner, id) async => 1,
        readVisibilitySnapshot: (owner, ids) async => {
          for (final id in ids) id: 1,
        },
        headSeq: store.headSeq,
        readPage: ({required conversationId, required afterSeq, limit = 200}) =>
            store.since(
              conversationId: conversationId,
              afterSeq: afterSeq,
              limit: limit,
            ),
      );
      final Map<String, Object?> report;
      try {
        _sqliteVersion =
            (await db.query('SELECT sqlite_version()')).single.values.single
                as String;
        await _seedUsageFixture();
        await _seedMessages();
        await _mixed();
        report = _report();
      } finally {
        await db.close();
      }
      final outFile = File(config.out);
      await outFile.parent.create(recursive: true);
      await outFile.writeAsString(
        '${const JsonEncoder.withIndent('  ').convert(report)}\n',
      );
      return report;
    } finally {
      cipher.dispose();
    }
  }

  /// Synchronous, allocation-only observer: no I/O, never throws.
  void _observe(DatabaseOpEvent event) {
    databaseStats[event.op]?.record(event);
  }

  Future<void> _seedMessages() async {
    final watch = Stopwatch()..start();
    for (var i = 0; i < config.messages; i++) {
      final result = await store.append(
        conversationId: conversationIds[i % conversationIds.length],
        senderId: 'perf-sender-${i % 4}',
        clientMsgId: 'seed-$i',
        kind: MessageKind.text,
        body: {'text': 'perf message $i $_padding'},
      );
      if (result.isErr) {
        throw StateError('Seed append $i failed: ${result.failureOrNull}');
      }
    }
    _seedElapsedMs = watch.elapsedMilliseconds;
    final perSecond = _seedElapsedMs == 0
        ? 0
        : (config.messages * 1000 / _seedElapsedMs).round();
    stdout.writeln(
      'seed: ${config.messages} messages in ${_seedElapsedMs}ms '
      '($perSecond msg/s)',
    );
  }

  /// Minimal account/device/ledger fixture so AdminUsageReader.summary runs
  /// its real BEGIN IMMEDIATE transaction and materializes the whole ledger.
  Future<void> _seedUsageFixture() async {
    final expires = DateTime.now()
        .toUtc()
        .add(const Duration(days: 1))
        .millisecondsSinceEpoch;
    final digest = sha256.convert(utf8.encode(_bearer)).toString();
    final ledgerRows = min(2000, max(8, config.messages ~/ 20));
    await db.transaction((tx) async {
      for (final account in [
        (_adminAccount, 'human', 1),
        (_ownerAccount, 'human', 0),
        ('perf-ai', 'ai', 0),
      ]) {
        await tx.execute(
          'INSERT INTO account(id,display_name,kind,is_admin,disabled,'
          'password_hash,failed_passwords,locked_until) '
          'VALUES(?,?,?,?,?,?,?,?)',
          [
            account.$1,
            'Perf ${account.$1}',
            account.$2,
            account.$3,
            0,
            account.$2 == 'human' ? 'synthetic-fixture-hash' : null,
            0,
            0,
          ],
        );
      }
      await tx.execute(
        'INSERT INTO device(id,account_id,device_name,access_hash,'
        'access_expires,last_used_at) VALUES(?,?,?,?,?,?)',
        [_adminDevice, _adminAccount, 'perf', digest, expires, 0],
      );
      await tx.execute(
        'INSERT INTO refresh_token(device_id,token_hash,expires_at) '
        'VALUES(?,?,?)',
        [_adminDevice, 'synthetic-refresh-hash', expires],
      );
      await tx.execute('INSERT INTO ai_profile(id,account_id) VALUES(?,?)', [
        'perf-ai-profile',
        'perf-ai',
      ]);
      for (var i = 0; i < ledgerRows; i++) {
        await tx.execute(
          'INSERT INTO usage_ledger(owner_id,ai_id,request_id,budget_day,'
          'offset_minutes,layer,capability,input_tokens,output_tokens,'
          'total_tokens,source_usage_unknown) VALUES(?,?,?,?,?,?,?,?,?,?,?)',
          [
            _ownerAccount,
            'perf-ai-profile',
            'perf-usage-$i',
            '2026-01-01',
            0,
            'b2DeepChat',
            'chat',
            '3',
            '2',
            '5',
            0,
          ],
        );
      }
    });
  }

  Future<void> _mixed() async {
    final workers = <Future<void>>[];
    for (var w = 0; w < config.writers; w++) {
      workers.add(_writer(w));
    }
    for (var r = 0; r < config.syncReaders; r++) {
      workers.add(_syncReader(r));
    }
    for (var s = 0; s < config.searchers; s++) {
      workers.add(_searcher());
    }
    _addPeriodic('export', config.exportIntervalSeconds, _exportOnce);
    _addPeriodic('usage', config.usageIntervalSeconds, _usageOnce);
    _addPeriodic('backup', config.backupIntervalSeconds, _backupOnce);
    for (final worker in _periodicWorkers) {
      workers.add(worker);
    }

    _rssStart = ProcessInfo.currentRss;
    _rssMax = _rssStart;
    final sampler = Timer.periodic(const Duration(seconds: 1), (_) {
      final rss = ProcessInfo.currentRss;
      if (rss > _rssMax) _rssMax = rss;
    });
    final watch = Stopwatch()..start();
    await Future<void>.delayed(Duration(seconds: config.durationSeconds));
    _requestStop();
    await Future.wait(workers);
    sampler.cancel();
    _mixedSeconds = watch.elapsedMicroseconds / 1000000;
    _rssEnd = ProcessInfo.currentRss;
    if (_rssEnd > _rssMax) _rssMax = _rssEnd;
  }

  final _periodicWorkers = <Future<void>>[];

  void _addPeriodic(
    String name,
    int intervalSeconds,
    Future<Object?> Function() op,
  ) {
    if (intervalSeconds <= 0) return;
    _periodicWorkers.add(_periodic(name, intervalSeconds, op));
  }

  /// First run happens immediately so short runs still cover the workload,
  /// then the task repeats every [intervalSeconds] until the deadline.
  Future<void> _periodic(
    String name,
    int intervalSeconds,
    Future<Object?> Function() op,
  ) async {
    while (!_stopped) {
      await _measure(stats[name]!, op);
      if (_stopped) break;
      await _delay(Duration(seconds: intervalSeconds));
    }
  }

  Future<void> _writer(int worker) async {
    while (!_stopped) {
      await _measure(stats['append']!, () => _appendOnce(worker));
      // Every iteration must cross a real timer (macrotask) boundary; the
      // synchronous FFI calls make the await chain pure microtasks, which
      // would starve the deadline, timers and all other isolates' events.
      if (!_stopped) await _delay(Duration(milliseconds: config.pauseMs));
    }
  }

  Future<Object?> _appendOnce(int worker) async {
    final i = _appendCounter++;
    final result = await store.append(
      conversationId: conversationIds[i % conversationIds.length],
      senderId: 'perf-sender-${worker % 4}',
      clientMsgId: 'mix-$worker-$i',
      kind: MessageKind.text,
      body: {'text': 'perf message mix $i $_padding'},
    );
    return result.failureOrNull;
  }

  Future<void> _syncReader(int worker) async {
    final random = Random(worker);
    final positions = <String, int>{};
    while (!_stopped) {
      final conversation =
          conversationIds[random.nextInt(conversationIds.length)];
      final afterSeq = positions[conversation] ?? 0;
      await _measure(stats['sync']!, () async {
        final result = await store.since(
          conversationId: conversation,
          afterSeq: afterSeq,
        );
        final page = result.valueOrNull;
        if (page == null) return result.failureOrNull;
        // Sliding window: advance while more pages exist, then restart.
        positions[conversation] = page.hasMore && page.messages.isNotEmpty
            ? page.messages.last.seq
            : 0;
        return null;
      });
      if (!_stopped) await _delay(Duration(milliseconds: config.pauseMs));
    }
  }

  Future<void> _searcher() async {
    final service = MessageSearchService(database: db, store: store);
    while (!_stopped) {
      await _measure(stats['search']!, () async {
        final result = await service.search(
          accountId: _ownerAccount,
          query: _searchTerm,
          canRead: (account, conversation) async => true,
          firstVisibleSeq: (account, conversation) async => 1,
        );
        return result.failureOrNull;
      });
      if (!_stopped) await _delay(Duration(milliseconds: config.pauseMs));
    }
  }

  Future<Object?> _exportOnce() async {
    await exportSource.conversations(_ownerAccount);
    return null;
  }

  Future<Object?> _usageOnce() async {
    final result = await usageReader.summary(
      bearer: _bearer,
      accountId: _adminAccount,
      deviceId: _adminDevice,
    );
    return result.failureOrNull;
  }

  /// Deliberate contention: a second read-only connection backs up the live
  /// WAL database into a throwaway target, exactly like the online export.
  Future<Object?> _backupOnce() async {
    sqlite.Database? source;
    sqlite.Database? target;
    try {
      source = sqlite.sqlite3.open(dbPath, mode: sqlite.OpenMode.readOnly);
      target = sqlite.sqlite3.open(backupPath);
      await source.backup(target, nPage: -1).drain<void>();
      return null;
    } on sqlite.SqliteException catch (error) {
      return error;
    } finally {
      target?.dispose();
      source?.dispose();
    }
  }

  Future<void> _measure(_OpStats stats, Future<Object?> Function() op) async {
    final watch = Stopwatch()..start();
    Object? error;
    try {
      error = await op();
    } catch (caught) {
      error = caught;
    }
    stats.record(watch.elapsed, error);
  }

  /// Interruptible sleep: [_requestStop] cancels the timer so workers exit at
  /// the deadline instead of after the remaining interval.
  Future<void> _delay(Duration duration) {
    final completer = Completer<void>();
    late final Timer timer;
    timer = Timer(duration, () {
      _timers.remove(timer);
      _sleeps.remove(completer);
      if (!completer.isCompleted) completer.complete();
    });
    _timers.add(timer);
    _sleeps.add(completer);
    return completer.future;
  }

  void _requestStop() {
    _stopped = true;
    for (final timer in _timers) {
      timer.cancel();
    }
    _timers.clear();
    for (final completer in _sleeps) {
      if (!completer.isCompleted) completer.complete();
    }
    _sleeps.clear();
  }

  Map<String, Object?> _report() => {
    'schema': 1,
    'label': config.label,
    'config': config.toJson(),
    'seededMessages': config.messages,
    'seed': {
      'elapsedMs': _seedElapsedMs,
      'messagesPerSecond': _seedElapsedMs == 0
          ? 0
          : (config.messages * 1000 / _seedElapsedMs).round(),
    },
    'durationSeconds': _mixedSeconds,
    'sqliteVersion': _sqliteVersion,
    'workloads': {
      for (final entry in stats.entries) entry.key: entry.value.toJson(),
    },
    'database': {
      for (final entry in databaseStats.entries)
        entry.key: entry.value.toJson(),
    },
    'rssBytes': {'start': _rssStart, 'max': _rssMax, 'end': _rssEnd},
  };
}

/// Compact human summary for stdout. Counts and durations only: no paths,
/// host names, addresses or message contents.
String sqlitePressureSummary(Map<String, Object?> report) {
  final buffer = StringBuffer()
    ..writeln(
      'sqlite-pressure label=${report['label']} '
      'seeded=${report['seededMessages']} '
      'mixed=${report['durationSeconds']}s '
      'sqlite=${report['sqliteVersion']}',
    );
  final workloads = report['workloads'] as Map<String, Object?>;
  for (final entry in workloads.entries) {
    final stats = entry.value as Map<String, Object?>;
    buffer.writeln(
      '${entry.key.padRight(7)} count=${stats['count']} '
      'errors=${stats['errors']} busy=${stats['busyErrors']} '
      'p95=${stats['p95Ms']}ms p99=${stats['p99Ms']}ms '
      'max=${stats['maxMs']}ms',
    );
  }
  final database = report['database'] as Map<String, Object?>;
  for (final entry in database.entries) {
    final stats = entry.value as Map<String, Object?>;
    buffer.writeln(
      'db.${entry.key.padRight(11)} count=${stats['count']} '
      'busy=${stats['busyCount']} '
      'queueP95=${stats['queueWaitP95Ms']}ms '
      'queueMax=${stats['queueWaitMaxMs']}ms '
      'runP95=${stats['durationP95Ms']}ms',
    );
  }
  final rss = report['rssBytes'] as Map<String, Object?>;
  String mib(Object? bytes) =>
      ((bytes as int) / (1024 * 1024)).toStringAsFixed(1);
  buffer.write(
    'rssMiB start=${mib(rss['start'])} max=${mib(rss['max'])} '
    'end=${mib(rss['end'])}\n',
  );
  return buffer.toString();
}
