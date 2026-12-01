/// CR-12 便利贴的客户端访问层。
///
/// 目标板、提醒和候选都来自宿主权威回执；客户端不推断正文、到期或状态。
/// 所有字段都做严格类型/上限/时区解析，错误只带固定文案，不回显宿主正文。
/// 写操作只在用户显式点击后发起一次，不自动续期或重试；离线清空由
/// [OfflineStickyRepository] 持久排队，其余写操作仅在认证、在线、解锁时可用。
library;

import 'dart:async';
import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import 'companion_api.dart' show Commitment;
import 'host_connection.dart';

/// 便利贴类型；只有这些保守规则类型可以到达客户端。
enum StickyKind {
  todo('todo', '待办'),
  promise('promise', '承诺'),
  link('link', '链接'),
  idea('idea', '想法');

  const StickyKind(this.wire, this.label);

  final String wire;
  final String label;

  static StickyKind? fromWire(String wire) {
    for (final value in values) {
      if (value.wire == wire) return value;
    }
    return null;
  }
}

/// 宿主状态；cleared/rejected/expired 不会出现在目标板。
enum StickyStatus {
  pending('pending'),
  confirmed('confirmed'),
  rejected('rejected'),
  expired('expired'),
  cleared('cleared'),
  upgraded('upgraded');

  const StickyStatus(this.wire);

  final String wire;

  static StickyStatus? fromWire(String wire) {
    for (final value in values) {
      if (value.wire == wire) return value;
    }
    return null;
  }
}

/// 目标板读取筛选；`all` 只含 pending/confirmed/upgraded。
enum StickyListStatus {
  confirmed('confirmed'),
  pending('pending'),
  all('all');

  const StickyListStatus(this.wire);

  final String wire;
}

/// 一条便利贴。JSON 恰为 CONTRACT §2.1 的 18 个字段。
final class StickyNote {
  const StickyNote({
    required this.id,
    required this.aiAccountId,
    required this.conversationId,
    required this.kind,
    required this.text,
    required this.sourceMessageIds,
    required this.status,
    required this.revision,
    required this.boardRevision,
    required this.createdAt,
    required this.updatedAt,
    this.quote,
    this.dueAt,
    this.utcOffsetMinutes,
    this.decidedAt,
    this.proposalExpiresAt,
    this.upgradedCommitmentId,
    this.reminderDeliveredAt,
  });

  static const int maxTextLength = 500;
  static const int maxSourceMessageIds = 20;
  static const int maxQuoteLength = 500;
  static const int minUtcOffsetMinutes = -720;
  static const int maxUtcOffsetMinutes = 840;

  final String id;
  final String aiAccountId;
  final String conversationId;
  final StickyKind kind;
  final String text;
  final String? quote;
  final List<String> sourceMessageIds;
  final StickyStatus status;
  final int revision;
  final int boardRevision;
  final DateTime? dueAt;
  final int? utcOffsetMinutes;
  final DateTime createdAt;
  final DateTime updatedAt;
  final DateTime? decidedAt;
  final DateTime? proposalExpiresAt;
  final String? upgradedCommitmentId;
  final DateTime? reminderDeliveredAt;

  bool get confirmed => status == StickyStatus.confirmed;
  bool get pending => status == StickyStatus.pending;
  bool get hasDue => dueAt != null;

  static const Set<String> _fields = {
    'id',
    'aiAccountId',
    'conversationId',
    'kind',
    'text',
    'quote',
    'sourceMessageIds',
    'status',
    'revision',
    'boardRevision',
    'dueAt',
    'utcOffsetMinutes',
    'createdAt',
    'updatedAt',
    'decidedAt',
    'proposalExpiresAt',
    'upgradedCommitmentId',
    'reminderDeliveredAt',
  };

  static StickyNote fromJson(Object? value) {
    if (value is! Map ||
        value.length != _fields.length ||
        value.keys.any((key) => !_fields.contains(key))) {
      throw const FormatException('便利贴响应无效');
    }
    final id = value['id'];
    final ai = value['aiAccountId'];
    final conversation = value['conversationId'];
    final kindWire = value['kind'];
    final rawText = value['text'];
    final rawQuote = value['quote'];
    final rawSources = value['sourceMessageIds'];
    final statusWire = value['status'];
    final revision = value['revision'];
    final boardRevision = value['boardRevision'];
    final rawDueAt = value['dueAt'];
    final rawOffset = value['utcOffsetMinutes'];
    final rawCreatedAt = value['createdAt'];
    final rawUpdatedAt = value['updatedAt'];
    final rawDecidedAt = value['decidedAt'];
    final rawProposalExpiresAt = value['proposalExpiresAt'];
    final rawUpgraded = value['upgradedCommitmentId'];
    final rawReminder = value['reminderDeliveredAt'];
    final kind = kindWire is String ? StickyKind.fromWire(kindWire) : null;
    final status = statusWire is String
        ? StickyStatus.fromWire(statusWire)
        : null;
    if (id is! String ||
        ai is! String ||
        conversation is! String ||
        kind == null ||
        rawText is! String ||
        (rawQuote != null && rawQuote is! String) ||
        rawSources is! List ||
        status == null ||
        revision is! int ||
        boardRevision is! int ||
        (rawDueAt != null && rawDueAt is! String) ||
        (rawOffset != null && rawOffset is! int) ||
        rawCreatedAt is! String ||
        rawUpdatedAt is! String ||
        (rawDecidedAt != null && rawDecidedAt is! String) ||
        (rawProposalExpiresAt != null && rawProposalExpiresAt is! String) ||
        (rawUpgraded != null && rawUpgraded is! String) ||
        (rawReminder != null && rawReminder is! String)) {
      throw const FormatException('便利贴响应无效');
    }
    try {
      validateId(id, kind: 'sticky');
      validateId(ai, kind: 'ai');
      validateId(conversation, kind: 'conversation');
      if (rawUpgraded != null) {
        validateId(rawUpgraded, kind: 'commitment');
      }
    } on FormatException {
      throw const FormatException('便利贴标识无效');
    }
    final text = rawText.trim();
    if (text.isEmpty || text.length > maxTextLength) {
      throw const FormatException('便利贴正文无效');
    }
    final quote = rawQuote as String?;
    if (quote != null && quote.length > maxQuoteLength) {
      throw const FormatException('便利贴引用过长');
    }
    if (rawSources.length > maxSourceMessageIds) {
      throw const FormatException('便利贴来源过多');
    }
    final sources = <String>[];
    for (final source in rawSources) {
      if (source is! String) throw const FormatException('便利贴来源无效');
      try {
        validateId(source, kind: 'message');
      } on FormatException {
        throw const FormatException('便利贴来源无效');
      }
      if (!sources.contains(source)) sources.add(source);
    }
    if ((rawDueAt == null) != (rawOffset == null)) {
      throw const FormatException('便利贴到期时间与时区必须成对');
    }
    final DateTime? dueAt = rawDueAt == null ? null : _utc(rawDueAt);
    if (rawOffset is int &&
        (rawOffset < minUtcOffsetMinutes || rawOffset > maxUtcOffsetMinutes)) {
      throw const FormatException('便利贴时区无效');
    }
    if (revision < 1 || boardRevision < 0) {
      throw const FormatException('便利贴修订号无效');
    }
    final upgradedCommitmentId = rawUpgraded as String?;
    if (status == StickyStatus.upgraded &&
        (upgradedCommitmentId == null || upgradedCommitmentId.isEmpty)) {
      throw const FormatException('升级后的便利贴缺少约定');
    }
    return StickyNote(
      id: id,
      aiAccountId: ai,
      conversationId: conversation,
      kind: kind,
      text: text,
      quote: quote,
      sourceMessageIds: List<String>.unmodifiable(sources),
      status: status,
      revision: revision,
      boardRevision: boardRevision,
      dueAt: dueAt,
      utcOffsetMinutes: rawOffset as int?,
      createdAt: _utc(rawCreatedAt),
      updatedAt: _utc(rawUpdatedAt),
      decidedAt: rawDecidedAt == null ? null : _utc(rawDecidedAt),
      proposalExpiresAt: rawProposalExpiresAt == null
          ? null
          : _utc(rawProposalExpiresAt),
      upgradedCommitmentId: upgradedCommitmentId,
      reminderDeliveredAt: rawReminder == null ? null : _utc(rawReminder),
    );
  }

  Map<String, Object?> toJson() => <String, Object?>{
    'id': id,
    'aiAccountId': aiAccountId,
    'conversationId': conversationId,
    'kind': kind.wire,
    'text': text,
    'quote': quote,
    'sourceMessageIds': sourceMessageIds,
    'status': status.wire,
    'revision': revision,
    'boardRevision': boardRevision,
    'dueAt': dueAt?.toUtc().toIso8601String(),
    'utcOffsetMinutes': utcOffsetMinutes,
    'createdAt': createdAt.toUtc().toIso8601String(),
    'updatedAt': updatedAt.toUtc().toIso8601String(),
    'decidedAt': decidedAt?.toUtc().toIso8601String(),
    'proposalExpiresAt': proposalExpiresAt?.toUtc().toIso8601String(),
    'upgradedCommitmentId': upgradedCommitmentId,
    'reminderDeliveredAt': reminderDeliveredAt?.toUtc().toIso8601String(),
  };

  static DateTime _utc(Object? raw) {
    final parsed = DateTime.tryParse(raw as String);
    if (parsed == null || !parsed.isUtc) {
      throw const FormatException('便利贴时间无效');
    }
    return parsed;
  }
}

/// 目标板一页（items 与当前 boardRevision 原子一致）。
final class StickyBoardSnapshot {
  const StickyBoardSnapshot({
    required this.items,
    required this.boardRevision,
  });

  final List<StickyNote> items;
  final int boardRevision;
}

/// 一键清空回执；operation 重放时 applied 仍为首次结果。
final class StickyClearResult {
  const StickyClearResult({
    required this.clearedCount,
    required this.boardRevision,
    required this.applied,
  });

  final int clearedCount;
  final int boardRevision;
  final bool applied;

  static StickyClearResult fromJson(Object? value) {
    if (value is! Map ||
        value.length != 3 ||
        value['clearedCount'] is! int ||
        value['boardRevision'] is! int ||
        value['applied'] is! bool) {
      throw const FormatException('便利贴清空响应无效');
    }
    final count = value['clearedCount'] as int;
    final revision = value['boardRevision'] as int;
    if (count < 0 || revision < 0) {
      throw const FormatException('便利贴清空响应无效');
    }
    return StickyClearResult(
      clearedCount: count,
      boardRevision: revision,
      applied: value['applied'] as bool,
    );
  }
}

/// 升级回执：只生成 FR-53 candidate，绝不直接成为 confirmed 约定。
final class StickyUpgradeResult {
  const StickyUpgradeResult({
    required this.note,
    required this.commitment,
    required this.boardRevision,
  });

  final StickyNote note;
  final Commitment commitment;
  final int boardRevision;
}

/// 决定审批动作。
enum StickyDecision {
  approve('approve'),
  reject('reject');

  const StickyDecision(this.wire);

  final String wire;
}

/// The two host operations the offline board needs. Keeping them on a small
/// interface lets the encrypted repository use a deterministic fake without a
/// live socket; every other mutation stays a one-shot [StickyApi] call.
abstract interface class StickyGateway {
  Future<StickyBoardSnapshot> list(
    String aiId, {
    StickyListStatus status = StickyListStatus.confirmed,
    int limit = 100,
  });

  Future<StickyClearResult> clear(
    String aiId, {
    required int expectedBoardRevision,
    required String clientOperationId,
  });
}

/// The online-only convenience writes used by the target board. Offline the
/// page disables these; no approval, due edit or upgrade is ever queued.
abstract interface class StickyActions {
  Future<StickyNote> setDue(
    String aiId,
    String noteId, {
    required int expectedRevision,
    DateTime? dueAt,
    int? utcOffsetMinutes,
  });

  Future<StickyUpgradeResult> upgrade(
    String aiId,
    String noteId, {
    required int expectedRevision,
  });

  Future<List<StickyNote>> reminders(String aiId);

  Future<StickyNote> ackReminder(
    String aiId,
    String noteId, {
    required int expectedRevision,
  });
}

/// 严格访问宿主 CR-12 路由。
final class StickyApi implements StickyGateway, StickyActions {
  StickyApi(this.connection);

  final HostConnection connection;

  static final RegExp _operationPattern = RegExp(r'^[A-Za-z0-9_-]{1,64}$');

  // Shared protocol constants only; the client never invents sticky paths.
  static const String _notesPath = Routes.aiStickyNotes;
  static const String _notePath = Routes.aiStickyNote;
  static const String _decisionPath = Routes.aiStickyNoteDecision;
  static const String _upgradePath = Routes.aiStickyNoteUpgrade;
  static const String _remindersPath = Routes.aiStickyNoteReminders;
  static const String _reminderAckPath = Routes.aiStickyNoteReminderAck;

  @override
  Future<StickyBoardSnapshot> list(
    String aiId, {
    StickyListStatus status = StickyListStatus.confirmed,
    int limit = 100,
  }) async {
    final path = _aiPath(_notesPath, aiId);
    if (limit < 1 || limit > 100) {
      throw const FormatException('便利贴数量须为1–100');
    }
    final json = await _request(
      'GET',
      path,
      query: {'status': status.wire, 'limit': '$limit'},
    );
    if (json.length != 2 ||
        json['items'] is! List ||
        json['boardRevision'] is! int) {
      throw const FormatException('便利贴列表响应无效');
    }
    final rawItems = json['items'] as List;
    final boardRevision = json['boardRevision'] as int;
    if (boardRevision < 0 || rawItems.length > 100) {
      throw const FormatException('便利贴列表响应无效');
    }
    final items = <StickyNote>[];
    for (final raw in rawItems) {
      final note = StickyNote.fromJson(raw);
      if (note.aiAccountId != aiId || note.boardRevision != boardRevision) {
        throw const FormatException('便利贴列表归属无效');
      }
      items.add(note);
    }
    return StickyBoardSnapshot(
      items: List<StickyNote>.unmodifiable(items),
      boardRevision: boardRevision,
    );
  }

  Future<StickyNote> decide(
    String aiId,
    String noteId, {
    required StickyDecision decision,
  }) async {
    final json = await _request(
      'POST',
      _aiPath(
        _decisionPath,
        aiId,
        noteId: _noteId(noteId),
      ),
      body: {'decision': decision.wire},
    );
    return _receiptNote(json, aiId);
  }

  @override
  Future<StickyNote> setDue(
    String aiId,
    String noteId, {
    required int expectedRevision,
    DateTime? dueAt,
    int? utcOffsetMinutes,
  }) async {
    if (expectedRevision < 1) {
      throw const FormatException('便利贴修订号无效');
    }
    if ((dueAt == null) != (utcOffsetMinutes == null)) {
      throw const FormatException('到期时间与时区必须同时设置或同时清除');
    }
    if (utcOffsetMinutes != null &&
        (utcOffsetMinutes < StickyNote.minUtcOffsetMinutes ||
            utcOffsetMinutes > StickyNote.maxUtcOffsetMinutes)) {
      throw const FormatException('便利贴时区无效');
    }
    final json = await _request(
      'PATCH',
      _aiPath(_notePath, aiId, noteId: _noteId(noteId)),
      body: {
        'expectedRevision': expectedRevision,
        'dueAt': dueAt?.toUtc().toIso8601String(),
        'utcOffsetMinutes': utcOffsetMinutes,
      },
    );
    return _receiptNote(json, aiId);
  }

  @override
  Future<StickyClearResult> clear(
    String aiId, {
    required int expectedBoardRevision,
    required String clientOperationId,
  }) async {
    if (expectedBoardRevision < 0 ||
        !_operationPattern.hasMatch(clientOperationId)) {
      throw const FormatException('便利贴清空参数无效');
    }
    final json = await _request(
      'DELETE',
      _aiPath(_notesPath, aiId),
      body: {
        'expectedBoardRevision': expectedBoardRevision,
        'clientOperationId': clientOperationId,
      },
    );
    return StickyClearResult.fromJson(json);
  }

  @override
  Future<StickyUpgradeResult> upgrade(
    String aiId,
    String noteId, {
    required int expectedRevision,
  }) async {
    if (expectedRevision < 1) {
      throw const FormatException('便利贴修订号无效');
    }
    final json = await _request(
      'POST',
      _aiPath(_upgradePath, aiId, noteId: _noteId(noteId)),
      body: {'expectedRevision': expectedRevision},
    );
    if (json.length != 3 ||
        json['commitment'] is! Map ||
        json['boardRevision'] is! int) {
      throw const FormatException('便利贴升级响应无效');
    }
    final note = _receiptNote(json, aiId, envelopeLength: 3);
    final commitment = Commitment.fromJson(json['commitment']);
    final boardRevision = json['boardRevision'] as int;
    if (boardRevision < 0 ||
        note.status != StickyStatus.upgraded ||
        commitment.status != 'candidate' ||
        commitment.id != note.upgradedCommitmentId ||
        commitment.title != note.text ||
        note.dueAt == null ||
        !commitment.startsAt.isAtSameMomentAs(note.dueAt!)) {
      throw const FormatException('便利贴升级响应不一致');
    }
    return StickyUpgradeResult(
      note: note,
      commitment: commitment,
      boardRevision: boardRevision,
    );
  }

  @override
  Future<List<StickyNote>> reminders(String aiId) async {
    final json = await _request('GET', _aiPath(_remindersPath, aiId));
    if (json.length != 1 || json['items'] is! List) {
      throw const FormatException('便利贴提醒响应无效');
    }
    final raw = json['items'] as List;
    if (raw.length > 50) throw const FormatException('便利贴提醒过多');
    final items = <StickyNote>[];
    DateTime? previous;
    for (final row in raw) {
      final note = StickyNote.fromJson(row);
      if (note.aiAccountId != aiId ||
          !note.confirmed ||
          note.dueAt == null ||
          note.reminderDeliveredAt != null) {
        throw const FormatException('便利贴提醒状态无效');
      }
      if (previous != null && note.dueAt!.isBefore(previous)) {
        throw const FormatException('便利贴提醒顺序无效');
      }
      previous = note.dueAt;
      items.add(note);
    }
    return List<StickyNote>.unmodifiable(items);
  }

  @override
  Future<StickyNote> ackReminder(
    String aiId,
    String noteId, {
    required int expectedRevision,
  }) async {
    if (expectedRevision < 1) {
      throw const FormatException('便利贴修订号无效');
    }
    final json = await _request(
      'POST',
      _aiPath(_reminderAckPath, aiId, noteId: _noteId(noteId)),
      body: {'expectedRevision': expectedRevision},
    );
    return _receiptNote(json, aiId);
  }

  StickyNote _receiptNote(
    Map<String, Object?> json,
    String aiId, {
    int envelopeLength = 2,
  }) {
    if (json.length != envelopeLength ||
        json['note'] is! Map ||
        json['boardRevision'] is! int) {
      throw const FormatException('便利贴操作响应无效');
    }
    final note = StickyNote.fromJson(json['note']);
    final boardRevision = json['boardRevision'] as int;
    if (note.aiAccountId != aiId ||
        boardRevision < 0 ||
        note.boardRevision != boardRevision) {
      throw const FormatException('便利贴操作响应不一致');
    }
    return note;
  }

  String _noteId(String noteId) {
    try {
      return validateId(noteId, kind: 'sticky');
    } on FormatException {
      throw const FormatException('便利贴标识无效');
    }
  }

  String _aiPath(
    String pattern,
    String aiId, {
    String? noteId,
  }) {
    final String ai;
    try {
      ai = validateId(aiId, kind: 'ai');
    } on FormatException {
      throw const FormatException('便利贴 AI 标识无效');
    }
    var path = pattern.replaceFirst('{aiId}', Uri.encodeComponent(ai));
    if (noteId != null) {
      path = path.replaceFirst('{noteId}', Uri.encodeComponent(noteId));
    }
    return path;
  }

  Future<Map<String, Object?>> _request(
    String method,
    String path, {
    Map<String, Object?>? body,
    Map<String, String>? query,
  }) async {
    try {
      final json = await connection.request(
        method,
        path,
        body: body,
        query: query,
        retryAuthentication: false,
      );
      return json;
    } on HostRequestException {
      rethrow;
    } on FormatException {
      throw const FormatException('便利贴响应无效');
    } on SocketException {
      throw const HostRequestException(
        Failure(FailureCode.unavailable, '宿主暂不可用'),
      );
    } on HttpException {
      throw const HostRequestException(
        Failure(FailureCode.unavailable, '宿主暂不可用'),
      );
    } on TimeoutException {
      throw const HostRequestException(
        Failure(FailureCode.unavailable, '宿主暂不可用'),
      );
    }
  }
}