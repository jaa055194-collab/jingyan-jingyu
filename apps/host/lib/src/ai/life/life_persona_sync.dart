import 'package:jingyu_core/jingyu_core.dart';

import '../../storage/cipher.dart';
import '../../storage/database.dart';
import '../persona/persona_service.dart';
import 'life_engine.dart';
import 'life_rules.dart';

/// Bounded, best-effort bridge from the rule life heartbeat to the persona P2
/// layer (FR-41 P2: mood/energy/current-interest are fully autonomous and
/// driven by the life engine).
///
/// Only the P2 layer is written, through [PersonaService.selfIterate] with the
/// AI actor identity (so P0/P1 lock rules keep applying). Each change records
/// the real `activity_log` id as evidence and its reason. A persisted watermark
/// limits writes to at most one per [minInterval] per AI so the encrypted
/// persona history cannot grow without bound; no model call, no message and no
/// narrative are produced here. Any failure (missing persona, version race,
/// storage) is silently skipped — life keeps running without a P2 update.
final class LifePersonaSync {
  LifePersonaSync({
    required this.database,
    required this.cipher,
    required this.clock,
    this.minInterval = const Duration(minutes: 30),
    this.maxPerTick = 32,
  });

  final Database database;
  final ColumnCipher cipher;
  final Clock clock;
  final Duration minInterval;
  final int maxPerTick;

  /// Applies the activity records from one heartbeat tick, best effort.
  Future<void> apply(List<LifeRecord> records) async {
    var applied = 0;
    for (final record in records) {
      if (record.kind != LifeRecordKind.activity || record.state == null) {
        continue;
      }
      if (applied >= maxPerTick) return;
      try {
        if (await _applyOne(record)) applied++;
      } catch (_) {
        // A single AI/persona failure must never stop the heartbeat or others.
      }
    }
  }

  Future<bool> _applyOne(LifeRecord record) async {
    final state = record.state!;
    final rows = await database.query(
      '''
SELECT o.operator_id AS owner,a.id AS ai_account FROM ai_profile p
JOIN account a ON a.id=p.account_id AND a.kind='ai' AND a.disabled=0
JOIN ai_operator o ON o.ai_id=a.id
JOIN account h ON h.id=o.operator_id AND h.kind='human' AND h.disabled=0
WHERE p.id=?''',
      [record.ai.value],
    );
    if (rows.length != 1) return false;
    final owner = rows.single['owner'] as String;
    final aiAccount = rows.single['ai_account'] as String;
    final now = record.at.toUtc();
    final syncRows = await database.query(
      'SELECT last_synced_at FROM life_persona_sync WHERE owner_id=? AND ai_profile_id=?',
      [owner, record.ai.value],
    );
    if (syncRows.isNotEmpty) {
      final lastSynced = DateTime.tryParse(
        syncRows.single['last_synced_at'] as String,
      );
      if (lastSynced != null && now.difference(lastSynced) < minInterval) {
        return false;
      }
    }
    // The AI actor identity is required: only P2 may change autonomously.
    final persona = SqlitePersonaService.forOwner(
      ownerId: owner,
      actorAccountId: aiAccount,
      database: database,
      cipher: cipher,
      clock: clock,
    );
    final current = await persona.current(record.ai);
    final PersonaCard card;
    if (current case Ok<PersonaCard>(:final value)) {
      card = value;
    } else {
      // No initialized persona card: never auto-create one from a heartbeat.
      return false;
    }
    final desired = _p2Values(state);
    final diff = <String, String?>{
      for (final entry in desired.entries)
        if (card.layers.p2[entry.key] != entry.value) entry.key: entry.value,
    };
    if (diff.isEmpty) return false;
    final updated = await persona.selfIterate(
      record.ai,
      PersonaDiff(p2: diff),
      expectedVersion: card.version,
      reason: '生活引擎心跳',
      evidenceIds: <String>[record.id],
    );
    if (updated.isErr) return false;
    await database.execute(
      '''
INSERT INTO life_persona_sync
(owner_id,ai_profile_id,last_synced_at,last_activity_id) VALUES(?,?,?,?)
ON CONFLICT(owner_id,ai_profile_id) DO UPDATE SET
last_synced_at=excluded.last_synced_at,
last_activity_id=excluded.last_activity_id''',
      [owner, record.ai.value, now.toIso8601String(), record.id],
    );
    return true;
  }

  Map<String, String> _p2Values(LifeState state) => <String, String>{
    '当前心情': lifeMoodLabels[state.mood]!,
    '能量': '${state.energy}',
    '近期关注话题': lifeActivityLabels[state.activity]!,
  };
}
