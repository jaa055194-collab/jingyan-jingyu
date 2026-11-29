/// CR-06 共同目标（每日习惯打卡）服务端权威。
///
/// 权限主体只有当前人类 `owner_account_id`：目标主体（subject）只能是他本人，
/// 或经 `ai_operator` 归属他且未停用的 AI 账号；任何跨 owner 的读写都按不存在
/// 回答（404），不泄漏目标是否存在。`check_day` 只由服务端 clock +
/// 目标创建时显式提交的 `utc_offset_minutes` 计算，客户端不能传日期。
///
/// 标题/备注与打卡备注是正文类字段，用 [ColumnCipher]（AES-GCM，AAD 绑定
/// owner + id）加密后落库；审计只写 action / target id，不含正文。
library;

import 'dart:convert';
import 'dart:math';

import 'package:jingyu_core/jingyu_core.dart';

import '../../audit/audit_log.dart';
import '../../storage/cipher.dart';
import '../../storage/database.dart';

/// 目标与打卡的持久化服务。
final class GoalService {
  GoalService({
    required Database database,
    required ColumnCipher cipher,
    this.clock = const SystemClock(),
    String Function()? newId,
    Future<void> Function(Tx tx, AuditEntry entry)? writeAudit,
  }) : _database = database,
       _cipher = cipher,
       _newId = newId ?? _randomId,
       _writeAudit = writeAudit;

  final Database _database;
  final ColumnCipher _cipher;
  final Clock clock;
  final String Function() _newId;
  final Future<void> Function(Tx tx, AuditEntry entry)? _writeAudit;

  /// 本片只支持每日目标；weekly/custom 是文档记录的缺口。
  static const String cadenceDaily = 'daily';
  static const int maxTitleLength = 100;
  static const int maxNoteLength = 500;
  static const int minUtcOffsetMinutes = -720;
  static const int maxUtcOffsetMinutes = 840;

  /// 服务端返回的最近打卡窗口（含当天）。
  static const int recentDayCount = 7;

  /// 连续天数达到这些阈值时客户端才展示徽章；徽章只由服务端 streak 推导。
  static const List<int> badgeThresholds = [3, 7, 30];

  static String _randomId() {
    final random = Random.secure();
    return base64UrlEncode(List.generate(24, (_) => random.nextInt(256)));
  }

  static const String _goalWithSubject = '''
SELECT g.*, a.display_name AS subject_display_name
FROM goals g
JOIN account a ON a.id = g.subject_account_id
''';

  bool _validId(String raw) {
    try {
      validateId(raw);
      return true;
    } on FormatException {
      return false;
    }
  }

  /// Create one owner-managed daily goal. The subject must be the caller or an
  /// active AI account currently operated by the caller.
  Future<Result<Map<String, Object?>>> create({
    required String ownerAccountId,
    required String subjectAccountId,
    required String title,
    String? note,
    required int utcOffsetMinutes,
  }) async {
    final trimmedTitle = title.trim();
    final normalizedNote = note == null || note.trim().isEmpty
        ? null
        : note.trim();
    if (!_validId(ownerAccountId) ||
        !_validId(subjectAccountId) ||
        trimmedTitle.isEmpty ||
        trimmedTitle.length > maxTitleLength ||
        (normalizedNote != null && normalizedNote.length > maxNoteLength) ||
        utcOffsetMinutes < minUtcOffsetMinutes ||
        utcOffsetMinutes > maxUtcOffsetMinutes) {
      return err(FailureCode.invalidArgument, 'Invalid goal');
    }
    final String id;
    try {
      id = validateId(_newId(), kind: 'goal');
    } on FormatException {
      return err(FailureCode.invalidArgument, 'Invalid goal id');
    }
    return _database.transaction((tx) async {
      final ownerRows = await tx.query(
        "SELECT id FROM account WHERE id = ? AND kind = 'human' AND disabled = 0",
        [ownerAccountId],
      );
      if (ownerRows.isEmpty) {
        return err<Map<String, Object?>>(
          FailureCode.notFound,
          'Owner not found',
        );
      }
      if (subjectAccountId != ownerAccountId) {
        final subjectRows = await tx.query(
          '''
SELECT a.id FROM account a
JOIN ai_operator o ON o.ai_id = a.id
WHERE a.id = ? AND a.kind = 'ai' AND a.disabled = 0 AND o.operator_id = ?
''',
          [subjectAccountId, ownerAccountId],
        );
        if (subjectRows.isEmpty) {
          return err<Map<String, Object?>>(
            FailureCode.notFound,
            'Subject not found',
          );
        }
      }
      await tx.execute(
        '''
INSERT INTO goals(id, owner_account_id, subject_account_id, cadence, utc_offset_minutes, title, note, created_at, archived_at)
VALUES (?, ?, ?, ?, ?, ?, ?, ?, NULL)
''',
        [
          id,
          ownerAccountId,
          subjectAccountId,
          cadenceDaily,
          utcOffsetMinutes,
          _cipher.encrypt(trimmedTitle, aad: 'goals:title:$ownerAccountId:$id'),
          normalizedNote == null
              ? null
              : _cipher.encrypt(
                  normalizedNote,
                  aad: 'goals:note:$ownerAccountId:$id',
                ),
          clock.now().toUtc().toIso8601String(),
        ],
      );
      await _audit(
        tx,
        actor: ownerAccountId,
        action: 'goal.create',
        goalId: id,
        meta: {'subjectAccountId': subjectAccountId},
      );
      final row = (await tx.query('$_goalWithSubject WHERE g.id = ?', [
        id,
      ])).single;
      return _summary(row, const <Map<String, Object?>>[]);
    });
  }

  /// List every goal the caller manages (own goals plus own AI goals).
  ///
  /// Archived goals stay in the list with their history so the UI can show an
  /// honest archived state instead of inventing a deletion.
  Future<Result<List<Map<String, Object?>>>> list({
    required String ownerAccountId,
  }) async {
    if (!_validId(ownerAccountId)) {
      return err(FailureCode.invalidArgument, 'Invalid owner');
    }
    final rows = await _database.query(
      '$_goalWithSubject WHERE g.owner_account_id = ? ORDER BY g.rowid',
      [ownerAccountId],
    );
    if (rows.isEmpty) return const Ok(<Map<String, Object?>>[]);
    final checkRows = await _database.query(
      '''
SELECT c.goal_id, c.check_day
FROM goal_checks c
JOIN goals g ON g.id = c.goal_id
WHERE g.owner_account_id = ?
ORDER BY c.goal_id, c.check_day
''',
      [ownerAccountId],
    );
    final checksByGoal = <String, List<Map<String, Object?>>>{};
    for (final check in checkRows) {
      (checksByGoal[check['goal_id'] as String] ??= <Map<String, Object?>>[])
          .add({'check_day': check['check_day']});
    }
    final items = <Map<String, Object?>>[];
    for (final row in rows) {
      final summary = _summary(
        row,
        checksByGoal[row['id']] ?? const <Map<String, Object?>>[],
      );
      if (summary.isErr) return Err(summary.failureOrNull!);
      items.add(summary.value);
    }
    return Ok(items);
  }

  /// Patch goal metadata. [replaceTitle]/[replaceNote] distinguish "unchanged"
  /// from "explicitly clear"; [archived] flips the archived timestamp.
  Future<Result<Map<String, Object?>>> patch({
    required String ownerAccountId,
    required String goalId,
    bool replaceTitle = false,
    String? title,
    bool replaceNote = false,
    String? note,
    bool? archived,
  }) async {
    if (!_validId(ownerAccountId) ||
        !_validId(goalId) ||
        (!replaceTitle && !replaceNote && archived == null)) {
      return err(FailureCode.invalidArgument, 'Invalid goal patch');
    }
    String? trimmedTitle;
    if (replaceTitle) {
      trimmedTitle = title?.trim();
      if (trimmedTitle == null ||
          trimmedTitle.isEmpty ||
          trimmedTitle.length > maxTitleLength) {
        return err(FailureCode.invalidArgument, 'Invalid goal title');
      }
    }
    String? normalizedNote;
    if (replaceNote) {
      normalizedNote = note == null || note.trim().isEmpty ? null : note.trim();
      if (normalizedNote != null && normalizedNote.length > maxNoteLength) {
        return err(FailureCode.invalidArgument, 'Invalid goal note');
      }
    }
    return _database.transaction((tx) async {
      final rows = await tx.query(
        'SELECT * FROM goals WHERE id = ? AND owner_account_id = ?',
        [goalId, ownerAccountId],
      );
      if (rows.isEmpty) {
        return err<Map<String, Object?>>(FailureCode.notFound, 'Not found');
      }
      final current = rows.single;
      final sets = <String>[];
      final args = <Object?>[];
      if (replaceTitle) {
        sets.add('title = ?');
        args.add(
          _cipher.encrypt(
            trimmedTitle!,
            aad: 'goals:title:$ownerAccountId:$goalId',
          ),
        );
      }
      if (replaceNote) {
        sets.add('note = ?');
        args.add(
          normalizedNote == null
              ? null
              : _cipher.encrypt(
                  normalizedNote,
                  aad: 'goals:note:$ownerAccountId:$goalId',
                ),
        );
      }
      var archivedChanged = false;
      if (archived != null) {
        final currentlyArchived = current['archived_at'] != null;
        if (currentlyArchived != archived) {
          archivedChanged = true;
          sets.add('archived_at = ?');
          args.add(archived ? clock.now().toUtc().toIso8601String() : null);
        }
      }
      if (sets.isNotEmpty) {
        await tx.execute(
          'UPDATE goals SET ${sets.join(', ')} WHERE id = ? AND owner_account_id = ?',
          [...args, goalId, ownerAccountId],
        );
      }
      if (replaceTitle || replaceNote) {
        await _audit(
          tx,
          actor: ownerAccountId,
          action: 'goal.update',
          goalId: goalId,
        );
      }
      if (archivedChanged) {
        await _audit(
          tx,
          actor: ownerAccountId,
          action: archived! ? 'goal.archive' : 'goal.unarchive',
          goalId: goalId,
        );
      }
      return _reloadInTransaction(tx, ownerAccountId, goalId);
    });
  }

  /// Check in for the server-computed current day of this goal.
  ///
  /// The same goal/day pair is idempotent: a repeat answers `duplicate: true`
  /// without a second row, audit entry or streak change. Archived goals answer
  /// conflict and never create a check.
  Future<Result<Map<String, Object?>>> checkIn({
    required String ownerAccountId,
    required String goalId,
  }) async {
    if (!_validId(ownerAccountId) || !_validId(goalId)) {
      return err(FailureCode.invalidArgument, 'Invalid check-in');
    }
    return _database.transaction((tx) async {
      final rows = await tx.query(
        'SELECT * FROM goals WHERE id = ? AND owner_account_id = ?',
        [goalId, ownerAccountId],
      );
      if (rows.isEmpty) {
        return err<Map<String, Object?>>(FailureCode.notFound, 'Not found');
      }
      final goal = rows.single;
      if (goal['archived_at'] != null) {
        return err<Map<String, Object?>>(FailureCode.conflict, 'Goal archived');
      }
      final today = currentDayKey(
        clock,
        utcOffset: Duration(minutes: goal['utc_offset_minutes'] as int),
      );
      final existing = await tx.query(
        'SELECT check_day FROM goal_checks WHERE goal_id = ? AND check_day = ?',
        [goalId, today],
      );
      final duplicate = existing.isNotEmpty;
      if (!duplicate) {
        await tx.execute(
          'INSERT INTO goal_checks (goal_id, check_day, checked_at, note) VALUES (?, ?, ?, NULL)',
          [goalId, today, clock.now().toUtc().toIso8601String()],
        );
        await _audit(
          tx,
          actor: ownerAccountId,
          action: 'goal.check',
          goalId: goalId,
        );
      }
      final result = await _reloadInTransaction(tx, ownerAccountId, goalId);
      if (result.isErr) return Err(result.failureOrNull!);
      return Ok(<String, Object?>{
        'goal': result.value,
        'duplicate': duplicate,
      });
    });
  }

  /// Undo today's check for this goal (server-computed day only). Undoing a day
  /// without a check is honest idempotent success with `removed: false`.
  Future<Result<Map<String, Object?>>> undoCheck({
    required String ownerAccountId,
    required String goalId,
  }) async {
    if (!_validId(ownerAccountId) || !_validId(goalId)) {
      return err(FailureCode.invalidArgument, 'Invalid check undo');
    }
    return _database.transaction((tx) async {
      final rows = await tx.query(
        'SELECT * FROM goals WHERE id = ? AND owner_account_id = ?',
        [goalId, ownerAccountId],
      );
      if (rows.isEmpty) {
        return err<Map<String, Object?>>(FailureCode.notFound, 'Not found');
      }
      final goal = rows.single;
      final today = currentDayKey(
        clock,
        utcOffset: Duration(minutes: goal['utc_offset_minutes'] as int),
      );
      final removed = await tx.execute(
        'DELETE FROM goal_checks WHERE goal_id = ? AND check_day = ?',
        [goalId, today],
      );
      if (removed > 0) {
        await _audit(
          tx,
          actor: ownerAccountId,
          action: 'goal.checkUndo',
          goalId: goalId,
        );
      }
      final result = await _reloadInTransaction(tx, ownerAccountId, goalId);
      if (result.isErr) return Err(result.failureOrNull!);
      return Ok(<String, Object?>{
        'goal': result.value,
        'removed': removed > 0,
      });
    });
  }

  /// The check day the host would record right now for one goal offset.
  /// Exposed for diagnostics and evidence; clients never submit a day.
  String checkDayFor(int utcOffsetMinutes) =>
      currentDayKey(clock, utcOffset: Duration(minutes: utcOffsetMinutes));

  Future<Result<Map<String, Object?>>> _reloadInTransaction(
    Tx tx,
    String ownerAccountId,
    String goalId,
  ) async {
    final rows = await tx.query(
      '$_goalWithSubject WHERE g.id = ? AND g.owner_account_id = ?',
      [goalId, ownerAccountId],
    );
    if (rows.isEmpty) {
      return err(FailureCode.notFound, 'Not found');
    }
    final checks = await tx.query(
      'SELECT check_day FROM goal_checks WHERE goal_id = ? ORDER BY check_day',
      [goalId],
    );
    return _summary(rows.single, checks);
  }

  Future<void> _audit(
    Tx tx, {
    required String actor,
    required String action,
    required String goalId,
    Map<String, Object?> meta = const <String, Object?>{},
  }) async {
    final write = _writeAudit;
    if (write == null) return;
    await write(
      tx,
      AuditEntry(
        at: clock.now().toUtc(),
        actorId: actor,
        action: action,
        targetKind: 'goal',
        targetId: goalId,
        meta: meta,
      ),
    );
  }

  /// Render one goal row for the wire. Decryption failures fail closed instead
  /// of returning partial content.
  Result<Map<String, Object?>> _summary(
    Map<String, Object?> row,
    List<Map<String, Object?>> checkRows,
  ) {
    final goalId = row['id'] as String;
    final owner = row['owner_account_id'] as String;
    final decodedTitle = _cipher.decrypt(
      row['title'] as String,
      aad: 'goals:title:$owner:$goalId',
    );
    if (decodedTitle.isErr) {
      return err(FailureCode.internal, 'Stored goal cannot be decoded');
    }
    String? note;
    if (row['note'] != null) {
      final decodedNote = _cipher.decrypt(
        row['note'] as String,
        aad: 'goals:note:$owner:$goalId',
      );
      if (decodedNote.isErr) {
        return err(FailureCode.internal, 'Stored goal cannot be decoded');
      }
      note = decodedNote.value;
    }
    final offset = row['utc_offset_minutes'] as int;
    final today = checkDayFor(offset);
    final checkedDays = <String>{
      for (final check in checkRows) check['check_day'] as String,
    };
    final streak = _streaks(checkedDays, today);
    final recent = <Map<String, Object?>>[];
    for (var i = recentDayCount - 1; i >= 0; i--) {
      final day = _shiftDay(today, -i);
      recent.add({'day': day, 'checked': checkedDays.contains(day)});
    }
    return Ok(<String, Object?>{
      'id': goalId,
      'subjectAccountId': row['subject_account_id'],
      'subjectDisplayName': row['subject_display_name'],
      'cadence': row['cadence'],
      'utcOffsetMinutes': offset,
      'title': decodedTitle.value,
      'note': note,
      'createdAt': row['created_at'],
      'archivedAt': row['archived_at'],
      'checkDay': today,
      'checkedToday': checkedDays.contains(today),
      'currentStreak': streak.current,
      'bestStreak': streak.best,
      'recentDays': List<Map<String, Object?>>.unmodifiable(recent),
    });
  }

  /// Streak semantics: `current` counts consecutive checked days ending today,
  /// or ending yesterday when today is still unchecked (the run is preserved
  /// until the day actually elapses). `best` is the longest historical run.
  ({int current, int best}) _streaks(Set<String> days, String today) {
    if (days.isEmpty) return (current: 0, best: 0);
    final sorted = days.toList()..sort();
    var best = 1;
    var run = 1;
    for (var i = 1; i < sorted.length; i++) {
      if (_shiftDay(sorted[i - 1], 1) == sorted[i]) {
        run++;
      } else {
        run = 1;
      }
      if (run > best) best = run;
    }
    var current = 0;
    var cursor = days.contains(today) ? today : _shiftDay(today, -1);
    while (days.contains(cursor)) {
      current++;
      cursor = _shiftDay(cursor, -1);
    }
    return (current: current, best: best);
  }

  /// Shift a `YYYY-MM-DD` day key in UTC calendar days.
  String _shiftDay(String day, int delta) {
    final parts = day.split('-');
    final base = DateTime.utc(
      int.parse(parts[0]),
      int.parse(parts[1]),
      int.parse(parts[2]),
    );
    return dayKey(base.add(Duration(days: delta)));
  }
}
