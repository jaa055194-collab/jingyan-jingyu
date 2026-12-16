import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:jingyu_core/jingyu_core.dart';

import 'database.dart';

/// Lifecycle of one registered append-only storage upgrade.
enum UpgradeStatus {
  pending,
  running,
  backfilled,
  verified,
  rolledBack,
  failed,
}

/// Evidence compared before readers are switched to the new version. A
/// cutover is refused unless every required comparison passed.
final class BackfillEvidence {
  const BackfillEvidence({
    required this.effectiveRows,
    required this.observedRows,
    required this.orphanCount,
    required this.referencesOk,
    required this.queryPlan,
    required this.sampleDigest,
  });

  /// Rows counted from the effective (new) representation.
  final int effectiveRows;

  /// Rows counted from the source representation or the authoritative count.
  final int observedRows;

  /// Missing targets, dangling references, or duplicate backfill effects.
  final int orphanCount;

  /// Reference and uniqueness checks other than [orphanCount].
  final bool referencesOk;

  /// `EXPLAIN QUERY PLAN` output for the key read/index used after cutover.
  final List<String> queryPlan;

  /// Digest over a deterministic sample of the effective rows.
  final String sampleDigest;

  bool get passed =>
      effectiveRows == observedRows &&
      orphanCount == 0 &&
      referencesOk &&
      queryPlan.isNotEmpty &&
      sampleDigest.isNotEmpty;

  Map<String, Object?> toJson() => {
    'effectiveRows': effectiveRows,
    'observedRows': observedRows,
    'orphanCount': orphanCount,
    'referencesOk': referencesOk,
    'queryPlan': queryPlan,
    'sampleDigest': sampleDigest,
    'passed': passed,
  };

  /// Stable digest retained with the verification record.
  String get evidenceDigest =>
      sha256.convert(utf8.encode(jsonEncode(toJson()))).toString();

  static BackfillEvidence? fromJson(Object? raw) {
    if (raw is! String || raw.isEmpty) return null;
    final map = (jsonDecode(raw) as Map).cast<String, Object?>();
    return BackfillEvidence(
      effectiveRows: map['effectiveRows']! as int,
      observedRows: map['observedRows']! as int,
      orphanCount: map['orphanCount']! as int,
      referencesOk: map['referencesOk']! as bool,
      queryPlan: (map['queryPlan']! as List).cast<String>(),
      sampleDigest: map['sampleDigest']! as String,
    );
  }
}

/// A bounded slice of source rows, applied inside the same transaction that
/// advances the cursor and progress counters.
typedef BackfillApply =
    Future<void> Function(Tx tx, List<Map<String, Object?>> rows);

/// Compares source and effective data before readers are switched.
typedef BackfillVerify =
    Future<BackfillEvidence> Function(Tx tx, UpgradeState state);

/// Registration of one domain-owned append-only upgrade. [sourceTable] and
/// [keyColumn] are SQL identifiers validated by the upgrader; [apply] receives
/// rows in ascending primary-key order.
final class UpgradeDefinition {
  const UpgradeDefinition({
    required this.name,
    required this.sourceTable,
    required this.keyColumn,
    required this.fromVersion,
    required this.toVersion,
    required this.batchSize,
    required this.apply,
    required this.verify,
  });

  final String name;
  final String sourceTable;
  final String keyColumn;
  final int fromVersion;
  final int toVersion;
  final int batchSize;
  final BackfillApply apply;
  final BackfillVerify verify;
}

/// Persisted state of one upgrade. [readVersion] and [writeVersion] are the
/// compatibility versions for readers and new writers of this domain; the
/// previous reader version is retained so rollback can restore it.
final class UpgradeState {
  const UpgradeState({
    required this.name,
    required this.readVersion,
    required this.writeVersion,
    required this.previousReadVersion,
    required this.cursor,
    required this.status,
    required this.processed,
    required this.batchCount,
    required this.errorCount,
    required this.writerEnabled,
    required this.lastErrorCode,
    required this.evidence,
    required this.verificationDigest,
    required this.updatedAt,
  });

  final String name;
  final int readVersion;
  final int writeVersion;
  final int previousReadVersion;
  final String? cursor;
  final UpgradeStatus status;
  final int processed;
  final int batchCount;
  final int errorCount;

  /// New writers must stay off while false. Cutover turns them on; rollback
  /// turns them off again before it lowers [readVersion].
  final bool writerEnabled;
  final String? lastErrorCode;
  final BackfillEvidence? evidence;
  final String? verificationDigest;
  final DateTime updatedAt;

  bool get complete =>
      status == UpgradeStatus.verified && readVersion == writeVersion;
}

/// One append-only audit record of an upgrade transition.
final class UpgradeEvent {
  const UpgradeEvent({
    required this.id,
    required this.name,
    required this.event,
    required this.fromVersion,
    required this.toVersion,
    required this.detail,
    required this.at,
  });

  final int id;
  final String name;
  final String event;
  final int? fromVersion;
  final int? toVersion;
  final Map<String, Object?> detail;
  final DateTime at;
}

/// Safe, expected refusal from the upgrade state machine or definition validation.
final class UpgradeException implements Exception {
  const UpgradeException(this.code, [this.message = '']);
  final String code;
  final String message;

  @override
  String toString() =>
      'UpgradeException($code${message.isEmpty ? '' : ': $message'})';
}

/// A backfill batch failed and was rolled back; the error was counted and the
/// caller can retry from the last committed cursor.
final class UpgradeBatchException implements Exception {
  const UpgradeBatchException(this.name, this.cause);
  final String name;
  final Object cause;

  @override
  String toString() => 'UpgradeBatchException($name: $cause)';
}

/// Coordinates append-only domain upgrades over SQLite.
///
/// Each batch runs in one `BEGIN IMMEDIATE` transaction that contains the row
/// updates, cursor advance, processed and batch counters. A crash therefore
/// leaves either the whole batch and its cursor, or neither. A thrown batch is
/// rolled back, counted in a separate transaction, and retried from the same
/// cursor; callbacks must be idempotent so unique constraints absorb replays.
final class StorageUpgrader {
  StorageUpgrader(this.database, {Clock clock = const SystemClock()})
    : _clock = clock;

  final Database database;
  final Clock _clock;

  static final RegExp _identifier = RegExp(r'^[A-Za-z_][A-Za-z0-9_]*$');

  String _now() => _clock.now().toUtc().toIso8601String();

  void _validate(UpgradeDefinition definition) {
    if (definition.name.trim().isEmpty || definition.name.length > 128) {
      throw const UpgradeException('invalid_definition', 'name');
    }
    if (!_identifier.hasMatch(definition.sourceTable) ||
        !_identifier.hasMatch(definition.keyColumn)) {
      throw const UpgradeException('invalid_definition', 'identifier');
    }
    if (definition.fromVersion < 1 ||
        definition.toVersion <= definition.fromVersion) {
      throw const UpgradeException('invalid_definition', 'versions');
    }
    if (definition.batchSize < 1 || definition.batchSize > 1000) {
      throw const UpgradeException('invalid_definition', 'batchSize');
    }
  }

  /// Inserts the upgrade registration once. Re-registering the same definition
  /// is idempotent; changing its versions is refused.
  Future<UpgradeState> register(UpgradeDefinition definition) async {
    _validate(definition);
    final now = _now();
    await database.transaction((tx) async {
      final existing = await tx.query(
        'SELECT * FROM storage_upgrades WHERE name = ?',
        [definition.name],
      );
      if (existing.isEmpty) {
        await tx.execute(
          'INSERT INTO storage_upgrades(name, read_version, write_version, '
          'previous_read_version, cursor, status, processed, batch_count, '
          'error_count, writer_enabled, updated_at) '
          "VALUES (?, ?, ?, ?, NULL, 'pending', 0, 0, 0, 0, ?)",
          [
            definition.name,
            definition.fromVersion,
            definition.toVersion,
            definition.fromVersion,
            now,
          ],
        );
        await _appendEvent(
          tx,
          definition.name,
          'registered',
          definition.fromVersion,
          definition.toVersion,
          {'batchSize': definition.batchSize},
          now,
        );
        return;
      }
      final row = existing.single;
      if (row['previous_read_version'] != definition.fromVersion ||
          row['write_version'] != definition.toVersion) {
        throw const UpgradeException(
          'definition_mismatch',
          'registered versions differ',
        );
      }
    });
    return state(definition.name);
  }

  Future<UpgradeState> state(String name) async {
    final rows = await database.query(
      'SELECT * FROM storage_upgrades WHERE name = ?',
      [name],
    );
    if (rows.isEmpty) {
      throw UpgradeException('not_registered', name);
    }
    return _stateFromRow(rows.single);
  }

  /// Runs up to [maxBatches] batches (all remaining batches when null).
  Future<UpgradeState> run(
    UpgradeDefinition definition, {
    int? maxBatches,
  }) async {
    if (maxBatches != null && maxBatches < 1) {
      throw const UpgradeException('invalid_definition', 'maxBatches');
    }
    await register(definition);
    var current = await state(definition.name);
    if (current.status == UpgradeStatus.backfilled ||
        current.status == UpgradeStatus.verified) {
      return current;
    }
    if (current.status == UpgradeStatus.rolledBack) {
      throw const UpgradeException('invalid_state', 'rolled back');
    }
    if (current.status == UpgradeStatus.failed &&
        current.lastErrorCode == 'verification_failed') {
      return current;
    }

    var batches = 0;
    while (maxBatches == null || batches < maxBatches) {
      final now = _now();
      try {
        final done = await database.transaction((tx) async {
          final rows = await tx.query(
            'SELECT cursor FROM storage_upgrades WHERE name = ?',
            [definition.name],
          );
          final cursor = rows.single['cursor'] as String?;
          final batch = await _nextBatch(tx, definition, cursor);
          if (batch.isEmpty) {
            await tx.execute(
              'UPDATE storage_upgrades SET status = ?, last_error_code = NULL, '
              'updated_at = ? WHERE name = ?',
              ['backfilled', now, definition.name],
            );
            return true;
          }
          await definition.apply(tx, batch);
          final key = batch.last[definition.keyColumn];
          if (key is! int && key is! String) {
            throw StateError(
              'Backfill key ${definition.keyColumn} must be int or String',
            );
          }
          final completion = batch.length < definition.batchSize;
          await tx.execute(
            'UPDATE storage_upgrades SET cursor = ?, processed = processed + ?, '
            'batch_count = batch_count + 1, status = ?, last_error_code = NULL, '
            'updated_at = ? WHERE name = ?',
            [
              key.toString(),
              batch.length,
              completion ? 'backfilled' : 'running',
              now,
              definition.name,
            ],
          );
          return completion;
        });
        batches++;
        if (done) break;
      } catch (error) {
        final code = _errorCode(error);
        await _recordFailure(
          definition.name,
          code,
          now,
          detail: {'phase': 'backfill'},
        );
        throw UpgradeBatchException(definition.name, error);
      }
    }
    current = await state(definition.name);
    return current;
  }

  /// Compares effective/source rows, references, query plans and a sample
  /// digest. Only a passing verification allows [cutover].
  Future<UpgradeState> verify(UpgradeDefinition definition) async {
    await register(definition);
    var current = await state(definition.name);
    if (current.status == UpgradeStatus.verified) return current;
    final verificationRetry =
        current.status == UpgradeStatus.failed &&
        current.lastErrorCode == 'verification_failed';
    if (current.status != UpgradeStatus.backfilled && !verificationRetry) {
      throw const UpgradeException('invalid_state', 'not backfilled');
    }
    final now = _now();
    try {
      final evidence = await database.transaction(
        (tx) => definition.verify(tx, current),
      );
      final passed = evidence.passed;
      final digest = evidence.evidenceDigest;
      final encoded = jsonEncode(evidence.toJson());
      await database.transaction((tx) async {
        if (passed) {
          await tx.execute(
            'UPDATE storage_upgrades SET status = ?, last_error_code = NULL, '
            'evidence_json = ?, verification_digest = ?, updated_at = ? '
            'WHERE name = ?',
            ['verified', encoded, digest, now, definition.name],
          );
          await _appendEvent(
            tx,
            definition.name,
            'verified',
            current.readVersion,
            current.writeVersion,
            {'evidenceDigest': digest, 'evidence': evidence.toJson()},
            now,
          );
        } else {
          await tx.execute(
            'UPDATE storage_upgrades SET status = ?, last_error_code = ?, '
            'error_count = error_count + 1, evidence_json = ?, '
            'verification_digest = ?, updated_at = ? WHERE name = ?',
            [
              'failed',
              'verification_failed',
              encoded,
              digest,
              now,
              definition.name,
            ],
          );
          await _appendEvent(
            tx,
            definition.name,
            'failed',
            current.readVersion,
            current.writeVersion,
            {
              'phase': 'verification',
              'evidenceDigest': digest,
              'evidence': evidence.toJson(),
            },
            now,
          );
        }
      });
    } catch (error) {
      final code = _errorCode(error);
      await _recordFailure(
        definition.name,
        code,
        now,
        detail: {'phase': 'verification'},
      );
      throw UpgradeBatchException(definition.name, error);
    }
    current = await state(definition.name);
    return current;
  }

  /// Switches readers to [UpgradeState.writeVersion] and enables new writers.
  /// Requires a passing verification. Repeating after success is a no-op.
  Future<UpgradeState> cutover(String name) async {
    final now = _now();
    await database.transaction((tx) async {
      final rows = await tx.query(
        'SELECT * FROM storage_upgrades WHERE name = ?',
        [name],
      );
      if (rows.isEmpty) throw UpgradeException('not_registered', name);
      final current = _stateFromRow(rows.single);
      if (current.status == UpgradeStatus.rolledBack ||
          current.status != UpgradeStatus.verified) {
        throw const UpgradeException(
          'invalid_state',
          'cutover requires verified',
        );
      }
      if (current.readVersion == current.writeVersion &&
          current.writerEnabled) {
        return;
      }
      await tx.execute(
        'UPDATE storage_upgrades SET read_version = write_version, '
        'writer_enabled = 1, updated_at = ? WHERE name = ?',
        [now, name],
      );
      await _appendEvent(
        tx,
        name,
        'cutover',
        current.readVersion,
        current.writeVersion,
        {'writerEnabled': true},
        now,
      );
    });
    return state(name);
  }

  /// Stops new writers, restores the retained previous reader version, and
  /// leaves all business data (including revocations, deletions and delivered
  /// receipts), the built read model and its cursor intact for reconciliation.
  Future<UpgradeState> rollback(String name) async {
    final now = _now();
    await database.transaction((tx) async {
      final rows = await tx.query(
        'SELECT * FROM storage_upgrades WHERE name = ?',
        [name],
      );
      if (rows.isEmpty) throw UpgradeException('not_registered', name);
      final current = _stateFromRow(rows.single);
      if (current.status == UpgradeStatus.rolledBack) return;
      if (current.status != UpgradeStatus.verified ||
          current.readVersion != current.writeVersion ||
          !current.writerEnabled) {
        throw const UpgradeException(
          'invalid_state',
          'rollback requires an active cutover',
        );
      }
      await tx.execute(
        'UPDATE storage_upgrades SET read_version = previous_read_version, '
        "writer_enabled = 0, status = 'rolled_back', updated_at = ? "
        'WHERE name = ?',
        [now, name],
      );
      await _appendEvent(
        tx,
        name,
        'rollback',
        current.readVersion,
        current.previousReadVersion,
        {'writerEnabled': false},
        now,
      );
    });
    return state(name);
  }

  Future<List<UpgradeEvent>> events(String name) async {
    final rows = await database.query(
      'SELECT * FROM storage_upgrade_events WHERE name = ? ORDER BY id',
      [name],
    );
    return [
      for (final row in rows)
        UpgradeEvent(
          id: row['id']! as int,
          name: row['name']! as String,
          event: row['event']! as String,
          fromVersion: row['from_version'] as int?,
          toVersion: row['to_version'] as int?,
          detail: (jsonDecode(row['detail_json']! as String) as Map)
              .cast<String, Object?>(),
          at: DateTime.parse(row['at']! as String),
        ),
    ];
  }

  Future<List<Map<String, Object?>>> _nextBatch(
    Tx tx,
    UpgradeDefinition definition,
    String? cursor,
  ) {
    final table = '"${definition.sourceTable}"';
    final key = '"${definition.keyColumn}"';
    if (cursor == null) {
      return tx.query('SELECT * FROM $table ORDER BY $key LIMIT ?', [
        definition.batchSize,
      ]);
    }
    return tx.query(
      'SELECT * FROM $table WHERE $key > ? ORDER BY $key LIMIT ?',
      [cursor, definition.batchSize],
    );
  }

  Future<void> _recordFailure(
    String name,
    String code,
    String at, {
    required Map<String, Object?> detail,
  }) async {
    await database.transaction((tx) async {
      await tx.execute(
        'UPDATE storage_upgrades SET status = ?, error_count = error_count + 1, '
        'last_error_code = ?, updated_at = ? WHERE name = ?',
        ['failed', code, at, name],
      );
      await _appendEvent(tx, name, 'failed', null, null, {
        ...detail,
        'errorCode': code,
      }, at);
    });
  }

  Future<void> _appendEvent(
    Tx tx,
    String name,
    String event,
    int? fromVersion,
    int? toVersion,
    Map<String, Object?> detail,
    String at,
  ) => tx.execute(
    'INSERT INTO storage_upgrade_events(name, event, from_version, to_version, '
    'detail_json, at) VALUES (?, ?, ?, ?, ?, ?)',
    [name, event, fromVersion, toVersion, jsonEncode(detail), at],
  );

  static UpgradeStatus _statusFromDb(String value) => switch (value) {
    'rolled_back' => UpgradeStatus.rolledBack,
    _ => UpgradeStatus.values.byName(value),
  };

  static String _errorCode(Object error) {
    final raw = error is UpgradeException
        ? error.code
        : error.runtimeType.toString();
    return raw.length <= 64 ? raw : raw.substring(0, 64);
  }

  static UpgradeState _stateFromRow(Map<String, Object?> row) => UpgradeState(
    name: row['name']! as String,
    readVersion: row['read_version']! as int,
    writeVersion: row['write_version']! as int,
    previousReadVersion: row['previous_read_version']! as int,
    cursor: row['cursor'] as String?,
    status: _statusFromDb(row['status']! as String),
    processed: row['processed']! as int,
    batchCount: row['batch_count']! as int,
    errorCount: row['error_count']! as int,
    writerEnabled: (row['writer_enabled']! as int) == 1,
    lastErrorCode: row['last_error_code'] as String?,
    evidence: BackfillEvidence.fromJson(row['evidence_json']),
    verificationDigest: row['verification_digest'] as String?,
    updatedAt: DateTime.parse(row['updated_at']! as String),
  );
}
