import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:jingyu_core/jingyu_core.dart';

import '../storage/database.dart';

/// Trusted route context for the brain liveness settings route. The caller's
/// bearer, account and device are re-checked together against live storage
/// inside the settings transaction; nothing is taken from the request body.
typedef BrainLivenessCaller = ({String owner, String device, String bearer});

/// One compare-and-set update of the per-AI liveness switches.
typedef BrainLivenessUpdate = ({
  int expectedRevision,
  bool paddingEnabled,
  bool pacingEnabled,
});

/// Effective switches used by the reply pipeline. The 1-4s pacing delay is on
/// until the owner turns it off for that AI. [paddingEnabled] is retained for
/// stored settings and the settings route only: the reply pipeline no longer
/// sends a separate S1 padding line, whatever this flag says.
typedef BrainLivenessSwitches = ({bool paddingEnabled, bool pacingEnabled});

/// Per-AI, owner-scoped switches for the fast/slow reply pipeline (FR-46).
///
/// This service only stores the two user-facing toggles; classification,
/// routing, memes, domains and pacing live in the reply pipeline itself. A
/// missing row means the product defaults, never "off".
final class BrainLivenessSettings {
  BrainLivenessSettings({required this.database, required this.clock});

  final Database database;
  final Clock clock;

  /// Product defaults (FR-46): pacing on. The padding flag keeps its historical
  /// default for stored rows; it no longer changes what the reply path sends.
  static const BrainLivenessSwitches defaults = (
    paddingEnabled: true,
    pacingEnabled: true,
  );

  /// Trusted internal read for the automatic reply path. No auth boundary here:
  /// the caller is already inside the authenticated owner-direct grant.
  Future<BrainLivenessSwitches> effective(String owner, AiId ai) async {
    final rows = await database.query(
      '''
SELECT padding_enabled,pacing_enabled FROM brain_liveness_settings
WHERE owner_id=? AND ai_profile_id=?''',
      [owner, ai.value],
    );
    return _switches(rows.firstOrNull);
  }

  /// Authenticated read/write used by the HTTP settings route.
  ///
  /// [update] is nullable: null reads the current settings, a non-null value
  /// performs one revision-checked write. When [update] is null the response is
  /// a stable snapshot with the effective switches after product defaults.
  Future<Result<Map<String, Object?>>> settings(
    BrainLivenessCaller caller,
    AiId ai, {
    BrainLivenessUpdate? update,
  }) => database.transaction((tx) async {
    final denied = await _callerFailure(tx, caller);
    if (denied != null) return Err(denied);
    final owner = caller.owner;
    if (!await _ownedAi(tx, owner, ai)) {
      return err(FailureCode.notFound, 'No brain liveness settings');
    }
    final row = (await tx.query(
      'SELECT * FROM brain_liveness_settings WHERE owner_id=? AND ai_profile_id=?',
      [owner, ai.value],
    )).firstOrNull;
    final revision = row?['revision'] as int? ?? 0;
    if (update != null) {
      if (update.expectedRevision < 0) {
        return err(FailureCode.invalidArgument, 'Invalid liveness settings');
      }
      if (update.expectedRevision != revision) {
        return err(FailureCode.conflict, 'Settings version conflict');
      }
      await tx.execute(
        '''
INSERT INTO brain_liveness_settings
(owner_id,ai_profile_id,padding_enabled,pacing_enabled,revision,updated_at)
VALUES(?,?,?,?,?,?) ON CONFLICT(owner_id,ai_profile_id) DO UPDATE SET
padding_enabled=excluded.padding_enabled,
pacing_enabled=excluded.pacing_enabled,
revision=excluded.revision,
updated_at=excluded.updated_at''',
        [
          owner,
          ai.value,
          update.paddingEnabled ? 1 : 0,
          update.pacingEnabled ? 1 : 0,
          revision + 1,
          clock.now().toUtc().toIso8601String(),
        ],
      );
    }
    final current = update == null
        ? row
        : (await tx.query(
                'SELECT * FROM brain_liveness_settings WHERE owner_id=? AND ai_profile_id=?',
                [owner, ai.value],
              ))
              .firstOrNull;
    return Ok(_snapshot(current));
  });

  BrainLivenessSwitches _switches(Map<String, Object?>? row) {
    if (row == null) return defaults;
    return (
      paddingEnabled: _flag(row['padding_enabled']),
      pacingEnabled: _flag(row['pacing_enabled']),
    );
  }

  Map<String, Object?> _snapshot(Map<String, Object?>? row) {
    final switches = _switches(row);
    return <String, Object?>{
      'revision': row?['revision'] as int? ?? 0,
      'paddingEnabled': switches.paddingEnabled,
      'pacingEnabled': switches.pacingEnabled,
      'defaults': row == null,
      'updatedAt': row?['updated_at'] as String?,
    };
  }

  static bool _flag(Object? value) => value == 1;

  Future<bool> _ownedAi(Tx tx, String owner, AiId ai) async => (await tx.query(
    '''
SELECT 1 FROM ai_profile p
JOIN account a ON a.id=p.account_id AND a.kind='ai' AND a.disabled=0
JOIN ai_operator o ON o.ai_id=a.id AND o.operator_id=?
JOIN account h ON h.id=o.operator_id AND h.kind='human' AND h.disabled=0
WHERE p.id=?''',
    [owner, ai.value],
  )).isNotEmpty;

  Future<Failure?> _callerFailure(Tx tx, BrainLivenessCaller caller) async {
    if (caller.bearer.length != 22) {
      return const Failure(FailureCode.unauthenticated, 'Invalid credentials');
    }
    final rows = await tx.query(
      '''
SELECT a.kind FROM device d JOIN refresh_token r ON r.device_id=d.id
JOIN account a ON a.id=d.account_id AND a.disabled=0
WHERE d.id=? AND d.account_id=? AND d.access_hash=? AND d.access_expires>?''',
      [
        caller.device,
        caller.owner,
        sha256.convert(utf8.encode(caller.bearer)).toString(),
        clock.now().toUtc().millisecondsSinceEpoch,
      ],
    );
    if (rows.length != 1) {
      return const Failure(FailureCode.unauthenticated, 'Invalid credentials');
    }
    return rows.single['kind'] == 'human'
        ? null
        : const Failure(FailureCode.notFound, 'No brain liveness settings');
  }
}
