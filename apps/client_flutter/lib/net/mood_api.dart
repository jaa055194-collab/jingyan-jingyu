/// CR-04 情绪天气（mood weather）客户端访问层。
///
/// 严格解析宿主镜像（`apps/host/lib/src/creative/mood/mood_service.dart`）：
/// 只回显宿主回执的天气/来源/日键/时间，客户端不推断聊天情绪、不生成天气、
/// 不缓存跨会话数据。每次读取或写入至多发出一次请求（不自动续期重放、不自动
/// 重试）；用户显式重试才会再次请求。
library;

import 'dart:async';
import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

import 'host_connection.dart';

/// 宿主记录的一方当日天气。
///
/// `subject` 只可能是 `owner` / `ai`；`source` 只可能是 `manual`（本端手选）、
/// `inferred`（宿主侧完成的聊天情绪推断）或 `life_engine`（可信生活引擎写入）。
/// 本客户端不产生后两者。
final class MoodEntry {
  const MoodEntry({
    required this.subject,
    required this.weather,
    required this.source,
    required this.dayKey,
    required this.updatedAt,
  });

  final String subject;
  final String weather;
  final String source;

  /// 宿主按客户端 UTC offset 计算出的日键（`yyyy-mm-dd`）。
  final String dayKey;

  /// 宿主写入时间（UTC）。
  final DateTime updatedAt;

  static const Set<String> subjects = {'owner', 'ai'};
  static const Set<String> sources = {'manual', 'inferred', 'life_engine'};

  /// 中文标签；[weather] 已通过 [MoodApi.weatherKinds] 校验，因此标签必然存在。
  String get weatherLabel => MoodApi.weatherLabels[weather]!;

  static const Set<String> _fields = {
    'subject',
    'weather',
    'source',
    'dayKey',
    'updatedAt',
  };

  factory MoodEntry.fromJson(Object? value) {
    if (value is! Map ||
        value.length != _fields.length ||
        value.keys.any((key) => !_fields.contains(key))) {
      throw const FormatException('情绪天气条目响应无效');
    }
    final subject = value['subject'];
    final weather = value['weather'];
    final source = value['source'];
    final dayKey = value['dayKey'];
    final updatedAt = value['updatedAt'];
    if (subject is! String ||
        !subjects.contains(subject) ||
        weather is! String ||
        !MoodApi.weatherKinds.contains(weather) ||
        source is! String ||
        !sources.contains(source) ||
        dayKey is! String ||
        !MoodApi._isDayKey(dayKey) ||
        updatedAt is! String) {
      throw const FormatException('情绪天气条目响应无效');
    }
    final parsed = DateTime.tryParse(updatedAt);
    // 宿主写的是 `toUtc().toIso8601String()`（带 Z）。Dart 会把 +08:00 归一成
    // UTC，单看 isUtc 不够严格，这里同时要求字面量以 Z 结尾。
    if (parsed == null || !parsed.isUtc || !updatedAt.endsWith('Z')) {
      throw const FormatException('情绪天气时间无效');
    }
    return MoodEntry(
      subject: subject,
      weather: weather,
      source: source,
      dayKey: dayKey,
      updatedAt: parsed,
    );
  }
}

/// 双方今日天气；情绪天气关闭时两方均为 null。
final class MoodToday {
  const MoodToday({
    required this.enabled,
    required this.dayKey,
    this.owner,
    this.ai,
  });

  final bool enabled;
  final String dayKey;
  final MoodEntry? owner;
  final MoodEntry? ai;

  factory MoodToday.fromJson(Object? value) {
    const fields = {'enabled', 'dayKey', 'owner', 'ai'};
    if (value is! Map ||
        value.length != fields.length ||
        value.keys.any((key) => !fields.contains(key))) {
      throw const FormatException('今日情绪天气响应无效');
    }
    final enabled = value['enabled'];
    final dayKey = value['dayKey'];
    final rawOwner = value['owner'];
    final rawAi = value['ai'];
    if (enabled is! bool || dayKey is! String || !MoodApi._isDayKey(dayKey)) {
      throw const FormatException('今日情绪天气响应无效');
    }
    MoodEntry? parse(String expectedSubject, Object? raw) {
      if (raw == null) return null;
      final entry = MoodEntry.fromJson(raw);
      if (entry.subject != expectedSubject || entry.dayKey != dayKey) {
        throw const FormatException('今日情绪天气响应无效');
      }
      return entry;
    }

    final owner = parse('owner', rawOwner);
    final ai = parse('ai', rawAi);
    // 关闭时宿主必须明确返回 null；若带着旧数据则视为无效响应，不展示。
    if (!enabled && (owner != null || ai != null)) {
      throw const FormatException('今日情绪天气响应无效');
    }
    return MoodToday(enabled: enabled, dayKey: dayKey, owner: owner, ai: ai);
  }
}

/// 宿主保存的情绪天气设置。默认开启卡片、默认关闭推断与关怀。
final class MoodSettings {
  const MoodSettings({
    required this.enabled,
    required this.allowInferred,
    required this.allowCare,
  });

  final bool enabled;
  final bool allowInferred;
  final bool allowCare;

  factory MoodSettings.fromJson(Object? value) {
    const fields = {'enabled', 'allowInferred', 'allowCare'};
    if (value is! Map ||
        value.length != fields.length ||
        value.keys.any((key) => !fields.contains(key))) {
      throw const FormatException('情绪天气设置响应无效');
    }
    final enabled = value['enabled'];
    final allowInferred = value['allowInferred'];
    final allowCare = value['allowCare'];
    if (enabled is! bool || allowInferred is! bool || allowCare is! bool) {
      throw const FormatException('情绪天气设置响应无效');
    }
    return MoodSettings(
      enabled: enabled,
      allowInferred: allowInferred,
      allowCare: allowCare,
    );
  }
}

/// Typed access to the host mood-weather routes.
///
/// The route parameter is the owner's AI **account** id (the host resolves
/// ownership from the authenticated principal, never from this path).
final class MoodApi {
  MoodApi(this.connection);

  final HostConnection connection;

  /// 宿主 `MoodService.weatherKinds`；顺序即界面选择顺序。
  static const List<String> weatherKinds = [
    'sunny',
    'cloudy',
    'rainy',
    'stormy',
    'snowy',
    'windy',
  ];

  /// 天气中文标签（晴 / 多云 / 雨 / 暴雨 / 雪 / 风）。
  static const Map<String, String> weatherLabels = {
    'sunny': '晴',
    'cloudy': '多云',
    'rainy': '雨',
    'stormy': '暴雨',
    'snowy': '雪',
    'windy': '风',
  };

  /// 与宿主 `MoodService` 相同的 UTC offset 接受范围。
  static const int minUtcOffsetMinutes = -720;
  static const int maxUtcOffsetMinutes = 840;

  /// 已校验的天气值对应的中文标签；未知值返回 null（不展示、不猜）。
  static String? weatherLabel(String weather) => weatherLabels[weather];

  /// 双方今日天气。`utcOffsetMinutes` 由设备当前时区显式提供，宿主据此算日键。
  Future<MoodToday> today({
    required String aiAccountId,
    required int utcOffsetMinutes,
  }) async {
    final ai = _aiAccountId(aiAccountId);
    _checkedOffset(utcOffsetMinutes);
    return _guarded(
      () async => MoodToday.fromJson(
        await _request(
          'GET',
          _todayPath(ai),
          query: {'utcOffsetMinutes': '$utcOffsetMinutes'},
        ),
      ),
      invalidResponse: '今日天气响应无效',
    );
  }

  /// 手选本人今日天气：一次性 PUT，body 恰好 {weather, utcOffsetMinutes}。
  /// 情绪天气关闭时宿主返回 409 conflict，调用方必须先开启。
  Future<MoodEntry> setToday({
    required String aiAccountId,
    required int utcOffsetMinutes,
    required String weather,
  }) async {
    final ai = _aiAccountId(aiAccountId);
    _checkedOffset(utcOffsetMinutes);
    _checkedWeather(weather);
    return _guarded(() async {
      final entry = MoodEntry.fromJson(
        await _request(
          'PUT',
          _todayPath(ai),
          body: {'weather': weather, 'utcOffsetMinutes': utcOffsetMinutes},
        ),
      );
      if (entry.subject != 'owner' || entry.weather != weather) {
        throw const FormatException();
      }
      return entry;
    }, invalidResponse: '今日天气保存响应无效');
  }

  /// 读取本人与自己 AI 的情绪天气设置。
  Future<MoodSettings> settings({required String aiAccountId}) async {
    final ai = _aiAccountId(aiAccountId);
    return _guarded(
      () async =>
          MoodSettings.fromJson(await _request('GET', _settingsPath(ai))),
      invalidResponse: '情绪天气设置响应无效',
    );
  }

  /// 部分更新设置：只提交显式给出的字段；至少一个字段，否则在发请求前拒绝。
  Future<MoodSettings> updateSettings({
    required String aiAccountId,
    bool? enabled,
    bool? allowInferred,
    bool? allowCare,
  }) async {
    final ai = _aiAccountId(aiAccountId);
    if (enabled == null && allowInferred == null && allowCare == null) {
      throw const FormatException('情绪天气设置至少需要一项');
    }
    return _guarded(
      () async => MoodSettings.fromJson(
        await _request(
          'PUT',
          _settingsPath(ai),
          body: <String, Object?>{
            'enabled': ?enabled,
            'allowInferred': ?allowInferred,
            'allowCare': ?allowCare,
          },
        ),
      ),
      invalidResponse: '情绪天气设置响应无效',
    );
  }

  /// 所有请求都显式禁止认证续期重放：失败就是失败，由用户决定是否重试。
  Future<Map<String, Object?>> _request(
    String method,
    String path, {
    Map<String, Object?>? body,
    Map<String, String>? query,
  }) => connection.request(
    method,
    path,
    body: body,
    query: query,
    retryAuthentication: false,
  );

  Future<T> _guarded<T>(
    Future<T> Function() run, {
    required String invalidResponse,
  }) async {
    try {
      return await run();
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

  static String _aiAccountId(String raw) {
    try {
      return validateId(raw, kind: 'ai account');
    } on FormatException {
      // 不把调用方给的标识串回显到错误里。
      throw const FormatException('AI 账户标识非法');
    }
  }

  static void _checkedOffset(int value) {
    if (value < minUtcOffsetMinutes || value > maxUtcOffsetMinutes) {
      throw const FormatException('时区偏移超出范围');
    }
  }

  static void _checkedWeather(String weather) {
    if (!weatherKinds.contains(weather)) {
      throw const FormatException('天气类型非法');
    }
  }

  static bool _isDayKey(String value) =>
      _dayKeyPattern.hasMatch(value) && DateTime.tryParse(value) != null;

  static final RegExp _dayKeyPattern = RegExp(r'^\d{4}-\d{2}-\d{2}$');

  static String _todayPath(String aiAccountId) =>
      Routes.moodToday.replaceFirst('{aiId}', Uri.encodeComponent(aiAccountId));

  static String _settingsPath(String aiAccountId) => Routes.moodSettings
      .replaceFirst('{aiId}', Uri.encodeComponent(aiAccountId));
}
