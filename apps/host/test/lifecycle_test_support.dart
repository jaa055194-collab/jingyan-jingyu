/// 默认生产装配（default host）的生命周期测试辅助。
///
/// 审计第 7 节要求：A-01/A-02 必须有默认装配 + 真实 SQLite 的测试，不能只测
/// 内存替身。本文件只放测试辅助，不进入产品代码。
library;

import 'dart:convert';
import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/jingyu_host.dart';
import 'package:jingyu_host/src/storage/database.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';

const String lifecycleTestPassword = 'lifecycle-test-pass-2026';

/// 启动一个真实默认装配宿主（临时 dataDir + 真实 SQLite）。
Future<Host> buildLifecycleTestHost(
  Directory directory, {
  Clock? clock,
}) => buildHost(
  config: HostConfig(dataDir: directory.path),
  clock: clock ?? FakeClock(DateTime.utc(2026, 12, 4, 9)),
);

/// bootstrap 唯一管理员并登录；返回 (accountId, accessToken)。
Future<(AccountId, String)> bootstrapLifecycleAdmin(Host host) async {
  final admin = (await host.auth.bootstrapAdmin(
    displayName: 'Lifecycle admin',
    password: lifecycleTestPassword,
  )).value;
  final tokens = (await host.auth.login(
    admin,
    lifecycleTestPassword,
    deviceName: 'admin-device',
  )).value;
  return (admin, tokens.accessToken);
}

/// 管理员创建一个人工账号并登录；返回 (accountId, accessToken)。
Future<(AccountId, String)> createLifecycleHuman(
  Host host,
  String adminToken,
  String displayName,
) async {
  final scope = (await host.auth.scope(adminToken)).value;
  final account = (await scope.accounts.createHuman(
    displayName: displayName,
    password: lifecycleTestPassword,
  )).value;
  final tokens = (await host.auth.login(
    account,
    lifecycleTestPassword,
    deviceName: 'device-$displayName',
  )).value;
  return (account, tokens.accessToken);
}

/// 以该账号身份登录，返回 access token。
Future<String> loginLifecycleAccount(
  Host host,
  AccountId account,
  String deviceName,
) async => (await host.auth.login(
  account,
  lifecycleTestPassword,
  deviceName: deviceName,
)).value.accessToken;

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