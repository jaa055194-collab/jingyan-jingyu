import 'dart:convert';

import 'package:jingyu_core/jingyu_core.dart';

import '../../storage/cipher.dart';
import '../../storage/database.dart';

/// One exact proactive-settings snapshot used by history and revert.
final class ProactiveSettingsSnapshot {
  const ProactiveSettingsSnapshot({
    required this.revision,
    required this.localMinute,
    required this.offsetMinutes,
    required this.quietStartMinute,
    required this.quietEndMinute,
    required this.intervalMinutes,
    required this.dailyLimit,
    this.timeZoneId,
  });

  final int revision;
  final int localMinute;
  final int? offsetMinutes;
  final int quietStartMinute;
  final int quietEndMinute;
  final int intervalMinutes;
  final int dailyLimit;

  /// R3/T3: the shared IANA zone in force for this revision (informational;
  /// reverting a settings revision never silently rewinds the zone).
  final String? timeZoneId;

  Map<String, Object?> toJson() => <String, Object?>{
    'localMinute': localMinute,
    'offsetMinutes': offsetMinutes,
    'quietStartMinute': quietStartMinute,
    'quietEndMinute': quietEndMinute,
    'intervalMinutes': intervalMinutes,
    'dailyLimit': dailyLimit,
    if (timeZoneId != null) 'timeZoneId': timeZoneId,
  };

  static ProactiveSettingsSnapshot? fromJson(Object? raw) {
    if (raw is! Map<String, dynamic>) return null;
    final localMinute = raw['localMinute'];
    final offset = raw['offsetMinutes'];
    final quietStart = raw['quietStartMinute'];
    final quietEnd = raw['quietEndMinute'];
    final interval = raw['intervalMinutes'];
    final daily = raw['dailyLimit'];
    if (localMinute is! int ||
        (offset != null && offset is! int) ||
        quietStart is! int ||
        quietEnd is! int ||
        interval is! int ||
        daily is! int) {
      return null;
    }
    return ProactiveSettingsSnapshot(
      revision: raw['revision'] as int? ?? 0,
      localMinute: localMinute,
      offsetMinutes: offset as int?,
      quietStartMinute: quietStart,
      quietEndMinute: quietEnd,
      intervalMinutes: interval,
      dailyLimit: daily,
      timeZoneId: raw['timeZoneId'] as String?,
    );
  }
}

/// One auditable settings change.
final class ProactiveHistoryEntry {
  const ProactiveHistoryEntry({
    required this.revision,
    required this.actor,
    required this.changedAt,
    required this.reason,
    required this.before,
    required this.after,
  });

  final int revision;
  final String actor;
  final DateTime changedAt;
  final String reason;
  final ProactiveSettingsSnapshot before;
  final ProactiveSettingsSnapshot after;

  Map<String, Object?> toJson() => <String, Object?>{
    'revision': revision,
    'actor': actor,
    'changedAt': changedAt.toUtc().toIso8601String(),
    'reason': reason,
    'before': before.toJson(),
    'after': after.toJson(),
  };
}

/// Encrypted, append-only history of proactive-settings revisions.
///
/// Both owner edits and her autonomous adjustments are recorded here. Before
/// and after are settings values only; enabling still requires a fresh grant, so
/// a revert can never bypass consent.
final class ProactiveHistoryStore {
  ProactiveHistoryStore({
    required this.database,
    required this.cipher,
    required this.clock,
  });

  final Database database;
  final ColumnCipher cipher;
  final Clock clock;

  String _aad(String owner, String ai, int revision, String field) =>
      'proactive-history:$owner:$ai:$revision:$field';

  Future<void> recordInTx(
    Tx tx, {
    required String owner,
    required AiId ai,
    required int revision,
    required String actor,
    required String reason,
    required ProactiveSettingsSnapshot before,
    required ProactiveSettingsSnapshot after,
  }) async {
    await tx.execute(
      '''INSERT INTO owner_model_proactive_history
(id,owner_id,ai_profile_id,revision,actor,changed_at,encrypted_reason,encrypted_before,encrypted_after)
VALUES(?,?,?,?,?,?,?,?,?)''',
      [
        'ph_${owner}_${ai.value}_$revision',
        owner,
        ai.value,
        revision,
        actor,
        clock.now().toUtc().toIso8601String(),
        cipher.encrypt(reason, aad: _aad(owner, ai.value, revision, 'reason')),
        cipher.encrypt(
          jsonEncode(before.toJson()),
          aad: _aad(owner, ai.value, revision, 'before'),
        ),
        cipher.encrypt(
          jsonEncode(after.toJson()),
          aad: _aad(owner, ai.value, revision, 'after'),
        ),
      ],
    );
  }

  /// Newest-first bounded history.
  Future<Result<List<ProactiveHistoryEntry>>> history(
    String owner,
    AiId ai, {
    int limit = 50,
  }) async {
    if (limit < 1 || limit > 100) {
      return err(FailureCode.invalidArgument, 'Invalid history limit');
    }
    final rows = await database.query(
      '''SELECT * FROM owner_model_proactive_history
WHERE owner_id=? AND ai_profile_id=? ORDER BY revision DESC LIMIT ?''',
      [owner, ai.value, limit],
    );
    final result = <ProactiveHistoryEntry>[];
    for (final row in rows) {
      final entry = _entry(owner, ai, row);
      if (entry != null) result.add(entry);
    }
    return Ok(result);
  }

  Future<ProactiveHistoryEntry?> latest(String owner, AiId ai) async {
    final rows = await database.query(
      '''SELECT * FROM owner_model_proactive_history
WHERE owner_id=? AND ai_profile_id=? ORDER BY revision DESC LIMIT 1''',
      [owner, ai.value],
    );
    if (rows.isEmpty) return null;
    return _entry(owner, ai, rows.single);
  }

  Future<ProactiveHistoryEntry?> latestInTx(
    Tx tx,
    String owner,
    AiId ai,
  ) async {
    final rows = await tx.query(
      '''SELECT * FROM owner_model_proactive_history
WHERE owner_id=? AND ai_profile_id=? ORDER BY revision DESC LIMIT 1''',
      [owner, ai.value],
    );
    if (rows.isEmpty) return null;
    return _entry(owner, ai, rows.single);
  }

  Future<List<ProactiveHistoryEntry>> historyInTx(
    Tx tx,
    String owner,
    AiId ai, {
    int limit = 50,
  }) async {
    final rows = await tx.query(
      '''SELECT * FROM owner_model_proactive_history
WHERE owner_id=? AND ai_profile_id=? ORDER BY revision DESC LIMIT ?''',
      [owner, ai.value, limit],
    );
    final result = <ProactiveHistoryEntry>[];
    for (final row in rows) {
      final entry = _entry(owner, ai, row);
      if (entry != null) result.add(entry);
    }
    return result;
  }

  Future<ProactiveHistoryEntry?> byRevision(
    String owner,
    AiId ai,
    int revision,
  ) async {
    final rows = await database.query(
      '''SELECT * FROM owner_model_proactive_history
WHERE owner_id=? AND ai_profile_id=? AND revision=?''',
      [owner, ai.value, revision],
    );
    if (rows.isEmpty) return null;
    return _entry(owner, ai, rows.single);
  }

  Future<ProactiveHistoryEntry?> byRevisionInTx(
    Tx tx,
    String owner,
    AiId ai,
    int revision,
  ) async {
    final rows = await tx.query(
      '''SELECT * FROM owner_model_proactive_history
WHERE owner_id=? AND ai_profile_id=? AND revision=?''',
      [owner, ai.value, revision],
    );
    if (rows.isEmpty) return null;
    return _entry(owner, ai, rows.single);
  }

  ProactiveHistoryEntry? _entry(
    String owner,
    AiId ai,
    Map<String, Object?> row,
  ) {
    try {
      final revision = row['revision'] as int;
      final reason = cipher.decrypt(
        row['encrypted_reason'] as String,
        aad: _aad(owner, ai.value, revision, 'reason'),
      );
      final beforeRaw = cipher.decrypt(
        row['encrypted_before'] as String,
        aad: _aad(owner, ai.value, revision, 'before'),
      );
      final afterRaw = cipher.decrypt(
        row['encrypted_after'] as String,
        aad: _aad(owner, ai.value, revision, 'after'),
      );
      if (reason.isErr || beforeRaw.isErr || afterRaw.isErr) return null;
      final before = ProactiveSettingsSnapshot.fromJson(
        jsonDecode(beforeRaw.value),
      );
      final after = ProactiveSettingsSnapshot.fromJson(
        jsonDecode(afterRaw.value),
      );
      if (before == null || after == null) return null;
      return ProactiveHistoryEntry(
        revision: revision,
        actor: row['actor'] as String,
        changedAt: DateTime.parse(row['changed_at'] as String),
        reason: reason.value,
        before: before,
        after: after,
      );
    } catch (_) {
      return null;
    }
  }
}
