/// P4 summary consolidation, local-only first version.
///
/// - Per-AI isolation: only the canonical owner-AI direct conversation.
/// - Local only: the default composer is deterministic and calls no model. A
///   remote composer is refused with a StateError unless BOTH an independent
///   authorization and a cost disclosure are supplied (same gate shape as the
///   P0-C remoteAuthorized gate). Composition injects no remote composer.
/// - T2 is excluded in SQL. Recall, edit, delete, grant and binding changes
///   invalidate through migration 632 triggers, which advance the invalidation
///   generation before clearing derivatives; the write path re-checks the
///   generation and the grant inside the final transaction.
/// - A summary is untrusted user evidence, never a system segment; this slice
///   injects nothing into any reply chain.
/// - No global byte limit is raised and no exact token count is claimed.
library;

import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:jingyu_core/jingyu_core.dart';

import '../../storage/cipher.dart';
import '../../storage/database.dart';

typedef SummaryGrantResolver =
    Future<({String conversationId, int revision})?> Function(
      Tx tx, {
      required String ownerAccountId,
      required String aiProfileId,
    });

final class SummaryTurn {
  const SummaryTurn({
    required this.ownerMessageId,
    required this.ownerText,
    required this.ownerSentAt,
    required this.replies,
  });

  final String ownerMessageId;
  final String ownerText;
  final String ownerSentAt;
  final List<({String messageId, String text, String sentAt})> replies;

  List<String> get sourceMessageIds => [
    ownerMessageId,
    for (final reply in replies) reply.messageId,
  ];
}

final class SummaryDraft {
  const SummaryDraft({
    required this.text,
    required this.sourceMessageIds,
    required this.omittedTurns,
  });

  final String text;
  final List<String> sourceMessageIds;
  final int omittedTurns;
}

abstract interface class SummaryComposer {
  String get templateVersion;
  SummaryDraft compose(List<SummaryTurn> turns);
}

/// Deterministic local digest: the same source set and template version always
/// produce the same text, and no model is called.
final class LocalExtractiveSummaryComposer implements SummaryComposer {
  const LocalExtractiveSummaryComposer();

  static const int maxTurnBytes = 512;
  static const int maxSummaryBytes = 4096;

  @override
  String get templateVersion => 'local-extractive:v1';

  @override
  SummaryDraft compose(List<SummaryTurn> turns) {
    final lines = <String>[];
    final sources = <String>[];
    var bytes = 0;
    var omitted = 0;
    for (final turn in turns) {
      final rendered = _render(turn);
      final turnBytes = utf8.encode(rendered).length;
      if (turnBytes > maxTurnBytes || bytes + turnBytes > maxSummaryBytes) {
        omitted++;
        continue;
      }
      lines.add(rendered);
      bytes += turnBytes;
      sources.addAll(turn.sourceMessageIds);
    }
    return SummaryDraft(
      text: lines.join('\n'),
      sourceMessageIds: List<String>.unmodifiable(sources),
      omittedTurns: omitted,
    );
  }

  static String _render(SummaryTurn turn) => <String>[
    'owner: ${turn.ownerText}',
    for (final reply in turn.replies) 'ai: ${reply.text}',
  ].join('\n');
}

final class OwnerConversationSummary {
  OwnerConversationSummary({
    required Database database,
    required ColumnCipher cipher,
    required Clock clock,
    required SummaryGrantResolver resolveGrant,
    SummaryComposer? remoteComposer,
  }) : _database = database,
       _cipher = cipher,
       _clock = clock,
       _resolveGrant = resolveGrant,
       _remote = remoteComposer;

  final Database _database;
  final ColumnCipher _cipher;
  final Clock _clock;
  final SummaryGrantResolver _resolveGrant;
  final SummaryComposer? _remote;

  static const int defaultLimit = 20;
  static const int maxLimit = 50;
  static const String kind = 'rolling';

  Future<Result<Map<String, Object?>>> readSettings({
    required String owner,
    required String aiId,
  }) => _database.transaction((tx) async {
    final resolved = await _resolve(tx, owner, aiId);
    if (resolved == null) return err(FailureCode.notFound, 'AI not found');
    final row = await _settingsRow(tx, owner, resolved.profile);
    return Ok(<String, Object?>{
      'enabled': row != null && row['enabled'] == 1,
      'revision': row?['revision'] ?? 0,
      'templateVersion': const LocalExtractiveSummaryComposer().templateVersion,
    });
  });

  Future<Result<Map<String, Object?>>> setEnabled({
    required String owner,
    required String aiId,
    required int expectedRevision,
    required bool enabled,
  }) => _database.transaction((tx) async {
    final resolved = await _resolve(tx, owner, aiId);
    if (resolved == null) return err(FailureCode.notFound, 'AI not found');
    final row = await _settingsRow(tx, owner, resolved.profile);
    final current = row?['revision'] as int? ?? 0;
    if (current != expectedRevision) {
      return err(FailureCode.conflict, 'Summary settings revision changed');
    }
    final now = _clock.now().toUtc().toIso8601String();
    if (row == null) {
      await tx.execute(
        'INSERT INTO owner_summary_settings'
        '(owner_account_id,ai_profile_id,revision,enabled,template_version,updated_at)'
        ' VALUES(?,?,1,?,?,?)',
        [
          owner,
          resolved.profile,
          enabled ? 1 : 0,
          const LocalExtractiveSummaryComposer().templateVersion,
          now,
        ],
      );
    } else {
      await tx.execute(
        'UPDATE owner_summary_settings SET revision=revision+1,enabled=?,updated_at=?'
        ' WHERE owner_account_id=? AND ai_profile_id=?',
        [enabled ? 1 : 0, now, owner, resolved.profile],
      );
    }
    return Ok(<String, Object?>{'enabled': enabled, 'revision': current + 1});
  });

  Future<Result<Map<String, Object?>>> consolidate({
    required String owner,
    required String aiId,
    bool remoteAuthorized = false,
    bool remoteCostDisclosed = false,
  }) async {
    final composer = _composer(
      remoteAuthorized: remoteAuthorized,
      remoteCostDisclosed: remoteCostDisclosed,
    );
    final plan = await _database.transaction((tx) async {
      final gate = await _gate(tx, owner, aiId);
      if (gate.failure != null) return (null, gate.failure);
      return (
        <String, Object?>{
          'profile': gate.profile,
          'grantRevision': gate.grantRevision,
          'generation': gate.generation,
          'turns': await _turns(tx, gate),
        },
        null,
      );
    });
    if (plan.$2 != null) return Err(plan.$2!);
    final data = plan.$1!;

    final turns = (data['turns']! as List).cast<SummaryTurn>();
    final draft = composer.compose(turns);
    if (draft.sourceMessageIds.isEmpty) {
      return err(FailureCode.conflict, 'No eligible conversation turns');
    }
    final sentAt = <String, String>{};
    for (final turn in turns) {
      sentAt[turn.ownerMessageId] = turn.ownerSentAt;
      for (final reply in turn.replies) {
        sentAt[reply.messageId] = reply.sentAt;
      }
    }
    final sourceSetHash = sha256
        .convert(
          utf8.encode(
            jsonEncode([
              composer.templateVersion,
              [
                for (final id in draft.sourceMessageIds) [id, sentAt[id] ?? ''],
              ],
            ]),
          ),
        )
        .toString();
    final profile = data['profile']! as String;
    final id =
        'sum-${sha256.convert(utf8.encode(jsonEncode([owner, profile, kind, sourceSetHash, composer.templateVersion]))).toString().substring(0, 32)}';
    final first = sentAt[draft.sourceMessageIds.first];
    final last = sentAt[draft.sourceMessageIds.last];

    return _database.transaction((tx) async {
      final gate = await _gate(tx, owner, aiId);
      if (gate.failure != null) return Err(gate.failure!);
      if (gate.generation != data['generation'] ||
          gate.grantRevision != data['grantRevision'] ||
          gate.profile != profile) {
        return err(FailureCode.conflict, 'Summary sources changed');
      }
      final current = await _existing(
        tx,
        owner,
        profile,
        sourceSetHash,
        composer.templateVersion,
      );
      if (current != null && current['status'] == 'published') {
        return Ok(<String, Object?>{
          'created': false,
          'summaryId': current['id'],
          'sourceCount': current['source_count'],
          'omittedTurns': current['omitted_turns'],
        });
      }
      final version = (current?['version'] as int? ?? 0) + 1;
      final encrypted = _cipher.encrypt(
        draft.text,
        aad: jsonEncode([
          'conversation-summary',
          'v1',
          owner,
          profile,
          id,
          kind,
          version,
          sourceSetHash,
        ]),
      );
      await tx.execute(
        '''INSERT INTO conversation_summaries
(id,owner_account_id,ai_profile_id,conversation_id,scope_key,kind,version,status,
 generation,template_version,source_set_hash,source_count,omitted_turns,event_start,
 event_end,encrypted_body,created_at)
VALUES(?,?,?,?,?,?,?,'published',?,?,?,?,?,?,?,?,?)
ON CONFLICT(owner_account_id,ai_profile_id,kind,source_set_hash,template_version)
DO UPDATE SET status='published',version=conversation_summaries.version+1,
 generation=excluded.generation,encrypted_body=excluded.encrypted_body,
 source_count=excluded.source_count,omitted_turns=excluded.omitted_turns,
 event_start=excluded.event_start,event_end=excluded.event_end,
 created_at=excluded.created_at,expired_at=NULL''',
        [
          id,
          owner,
          profile,
          gate.conversationId,
          'private:$profile:$owner',
          kind,
          version,
          gate.generation,
          composer.templateVersion,
          sourceSetHash,
          draft.sourceMessageIds.length,
          draft.omittedTurns,
          first,
          last,
          encrypted,
          _clock.now().toUtc().toIso8601String(),
        ],
      );
      await tx.execute(
        'DELETE FROM conversation_summary_sources WHERE summary_id=?',
        [id],
      );
      var position = 0;
      for (final sourceId in draft.sourceMessageIds) {
        await tx.execute(
          'INSERT INTO conversation_summary_sources VALUES(?,?,?,?)',
          [id, sourceId, sentAt[sourceId] ?? '', position++],
        );
      }
      return Ok(<String, Object?>{
        'created': true,
        'summaryId': id,
        'sourceCount': draft.sourceMessageIds.length,
        'omittedTurns': draft.omittedTurns,
      });
    });
  }

  Future<Result<Map<String, Object?>>> summaries({
    required String owner,
    required String aiId,
    String? after,
    int? limit,
  }) => _database.transaction((tx) async {
    final gate = await _gate(tx, owner, aiId);
    if (gate.failure != null) return Err(gate.failure!);
    final page = _page(after, limit, gate.generation);
    if (page.failure != null) return Err(page.failure!);
    final rows = await tx.query(
      '''SELECT id,status,kind,version,source_count,omitted_turns,event_start,event_end,
created_at,expired_at FROM conversation_summaries
WHERE owner_account_id=? AND ai_profile_id=?
  AND (? IS NULL OR created_at < ? OR (created_at = ? AND id < ?))
ORDER BY created_at DESC, id DESC
LIMIT ?''',
      [
        owner,
        gate.profile,
        page.createdAt,
        page.createdAt,
        page.createdAt,
        page.id,
        page.limit + 1,
      ],
    );
    final items = <Map<String, Object?>>[];
    var last = <String, Object?>{};
    for (final row in rows.take(page.limit)) {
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
        'expiredAt': row['expired_at'],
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

  Future<Result<Map<String, Object?>>> summary({
    required String owner,
    required String aiId,
    required String id,
  }) => _database.transaction((tx) async {
    final gate = await _gate(tx, owner, aiId);
    if (gate.failure != null) return Err(gate.failure!);
    final row = (await tx.query(
      '''SELECT id,status,kind,version,template_version,source_set_hash,source_count,
omitted_turns,event_start,event_end,encrypted_body,created_at,expired_at
FROM conversation_summaries
WHERE id=? AND owner_account_id=? AND ai_profile_id=?''',
      [id, owner, gate.profile],
    )).singleOrNull;
    if (row == null) return err(FailureCode.notFound, 'Summary not found');
    final sources = await tx.query(
      'SELECT source_message_id, source_sent_at FROM conversation_summary_sources'
      ' WHERE summary_id=? ORDER BY position ASC',
      [id],
    );
    final payload = <String, Object?>{
      'available': true,
      'summaryId': row['id'],
      'status': row['status'],
      'kind': row['kind'],
      'version': row['version'],
      'templateVersion': row['template_version'],
      'sourceCount': row['source_count'],
      'omittedTurns': row['omitted_turns'],
      'eventStart': row['event_start'],
      'eventEnd': row['event_end'],
      'recordedAt': row['created_at'],
      'expiredAt': row['expired_at'],
      'sources': <Map<String, Object?>>[
        for (final source in sources)
          <String, Object?>{
            'messageId': source['source_message_id'],
            'sentAt': source['source_sent_at'],
          },
      ],
    };
    if (row['status'] == 'published' && row['encrypted_body'] is String) {
      final plain = _cipher.decrypt(
        row['encrypted_body']! as String,
        aad: jsonEncode([
          'conversation-summary',
          'v1',
          owner,
          gate.profile,
          row['id'],
          row['kind'],
          row['version'],
          row['source_set_hash'],
        ]),
      );
      if (plain.isOk) payload['text'] = plain.value;
    }
    return Ok(payload);
  });

  SummaryComposer _composer({
    required bool remoteAuthorized,
    required bool remoteCostDisclosed,
  }) {
    final remote = _remote;
    if (remote == null) return const LocalExtractiveSummaryComposer();
    if (!remoteAuthorized || !remoteCostDisclosed) {
      throw StateError('remote summary not authorized');
    }
    return remote;
  }

  Future<List<SummaryTurn>> _turns(Tx tx, _Gate gate) async {
    final rows = await tx.query(
      '''SELECT m.message_id, m.sender_id, m.body, m.sent_at,
 (m.recalled_at IS NOT NULL) AS recalled,
 EXISTS(SELECT 1 FROM message_edits e WHERE e.message_id=m.message_id) AS edited,
 EXISTS(SELECT 1 FROM memory_source_messages ms
   JOIN encrypted_memory em ON em.id=ms.memory_id
   WHERE ms.source_message_id=m.message_id AND em.tier='t2') AS t2
FROM messages m
WHERE m.conversation_id=? AND m.kind='text' AND m.sender_id IN (?,?)
ORDER BY m.seq ASC''',
      [gate.conversationId, gate.owner, gate.aiAccount],
    );
    final turns = <SummaryTurn>[];
    String? ownerId;
    String? ownerText;
    String? ownerSentAt;
    var replies = <({String messageId, String text, String sentAt})>[];
    var excluded = false;

    void flush() {
      if (ownerId != null && !excluded && replies.isNotEmpty) {
        turns.add(
          SummaryTurn(
            ownerMessageId: ownerId!,
            ownerText: ownerText!,
            ownerSentAt: ownerSentAt!,
            replies: List.unmodifiable(replies),
          ),
        );
      }
      ownerId = null;
      ownerText = null;
      ownerSentAt = null;
      replies = <({String messageId, String text, String sentAt})>[];
      excluded = false;
    }

    for (final row in rows) {
      final messageId = row['message_id']! as String;
      final sentAt = row['sent_at']! as String;
      final tainted =
          row['recalled'] == 1 || row['edited'] == 1 || row['t2'] == 1;
      if (row['sender_id'] == gate.owner) {
        flush();
        final text = _text(row);
        ownerId = messageId;
        ownerText = text ?? '';
        ownerSentAt = sentAt;
        if (tainted || text == null) excluded = true;
      } else {
        if (ownerId == null || excluded) continue;
        final text = _text(row);
        if (tainted || text == null) {
          excluded = true;
          continue;
        }
        replies.add((messageId: messageId, text: text, sentAt: sentAt));
      }
    }
    flush();
    return turns;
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

  Future<Map<String, Object?>?> _existing(
    Tx tx,
    String owner,
    String profile,
    String sourceSetHash,
    String templateVersion,
  ) async {
    final rows = await tx.query(
      '''SELECT id,status,version,source_count,omitted_turns FROM conversation_summaries
WHERE owner_account_id=? AND ai_profile_id=? AND kind=?
  AND source_set_hash=? AND template_version=?''',
      [owner, profile, kind, sourceSetHash, templateVersion],
    );
    return rows.isEmpty ? null : rows.single;
  }

  Future<Map<String, Object?>?> _settingsRow(
    Tx tx,
    String owner,
    String profile,
  ) async => (await tx.query(
    'SELECT revision,enabled,template_version FROM owner_summary_settings'
    ' WHERE owner_account_id=? AND ai_profile_id=?',
    [owner, profile],
  )).singleOrNull;

  Future<_Gate> _gate(Tx tx, String owner, String aiId) async {
    final resolved = await _resolve(tx, owner, aiId);
    if (resolved == null) {
      return _Gate.failed(const Failure(FailureCode.notFound, 'AI not found'));
    }
    final grant = await _resolveGrant(
      tx,
      ownerAccountId: owner,
      aiProfileId: resolved.profile,
    );
    if (grant == null) {
      return _Gate.failed(
        const Failure(FailureCode.forbidden, 'Summaries not authorized'),
      );
    }
    final settings = await _settingsRow(tx, owner, resolved.profile);
    if (settings == null || settings['enabled'] != 1) {
      return _Gate.failed(
        const Failure(FailureCode.forbidden, 'Summaries not authorized'),
      );
    }
    final invalidation = (await tx.query(
      'SELECT generation FROM conversation_summary_invalidation'
      ' WHERE owner_account_id=? AND ai_profile_id=?',
      [owner, resolved.profile],
    )).singleOrNull;
    return _Gate(
      owner: owner,
      profile: resolved.profile,
      aiAccount: resolved.account,
      conversationId: grant.conversationId,
      grantRevision: grant.revision,
      generation: invalidation?['generation'] as int? ?? 0,
    );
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

  ({int limit, String? createdAt, String? id, Failure? failure}) _page(
    String? after,
    int? limit,
    int generation,
  ) {
    final bounded = limit ?? defaultLimit;
    if (bounded < 1 || bounded > maxLimit) {
      return (
        limit: 0,
        createdAt: null,
        id: null,
        failure: const Failure(
          FailureCode.invalidArgument,
          'Invalid summary limit',
        ),
      );
    }
    if (after == null || after.isEmpty) {
      return (limit: bounded, createdAt: null, id: null, failure: null);
    }
    final Object? decoded;
    try {
      decoded = jsonDecode(utf8.decode(base64Url.decode(after)));
    } on FormatException {
      return (
        limit: 0,
        createdAt: null,
        id: null,
        failure: const Failure(
          FailureCode.invalidArgument,
          'Invalid summary cursor',
        ),
      );
    }
    if (decoded is! Map ||
        decoded['g'] != generation ||
        decoded['c'] is! String ||
        decoded['i'] is! String) {
      return (
        limit: 0,
        createdAt: null,
        id: null,
        failure: const Failure(
          FailureCode.invalidArgument,
          'Invalid summary cursor',
        ),
      );
    }
    return (
      limit: bounded,
      createdAt: decoded['c']! as String,
      id: decoded['i']! as String,
      failure: null,
    );
  }

  String _cursor(int generation, Map<String, Object?> last) => base64UrlEncode(
    utf8.encode(
      jsonEncode({'g': generation, 'c': last['createdAt'], 'i': last['id']}),
    ),
  );
}

final class _Gate {
  const _Gate({
    required this.owner,
    required this.profile,
    required this.aiAccount,
    required this.conversationId,
    required this.grantRevision,
    required this.generation,
  }) : failure = null;

  const _Gate.failed(Failure failure)
    : owner = '',
      profile = '',
      aiAccount = '',
      conversationId = '',
      grantRevision = 0,
      generation = 0,
      failure = failure;

  final String owner;
  final String profile;
  final String aiAccount;
  final String conversationId;
  final int grantRevision;
  final int generation;
  final Failure? failure;
}