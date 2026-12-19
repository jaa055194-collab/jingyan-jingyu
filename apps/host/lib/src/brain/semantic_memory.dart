import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:jingyu_core/jingyu_core.dart';

import '../storage/cipher.dart';
import '../storage/database.dart';

/// Ranking boundary supplied by the bundled Kurolace ONNX runtime. The caller
/// treats any thrown error as unavailable and keeps latest-first memory.
typedef MemorySemanticRanker =
    Future<List<int>> Function(String query, List<String> candidates);

/// Contextual ranking boundary used when the owner/AI configured a provider
/// `embedding` binding. `rank()` already has the trusted owner/AI identity, so
/// this additive seam only forwards it; it is never sourced from message text.
/// Failure/absence keeps the existing latest-first behavior.
typedef ContextualMemorySemanticRanker =
    Future<List<int>> Function(
      String owner,
      AiId ai,
      String query,
      List<String> candidates,
    );

/// Task-aware sibling used by T4 usage metering. `taskId`/`requestId` are
/// derived inside [OwnerSemanticMemory.rank] from trusted host context (source
/// message + AI profile), never from message text.
typedef ContextualTaskMemorySemanticRanker =
    Future<List<int>> Function(
      String owner,
      AiId ai,
      String query,
      List<String> candidates, {
      String? taskId,
      String? requestId,
    });

final class SemanticMemoryUse {
  SemanticMemoryUse._(
    this.owner,
    this.aiProfileId,
    this.revision,
    this.entries,
  );

  final String owner;
  final String aiProfileId;
  final int revision;
  final List<String> entries;

  Map<String, Object?> toJson() => {
    'kind': 'untrusted_owner_memory',
    'entries': entries,
  };
}

/// Default-off semantic ranking over already-authorized owner-private active
/// T0/T1 memories. It never collects new content and never indexes pending or
/// T2. Model absence/failure returns null so the ordinary latest-first path is
/// preserved exactly.
final class OwnerSemanticMemory {
  OwnerSemanticMemory({
    required this.database,
    required this.cipher,
    required this.clock,
    this.ranker,
    this.contextualRanker,
    this.contextualTaskRanker,
  });

  final Database database;
  final ColumnCipher cipher;
  final Clock clock;

  /// Legacy local ranker (bundled Kurolace). Unchanged when no contextual
  /// ranker is supplied.
  final MemorySemanticRanker? ranker;

  /// Optional provider-embedding ranker honoring the per-AI `embedding` binding.
  /// When present it takes precedence over [ranker]; a thrown error preserves
  /// the original latest-first fallback.
  final ContextualMemorySemanticRanker? contextualRanker;

  /// Optional task-aware provider-embedding ranker (T4 metering). Takes
  /// precedence over [contextualRanker]; composition wires it with the usage
  /// recorder, while tests/legacy assemblies keep using [contextualRanker].
  final ContextualTaskMemorySemanticRanker? contextualTaskRanker;

  static const maxInjectedEntries = 5;
  static const maxInjectedBytes = 1024;

  Future<Result<Map<String, Object?>>> read({
    required String owner,
    required String device,
    required String bearer,
    required AiId ai,
  }) => _settings(owner: owner, device: device, bearer: bearer, ai: ai);

  Future<Result<Map<String, Object?>>> setEnabled({
    required String owner,
    required String device,
    required String bearer,
    required AiId ai,
    required int expectedRevision,
    required bool semanticEnabled,
  }) => _settings(
    owner: owner,
    device: device,
    bearer: bearer,
    ai: ai,
    write: (expectedRevision, semanticEnabled),
  );

  Future<Result<Map<String, Object?>>> _settings({
    required String owner,
    required String device,
    required String bearer,
    required AiId ai,
    (int, bool)? write,
  }) => database.transaction((tx) async {
    final denied = await _callerFailure(tx, owner, device, bearer);
    if (denied != null) return Err(denied);
    if (await _ownedAi(tx, owner, ai) == null) return _notFound();
    final saved = await _settingsRow(tx, owner, ai);
    final revision = saved?['revision'] as int? ?? 0;
    if (write == null) return Ok(_render(saved));
    final (expected, enabled) = write;
    if (expected < 0) {
      return err(
        FailureCode.invalidArgument,
        'Invalid semantic memory revision',
      );
    }
    if (expected != revision) {
      return err(FailureCode.conflict, 'Semantic memory revision changed');
    }
    final now = clock.now().toUtc().toIso8601String();
    await tx.execute(
      '''
INSERT INTO owner_semantic_memory_settings
(owner_id,ai_profile_id,revision,semantic_enabled,updated_at)
VALUES(?,?,?,?,?)
ON CONFLICT(owner_id,ai_profile_id) DO UPDATE SET
revision=excluded.revision,semantic_enabled=excluded.semantic_enabled,
updated_at=excluded.updated_at''',
      [owner, ai.value, revision + 1, enabled ? 1 : 0, now],
    );
    await tx.execute(
      '''INSERT INTO audit_log(at,actor_id,action,target_kind,target_id,meta)
VALUES(?,?,?,?,?,?)''',
      [
        now,
        owner,
        'owner_semantic_memory.settings',
        'ai_profile',
        ai.value,
        jsonEncode({'semanticEnabled': enabled, 'revision': revision + 1}),
      ],
    );
    return Ok(_render(await _settingsRow(tx, owner, ai)));
  });

  Future<SemanticMemoryUse?> rank({
    required String owner,
    required AiId ai,
    required String sourceMessageId,
  }) async {
    final engine = ranker;
    final contextual = contextualRanker;
    final taskRanker = contextualTaskRanker;
    if (engine == null && contextual == null && taskRanker == null) return null;
    final prepared = await database.transaction((tx) async {
      final settings = await _settingsRow(tx, owner, ai);
      if (settings?['semantic_enabled'] != 1) return null;
      final source = (await tx.query(
        '''
SELECT m.body FROM messages m
JOIN owner_ai_direct_sources s ON s.source_message_id=m.message_id
WHERE m.message_id=? AND m.sender_id=? AND m.kind='text' AND m.recalled_at IS NULL
 AND s.owner_account_id=? AND s.ai_profile_id=?
 AND NOT EXISTS(SELECT 1 FROM message_edits e WHERE e.message_id=m.message_id)
 AND NOT EXISTS(SELECT 1 FROM social_conversations g WHERE g.id=m.conversation_id)''',
        [sourceMessageId, owner, owner, ai.value],
      )).singleOrNull;
      if (source == null) return null;
      final plain = cipher.decrypt(
        source['body']! as String,
        aad: 'messages:body:$sourceMessageId',
      );
      if (plain.isErr) return null;
      final Object? decoded;
      try {
        decoded = jsonDecode(plain.value);
      } on FormatException {
        return null;
      }
      if (decoded is! Map<String, dynamic> ||
          decoded.length != 1 ||
          decoded['text'] is! String) {
        return null;
      }
      final query = (decoded['text'] as String).trim();
      if (query.isEmpty) return null;
      final rows = await tx.query(
        '''
SELECT id,scope_key,encrypted_body FROM encrypted_memory
WHERE owning_operator_id=? AND ai_profile_id=? AND scope_key=?
 AND status='active' AND tier IN ('t0','t1')
ORDER BY created_at DESC,id DESC''',
        [owner, ai.value, _scopeKey(owner, ai.value)],
      );
      final candidates = <String>[];
      for (final row in rows) {
        final body = cipher.decrypt(
          row['encrypted_body']! as String,
          aad: _aad(
            owner,
            ai.value,
            row['scope_key']! as String,
            row['id']! as String,
          ),
        );
        if (body.isErr) return null;
        candidates.add(body.value);
      }
      if (candidates.length < 2) return null;
      return (
        revision: settings!['revision']! as int,
        query: query,
        candidates: candidates,
      );
    });
    if (prepared == null) return null;
    try {
      // Trusted ids for one S2 reply turn: the same `od_<hash>` business task
      // as the reply claim, plus a distinct embedding provider attempt.
      final taskId = taskRanker == null
          ? null
          : 'od_${sha256.convert(utf8.encode(jsonEncode([sourceMessageId, ai.value]))).toString().substring(0, 56)}';
      final ranked = taskRanker != null
          ? await taskRanker(
              owner,
              ai,
              prepared.query,
              prepared.candidates,
              taskId: taskId,
              requestId: taskId == null ? null : '${taskId}_embedding',
            )
          : contextual != null
          ? await contextual(owner, ai, prepared.query, prepared.candidates)
          : await engine!(prepared.query, prepared.candidates);
      final seen = <int>{};
      final order = <int>[
        for (final index in ranked)
          if (index >= 0 &&
              index < prepared.candidates.length &&
              seen.add(index))
            index,
        for (var i = 0; i < prepared.candidates.length; i++)
          if (seen.add(i)) i,
      ];
      final selected = <String>[];
      var bytes = 0;
      for (final index in order) {
        final text = prepared.candidates[index];
        final length = utf8.encode(text).length;
        if (selected.length >= maxInjectedEntries ||
            bytes + length > maxInjectedBytes) {
          break;
        }
        selected.add(text);
        bytes += length;
      }
      if (selected.isEmpty) return null;
      return SemanticMemoryUse._(
        owner,
        ai.value,
        prepared.revision,
        List.unmodifiable(selected),
      );
    } on Object {
      return null;
    }
  }

  Future<bool> isFreshInTx(
    Tx tx,
    String owner,
    String aiProfileId,
    SemanticMemoryUse expected,
  ) async {
    final row = await _settingsRow(tx, owner, AiId.parse(aiProfileId));
    return expected.owner == owner &&
        expected.aiProfileId == aiProfileId &&
        row?['semantic_enabled'] == 1 &&
        row?['revision'] == expected.revision;
  }

  Map<String, Object?> _render(Map<String, Object?>? saved) => {
    'revision': saved?['revision'] as int? ?? 0,
    'semanticEnabled': saved?['semantic_enabled'] == 1,
    'defaults': saved == null,
    'updatedAt': saved?['updated_at'],
  };

  Future<Map<String, Object?>?> _settingsRow(
    Tx tx,
    String owner,
    AiId ai,
  ) async => (await tx.query(
    'SELECT * FROM owner_semantic_memory_settings WHERE owner_id=? AND ai_profile_id=?',
    [owner, ai.value],
  )).singleOrNull;

  String _scopeKey(String owner, String ai) => 'private:$ai:$owner';

  String _aad(String owner, String ai, String scopeKey, String id) =>
      jsonEncode([owner, ai, scopeKey, id]);

  Future<Failure?> _callerFailure(
    Tx tx,
    String owner,
    String device,
    String bearer,
  ) async {
    if (bearer.length != 22) {
      return const Failure(FailureCode.unauthenticated, 'Invalid credentials');
    }
    final rows = await tx.query(
      '''
SELECT a.kind FROM device d JOIN refresh_token r ON r.device_id=d.id
JOIN account a ON a.id=d.account_id AND a.disabled=0
WHERE d.id=? AND d.account_id=? AND d.access_hash=? AND d.access_expires>?''',
      [
        device,
        owner,
        sha256.convert(utf8.encode(bearer)).toString(),
        clock.now().toUtc().millisecondsSinceEpoch,
      ],
    );
    if (rows.length != 1) {
      return const Failure(FailureCode.unauthenticated, 'Invalid credentials');
    }
    return rows.single['kind'] == 'human'
        ? null
        : const Failure(FailureCode.notFound, 'Semantic memory not found');
  }

  Future<String?> _ownedAi(Tx tx, String owner, AiId ai) async =>
      (await tx.query(
            '''
SELECT p.account_id FROM ai_profile p
JOIN account a ON a.id=p.account_id AND a.kind='ai' AND a.disabled=0
JOIN ai_operator o ON o.ai_id=a.id AND o.operator_id=?
JOIN account h ON h.id=o.operator_id AND h.kind='human' AND h.disabled=0
WHERE p.id=?''',
            [owner, ai.value],
          )).singleOrNull?['account_id']
          as String?;

  static Result<Map<String, Object?>> _notFound() =>
      err(FailureCode.notFound, 'AI not found');
}
