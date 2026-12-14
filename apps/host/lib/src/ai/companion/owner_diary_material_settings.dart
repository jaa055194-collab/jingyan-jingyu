import 'package:jingyu_core/jingyu_core.dart';

import '../../storage/database.dart';

/// Per-owner, per-AI switches for what a diary entry may be written from.
///
/// Both switches default to **off**: a missing row means "no itinerary, no
/// chat", and reading never writes a row. Turning one on is an explicit owner
/// action with its own disclosure, because the diary model call then receives
/// that material for this AI:
///
/// * `readItinerary` — her own plan for that day (time, activity, place, note);
/// * `readChat` — the owner↔AI private chat of that day, bounded and
///   untrusted, never the whole history.
///
/// The service only stores the two switches. It never reads, stores or returns
/// any message text, plan text or model output.
final class OwnerDiaryMaterialSettings {
  OwnerDiaryMaterialSettings({required Database database, required Clock clock})
    : _database = database,
      _clock = clock;

  final Database _database;
  final Clock _clock;

  /// The two switches for this owner+AI; both false when there is no row.
  Future<({bool readItinerary, bool readChat})> switchesFor({
    required String owner,
    required String aiProfileId,
  }) async {
    try {
      final row = (await _database.query(
        'SELECT read_itinerary,read_chat FROM owner_diary_material_settings '
        'WHERE owner_account_id=? AND ai_profile_id=?',
        [owner, aiProfileId],
      )).singleOrNull;
      return (
        readItinerary: row != null && row['read_itinerary'] == 1,
        readChat: row != null && row['read_chat'] == 1,
      );
    } catch (_) {
      // A database that has not run migration 639 has no table: the product
      // default (both off) applies and the diary keeps its existing material.
      return (readItinerary: false, readChat: false);
    }
  }

  /// Owner-only read (and optional CAS write) of the two switches.
  Future<Result<Map<String, Object?>>> settings({
    required String owner,
    required String aiId,
    ({int expectedRevision, bool readItinerary, bool readChat})? write,
  }) => _database.transaction((tx) async {
    final profile = await _resolveProfile(tx, owner, aiId);
    if (profile == null) {
      return err(FailureCode.notFound, 'AI not found');
    }
    final row = await _row(tx, owner, profile);
    final revision = row?['revision'] as int? ?? 0;
    if (write == null) return Ok(_render(revision, row));
    if (write.expectedRevision < 0) {
      return err(
        FailureCode.invalidArgument,
        'Invalid diary material revision',
      );
    }
    if (write.expectedRevision != revision) {
      return err(FailureCode.conflict, 'Diary material revision changed');
    }
    final next = revision + 1;
    final now = _clock.now().toUtc().toIso8601String();
    try {
      await tx.execute(
        '''
INSERT INTO owner_diary_material_settings
(owner_account_id,ai_profile_id,read_itinerary,read_chat,revision,updated_at)
VALUES(?,?,?,?,?,?) ON CONFLICT(owner_account_id,ai_profile_id) DO UPDATE SET
read_itinerary=excluded.read_itinerary,read_chat=excluded.read_chat,
revision=excluded.revision,updated_at=excluded.updated_at''',
        [
          owner,
          profile,
          write.readItinerary ? 1 : 0,
          write.readChat ? 1 : 0,
          next,
          now,
        ],
      );
    } catch (_) {
      return err(
        FailureCode.unavailable,
        'Diary material schema is out of date; run pending migrations',
      );
    }
    await tx.execute(
      'INSERT INTO audit_log(at,actor_id,action,target_kind,target_id,meta) VALUES(?,?,?,?,?,?)',
      [
        now,
        owner,
        'owner_diary_material.settings',
        'ai_profile',
        profile,
        '{"readItinerary":${write.readItinerary ? 'true' : 'false'},'
            '"readChat":${write.readChat ? 'true' : 'false'},"revision":$next}',
      ],
    );
    return Ok(_render(next, await _row(tx, owner, profile)));
  });

  Map<String, Object?> _render(int revision, Map<String, Object?>? row) => {
    'revision': revision,
    'readItinerary': row != null && row['read_itinerary'] == 1,
    'readChat': row != null && row['read_chat'] == 1,
    'defaults': row == null,
    'updatedAt': row?['updated_at'] as String?,
  };

  Future<Map<String, Object?>?> _row(
    Tx tx,
    String owner,
    String profile,
  ) async {
    try {
      return (await tx.query(
        'SELECT read_itinerary,read_chat,revision,updated_at '
        'FROM owner_diary_material_settings '
        'WHERE owner_account_id=? AND ai_profile_id=?',
        [owner, profile],
      )).singleOrNull;
    } catch (_) {
      // Pre-639 schema: no table, so the product default (both off) is
      // rendered and a write above fails with an actionable error.
      return null;
    }
  }

  /// Resolves an AI profile id or AI account id to exactly one owned, enabled
  /// profile of the current human operator. Zero or ambiguous matches fail
  /// closed.
  Future<String?> _resolveProfile(Tx tx, String owner, String aiId) async {
    final rows = await tx.query(
      '''
SELECT p.id FROM ai_profile p
JOIN account a ON a.id=p.account_id AND a.kind='ai' AND a.disabled=0
JOIN ai_operator o ON o.ai_id=a.id AND o.operator_id=?
JOIN account h ON h.id=o.operator_id AND h.kind='human' AND h.disabled=0
WHERE p.id=? OR p.account_id=?''',
      [owner, aiId, aiId],
    );
    if (rows.length != 1) return null;
    return rows.single['id'] as String;
  }
}
