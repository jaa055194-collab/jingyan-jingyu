/// R3/G8 — read-only history surface for the retired server Agent.
///
/// Retained:
/// * `GET /api/v1/agent-runs[?limit=&aiId=]`
/// * `GET /api/v1/agent-runs/{runId}`
/// * `GET /api/v1/agent-usage[?days=&aiId=]`
/// * `GET /api/v1/agent-schedules[?aiId=]`
///
/// Every former write/control/approval/SSE route returns `410` with the stable
/// code `host_agent_retired`. No broker, scheduler, queue recovery or event
/// bus exists behind this module; the old queue stays frozen.
library;

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';

import '../storage/cipher.dart';
import '../storage/database.dart';
import '../storage/owner_ai_time_zones.dart';
import 'agent_history_service.dart';
import 'agent_usage_report.dart';

const agentRunsRoute = '/api/v1/agent-runs';
const agentRunRoute = '/api/v1/agent-runs/{runId}';
const agentUsageRoute = '/api/v1/agent-usage';
const agentSchedulesRoute = '/api/v1/agent-schedules';

/// Stable error body for every retired Agent execution/control surface.
const Map<String, Object?> hostAgentRetiredBody = {
  'error': 'host_agent_retired',
};

final _runIdPattern = RegExp(r'^[A-Za-z0-9_-]{1,128}$');
final _aiIdPattern = RegExp(r'^[A-Za-z0-9_-]{1,128}$');

final class AgentHistoryModule extends HostModule {
  AgentHistoryModule({
    required Database database,
    required ColumnCipher cipher,
    required AgentUsageReport usage,
    required Authenticator authenticate,
  }) : _database = database,
       _history = AgentHistoryService(database: database, cipher: cipher),
       _usage = usage,
       _authenticate = authenticate;

  final Database _database;
  final AgentHistoryService _history;
  final AgentUsageReport _usage;
  final Authenticator _authenticate;

  @override
  String get name => 'agent_history';

  @override
  List<String> get dependsOn => const ['storage', 'accounts'];

  @override
  Future<void> configure(HostServices services) async {
    services.provide<AgentHistoryService>(_history, owner: name);
    services.provide<AgentUsageReport>(_usage, owner: name);
  }

  @override
  void mount(Router router) {
    router.get(agentRunsRoute, (request) async {
      final failure = await _recheck(request);
      if (failure != null) return failure;
      if (request.body != null ||
          request.query.keys.any((key) => key != 'limit' && key != 'aiId')) {
        return _invalid();
      }
      final rawLimit = request.query['limit'];
      final limit = rawLimit == null ? 20 : int.tryParse(rawLimit);
      if (limit == null) return _invalid();
      final aiId = request.query['aiId'];
      if (aiId != null && !_aiIdPattern.hasMatch(aiId)) return _invalid();
      return HostResponse.fromResult(
        await _history.recentRuns(
          ownerId: request.principal!.accountId,
          aiId: aiId,
          limit: limit,
        ),
        (runs) => {'runs': [for (final run in runs) run.toJson()]},
      );
    });

    router.get(agentRunRoute, (request) async {
      final failure = await _recheck(request);
      if (failure != null) return failure;
      if (request.query.isNotEmpty || request.body != null) return _invalid();
      final id = request.pathParams['runId'] ?? '';
      if (!_runIdPattern.hasMatch(id)) return _invalid();
      return HostResponse.fromResult(
        await _history.runState(
          id: id,
          ownerId: request.principal!.accountId,
        ),
        (state) => state.toJson(),
      );
    });

    router.get(agentUsageRoute, (request) async {
      final failure = await _recheck(request);
      if (failure != null) return failure;
      // Owner scope comes from the principal only: any owner/AI selector in the
      // body or an unknown query key is a client defect, not a filter.
      if (request.body != null ||
          request.query.keys.any((key) => key != 'days' && key != 'aiId')) {
        return _invalid();
      }
      final rawDays = request.query['days'];
      final days = rawDays == null
          ? defaultAgentUsageDays
          : int.tryParse(rawDays);
      if (days == null || days < minAgentUsageDays || days > maxAgentUsageDays) {
        return _invalid();
      }
      final aiId = request.query['aiId'];
      if (aiId != null && !_aiIdPattern.hasMatch(aiId)) {
        return _invalid();
      }
      return HostResponse.fromResult(
        await _usage.read(
          ownerId: request.principal!.accountId,
          aiId: aiId,
          days: days,
        ),
        (usage) => usage.toJson(),
      );
    });

    router.get(agentSchedulesRoute, (request) async {
      final failure = await _recheck(request);
      if (failure != null) return failure;
      final aiId = request.query['aiId'];
      final timeZoneId = request.query['timeZoneId'];
      if (request.body != null ||
          request.query.keys.any(
            (key) => key != 'aiId' && key != 'timeZoneId',
          ) ||
          (aiId != null && !_aiIdPattern.hasMatch(aiId)) ||
          (timeZoneId != null &&
              (timeZoneId.length > 64 || !IanaTimeZone.isKnown(timeZoneId)))) {
        return _invalid();
      }
      final queryZone = timeZoneId == null
          ? ScheduleTimeResolver.unknown
          : ScheduleTimeResolver.resolve(timeZoneId: timeZoneId);
      final result = await _history.listSchedules(
        ownerId: request.principal!.accountId,
        aiId: aiId,
      );
      if (result.isErr) return HostResponse.failure(result.failureOrNull!);
      final items = <Map<String, Object?>>[];
      for (final schedule in result.value) {
        items.add(await _scheduleProjection(schedule, queryZone: queryZone));
      }
      return HostResponse(200, json: {'schedules': items});
    });

    // Retired control, approval, policy and SSE surfaces. Explicit 410 (rather
    // than a generic 404) lets an old client distinguish "removed feature"
    // from a mistyped path and show the retirement state.
    void retiredGet(String path) => router.get(
      path,
      (_) async => _retired(),
    );
    void retiredPost(String path) => router.post(
      path,
      (_) async => _retired(),
    );
    void retiredPut(String path) => router.put(
      path,
      (_) async => _retired(),
    );
    void retiredDelete(String path) => router.delete(
      path,
      (_) async => _retired(),
    );

    retiredGet('/api/v1/ai-profiles/{aiId}/agent-policy');
    retiredPut('/api/v1/ai-profiles/{aiId}/agent-policy');
    retiredGet('/api/v1/agent-runs/{runId}/events');
    retiredPost('/api/v1/agent-runs/{runId}/cancel');
    retiredPost('/api/v1/agent-runs/{runId}/approvals/{approvalId}');
    retiredPost(agentSchedulesRoute);
    retiredDelete('/api/v1/agent-schedules/{scheduleId}');
    retiredPost('/api/v1/agent-schedules/{scheduleId}/enabled');
    retiredPost('/api/v1/agent-schedules/{scheduleId}/delivery');
    retiredPost('/api/v1/agent-schedules/{scheduleId}/reschedule');
  }

  /// R3/T3 per-ID projection: legacy keys keep their exact shape, the four
  /// new keys are optional additions (paused => explicit plan_disabled).
  /// This is a read-only projection; no scheduler or execution is involved.
  Future<Map<String, Object?>> _scheduleProjection(
    AgentScheduleHistory schedule, {
    required ScheduleTimeResolver queryZone,
  }) async {
    final zone = await OwnerAiTimeZones.read(
      _database,
      schedule.ownerId,
      schedule.aiId,
    );
    final stored = OwnerAiTimeZones.resolverFor(zone);
    final resolver = stored.isKnown ? stored : queryZone;
    final nextAt = schedule.enabled ? schedule.dueAt.toUtc() : null;
    final wall = nextAt == null ? null : resolver.localWall(nextAt);
    return {
      ...schedule.toJson(),
      'nextDueUtc': nextAt?.toIso8601String(),
      'nextDueLocal': wall == null
          ? null
          : '${wall.year.toString().padLeft(4, '0')}-'
                '${wall.month.toString().padLeft(2, '0')}-'
                '${wall.day.toString().padLeft(2, '0')} '
                '${wall.hour.toString().padLeft(2, '0')}:'
                '${wall.minute.toString().padLeft(2, '0')}',
      'pendingState': schedule.enabled ? 'scheduled' : 'disabled',
      'lastSkipReason': schedule.enabled ? null : 'plan_disabled',
    };
  }

  Future<HostResponse?> _recheck(HostRequest request) async {
    final current = await _authenticate(request);
    if (current == null ||
        current.accountId != request.principal?.accountId ||
        current.deviceId != request.principal?.deviceId) {
      return HostResponse.failure(
        const Failure(FailureCode.unauthenticated, 'Authentication required'),
      );
    }
    return null;
  }

  HostResponse _retired() => const HostResponse(
    410,
    json: hostAgentRetiredBody,
    headers: {'Cache-Control': 'no-store'},
  );

  HostResponse _invalid() => HostResponse.failure(
    const Failure(FailureCode.invalidArgument, 'Invalid agent history input'),
  );
}
