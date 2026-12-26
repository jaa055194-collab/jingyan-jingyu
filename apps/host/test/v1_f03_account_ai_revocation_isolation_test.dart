/// R3/V1 F-03 account/AI switching, revocation and late-arrival acceptance.
///
/// Real file SQLite and production authentication, run/usage/file/attachment,
/// execution-lease/operation, schedule and read-state services/routes are used.
/// No live model/provider or SSE server is started: run/event/usage rows are
/// seeded with the production encryption/schema, while late-receipt safety is
/// asserted by unchanged message and usage/cost rows. Notification coverage is
/// the production MessageReadPublisher payload plus owner-scoped run-event reads.
@Timeout(Duration(minutes: 2))
library;

import 'dart:convert';
import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/message_event_publisher.dart';
import 'package:jingyu_host/src/accounts/accounts_sql_store.dart';
import 'package:jingyu_host/src/accounts/db_authenticator.dart';
import 'package:jingyu_host/src/accounts/password_hasher.dart';
import 'package:jingyu_host/src/agent_execution/agent_execution_lease.dart';
import 'package:jingyu_host/src/agent_execution/agent_execution_routes.dart';
import 'package:jingyu_host/src/agent_execution/agent_execution_module.dart';
import 'package:jingyu_host/src/agent_history/agent_history_module.dart';
import 'package:jingyu_host/src/agent_history/agent_usage_report.dart';
import 'package:jingyu_host/src/composition/migration_plan.dart';
import 'package:jingyu_host/src/messages/attachments.dart';
import 'package:jingyu_host/src/messages/attachments_module.dart';
import 'package:jingyu_host/src/messages/messages_module.dart';
import 'package:jingyu_host/src/messages/sqlite_message_store.dart';
import 'package:jingyu_host/src/composition/agent_owner_file_ports.dart';
import 'package:jingyu_host/src/owner_files/agent_owner_file_routes.dart';
import 'package:jingyu_host/src/owner_files/agent_owner_files.dart';
import 'package:jingyu_host/src/owner_files/owner_files_module.dart';
import 'package:jingyu_host/src/references/content_references.dart';
import 'package:jingyu_host/src/social/combined_membership.dart';
import 'package:jingyu_host/src/social/conversation_service.dart';
import 'package:jingyu_host/src/social/private_conversations.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:jingyu_protocol/jingyu_protocol.dart';
import 'package:test/test.dart';

final class _FastHasher extends PasswordHasher {
  @override
  Future<String> hashAsync(String value) async => 'test:$value';

  @override
  Future<bool> verifyAsync(String value, String encodedHash) async =>
      encodedHash == 'test:$value';
}

final class _RecordingReads implements MessageReadPublisher {
  final published =
      <({String conversationId, String accountId, int accountReadSeq})>[];

  @override
  void publishMessageRead({
    required String conversationId,
    required String accountId,
    required int accountReadSeq,
  }) {
    published.add((
      conversationId: conversationId,
      accountId: accountId,
      accountReadSeq: accountReadSeq,
    ));
  }
}

void main() {
  late Directory directory;
  late SqliteDatabase database;
  late AesGcmColumnCipher cipher;
  late FakeClock clock;
  late AccountsDomain accounts;
  late SqliteMessageStore messages;
  late ConversationService conversations;
  late CombinedMembership membership;
  late ContentReferenceService references;
  late AttachmentService attachments;
  late AgentOwnerFileService ownerFiles;
  late SqliteAgentUsageReport usage;
  late AgentExecutionLease executionLease;
  late Pipeline pipeline;
  late _RecordingReads reads;
  late AccountId accountA;
  late AccountId accountB;
  late String tokenA1;
  late String tokenA2;
  late String tokenB1;
  late DeviceId deviceA1;
  late String groupA;
  late String groupB;
  late String runA1;
  late String runA2;
  late String runB1;
  late String scheduleA1;
  late String scheduleA2;
  late String scheduleB;

  const password = 'ack-boundary-test-password';
  const holderA1 = 'device-a1';
  const holderA2 = 'device-a2';
  const operationA1 = 'f03|owner-a|profile-a1|turn-1|answer';
  const operationA2 = 'f03|owner-a|profile-a2|turn-1|answer';
  const bodyMarker = 'F03-PRIVATE-BODY-MARKER';
  var appendSerial = 0;
  final today = dayKey(DateTime.utc(2026, 12, 26));
  const aiProfileA1 = 'profile-a1';
  const aiProfileA2 = 'profile-a2';
  const aiProfileB = 'profile-b';
  const aiAccountA1 = 'ai-account-a1';
  const aiAccountA2 = 'ai-account-a2';
  const aiAccountB = 'ai-account-b';

  Future<void> seedAi(
    String accountId,
    String ownerId,
    String profileId,
  ) async {
    await database.execute(
      'INSERT INTO account(id,display_name,kind,is_admin,disabled,'
      "password_hash,failed_passwords,locked_until) VALUES(?,?,'ai',0,0,NULL,0,0)",
      [accountId, accountId],
    );
    await database.execute(
      'INSERT INTO ai_operator(ai_id,operator_id) VALUES(?,?)',
      [accountId, ownerId],
    );
    await database.execute(
      'INSERT INTO ai_profile(id,account_id) VALUES(?,?)',
      [profileId, accountId],
    );
  }

  Future<void> append(String conversationId, String sender, String text) async {
    final appended = await messages.append(
      conversationId: conversationId,
      senderId: sender,
      clientMsgId: 'f03-client-${++appendSerial}',
      kind: MessageKind.text,
      body: {'text': text},
    );
    expect(appended.isOk, isTrue, reason: '${appended.failureOrNull}');
  }

  Future<void> insertRun({
    required String id,
    required String owner,
    required String ai,
    required String aiAccount,
    required String conversation,
    required String createdAt,
  }) => database.execute(
    'INSERT INTO agent_runs(id,owner_id,ai_id,ai_account_id,conversation_id,'
    'source_message_id,status,policy_revision,tools_executed,created_at,updated_at)'
    " VALUES(?,?,?,?,?,?,'completed',1,0,?,?)",
    [
      id,
      owner,
      ai,
      aiAccount,
      conversation,
      'source-$id',
      createdAt,
      createdAt,
    ],
  );

  Future<void> insertRunEvent(String runId, String text) => database.execute(
    'INSERT INTO agent_run_events(run_id,seq,type,at,payload) '
    "VALUES(?,1,'text_delta',?,?)",
    [
      runId,
      clock.now().toUtc().toIso8601String(),
      cipher.encrypt(jsonEncode({'delta': text}), aad: 'agent_event:$runId:1'),
    ],
  );

  Future<void> seedUsage({
    required String owner,
    required String ai,
    required String request,
    required String run,
    required String input,
    required String output,
    required String total,
    required int? costMicros,
  }) async {
    await database.execute(
      'INSERT INTO usage_ledger(owner_id,ai_id,request_id,budget_day,'
      'offset_minutes,layer,capability,input_tokens,output_tokens,total_tokens,'
      "source_usage_unknown) VALUES(?,?,?,?,0,'agent','chat',?,?,?,0)",
      [owner, ai, request, today, input, output, total],
    );
    await database.execute(
      'INSERT INTO agent_model_usage(owner_id,ai_id,request_id,run_id,'
      'budget_day,cost_micros,created_at) VALUES(?,?,?,?,?,?,?)',
      [
        owner,
        ai,
        request,
        run,
        today,
        costMicros,
        clock.now().toUtc().toIso8601String(),
      ],
    );
  }

  Future<void> insertSchedule({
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
      clock.now().toUtc().add(const Duration(hours: 1)).toIso8601String(),
      jsonEncode(['list_conversations']),
      jsonEncode({
        'maxSteps': 2,
        'maxToolCalls': 2,
        'maxDurationSeconds': 60,
        'maxTokens': 1024,
        'maxCostMicros': 10000,
      }),
      clock.now().toUtc().toIso8601String(),
      clock.now().toUtc().toIso8601String(),
    ],
  );

  Future<HostResponse> api(
    String token,
    String method,
    String path, {
    Map<String, String> query = const {},
    Object? body,
  }) => pipeline.handle(
    HostRequest(
      method: method,
      path: path,
      query: query,
      headers: {'authorization': 'Bearer $token'},
      body: body,
    ),
  );

  setUp(() async {
    appendSerial = 0;
    directory = await Directory.systemTemp.createTemp('v1-f03-isolation-');
    database = await SqliteDatabase.open(
      '${directory.path}/host.sqlite',
      migrations: defaultMigrationPlan(),
    );
    cipher = AesGcmColumnCipher(List<int>.generate(32, (index) => index));
    clock = FakeClock(DateTime.utc(2026, 12, 26, 2));
    accounts = AccountsDomain(
      store: SqlAccountsStore(database),
      clock: clock,
      hasher: _FastHasher(),
    );
    final adminId = (await accounts.bootstrapAdmin(
      displayName: 'F03 Admin',
      password: password,
    )).value;
    final adminToken = (await accounts.login(
      adminId,
      password,
      deviceName: 'admin-device',
    )).value.accessToken;
    final admin = (await accounts.scope(adminToken)).value;
    accountA = (await admin.accounts.createHuman(
      displayName: 'F03 Account A',
      password: password,
    )).value;
    accountB = (await admin.accounts.createHuman(
      displayName: 'F03 Account B',
      password: password,
    )).value;
    final sessionA1 = (await accounts.login(
      accountA,
      password,
      deviceName: 'A-device-1',
    )).value;
    tokenA1 = sessionA1.accessToken;
    deviceA1 = sessionA1.deviceId;
    tokenA2 = (await accounts.login(
      accountA,
      password,
      deviceName: 'A-device-2',
    )).value.accessToken;
    tokenB1 = (await accounts.login(
      accountB,
      password,
      deviceName: 'B-device-1',
    )).value.accessToken;

    await seedAi(aiAccountA1, accountA.value, aiProfileA1);
    await seedAi(aiAccountA2, accountA.value, aiProfileA2);
    await seedAi(aiAccountB, accountB.value, aiProfileB);

    references = ContentReferenceService(
      database: database,
      cipher: cipher,
      clock: clock,
    );
    attachments = AttachmentService(
      database: database,
      cipher: cipher,
      mediaDir: '${directory.path}/media',
      clock: clock,
    )..references = references;
    messages = SqliteMessageStore(
      database: database,
      cipher: cipher,
      clock: clock,
      references: references,
    );
    final direct = PrivateConversations(db: database, clock: clock);
    conversations = ConversationService(
      database: database,
      clock: clock,
      cipher: cipher,
      headSeq: messages.headSeqInTransaction,
      accountExists: (tx, id) async => (await tx.query(
        'SELECT id FROM account WHERE id=? AND disabled=0',
        [id],
      )).isNotEmpty,
    );
    membership = CombinedMembership(
      db: database,
      group: conversations,
      direct: direct,
      groupHistoryInTransaction: conversations.firstVisibleSeqInTransaction,
      groupPostingHistoryInTransaction:
          conversations.firstVisibleSeqInTransaction,
    );
    references.configure(
      firstVisibleSeqInTransaction: membership.firstVisibleSeqInTransaction,
      canRead: membership.canRead,
    );

    final groupAId = await conversations.createGroup(
      ownerAccountId: accountA.value,
      name: 'F03 A group',
    );
    expect(groupAId.isOk, isTrue);
    groupA = groupAId.value.id;
    final groupBId = await conversations.createGroup(
      ownerAccountId: accountB.value,
      name: 'F03 B group',
    );
    expect(groupBId.isOk, isTrue);
    groupB = groupBId.value.id;
    for (var index = 0; index < 3; index++) {
      await append(groupA, accountA.value, '$bodyMarker A-$index');
    }
    for (var index = 0; index < 2; index++) {
      await append(groupB, accountB.value, '$bodyMarker B-$index');
    }

    reads = _RecordingReads();
    final authenticate = DbAuthenticator(accounts).call;
    final services = HostServices()
      ..provide<MembershipCheck>(membership, owner: 'v1-f03')
      ..provide<HistoryMembershipCheck>(membership, owner: 'v1-f03')
      ..provide<MessageReadPublisher>(reads, owner: 'v1-f03');
    final messagesModule = MessagesModule(
      store: messages,
      attachments: attachments,
      references: references,
      clock: clock,
      authenticate: authenticate,
    );
    await messagesModule.configure(services);
    final attachmentsModule = AttachmentsModule(
      attachments: attachments,
      references: references,
    );
    await attachmentsModule.configure(services);

    ownerFiles = AgentOwnerFileService(
      database: database,
      cipher: cipher,
      clock: clock,
      attachments: agentOwnerFileAttachmentPort(attachments),
      references: references,
    );
    usage = SqliteAgentUsageReport(database: database, clock: clock);
    executionLease = AgentExecutionLease(
      database: database,
      clock: () => clock.now().millisecondsSinceEpoch,
    );
    final router = Router();
    OwnerFilesModule(
      service: ownerFiles,
      authenticate: authenticate,
    ).mount(router);
    AgentHistoryModule(
      database: database,
      cipher: cipher,
      usage: usage,
      authenticate: authenticate,
    ).mount(router);
    AgentExecutionModule(
      lease: executionLease,
      authenticate: authenticate,
    ).mount(router);
    messagesModule.mount(router);
    attachmentsModule.mount(router);
    pipeline = Pipeline(
      router: router,
      authenticate: authenticate,
      onError: (error, stack, request) =>
          Error.throwWithStackTrace(error, stack),
    );

    runA1 = 'run-a1';
    runA2 = 'run-a2';
    runB1 = 'run-b1';
    await insertRun(
      id: runA1,
      owner: accountA.value,
      ai: aiProfileA1,
      aiAccount: aiAccountA1,
      conversation: groupA,
      createdAt: '2026-12-26T01:00:00.000Z',
    );
    await insertRun(
      id: runA2,
      owner: accountA.value,
      ai: aiProfileA2,
      aiAccount: aiAccountA2,
      conversation: groupA,
      createdAt: '2026-12-26T01:01:00.000Z',
    );
    await insertRun(
      id: runB1,
      owner: accountB.value,
      ai: aiProfileB,
      aiAccount: aiAccountB,
      conversation: groupB,
      createdAt: '2026-12-26T01:02:00.000Z',
    );
    await insertRunEvent(runA1, '$bodyMarker run-a1');
    await insertRunEvent(runA2, '$bodyMarker run-a2');
    await insertRunEvent(runB1, '$bodyMarker run-b1');
    await seedUsage(
      owner: accountA.value,
      ai: aiProfileA1,
      request: 'request-a1',
      run: runA1,
      input: '3',
      output: '2',
      total: '5',
      costMicros: 125,
    );
    await seedUsage(
      owner: accountA.value,
      ai: aiProfileA2,
      request: 'request-a2',
      run: runA2,
      input: '4',
      output: '3',
      total: '7',
      costMicros: 250,
    );
    await seedUsage(
      owner: accountB.value,
      ai: aiProfileB,
      request: 'request-b1',
      run: runB1,
      input: '5',
      output: '6',
      total: '11',
      costMicros: 500,
    );
    scheduleA1 = 'schedule-a1';
    scheduleA2 = 'schedule-a2';
    scheduleB = 'schedule-b';
    await insertSchedule(
      id: scheduleA1,
      owner: accountA.value,
      ai: aiProfileA1,
      prompt: '$bodyMarker schedule A1',
    );
    await insertSchedule(
      id: scheduleA2,
      owner: accountA.value,
      ai: aiProfileA2,
      prompt: '$bodyMarker schedule A2',
    );
    await insertSchedule(
      id: scheduleB,
      owner: accountB.value,
      ai: aiProfileB,
      prompt: '$bodyMarker schedule B',
    );
  });

  tearDown(() async {
    await database.close();
    cipher.dispose();
    if (await directory.exists()) await directory.delete(recursive: true);
  });

  test(
    'A/B accounts and AI 1/2 are isolated across runs, events, usage, files, leases, operations and schedules',
    () async {
      final runsA = await api(tokenA1, 'GET', agentRunsRoute);
      expect(runsA.status, 200);
      expect(
        ((runsA.json! as Map)['runs'] as List)
            .cast<Map<String, Object?>>()
            .map((run) => run['runId'])
            .toSet(),
        {runA1, runA2},
      );
      final onlyAi1 = await api(
        tokenA1,
        'GET',
        agentRunsRoute,
        query: {'aiId': aiProfileA1},
      );
      expect(
        ((onlyAi1.json! as Map)['runs'] as List)
            .cast<Map<String, Object?>>()
            .map((run) => run['runId']),
        [runA1],
      );
      final runsB = await api(tokenB1, 'GET', agentRunsRoute);
      expect(
        ((runsB.json! as Map)['runs'] as List).cast<Map<String, Object?>>().map(
          (run) => run['runId'],
        ),
        [runB1],
      );
      expect(
        (await api(tokenB1, 'GET', '/api/v1/agent-runs/$runA1')).status,
        404,
      );
      // The event stream is retired for every owner: 410, never a cross-owner
      // read and never a live subscription.
      expect(
        (await api(tokenB1, 'GET', '/api/v1/agent-runs/$runA1/events')).status,
        410,
      );
      expect(
        (await api(tokenA1, 'GET', '/api/v1/agent-runs/$runA1/events')).status,
        410,
      );
      final ownDetail = await api(
        tokenA1,
        'GET',
        '/api/v1/agent-runs/$runA1',
      );
      expect(ownDetail.status, 200, reason: '${ownDetail.json}');
      expect(jsonEncode(ownDetail.json), isNot(contains(bodyMarker)));

      Future<Map<String, Object?>> usageFor(String token, {String? ai}) async {
        final response = await api(
          token,
          'GET',
          agentUsageRoute,
          query: {'days': '1', 'aiId': ?ai},
        );
        expect(response.status, 200, reason: '${response.json}');
        return response.json! as Map<String, Object?>;
      }

      expect(
        ((await usageFor(tokenA1, ai: aiProfileA1))['totals']!
            as Map)['totalTokens'],
        '5',
      );
      expect(
        ((await usageFor(tokenA1, ai: aiProfileA2))['totals']!
            as Map)['totalTokens'],
        '7',
      );
      expect(
        ((await usageFor(tokenA1))['totals']! as Map)['totalTokens'],
        '12',
      );
      expect(
        ((await usageFor(tokenB1))['totals']! as Map)['totalTokens'],
        '11',
      );
      expect(
        (((await usageFor(tokenB1, ai: aiProfileA1))['totals']!
            as Map)['totalTokens']),
        '0',
      );

      final saved = await ownerFiles.save(
        ownerId: accountA.value,
        runId: runA1,
        idempotencyKey: 'f03-owner-file',
        name: 'f03-private.txt',
        mime: 'text/plain',
        content: utf8.encode(bodyMarker),
      );
      expect(saved.isOk, isTrue, reason: '${saved.failureOrNull}');
      final fileA = saved.value.attachmentId;
      final filesA = await api(tokenA1, 'GET', ownerFilesRoute);
      expect(
        ((filesA.json! as Map)['files'] as List)
            .cast<Map<String, Object?>>()
            .map((file) => file['attachmentId']),
        [fileA],
      );
      final filesB = await api(tokenB1, 'GET', ownerFilesRoute);
      expect((filesB.json! as Map)['files'], isEmpty);
      expect(
        (await api(
          tokenB1,
          'GET',
          '/api/v1/owner-files/$fileA/content',
        )).status,
        404,
      );
      final listA = await api(tokenA1, 'GET', Routes.attachments);
      expect(
        (listA.json! as List).cast<Map<String, Object?>>().map(
          (row) => row['id'],
        ),
        contains(fileA),
      );
      expect(
        (await api(tokenB1, 'GET', Routes.attachments)).json! as List,
        isEmpty,
      );
      expect(
        (await api(tokenB1, 'GET', '/api/v1/attachments/$fileA')).status,
        404,
      );

      final claimA1 = await api(
        tokenA1,
        'POST',
        agentExecutionClaimRoute,
        body: {
          'aiId': aiProfileA1,
          'holderKind': 'device',
          'holderId': holderA1,
          'expectedGeneration': 1,
        },
      );
      expect(claimA1.status, 200, reason: '${claimA1.json}');
      final claimA2 = await api(
        tokenA1,
        'POST',
        agentExecutionClaimRoute,
        body: {
          'aiId': aiProfileA2,
          'holderKind': 'device',
          'holderId': holderA2,
          'expectedGeneration': 1,
        },
      );
      expect(claimA2.status, 200, reason: '${claimA2.json}');
      expect(
        (await executionLease.beginOperation(
          ownerId: accountA.value,
          aiId: aiProfileA1,
          operationKey: operationA1,
          kind: 'writeback',
          holderGeneration: 1,
          sideEffect: true,
          state: 'executing',
        )).ownerId,
        accountA.value,
      );
      await executionLease.beginOperation(
        ownerId: accountA.value,
        aiId: aiProfileA2,
        operationKey: operationA2,
        kind: 'writeback',
        holderGeneration: 1,
        sideEffect: true,
        state: 'executing',
      );

      final leaseA1 = await api(
        tokenA1,
        'GET',
        agentExecutionLeaseRoute,
        query: {'aiId': aiProfileA1},
      );
      expect(((leaseA1.json! as Map)['lease']! as Map)['holderId'], holderA1);
      final leaseA2 = await api(
        tokenA1,
        'GET',
        agentExecutionLeaseRoute,
        query: {'aiId': aiProfileA2},
      );
      expect(((leaseA2.json! as Map)['lease']! as Map)['holderId'], holderA2);
      final bLease = await api(
        tokenB1,
        'GET',
        agentExecutionLeaseRoute,
        query: {'aiId': aiProfileA1},
      );
      expect((bLease.json! as Map)['provisioned'], isFalse);
      final bRenew = await api(
        tokenB1,
        'POST',
        agentExecutionRenewRoute,
        body: {
          'aiId': aiProfileA1,
          'holderId': holderA1,
          'expectedGeneration': 1,
        },
      );
      expect(bRenew.status, isNot(200));
      expect(
        (await executionLease.read(accountA.value, aiProfileA1))!.holderId,
        holderA1,
      );

      Future<Set<String>> operationIds(String token, String profile) async {
        final response = await api(
          token,
          'GET',
          agentExecutionOperationsRoute,
          query: {'aiId': profile},
        );
        expect(response.status, 200, reason: '${response.json}');
        return {
          for (final row
              in ((response.json! as Map)['operations'] as List)
                  .cast<Map<String, Object?>>())
            row['operationKey']! as String,
        };
      }

      expect(await operationIds(tokenA1, aiProfileA1), {operationA1});
      expect(await operationIds(tokenA1, aiProfileA2), {operationA2});
      expect(await operationIds(tokenB1, aiProfileA1), isEmpty);

      Future<Set<String>> scheduleIds(String token, {String? ai}) async {
        final response = await api(
          token,
          'GET',
          agentSchedulesRoute,
          query: {'aiId': ?ai},
        );
        expect(response.status, 200, reason: '${response.json}');
        return {
          for (final row
              in ((response.json! as Map)['schedules'] as List)
                  .cast<Map<String, Object?>>())
            row['scheduleId']! as String,
        };
      }

      expect(await scheduleIds(tokenA1, ai: aiProfileA1), {scheduleA1});
      expect(await scheduleIds(tokenA1, ai: aiProfileA2), {scheduleA2});
      expect(await scheduleIds(tokenB1), {scheduleB});
      final foreignMutate = await api(
        tokenB1,
        'POST',
        '/api/v1/agent-schedules/$scheduleA1/enabled',
        body: {'enabled': true},
      );
      expect(foreignMutate.status, 410);
      expect(foreignMutate.json, {'error': 'host_agent_retired'});
      final storedSchedule = await database.query(
        'SELECT enabled FROM agent_schedules WHERE id=?',
        [scheduleA1],
      );
      expect(storedSchedule.single['enabled'], 0);
    },
  );

  test(
    'revoked generation and identity cannot write; a late receipt is evidence-only with no new message or fee',
    () async {
      Future<int> messageCount() async =>
          ((await database.query(
                'SELECT COUNT(*) AS n FROM messages WHERE conversation_id=?',
                [groupA],
              )).single['n']!
              as int);
      Future<int> costRowCount() async =>
          ((await database.query(
                'SELECT COUNT(*) AS n FROM agent_model_usage',
              )).single['n']!
              as int);
      final beforeMessages = await messageCount();
      final beforeCosts = await costRowCount();

      final claim = await api(
        tokenA1,
        'POST',
        agentExecutionClaimRoute,
        body: {
          'aiId': aiProfileA1,
          'holderKind': 'device',
          'holderId': holderA1,
          'expectedGeneration': 1,
        },
      );
      expect(claim.status, 200);
      await executionLease.beginOperation(
        ownerId: accountA.value,
        aiId: aiProfileA1,
        operationKey: operationA1,
        kind: 'external_action',
        holderGeneration: 1,
        sideEffect: true,
        state: 'executing',
      );
      final revoked = await api(
        tokenA1,
        'POST',
        agentExecutionRevokeRoute,
        body: {'aiId': aiProfileA1, 'expectedGeneration': 1},
      );
      expect(revoked.status, 200, reason: '${revoked.json}');
      final revokedLease = (revoked.json! as Map)['lease']! as Map;
      expect(revokedLease['state'], 'read_only');
      expect(revokedLease['generation'], 2);

      final oldRenew = await api(
        tokenA1,
        'POST',
        agentExecutionRenewRoute,
        body: {
          'aiId': aiProfileA1,
          'holderId': holderA1,
          'expectedGeneration': 1,
        },
      );
      expect(oldRenew.status, isNot(200));
      final oldClaim = await api(
        tokenA1,
        'POST',
        agentExecutionClaimRoute,
        body: {
          'aiId': aiProfileA1,
          'holderKind': 'device',
          'holderId': holderA1,
          'expectedGeneration': 2,
        },
      );
      expect(oldClaim.status, 409);

      final latePath = agentExecutionLateReceiptRoute.replaceFirst(
        '{operationKey}',
        Uri.encodeComponent(operationA1),
      );
      final late = await api(
        tokenA1,
        'POST',
        latePath,
        body: {
          'holderGeneration': 1,
          'evidence': {
            'outcome': 'succeeded',
            'forgedMessageId': 'must-not-become-a-message',
          },
        },
      );
      expect(late.status, 200, reason: '${late.json}');
      final operation = (late.json! as Map)['operation']! as Map;
      expect(operation['state'], 'executing');
      expect((operation['evidence']! as List).last['kind'], 'late_receipt');
      expect(await messageCount(), beforeMessages);
      expect(await costRowCount(), beforeCosts);
      final stillRevoked = await executionLease.read(
        accountA.value,
        aiProfileA1,
      );
      expect(stillRevoked!.state, AgentExecutionLeaseState.readOnly);
      expect(stillRevoked.generation, 2);
      final report = await usage.read(
        ownerId: accountA.value,
        aiId: aiProfileA1,
        days: 1,
      );
      expect(report.isOk, isTrue);
      expect(report.value.totals.requests, 1);
      expect(report.value.totals.costMicros, 125);
      expect(report.value.totals.totalTokens, BigInt.from(5));

      // Revoke A's first login device while its second device remains usable.
      final scope = (await accounts.scope(tokenA2)).value;
      final deviceResult = await scope.devices.revoke(
        accountA,
        DeviceId.parse(deviceA1.value),
      );
      expect(
        deviceResult.isOk,
        isTrue,
        reason: '${deviceResult.failureOrNull}',
      );
      expect((await api(tokenA1, 'GET', agentRunsRoute)).status, 401);
      expect(
        (await api(
          tokenA1,
          'GET',
          agentExecutionLeaseRoute,
          query: {'aiId': aiProfileA1},
        )).status,
        401,
      );
      final replay = await api(
        tokenA1,
        'POST',
        latePath,
        body: {
          'holderGeneration': 1,
          'evidence': {'outcome': 'succeeded', 'replay': true},
        },
      );
      expect(replay.status, 401);
      final afterReplay = await executionLease.operation(operationA1);
      expect(afterReplay!.evidence, hasLength(1));
      expect(
        (await api(
          tokenA2,
          'GET',
          agentExecutionLeaseRoute,
          query: {'aiId': aiProfileA1},
        )).status,
        200,
      );
      expect(await messageCount(), beforeMessages);
      expect(await costRowCount(), beforeCosts);
    },
  );

  test(
    'late and cross-account read-state events cannot leak a body or advance another account',
    () async {
      Future<HostResponse> ack(String token, String conversation, int seq) =>
          api(
            token,
            'POST',
            Routes.messageAck.replaceFirst('{conversationId}', conversation),
            body: {'seq': seq},
          );
      Future<HostResponse> sync(String token, String conversation) => api(
        token,
        'GET',
        Routes.sync.replaceFirst('{conversationId}', conversation),
        query: {'afterSeq': '0', 'readState': '1'},
      );

      expect((await ack(tokenA1, groupA, 2)).status, 200);
      expect(reads.published, [
        (conversationId: groupA, accountId: accountA.value, accountReadSeq: 2),
      ]);
      expect(
        jsonEncode(reads.published.map((event) => event.toString()).toList()),
        isNot(contains(bodyMarker)),
      );

      // B cannot ACK or sync A's conversation; A's merged position is intact.
      expect((await ack(tokenB1, groupA, 3)).status, 404);
      expect((await sync(tokenB1, groupA)).status, 404);
      expect(
        await messages.accountReadSeq(
          conversationId: groupA,
          accountId: accountA.value,
        ),
        2,
      );
      expect(
        await messages.accountReadSeq(
          conversationId: groupA,
          accountId: accountB.value,
        ),
        0,
      );
      expect(reads.published, hasLength(1));

      // B's own state is independent and does not advance when A replays a low
      // ACK or tries to ACK B's conversation.
      expect((await ack(tokenB1, groupB, 2)).status, 200);
      expect((await ack(tokenA1, groupB, 2)).status, 404);
      expect((await ack(tokenA1, groupA, 1)).json, {'acknowledgedSeq': 2});
      expect(reads.published, hasLength(2));
      expect(
        await messages.accountReadSeq(
          conversationId: groupB,
          accountId: accountB.value,
        ),
        2,
      );
      expect(
        await messages.accountReadSeq(
          conversationId: groupB,
          accountId: accountA.value,
        ),
        0,
      );

      final ownSync = await sync(tokenA2, groupA);
      expect(ownSync.status, 200);
      expect((ownSync.json! as Map)['accountReadSeq'], 2);

      // A late ACK from a revoked device is rejected and cannot advance state.
      final scope = (await accounts.scope(tokenA2)).value;
      expect(
        (await scope.devices.revoke(
          accountA,
          DeviceId.parse(deviceA1.value),
        )).isOk,
        isTrue,
      );
      expect((await ack(tokenA1, groupA, 3)).status, 401);
      expect((await ack(tokenB1, groupA, 3)).status, 404);
      expect(
        await messages.accountReadSeq(
          conversationId: groupA,
          accountId: accountA.value,
        ),
        2,
      );
      final afterRevoke = (await sync(tokenA2, groupA)).json! as Map;
      expect(afterRevoke['accountReadSeq'], 2);
      expect(
        jsonEncode(reads.published.map((event) => event.toString()).toList()),
        isNot(contains(bodyMarker)),
      );
    },
  );
}
