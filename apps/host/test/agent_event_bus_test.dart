import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:jingyu_core/jingyu_core.dart';
import 'package:jingyu_host/src/agent/agent_broker.dart';
import 'package:jingyu_host/src/agent/agent_event_bus.dart';
import 'package:jingyu_host/src/agent/agent_owner_files.dart';
import 'package:jingyu_host/src/agent/agent_policy_store.dart';
import 'package:jingyu_host/src/agent/agent_usage_report.dart';
import 'package:jingyu_host/src/composition/agent_owner_file_ports.dart';
import 'package:jingyu_host/src/composition/migration_plan.dart';
import 'package:jingyu_host/src/messages/attachments.dart';
import 'package:jingyu_host/src/storage/cipher.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:test/test.dart';

void main() {
  late _Runs runs;
  late _Usage usage;
  late AgentEventBus bus;
  late Router router;
  late Directory directory;
  late SqliteDatabase db;
  late AesGcmColumnCipher cipher;
  late bool revoked;

  Future<Principal?> authenticate(HostRequest request) async {
    if (revoked || request.headers['authorization'] != 'Bearer good') {
      return null;
    }
    return const Principal(accountId: 'owner', deviceId: 'device');
  }

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('agent-event-bus-');
    db = await SqliteDatabase.open(
      '${directory.path}/host.sqlite',
      migrations: defaultMigrationPlan(),
    );
    cipher = AesGcmColumnCipher(List<int>.generate(32, (index) => index));
    final attachments = AttachmentService(
      database: db,
      cipher: cipher,
      mediaDir: '${directory.path}/media',
    );
    final ownerFiles = AgentOwnerFileService(
      database: db,
      cipher: cipher,
      clock: const SystemClock(),
      attachments: agentOwnerFileAttachmentPort(attachments),
    );
    runs = _Runs();
    usage = _Usage();
    revoked = false;
    bus = AgentEventBus(
      runs: runs,
      policies: _Policies(),
      ownerFiles: ownerFiles,
      usage: usage,
      authenticate: authenticate,
    );
    router = Router();
    bus.mount(router);
  });

  tearDown(() async {
    await bus.close();
    await db.close();
    cipher.dispose();
    if (await directory.exists()) await directory.delete(recursive: true);
  });

  test(
    'cursor replay and live delivery survive subscriber disconnect without cancel',
    () async {
      runs.addEvent(_event(1, 'run_started'));
      final received = <int>[];
      final first = Completer<void>();
      final second = Completer<void>();
      final subscription = bus.subscribe(id: 'run-1', ownerId: 'owner').listen((
        event,
      ) {
        received.add(event.seq);
        if (event.seq == 1 && !first.isCompleted) first.complete();
        if (event.seq == 2 && !second.isCompleted) second.complete();
      });
      await first.future;
      runs.addEvent(_event(2, 'text_delta', {'delta': 'two'}));
      await second.future;
      await subscription.cancel();
      expect(runs.cancelCalls, 0);
      runs.addEvent(_event(3, 'run_completed'));
      final replay = await bus
          .subscribe(id: 'run-1', ownerId: 'owner', after: 1)
          .take(2)
          .toList();
      expect(replay.map((event) => event.seq), [2, 3]);
      expect(replay.last.payload, {'finalMessageId': 'message-1'});
      expect(runs.cancelCalls, 0);
    },
  );

  test(
    'run state, approval and cancel routes recheck authentication and validate input',
    () async {
      final pipeline = Pipeline(router: router, authenticate: authenticate);
      Future<HostResponse> call(String method, String path, {Object? body}) =>
          pipeline.handle(
            HostRequest(
              method: method,
              path: path,
              headers: const {'authorization': 'Bearer good'},
              body: body,
            ),
          );
      final state = await call('GET', '/api/v1/agent-runs/run-1');
      expect(state.status, 200);
      expect((state.json! as Map)['runId'], 'run-1');
      final approval = await call(
        'POST',
        '/api/v1/agent-runs/run-1/approvals/approval-1',
        body: {'decision': 'always'},
      );
      expect(approval.status, 200);
      expect(runs.lastApproval, ('approval-1', AgentApprovalResponse.always));
      expect(
        (await call(
          'POST',
          '/api/v1/agent-runs/run-1/approvals/approval-1',
          body: {'decision': 'forever'},
        )).status,
        400,
      );
      expect(
        (await call('POST', '/api/v1/agent-runs/run-1/cancel')).status,
        200,
      );
      expect(runs.cancelCalls, 1);

      revoked = true;
      expect((await call('GET', '/api/v1/agent-runs/run-1')).status, 401);
    },
  );

  test(
    'agent usage route is owner-scoped, bounded and rejects malformed input',
    () async {
      final pipeline = Pipeline(router: router, authenticate: authenticate);
      Future<HostResponse> call(
        String path, {
        Map<String, String> query = const {},
        Object? body,
      }) => pipeline.handle(
        HostRequest(
          method: 'GET',
          path: path,
          query: query,
          headers: const {'authorization': 'Bearer good'},
          body: body,
        ),
      );

      final ok = await call(
        '/api/v1/agent-usage',
        query: const {'days': '7', 'aiId': 'agent-ai'},
      );
      expect(ok.status, 200);
      // The owner comes from the authenticated principal, never the request.
      expect(usage.lastCall, ('owner', 'agent-ai', 7));

      final defaulted = await call('/api/v1/agent-usage');
      expect(defaulted.status, 200);
      expect(usage.lastCall, ('owner', null, defaultAgentUsageDays));

      for (final query in const <Map<String, String>>[
        {'days': '0'},
        {'days': '31'},
        {'days': 'seven'},
        {'aiId': 'not a valid id'},
        {'unknown': '1'},
      ]) {
        expect(
          (await call('/api/v1/agent-usage', query: query)).status,
          400,
          reason: 'query $query must be rejected',
        );
      }
      expect(
        (await call('/api/v1/agent-usage', body: const {'days': 7})).status,
        400,
      );

      revoked = true;
      expect((await call('/api/v1/agent-usage')).status, 401);
    },
  );

  test(
    'run history list route is owner-scoped, bounded and metadata-only',
    () async {
      final pipeline = Pipeline(router: router, authenticate: authenticate);
      Future<HostResponse> call(
        String path, {
        Map<String, String> query = const {},
        Object? body,
      }) => pipeline.handle(
        HostRequest(
          method: 'GET',
          path: path,
          query: query,
          headers: const {'authorization': 'Bearer good'},
          body: body,
        ),
      );
      runs.history = [
        AgentRunView(
          id: 'run-9',
          ownerId: 'owner',
          aiId: 'agent-ai',
          aiAccountId: 'ai-account',
          conversationId: 'direct',
          sourceMessageId: 'source',
          status: AgentRunStatus.completed,
          policyRevision: 1,
          toolsExecuted: 2,
          createdAt: DateTime.utc(2026, 12, 11, 12),
          updatedAt: DateTime.utc(2026, 12, 11, 12),
          completedAt: DateTime.utc(2026, 12, 11, 12),
        ),
      ];
      final ok = await call('/api/v1/agent-runs');
      expect(ok.status, 200);
      expect(runs.lastRecentRuns, ('owner', null, 20));
      final list = (ok.json! as Map)['runs'] as List;
      expect(list, hasLength(1));
      expect((list.single as Map)['runId'], 'run-9');
      // Metadata only: no body, tool arguments or event payload keys.
      expect(
        (list.single as Map).keys,
        isNot(anyOf(contains('text'), contains('body'), contains('delta'))),
      );

      expect(
        (await call('/api/v1/agent-runs', query: {'limit': '5', 'aiId': 'agent-ai'}))
            .status,
        200,
      );
      expect(runs.lastRecentRuns, ('owner', 'agent-ai', 5));

      expect((await call('/api/v1/agent-runs', query: {'limit': '0'})).status, 400);
      expect((await call('/api/v1/agent-runs', query: {'limit': '51'})).status, 400);
      expect((await call('/api/v1/agent-runs', query: {'limit': 'abc'})).status, 400);
      expect((await call('/api/v1/agent-runs', query: {'other': '1'})).status, 400);
      expect((await call('/api/v1/agent-runs', body: {})).status, 400);

      revoked = true;
      expect((await call('/api/v1/agent-runs')).status, 401);
    },
  );

  test(
    'raw HTTP SSE authenticates and emits stable id event data frames',
    () async {
      runs.addEvent(_event(1, 'run_started'));
      runs.addEvent(_event(2, 'text_delta', {'delta': '你好'}));
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final serving = Future<void>(() async {
        await for (final request in server) {
          unawaited(bus.handleSse(request));
        }
      });
      final client = HttpClient();
      try {
        final request = await client.getUrl(
          Uri.parse(
            'http://127.0.0.1:${server.port}/api/v1/agent-runs/run-1/events?after=1',
          ),
        );
        request.headers.set('authorization', 'Bearer good');
        final response = await request.close();
        expect(response.statusCode, 200);
        expect(response.headers.contentType?.mimeType, 'text/event-stream');
        final lines = StreamIterator(
          response.transform(utf8.decoder).transform(const LineSplitter()),
        );
        Future<String> next() async {
          expect(await lines.moveNext(), isTrue);
          return lines.current;
        }

        expect(await next(), 'id: 2');
        expect(await next(), 'event: text_delta');
        final data = await next();
        expect(data, startsWith('data: '));
        expect(jsonDecode(data.substring(6)), {
          'seq': 2,
          'type': 'text_delta',
          'runId': 'run-1',
          'at': '2026-12-11T12:00:00.000Z',
          'delta': '你好',
        });
        await lines.cancel();
        expect(runs.cancelCalls, 0);

        final denied = await client.getUrl(
          Uri.parse(
            'http://127.0.0.1:${server.port}/api/v1/agent-runs/run-1/events',
          ),
        );
        final deniedResponse = await denied.close();
        expect(deniedResponse.statusCode, 401);
        await deniedResponse.drain<void>();
      } finally {
        client.close(force: true);
        await server.close(force: true);
        await serving;
      }
    },
  );

  test(
    'raw HTTP SSE serializes consecutive frames while a flush is pending',
    () async {
      runs.addEvent(_event(1, 'run_started'));
      runs.addEvent(_event(2, 'text_delta', {'delta': 'two'}));
      runs.addEvent(_event(3, 'text_delta', {'delta': 'three'}));
      final uncaught = <Object>[];
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final serving = runZonedGuarded<Future<void>>(
        () => Future<void>(() async {
          await for (final request in server) {
            unawaited(bus.handleSse(request));
          }
        }),
        (error, stackTrace) => uncaught.add(error),
      )!;
      final client = HttpClient();
      try {
        final request = await client.getUrl(
          Uri.parse(
            'http://127.0.0.1:${server.port}/api/v1/agent-runs/run-1/events?after=1',
          ),
        );
        request.headers.set('authorization', 'Bearer good');
        final response = await request.close();
        expect(response.statusCode, 200);
        final lines = StreamIterator(
          response.transform(utf8.decoder).transform(const LineSplitter()),
        );
        Future<String> next() async {
          final moved = await lines.moveNext().timeout(
            const Duration(seconds: 2),
          );
          expect(moved, isTrue);
          return lines.current;
        }

        expect(await next(), 'id: 2');
        expect(await next(), 'event: text_delta');
        expect(
          jsonDecode((await next()).substring(6)),
          containsPair('delta', 'two'),
        );
        await Future<void>.delayed(const Duration(milliseconds: 200));
        expect(uncaught, isEmpty);
        expect(await next(), '');
        expect(await next(), 'id: 3');
        expect(await next(), 'event: text_delta');
        expect(
          jsonDecode((await next()).substring(6)),
          containsPair('delta', 'three'),
        );
        await lines.cancel();
      } finally {
        client.close(force: true);
        await server.close(force: true);
        await serving;
      }
    },
  );

  test('invalid cursor is rejected before opening an SSE stream', () async {
    expect(
      () => bus.subscribe(id: 'run-1', ownerId: 'owner', after: -1),
      throwsArgumentError,
    );
  });
}

AgentEventView _event(
  int seq,
  String type, [
  Map<String, Object?> payload = const {},
]) => AgentEventView(
  seq: seq,
  type: type,
  runId: 'run-1',
  at: DateTime.utc(2026, 12, 11, 12),
  payload: payload.isEmpty && type == 'run_completed'
      ? const {'finalMessageId': 'message-1'}
      : payload,
);

final class _Runs implements AgentRunControl {
  final List<AgentEventView> stored = [];
  final StreamController<String> changes = StreamController<String>.broadcast(
    sync: true,
  );
  int cancelCalls = 0;
  (String, AgentApprovalResponse)? lastApproval;
  AgentRunStatus status = AgentRunStatus.running;
  (String, String?, int)? lastRecentRuns;
  List<AgentRunView> history = [];

  @override
  Stream<String> get notifications => changes.stream;

  void addEvent(AgentEventView event) {
    stored.add(event);
    if (event.type == 'run_completed') status = AgentRunStatus.completed;
    changes.add('run-1');
  }

  @override
  Future<Result<List<AgentEventView>>> events({
    required String id,
    required String ownerId,
    int after = 0,
  }) async {
    if (id != 'run-1' || ownerId != 'owner') {
      return err(FailureCode.notFound, 'Agent run not found');
    }
    return Ok([
      for (final event in stored)
        if (event.seq > after) event,
    ]);
  }

  @override
  Future<Result<AgentRunView>> runState({
    required String id,
    required String ownerId,
  }) async {
    if (id != 'run-1' || ownerId != 'owner') {
      return err(FailureCode.notFound, 'Agent run not found');
    }
    return Ok(
      AgentRunView(
        id: 'run-1',
        ownerId: 'owner',
        aiId: 'agent-ai',
        aiAccountId: 'ai-account',
        conversationId: 'direct',
        sourceMessageId: 'source',
        status: status,
        policyRevision: 1,
        toolsExecuted: 0,
        createdAt: DateTime.utc(2026, 12, 11, 12),
        updatedAt: DateTime.utc(2026, 12, 11, 12),
      ),
    );
  }

  @override
  Future<Result<List<AgentRunView>>> recentRuns({
    required String ownerId,
    String? aiId,
    int limit = 20,
  }) async {
    lastRecentRuns = (ownerId, aiId, limit);
    if (limit < 1 || limit > 50) {
      return err(FailureCode.invalidArgument, 'Invalid agent run limit');
    }
    if (ownerId != 'owner') return const Ok([]);
    return Ok(history);
  }

  @override
  Future<Result<AgentRunView>> cancel({
    required String id,
    required String ownerId,
  }) async {
    cancelCalls++;
    status = AgentRunStatus.cancelled;
    return runState(id: id, ownerId: ownerId);
  }

  @override
  Future<Result<void>> answerApproval({
    required String id,
    required String approvalId,
    required String ownerId,
    required AgentApprovalResponse decision,
  }) async {
    lastApproval = (approvalId, decision);
    return const Ok(null);
  }
}

final class _Policies implements AgentPolicyStore {
  @override
  Future<Result<AgentPolicy>> read({
    required String ownerId,
    required AiId ai,
  }) async => Ok(AgentPolicy.defaults());

  @override
  Future<Result<AgentPolicy>> write({
    required String ownerId,
    required AiId ai,
    required int expectedRevision,
    required AgentPolicy policy,
  }) async => throw UnimplementedError();
}

final class _Usage implements AgentUsageReport {
  (String, String?, int)? lastCall;

  @override
  Future<Result<AgentUsageView>> read({
    required String ownerId,
    String? aiId,
    int days = defaultAgentUsageDays,
  }) async {
    lastCall = (ownerId, aiId, days);
    return Ok(
      AgentUsageView(
        windowDays: days,
        offsetMinutes: 0,
        startDay: '2026-12-10',
        endDay: '2026-12-11',
        aiId: aiId,
        totals: AgentUsageTotals(
          inputTokens: BigInt.from(3),
          outputTokens: BigInt.from(2),
          totalTokens: BigInt.from(5),
          costMicros: 1500,
          requests: 1,
          unknownUsageRequests: 0,
          unsettledCostRows: 0,
        ),
        days: const [],
      ),
    );
  }
}
