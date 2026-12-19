import '../../storage/migrations.dart';

/// R3/T3 migration 1317: one shared IANA time zone per `(owner, AI)`.
///
/// The rule greeting and the model proactive read the *same* row, so a zone
/// switch can never split their local days. `time_zone_id` is authoritative
/// once set; `offset_minutes` is retained for legacy clients and for the
/// pre-confirmation fixed-offset behaviour. `zone_revision` increments on
/// every switch (including clearing back to the legacy offset) and
/// `switched_at` records the switch instant (UTC ms) — the planners advance
/// their scan watermark to it so no past window is replayed after a switch.
/// A device-reported zone is only ever a suggestion written by an explicit
/// settings call; the host never adopts its own zone.
const ownerAiTimeZoneMigration = Migration(
  1317,
  'shared owner/AI IANA time zone with zone revision',
  '''
CREATE TABLE owner_ai_time_zones (
  owner_id TEXT NOT NULL REFERENCES account(id) ON DELETE CASCADE,
  ai_profile_id TEXT NOT NULL REFERENCES ai_profile(id) ON DELETE CASCADE,
  time_zone_id TEXT CHECK(time_zone_id IS NULL OR length(time_zone_id) BETWEEN 1 AND 64),
  zone_revision INTEGER NOT NULL DEFAULT 0 CHECK(zone_revision>=0),
  offset_minutes INTEGER,
  switched_at INTEGER,
  updated_at INTEGER NOT NULL,
  PRIMARY KEY(owner_id,ai_profile_id)
);
''',
);

/// R3/T3 migration 1318: durable occurrence evidence and deferral reasons.
///
/// * `proactive_receipts.nominal_at` — the original plan point (UTC ms) whose
///   local day/minute key identifies the logical occurrence. Kept for terminal
///   rows too, so a zone switch skip stays explainable after the fact.
/// * `proactive_receipts.sent_at` — the actual send instant (UTC ms).
/// * `proactive_receipts.time_zone_id` / `zone_revision` — the zone that was
///   authoritative when the occurrence was sent. Together with the slot id,
///   client message id and the quota rows (`last_sent_at`) this preserves a
///   sent occurrence's original plan day, stable source identity, real send
///   UTC and cooldown evidence across later zone switches.
/// * `proactive_slots.defer_reason` — why the slot is waiting (`quiet`,
///   `quota_ai_cooldown`, …) so the settings read can explain a pending skip
///   for both channels, including the rule greeting which has no attempts.
/// * `owner_model_proactive.offset_reported` /
///   `owner_rule_greetings.offset_reported` — the legacy CHECK requires
///   `offset_minutes IS NOT NULL` whenever a plan is enabled. With an
///   authoritative IANA zone the client may send `offsetMinutes: null`; the
///   derived current offset is then stored for CHECK compatibility while this
///   flag keeps the *reported* value (null) in the settings response.
const proactiveOccurrenceMigration = Migration(
  1318,
  'proactive occurrence evidence, zone marker and defer reason',
  '''
ALTER TABLE proactive_receipts ADD COLUMN nominal_at INTEGER;
ALTER TABLE proactive_receipts ADD COLUMN sent_at INTEGER;
ALTER TABLE proactive_receipts ADD COLUMN time_zone_id TEXT;
ALTER TABLE proactive_receipts ADD COLUMN zone_revision INTEGER;
ALTER TABLE proactive_slots ADD COLUMN defer_reason TEXT;
ALTER TABLE owner_model_proactive ADD COLUMN offset_reported INTEGER NOT NULL DEFAULT 1
  CHECK(offset_reported IN (0,1));
ALTER TABLE owner_rule_greetings ADD COLUMN offset_reported INTEGER NOT NULL DEFAULT 1
  CHECK(offset_reported IN (0,1));
UPDATE proactive_receipts SET nominal_at=(
  SELECT s.nominal_at FROM proactive_slots s WHERE s.slot_id=proactive_receipts.slot_id
);
UPDATE proactive_receipts SET sent_at=created_at WHERE state='sent';
CREATE INDEX proactive_receipts_occurrence
  ON proactive_receipts(owner_id,ai_profile_id,nominal_at) WHERE state='sent';
''',
);
