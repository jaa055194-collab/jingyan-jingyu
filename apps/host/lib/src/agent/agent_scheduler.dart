import 'dart:async';

import 'package:jingyu_core/jingyu_core.dart';

import '../audit/audit_log.dart';
import 'agent_schedules.dart';

/// Fires one due occurrence. The broker implements this through
/// `admitScheduled`; tests inject a fake.
typedef AgentScheduleFire =
    Future<AgentScheduledAdmission> Function(
      AgentSchedule schedule,
      AgentScheduledRun run,
    );

/// What one scheduler pass did. Every count has a durable counterpart: a run
/// row, or an audit row for the duplicate/refusal/skip.
final class AgentScheduleTick {
  const AgentScheduleTick({
    this.started = 0,
    this.queued = 0,
    this.duplicates = 0,
    this.skipped = 0,
    this.rejected = 0,
    this.errorCode,
  });

  final int started;
  final int queued;
  final int duplicates;

  /// Occurrences that lost their claim because the schedule was disabled,
  /// re-armed to another instant or deleted after the due scan. Nothing was
  /// written and the slot was left untouched; each one left an audit row.
  final int skipped;
  final int rejected;

  /// Set when the pass itself failed (storage unavailable). Occurrence-level
  /// failures are counted in [rejected] and also leave audit rows.
  final String? errorCode;

  int get total => started + queued + duplicates + skipped + rejected;

  @override
  String toString() =>
      'AgentScheduleTick(started: $started, queued: $queued, '
      'duplicates: $duplicates, skipped: $skipped, rejected: $rejected)';
}

/// Scans for due schedules and fires each occurrence exactly once.
///
/// Safety properties (each is independently enforced):
///
/// * **Single flight** — a [tick] started while another is in flight returns
///   the same future, so one pass can never interleave with itself.
/// * **Idempotent claim** — the broker writes the occurrence key into the
///   UNIQUE `agent_runs.source_message_id`; a repeated claim is reported as
///   [AgentScheduledLaunchState.duplicate] and writes nothing.
/// * **Live claim** — the broker compares the schedule id, `enabled` and the
///   due instant against the stored row in the run-row transaction, so an
///   occurrence that was disabled or re-armed while the batch waited cannot
///   start; it is reported as [AgentScheduledLaunchState.skipped].
/// * **Slot CAS** — [AgentScheduleStore.markFired] only advances the due time
///   it read (`WHERE due_at = ? AND enabled = 1`), so two schedulers sharing a
///   database cannot double-advance a slot.
/// * **Default off** — only `enabled = 1` rows are ever selected.
final class AgentScheduler {
  AgentScheduler({
    required AgentScheduleStore schedules,
    required AgentScheduleFire fire,
    required Clock clock,
    AuditLog? audit,
    this.interval = const Duration(seconds: 30),
    this.batch = 4,
  }) : _schedules = schedules,
       _fire = fire,
       _clock = clock,
       _audit = audit {
    if (interval <= Duration.zero) {
      throw ArgumentError('Scheduler interval must be positive');
    }
    if (batch < 1 || batch > 64) {
      throw ArgumentError('Scheduler batch must be 1..64');
    }
  }

  final AgentScheduleStore _schedules;
  final AgentScheduleFire _fire;
  final Clock _clock;
  final AuditLog? _audit;
  final Duration interval;
  final int batch;

  Timer? _timer;
  Future<AgentScheduleTick>? _inFlight;
  bool _stopped = false;

  bool get running => _timer != null && !_stopped;

  /// Starts the periodic scan. The first pass runs immediately (unawaited) so a
  /// schedule that came due while the host was down fires without waiting a
  /// whole interval; the run itself never blocks module startup.
  Future<void> start() async {
    if (_stopped || _timer != null) return;
    _timer = Timer.periodic(interval, (_) => unawaited(_safeTick()));
    unawaited(_safeTick());
  }

  Future<void> stop() async {
    _stopped = true;
    _timer?.cancel();
    _timer = null;
  }

  Future<void> _safeTick() async {
    try {
      await tick();
    } catch (_) {
      // A failed pass is retried on the next interval; the occurrence-level
      // failures already left audit rows.
    }
  }

  /// Runs one pass. Concurrent calls share the in-flight pass.
  Future<AgentScheduleTick> tick() {
    final inFlight = _inFlight;
    if (inFlight != null) return inFlight;
    final future = _tick();
    _inFlight = future.whenComplete(() {
      _inFlight = null;
    });
    return _inFlight!;
  }

  Future<AgentScheduleTick> _tick() async {
    if (_stopped) return const AgentScheduleTick();
    final Result<List<AgentSchedule>> due;
    try {
      due = await _schedules.due(now: _clock.now().toUtc(), limit: batch);
    } catch (_) {
      return const AgentScheduleTick(errorCode: 'schedules_unavailable');
    }
    if (due.isErr) {
      return AgentScheduleTick(errorCode: due.failureOrNull!.code.name);
    }
    var started = 0;
    var queued = 0;
    var duplicates = 0;
    var skipped = 0;
    var rejected = 0;
    for (final schedule in due.value) {
      if (_stopped) break;
      final occurrence = schedule.dueAt;
      final run = schedule.runFor(occurrence);
      AgentScheduledAdmission? admission;
      try {
        admission = await _fire(schedule, run);
      } catch (_) {
        admission = null;
      }
      final nextDue = schedule.recurrence.nextDue(
        occurrence,
        _clock.now().toUtc(),
      );
      if (admission == null) {
        // The fire path threw before it could claim anything: record the
        // occurrence as failed and move the slot so it cannot wedge the tick.
        rejected++;
        await _record(schedule, 'agent.schedule.failed', {
          'errorCode': 'scheduler_error',
          'occurrenceAt': occurrence.toUtc().toIso8601String(),
        });
        await _schedules.advanceOccurrence(
          id: schedule.id,
          occurrence: occurrence,
          nextDue: nextDue,
          generation: schedule.generation,
        );
        continue;
      }
      switch (admission.state) {
        case AgentScheduledLaunchState.duplicate:
          // The occurrence already has a run (a crash between the claim and the
          // slot advance). Never run it twice: just arm the next slot.
          duplicates++;
          await _record(schedule, 'agent.schedule.duplicate', {
            'occurrenceAt': occurrence.toUtc().toIso8601String(),
          });
          await _schedules.advanceOccurrence(
            id: schedule.id,
            occurrence: occurrence,
            nextDue: nextDue,
            generation: schedule.generation,
          );
        case AgentScheduledLaunchState.started:
          started++;
          await _schedules.markFired(
            id: schedule.id,
            occurrence: occurrence,
            nextDue: nextDue,
            generation: schedule.generation,
          );
        case AgentScheduledLaunchState.queued:
          queued++;
          await _schedules.markFired(
            id: schedule.id,
            occurrence: occurrence,
            nextDue: nextDue,
            generation: schedule.generation,
          );
        case AgentScheduledLaunchState.skipped:
          // The schedule was disabled, re-armed to another instant or deleted
          // between the due scan and the claim: nothing was written and
          // nothing may run. The slot is deliberately NOT advanced — a
          // disabled schedule is not due, and a re-armed one already points at
          // its new occurrence.
          skipped++;
          await _record(schedule, 'agent.schedule.skipped', {
            'errorCode': admission.errorCode ?? 'schedule_skipped',
            'occurrenceAt': occurrence.toUtc().toIso8601String(),
          });
        case AgentScheduledLaunchState.rejected:
          // The broker already wrote the failed run row, its `run_failed` event
          // and both audit rows; only the slot advance is left.
          rejected++;
          await _schedules.markFired(
            id: schedule.id,
            occurrence: occurrence,
            nextDue: nextDue,
            generation: schedule.generation,
          );
      }
    }
    return AgentScheduleTick(
      started: started,
      queued: queued,
      duplicates: duplicates,
      skipped: skipped,
      rejected: rejected,
    );
  }

  Future<void> _record(
    AgentSchedule schedule,
    String action,
    Map<String, Object?> meta,
  ) async {
    final audit = _audit;
    if (audit == null) return;
    try {
      await audit.record(
        AuditEntry(
          at: _clock.now(),
          actorId: schedule.ownerId,
          action: action,
          targetKind: 'agent_schedule',
          targetId: schedule.id,
          meta: {'aiId': schedule.aiId, ...meta},
        ),
      );
    } catch (_) {
      // Audit must never wedge the schedule pass; the durable run row (or the
      // duplicate claim) is still the source of truth.
    }
  }
}
