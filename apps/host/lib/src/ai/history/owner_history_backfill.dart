/// 一次性、有界的历史回填授权（仅登记与披露，不加载历史）。
///
/// 规则：
/// * 默认不选：没有授权行就没有任何回填资格，读取也不写行。
/// * 范围只覆盖 owner↔该 AI 的 canonical 私聊**完整已发布轮次**：
///   两侧都是文本、未撤回、无编辑、属于同一私聊会话（无群行）、
///   来源戳属于同一 owner+AI、且不作为 T2 记忆来源。
/// * 本服务只估算条数/字节/量级并保存范围、上限与接收方快照；
///   不解密正文、不写消息、不写长期记忆、不生成摘要。
/// * `consumed` 只能从 0 变 1 一次；真正的历史加载由后续切片在
///   同一事务内调用 [consume] 领取，一次执行即用尽。
/// * 撤销只删除尚未执行的授权；已执行不可追回。
library;

import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:jingyu_core/jingyu_core.dart';

import '../../storage/database.dart';

final class OwnerHistoryBackfill {
  OwnerHistoryBackfill({required Database database, required Clock clock})
    : _database = database,
      _clock = clock;

  final Database _database;
  final Clock _clock;

  static const int maxMessagesLimit = 200;
  static const int maxBytesLimit = 4096;
  static const int maxRangeDays = 3650;

  /// Owner-only read of the current authorization. A missing row returns the
  /// unconfigured default and never writes one.
  Future<Result<Map<String, Object?>>> status({
    required String owner,
    required String aiId,
  }) => _database.transaction((tx) async {
    final resolved = await _resolve(tx, owner, aiId);
    if (resolved == null) {
      return err(FailureCode.notFound, 'AI not found');
    }
    return Ok(
      await _render(
        tx,
        owner,
        resolved.profile,
        await _row(tx, owner, resolved.profile),
      ),
    );
  });

  /// Bounded preview for the disclosure UI. It only counts eligible turns and
  /// their stored size; it never decrypts or returns any text.
  Future<Result<Map<String, Object?>>> estimate({
    required String owner,
    required String aiId,
    required int? rangeDays,
    required int maxMessages,
    required int maxBytes,
  }) => _database.transaction((tx) async {
    final resolved = await _resolve(tx, owner, aiId);
    if (resolved == null) {
      return err(FailureCode.notFound, 'AI not found');
    }
    final normalized = _normalizeRange(rangeDays);
    if (normalized == _invalid) {
      return err(FailureCode.invalidArgument, 'Invalid backfill range');
    }
    final limits = _validateLimits(maxMessages, maxBytes);
    if (limits != null) return Err(limits);

    final cutoff = normalized == null
        ? null
        : _clock.now().toUtc().subtract(Duration(days: normalized)).toIso8601String();
    final row = (await tx.query(
      '''
SELECT COUNT(*) AS pairs,
       COALESCE(SUM(LENGTH(CAST(src.body AS BLOB)) + LENGTH(CAST(rep.body AS BLOB))), 0) AS stored
FROM owner_reply_attempts a
JOIN messages src ON src.message_id = a.source_message_id
JOIN messages rep ON rep.message_id = a.reply_id
JOIN owner_ai_direct_sources s ON s.source_message_id = src.message_id
WHERE a.owner_account_id=? AND a.ai_profile_id=? AND a.ai_account_id=?
  AND a.status='completed'
  AND src.conversation_id = s.conversation_id
  AND s.owner_account_id=? AND s.ai_profile_id=? AND s.ai_account_id=?
  AND src.sender_id=? AND rep.sender_id=?
  AND src.kind='text' AND rep.kind='text'
  AND src.recalled_at IS NULL AND rep.recalled_at IS NULL
  AND NOT EXISTS (SELECT 1 FROM message_edits e
                  WHERE e.message_id IN (src.message_id, rep.message_id))
  AND NOT EXISTS (SELECT 1 FROM social_conversations g
                  WHERE g.id IN (src.conversation_id, rep.conversation_id))
  AND NOT EXISTS (SELECT 1 FROM memory_source_messages ms
                  JOIN encrypted_memory em ON em.id = ms.memory_id
                  WHERE ms.source_message_id IN (src.message_id, rep.message_id)
                    AND em.tier='t2')
  AND (? IS NULL OR (src.sent_at >= ? AND rep.sent_at >= ?))
''',
      [
        owner,
        resolved.profile,
        resolved.account,
        owner,
        resolved.profile,
        resolved.account,
        owner,
        resolved.account,
        cutoff,
        cutoff,
        cutoff,
      ],
    )).single;
    final messages = (row['pairs']! as int) * 2;
    final stored = row['stored']! as int;
    // Stored bodies are base64 ciphertext; plaintext is roughly 3/4 of that.
    final approx = stored == 0 ? 0 : (stored * 3) ~/ 4;
    return Ok(<String, Object?>{
      'rangeDays': normalized,
      'maxMessages': maxMessages,
      'maxBytes': maxBytes,
      'messages': messages,
      'storedBytes': stored,
      'approxBytes': approx,
      'magnitude': _magnitude(approx),
    });
  });

  /// Creates or replaces one pending authorization with a CAS revision. A
  /// repeated request with the same [requestKey] and the same parameters is
  /// idempotent; the same key with different parameters is a conflict.
  Future<Result<Map<String, Object?>>> create({
    required String owner,
    required String aiId,
    required int expectedRevision,
    required int? rangeDays,
    required int maxMessages,
    required int maxBytes,
    bool confirmAllHistory = false,
    String? requestKey,
  }) => _database.transaction((tx) async {
    final resolved = await _resolve(tx, owner, aiId);
    if (resolved == null) {
      return err(FailureCode.notFound, 'AI not found');
    }
    final normalized = _normalizeRange(rangeDays);
    if (normalized == _invalid) {
      return err(FailureCode.invalidArgument, 'Invalid backfill range');
    }
    final limits = _validateLimits(maxMessages, maxBytes);
    if (limits != null) return Err(limits);
    if (normalized == null && !confirmAllHistory) {
      return err(
        FailureCode.invalidArgument,
        'All-history backfill needs explicit confirmation',
      );
    }
    if (requestKey != null &&
        (requestKey.isEmpty || requestKey.length > 64)) {
      return err(FailureCode.invalidArgument, 'Invalid backfill request key');
    }

    final existing = await _row(tx, owner, resolved.profile);
    if (existing != null &&
        requestKey != null &&
        existing['request_key'] == requestKey) {
      if (existing['range_days'] == normalized &&
          existing['max_messages'] == maxMessages &&
          existing['max_bytes'] == maxBytes) {
        final rendered = await _render(tx, owner, resolved.profile, existing);
        rendered['idempotent'] = true;
        return Ok(rendered);
      }
      return err(FailureCode.conflict, 'Backfill request key already used');
    }

    final revision = existing?['revision'] as int? ?? 0;
    if (expectedRevision != revision) {
      return err(FailureCode.conflict, 'Backfill revision changed');
    }
    final target = await _recipientToken(tx, owner, resolved.profile);
    if (target == null) {
      return err(FailureCode.modelUnavailable, 'No live chat recipient');
    }

    final next = revision + 1;
    final now = _clock.now().toUtc().toIso8601String();
    await tx.execute(
      '''
INSERT INTO owner_history_backfill
(owner_id,ai_profile_id,range_days,max_messages,max_bytes,consumed,revision,
 created_at,consumed_at,target_token,request_key)
VALUES(?,?,?,?,?,0,?,?,NULL,?,?)
ON CONFLICT(owner_id,ai_profile_id) DO UPDATE SET
 range_days=excluded.range_days,max_messages=excluded.max_messages,
 max_bytes=excluded.max_bytes,consumed=0,revision=excluded.revision,
 created_at=excluded.created_at,consumed_at=NULL,
 target_token=excluded.target_token,request_key=excluded.request_key''',
      [
        owner,
        resolved.profile,
        normalized,
        maxMessages,
        maxBytes,
        next,
        now,
        target,
        requestKey,
      ],
    );
    await _audit(tx, owner, 'owner_history_backfill.create', resolved.profile, {
      'revision': next,
      'rangeDays': normalized,
      'maxMessages': maxMessages,
      'maxBytes': maxBytes,
    });
    final rendered = await _render(tx, owner, resolved.profile, await _row(tx, owner, resolved.profile));
    rendered['idempotent'] = false;
    return Ok(rendered);
  });

  /// Claims a pending authorization exactly once. A repeated claim of an
  /// already-consumed row is idempotent and does not bump the revision; a
  /// recipient change since creation fails closed.
  Future<Result<Map<String, Object?>>> consume({
    required String owner,
    required String aiId,
    required int expectedRevision,
  }) => _database.transaction((tx) async {
    final resolved = await _resolve(tx, owner, aiId);
    if (resolved == null) {
      return err(FailureCode.notFound, 'AI not found');
    }
    final row = await _row(tx, owner, resolved.profile);
    if (row == null) {
      return err(FailureCode.notFound, 'No backfill authorization');
    }
    final revision = row['revision']! as int;
    if (expectedRevision != revision) {
      return err(FailureCode.conflict, 'Backfill revision changed');
    }
    if (row['consumed'] == 1) {
      final rendered = await _render(tx, owner, resolved.profile, row);
      rendered['alreadyConsumed'] = true;
      return Ok(rendered);
    }
    final target = await _recipientToken(tx, owner, resolved.profile);
    if (target == null || target != row['target_token']) {
      return err(FailureCode.conflict, 'Backfill recipient changed');
    }
    final next = revision + 1;
    final now = _clock.now().toUtc().toIso8601String();
    await tx.execute(
      '''UPDATE owner_history_backfill
SET consumed=1, consumed_at=?, revision=? WHERE owner_id=? AND ai_profile_id=?
  AND revision=? AND consumed=0''',
      [now, next, owner, resolved.profile, revision],
    );
    await _audit(tx, owner, 'owner_history_backfill.consume', resolved.profile, {
      'revision': next,
    });
    final rendered = await _render(tx, owner, resolved.profile, await _row(tx, owner, resolved.profile));
    rendered['alreadyConsumed'] = false;
    return Ok(rendered);
  });

  /// Removes a pending authorization. An already-consumed grant cannot be
  /// revoked; removing a missing grant is idempotent.
  Future<Result<Map<String, Object?>>> revoke({
    required String owner,
    required String aiId,
    required int expectedRevision,
  }) => _database.transaction((tx) async {
    final resolved = await _resolve(tx, owner, aiId);
    if (resolved == null) {
      return err(FailureCode.notFound, 'AI not found');
    }
    final row = await _row(tx, owner, resolved.profile);
    if (row == null) {
      return const Ok(<String, Object?>{'revoked': true});
    }
    if (row['consumed'] == 1) {
      return err(FailureCode.conflict, 'Consumed backfill cannot be revoked');
    }
    if (expectedRevision != (row['revision']! as int)) {
      return err(FailureCode.conflict, 'Backfill revision changed');
    }
    await tx.execute(
      'DELETE FROM owner_history_backfill WHERE owner_id=? AND ai_profile_id=?',
      [owner, resolved.profile],
    );
    await _audit(tx, owner, 'owner_history_backfill.revoke', resolved.profile, {
      'revision': (row['revision']! as int) + 1,
    });
    return const Ok(<String, Object?>{'revoked': true});
  });

  static const int _invalid = -1;

  static int? _normalizeRange(int? rangeDays) {
    if (rangeDays == null || rangeDays == 0) return null;
    if (rangeDays < 0 || rangeDays > maxRangeDays) return _invalid;
    return rangeDays;
  }

  static Failure? _validateLimits(int maxMessages, int maxBytes) {
    if (maxMessages < 1 || maxMessages > maxMessagesLimit) {
      return const Failure(
        FailureCode.invalidArgument,
        'Invalid backfill message cap',
      );
    }
    if (maxBytes < 1 || maxBytes > maxBytesLimit) {
      return const Failure(
        FailureCode.invalidArgument,
        'Invalid backfill byte cap',
      );
    }
    return null;
  }

  static String _magnitude(int approxBytes) {
    if (approxBytes < 8 * 1024) return 'small';
    if (approxBytes < 64 * 1024) return 'medium';
    if (approxBytes < 512 * 1024) return 'large';
    return 'veryLarge';
  }

  Future<Map<String, Object?>> _render(
    Tx tx,
    String owner,
    String profile,
    Map<String, Object?>? row,
  ) async {
    if (row == null) {
      return const <String, Object?>{
        'configured': false,
        'consumed': false,
        'revision': 0,
        'rangeDays': null,
        'maxMessages': null,
        'maxBytes': null,
        'createdAt': null,
        'consumedAt': null,
        'targetMatches': false,
      };
    }
    final target = await _recipientToken(tx, owner, profile);
    return <String, Object?>{
      'configured': true,
      'consumed': row['consumed'] == 1,
      'revision': row['revision'],
      'rangeDays': row['range_days'],
      'maxMessages': row['max_messages'],
      'maxBytes': row['max_bytes'],
      'createdAt': row['created_at'],
      'consumedAt': row['consumed_at'],
      'targetMatches': target != null && target == row['target_token'],
    };
  }

  Future<Map<String, Object?>?> _row(
    Tx tx,
    String owner,
    String profile,
  ) async => (await tx.query(
    'SELECT * FROM owner_history_backfill WHERE owner_id=? AND ai_profile_id=?',
    [owner, profile],
  )).singleOrNull;

  /// Resolves an AI profile id or AI account id to exactly one owned, enabled
  /// profile of the current human operator. Zero or ambiguous matches fail
  /// closed.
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

  /// Snapshot of the live chat recipient this grant was disclosed for. It is a
  /// hash of provider/model/base URL only, so no credential or content is
  /// stored.
  Future<String?> _recipientToken(Tx tx, String owner, String profile) async {
    final rows = await tx.query(
      '''
SELECT p.id AS provider_id, b.model AS model, p.base_url AS base_url
FROM model_bindings b
JOIN providers p ON p.owner_id=b.owner_id AND p.id=b.provider_id AND p.enabled=1
WHERE b.owner_id=? AND b.ai_profile_id=? AND b.capability='chat'
  AND EXISTS(SELECT 1 FROM json_each(p.capabilities) WHERE value='chat')
UNION ALL
SELECT p.id AS provider_id, d.model AS model, p.base_url AS base_url
FROM model_account_defaults d
JOIN providers p ON p.owner_id=d.owner_id AND p.id=d.provider_id AND p.enabled=1
WHERE d.owner_id=? AND d.capability='chat'
  AND EXISTS(SELECT 1 FROM json_each(p.capabilities) WHERE value='chat')''',
      [owner, profile, owner],
    );
    if (rows.isEmpty) return null;
    final row = rows.first;
    return sha256
        .convert(
          utf8.encode(
            [
              'v1',
              row['provider_id'] as String,
              row['model'] as String,
              row['base_url'] as String,
            ].join('\n'),
          ),
        )
        .toString();
  }

  Future<void> _audit(
    Tx tx,
    String owner,
    String action,
    String profile,
    Map<String, Object?> meta,
  ) => tx.execute(
    'INSERT INTO audit_log(at,actor_id,action,target_kind,target_id,meta) VALUES(?,?,?,?,?,?)',
    [
      _clock.now().toUtc().toIso8601String(),
      owner,
      action,
      'ai_profile',
      profile,
      jsonEncode(meta),
    ],
  );
}
