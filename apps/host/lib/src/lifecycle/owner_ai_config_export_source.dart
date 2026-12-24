/// R3/E1（Q2）：非密钥 AI 配置导出源（`ai_config.json`）。
///
/// 白名单范围（GPT 口径）：
/// * `providers`：id、name、清洗后的 base_url（去掉 userinfo/query/fragment）、
///   enabled、capabilities；`model_provider_catalog` 的 models/features。
/// * `model_bindings` + `model_binding_params`：ai_profile_id、capability、
///   provider_id、model 与生成参数（temperature/top_p/thinking/json_mode/
///   max_tokens/timeout_ms）。
/// * 绝不导出：encrypted_key、key_mask、认证头、带凭据的 URL、用量账本、预留、
///   授权、设备路径与 T2。含密钥 provider 以 `requiresCredential=true`、
///   `credentialState='placeholder'` 导出，导入后默认禁用（PR2）。
library;

import 'dart:convert';

import '../storage/database.dart';

/// 非密钥 AI 配置导出源。
abstract interface class AiConfigExportSource {
  Future<Map<String, Object?>> aiConfig(String ownerAccountId);
}

/// 清洗 provider 端点：去掉用户信息、查询串与片段，只保留 scheme/host/port/path。
/// 非 http(s) 或无法解析的端点返回 null（调用方以 `endpointOmitted` 标记）。
String? sanitizeProviderEndpoint(String raw) {
  final uri = Uri.tryParse(raw);
  if (uri == null) return null;
  if (uri.scheme != 'http' && uri.scheme != 'https') return null;
  if (uri.host.isEmpty) return null;
  return Uri(
    scheme: uri.scheme,
    host: uri.host,
    port: uri.hasPort ? uri.port : null,
    path: uri.path,
  ).toString();
}

List<Object?> _jsonArray(Object? raw) {
  if (raw is! String || raw.isEmpty) return const [];
  try {
    final decoded = jsonDecode(raw);
    if (decoded is List) return decoded;
  } on FormatException {
    // 目录列损坏时按空目录导出，不阻断账号导出（manifest 只声明白名单内容）。
  }
  return const [];
}

class OwnerAiConfigExportSource implements AiConfigExportSource {
  OwnerAiConfigExportSource({required Database database})
    : _database = database;

  final Database _database;

  @override
  Future<Map<String, Object?>> aiConfig(String ownerAccountId) async {
    final providerRows = await _database.query(
      'SELECT id, name, base_url, enabled, capabilities FROM providers '
      'WHERE owner_id = ? ORDER BY id',
      [ownerAccountId],
    );
    final catalogRows = await _database.query(
      'SELECT provider_id, models, features FROM model_provider_catalog '
      'WHERE owner_id = ? ORDER BY provider_id',
      [ownerAccountId],
    );
    final catalog = <String, Map<String, Object?>>{
      for (final row in catalogRows)
        row['provider_id']! as String: <String, Object?>{
          'models': _jsonArray(row['models']),
          'features': _jsonArray(row['features']),
        },
    };
    final providers = <Map<String, Object?>>[];
    for (final row in providerRows) {
      final id = row['id']! as String;
      final provider = <String, Object?>{
        'id': id,
        'name': row['name']! as String,
        'enabled': (row['enabled'] as num?) == 1,
        'capabilities': _jsonArray(row['capabilities']),
        // 含密钥 provider 的占位语义：不带密文/掩码，导入侧必须重新填密钥并默认禁用。
        'requiresCredential': true,
        'credentialState': 'placeholder',
      };
      final endpoint = sanitizeProviderEndpoint(row['base_url']! as String);
      if (endpoint != null) {
        provider['baseUrl'] = endpoint;
      } else {
        provider['endpointOmitted'] = true;
      }
      final entry = catalog[id];
      if (entry != null) provider['catalog'] = entry;
      providers.add(provider);
    }

    final bindingRows = await _database.query(
      '''
SELECT b.ai_profile_id, b.capability, b.provider_id, b.model,
       p.temperature, p.top_p, p.thinking, p.json_mode, p.max_tokens, p.timeout_ms
FROM model_bindings b
LEFT JOIN model_binding_params p
  ON p.owner_id = b.owner_id AND p.ai_profile_id = b.ai_profile_id
 AND p.capability = b.capability
WHERE b.owner_id = ?
ORDER BY b.ai_profile_id, b.capability''',
      [ownerAccountId],
    );
    final bindings = <Map<String, Object?>>[
      for (final row in bindingRows)
        <String, Object?>{
          'aiProfileId': row['ai_profile_id']! as String,
          'capability': row['capability']! as String,
          'providerId': row['provider_id']! as String,
          'model': row['model']! as String,
          'params': <String, Object?>{
            if (row['temperature'] != null) 'temperature': row['temperature'],
            if (row['top_p'] != null) 'topP': row['top_p'],
            if (row['thinking'] != null) 'thinking': row['thinking'],
            if (row['json_mode'] != null) 'jsonMode': row['json_mode'],
            if (row['max_tokens'] != null) 'maxTokens': row['max_tokens'],
            if (row['timeout_ms'] != null) 'timeoutMs': row['timeout_ms'],
          },
        },
    ];
    return <String, Object?>{'providers': providers, 'bindings': bindings};
  }
}
