import 'dart:async';
import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import 'host_connection.dart';

/// 宿主返回的一条群日历事件（CONTRACT §3.6）。
///
/// [startsAt]/[endsAt] 一律是 UTC 时刻；展示时按本机时区换算，绝不改写宿主的
/// 权威时间。[utcOffsetMinutes] 是创建者当时声明的时区偏移。
class GroupCalendarEvent {
  const GroupCalendarEvent({
    required this.id,
    required this.conversationId,
    required this.creatorId,
    required this.title,
    required this.startsAt,
    required this.utcOffsetMinutes,
    required this.createdAt,
    this.note,
    this.endsAt,
    this.sourceCommitmentId,
  });

  final String id;
  final String conversationId;
  final String creatorId;
  final String title;
  final String? note;
  final DateTime startsAt;
  final DateTime? endsAt;
  final int utcOffsetMinutes;
  final String? sourceCommitmentId;
  final DateTime createdAt;

  static const int maxTitleLength = 200;
  static const int maxNoteLength = 2000;
  static const int maxDurationDays = 30;
  static const int minUtcOffsetMinutes = -720;
  static const int maxUtcOffsetMinutes = 840;

  static const Set<String> _keys = {
    'id',
    'conversationId',
    'creatorId',
    'title',
    'note',
    'startsAt',
    'endsAt',
    'utcOffsetMinutes',
    'sourceCommitmentId',
    'createdAt',
  };

  factory GroupCalendarEvent.fromJson(Map<String, Object?> json) {
    if (json.keys.any((key) => !_keys.contains(key))) {
      throw const FormatException('群日历事件响应无效');
    }
    final id = json['id'];
    final conversationId = json['conversationId'];
    final creatorId = json['creatorId'];
    final title = json['title'];
    final startsAt = json['startsAt'];
    final endsAt = json['endsAt'];
    final utcOffsetMinutes = json['utcOffsetMinutes'];
    final createdAt = json['createdAt'];
    final note = json['note'];
    final sourceCommitmentId = json['sourceCommitmentId'];
    if (id is! String ||
        conversationId is! String ||
        creatorId is! String ||
        title is! String ||
        startsAt is! String ||
        utcOffsetMinutes is! int ||
        createdAt is! String) {
      throw const FormatException('群日历事件响应无效');
    }
    final trimmedTitle = title.trim();
    if (trimmedTitle.isEmpty ||
        trimmedTitle != title ||
        trimmedTitle.length > maxTitleLength ||
        utcOffsetMinutes < minUtcOffsetMinutes ||
        utcOffsetMinutes > maxUtcOffsetMinutes) {
      throw const FormatException('群日历事件响应无效');
    }
    if (note != null) {
      if (note is! String ||
          note.trim().isEmpty ||
          note.trim() != note ||
          note.length > maxNoteLength) {
        throw const FormatException('群日历事件响应无效');
      }
    }
    if ((endsAt != null && endsAt is! String) ||
        (sourceCommitmentId != null && sourceCommitmentId is! String)) {
      throw const FormatException('群日历事件响应无效');
    }
    final parsedStart = DateTime.tryParse(startsAt);
    final parsedCreated = DateTime.tryParse(createdAt);
    final parsedEnd = endsAt is String ? DateTime.tryParse(endsAt) : null;
    if (parsedStart == null ||
        !parsedStart.isUtc ||
        parsedCreated == null ||
        !parsedCreated.isUtc ||
        (endsAt != null && (parsedEnd == null || !parsedEnd.isUtc))) {
      throw const FormatException('群日历事件响应无效');
    }
    if (parsedEnd != null && parsedEnd.isBefore(parsedStart)) {
      throw const FormatException('群日历事件响应无效');
    }
    try {
      return GroupCalendarEvent(
        id: validateId(id, kind: 'event'),
        conversationId: validateId(conversationId, kind: 'conversation'),
        creatorId: validateId(creatorId, kind: 'account'),
        title: title,
        note: note as String?,
        startsAt: parsedStart,
        endsAt: parsedEnd,
        utcOffsetMinutes: utcOffsetMinutes,
        sourceCommitmentId: sourceCommitmentId == null
            ? null
            : validateId(sourceCommitmentId as String, kind: 'commitment'),
        createdAt: parsedCreated,
      );
    } on FormatException {
      throw const FormatException('群日历事件响应无效');
    }
  }
}

/// 群日历的宿主投影读写（CONTRACT §3.6）。
///
/// 读取只拉取显式时间窗；创建/删除只在用户操作后发起并等待宿主回执。宿主
/// 仍是成员权限、时间范围与「本人已确认约定」归属的唯一判定方。
class GroupCalendarApi {
  GroupCalendarApi(this._connection);

  final HostConnection _connection;

  /// 单页上限（CONTRACT §3.2：1–50）。
  static const int maxLimit = 50;
  static const int defaultLimit = 50;

  /// 查询窗口上限（CONTRACT §3.6：≤400 天）。
  static const int maxRangeDays = 400;

  Future<List<GroupCalendarEvent>> list(
    String conversationId, {
    DateTime? from,
    DateTime? to,
    int limit = defaultLimit,
    bool retryAuthentication = true,
  }) async {
    if (limit < 1 || limit > maxLimit) {
      throw const FormatException('群日历分页参数无效');
    }
    final start = from?.toUtc();
    final end = to?.toUtc();
    if (start != null &&
        end != null &&
        (end.isBefore(start) ||
            end.difference(start) > const Duration(days: maxRangeDays))) {
      throw const FormatException('群日历查询范围无效');
    }
    final path = _conversationPath(Routes.groupCalendar, conversationId);
    final query = <String, String>{
      'limit': '$limit',
      if (start != null) 'from': start.toIso8601String(),
      if (end != null) 'to': end.toIso8601String(),
    };
    final items = await _guard('群日历列表响应无效', () async {
      final json = await _connection.request(
        'GET',
        path,
        query: query,
        retryAuthentication: retryAuthentication,
      );
      final raw = json['items'];
      if (raw is! List || json.length != 1) {
        throw const FormatException('群日历列表响应无效');
      }
      try {
        return List<GroupCalendarEvent>.unmodifiable(
          raw.map((item) {
            if (item is! Map) throw const FormatException('群日历列表响应无效');
            return GroupCalendarEvent.fromJson(item.cast<String, Object?>());
          }),
        );
      } on FormatException {
        throw const FormatException('群日历列表响应无效');
      }
    });
    final expected = validateId(conversationId, kind: 'conversation');
    if (items.any((item) => item.conversationId != expected)) {
      throw const FormatException('群日历列表响应无效');
    }
    return items;
  }

  Future<GroupCalendarEvent> create({
    required String conversationId,
    required String title,
    required DateTime startsAt,
    required int utcOffsetMinutes,
    String? note,
    DateTime? endsAt,
    String? sourceCommitmentId,
    bool retryAuthentication = true,
  }) async {
    final normalizedTitle = title.trim();
    if (normalizedTitle.isEmpty ||
        normalizedTitle.length > GroupCalendarEvent.maxTitleLength) {
      throw const FormatException('事件标题须为 1–200 个字符');
    }
    final normalizedNote = note?.trim();
    if (normalizedNote != null &&
        normalizedNote.length > GroupCalendarEvent.maxNoteLength) {
      throw const FormatException('事件备注不能超过 2000 个字符');
    }
    if (utcOffsetMinutes < GroupCalendarEvent.minUtcOffsetMinutes ||
        utcOffsetMinutes > GroupCalendarEvent.maxUtcOffsetMinutes) {
      throw const FormatException('时区偏移无效');
    }
    final start = startsAt.toUtc();
    final end = endsAt?.toUtc();
    if (end != null &&
        (end.isBefore(start) ||
            end.difference(start) >
                const Duration(days: GroupCalendarEvent.maxDurationDays))) {
      throw const FormatException('事件结束时间无效');
    }
    final path = _conversationPath(Routes.groupCalendar, conversationId);
    final event = await _guard('群日历创建响应无效', () async {
      final json = await _connection.request(
        'POST',
        path,
        body: {
          'title': normalizedTitle,
          'startsAt': start.toIso8601String(),
          'utcOffsetMinutes': utcOffsetMinutes,
          if (normalizedNote != null && normalizedNote.isNotEmpty)
            'note': normalizedNote,
          if (end != null) 'endsAt': end.toIso8601String(),
          if (sourceCommitmentId != null)
            'sourceCommitmentId': validateId(
              sourceCommitmentId,
              kind: 'commitment',
            ),
        },
        retryAuthentication: retryAuthentication,
      );
      return GroupCalendarEvent.fromJson(json);
    });
    if (event.conversationId != conversationId) {
      throw const FormatException('群日历创建响应无效');
    }
    return event;
  }

  Future<void> delete({
    required String conversationId,
    required String eventId,
    bool retryAuthentication = true,
  }) async {
    final path = _conversationPath(Routes.groupCalendarEvent, conversationId)
        .replaceFirst(
          '{eventId}',
          Uri.encodeComponent(validateId(eventId, kind: 'event')),
        );
    await _guard('群日历删除响应无效', () async {
      await _connection.request(
        'DELETE',
        path,
        retryAuthentication: retryAuthentication,
      );
    });
  }

  String _conversationPath(String route, String conversationId) {
    final id = validateId(conversationId, kind: 'conversation');
    return route.replaceFirst('{conversationId}', Uri.encodeComponent(id));
  }
}

Future<T> _guard<T>(String message, Future<T> Function() action) async {
  try {
    return await action();
  } on HostRequestException {
    rethrow;
  } on FormatException {
    throw FormatException(message);
  } on IOException {
    throw const HostRequestException(
      Failure(FailureCode.unavailable, '宿主暂不可用'),
    );
  } on TimeoutException {
    throw const HostRequestException(
      Failure(FailureCode.unavailable, '宿主暂不可用'),
    );
  }
}
