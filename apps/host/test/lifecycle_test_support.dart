/// 默认生产装配（default host）的生命周期测试辅助。
///
/// 审计第 7 节要求：A-01/A-02 必须有默认装配 + 真实 SQLite 的测试，不能只测
/// 内存替身。本文件只放测试辅助，不进入产品代码。
library;

import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:crypto/crypto.dart';
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/jingyu_host.dart';
import 'package:jingyu_host/src/storage/database.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

/// 启动一个真实默认装配宿主（临时 dataDir + 真实 SQLite）。
Future<Host> buildLifecycleTestHost(
  Directory directory, {
  Clock? clock,
}) => buildHost(
  config: HostConfig(dataDir: directory.path),
  clock: clock ?? FakeClock(DateTime.utc(2026, 12, 4, 9)),
);

/// 测试夹具账号 id / 设备 id / token 的字符集与生产一致（22 字符 base64url）。
String _secret22() =>
    base64Url.encode(List.generate(16, (_) => _random.nextInt(256)))
        .replaceAll('=', '');

final Random _random = Random.secure();
final int _neverExpires = DateTime.utc(2100).millisecondsSinceEpoch;

/// 直接播种一个"已完成注册并登录"的账号行 + 设备/refresh token 行。
///
/// 生产账号注册/登录使用 600k 轮 PBKDF2；默认宿主端到端测试需要多个账号，
/// 在共享机器（模拟器/并行任务）上每轮哈希可达数十秒，导致测试超出时限。
/// 这里绕过密码哈希但保留**真实**账号/设备表格式与会话语义：HTTP 认证中间件
/// 仍通过 `SqlAccountsStore` 校验 SHA-256 token 摘要与账号状态。
Future<(AccountId, String)> _seedSessionAccount(
  Host host, {
  required String displayName,
  required bool isAdmin,
  String? accountId,
}) async {
  final database = lifecycleDatabase(host);
  final id = accountId ?? _secret22();
  final accessToken = _secret22();
  final refreshToken = _secret22();
  final deviceId = _secret22();
  await database.execute(
    '''INSERT INTO account
       (id, display_name, kind, is_admin, disabled, password_hash,
        failed_passwords, locked_until)
       VALUES (?, ?, 'human', ?, 0, 'synthetic-seeded-password-hash', 0, 0)''',
    [id, displayName, isAdmin ? 1 : 0],
  );
  await database.execute(
    '''INSERT INTO device
       (id, account_id, device_name, access_hash, access_expires, last_used_at)
       VALUES (?, ?, ?, ?, ?, 0)''',
    [
      deviceId,
      id,
      'seed-device',
      sha256.convert(utf8.encode(accessToken)).toString(),
      _neverExpires,
    ],
  );
  await database.execute(
    '''INSERT INTO refresh_token (device_id, token_hash, expires_at)
       VALUES (?, ?, ?)''',
    [
      deviceId,
      sha256.convert(utf8.encode(refreshToken)).toString(),
      _neverExpires,
    ],
  );
  return (AccountId.parse(id), accessToken);
}

/// 播种唯一管理员会话；返回 (accountId, accessToken)。
Future<(AccountId, String)> bootstrapLifecycleAdmin(Host host) =>
    _seedSessionAccount(
      host,
      displayName: 'Lifecycle admin',
      isAdmin: true,
    );

/// 播种一个人工账号及其会话；返回 (accountId, accessToken)。
Future<(AccountId, String)> createLifecycleHuman(
  Host host,
  String adminToken,
  String displayName,
) => _seedSessionAccount(host, displayName: displayName, isAdmin: false);

/// 为已有账号再签发一个真实设备 token（重开后读回用）。
Future<String> loginLifecycleAccount(
  Host host,
  AccountId account,
  String deviceName,
) async {
  final database = lifecycleDatabase(host);
  final accessToken = _secret22();
  final refreshToken = _secret22();
  final deviceId = _secret22();
  await database.execute(
    '''INSERT INTO device
       (id, account_id, device_name, access_hash, access_expires, last_used_at)
       VALUES (?, ?, ?, ?, ?, 0)''',
    [
      deviceId,
      account.value,
      deviceName,
      sha256.convert(utf8.encode(accessToken)).toString(),
      _neverExpires,
    ],
  );
  await database.execute(
    '''INSERT INTO refresh_token (device_id, token_hash, expires_at)
       VALUES (?, ?, ?)''',
    [
      deviceId,
      sha256.convert(utf8.encode(refreshToken)).toString(),
      _neverExpires,
    ],
  );
  return accessToken;
}

/// 替换路径参数（如 `{conversationId}`）。
String lifecyclePath(String route, [Map<String, String> params = const {}]) {
  var path = route;
  for (final entry in params.entries) {
    path = path.replaceFirst('{${entry.key}}', entry.value);
  }
  return path;
}

Future<HostResponse> lifecycleGet(
  Host host,
  String path, {
  String? token,
  Map<String, String> query = const {},
}) => host.pipeline.handle(
  HostRequest(
    method: 'GET',
    path: path,
    query: query,
    headers: {
      if (token != null) 'authorization': 'Bearer $token',
    },
  ),
);

Future<HostResponse> lifecyclePost(
  Host host,
  String path, {
  String? token,
  Map<String, Object?>? body,
}) => host.pipeline.handle(
  HostRequest(
    method: 'POST',
    path: path,
    headers: {
      if (token != null) 'authorization': 'Bearer $token',
    },
    body: body,
  ),
);

Future<HostResponse> lifecycleDelete(
  Host host,
  String path, {
  String? token,
}) => host.pipeline.handle(
  HostRequest(
    method: 'DELETE',
    path: path,
    headers: {
      if (token != null) 'authorization': 'Bearer $token',
    },
  ),
);

Map<String, Object?> objectOf(Object? value) => (value as Map).cast();

/// HTTP 200 的 JSON 对象响应；否则测试失败并带上状态与响应体。
Future<Map<String, Object?>> okObject(HostResponse response) async {
  if (response.status != 200) {
    throw StateError('HTTP ${response.status}: ${response.json}');
  }
  return objectOf(response.json);
}

/// 真实 SQLite 句柄（默认装配由 StorageModule 提供）。
Database lifecycleDatabase(Host host) => host.registry.services.get<Database>();

Future<int> rowCount(
  Database database,
  String table, {
  String? where,
  List<Object?> args = const [],
}) async {
  final rows = await database.query(
    'SELECT COUNT(*) AS c FROM $table${where == null ? '' : ' WHERE $where'}',
    args,
  );
  return rows.single['c']! as int;
}

Future<int> scalarInt(
  Database database,
  String sql, [
  List<Object?> args = const [],
]) async => (await database.query(sql, args)).single.values.first! as int;

/// 当前 AI profile id（按 AI 账号查询）。
Future<String?> aiProfileIdOf(Database database, String aiAccountId) async {
  final rows = await database.query(
    'SELECT id FROM ai_profile WHERE account_id = ?',
    [aiAccountId],
  );
  return rows.isEmpty ? null : rows.single['id'] as String;
}

/// 创建群聊并返回会话 id。
Future<String> createLifecycleGroup(
  Host host,
  String token, {
  required String name,
  String historyVisibility = 'all',
}) async {
  final response = await lifecyclePost(
    host,
    Routes.conversations,
    token: token,
    body: {'name': name, 'historyVisibility': historyVisibility},
  );
  final json = await okObject(response);
  return json['id']! as String;
}

/// 在会话中发送一条文字消息并返回 messageId。
Future<String> sendLifecycleMessage(
  Host host,
  String token,
  String conversationId,
  String clientMsgId,
  String text,
) async {
  final response = await lifecyclePost(
    host,
    lifecyclePath(Routes.messages, {'conversationId': conversationId}),
    token: token,
    body: {
      'clientMsgId': clientMsgId,
      'kind': 'text',
      'body': {'text': text},
    },
  );
  final json = await okObject(response);
  return (objectOf(json['message'])['messageId'])! as String;
}

/// 把导出 bundle 改写成 `JSON` 结构，便于手工构造导入包。
Map<String, String> bundleFiles(Map<String, Object?> bundle) =>
    objectOf(bundle['files']).map((key, value) => MapEntry(key, value as String));

/// 对 [files] 全部内容重算 SHA256SUMS（测试构造"校验和正确但内容不同"的包）。
Map<String, String> resignBundle(
  Map<String, String> files, {
  required String Function(String content) sha256Hex,
}) {
  final paths = files.keys.where((path) => path != 'SHA256SUMS').toList()
    ..sort();
  return {
    ...files,
    'SHA256SUMS': paths
        .map((path) => '${sha256Hex(files[path]!)}  $path')
        .join('\n'),
  };
}

/// 把导入请求体编码为 HTTP JSON 对象。
Map<String, Object?> importBody(String mode, Map<String, String> files) => {
  'mode': mode,
  'files': files,
};

/// 便捷 JSON 编码（保留中文原文）。
String encodeJson(Object? value) => jsonEncode(value);