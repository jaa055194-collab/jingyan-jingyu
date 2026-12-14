/// Ledger layer for complete-agent model calls. Agent usage is reserved like a
/// normal chat request but belongs to one run with a bounded lifetime.
const agentUsageLayer = 'agent';

/// The longest lifetime a reservation can still belong to a live agent run.
///
/// The agent policy caps a run at 86,400 s and the supervisor aborts it there,
/// so a reservation whose own budget day ended at least this long ago can no
/// longer be produced by a live run. Expiry only stops the row from blocking
/// new provider work; it never rewrites, settles or deletes the row.
const agentUsageReservationMaxAge = Duration(hours: 24);

/// Whether unresolved provider usage must still be treated as in flight.
///
/// Ordinary layers keep the existing fail-closed rule: an unresolved row blocks
/// until it is settled or explicitly released, across midnight and restarts.
/// An agent-layer row additionally stops blocking once its recorded budget day
/// has ended and [agentUsageReservationMaxAge] has passed, because no live run
/// can own it any more. The lower bound is therefore always at least one full
/// day after the reservation was taken, even for a reservation taken at the
/// very end of its budget day.
///
/// Malformed day/offset values stay blocking: an unknown lifetime is never
/// guessed into expiry.
bool usageReservationBlocks({
  required String layer,
  required String budgetDay,
  required int offsetMinutes,
  required DateTime now,
}) {
  if (layer != agentUsageLayer) return true;
  final dayStart = DateTime.tryParse('${budgetDay}T00:00:00Z');
  if (dayStart == null ||
      dayStart.toIso8601String().substring(0, 10) != budgetDay ||
      offsetMinutes < -840 ||
      offsetMinutes > 840) {
    return true;
  }
  final dayEnd = dayStart
      .add(const Duration(hours: 24))
      .subtract(Duration(minutes: offsetMinutes));
  return now.toUtc().isBefore(dayEnd.add(agentUsageReservationMaxAge));
}
