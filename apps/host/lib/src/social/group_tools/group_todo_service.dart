/// 群待办（FR-24）：创建、列出、勾选完成/重开、编辑与删除。
///
/// 授权只来自已认证 principal（路由层从 bearer 复核后传入），本服务不读取任何
/// 请求体里的 actor/owner。所有成员判定、历史边界与写操作都在同一个 `Tx` 中
/// 完成，不做跨事务缓存。标题/备注用 AES-GCM 列加密落库，审计只由路由层记录
/// id/枚举，本服务不返回任何密文。
library;

import 'dart:convert';
import 'dart:math';

import 'package:jingyu_core/jingyu_core.dart';

import '../../storage/cipher.dart';
import '../../storage/database.dart';

/// 列表状态过滤。
enum GroupTodoFilter { open, done, all }

/// 一条群待办。`title`/`note` 是解密后的正文；`dueAt`/`completedAt` 是 UTC。
class GroupTodo {
  const GroupTodo({
    required this.id,
    required this.conversationId,
    required this.creatorId,
    required this.title,
    required this.note,
    required this.assigneeAccountId,
    required this.dueAt,
    required this.status,
    required this.completedBy,
    required this.completedAt,
    required this.createdAt,
    required this.updatedAt,
  });

  final String id;
  final String conversationId;
  final String creatorId;
  final String title;
  final String? note;
  final String? assigneeAccountId;
  final DateTime? dueAt;

  /// `open` 或 `done`（数据库 CHECK 约束保证）。
  final String status;
  final String? completedBy;
  final DateTime? completedAt;
  final DateTime createdAt;
  final DateTime updatedAt;
}

/// 群待办服务。测试可注入 `newId` 以获得稳定标识。
class GroupTodoService {
  GroupTodoService({
    required Database database,
    required ColumnCipher cipher,
    required this.clock,
    String Function()? newId,
  }) : _database = database,
       _cipher = cipher,
       _newId = newId ?? _randomId;

  static const int maxTitleLength = 200;
  static const int maxNoteLength = 1000;
  static const int maxLimit = 50;

  final Database _database;
  final ColumnCipher _cipher;
  final Clock clock;
  final String Function() _newId;

  static String _randomId() {
    final random = Random.secure();
    return base64UrlEncode(List<int>.generate(24, (_) => random.nextInt(256)));
  }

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

  static Result<T> _invalid<T>() =>
      err(FailureCode.invalidArgument, 'Invalid group todo input');
  static Result<T> _missing<T>() => err(FailureCode.notFound, 'Not found');
  static Result<T> _forbidden<T>() =>
      err(FailureCode.forbidden, 'Not allowed for this member');
  static Result<T> _internal<T>() =>
      err(FailureCode.internal, 'Stored group todo is unreadable');

  Future<Result<List<GroupTodo>>> list({
    required String actorAccountId,
    required String conversationId,
    required GroupTodoFilter filter,
    required int limit,
  }) async {
    if (!_validIds([actorAccountId, conversationId]) ||
        limit < 1 ||
        limit > maxLimit) {
      return _invalid();
    }
    return _database.transaction((tx) async {
      final access = await _access(tx, actorAccountId, conversationId);
      if (access == null) return _missing();
      final where = <String>['conversation_id = ?'];
      final args = <Object?>[conversationId];
      if (filter != GroupTodoFilter.all) {
        where.add('status = ?');
        args.add(filter.name);
      }
      final floor = access.historyFloorIso();
      if (floor != null) {
        where.add('created_at >= ?');
        args.add(floor);
      }
      args.add(limit);
      final rows = await tx.query(
        '''SELECT * FROM group_todos WHERE ${where.join(' AND ')}
        ORDER BY created_at DESC, rowid DESC LIMIT ?''',
        args,
      );
      final items = <GroupTodo>[];
      for (final row in rows) {
        final decoded = _decode(row);
        if (decoded.isErr) return Err(decoded.failureOrNull!);
        items.add(decoded.value);
      }
      return Ok(List<GroupTodo>.unmodifiable(items));
    });
  }

  Future<Result<GroupTodo>> create({
    required String actorAccountId,
    required String conversationId,
    required String title,
    String? note,
    String? assigneeAccountId,
    String? dueAt,
  }) async {
    if (!_validIds([actorAccountId, conversationId])) return _invalid();
    final cleanTitle = title.trim();
    if (cleanTitle.isEmpty || cleanTitle.length > maxTitleLength) {
      return _invalid();
    }
    final cleanNote = _cleanNote(note);
    if (cleanNote.isErr) return _invalid();
    final cleanDue = _cleanInstant(dueAt);
    if (cleanDue.isErr) return _invalid();
    final assignee = assigneeAccountId;
    if (assignee != null && !_validIds([assignee])) return _invalid();
    return _database.transaction((tx) async {
      final access = await _access(tx, actorAccountId, conversationId);
      if (access == null) return _missing();
      if (assignee != null && !await _activeMember(tx, conversationId, assignee)) {
        return _invalid();
      }
      final now = _iso(clock.now());
      final todo = GroupTodo(
        id: validateId(_newId(), kind: 'todo'),
        conversationId: conversationId,
        creatorId: actorAccountId,
        title: cleanTitle,
        note: cleanNote.valueOrNull,
        assigneeAccountId: assignee,
        dueAt: cleanDue.valueOrNull,
        status: 'open',
        completedBy: null,
        completedAt: null,
        createdAt: DateTime.parse(now),
        updatedAt: DateTime.parse(now),
      );
      await tx.execute(
        '''INSERT INTO group_todos
        (id, conversation_id, creator_id, title, note, assignee_id, due_at,
         status, completed_by, completed_at, created_at, updated_at)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, NULL, NULL, ?, ?)''',
        [
          todo.id,
          todo.conversationId,
          todo.creatorId,
          _seal('groupTodo:title:${todo.id}', todo.title),
          todo.note == null
              ? null
              : _seal('groupTodo:note:${todo.id}', todo.note!),
          todo.assigneeAccountId,
          todo.dueAt == null ? null : _iso(todo.dueAt!),
          todo.status,
          now,
          now,
        ],
      );
      return Ok(todo);
    });
  }

  /// `changes` 只允许 `status`/`title`/`note`/`assigneeAccountId`/`dueAt`。
  /// 任何成员可改 `status`；其它字段仅创建者或群主。重复把状态设为当前值
  /// 是幂等空操作（不改 completed_by/at，也不刷新 updated_at）。
  Future<Result<GroupTodo>> update({
    required String actorAccountId,
    required String conversationId,
    required String todoId,
    required Map<String, Object?> changes,
  }) async {
    if (!_validIds([actorAccountId, conversationId, todoId])) {
      return _invalid();
    }
    if (changes.isEmpty) return _invalid();
    const allowed = {'status', 'title', 'note', 'assigneeAccountId', 'dueAt'};
    if (changes.keys.any((key) => !allowed.contains(key))) return _invalid();

    final statusPresent = changes.containsKey('status');
    final String? status;
    if (statusPresent) {
      final value = changes['status'];
      if (value is! String || (value != 'open' && value != 'done')) {
        return _invalid();
      }
      status = value;
    } else {
      status = null;
    }

    final titlePresent = changes.containsKey('title');
    final String? title;
    if (titlePresent) {
      final value = changes['title'];
      if (value is! String) return _invalid();
      final trimmed = value.trim();
      if (trimmed.isEmpty || trimmed.length > maxTitleLength) {
        return _invalid();
      }
      title = trimmed;
    } else {
      title = null;
    }

    final notePresent = changes.containsKey('note');
    final String? note;
    if (notePresent) {
      final clean = _cleanNote(changes['note']);
      if (clean.isErr) return _invalid();
      note = clean.valueOrNull;
    } else {
      note = null;
    }

    final assigneePresent = changes.containsKey('assigneeAccountId');
    final String? assignee;
    if (assigneePresent) {
      final value = changes['assigneeAccountId'];
      if (value == null) {
        assignee = null;
      } else {
        if (value is! String || !_validIds([value])) return _invalid();
        assignee = value;
      }
    } else {
      assignee = null;
    }

    final duePresent = changes.containsKey('dueAt');
    final DateTime? due;
    if (duePresent) {
      final clean = _cleanInstant(changes['dueAt']);
      if (clean.isErr) return _invalid();
      due = clean.valueOrNull;
    } else {
      due = null;
    }

    return _database.transaction((tx) async {
      final access = await _access(tx, actorAccountId, conversationId);
      if (access == null) return _missing();
      final rows = await tx.query(
        'SELECT * FROM group_todos WHERE id = ? AND conversation_id = ?',
        [todoId, conversationId],
      );
      if (rows.isEmpty || access.hidesTodo(rows.single)) return _missing();
      final current = _decode(rows.single);
      if (current.isErr) return Err(current.failureOrNull!);
      final todo = current.value;

      final privileged =
          titlePresent || notePresent || assigneePresent || duePresent;
      if (privileged &&
          actorAccountId != todo.creatorId &&
          actorAccountId != access.ownerId) {
        return _forbidden();
      }
      if (assignee != null &&
          !await _activeMember(tx, conversationId, assignee)) {
        return _invalid();
      }
      if (changes.length == 1 && statusPresent && status == todo.status) {
        return Ok(todo);
      }

      final now = _iso(clock.now());
      final setters = <String>[];
      final args = <Object?>[];
      if (statusPresent) {
        setters.add('status = ?');
        args.add(status);
        if (status == 'done' && todo.status != 'done') {
          setters.add('completed_by = ?');
          args.add(actorAccountId);
          setters.add('completed_at = ?');
          args.add(now);
        } else if (status == 'open' && todo.status != 'open') {
          setters.add('completed_by = NULL');
          setters.add('completed_at = NULL');
        }
      }
      if (titlePresent) {
        setters.add('title = ?');
        args.add(_seal('groupTodo:title:$todoId', title!));
      }
      if (notePresent) {
        setters.add('note = ?');
        args.add(note == null ? null : _seal('groupTodo:note:$todoId', note));
      }
      if (assigneePresent) {
        setters.add('assignee_id = ?');
        args.add(assignee);
      }
      if (duePresent) {
        setters.add('due_at = ?');
        args.add(due == null ? null : _iso(due));
      }
      setters.add('updated_at = ?');
      args.add(now);
      args.add(todoId);
      await tx.execute(
        'UPDATE group_todos SET ${setters.join(', ')} WHERE id = ?',
        args,
      );
      final updated = await tx.query('SELECT * FROM group_todos WHERE id = ?', [
        todoId,
      ]);
      final decoded = _decode(updated.single);
      return decoded.isErr ? Err(decoded.failureOrNull!) : Ok(decoded.value);
    });
  }

  Future<Result<void>> delete({
    required String actorAccountId,
    required String conversationId,
    required String todoId,
  }) async {
    if (!_validIds([actorAccountId, conversationId, todoId])) {
      return _invalid();
    }
    return _database.transaction((tx) async {
      final access = await _access(tx, actorAccountId, conversationId);
      if (access == null) return _missing();
      final rows = await tx.query(
        'SELECT * FROM group_todos WHERE id = ? AND conversation_id = ?',
        [todoId, conversationId],
      );
      if (rows.isEmpty || access.hidesTodo(rows.single)) return _missing();
      final creatorId = rows.single['creator_id'] as String;
      if (actorAccountId != creatorId && actorAccountId != access.ownerId) {
        return _forbidden();
      }
      await tx.execute('DELETE FROM group_todos WHERE id = ?', [todoId]);
      return const Ok(null);
    });
  }

  String _seal(String aad, String plaintext) =>
      _cipher.encrypt(plaintext, aad: aad);

  Result<GroupTodo> _decode(Map<String, Object?> row) {
    final id = row['id'] as String;
    final title = _cipher.decrypt(row['title'] as String, aad: 'groupTodo:title:$id');
    if (title.isErr) return _internal();
    String? note;
    final sealedNote = row['note'];
    if (sealedNote != null) {
      final opened = _cipher.decrypt(
        sealedNote as String,
        aad: 'groupTodo:note:$id',
      );
      if (opened.isErr) return _internal();
      note = opened.value;
    }
    final dueRaw = row['due_at'];
    final due = dueRaw is String ? DateTime.tryParse(dueRaw) : null;
    if (dueRaw != null && due == null) return _internal();
    final completedRaw = row['completed_at'];
    final completed = completedRaw is String
        ? DateTime.tryParse(completedRaw)
        : null;
    if (completedRaw != null && completed == null) return _internal();
    return Ok(
      GroupTodo(
        id: id,
        conversationId: row['conversation_id'] as String,
        creatorId: row['creator_id'] as String,
        title: title.value,
        note: note,
        assigneeAccountId: row['assignee_id'] as String?,
        dueAt: due,
        status: row['status'] as String,
        completedBy: row['completed_by'] as String?,
        completedAt: completed,
        createdAt: DateTime.parse(row['created_at'] as String),
        updatedAt: DateTime.parse(row['updated_at'] as String),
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

  Future<bool> _activeMember(
    Tx tx,
    String conversationId,
    String accountId,
  ) async {
    final rows = await tx.query(
      '''SELECT 1 FROM social_members m
      JOIN account a ON a.id = m.account_id
      WHERE m.conversation_id = ? AND m.account_id = ? AND a.disabled = 0''',
      [conversationId, accountId],
    );
    return rows.isNotEmpty;
  }

  static Result<String?> _cleanNote(Object? raw) {
    if (raw == null) return const Ok(null);
    if (raw is! String) {
      return err(FailureCode.invalidArgument, 'Invalid group todo note');
    }
    final trimmed = raw.trim();
    if (trimmed.length > maxNoteLength) {
      return err(FailureCode.invalidArgument, 'Invalid group todo note');
    }
    return Ok(trimmed.isEmpty ? null : trimmed);
  }

  static Result<DateTime?> _cleanInstant(Object? raw) {
    if (raw == null) return const Ok(null);
    if (raw is! String) {
      return err(FailureCode.invalidArgument, 'Invalid group todo time');
    }
    final parsed = _parseInstant(raw);
    if (parsed == null) {
      return err(FailureCode.invalidArgument, 'Invalid group todo time');
    }
    return Ok(parsed);
  }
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

  /// `history_visibility='joined'` 时，早于成员加入时刻创建的内容不可见；
  /// 其它可见性返回 null（不设下限）。
  String? historyFloorIso() {
    if (historyVisibility != 'joined') return null;
    return _iso(DateTime.fromMillisecondsSinceEpoch(joinedAtMs, isUtc: true));
  }

  bool hidesTodo(Map<String, Object?> row) {
    if (historyVisibility != 'joined') return false;
    final raw = row['created_at'];
    if (raw is! String) return true;
    final created = DateTime.tryParse(raw);
    if (created == null) return true;
    return created.millisecondsSinceEpoch < joinedAtMs;
  }
}

/// 用户时间必须是带时区标记的 ISO-8601（`Z` 或 `+08:00`），避免把本地墙钟
/// 误当成 UTC 存库；存储前统一截断到毫秒并转 UTC，保证字符串可比。
final RegExp _instantPattern = RegExp(
  r'^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}(?::\d{2}(?:\.\d{1,6})?)?(?:Z|[+-]\d{2}:?\d{2})$',
);

DateTime? _parseInstant(String raw) {
  if (!_instantPattern.hasMatch(raw)) return null;
  final parsed = DateTime.tryParse(raw);
  if (parsed == null) return null;
  return DateTime.fromMillisecondsSinceEpoch(
    parsed.toUtc().millisecondsSinceEpoch,
    isUtc: true,
  );
}

String _iso(DateTime instant) => DateTime.fromMillisecondsSinceEpoch(
  instant.toUtc().millisecondsSinceEpoch,
  isUtc: true,
).toIso8601String();