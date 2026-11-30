/// 群日历（FR-24，联动 FR-53 约定）：创建、按时间窗列出、删除事件。
///
/// 授权只来自已认证 principal（路由层从 bearer 复核后传入）。成员判定、历史
/// 边界、可选来源约定归属（`companion_commitments` + `ai_operator`）与写操作
/// 都在同一个 `Tx` 中完成。标题/备注用 AES-GCM 列加密落库；时间一律存 UTC
/// ISO-8601 字符串，并显式保存 `utcOffsetMinutes` 供客户端按本地墙钟展示。
library;

import 'dart:convert';
import 'dart:math';

import 'package:jingyu_core/jingyu_core.dart';

import '../../storage/cipher.dart';
import '../../storage/database.dart';

/// 一条群日历事件。`startsAt`/`endsAt`/`createdAt` 都是 UTC 时刻。
class GroupCalendarEvent {
  const GroupCalendarEvent({
    required this.id,
    required this.conversationId,
    required this.creatorId,
    required this.title,
    required this.note,
    required this.startsAt,
    required this.endsAt,
    required this.utcOffsetMinutes,
    required this.sourceCommitmentId,
    required this.createdAt,
  });

  final String id;
  final String conversationId;
  final String creatorId;
  final String title;
  final String? note;
  final DateTime startsAt;
  final DateTime? endsAt;

  /// 事件所属的本地时区偏移（分钟，-720..840）。
  final int utcOffsetMinutes;

  /// 可选关联的本人已确认约定（FR-53）id；不复制约定正文。
  final String? sourceCommitmentId;
  final DateTime createdAt;
}

/// 群日历服务。测试可注入 `newId` 以获得稳定标识。
class GroupCalendarService {
  GroupCalendarService({
    required Database database,
    required ColumnCipher cipher,
    required this.clock,
    String Function()? newId,
  }) : _database = database,
       _cipher = cipher,
       _newId = newId ?? _randomId;

  static const int maxTitleLength = 200;
  static const int maxNoteLength = 2000;
  static const int maxLimit = 50;
  static const int maxRangeDays = 400;
  static const int maxEventSpanDays = 30;
  static const int defaultPastDays = 30;
  static const int defaultFutureDays = 90;
  static const int minUtcOffsetMinutes = -720;
  static const int maxUtcOffsetMinutes = 840;

  final Database _database;
  final ColumnCipher _cipher;
  final Clock clock;
  final String Function() _newId;

  static String _randomId() {
    final random = Random.secure();
    return base64UrlEncode(List<int>.generate(24, (_) => random.nextInt(256)));
  }

  /// 解析带时区标记的 ISO-8601 时刻并统一截断到毫秒的 UTC；非法返回 null。
  static DateTime? tryParseInstant(String raw) {
    if (!_instantPattern.hasMatch(raw)) return null;
    final parsed = DateTime.tryParse(raw);
    if (parsed == null) return null;
    return DateTime.fromMillisecondsSinceEpoch(
      parsed.toUtc().millisecondsSinceEpoch,
      isUtc: true,
    );
  }

  static Result<T> _invalid<T>() =>
      err(FailureCode.invalidArgument, 'Invalid group calendar input');
  static Result<T> _missing<T>() => err(FailureCode.notFound, 'Not found');
  static Result<T> _forbidden<T>() =>
      err(FailureCode.forbidden, 'Not allowed for this member');
  static Result<T> _internal<T>() =>
      err(FailureCode.internal, 'Stored group calendar event is unreadable');

  static bool _validIds(List<String> ids) {
    try {
      for (final id in ids) {
        validateId(id);
      }
      return true;
    } on FormatException {
      return false;
    }
  }

  /// 默认窗口 `now-30d .. now+90d`；范围必须有序且不超过 400 天。
  Future<Result<List<GroupCalendarEvent>>> list({
    required String actorAccountId,
    required String conversationId,
    DateTime? from,
    DateTime? to,
    required int limit,
  }) async {
    if (!_validIds([actorAccountId, conversationId]) ||
        limit < 1 ||
        limit > maxLimit) {
      return _invalid();
    }
    final now = clock.now().toUtc();
    final windowFrom = from != null
        ? _millis(from)
        : _millis(now.subtract(const Duration(days: defaultPastDays)));
    final windowTo = to != null
        ? _millis(to)
        : _millis(now.add(const Duration(days: defaultFutureDays)));
    if (windowTo.isBefore(windowFrom)) return _invalid();
    if (windowTo.difference(windowFrom) >
        const Duration(days: maxRangeDays)) {
      return _invalid();
    }
    final fromIso = _iso(windowFrom);
    final toIso = _iso(windowTo);
    return _database.transaction((tx) async {
      final access = await _access(tx, actorAccountId, conversationId);
      if (access == null) return _missing();
      final where = <String>[
        'conversation_id = ?',
        'starts_at >= ?',
        'starts_at <= ?',
      ];
      final args = <Object?>[conversationId, fromIso, toIso];
      final floor = access.historyFloorIso();
      if (floor != null) {
        where.add('created_at >= ?');
        args.add(floor);
      }
      args.add(limit);
      final rows = await tx.query(
        '''SELECT * FROM group_calendar_events WHERE ${where.join(' AND ')}
        ORDER BY starts_at, rowid LIMIT ?''',
        args,
      );
      final items = <GroupCalendarEvent>[];
      for (final row in rows) {
        final decoded = _decode(row);
        if (decoded.isErr) return Err(decoded.failureOrNull!);
        items.add(decoded.value);
      }
      return Ok(List<GroupCalendarEvent>.unmodifiable(items));
    });
  }

  Future<Result<GroupCalendarEvent>> create({
    required String actorAccountId,
    required String conversationId,
    required String title,
    String? note,
    required String startsAt,
    String? endsAt,
    required int utcOffsetMinutes,
    String? sourceCommitmentId,
  }) async {
    if (!_validIds([actorAccountId, conversationId])) return _invalid();
    final cleanTitle = title.trim();
    if (cleanTitle.isEmpty || cleanTitle.length > maxTitleLength) {
      return _invalid();
    }
    final cleanNote = _cleanNote(note);
    if (cleanNote.isErr) return _invalid();
    final start = tryParseInstant(startsAt);
    if (start == null) return _invalid();
    DateTime? end;
    if (endsAt != null) {
      end = tryParseInstant(endsAt);
      if (end == null || end.isBefore(start)) return _invalid();
      if (end.difference(start) > const Duration(days: maxEventSpanDays)) {
        return _invalid();
      }
    }
    if (utcOffsetMinutes < minUtcOffsetMinutes ||
        utcOffsetMinutes > maxUtcOffsetMinutes) {
      return _invalid();
    }
    final commitmentId = sourceCommitmentId;
    if (commitmentId != null && !_validIds([commitmentId])) {
      return _invalid();
    }
    return _database.transaction((tx) async {
      final access = await _access(tx, actorAccountId, conversationId);
      if (access == null) return _missing();
      if (commitmentId != null &&
          !await _ownConfirmedCommitment(
            tx,
            actorAccountId: actorAccountId,
            commitmentId: commitmentId,
          )) {
        return _invalid();
      }
      final now = _iso(clock.now());
      final event = GroupCalendarEvent(
        id: validateId(_newId(), kind: 'event'),
        conversationId: conversationId,
        creatorId: actorAccountId,
        title: cleanTitle,
        note: cleanNote.valueOrNull,
        startsAt: start,
        endsAt: end,
        utcOffsetMinutes: utcOffsetMinutes,
        sourceCommitmentId: commitmentId,
        createdAt: DateTime.parse(now),
      );
      await tx.execute(
        '''INSERT INTO group_calendar_events
        (id, conversation_id, creator_id, title, note, starts_at, ends_at,
         utc_offset_minutes, source_commitment_id, created_at)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)''',
        [
          event.id,
          event.conversationId,
          event.creatorId,
          _seal('groupCalendar:title:${event.id}', event.title),
          event.note == null
              ? null
              : _seal('groupCalendar:note:${event.id}', event.note!),
          _iso(event.startsAt),
          event.endsAt == null ? null : _iso(event.endsAt!),
          event.utcOffsetMinutes,
          event.sourceCommitmentId,
          now,
        ],
      );
      return Ok(event);
    });
  }

  Future<Result<void>> delete({
    required String actorAccountId,
    required String conversationId,
    required String eventId,
  }) async {
    if (!_validIds([actorAccountId, conversationId, eventId])) {
      return _invalid();
    }
    return _database.transaction((tx) async {
      final access = await _access(tx, actorAccountId, conversationId);
      if (access == null) return _missing();
      final rows = await tx.query(
        'SELECT * FROM group_calendar_events WHERE id = ? AND conversation_id = ?',
        [eventId, conversationId],
      );
      if (rows.isEmpty || access.hidesEvent(rows.single)) return _missing();
      final creatorId = rows.single['creator_id'] as String;
      if (actorAccountId != creatorId && actorAccountId != access.ownerId) {
        return _forbidden();
      }
      await tx.execute('DELETE FROM group_calendar_events WHERE id = ?', [
        eventId,
      ]);
      return const Ok(null);
    });
  }

  /// 来源约定必须是 actor 本人名下 AI 的、状态为 `confirmed` 的约定。
  Future<bool> _ownConfirmedCommitment(
    Tx tx, {
    required String actorAccountId,
    required String commitmentId,
  }) async {
    final rows = await tx.query(
      '''SELECT 1 FROM companion_commitments c
      JOIN ai_operator mapping ON mapping.ai_id = c.ai_account_id
      WHERE c.id = ? AND c.owner_account_id = ? AND c.status = 'confirmed'
        AND mapping.operator_id = ?''',
      [commitmentId, actorAccountId, actorAccountId],
    );
    return rows.isNotEmpty;
  }

  String _seal(String aad, String plaintext) =>
      _cipher.encrypt(plaintext, aad: aad);

  Result<GroupCalendarEvent> _decode(Map<String, Object?> row) {
    final id = row['id'] as String;
    final title = _cipher.decrypt(
      row['title'] as String,
      aad: 'groupCalendar:title:$id',
    );
    if (title.isErr) return _internal();
    String? note;
    final sealedNote = row['note'];
    if (sealedNote != null) {
      final opened = _cipher.decrypt(
        sealedNote as String,
        aad: 'groupCalendar:note:$id',
      );
      if (opened.isErr) return _internal();
      note = opened.value;
    }
    final startsAt = DateTime.tryParse(row['starts_at'] as String);
    if (startsAt == null) return _internal();
    final endsRaw = row['ends_at'];
    final endsAt = endsRaw is String ? DateTime.tryParse(endsRaw) : null;
    if (endsRaw != null && endsAt == null) return _internal();
    return Ok(
      GroupCalendarEvent(
        id: id,
        conversationId: row['conversation_id'] as String,
        creatorId: row['creator_id'] as String,
        title: title.value,
        note: note,
        startsAt: startsAt,
        endsAt: endsAt,
        utcOffsetMinutes: row['utc_offset_minutes'] as int,
        sourceCommitmentId: row['source_commitment_id'] as String?,
        createdAt: DateTime.parse(row['created_at'] as String),
      ),
    );
  }

  Future<_GroupAccess?> _access(
    Tx tx,
    String actorId,
    String conversationId,
  ) async {
    final rows = await tx.query(
      '''SELECT m.first_visible_seq, m.joined_at, c.owner_account_id,
        c.history_visibility, a.kind
      FROM social_conversations c
      JOIN social_members m ON m.conversation_id = c.id
      JOIN account a ON a.id = m.account_id
      WHERE c.id = ? AND a.id = ? AND a.disabled = 0
        AND NOT EXISTS (SELECT 1 FROM direct_conversations d WHERE d.id = c.id)
        AND (a.kind = 'human' OR (a.kind = 'ai' AND EXISTS (
          SELECT 1 FROM ai_operator mapping
          JOIN account operator ON operator.id = mapping.operator_id
          WHERE mapping.ai_id = a.id
            AND operator.kind = 'human' AND operator.disabled = 0
        )))''',
      [conversationId, actorId],
    );
    if (rows.isEmpty) return null;
    final row = rows.single;
    return _GroupAccess(
      ownerId: row['owner_account_id'] as String,
      historyVisibility: row['history_visibility'] as String,
      joinedAtMs: row['joined_at'] as int,
    );
  }

  static Result<String?> _cleanNote(String? note) {
    if (note == null) return const Ok(null);
    final trimmed = note.trim();
    if (trimmed.length > maxNoteLength) {
      return err(FailureCode.invalidArgument, 'Invalid group calendar note');
    }
    return Ok(trimmed.isEmpty ? null : trimmed);
  }

  static DateTime _millis(DateTime instant) =>
      DateTime.fromMillisecondsSinceEpoch(
        instant.toUtc().millisecondsSinceEpoch,
        isUtc: true,
      );
}

class _GroupAccess {
  const _GroupAccess({
    required this.ownerId,
    required this.historyVisibility,
    required this.joinedAtMs,
  });

  final String ownerId;
  final String historyVisibility;
  final int joinedAtMs;

  /// `history_visibility='joined'` 时，早于成员加入时刻创建的内容不可见。
  String? historyFloorIso() {
    if (historyVisibility != 'joined') return null;
    return _iso(DateTime.fromMillisecondsSinceEpoch(joinedAtMs, isUtc: true));
  }

  bool hidesEvent(Map<String, Object?> row) {
    if (historyVisibility != 'joined') return false;
    final raw = row['created_at'];
    if (raw is! String) return true;
    final created = DateTime.tryParse(raw);
    if (created == null) return true;
    return created.millisecondsSinceEpoch < joinedAtMs;
  }
}

/// 用户时间必须是带时区标记的 ISO-8601（`Z` 或 `+08:00`）。
final RegExp _instantPattern = RegExp(
  r'^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}(?::\d{2}(?:\.\d{1,6})?)?(?:Z|[+-]\d{2}:?\d{2})$',
);

String _iso(DateTime instant) => DateTime.fromMillisecondsSinceEpoch(
  instant.toUtc().millisecondsSinceEpoch,
  isUtc: true,
).toIso8601String();