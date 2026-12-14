/// 每 AI 只读「记忆库」投影（宿主侧）。
///
/// 只读：本服务只执行 SELECT，不写审计、不触发过期/巩固、不改任何状态。
/// 鉴权：owner-only；跨 owner 404；profile/account id 兼容且歧义 fail-closed。
/// 授权：必须存在当前有效的记忆授权（owner↔AI direct grant + 自动记忆设置
/// 开启 + 接收方快照未变）；撤权/失效一律 403，且**不返回任何条目或计数**。
/// T2 在 SQL 层排除；详情按 id 命中 T2 视为不存在（404）。
/// 列表只给 ≤80 码点 preview 且不含 text 字段；详情重新鉴权后才回正文，
/// 来源只给句柄与时间，不含原文。
library;

import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:jingyu_core/jingyu_core.dart';

import '../../storage/cipher.dart';
import '../../storage/database.dart';

/// Live grant snapshot supplied by the composition root, so this module never
/// imports another module's authorization storage.
typedef MemoryLibraryGrantResolver =
    Future<({String conversationId, int revision, String? targetToken})?>
    Function(Tx tx, {required String ownerAccountId, required String aiProfileId});

final class OwnerMemoryLibrary {
  OwnerMemoryLibrary({
    required Database database,
    required ColumnCipher cipher,
    required MemoryLibraryGrantResolver resolveGrant,
  }) : _database = database,
       _cipher = cipher,
       _resolveGrant = resolveGrant;

  final Database _database;
  final ColumnCipher _cipher;
  final MemoryLibraryGrantResolver _resolveGrant;

  static const int previewCodePoints = 80;
  static const int defaultLimit = 20;
  static const int maxLimit = 50;
  static const int recentWindowMessages = 20;
  static const int maxSources = 20;

  Future<Result<Map<String, Object?>>> context({
    required String owner,
    required String aiId,
  }) => _database.transaction((tx) async {
    final gate = await _gate(tx, owner, aiId);
    if (gate.failure != null) return Err(gate.failure!);
    final recent = await _recentMessages(tx, gate);
    final memoryBytes = await _activeMemoryBytes(
      tx,
      owner,
      gate.profile,
      _scopeKey(owner, gate.profile),
    );
    return Ok(<String, Object?>{
      'available': true,
      'tokenAccounting': 'unavailable',
      'window': 'last_${recentWindowMessages}_messages',
      'recentMessages': recent.length,
      'recentBytes': recent.fold<int>(
        0,
        (sum, item) => sum + utf8.encode(item.$2).length,
      ),
      'memoryBytes': memoryBytes,
    });
  });

  Future<Result<Map<String, Object?>>> health({
    required String owner,
    required String aiId,
  }) => _database.transaction((tx) async {
    final gate = await _gate(tx, owner, aiId);
    if (gate.failure != null) return Err(gate.failure!);
    return Ok(<String, Object?>{
      'available': true,
      'generation': gate.generation,
      'settingsRevision': gate.settings!['revision'],
      'gates': <Map<String, Object?>>[
        <String, Object?>{
          'id': 'memory_capture',
          'state': 'granted',
          'reason': 'auto_memory_enabled',
        },
        <String, Object?>{
          'id': 'memory_inject',
          'state': 'granted',
          'reason': 'recipient_snapshot_matches',
        },
        await _tableGate(tx, 'owner_semantic_memory_settings', 'semantic_ranking'),
        await _tableGate(tx, 'owner_about_me_context', 'about_me_context'),
        await _tableGate(tx, 'owner_history_context', 'history_context'),
        await _tableGate(tx, 'owner_recall_grants', 'recall'),
        await _summaryHealthGate(tx, owner, gate.profile),
      ],
    });
  });

  Future<Result<Map<String, Object?>>> memories({
    required String owner,
    required String aiId,
    String? after,
    int? limit,
  }) => _database.transaction((tx) async {
    final gate = await _gate(tx, owner, aiId);
    if (gate.failure != null) return Err(gate.failure!);
    final page = _page(after, limit, gate.generation);
    if (page.failure != null) return Err(page.failure!);
    final scope = _scopeKey(owner, gate.profile);
    final rows = await tx.query(
      '''
SELECT id,scope_key,tier,status,encrypted_body,created_at FROM encrypted_memory
WHERE owning_operator_id=? AND ai_profile_id=? AND scope_key=?
  AND tier IN ('t0','t1') AND status IN ('active','pending')
  AND (? IS NULL OR created_at < ? OR (created_at = ? AND id < ?))
ORDER BY created_at DESC, id DESC
LIMIT ?''',
      [
        owner,
        gate.profile,
        scope,
        page.afterCreatedAt,
        page.afterCreatedAt,
        page.afterCreatedAt,
        page.afterId,
        page.limit + 1,
      ],
    );
    final items = <Map<String, Object?>>[];
    var last = <String, Object?>{};
    for (final row in rows.take(page.limit)) {
      final text = _decrypt(row, owner, gate.profile);
      if (text == null) continue;
      items.add(<String, Object?>{
        'id': row['id'],
        'tier': row['tier'],
        'status': row['status'],
        'createdAt': row['created_at'],
        'preview': _preview(text),
      });
      last = <String, Object?>{'createdAt': row['created_at'], 'id': row['id']};
    }
    final hasMore = rows.length > page.limit && items.isNotEmpty;
    return Ok(<String, Object?>{
      'available': true,
      'items': items,
      'nextAfter': hasMore ? _cursor(gate.generation, last) : null,
    });
  });

  Future<Result<Map<String, Object?>>> memory({
    required String owner,
    required String aiId,
    required String id,
  }) => _database.transaction((tx) async {
    final gate = await _gate(tx, owner, aiId);
    if (gate.failure != null) return Err(gate.failure!);
    final scope = _scopeKey(owner, gate.profile);
    final row = (await tx.query(
      '''
SELECT id,scope_key,tier,status,evidence,encrypted_body,created_at
FROM encrypted_memory
WHERE id=? AND owning_operator_id=? AND ai_profile_id=? AND scope_key=?
  AND tier IN ('t0','t1') AND status IN ('active','pending')''',
      [id, owner, gate.profile, scope],
    )).singleOrNull;
    if (row == null) return err(FailureCode.notFound, 'Memory not found');
    final text = _decrypt(row, owner, gate.profile);
    if (text == null) return err(FailureCode.notFound, 'Memory not found');
    final sources = await tx.query(
      '''
SELECT ms.source_message_id AS message_id, m.sent_at AS sent_at
FROM memory_source_messages ms
JOIN messages m ON m.message_id = ms.source_message_id
WHERE ms.memory_id=? AND m.recalled_at IS NULL
ORDER BY m.sent_at DESC, m.message_id DESC
LIMIT ?''',
      [id, maxSources],
    );
    final count = (await tx.query(
      'SELECT COUNT(*) AS n FROM memory_source_messages WHERE memory_id=?',
      [id],
    )).single['n']! as int;
    return Ok(<String, Object?>{
      'available': true,
      'id': row['id'],
      'tier': row['tier'],
      'status': row['status'],
      'evidence': row['evidence'],
      'createdAt': row['created_at'],
      'text': text,
      'sourceCount': count,
      'sources': <Map<String, Object?>>[
        for (final source in sources)
          <String, Object?>{
            'messageId': source['message_id'],
            'sentAt': source['sent_at'],
          },
      ],
    });
  });

  Future<Result<Map<String, Object?>>> summaries({
    required String owner,
    required String aiId,
    String? after,
    int? limit,
  }) => _database.transaction((tx) async {
    final gate = await _gate(tx, owner, aiId);
    if (gate.failure != null) return Err(gate.failure!);
    final grant = await _summaryGrant(tx, owner, gate.profile);
    if (grant.failure != null) return Err(grant.failure!);
    final page = _summaryPage(after, limit, grant.generation);
    if (page.failure != null) return Err(page.failure!);
    final rows = await tx.query(
      '''
SELECT id,status,kind,version,source_count,omitted_turns,event_start,event_end,
source_set_hash,encrypted_body,created_at FROM conversation_summaries
WHERE owner_account_id=? AND ai_profile_id=? AND status='published'
  AND (? IS NULL OR created_at < ? OR (created_at = ? AND id < ?))
  AND NOT EXISTS (
    SELECT 1 FROM conversation_summary_sources s
    JOIN memory_source_messages ms ON ms.source_message_id = s.source_message_id
    JOIN encrypted_memory em ON em.id = ms.memory_id AND em.tier = 't2'
    WHERE s.summary_id = conversation_summaries.id)
ORDER BY created_at DESC, id DESC
LIMIT ?''',
      [
        owner,
        gate.profile,
        page.afterCreatedAt,
        page.afterCreatedAt,
        page.afterCreatedAt,
        page.afterId,
        page.limit + 1,
      ],
    );
    final items = <Map<String, Object?>>[];
    var last = <String, Object?>{};
    for (final row in rows.take(page.limit)) {
      final text = _summaryText(row, owner, gate.profile);
      if (text == null) continue;
      items.add(<String, Object?>{
        'summaryId': row['id'],
        'status': row['status'],
        'kind': row['kind'],
        'version': row['version'],
        'sourceCount': row['source_count'],
        'omittedTurns': row['omitted_turns'],
        'eventStart': row['event_start'],
        'eventEnd': row['event_end'],
        'recordedAt': row['created_at'],
        'preview': _preview(text),
      });
      last = <String, Object?>{'createdAt': row['created_at'], 'id': row['id']};
    }
    final hasMore = rows.length > page.limit && items.isNotEmpty;
    return Ok(<String, Object?>{
      'available': true,
      'items': items,
      'nextAfter': hasMore ? _summaryCursor(grant.generation, last) : null,
    });
  });

  Future<Result<Map<String, Object?>>> summary({
    required String owner,
    required String aiId,
    required String id,
  }) => _database.transaction((tx) async {
    final gate = await _gate(tx, owner, aiId);
    if (gate.failure != null) return Err(gate.failure!);
    final grant = await _summaryGrant(tx, owner, gate.profile);
    if (grant.failure != null) return Err(grant.failure!);
    final row = (await tx.query(
      '''
SELECT id,status,kind,version,template_version,source_set_hash,source_count,
omitted_turns,event_start,event_end,encrypted_body,created_at,expired_at
FROM conversation_summaries
WHERE id=? AND owner_account_id=? AND ai_profile_id=? AND status='published'
  AND NOT EXISTS (
    SELECT 1 FROM conversation_summary_sources s
    JOIN memory_source_messages ms ON ms.source_message_id = s.source_message_id
    JOIN encrypted_memory em ON em.id = ms.memory_id AND em.tier = 't2'
    WHERE s.summary_id = conversation_summaries.id)''',
      [id, owner, gate.profile],
    )).singleOrNull;
    if (row == null) return err(FailureCode.notFound, 'Summary not found');
    final text = _summaryText(row, owner, gate.profile);
    if (text == null) return err(FailureCode.notFound, 'Summary not found');
    final sources = await tx.query(
      'SELECT source_message_id, source_sent_at FROM conversation_summary_sources'
      ' WHERE summary_id=? ORDER BY position ASC',
      [id],
    );
    final count = (await tx.query(
      'SELECT COUNT(*) AS n FROM conversation_summary_sources WHERE summary_id=?',
      [id],
    )).single['n']! as int;
    return Ok(<String, Object?>{
      'available': true,
      'summaryId': row['id'],
      'status': row['status'],
      'kind': row['kind'],
      'version': row['version'],
      'templateVersion': row['template_version'],
      'sourceCount': count,
      'omittedTurns': row['omitted_turns'],
      'eventStart': row['event_start'],
      'eventEnd': row['event_end'],
      'recordedAt': row['created_at'],
      'expiredAt': row['expired_at'],
      'text': text,
      'sources': <Map<String, Object?>>[
        for (final source in sources)
          <String, Object?>{
            'messageId': source['source_message_id'],
            'sentAt': source['source_sent_at'],
          },
      ],
    });
  });

  // ---- 内部 --------------------------------------------------------------

  Future<Map<String, Object?>> _tableGate(
    Tx tx,
    String table,
    String id,
  ) async {
    final exists = (await tx.query(
      "SELECT 1 FROM sqlite_master WHERE type='table' AND name=?",
      [table],
    )).isNotEmpty;
    if (!exists) {
      return <String, Object?>{
        'id': id,
        'state': 'not_connected',
        'reason': 'table_missing',
      };
    }
    return <String, Object?>{
      'id': id,
      'state': 'not_connected',
      'reason': 'not_read_by_this_slice',
    };
  }

  Future<Map<String, Object?>> _summaryHealthGate(
    Tx tx,
    String owner,
    String profile,
  ) async {
    final installed = (await tx.query(
      "SELECT 1 FROM sqlite_master WHERE type='table' AND name='owner_summary_settings'",
    )).isNotEmpty;
    if (!installed) {
      return <String, Object?>{
        'id': 'summaries',
        'state': 'not_connected',
        'reason': 'table_missing',
      };
    }
    final row = (await tx.query(
      'SELECT enabled FROM owner_summary_settings'
      ' WHERE owner_account_id=? AND ai_profile_id=?',
      [owner, profile],
    )).singleOrNull;
    final enabled = row != null && row['enabled'] == 1;
    return <String, Object?>{
      'id': 'summaries',
      'state': enabled ? 'granted' : 'denied',
      'reason': enabled ? 'summary_enabled' : 'summary_disabled',
    };
  }

  Future<_SummaryGrant> _summaryGrant(
    Tx tx,
    String owner,
    String profile,
  ) async {
    final installed = (await tx.query(
      "SELECT 1 FROM sqlite_master WHERE type='table' AND name='owner_summary_settings'",
    )).isNotEmpty;
    if (!installed) {
      return _SummaryGrant.failed(
        const Failure(FailureCode.forbidden, 'Summaries not authorized'),
      );
    }
    final row = (await tx.query(
      'SELECT enabled FROM owner_summary_settings'
      ' WHERE owner_account_id=? AND ai_profile_id=?',
      [owner, profile],
    )).singleOrNull;
    if (row == null || row['enabled'] != 1) {
      return _SummaryGrant.failed(
        const Failure(FailureCode.forbidden, 'Summaries not authorized'),
      );
    }
    final invalidation = (await tx.query(
      'SELECT generation FROM conversation_summary_invalidation'
      ' WHERE owner_account_id=? AND ai_profile_id=?',
      [owner, profile],
    )).singleOrNull;
    return _SummaryGrant(
      generation: invalidation?['generation'] as int? ?? 0,
    );
  }

  String? _summaryText(Map<String, Object?> row, String owner, String profile) {
    final body = row['encrypted_body'];
    if (body is! String) return null;
    final aad = jsonEncode([
      'conversation-summary',
      'v1',
      owner,
      profile,
      row['id'],
      row['kind'],
      row['version'],
      row['source_set_hash'],
    ]);
    final plain = _cipher.decrypt(body, aad: aad);
    if (plain.isErr) return null;
    final text = plain.value.trim();
    return text.isEmpty ? null : text;
  }

  _Page _summaryPage(String? after, int? limit, int generation) {
    final bounded = limit ?? defaultLimit;
    if (bounded < 1 || bounded > maxLimit) {
      return _Page.failed(
        const Failure(FailureCode.invalidArgument, 'Invalid memory library limit'),
      );
    }
    if (after == null || after.isEmpty) {
      return _Page(limit: bounded, afterCreatedAt: null, afterId: null);
    }
    final Object? decoded;
    try {
      decoded = jsonDecode(utf8.decode(base64Url.decode(after)));
    } on FormatException {
      return _Page.failed(
        const Failure(FailureCode.invalidArgument, 'Invalid memory library cursor'),
      );
    }
    if (decoded is! Map ||
        decoded['g'] != generation ||
        decoded['c'] is! String ||
        decoded['i'] is! String) {
      return _Page.failed(
        const Failure(FailureCode.invalidArgument, 'Invalid memory library cursor'),
      );
    }
    return _Page(
      limit: bounded,
      afterCreatedAt: decoded['c']! as String,
      afterId: decoded['i']! as String,
    );
  }

  String _summaryCursor(int generation, Map<String, Object?> last) =>
      base64UrlEncode(
        utf8.encode(
          jsonEncode({
            'g': generation,
            'c': last['createdAt'],
            'i': last['id'],
          }),
        ),
      );

  String _scopeKey(String owner, String profile) => 'private:$profile:$owner';

  String? _decrypt(Map<String, Object?> row, String owner, String profile) {
    final body = row['encrypted_body'];
    if (body is! String) return null;
    final aad = jsonEncode([owner, profile, row['scope_key'], row['id']]);
    final plain = _cipher.decrypt(body, aad: aad);
    if (plain.isErr) return null;
    final text = plain.value.trim();
    return text.isEmpty ? null : text;
  }

  static String _preview(String text) {
    final runes = text.runes.toList(growable: false);
    if (runes.length <= previewCodePoints) return text;
    return String.fromCharCodes(runes.take(previewCodePoints));
  }

  Future<List<(String, String)>> _recentMessages(Tx tx, _Gate gate) async {
    final rows = await tx.query(
      '''
SELECT m.message_id, m.body FROM messages m
WHERE m.conversation_id=? AND m.recalled_at IS NULL AND m.kind='text'
  AND NOT EXISTS (SELECT 1 FROM message_edits e WHERE e.message_id=m.message_id)
ORDER BY m.seq DESC
LIMIT ?''',
      [gate.conversationId, recentWindowMessages],
    );
    final out = <(String, String)>[];
    for (final row in rows) {
      final body = row['body'];
      if (body is! String) continue;
      final plain = _cipher.decrypt(
        body,
        aad: 'messages:body:${row['message_id']}',
      );
      if (plain.isErr) continue;
      final Object? decoded;
      try {
        decoded = jsonDecode(plain.value);
      } on FormatException {
        continue;
      }
      if (decoded is! Map || decoded['text'] is! String) continue;
      out.add((row['message_id']! as String, decoded['text']! as String));
    }
    return out;
  }

  Future<int> _activeMemoryBytes(
    Tx tx,
    String owner,
    String profile,
    String scope,
  ) async {
    final rows = await tx.query(
      '''
SELECT id,scope_key,encrypted_body FROM encrypted_memory
WHERE owning_operator_id=? AND ai_profile_id=? AND scope_key=?
  AND tier IN ('t0','t1') AND status='active'
ORDER BY created_at DESC, id DESC
LIMIT 50''',
      [owner, profile, scope],
    );
    var bytes = 0;
    for (final row in rows) {
      final text = _decrypt(row, owner, profile);
      if (text == null) continue;
      bytes += utf8.encode(text).length;
    }
    return bytes;
  }

  Future<_Gate> _gate(Tx tx, String owner, String aiId) async {
    final resolved = await _resolve(tx, owner, aiId);
    if (resolved == null) {
      return _Gate.failed(
        const Failure(FailureCode.notFound, 'AI not found'),
      );
    }
    final grant = await _resolveGrant(
      tx,
      ownerAccountId: owner,
      aiProfileId: resolved.profile,
    );
    if (grant == null) {
      return _Gate.failed(
        const Failure(FailureCode.forbidden, 'Memory library not authorized'),
      );
    }
    final settings = (await tx.query(
      'SELECT revision,enabled,target_token FROM owner_auto_memory_settings '
      'WHERE owner_id=? AND ai_profile_id=?',
      [owner, resolved.profile],
    )).singleOrNull;
    if (settings == null ||
        settings['enabled'] != 1 ||
        settings['target_token'] == null) {
      return _Gate.failed(
        const Failure(FailureCode.forbidden, 'Memory library not authorized'),
      );
    }
    if (grant.targetToken == null ||
        grant.targetToken != settings['target_token']) {
      return _Gate.failed(
        const Failure(FailureCode.forbidden, 'Memory library not authorized'),
      );
    }
    final generation = sha256
        .convert(
          utf8.encode(
            jsonEncode([
              'memory-library:v1',
              owner,
              resolved.profile,
              grant.revision,
              settings['revision'],
              settings['target_token'],
            ]),
          ),
        )
        .toString()
        .substring(0, 32);
    return _Gate(
      profile: resolved.profile,
      conversationId: grant.conversationId,
      settings: settings,
      generation: generation,
    );
  }

  Future<({String profile, String account})?> _resolve(
    Tx tx,
    String owner,
    String aiId,
  ) async {
    final rows = await tx.query(
      '''
SELECT p.id AS profile, p.account_id AS account FROM ai_profile p
JOIN account a ON a.id=p.account_id AND a.kind='ai' AND a.disabled=0
JOIN ai_operator o ON o.ai_id=a.id AND o.operator_id=?
JOIN account h ON h.id=o.operator_id AND h.kind='human' AND h.disabled=0
WHERE p.id=? OR p.account_id=?''',
      [owner, aiId, aiId],
    );
    if (rows.length != 1) return null;
    return (
      profile: rows.single['profile']! as String,
      account: rows.single['account']! as String,
    );
  }

  _Page _page(String? after, int? limit, String generation) {
    final bounded = limit ?? defaultLimit;
    if (bounded < 1 || bounded > maxLimit) {
      return _Page.failed(
        const Failure(FailureCode.invalidArgument, 'Invalid memory library limit'),
      );
    }
    if (after == null || after.isEmpty) {
      return _Page(limit: bounded, afterCreatedAt: null, afterId: null);
    }
    final Object? decoded;
    try {
      decoded = jsonDecode(utf8.decode(base64Url.decode(after)));
    } on FormatException {
      return _Page.failed(
        const Failure(FailureCode.invalidArgument, 'Invalid memory library cursor'),
      );
    }
    if (decoded is! Map ||
        decoded['g'] != generation ||
        decoded['c'] is! String ||
        decoded['i'] is! String) {
      return _Page.failed(
        const Failure(FailureCode.invalidArgument, 'Invalid memory library cursor'),
      );
    }
    return _Page(
      limit: bounded,
      afterCreatedAt: decoded['c']! as String,
      afterId: decoded['i']! as String,
    );
  }

  String _cursor(String generation, Map<String, Object?> last) => base64UrlEncode(
    utf8.encode(
      jsonEncode({
        'g': generation,
        'c': last['createdAt'],
        'i': last['id'],
      }),
    ),
  );
}

final class _Gate {
  const _Gate({
    required this.profile,
    required this.conversationId,
    required this.settings,
    required this.generation,
  }) : failure = null;

  const _Gate.failed(Failure failure)
    : profile = '',
      conversationId = '',
      settings = null,
      generation = '',
      failure = failure;

  final String profile;
  final String conversationId;
  final Map<String, Object?>? settings;
  final String generation;
  final Failure? failure;
}

final class _Page {
  const _Page({
    required this.limit,
    required this.afterCreatedAt,
    required this.afterId,
  }) : failure = null;

  const _Page.failed(Failure failure)
    : limit = 0,
      afterCreatedAt = null,
      afterId = null,
      failure = failure;

  final int limit;
  final String? afterCreatedAt;
  final String? afterId;
  final Failure? failure;
}

final class _SummaryGrant {
  const _SummaryGrant({required this.generation}) : failure = null;

  const _SummaryGrant.failed(Failure failure)
    : generation = 0,
      failure = failure;

  final int generation;
  final Failure? failure;
}
