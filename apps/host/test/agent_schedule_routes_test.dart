// P4-t1: owner-scoped schedule routes.
//
// The route contract: authentication is rechecked inside every handler, the
// owner always comes from the principal, bodies are strict (unknown keys and
// out-of-range values are rejected), a new schedule is born DISABLED, and a
// write/exec tool id can never be accepted.
import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/agent/agent_schedule_routes.dart';
import 'package:jingyu_host/src/agent/agent_schedules.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:test/test.dart';

/// Sentinel for "the optional key is absent". An explicit `null` is a wrong
/// type, not an absent key, and must still be rejected.
const Object _absent = Object();

void main() {
  final now = DateTime.utc(2026, 12, 11, 12);
  late _ScheduleStore store;
  late Router router;
  late int authentications;
  late bool revoked;

  Future<Principal?> authenticate(HostRequest request) async {
    authentications++;
    if (revoked || request.headers['authorization'] != 'Bearer good') {
      return null;
    }
    return const Principal(accountId: 'owner', deviceId: 'device');
  }

  Future<HostResponse> call(
    String method,
    String path, {
    Object? body,
    Map<String, String> query = const {},
  }) => Pipeline(router: router, authenticate: authenticate).handle(
    HostRequest(
      method: method,
      path: path,
      headers: const {'authorization': 'Bearer good'},
      body: body,
      query: query,
    ),
  );

  Map<String, Object?> validBody({
    String aiId = 'agent-ai',
    Object? tools = const ['list_conversations'],
    Object? dueAt,
    Object? recurrence = 'daily',
    Object? prompt = 'summarise my unread messages',
    Map<String, Object?>? caps,
    Object? deliverToChat = _absent,
  }) {
    return {
      'aiId': aiId,
      'prompt': prompt,
      'dueAt': dueAt ?? now.toIso8601String(),
      'recurrence': recurrence,
      'allowedToolIds': tools,
      'budgetCaps':
          caps ??
          const {
            'maxSteps': 3,
            'maxToolCalls': 3,
            'maxDurationSeconds': 120,
            'maxTokens': 4096,
            'maxCostMicros': 100000,
          },
      if (!identical(deliverToChat, _absent)) 'deliverToChat': deliverToChat,
    };
  }

  setUp(() {
    store = _ScheduleStore(now);
    authentications = 0;
    revoked = false;
    router = Router();
    mountAgentScheduleRoutes(
      router,
      store: store,
      clock: FakeClock(now),
      authenticate: authenticate,
    );
  });

  test('unauthenticated and revoked callers get 401 and touch nothing', () async {
    final anonymous = await Pipeline(router: router, authenticate: authenticate)
        .handle(
          HostRequest(
            method: 'GET',
            path: agentSchedulesRoute,
            headers: const {'authorization': 'Bearer bad'},
          ),
        );
    expect(anonymous.status, 401);
    expect(authentications, 1);

    revoked = true;
    final revokedResponse = await call('POST', agentSchedulesRoute, body: validBody());
    expect(revokedResponse.status, 401);
    expect(store.created, 0);
  });

  test('a new schedule is stored DISABLED and owned by the principal', () async {
    final response = await call('POST', agentSchedulesRoute, body: validBody());
    expect(response.status, 200);
    final schedule = (response.json! as Map)['schedule']! as Map;
    expect(schedule['enabled'], isFalse, reason: 'default off');
    expect(store.created, 1);
    expect(store.lastOwnerId, 'owner');
    expect(store.lastDraft!.ai.value, 'agent-ai');
    expect(store.lastDraft!.allowedToolIds, ['list_conversations']);
    // The prompt is the owner's own text and comes back to that owner only.
    expect(schedule['prompt'], 'summarise my unread messages');

    // Enabling is a separate, explicit call.
    final enabled = await call(
      'POST',
      '/api/v1/agent-schedules/sch-1/enabled',
      body: {'enabled': true},
    );
    expect(enabled.status, 200);
    expect(((enabled.json! as Map)['schedule']! as Map)['enabled'], isTrue);
    expect(store.enabledCalls, [('sch-1', true)]);

    final deleted = await call('DELETE', '/api/v1/agent-schedules/sch-1');
    expect(deleted.status, 200);
    expect((deleted.json! as Map)['deleted'], isTrue);
    expect(store.deleted, ['sch-1']);
  });

  test('strict bodies reject unknown keys, wrong types and out-of-range values', () async {
    final invalid = <Map<String, Object?>>[
      {...validBody(), 'ownerId': 'other-owner'},
      {...validBody(), 'enabled': true},
      validBody(tools: const []),
      validBody(tools: const ['bash']),
      validBody(tools: const ['send_message']),
      validBody(tools: const ['mcp']),
      validBody(tools: const ['list_conversations', 'list_conversations']),
      validBody(tools: 'list_conversations'),
      validBody(recurrence: 'hourly'),
      validBody(recurrence: null),
      validBody(prompt: '   '),
      validBody(prompt: 'x' * (agentSchedulePromptMaxRunes + 1)),
      validBody(dueAt: 'not-a-date'),
      validBody(dueAt: now.subtract(const Duration(days: 3)).toIso8601String()),
      validBody(dueAt: now.add(const Duration(days: 400)).toIso8601String()),
      validBody(caps: const {'maxSteps': 3}),
      validBody(
        caps: const {
          'maxSteps': 0,
          'maxToolCalls': 3,
          'maxDurationSeconds': 120,
          'maxTokens': 4096,
          'maxCostMicros': 100000,
        },
      ),
      validBody(
        caps: const {
          'maxSteps': 3,
          'maxToolCalls': 3,
          'maxDurationSeconds': 120,
          'maxTokens': 4096,
          'maxCostMicros': 100000,
          'maxTools': 1,
        },
      ),
      {'aiId': 'agent-ai'},
    ];
    for (final body in invalid) {
      final response = await call('POST', agentSchedulesRoute, body: body);
      expect(response.status, 400, reason: '$body');
    }
    // A bad query key or a body on a list request is also a defect.
    expect((await call('GET', agentSchedulesRoute, query: {'owner': 'x'})).status, 400);
    expect(
      (await call(
        'POST',
        '/api/v1/agent-schedules/sch-1/enabled',
        body: {'enabled': 'yes'},
      )).status,
      400,
    );
    expect(
      (await call(
        'POST',
        '/api/v1/agent-schedules/sch-1/enabled',
        body: {'enabled': true, 'extra': 1},
      )).status,
      400,
    );
    expect(store.created, 0);
  });

  test('delivery is accepted at create, exposed, and defaults to OFF', () async {
    // Absent key: delivery stays off.
    final off = await call('POST', agentSchedulesRoute, body: validBody());
    expect(off.status, 200);
    expect(store.lastDraft!.deliverToChat, isFalse);
    expect((off.json! as Map)['schedule'], containsPair('deliverToChat', false));

    // Explicit true is accepted and exposed back to the owner.
    final on = await call(
      'POST',
      agentSchedulesRoute,
      body: validBody(deliverToChat: true),
    );
    expect(on.status, 200);
    expect(store.lastDraft!.deliverToChat, isTrue);
    expect((on.json! as Map)['schedule'], containsPair('deliverToChat', true));

    // The key is boolean-only: anything else is a client defect.
    for (final wrong in <Object?>['yes', 1, null, <String>[]]) {
      final response = await call(
        'POST',
        agentSchedulesRoute,
        body: validBody(deliverToChat: wrong),
      );
      expect(response.status, 400, reason: 'deliverToChat: $wrong');
    }
    expect(store.created, 2);
  });

  test('the delivery toggle is its own strict, owner-scoped route', () async {
    final armed = await call(
      'POST',
      '/api/v1/agent-schedules/sch-1/delivery',
      body: {'deliverToChat': true},
    );
    expect(armed.status, 200);
    expect(store.lastOwnerId, 'owner');
    expect(store.deliveryCalls, [('sch-1', true)]);
    expect(
      ((armed.json! as Map)['schedule']! as Map)['deliverToChat'],
      isTrue,
    );

    final disarmed = await call(
      'POST',
      '/api/v1/agent-schedules/sch-1/delivery',
      body: {'deliverToChat': false},
    );
    expect(disarmed.status, 200);
    expect(store.deliveryCalls, [('sch-1', true), ('sch-1', false)]);
    expect(
      ((disarmed.json! as Map)['schedule']! as Map)['deliverToChat'],
      isFalse,
    );

    // Same strict shape as `/enabled`: one boolean, no query, no extra keys.
    for (final body in <Object?>[
      const {'deliverToChat': 'yes'},
      const {'deliverToChat': 1},
      const {'deliverToChat': true, 'enabled': true},
      const {'enabled': true},
      const <String, Object?>{},
    ]) {
      final response = await call(
        'POST',
        '/api/v1/agent-schedules/sch-1/delivery',
        body: body,
      );
      expect(response.status, 400, reason: '$body');
    }
    expect(
      (await call(
        'POST',
        '/api/v1/agent-schedules/sch-1/delivery',
        body: const {'deliverToChat': true},
        query: {'owner': 'other'},
      )).status,
      400,
    );
    // Only the two calls above reached the store.
    expect(store.deliveryCalls, hasLength(2));
  });

  test('R3/G5 reschedule is a strict owner-scoped dueAt-only route', () async {
    final movedAt = now.add(const Duration(hours: 3));
    final moved = await call(
      'POST',
      '/api/v1/agent-schedules/sch-1/reschedule',
      body: {'dueAt': movedAt.toIso8601String()},
    );
    expect(moved.status, 200);
    expect(store.lastOwnerId, 'owner');
    expect(store.rescheduleCalls, [('sch-1', movedAt.toUtc())]);
    final schedule = (moved.json! as Map)['schedule']! as Map;
    expect(schedule['dueAt'], movedAt.toUtc().toIso8601String());
    expect(schedule.containsKey('generation'), isFalse);
    // The internal generation is a fence, never a new T3 wire field.
    expect(schedule['enabled'], isFalse);

    // Strict body: exactly one real ISO dueAt, no query, no owner field.
    final invalid = <Object?>[
      const <String, Object?>{},
      const {'dueAt': 123},
      const {'dueAt': null},
      const {'dueAt': 'not-a-date'},
      const {'dueAt': '', 'enabled': true},
      {'dueAt': movedAt.toIso8601String(), 'ownerId': 'other'},
      {'dueAt': now.subtract(const Duration(days: 3)).toIso8601String()},
      {'dueAt': now.add(const Duration(days: 400)).toIso8601String()},
    ];
    for (final body in invalid) {
      final response = await call(
        'POST',
        '/api/v1/agent-schedules/sch-1/reschedule',
        body: body,
      );
      expect(response.status, 400, reason: '$body');
    }
    expect(
      (await call(
        'POST',
        '/api/v1/agent-schedules/sch-1/reschedule',
        body: {'dueAt': movedAt.toIso8601String()},
        query: {'owner': 'other'},
      )).status,
      400,
    );
    revoked = true;
    expect(
      (await call(
        'POST',
        '/api/v1/agent-schedules/sch-1/reschedule',
        body: {'dueAt': movedAt.toIso8601String()},
      )).status,
      401,
    );
    // Only the first valid call reached the store.
    expect(store.rescheduleCalls, hasLength(1));
  });

  test('list is owner scoped and only narrows by aiId', () async {
    final response = await call('GET', agentSchedulesRoute, query: {'aiId': 'agent-ai'});
    expect(response.status, 200);
    expect(store.lastOwnerId, 'owner');
    expect(store.lastAiId, 'agent-ai');
    expect((response.json! as Map)['schedules'], isA<List<Object?>>());
    expect(
      (await call('GET', agentSchedulesRoute, query: {'aiId': 'bad id!'})).status,
      400,
    );
    expect(
      (await call('DELETE', '/api/v1/agent-schedules/sch-1', query: {'all': '1'})).status,
      400,
    );
  });

  test(
    'T3 per-ID projection: paused => plan_disabled; enabled => next due in the zone suggestion',
    () async {
      const allowed = {
        'scheduleId',
        'aiId',
        'prompt',
        'dueAt',
        'recurrence',
        'enabled',
        'deliverToChat',
        'allowedToolIds',
        'budgetCaps',
        'lastRunId',
        'lastStatus',
        'lastDeliveryStatus',
        'lastFiredAt',
        'consumedAt',
        'createdAt',
        'updatedAt',
        'nextDueUtc',
        'nextDueLocal',
        'pendingState',
        'lastSkipReason',
      };
      List<Map<String, Object?>> items(HostResponse response) => [
        for (final raw in (response.json! as Map)['schedules']! as List)
          (raw as Map).cast<String, Object?>(),
      ];

      final paused = items(await call('GET', agentSchedulesRoute));
      expect(paused, hasLength(1));
      expect(paused.single.keys.toSet().difference(allowed), isEmpty);
      expect(paused.single['pendingState'], 'disabled');
      expect(paused.single['lastSkipReason'], 'plan_disabled');
      expect(paused.single['nextDueUtc'], isNull);
      expect(paused.single['nextDueLocal'], isNull);

      store.listEnabled = true;
      // 12:00Z is 20:00 in Asia/Shanghai (UTC+8) on 2026-12-11.
      final enabled = items(
        await call(
          'GET',
          agentSchedulesRoute,
          query: {'timeZoneId': 'Asia/Shanghai'},
        ),
      );
      expect(enabled.single['enabled'], true);
      expect(enabled.single['pendingState'], 'scheduled');
      expect(enabled.single['lastSkipReason'], isNull);
      expect(enabled.single['nextDueUtc'], '2026-12-11T12:00:00.000Z');
      expect(enabled.single['nextDueLocal'], '2026-12-11 20:00');

      // No suggestion => local time stays unknown; invalid id is rejected.
      final noZone = items(await call('GET', agentSchedulesRoute));
      expect(noZone.single['nextDueLocal'], isNull);
      expect(noZone.single['pendingState'], 'scheduled');
      expect(
        (await call(
          'GET',
          agentSchedulesRoute,
          query: {'timeZoneId': 'Mars/Olympus'},
        )).status,
        400,
      );
      // Unknown values never leak into the closed client enums.
      expect({'scheduled', 'disabled'}, contains(enabled.single['pendingState']));
      expect(
        {'plan_disabled', null},
        contains(noZone.single['lastSkipReason']),
      );
    },
  );
}

final class _ScheduleStore implements AgentScheduleStore {
  _ScheduleStore(this.now);

  final DateTime now;
  int created = 0;
  String? lastOwnerId;
  String? lastAiId;
  AgentScheduleDraft? lastDraft;
  final List<(String, bool)> enabledCalls = [];
  final List<(String, bool)> deliveryCalls = [];
  final List<(String, DateTime)> rescheduleCalls = [];
  final List<String> deleted = [];

  /// R3/T3 projection tests toggle whether the listed schedule is enabled.
  bool listEnabled = false;

  AgentSchedule _schedule({
    String id = 'sch-1',
    bool enabled = false,
    bool deliverToChat = false,
    DateTime? dueAt,
  }) => AgentSchedule(
    id: id,
    ownerId: 'owner',
    aiId: 'agent-ai',
    aiAccountId: 'ai-account',
    prompt: 'summarise my unread messages',
    dueAt: dueAt ?? now,
    recurrence: AgentScheduleRecurrence.daily,
    enabled: enabled,
    deliverToChat: deliverToChat,
    allowedToolIds: const ['list_conversations'],
    caps: const AgentScheduleCaps(
      maxSteps: 3,
      maxToolCalls: 3,
      maxDurationSeconds: 120,
      maxTokens: 4096,
      maxCostMicros: 100000,
    ),
    createdAt: now,
    updatedAt: now,
  );

  @override
  Future<Result<AgentSchedule>> create({
    required String ownerId,
    required AgentScheduleDraft draft,
  }) async {
    created++;
    lastOwnerId = ownerId;
    lastDraft = draft;
    return Ok(_schedule(deliverToChat: draft.deliverToChat));
  }

  @override
  Future<Result<List<AgentSchedule>>> list({
    required String ownerId,
    String? aiId,
  }) async {
    lastOwnerId = ownerId;
    lastAiId = aiId;
    return Ok([_schedule(enabled: listEnabled)]);
  }

  @override
  Future<Result<AgentSchedule>> read({
    required String ownerId,
    required String id,
  }) async => Ok(_schedule(id: id));

  @override
  Future<Result<AgentSchedule>> setEnabled({
    required String ownerId,
    required String id,
    required bool enabled,
  }) async {
    lastOwnerId = ownerId;
    enabledCalls.add((id, enabled));
    return Ok(_schedule(id: id, enabled: enabled));
  }

  @override
  Future<Result<AgentSchedule>> setDelivery({
    required String ownerId,
    required String id,
    required bool deliverToChat,
  }) async {
    lastOwnerId = ownerId;
    deliveryCalls.add((id, deliverToChat));
    return Ok(_schedule(id: id, deliverToChat: deliverToChat));
  }

  @override
  Future<Result<AgentSchedule>> reschedule({
    required String ownerId,
    required String id,
    required DateTime dueAt,
  }) async {
    lastOwnerId = ownerId;
    rescheduleCalls.add((id, dueAt.toUtc()));
    return Ok(_schedule(id: id, dueAt: dueAt, enabled: listEnabled));
  }

  @override
  Future<Result<void>> delete({
    required String ownerId,
    required String id,
  }) async {
    lastOwnerId = ownerId;
    deleted.add(id);
    return const Ok(null);
  }

  @override
  Future<Result<List<AgentSchedule>>> due({
    required DateTime now,
    int limit = 8,
  }) async => Ok(const []);

  @override
  Future<bool> declareRun({
    required String id,
    required String runId,
    required String status,
  }) async => true;

  @override
  Future<bool> markFired({
    required String id,
    required DateTime occurrence,
    required DateTime? nextDue,
    int? generation,
  }) async => true;

  @override
  Future<bool> advanceOccurrence({
    required String id,
    required DateTime occurrence,
    required DateTime? nextDue,
    int? generation,
  }) async => true;

  @override
  Future<bool> markOutcome({
    required String id,
    required String runId,
    required String status,
  }) async => true;

  @override
  Future<bool> markDelivery({
    required String id,
    required String runId,
    required String status,
  }) async => true;
}
