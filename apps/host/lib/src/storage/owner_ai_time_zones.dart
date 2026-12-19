import 'package:jingyu_core/jingyu_core.dart';

import 'database.dart';

/// R3/T3: the shared `(owner, AI)` time zone row created by migration 1317.
///
/// One row serves both proactive channels (rule greeting and model
/// proactive). [timeZoneId] is authoritative once the owner confirmed an IANA
/// zone; [offsetMinutes] keeps the legacy fixed offset for pre-confirmation
/// rows and old clients. A device-reported zone is a suggestion that only
/// becomes authoritative through an explicit settings write — the host never
/// reads its own zone and never invents `+08:00`.
final class OwnerAiTimeZone {
  const OwnerAiTimeZone({
    required this.ownerId,
    required this.aiProfileId,
    required this.timeZoneId,
    required this.zoneRevision,
    required this.offsetMinutes,
    required this.switchedAt,
    required this.updatedAt,
  });

  final String ownerId;
  final String aiProfileId;
  final String? timeZoneId;
  final int zoneRevision;
  final int? offsetMinutes;

  /// UTC instant of the last zone switch; null when never switched.
  final DateTime? switchedAt;
  final DateTime updatedAt;

  static OwnerAiTimeZone? fromRow(Map<String, Object?>? row) {
    if (row == null) return null;
    DateTime? at(Object? value) => value is int
        ? DateTime.fromMillisecondsSinceEpoch(value, isUtc: true)
        : null;
    return OwnerAiTimeZone(
      ownerId: row['owner_id']! as String,
      aiProfileId: row['ai_profile_id']! as String,
      timeZoneId: row['time_zone_id'] as String?,
      zoneRevision: row['zone_revision']! as int,
      offsetMinutes: row['offset_minutes'] as int?,
      switchedAt: at(row['switched_at']),
      updatedAt: at(row['updated_at']) ??
          DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
    );
  }
}

/// Row-level reads/writes of `owner_ai_time_zones`. Zone *orchestration*
/// (revision bump, slot revocation, watermark advance) lives with the
/// proactive planners; this helper only owns the durable row so other modules
/// (agent schedules, scheduled messages) can project local times without
/// importing the life module.
abstract final class OwnerAiTimeZones {
  static Future<OwnerAiTimeZone?> readInTx(
    Tx tx,
    String ownerId,
    String aiProfileId,
  ) async => OwnerAiTimeZone.fromRow(
    (await tx.query(
      'SELECT * FROM owner_ai_time_zones WHERE owner_id=? AND ai_profile_id=?',
      [ownerId, aiProfileId],
    )).singleOrNull,
  );

  static Future<OwnerAiTimeZone?> read(
    Database db,
    String ownerId,
    String aiProfileId,
  ) async => OwnerAiTimeZone.fromRow(
    (await db.query(
      'SELECT * FROM owner_ai_time_zones WHERE owner_id=? AND ai_profile_id=?',
      [ownerId, aiProfileId],
    )).singleOrNull,
  );

  /// Resolves the effective zone for one owner/AI pair.
  ///
  /// Precedence: the shared row's IANA id, then its stored offset, then the
  /// legacy per-plan [legacyOffsetMinutes]. An unknown IANA id is *unknown*
  /// rather than a silent fallback to the offset (that would fabricate local
  /// times for a zone whose rules the host does not know).
  static ScheduleTimeResolver resolverFor(
    OwnerAiTimeZone? zone, {
    int? legacyOffsetMinutes,
  }) {
    if (zone?.timeZoneId != null) {
      return ScheduleTimeResolver.resolve(timeZoneId: zone!.timeZoneId);
    }
    final offset = zone?.offsetMinutes ?? legacyOffsetMinutes;
    return ScheduleTimeResolver.resolve(offsetMinutes: offset);
  }
}
