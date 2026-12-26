@Timeout(Duration(minutes: 2))
library;

import 'dart:convert';
import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/agent_execution/agent_execution_lease.dart';
import 'package:jingyu_host/src/agent_execution/agent_execution_routes.dart';
import 'package:jingyu_host/src/agent_execution/agent_execution_module.dart';
import 'package:jingyu_host/src/agent_history/agent_history_module.dart';
import 'package:jingyu_host/src/agent_history/agent_usage_report.dart';
import 'package:jingyu_host/src/composition/migration_plan.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:test/test.dart';

void main() {
  late Directory directory;
  late SqliteDatabase database;
  late AesGcmColumnCipher cipher;
  late FakeClock clock;
  late AgentExecutionLease lease;
  late Pipeline pipeline;

  Future<Principal?> authenticate(HostRequest request) async {
    final account = request.headers['test-account'];
    return account == null
        ? null
        : Principal(accountId: account, deviceId: 'test-device');
  }

  Future<void> seedAccount(String id, String kind) => database.execute(
    'INSERT INTO account(id,display_name,kind,is_admin,disabled,'
    'password_hash,failed_passwords,locked_until) VALUES(?,?,?,0,0,?,0,0)',
    [id, id, kind, kind == 'human' ? 'hash' : null],
  );

  Future<void> seedAi(String owner, String profile, String account) async {
    await seedAccount(account, 'ai');
    await database.execute(
      'INSERT INTO ai_operator(ai_id,operator_id) VALUES(?,?)',
      [account, owner],
    );
    await database.execute(
      'INSERT INTO ai_profile(id,account_id) VALUES(?,?)',
      [profile, account],
    );
  }

  Future<void> seedRun({
    required String id,
    required String owner,
    required String ai,
    required String aiAccount,
    required String status,
    required String createdAt,
    int? queueSeq,
  }) => database.execute(
    'INSERT INTO agent_runs(id,owner_id,ai_id,ai_account_id,conversation_id,'
    'source_message_id,status,policy_revision,tools_executed,created_at,'
    'updated_at,queue_seq) VALUES(?,?,?,?,?,?,?,1,0,?,?,?)',
    [
      id,
      owner,
      ai,
      aiAccount,
      'direct-$owner',
      'source-$id',
      status,
      createdAt,
      createdAt,
      queueSeq,
    ],
  );

  Future<void> seedSchedule({
    required String id,
    required String owner,
    required String ai,
    required String prompt,
  }) => database.execute(
    'INSERT INTO agent_schedules(id,owner_id,ai_id,schema_version,prompt,'
    'due_at,recurrence,enabled,allowed_tool_ids,budget_caps,created_at,updated_at) '
    "VALUES(?,?,?,1,?,?,'daily',0,?,?,?,?)",
    [
      id,
      owner,
      ai,
      cipher.encrypt(prompt, aad: 'agent_schedule:$id'),
      '2026-12-27T01:00:00.000Z',
      jsonEncode(['list_conversations']),
      jsonEncode({
        'maxSteps': 2,
        'maxToolCalls': 2,
        'maxDurationSeconds': 60,
        'maxTokens': 1024,
        'maxCostMicros': 10000,
      }),
      '2026-12-26T01:00:00.000Z',
      '2026-12-26T01:00:00.000Z',
    ],
  );

  Future<HostResponse> api(
    String account,
    String method,
    String path, {
    Map<String, String> query = const {},
    Object? body,
  }) => pipeline.handle(
    HostRequest(
      method: method,
      path: path,
      query: query,
      headers: {'test-account': account},
      body: body,
    ),
  );

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('agent-history-module-');
    database = await SqliteDatabase.open(
      '${directory.path}/host.sqlite',
      migrations: defaultMigrationPlan(),
    );
    cipher = AesGcmColumnCipher(List<int>.generate(32, (index) => index));
    clock = FakeClock(DateTime.utc(2026, 12, 26, 2));
    for (final owner in ['owner-a', 'owner-b']) {
      await seedAccount(owner, 'human');
    }
    await seedAi('owner-a', 'profile-a1', 'ai-a1');
    await seedAi('owner-a', 'profile-a2', 'ai-a2');
    await seedAi('owner-b', 'profile-b', 'ai-b');
    await seedRun(
      id: 'run-a-old',
      owner: 'owner-a',
      ai: 'profile-a1',
      aiAccount: 'ai-a1',
      status: 'completed',
      createdAt: '2026-12-26T00:00:00.000Z',
    );
    await seedRun(
      id: 'run-a-running',
      owner: 'owner-a',
      ai: 'profile-a2',
      aiAccount: 'ai-a2',
      status: 'running',
      createdAt: '2026-12-26T00:01:00.000Z',
    );
    await seedRun(
      id: 'run-a-queued',
      owner: 'owner-a',
      ai: 'profile-a1',
      aiAccount: 'ai-a1',
      status: 'queued',
      createdAt: '2026-12-26T00:02:00.000Z',
      queueSeq: 7,
    );
    await seedRun(
      id: 'run-b',
      owner: 'owner-b',
      ai: 'profile-b',
      aiAccount: 'ai-b',
      status: 'completed',
      createdAt: '2026-12-26T00:03:00.000Z',
    );
    await seedSchedule(
      id: 'schedule-a',
      owner: 'owner-a',
      ai: 'profile-a1',
      prompt: 'owner A private schedule prompt',
    );
    await seedSchedule(
      id: 'schedule-b',
      owner: 'owner-b',
      ai: 'profile-b',
      prompt: 'owner B private schedule prompt',
    );
    await database.execute(
      'INSERT INTO usage_ledger(owner_id,ai_id,request_id,budget_day,'
      'offset_minutes,layer,capability,input_tokens,output_tokens,total_tokens,'
      "source_usage_unknown) VALUES('owner-a','profile-a1','usage-a',"
      "'2026-12-26',0,'agent','chat','3','2','5',0)",
    );
    await database.execute(
      'INSERT INTO usage_ledger(owner_id,ai_id,request_id,budget_day,'
      'offset_minutes,layer,capability,input_tokens,output_tokens,total_tokens,'
      "source_usage_unknown) VALUES('owner-b','profile-b','usage-b',"
      "'2026-12-26',0,'agent','chat','8','3','11',0)",
    );

    lease = AgentExecutionLease(
      database: database,
      clock: () => clock.now().millisecondsSinceEpoch,
    );
    final router = Router();
    AgentHistoryModule(
      database: database,
      cipher: cipher,
      usage: SqliteAgentUsageReport(database: database, clock: clock),
      authenticate: authenticate,
    ).mount(router);
    AgentExecutionModule(lease: lease, authenticate: authenticate).mount(router);
    pipeline = Pipeline(router: router, authenticate: authenticate);
  });

  tearDown(() async {
    await database.close();
    cipher.dispose();
    if (await directory.exists()) await directory.delete(recursive: true);
  });

  test('run history is owner scoped newest first and bounded', () async {
    final first = await api(
      'owner-a',
      'GET',
      agentRunsRoute,
      query: {'limit': '1'},
    );
    expect(first.status, 200, reason: '${first.json}');
    expect(
      ((first.json! as Map)['runs'] as List).single['runId'],
      'run-a-queued',
    );
    final filtered = await api(
      'owner-a',
      'GET',
      agentRunsRoute,
      query: {'aiId': 'profile-a1', 'limit': '50'},
    );
    expect(
      ((filtered.json! as Map)['runs'] as List).map((run) => run['runId']),
      ['run-a-queued', 'run-a-old'],
    );
    expect(
      ((await api('owner-b', 'GET', agentRunsRoute)).json! as Map)['runs']
          .single['runId'],
      'run-b',
    );
    expect((await api('owner-b', 'GET', agentRunRoute.replaceFirst('{runId}', 'run-a-old'))).status, 404);
    expect((await api('owner-a', 'GET', agentRunsRoute, query: {'limit': '0'})).status, 400);
    expect((await api('owner-a', 'GET', agentRunsRoute, query: {'limit': '51'})).status, 400);
  });

  test('schedule and usage history decrypt only the authenticated owner rows', () async {
    final schedules = await api('owner-a', 'GET', agentSchedulesRoute);
    expect(schedules.status, 200, reason: '${schedules.json}');
    final rows = (schedules.json! as Map)['schedules'] as List;
    expect(rows.single['scheduleId'], 'schedule-a');
    expect(rows.single['prompt'], 'owner A private schedule prompt');
    expect(jsonEncode(schedules.json), isNot(contains('owner B private')));
    expect(
      ((await api('owner-b', 'GET', agentSchedulesRoute)).json! as Map)['schedules']
          .single['scheduleId'],
      'schedule-b',
    );
    final usage = await api(
      'owner-a',
      'GET',
      agentUsageRoute,
      query: {'days': '1'},
    );
    expect(usage.status, 200, reason: '${usage.json}');
    expect(((usage.json! as Map)['totals'] as Map)['totalTokens'], '5');
    expect(
      (((await api('owner-b', 'GET', agentUsageRoute, query: {'days': '1'})).json!
          as Map)['totals'] as Map)['totalTokens'],
      '11',
    );
  });

  test('schedule history keeps stored owner/AI zone projection read-only', () async {
    await database.execute(
      'INSERT INTO owner_ai_time_zones(owner_id,ai_profile_id,time_zone_id,'
      'zone_revision,offset_minutes,switched_at,updated_at) '
      "VALUES('owner-a','profile-a1','Asia/Shanghai',1,480,0,0)",
    );
    await database.execute(
      'UPDATE agent_schedules SET enabled=1 WHERE id=?',
      ['schedule-a'],
    );
    final response = await api(
      'owner-a',
      'GET',
      agentSchedulesRoute,
      query: {'timeZoneId': 'America/New_York'},
    );
    expect(response.status, 200, reason: '${response.json}');
    final item = ((response.json! as Map)['schedules'] as List).single as Map;
    expect(item['pendingState'], 'scheduled');
    expect(item['lastSkipReason'], isNull);
    expect(item['nextDueUtc'], '2026-12-27T01:00:00.000Z');
    expect(item['nextDueLocal'], '2026-12-27 09:00');
    // Stored zone wins over the query suggestion.
    expect(item['nextDueLocal'], isNot('2026-12-26 20:00'));
  });

  test('old execution clients get retired while G7 execution routes remain live', () async {
    // A real pending approval exists in the frozen queue: no retired control
    // may resolve it, and no retired path may append a message or usage row.
    await database.execute(
      '''INSERT INTO agent_approvals(id,run_id,tool_call_id,tool_name,tier,
 arguments_summary,status,created_at,expires_at)
 VALUES(?,?,?,?,?,?,?,?,?)''',
      [
        'approval-a',
        'run-a-running',
        'call-a',
        'save_file',
        'write',
        'sealed',
        'pending',
        '2026-12-26T00:00:00.000Z',
        '2026-12-27T00:00:00.000Z',
      ],
    );
    final approvalBefore =
        (await database.query('SELECT status FROM agent_approvals WHERE id=?', ['approval-a']))
            .single['status'];
    final messagesBefore =
        (await database.query('SELECT COUNT(*) AS n FROM messages')).single['n'];
    final usageBefore =
        (await database.query('SELECT COUNT(*) AS n FROM usage_ledger')).single['n'];
    final retiredCalls = <Future<HostResponse>>[
      api('owner-a', 'PUT', '/api/v1/ai-profiles/profile-a1/agent-policy', body: {}),
      api('owner-a', 'GET', '/api/v1/ai-profiles/profile-a1/agent-policy'),
      api('owner-a', 'POST', agentSchedulesRoute, body: {}),
      api('owner-a', 'POST', '/api/v1/agent-schedules/schedule-a/enabled', body: {'enabled': true}),
      api('owner-a', 'DELETE', '/api/v1/agent-schedules/schedule-a'),
      api('owner-a', 'POST', '/api/v1/agent-runs/run-a-running/cancel'),
      api('owner-a', 'POST', '/api/v1/agent-runs/run-a-running/approvals/approval-a', body: {'decision': 'always'}),
      api('owner-a', 'GET', '/api/v1/agent-runs/run-a-running/events'),
    ];
    for (final call in retiredCalls) {
      final response = await call;
      expect(response.status, 410, reason: '${response.json}');
      expect(response.json, {'error': 'host_agent_retired'});
    }
    // The pending approval stays retained but is permanently unresolvable: no
    // retired path may transition it, append a message, or write usage.
    expect(
      (await database.query('SELECT status FROM agent_approvals WHERE id=?', ['approval-a']))
          .single['status'],
      approvalBefore,
    );
    expect(
      (await database.query('SELECT COUNT(*) AS n FROM messages')).single['n'],
      messagesBefore,
    );
    expect(
      (await database.query('SELECT COUNT(*) AS n FROM usage_ledger')).single['n'],
      usageBefore,
    );
    expect(
      (await database.query('SELECT status FROM agent_runs WHERE id=?', ['run-a-running'])).single['status'],
      'running',
    );
    expect(
      (await database.query('SELECT enabled FROM agent_schedules WHERE id=?', ['schedule-a'])).single['enabled'],
      0,
    );

    final claim = await api('owner-a', 'POST', agentExecutionClaimRoute, body: {
      'aiId': 'profile-a1',
      'holderKind': 'remote_host',
      'holderId': 'builtin-dsh',
      'expectedGeneration': 1,
    });
    expect(claim.status, 200, reason: '${claim.json}');
    final leaseRead = await api(
      'owner-a',
      'GET',
      agentExecutionLeaseRoute,
      query: {'aiId': 'profile-a1'},
    );
    expect(leaseRead.status, 200);
    expect(((leaseRead.json! as Map)['lease'] as Map)['holderId'], 'builtin-dsh');
    final operations = await api(
      'owner-a',
      'GET',
      agentExecutionOperationsRoute,
      query: {'aiId': 'profile-a1'},
    );
    expect(operations.status, 200);
  });
}
