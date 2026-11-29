import 'dart:convert';

import 'package:jingyu_client_kit/jingyu_client_kit.dart';

/// 记忆与陪伴页面的本机只读缓存（Android 上沿用 Keystore 加密的
/// [ClientPersistence]；Windows 为文件适配器）。
///
/// 只缓存宿主成功返回的 GET 响应原文；缓存按「接口路径」区分 AI 与子域。
/// 离线时页面展示上次读取的缓存并明确标注"离线缓存"，写操作仍然只在连上
/// 宿主后发起。
class CompanionCache {
  CompanionCache(this.storage);

  final ClientPersistence storage;
  static const String prefix = 'companion.cache.';

  Future<void> write(String path, Map<String, Object?> json) async {
    final current = await storage.read();
    final snapshot = Map<String, Object?>.from(current ?? const {});
    snapshot[prefix + path] = <String, Object?>{
      'at': DateTime.now().toUtc().toIso8601String(),
      'json': json,
    };
    await storage.write(snapshot);
  }

  Future<Map<String, Object?>?> read(String path) async {
    try {
      final snapshot = await storage.read();
      if (snapshot == null) return null;
      final raw = snapshot[prefix + path];
      if (raw is! Map) return null;
      final json = raw['json'];
      if (json is! Map) return null;
      return json.cast<String, Object?>();
    } on FormatException {
      return null;
    }
  }

  Future<DateTime?> cachedAt(String path) async {
    try {
      final snapshot = await storage.read();
      if (snapshot == null) return null;
      final raw = snapshot[prefix + path];
      if (raw is! Map || raw['at'] is! String) return null;
      return DateTime.parse(raw['at'] as String);
    } on FormatException {
      return null;
    }
  }
}

/// 判断一个路径是否属于「记忆与陪伴」的可缓存 GET 接口。
bool isCompanionCacheablePath(String path) =>
    RegExp(
      r'^/api/v1/ai-profiles/[^/]+/(about-me|about-me/history|diary|commitments|commitments/reminders|proposal-inbox)$',
    ).hasMatch(path);

/// 供调试日志使用：把缓存对象编码为可读 JSON（绝不含密钥）。
String debugEncodeCompanionCache(Object? value) => jsonEncode(value);