import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/agent_history/agent_usage_report.dart';
import 'package:jingyu_host/src/composition/migration_plan.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:test/test.dart';

void main() {
  late Directory directory;
  late SqliteDatabase db;
  late SqliteAgentUsageReport report;

  final clock = FakeClock(DateTime.utc(2026, 12, 11, 12));
  final today = dayKey(DateTime.utc(2026, 12, 11));
  final yesterday = dayKey(DateTime.utc(2026, 12, 10));
  final longAgo = dayKey(DateTime.utc(2026, 1, 1));

  Future<void> account(String id, {required String kind}) => db.execute(
    'INSERT INTO account(id,display_name,kind,is_admin,disabled,'
    'password_hash,failed_passwords,locked_until) '
    'VALUES(?,?,?,0,0,?,0,0)',
    [id, id, kind, kind == 'human' ? 'hash' : null],
  );

  Future<void> profile(String id, String accountId) =>
      db.execute('INSERT INTO ai_profile(id,account_id) VALUES(?,?)', [
        id,
        accountId,
      ]);

  Future<void> ledger({
    required String owner,
    required String ai,
    required String request,
    required String day,
    String layer = 'agent',
    String? input = '3',
    String? output = '2',
    String? total = '5',
    bool unknown = false,
  }) => db.execute(
    'INSERT INTO usage_ledger(owner_id,ai_id,request_id,budget_day,'
    'offset_minutes,layer,capability,input_tokens,output_tokens,total_tokens,'
    'source_usage_unknown) VALUES(?,?,?,?,0,?,?,?,?,?,?)',
    [
      owner,
      ai,
      request,
      day,
      layer,
      'chat',
      unknown ? null : input,
      unknown ? null : output,
      unknown ? null : total,
      unknown ? 1 : 0,
    ],
  );

  Future<void> cost({
    required String owner,
    required String ai,
    required String request,
    required String day,
    int? micros,
  }) => db.execute(
    'INSERT INTO agent_model_usage(owner_id,ai_id,request_id,run_id,'
    'budget_day,cost_micros,created_at) VALUES(?,?,?,?,?,?,?)',
    [owner, ai, request, 'run-$request', day, micros, '2026-12-11T12:00:00Z'],
  );

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('agent-usage-');
    db = await SqliteDatabase.open(
      '${directory.path}/db.sqlite',
      migrations: defaultMigrationPlan(),
    );
    report = SqliteAgentUsageReport(database: db, clock: clock);
    await account('owner-a', kind: 'human');
    await account('ai-a', kind: 'ai');
    await account('owner-b', kind: 'human');
    await account('ai-b', kind: 'ai');
    await profile('ai-profile-a', 'ai-a');
    await profile('ai-profile-b', 'ai-b');
  });

  tearDown(() async {
    await db.close();
    if (await directory.exists()) await directory.delete(recursive: true);
  });

  test('aggregates agent-layer tokens and settled cost for the owner only', () async {
    await ledger(owner: 'owner-a', ai: 'ai-profile-a', request: 'r1', day: today);
    await ledger(
      owner: 'owner-a',
      ai: 'ai-profile-a',
      request: 'r2',
      day: today,
      unknown: true,
    );
    await ledger(
      owner: 'owner-a',
      ai: 'ai-profile-a',
      request: 'r3',
      day: yesterday,
      input: '10',
      output: '20',
      total: '30',
    );
    // A non-agent layer row must never be counted.
    await ledger(
      owner: 'owner-a',
      ai: 'ai-profile-a',
      request: 'r4',
      day: today,
      layer: 'b2DeepChat',
      input: '100',
      output: '200',
      total: '300',
    );
    await ledger(
      owner: 'owner-b',
      ai: 'ai-profile-b',
      request: 'r5',
      day: today,
      input: '7',
      output: '8',
      total: '15',
    );
    await cost(
      owner: 'owner-a',
      ai: 'ai-profile-a',
      request: 'r1',
      day: today,
      micros: 1500,
    );
    await cost(owner: 'owner-a', ai: 'ai-profile-a', request: 'r2', day: today);
    await cost(
      owner: 'owner-b',
      ai: 'ai-profile-b',
      request: 'r5',
      day: today,
      micros: 9999,
    );

    final result = await report.read(ownerId: 'owner-a', days: 2);
    expect(result.isOk, isTrue, reason: 'owner-a read must succeed');
    final view = result.value;

    expect(view.windowDays, 2);
    expect(view.days.map((day) => day.budgetDay), [yesterday, today]);
    expect(view.totals.inputTokens, BigInt.from(13));
    expect(view.totals.outputTokens, BigInt.from(22));
    expect(view.totals.totalTokens, BigInt.from(35));
    expect(view.totals.costMicros, 1500);
    expect(view.totals.requests, 3);
    expect(view.totals.unknownUsageRequests, 1);
    expect(view.totals.unsettledCostRows, 1);

    final todayBucket = view.days.last;
    expect(todayBucket.inputTokens, BigInt.from(3));
    expect(todayBucket.outputTokens, BigInt.from(2));
    expect(todayBucket.totalTokens, BigInt.from(5));
    expect(todayBucket.costMicros, 1500);
    expect(todayBucket.requests, 2);
    expect(todayBucket.unknownUsageRequests, 1);
    expect(todayBucket.unsettledCostRows, 1);

    final json = view.toJson();
    expect(json['incomplete'], isTrue);
    expect((json['totals']! as Map)['totalTokens'], '35');
    expect(json.toString(), isNot(contains('owner-b')));
  });

  test('a recorded day outside the window is never projected', () async {
    await ledger(
      owner: 'owner-a',
      ai: 'ai-profile-a',
      request: 'old',
      day: longAgo,
      input: '1',
      output: '1',
      total: '2',
    );

    final result = await report.read(ownerId: 'owner-a', days: 1);
    expect(result.isOk, isTrue);
    expect(result.value.totals.totalTokens, BigInt.zero);
    expect(result.value.totals.requests, 0);
    expect(result.value.days.single.budgetDay, today);
  });

  test('an ai filter narrows to one profile and an unknown profile reads zero', () async {
    await ledger(owner: 'owner-a', ai: 'ai-profile-a', request: 'r1', day: today);
    await ledger(owner: 'owner-b', ai: 'ai-profile-b', request: 'r2', day: today);

    final scoped = await report.read(
      ownerId: 'owner-a',
      aiId: 'ai-profile-a',
      days: 1,
    );
    expect(scoped.isOk, isTrue);
    expect(scoped.value.aiId, 'ai-profile-a');
    expect(scoped.value.totals.totalTokens, BigInt.from(5));

    final empty = await report.read(
      ownerId: 'owner-a',
      aiId: 'ai-profile-b',
      days: 1,
    );
    expect(empty.isOk, isTrue);
    expect(empty.value.totals.totalTokens, BigInt.zero);
    expect(empty.value.totals.requests, 0);
  });

  test('an out-of-range window or a malformed ai id is rejected', () async {
    for (final days in const [0, 31, -1]) {
      final result = await report.read(ownerId: 'owner-a', days: days);
      expect(result.isOk, isFalse, reason: 'days=$days must be rejected');
    }
    final badId = await report.read(ownerId: 'owner-a', aiId: 'not a valid id');
    expect(badId.isOk, isFalse);
  });
}
