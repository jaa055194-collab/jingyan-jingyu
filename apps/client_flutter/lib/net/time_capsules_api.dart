import 'dart:async';
import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import 'host_connection.dart';

/// CR-02 时间胶囊客户端 API。
///
/// 严格解析、有界、错误映射；写操作（新建/取消）绝不自动重试；正文读取是一次
/// 显式用户动作（不自动重试），只有宿主回执的正文才会被展示。列表响应不含
/// 正文，客户端也不会请求未到期胶囊的正文。
class TimeCapsuleSummary {
  const TimeCapsuleSummary({
    required this.id,
    required this.aiAccountId,
    required this.openAt,
    required this.status,
    required this.createdAt,
  });

  final String id;
  final String aiAccountId;

  /// 宿主判定的开启时间（UTC）。
  final DateTime openAt;

  /// `sealed` / `delivered` / `cancelled`。
  final String status;
  final DateTime createdAt;

  static const Set<String> statuses = {'sealed', 'delivered', 'cancelled'};

  factory TimeCapsuleSummary.fromJson(Map<String, Object?> json) {
    _exact(json, const {'id', 'aiAccountId', 'openAt', 'status', 'createdAt'});
    final status = _string(json['status']);
    if (!statuses.contains(status)) throw const FormatException();
    return TimeCapsuleSummary(
      id: _id(json['id']),
      aiAccountId: _id(json['aiAccountId']),
      openAt: _utc(json['openAt']),
      status: status,
      createdAt: _utc(json['createdAt']),
    );
  }
}

/// 列表 + 服务端当前时刻（用于状态展示，避免依赖设备时钟判断到期）。
class TimeCapsuleList {
  const TimeCapsuleList({required this.capsules, required this.serverNow});
  final List<TimeCapsuleSummary> capsules;
  final DateTime serverNow;
}

/// 宿主到期后解密返回的正文。
class TimeCapsuleContent {
  const TimeCapsuleContent({
    required this.id,
    required this.content,
    required this.status,
    required this.openAt,
    this.deliveredAt,
  });
  final String id;
  final String content;
  final String status;
  final DateTime openAt;
  final DateTime? deliveredAt;

  factory TimeCapsuleContent.fromJson(Map<String, Object?> json) {
    _exact(json, const {'id', 'content', 'status', 'openAt', 'deliveredAt'});
    final status = _string(json['status']);
    if (status != 'sealed' && status != 'delivered') {
      throw const FormatException();
    }
    final deliveredAt = json['deliveredAt'];
    if (deliveredAt != null && deliveredAt is! String) {
      throw const FormatException();
    }
    final content = _string(json['content']);
    if (content.length > TimeCapsulesApi.maxContentLength ||
        content.trim().isEmpty) {
      throw const FormatException();
    }
    return TimeCapsuleContent(
      id: _id(json['id']),
      content: content,
      status: status,
      openAt: _utc(json['openAt']),
      deliveredAt: deliveredAt == null ? null : _utc(deliveredAt),
    );
  }
}

class TimeCapsulesApi {
  TimeCapsulesApi(this._connection);

  final HostConnection _connection;

  /// 与宿主服务保持一致的正文上限。
  static const int maxContentLength = 4000;

  /// 列表最多接受的条数（有界解析，宿主最多返回 100）。
  static const int maxListLength = 200;

  Future<TimeCapsuleList> list({bool retryAuthentication = true}) async {
    final json = await _read(
      Routes.timeCapsules,
      retryAuthentication: retryAuthentication,
      invalidResponse: '时间胶囊列表响应无效',
    );
    _exact(json, const {'capsules', 'now'});
    final raw = _list(json['capsules']);
    if (raw.length > maxListLength) throw const FormatException();
    return TimeCapsuleList(
      capsules: List.unmodifiable([
        for (final item in raw) TimeCapsuleSummary.fromJson(_asMap(item)),
      ]),
      serverNow: _utc(json['now']),
    );
  }

  /// 新建胶囊：一次性 POST，无自动重试；失败不重发。
  Future<TimeCapsuleSummary> create({
    required String aiAccountId,
    required String content,
    required DateTime openAt,
  }) async {
    final safeAi = _id(aiAccountId);
    if (content.length > maxContentLength || content.trim().isEmpty) {
      throw const FormatException('胶囊正文须为 1–4000 个字符');
    }
    final json = await _write(
      'POST',
      Routes.timeCapsules,
      body: {
        'aiAccountId': safeAi,
        'content': content,
        'openAt': openAt.toUtc().toIso8601String(),
      },
      invalidResponse: '时间胶囊创建响应无效',
    );
    _exact(json, const {'capsule'});
    return TimeCapsuleSummary.fromJson(_asMap(json['capsule']));
  }

  /// 取消：一次性 DELETE，无自动重试；仅宿主回执 200 才代表已取消。
  Future<void> cancel(String capsuleId) async {
    final safeId = _id(capsuleId);
    final json = await _write(
      'DELETE',
      Routes.timeCapsule.replaceFirst(
        '{capsuleId}',
        Uri.encodeComponent(safeId),
      ),
      invalidResponse: '时间胶囊取消响应无效',
    );
    _exact(json, const {'id', 'status'});
    if (_id(json['id']) != safeId || json['status'] != 'cancelled') {
      throw const FormatException('时间胶囊取消响应无效');
    }
  }

  /// 到期后显式读取正文：一次性请求，不自动重试。
  /// 未到期/已取消由宿主返回 409 conflict，调用方据此显示锁定原因。
  Future<TimeCapsuleContent> readContent(String capsuleId) async {
    final safeId = _id(capsuleId);
    final json = await _read(
      Routes.timeCapsuleContent.replaceFirst(
        '{capsuleId}',
        Uri.encodeComponent(safeId),
      ),
      retryAuthentication: false,
      invalidResponse: '时间胶囊正文响应无效',
    );
    final content = TimeCapsuleContent.fromJson(json);
    if (content.id != safeId) throw const FormatException('时间胶囊正文响应无效');
    return content;
  }

  Future<Map<String, Object?>> _read(
    String path, {
    required bool retryAuthentication,
    required String invalidResponse,
  }) async {
    try {
      return await _connection.request(
        'GET',
        path,
        retryAuthentication: retryAuthentication,
      );
    } on FormatException {
      throw FormatException(invalidResponse);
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

  Future<Map<String, Object?>> _write(
    String method,
    String path, {
    Map<String, Object?>? body,
    required String invalidResponse,
  }) async {
    try {
      return await _connection.request(
        method,
        path,
        body: body,
        retryAuthentication: false,
      );
    } on FormatException {
      throw FormatException(invalidResponse);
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

// ---- 严格、无回显的解析辅助 ----

void _exact(Map<String, Object?> json, Set<String> fields) {
  if (json.length != fields.length ||
      json.keys.any((key) => !fields.contains(key))) {
    throw const FormatException();
  }
}

Map<String, Object?> _asMap(Object? value) {
  if (value is Map<String, Object?>) return value;
  if (value is Map) return value.cast<String, Object?>();
  throw const FormatException();
}

List<Object?> _list(Object? value) {
  if (value is List) return value.cast<Object?>();
  throw const FormatException();
}

String _string(Object? value) {
  if (value is String) return value;
  throw const FormatException();
}

String _id(Object? value) {
  final text = _string(value);
  try {
    validateId(text);
  } on FormatException {
    // 不把宿主/调用方给的标识串回显到错误里。
    throw const FormatException();
  }
  return text;
}

DateTime _utc(Object? value) {
  final parsed = DateTime.tryParse(_string(value));
  if (parsed == null || !parsed.isUtc) throw const FormatException();
  return parsed;
}
