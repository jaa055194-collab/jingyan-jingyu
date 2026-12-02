/// CR-06 共同目标（每日习惯打卡）的客户端访问层。
///
/// 严格解析宿主镜像：目标正文/备注只来自宿主回执，客户端不推断 streak 或
/// 打卡日；写操作只在用户显式点击后发起一次，失败不自动重试。日期由宿主
/// 用服务端 clock + 目标创建时显式提交的 UTC offset 计算，客户端不传日期。
library;

import 'dart:async';
import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import 'host_connection.dart';

/// One day in the host's bounded recent window (`YYYY-MM-DD`).
final class GoalDay {
  const GoalDay({required this.day, required this.checked});

  final String day;
  final bool checked;

  factory GoalDay.fromJson(Object? value) {
    if (value is! Map || value.length != 2 || value['day'] is! String) {
      throw const FormatException('目标打卡日响应无效');
    }
    final day = value['day'] as String;
    if (!_dayPattern.hasMatch(day)) throw const FormatException('目标打卡日无效');
    if (value['checked'] is! bool) {
      throw const FormatException('目标打卡日状态无效');
    }
    return GoalDay(day: day, checked: value['checked'] as bool);
  }

  static final RegExp _dayPattern = RegExp(r'^\d{4}-\d{2}-\d{2}$');
}

/// A daily goal as projected by the host authority. Every derived value
/// (streaks, today state, badges) comes from the host; nothing here is local
/// bookkeeping or invented.
final class GoalSummary {
  const GoalSummary({
    required this.id,
    required this.subjectAccountId,
    required this.subjectDisplayName,
    required this.title,
    required this.utcOffsetMinutes,
    required this.createdAt,
    required this.checkDay,
    required this.checkedToday,
    required this.currentStreak,
    required this.bestStreak,
    required this.recentDays,
    this.note,
    this.archivedAt,
  });

  final String id;
  final String subjectAccountId;
  final String subjectDisplayName;
  final String title;
  final String? note;
  final int utcOffsetMinutes;
  final DateTime createdAt;
  final DateTime? archivedAt;
  final String checkDay;
  final bool checkedToday;
  final int currentStreak;
  final int bestStreak;
  final List<GoalDay> recentDays;

  bool get archived => archivedAt != null;
  bool get isDaily => true;

  /// Only the badges the server-reported current streak actually earns.
  List<int> get earnedBadges => [
    for (final threshold in badgeThresholds)
      if (currentStreak >= threshold) threshold,
  ];

  /// The 3/7/30-day thresholds shared with the host service contract.
  static const List<int> badgeThresholds = [3, 7, 30];

  static const int maxTitleLength = 100;
  static const int maxNoteLength = 500;
  static const int minUtcOffsetMinutes = -720;
  static const int maxUtcOffsetMinutes = 840;

  static const Set<String> _fields = {
    'id',
    'subjectAccountId',
    'subjectDisplayName',
    'cadence',
    'utcOffsetMinutes',
    'title',
    'note',
    'createdAt',
    'archivedAt',
    'checkDay',
    'checkedToday',
    'currentStreak',
    'bestStreak',
    'recentDays',
  };

  factory GoalSummary.fromJson(Object? value) {
    if (value is! Map ||
        value.length != _fields.length ||
        value.keys.any((key) => !_fields.contains(key))) {
      throw const FormatException('目标响应无效');
    }
    final rawId = value['id'];
    final rawSubject = value['subjectAccountId'];
    final rawDisplayName = value['subjectDisplayName'];
    final rawTitle = value['title'];
    final rawNote = value['note'];
    final rawOffset = value['utcOffsetMinutes'];
    final rawCreatedAt = value['createdAt'];
    final rawArchivedAt = value['archivedAt'];
    final rawCheckDay = value['checkDay'];
    final rawCheckedToday = value['checkedToday'];
    final rawCurrent = value['currentStreak'];
    final rawBest = value['bestStreak'];
    final rawRecent = value['recentDays'];
    if (rawId is! String ||
        rawSubject is! String ||
        rawDisplayName is! String ||
        rawTitle is! String ||
        (rawNote != null && rawNote is! String) ||
        rawOffset is! int ||
        rawCreatedAt is! String ||
        (rawArchivedAt != null && rawArchivedAt is! String) ||
        rawCheckDay is! String ||
        rawCheckedToday is! bool ||
        rawCurrent is! int ||
        rawBest is! int ||
        rawRecent is! List ||
        value['cadence'] != 'daily') {
      throw const FormatException('目标响应无效');
    }
    try {
      validateId(rawId, kind: 'goal');
      AccountId.parse(rawSubject);
      DateTime.parse(rawCreatedAt);
      if (rawArchivedAt != null) DateTime.parse(rawArchivedAt);
    } on FormatException {
      throw const FormatException('目标标识或时间无效');
    }
    final title = rawTitle.trim();
    if (title.isEmpty || title.length > maxTitleLength) {
      throw const FormatException('目标标题无效');
    }
    final note = rawNote as String?;
    if (note != null && note.length > maxNoteLength) {
      throw const FormatException('目标备注过长');
    }
    if (rawDisplayName.trim().isEmpty || rawDisplayName.length > 100) {
      throw const FormatException('目标主体名称无效');
    }
    if (rawOffset < minUtcOffsetMinutes || rawOffset > maxUtcOffsetMinutes) {
      throw const FormatException('目标时区偏移无效');
    }
    if (!GoalDay._dayPattern.hasMatch(rawCheckDay)) {
      throw const FormatException('目标打卡日无效');
    }
    if (rawCurrent < 0 || rawBest < 0) {
      throw const FormatException('目标连续天数无效');
    }
    if (rawRecent.length != 7) {
      throw const FormatException('目标最近打卡窗口无效');
    }
    final days = <GoalDay>[];
    for (final raw in rawRecent) {
      final day = GoalDay.fromJson(raw);
      if (days.isNotEmpty && days.last.day.compareTo(day.day) >= 0) {
        throw const FormatException('目标最近打卡窗口顺序无效');
      }
      days.add(day);
    }
    // The window must end at the host's check day and agree on today.
    if (days.last.day != rawCheckDay || days.last.checked != rawCheckedToday) {
      throw const FormatException('目标打卡窗口与当日状态不一致');
    }
    return GoalSummary(
      id: rawId,
      subjectAccountId: rawSubject,
      subjectDisplayName: rawDisplayName,
      title: title,
      note: note,
      utcOffsetMinutes: rawOffset,
      createdAt: DateTime.parse(rawCreatedAt),
      archivedAt: rawArchivedAt == null ? null : DateTime.parse(rawArchivedAt),
      checkDay: rawCheckDay,
      checkedToday: rawCheckedToday,
      currentStreak: rawCurrent,
      bestStreak: rawBest,
      recentDays: List<GoalDay>.unmodifiable(days),
    );
  }
}

/// Host receipt for a same-day check-in.
final class GoalCheckResult {
  const GoalCheckResult({required this.goal, required this.duplicate});
  final GoalSummary goal;

  /// True when the host already had this goal/day (idempotent repeat).
  final bool duplicate;
}

/// Host receipt for undoing today's check.
final class GoalUndoResult {
  const GoalUndoResult({required this.goal, required this.removed});
  final GoalSummary goal;

  /// False when there was no check for the host's current day.
  final bool removed;
}

/// Typed access to the host daily-goal routes.
final class GoalsApi {
  GoalsApi(this.connection);

  final HostConnection connection;

  Future<List<GoalSummary>> list() async {
    try {
      final rows = await connection.requestList('GET', Routes.goals);
      return List<GoalSummary>.unmodifiable(rows.map(GoalSummary.fromJson));
    } on FormatException {
      throw const FormatException('目标列表响应无效');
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

  /// Create one explicit daily goal. The timezone offset is submitted
  /// explicitly by the caller (the UI derives it from the device's current
  /// local offset); the host never infers it.
  Future<GoalSummary> create({
    required String subjectAccountId,
    required String title,
    String? note,
    required int utcOffsetMinutes,
  }) async {
    final String subject;
    try {
      subject = AccountId.parse(subjectAccountId).value;
    } on FormatException {
      throw const FormatException('目标主体标识非法');
    }
    final trimmed = title.trim();
    if (trimmed.isEmpty || trimmed.length > GoalSummary.maxTitleLength) {
      throw const FormatException('目标标题须为1–100个字符');
    }
    final normalizedNote = note == null || note.trim().isEmpty
        ? null
        : note.trim();
    if (normalizedNote != null &&
        normalizedNote.length > GoalSummary.maxNoteLength) {
      throw const FormatException('目标备注不能超过500个字符');
    }
    if (utcOffsetMinutes < GoalSummary.minUtcOffsetMinutes ||
        utcOffsetMinutes > GoalSummary.maxUtcOffsetMinutes) {
      throw const FormatException('时区偏移超出范围');
    }
    return _goalWrite(
      'POST',
      Routes.goals,
      body: {
        'subjectAccountId': subject,
        'title': trimmed,
        'note': normalizedNote,
        'utcOffsetMinutes': utcOffsetMinutes,
      },
    );
  }

  /// Replace title/note metadata (full metadata write; `note: null` clears it).
  Future<GoalSummary> update(
    String goalId, {
    required String title,
    String? note,
  }) async {
    final trimmed = title.trim();
    if (trimmed.isEmpty || trimmed.length > GoalSummary.maxTitleLength) {
      throw const FormatException('目标标题须为1–100个字符');
    }
    final normalizedNote = note == null || note.trim().isEmpty
        ? null
        : note.trim();
    if (normalizedNote != null &&
        normalizedNote.length > GoalSummary.maxNoteLength) {
      throw const FormatException('目标备注不能超过500个字符');
    }
    return _goalWrite(
      'PATCH',
      _goalPath(goalId),
      body: {'title': trimmed, 'note': normalizedNote},
    );
  }

  /// Explicit archive/unarchive. History stays intact on the host.
  Future<GoalSummary> setArchived(
    String goalId, {
    required bool archived,
  }) async =>
      _goalWrite('PATCH', _goalPath(goalId), body: {'archived': archived});

  /// Check in for the host-computed current day of [goalId].
  Future<GoalCheckResult> checkIn(String goalId) async {
    final path = _checksPath(goalId);
    try {
      final json = await connection.request(
        'POST',
        path,
        retryAuthentication: false,
      );
      if (json.length != 2 ||
          json['goal'] == null ||
          json['duplicate'] is! bool) {
        throw const FormatException();
      }
      return GoalCheckResult(
        goal: GoalSummary.fromJson(json['goal']),
        duplicate: json['duplicate'] as bool,
      );
    } on FormatException {
      throw const FormatException('打卡响应无效');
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

  /// Undo the host-computed current-day check for [goalId].
  Future<GoalUndoResult> undoCheck(String goalId) async {
    final path = _checksPath(goalId);
    try {
      final json = await connection.request(
        'DELETE',
        path,
        retryAuthentication: false,
      );
      if (json.length != 2 ||
          json['goal'] == null ||
          json['removed'] is! bool) {
        throw const FormatException();
      }
      return GoalUndoResult(
        goal: GoalSummary.fromJson(json['goal']),
        removed: json['removed'] as bool,
      );
    } on FormatException {
      throw const FormatException('撤销打卡响应无效');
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

  Future<GoalSummary> _goalWrite(
    String method,
    String path, {
    required Map<String, Object?> body,
  }) async {
    try {
      final json = await connection.request(
        method,
        path,
        body: body,
        retryAuthentication: false,
      );
      if (json.length != 1 || json['goal'] == null) {
        throw const FormatException();
      }
      return GoalSummary.fromJson(json['goal']);
    } on FormatException {
      throw const FormatException('目标操作响应无效');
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

  static String _goalPath(String goalId) {
    final String id;
    try {
      id = validateId(goalId, kind: 'goal');
    } on FormatException {
      throw const FormatException('目标标识非法');
    }
    return Routes.goal.replaceFirst('{goalId}', Uri.encodeComponent(id));
  }

  static String _checksPath(String goalId) {
    final String id;
    try {
      id = validateId(goalId, kind: 'goal');
    } on FormatException {
      throw const FormatException('目标标识非法');
    }
    return Routes.goalChecks.replaceFirst('{goalId}', Uri.encodeComponent(id));
  }
}
