import 'dart:convert';

import 'package:jingyu_core/jingyu_core.dart';

import '../../storage/cipher.dart';
import '../../storage/database.dart';

/// P6 read-only visibility and health projection for one AI.
///
/// Read-only: SELECT only, no audit, no expiry, no consolidation. It reports
/// the effective authorization switches with machine-readable reasons and the
/// place where each one is switched off; it never changes any switch. Layers
/// that are not delivered read as `not_connected`, never as zero.
final class OwnerVisibility {
  OwnerVisibility({required Database database, required ColumnCipher cipher})
    : _database = database,
      _cipher = cipher;

  final Database _database;
  final ColumnCipher _cipher;

  static const int recentWindowMessages = 20;

  Future<Result<Map<String, Object?>>> switches({
    required String owner,
    required String aiId,
  }) => _database.transaction((tx) async {
    final resolved = await _resolve(tx, owner, aiId);
    if (resolved == null) return err(FailureCode.notFound, 'AI not found');
    return Ok(<String, Object?>{
      'available': true,
      'switches': await _switches(tx, owner, resolved.profile),
    });
  });

  Future<Result<Map<String, Object?>>> health({
    required String owner,
    required String aiId,
  }) => _database.transaction((tx) async {
    final resolved = await _resolve(tx, owner, aiId);
    if (resolved == null) return err(FailureCode.notFound, 'AI not found');
    final gates = await _switches(tx, owner, resolved.profile);
    final conversation = (await tx.query(
      'SELECT conversation_id FROM owner_ai_direct_grants'
      ' WHERE owner_account_id=? AND ai_profile_id=? AND enabled=1',
      [owner, resolved.profile],
    )).singleOrNull;
    var recentMessages = 0;
    var recentBytes = 0;
    if (conversation != null) {
      final rows = await tx.query(
        '''SELECT m.message_id, m.body FROM messages m
WHERE m.conversation_id=? AND m.kind='text' AND m.recalled_at IS NULL
  AND NOT EXISTS (SELECT 1 FROM message_edits e WHERE e.message_id=m.message_id)
  AND NOT EXISTS (
    SELECT 1 FROM memory_source_messages ms
    JOIN encrypted_memory em ON em.id=ms.memory_id
    WHERE ms.source_message_id=m.message_id AND em.tier='t2')
ORDER BY m.seq DESC
LIMIT ?''',
        [conversation['conversation_id'], recentWindowMessages],
      );
      for (final row in rows) {
        final text = _text(row);
        if (text == null) continue;
        recentMessages++;
        recentBytes += utf8.encode(text).length;
      }
    }
    return Ok(<String, Object?>{
      'available': true,
      'tokenAccounting': 'unavailable',
      'window': 'last_${recentWindowMessages}_messages',
      'recentMessages': recentMessages,
      'recentBytes': recentBytes,
      'gates': gates,
      'unanswered': await _unanswered(tx, owner, resolved.profile),
    });
  });

  Future<Map<String, Object?>> _unanswered(
    Tx tx,
    String owner,
    String profile,
  ) async {
    if (!await _installed(tx, 'owner_noreply_items')) {
      return <String, Object?>{'available': false, 'reason': 'table_missing'};
    }
    final rows = await tx.query(
      '''SELECT source_kind,item_id,delivered_count,unanswered_streak,paused,
pause_reason,last_delivered_at,last_response_at FROM owner_noreply_items
WHERE owner_id=? AND ai_profile_id=? ORDER BY source_kind,item_id''',
      [owner, profile],
    );
    final items = <Map<String, Object?>>[
      for (final row in rows)
        <String, Object?>{
          'sourceKind': row['source_kind'],
          'itemId': row['item_id'],
          'deliveredCount': row['delivered_count'],
          'unansweredStreak': row['unanswered_streak'],
          'paused': row['paused'] == 1,
          'pauseReason': row['pause_reason'],
          'lastDeliveredAt': row['last_delivered_at'],
          'lastResponseAt': row['last_response_at'],
        },
    ];
    return <String, Object?>{
      'available': true,
      'items': items,
      'pendingItems': items
          .where((item) => (item['unansweredStreak']! as int) > 0)
          .length,
      'pausedItems': items.where((item) => item['paused'] == true).length,
    };
  }

  Future<List<Map<String, Object?>>> _switches(
    Tx tx,
    String owner,
    String profile,
  ) async {
    final grant = (await tx.query(
      'SELECT enabled FROM owner_ai_direct_grants'
      ' WHERE owner_account_id=? AND ai_profile_id=?',
      [owner, profile],
    )).singleOrNull;
    final rows = <Map<String, Object?>>[
      _row(
        'direct_chat',
        grant == null || grant['enabled'] != 1 ? 'denied' : 'granted',
        grant == null
            ? 'grant_missing'
            : (grant['enabled'] == 1 ? 'grant_enabled' : 'grant_disabled'),
        'AI 配置 → 私聊授权',
      ),
      await _defaultOnRow(
        tx,
        'owner_history_context',
        'history_context',
        owner,
        profile,
        'AI 配置 → 近期历史',
      ),
      await _defaultOnRow(
        tx,
        'owner_about_me_context',
        'about_me_context',
        owner,
        profile,
        'AI 配置 → 关于我',
      ),
      await _autoMemoryRow(tx, owner, profile),
      await _semanticRow(tx, owner, profile),
      await _recallRow(tx, owner, profile),
      await _summaryRow(tx, owner, profile),
      await _imageRow(tx, owner, profile),
    ];
    return rows;
  }

  Map<String, Object?> _row(
    String id,
    String state,
    String reason,
    String disableHint,
  ) => <String, Object?>{
    'id': id,
    'state': state,
    'reason': reason,
    'disableHint': disableHint,
  };

  Future<bool> _installed(Tx tx, String table) async => (await tx.query(
    "SELECT 1 FROM sqlite_master WHERE type='table' AND name=?",
    [table],
  )).isNotEmpty;

  Future<Map<String, Object?>> _defaultOnRow(
    Tx tx,
    String table,
    String id,
    String owner,
    String profile,
    String hint,
  ) async {
    if (!await _installed(tx, table)) {
      return _row(id, 'not_connected', 'table_missing', hint);
    }
    final row = (await tx.query(
      'SELECT enabled FROM $table WHERE owner_id=? AND ai_profile_id=?',
      [owner, profile],
    )).singleOrNull;
    if (row == null) return _row(id, 'granted', 'default_on', hint);
    return row['enabled'] == 1
        ? _row(id, 'granted', 'enabled', hint)
        : _row(id, 'denied', 'disabled', hint);
  }

  Future<Map<String, Object?>> _autoMemoryRow(
    Tx tx,
    String owner,
    String profile,
  ) async {
    const hint = 'AI 配置 → 高级配置 → 自动记忆';
    if (!await _installed(tx, 'owner_auto_memory_settings')) {
      return _row('auto_memory', 'not_connected', 'table_missing', hint);
    }
    final row = (await tx.query(
      'SELECT enabled,target_token FROM owner_auto_memory_settings'
      ' WHERE owner_id=? AND ai_profile_id=?',
      [owner, profile],
    )).singleOrNull;
    if (row == null) return _row('auto_memory', 'denied', 'default_off', hint);
    if (row['enabled'] != 1) {
      return _row('auto_memory', 'denied', 'disabled', hint);
    }
    return row['target_token'] == null
        ? _row('auto_memory', 'denied', 'recipient_unbound', hint)
        : _row('auto_memory', 'granted', 'enabled', hint);
  }

  Future<Map<String, Object?>> _semanticRow(
    Tx tx,
    String owner,
    String profile,
  ) async {
    const hint = 'AI 配置 → 高级配置 → 语义排序';
    if (!await _installed(tx, 'owner_semantic_memory_settings')) {
      return _row('semantic_ranking', 'not_connected', 'table_missing', hint);
    }
    final row = (await tx.query(
      'SELECT semantic_enabled FROM owner_semantic_memory_settings'
      ' WHERE owner_id=? AND ai_profile_id=?',
      [owner, profile],
    )).singleOrNull;
    if (row == null) {
      return _row('semantic_ranking', 'denied', 'default_off', hint);
    }
    return row['semantic_enabled'] == 1
        ? _row('semantic_ranking', 'granted', 'enabled', hint)
        : _row('semantic_ranking', 'denied', 'disabled', hint);
  }

  Future<Map<String, Object?>> _recallRow(
    Tx tx,
    String owner,
    String profile,
  ) async {
    const hint = 'AI 设置 → 召回授权';
    if (!await _installed(tx, 'owner_recall_authorization')) {
      return _row('recall', 'not_connected', 'table_missing', hint);
    }
    final row = (await tx.query(
      'SELECT enabled FROM owner_recall_authorization'
      ' WHERE owner_id=? AND ai_profile_id=?',
      [owner, profile],
    )).singleOrNull;
    if (row == null) return _row('recall', 'denied', 'default_off', hint);
    if (row['enabled'] != 1) return _row('recall', 'denied', 'disabled', hint);
    final grant = (await tx.query(
      'SELECT revision FROM owner_ai_direct_grants'
      ' WHERE owner_account_id=? AND ai_profile_id=? AND enabled=1',
      [owner, profile],
    )).singleOrNull;
    if (grant == null) return _row('recall', 'denied', 'grant_revoked', hint);
    if (await _installed(tx, 'owner_ai_direct_sources')) {
      final stale = (await tx.query(
        'SELECT 1 FROM owner_ai_direct_sources'
        ' WHERE owner_account_id=? AND ai_profile_id=? AND grant_revision<>?'
        ' LIMIT 1',
        [owner, profile, grant['revision']],
      )).isNotEmpty;
      if (stale) {
        return _row('recall', 'denied', 'grant_revision_mismatch', hint);
      }
    }
    return _row('recall', 'granted', 'enabled', hint);
  }

  Future<Map<String, Object?>> _summaryRow(
    Tx tx,
    String owner,
    String profile,
  ) async {
    const hint = '摘要设置（owner-summaries/settings）';
    if (!await _installed(tx, 'owner_summary_settings')) {
      return _row('summaries', 'not_connected', 'table_missing', hint);
    }
    final row = (await tx.query(
      'SELECT enabled FROM owner_summary_settings'
      ' WHERE owner_account_id=? AND ai_profile_id=?',
      [owner, profile],
    )).singleOrNull;
    if (row == null) return _row('summaries', 'denied', 'default_off', hint);
    return row['enabled'] == 1
        ? _row('summaries', 'granted', 'enabled', hint)
        : _row('summaries', 'denied', 'disabled', hint);
  }

  Future<Map<String, Object?>> _imageRow(
    Tx tx,
    String owner,
    String profile,
  ) async {
    const hint = '设置 → 允许 AI 读取附件';
    if (!await _installed(tx, 'owner_ai_image_grants')) {
      return _row('image_vision', 'not_connected', 'table_missing', hint);
    }
    final rows = await tx.query(
      'SELECT enabled,allow_remote FROM owner_ai_image_grants'
      ' WHERE owner_id=? AND ai_profile_id=?',
      [owner, profile],
    );
    final enabled = rows.any((row) => row['enabled'] == 1);
    if (!enabled) return _row('image_vision', 'denied', 'default_off', hint);
    final remote = rows.any(
      (row) => row['enabled'] == 1 && row['allow_remote'] == 1,
    );
    return _row(
      'image_vision',
      'granted',
      remote ? 'enabled_remote_allowed' : 'enabled_local_only',
      hint,
    );
  }

  String? _text(Map<String, Object?> row) {
    final body = row['body'];
    if (body is! String) return null;
    final plain = _cipher.decrypt(body, aad: 'messages:body:${row['message_id']}');
    if (plain.isErr) return null;
    final Object? decoded;
    try {
      decoded = jsonDecode(plain.value);
    } on FormatException {
      return null;
    }
    if (decoded is! Map || decoded['text'] is! String) return null;
    final text = (decoded['text']! as String).trim();
    return text.isEmpty ? null : text;
  }

  Future<({String profile, String account})?> _resolve(
    Tx tx,
    String owner,
    String aiId,
  ) async {
    final rows = await tx.query(
      '''SELECT p.id AS profile, p.account_id AS account FROM ai_profile p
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
}
