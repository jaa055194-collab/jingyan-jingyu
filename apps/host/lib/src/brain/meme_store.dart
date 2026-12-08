import 'dart:convert';
import 'dart:math';

import 'package:jingyu_core/jingyu_core.dart';

import '../storage/database.dart';
import 'brain_content.dart';
import 'meme_library.dart';

/// Persisted FR-47 meme library.
///
/// Layer ownership is deliberately not configurable through request payloads:
/// * [MemeLayer.general] entries exist only in shipped code and are never
///   inserted, updated or deleted by this store;
/// * [MemeLayer.circle] rows are user-defined, visible to the whole host circle,
///   and editable only by the owner who created them;
/// * [MemeLayer.personal] rows are visible and editable only by their owner and
///   one AI profile.
///
/// AI output never calls [create]. It may only call [propose], which writes a
/// pending proposal; [decideProposal] creates the personal meme on owner
/// approval. The direct-create path always records `source=user` and does not
/// accept an owner, source, layer=general or AI-controlled id from the client.
final class MemeLibraryStore {
  MemeLibraryStore({
    required Database database,
    required Clock clock,
    String Function(String prefix)? newId,
  }) : _database = database,
       _clock = clock,
       _newId = newId ?? _randomId;

  final Database _database;
  final Clock _clock;
  final String Function(String prefix) _newId;

  static final Random _random = Random.secure();

  static const int maxReplyCodePoints = 120;
  static const int maxTriggerCount = 20;
  static const int maxTriggerCodePoints = 120;
  static const int maxKeywordCount = 20;
  static const int maxKeywordCodePoints = 40;
  static const int maxReasonCodePoints = 500;

  static String _randomId(String prefix) {
    final bytes = List<int>.generate(16, (_) => _random.nextInt(256));
    return '$prefix${bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join()}';
  }

  /// Every non-expired circle/personal entry visible to this owner/AI pair.
  /// General built-ins remain code-only and are added by the caller.
  ///
  /// [tx] is required when the caller already owns a database transaction (the
  /// owner-reply observer does); issuing an outer query there would be rejected
  /// and silently degrade S1 to built-ins only.
  Future<Result<List<Meme>>> activeForReply({
    required String ownerAccountId,
    required AiId ai,
    Tx? tx,
  }) async {
    try {
      validateId(ownerAccountId, kind: 'owner');
    } on FormatException {
      return err(FailureCode.invalidArgument, 'Invalid owner');
    }
    final now = _clock.now().toUtc().toIso8601String();
    final sql = '''
SELECT * FROM brain_memes
WHERE ((layer='circle') OR (layer='personal' AND owner_id=? AND ai_profile_id=?))
  AND (expires_at IS NULL OR expires_at > ?)
ORDER BY created_at, id''';
    final args = [ownerAccountId, ai.value, now];
    final rows = tx == null
        ? await _database.query(sql, args)
        : await tx.query(sql, args);
    final memes = <Meme>[];
    for (final row in rows) {
      final meme = _memeFromRow(row);
      if (meme != null) memes.add(meme);
    }
    return Ok(List<Meme>.unmodifiable(memes));
  }

  /// Lists built-in general entries and all user entries visible to [ai].
  Future<Result<Map<String, Object?>>> list({
    required String ownerAccountId,
    required AiId ai,
  }) async {
    if (!await _ownsAi(ownerAccountId, ai)) {
      return err(FailureCode.notFound, 'AI not found');
    }
    final now = _clock.now().toUtc().toIso8601String();
    final rows = await _database.query(
      '''
SELECT * FROM brain_memes
WHERE ((layer='circle') OR (layer='personal' AND owner_id=? AND ai_profile_id=?))
  AND (expires_at IS NULL OR expires_at > ?)
ORDER BY layer, created_at, id''',
      [ownerAccountId, ai.value, now],
    );
    final items = <Map<String, Object?>>[
      for (final meme in builtinGeneralMemes())
        _itemJson(
          meme: meme,
          source: 'builtin',
          canEdit: false,
          ownerId: null,
          createdAt: null,
        ),
      for (final row in rows)
        _itemJson(
          meme: _memeFromRow(row)!,
          source: row['source']! as String,
          canEdit: row['owner_id'] == ownerAccountId,
          ownerId: row['owner_id'] as String?,
          createdAt: row['created_at'] as String,
        ),
    ];
    return Ok(<String, Object?>{
      'items': List<Map<String, Object?>>.unmodifiable(items),
      'counts': <String, int>{
        'general': items.where((item) => item['layer'] == 'general').length,
        'circle': items.where((item) => item['layer'] == 'circle').length,
        'personal': items.where((item) => item['layer'] == 'personal').length,
        'editable': items.where((item) => item['canEdit'] == true).length,
      },
    });
  }

  /// Creates a user-defined circle or personal entry.
  ///
  /// `general` is rejected here, not merely hidden by the UI, so a request
  /// cannot claim to edit the product-shipped layer.
  Future<Result<Map<String, Object?>>> create({
    required String ownerAccountId,
    required AiId ai,
    required MemeLayer layer,
    required String reply,
    List<String> regexTriggers = const <String>[],
    List<String> keywords = const <String>[],
    String? occasion,
    String? relationship,
    DateTime? expiresAt,
  }) async {
    if (layer == MemeLayer.general) {
      return err(FailureCode.invalidArgument, 'General layer is read-only');
    }
    final draft = _validatedDraft(
      reply: reply,
      regexTriggers: regexTriggers,
      keywords: keywords,
      occasion: occasion,
      relationship: relationship,
      expiresAt: expiresAt,
    );
    if (draft == null) {
      return err(FailureCode.invalidArgument, 'Invalid meme');
    }
    if (!await _ownsAi(ownerAccountId, ai)) {
      return err(FailureCode.notFound, 'AI not found');
    }
    final id = _newId('meme_');
    final createdAt = _clock.now().toUtc().toIso8601String();
    try {
      await _database.execute(
        '''
INSERT INTO brain_memes
(id,layer,owner_id,ai_profile_id,reply,regex_triggers,keywords,occasion,
 relationship,expires_at,source,created_at)
VALUES(?,?,?,?,?,?,?,?,?,?,?,?)''',
        [
          id,
          layer.name,
          ownerAccountId,
          layer == MemeLayer.personal ? ai.value : null,
          draft.reply,
          jsonEncode(draft.regexTriggers),
          jsonEncode(draft.keywords),
          draft.occasion,
          draft.relationship,
          draft.expiresAt?.toIso8601String(),
          'user',
          createdAt,
        ],
      );
    } on Object {
      return err(FailureCode.internal, 'Could not store meme');
    }
    final meme = Meme(
      id: id,
      layer: layer,
      reply: draft.reply,
      regexTriggers: draft.regexTriggers,
      keywords: draft.keywords,
      occasion: draft.occasion,
      relationship: draft.relationship,
      expiresAt: draft.expiresAt,
    );
    return Ok(<String, Object?>{
      'item': _itemJson(
        meme: meme,
        source: 'user',
        canEdit: true,
        ownerId: ownerAccountId,
        createdAt: createdAt,
      ),
    });
  }

  /// Replaces all editable fields of one user-defined entry.
  Future<Result<Map<String, Object?>>> update({
    required String ownerAccountId,
    required AiId ai,
    required String memeId,
    required String reply,
    List<String> regexTriggers = const <String>[],
    List<String> keywords = const <String>[],
    String? occasion,
    String? relationship,
    DateTime? expiresAt,
  }) async {
    final draft = _validatedDraft(
      reply: reply,
      regexTriggers: regexTriggers,
      keywords: keywords,
      occasion: occasion,
      relationship: relationship,
      expiresAt: expiresAt,
    );
    if (draft == null) {
      return err(FailureCode.invalidArgument, 'Invalid meme');
    }
    final row = await _editableRow(ownerAccountId, ai, memeId);
    if (row == null) return err(FailureCode.notFound, 'Meme not found');
    await _database.execute(
      '''
UPDATE brain_memes SET reply=?,regex_triggers=?,keywords=?,occasion=?,
 relationship=?,expires_at=? WHERE id=?''',
      [
        draft.reply,
        jsonEncode(draft.regexTriggers),
        jsonEncode(draft.keywords),
        draft.occasion,
        draft.relationship,
        draft.expiresAt?.toIso8601String(),
        memeId,
      ],
    );
    final meme = Meme(
      id: memeId,
      layer: row['layer'] == 'circle' ? MemeLayer.circle : MemeLayer.personal,
      reply: draft.reply,
      regexTriggers: draft.regexTriggers,
      keywords: draft.keywords,
      occasion: draft.occasion,
      relationship: draft.relationship,
      expiresAt: draft.expiresAt,
    );
    return Ok(<String, Object?>{
      'item': _itemJson(
        meme: meme,
        source: row['source']! as String,
        canEdit: true,
        ownerId: ownerAccountId,
        createdAt: row['created_at'] as String,
      ),
    });
  }

  /// Deletes one editable user-defined entry. General entries are not rows and
  /// therefore always remain 404 here.
  Future<Result<Map<String, Object?>>> delete({
    required String ownerAccountId,
    required AiId ai,
    required String memeId,
  }) async {
    final row = await _editableRow(ownerAccountId, ai, memeId);
    if (row == null) return err(FailureCode.notFound, 'Meme not found');
    await _database.execute('DELETE FROM brain_memes WHERE id=?', [memeId]);
    return Ok(<String, Object?>{'deleted': true, 'id': memeId});
  }

  /// Records an AI proposal. This never creates a usable meme.
  Future<Result<Map<String, Object?>>> propose({
    required String ownerAccountId,
    required AiId ai,
    required String suggestedReply,
    List<String> regexTriggers = const <String>[],
    List<String> keywords = const <String>[],
    String? occasion,
    String? relationship,
    DateTime? expiresAt,
    String? reason,
  }) async {
    final draft = _validatedDraft(
      reply: suggestedReply,
      regexTriggers: regexTriggers,
      keywords: keywords,
      occasion: occasion,
      relationship: relationship,
      expiresAt: expiresAt,
    );
    if (draft == null || !_validReason(reason)) {
      return err(FailureCode.invalidArgument, 'Invalid meme proposal');
    }
    if (!await _ownsAi(ownerAccountId, ai)) {
      return err(FailureCode.notFound, 'AI not found');
    }
    final id = _newId('proposal_');
    final createdAt = _clock.now().toUtc().toIso8601String();
    await _database.execute(
      '''
INSERT INTO brain_meme_proposals
(id,owner_id,ai_profile_id,suggested_reply,regex_triggers,keywords,occasion,
 relationship,expires_at,reason,status,created_at,decided_at)
VALUES(?,?,?,?,?,?,?,?,?,?,'pending',?,NULL)''',
      [
        id,
        ownerAccountId,
        ai.value,
        draft.reply,
        jsonEncode(draft.regexTriggers),
        jsonEncode(draft.keywords),
        draft.occasion,
        draft.relationship,
        draft.expiresAt?.toIso8601String(),
        reason?.trim(),
        createdAt,
      ],
    );
    return Ok(<String, Object?>{
      'item': _proposalJson((
        id: id,
        status: 'pending',
        reply: draft.reply,
        regexTriggers: draft.regexTriggers,
        keywords: draft.keywords,
        occasion: draft.occasion,
        relationship: draft.relationship,
        expiresAt: draft.expiresAt,
        reason: reason?.trim(),
        createdAt: createdAt,
        decidedAt: null,
      )),
    });
  }

  /// Lists pending proposals for the owner/AI pair. Resolved proposals are not
  /// returned, matching the inbox convention that only pending work is shown.
  Future<Result<Map<String, Object?>>> proposals({
    required String ownerAccountId,
    required AiId ai,
  }) async {
    if (!await _ownsAi(ownerAccountId, ai)) {
      return err(FailureCode.notFound, 'AI not found');
    }
    final rows = await _database.query(
      '''
SELECT * FROM brain_meme_proposals
WHERE owner_id=? AND ai_profile_id=? AND status='pending'
ORDER BY created_at, id''',
      [ownerAccountId, ai.value],
    );
    return Ok(<String, Object?>{
      'items': List<Map<String, Object?>>.unmodifiable(<Map<String, Object?>>[
        for (final row in rows) _proposalRowJson(row),
      ]),
      'count': rows.length,
    });
  }

  /// Applies the owner's decision. Only `approve` creates a personal meme; no
  /// request field can choose another layer or bypass this transition.
  Future<Result<Map<String, Object?>>> decideProposal({
    required String ownerAccountId,
    required AiId ai,
    required String proposalId,
    required String decision,
  }) async {
    if (decision != 'approve' && decision != 'reject') {
      return err(FailureCode.invalidArgument, 'Invalid decision');
    }
    if (!await _ownsAi(ownerAccountId, ai)) {
      return err(FailureCode.notFound, 'AI not found');
    }
    return _database.transaction((tx) async {
      final rows = await tx.query(
        '''
SELECT * FROM brain_meme_proposals
WHERE id=? AND owner_id=? AND ai_profile_id=?''',
        [proposalId, ownerAccountId, ai.value],
      );
      if (rows.isEmpty) return err(FailureCode.notFound, 'Proposal not found');
      final row = rows.single;
      if (row['status'] != 'pending') {
        return err(FailureCode.conflict, 'Proposal already resolved');
      }
      final decidedAt = _clock.now().toUtc().toIso8601String();
      if (decision == 'reject') {
        await tx.execute(
          "UPDATE brain_meme_proposals SET status='rejected',decided_at=? WHERE id=?",
          [decidedAt, proposalId],
        );
        return Ok(<String, Object?>{
          'proposal': _proposalJson((
            id: proposalId,
            status: 'rejected',
            reply: row['suggested_reply']! as String,
            regexTriggers: _stringList(row['regex_triggers']),
            keywords: _stringList(row['keywords']),
            occasion: row['occasion'] as String?,
            relationship: row['relationship'] as String?,
            expiresAt: _date(row['expires_at']),
            reason: row['reason'] as String?,
            createdAt: row['created_at']! as String,
            decidedAt: decidedAt,
          )),
        });
      }
      final memeId = 'meme-$proposalId';
      final reply = row['suggested_reply']! as String;
      final regexTriggers = _stringList(row['regex_triggers']);
      final keywords = _stringList(row['keywords']);
      final occasion = row['occasion'] as String?;
      final relationship = row['relationship'] as String?;
      final expiresAt = _date(row['expires_at']);
      await tx.execute(
        '''
INSERT INTO brain_memes
(id,layer,owner_id,ai_profile_id,reply,regex_triggers,keywords,occasion,
 relationship,expires_at,source,created_at)
VALUES(?,?,?,?,?,?,?,?,?,?,?,?)''',
        [
          memeId,
          'personal',
          ownerAccountId,
          ai.value,
          reply,
          jsonEncode(regexTriggers),
          jsonEncode(keywords),
          occasion,
          relationship,
          expiresAt?.toIso8601String(),
          'ai_approved',
          row['created_at']! as String,
        ],
      );
      await tx.execute(
        "UPDATE brain_meme_proposals SET status='approved',decided_at=? WHERE id=?",
        [decidedAt, proposalId],
      );
      return Ok(<String, Object?>{
        'proposal': _proposalJson((
          id: proposalId,
          status: 'approved',
          reply: reply,
          regexTriggers: regexTriggers,
          keywords: keywords,
          occasion: occasion,
          relationship: relationship,
          expiresAt: expiresAt,
          reason: row['reason'] as String?,
          createdAt: row['created_at']! as String,
          decidedAt: decidedAt,
        )),
        'meme': _itemJson(
          meme: Meme(
            id: memeId,
            layer: MemeLayer.personal,
            reply: reply,
            regexTriggers: regexTriggers,
            keywords: keywords,
            occasion: occasion,
            relationship: relationship,
            expiresAt: expiresAt,
          ),
          source: 'ai_approved',
          canEdit: true,
          ownerId: ownerAccountId,
          createdAt: row['created_at'] as String,
        ),
      });
    });
  }

  Future<bool> _ownsAi(String ownerAccountId, AiId ai) async {
    if (ownerAccountId.isEmpty || ownerAccountId.length > 64) return false;
    final rows = await _database.query(
      '''
SELECT 1 FROM ai_profile p
JOIN account a ON a.id=p.account_id AND a.kind='ai' AND a.disabled=0
JOIN ai_operator o ON o.ai_id=a.id AND o.operator_id=?
JOIN account h ON h.id=o.operator_id AND h.kind='human' AND h.disabled=0
WHERE p.id=?''',
      [ownerAccountId, ai.value],
    );
    return rows.length == 1;
  }

  Future<Map<String, Object?>?> _editableRow(
    String ownerAccountId,
    AiId ai,
    String memeId,
  ) async {
    if (!_validId(memeId)) return null;
    final rows = await _database.query('SELECT * FROM brain_memes WHERE id=?', [
      memeId,
    ]);
    if (rows.isEmpty) return null;
    final row = rows.single;
    if (row['source'] != 'user' && row['source'] != 'ai_approved') return null;
    final layer = row['layer'];
    if (layer == 'circle') {
      return row['owner_id'] == ownerAccountId ? row : null;
    }
    if (layer == 'personal') {
      return row['owner_id'] == ownerAccountId &&
              row['ai_profile_id'] == ai.value
          ? row
          : null;
    }
    return null;
  }

  Meme? _memeFromRow(Map<String, Object?> row) {
    try {
      return Meme(
        id: row['id']! as String,
        layer: row['layer'] == 'circle' ? MemeLayer.circle : MemeLayer.personal,
        reply: row['reply']! as String,
        regexTriggers: _stringList(row['regex_triggers']),
        keywords: _stringList(row['keywords']),
        occasion: row['occasion'] as String?,
        relationship: row['relationship'] as String?,
        expiresAt: _date(row['expires_at']),
      );
    } on Object {
      return null;
    }
  }

  Map<String, Object?> _itemJson({
    required Meme meme,
    required String source,
    required bool canEdit,
    required String? ownerId,
    required String? createdAt,
  }) => <String, Object?>{
    'id': meme.id,
    'layer': meme.layer.name,
    'reply': meme.reply,
    'regexTriggers': meme.regexTriggers,
    'keywords': meme.keywords,
    'occasion': meme.occasion,
    'relationship': meme.relationship,
    'expiresAt': meme.expiresAt?.toUtc().toIso8601String(),
    'source': source,
    'canEdit': canEdit,
    'ownerId': ownerId,
    'createdAt': createdAt,
  };

  Map<String, Object?> _proposalRowJson(Map<String, Object?> row) =>
      _proposalJson((
        id: row['id']! as String,
        status: row['status']! as String,
        reply: row['suggested_reply']! as String,
        regexTriggers: _stringList(row['regex_triggers']),
        keywords: _stringList(row['keywords']),
        occasion: row['occasion'] as String?,
        relationship: row['relationship'] as String?,
        expiresAt: _date(row['expires_at']),
        reason: row['reason'] as String?,
        createdAt: row['created_at']! as String,
        decidedAt: row['decided_at'] as String?,
      ));

  Map<String, Object?> _proposalJson(
    ({
      String id,
      String status,
      String reply,
      List<String> regexTriggers,
      List<String> keywords,
      String? occasion,
      String? relationship,
      DateTime? expiresAt,
      String? reason,
      String createdAt,
      String? decidedAt,
    })
    proposal,
  ) => <String, Object?>{
    'id': proposal.id,
    'status': proposal.status,
    'reply': proposal.reply,
    'regexTriggers': proposal.regexTriggers,
    'keywords': proposal.keywords,
    'occasion': proposal.occasion,
    'relationship': proposal.relationship,
    'expiresAt': proposal.expiresAt?.toUtc().toIso8601String(),
    'reason': proposal.reason,
    'createdAt': proposal.createdAt,
    'decidedAt': proposal.decidedAt,
  };

  ({
    String reply,
    List<String> regexTriggers,
    List<String> keywords,
    String? occasion,
    String? relationship,
    DateTime? expiresAt,
  })?
  _validatedDraft({
    required String reply,
    required List<String> regexTriggers,
    required List<String> keywords,
    required String? occasion,
    required String? relationship,
    required DateTime? expiresAt,
  }) {
    final trimmedReply = reply.trim();
    if (trimmedReply.isEmpty ||
        trimmedReply.runes.length > maxReplyCodePoints) {
      return null;
    }
    if (regexTriggers.length > maxTriggerCount ||
        keywords.length > maxKeywordCount) {
      return null;
    }
    final triggers = <String>[];
    for (final pattern in regexTriggers) {
      if (pattern.isEmpty || pattern.runes.length > maxTriggerCodePoints) {
        return null;
      }
      try {
        RegExp(pattern);
      } on FormatException {
        return null;
      }
      triggers.add(pattern);
    }
    final words = <String>[];
    for (final keyword in keywords) {
      final trimmed = keyword.trim();
      if (trimmed.isEmpty || trimmed.runes.length > maxKeywordCodePoints) {
        return null;
      }
      words.add(trimmed);
    }
    if (occasion != null && occasion != 'group' && occasion != 'private') {
      return null;
    }
    if (relationship != null && !_validId(relationship)) return null;
    if (expiresAt != null && !expiresAt.isUtc) return null;
    return (
      reply: trimmedReply,
      regexTriggers: List<String>.unmodifiable(triggers),
      keywords: List<String>.unmodifiable(words),
      occasion: occasion,
      relationship: relationship,
      expiresAt: expiresAt,
    );
  }

  bool _validReason(String? reason) {
    if (reason == null) return true;
    final trimmed = reason.trim();
    return trimmed.isEmpty || trimmed.runes.length <= maxReasonCodePoints;
  }

  static bool _validId(String value) {
    try {
      validateId(value);
      return true;
    } on FormatException {
      return false;
    }
  }

  static List<String> _stringList(Object? value) {
    if (value is! String) return const <String>[];
    final decoded = jsonDecode(value);
    if (decoded is! List) return const <String>[];
    return List<String>.unmodifiable(
      decoded.whereType<String>().toList(growable: false),
    );
  }

  static DateTime? _date(Object? value) =>
      value is String ? DateTime.tryParse(value)?.toUtc() : null;
}
