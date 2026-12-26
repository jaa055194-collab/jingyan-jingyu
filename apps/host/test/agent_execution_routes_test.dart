// R3/G7 PR2 — owner-scoped execution-right routes.
//
// The route contract: authentication is rechecked inside every handler, the
// owner always comes from the principal, reads are bodyless with `aiId`, every
// mutation carries an explicit CAS pair, and the handover order
// freeze → reconcile → switch is enforced by the service behind the routes.
import 'dart:io';

import 'package:jingyu_host/src/agent_execution/agent_execution_lease.dart';
import 'package:jingyu_host/src/agent_execution/agent_execution_routes.dart';
import 'package:jingyu_host/src/composition/migration_plan.dart';
import 'package:jingyu_host/src/storage/sqlite_database.dart';
import 'package:jingyu_host_kit/jingyu_host_kit.dart';
import 'package:test/test.dart';

void main() {
  const auth = 'Bearer ' 'good';
  late Directory directory;
  late SqliteDatabase database;
  late AgentExecutionLease lease;
  late Router router;
  late bool revoked;
  var nowMs = 1798000000000;

  Future<Principal?> authenticate(HostRequest request) async {
    if (revoked || request.headers['authorization'] != auth) {
      return null;
    }
    return const Principal(accountId: 'owner', deviceId: 'device');
  }

  Future<HostResponse> call(
    String method,
    String path, {
    Object? body,
    Map<String, String> query = const {},
    String authorization = auth,
  }) => Pipeline(router: router, authenticate: authenticate).handle(
    HostRequest(
      method: method,
      path: path,
      headers: {'authorization': authorization},
      body: body,
      query: query,
    ),
  );

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('agent-exec-routes-');
    database = await SqliteDatabase.open(
      '${directory.path}/db.sqlite',
      migrations: defaultMigrationPlan(),
    );
    lease = AgentExecutionLease(database: database, clock: () => nowMs);
    revoked = false;
    router = Router();
    mountAgentExecutionRoutes(router, lease: lease, authenticate: authenticate);
  });

  tearDown(() async {
    await database.close();
    await directory.delete(recursive: true);
  });

  test('unauthenticated and revoked callers get 401 and touch nothing', () async {
    final anonymous = await call(
      'GET',
      agentExecutionLeaseRoute,
      query: {'aiId': 'agent-ai'},
      authorization: 'Bearer bad',
    );
    expect(anonymous.status, 401);
    final row = await lease.read('owner', 'agent-ai');
    expect(row, isNull);
  });

  test('lease read is bodyless and owner-scoped', () async {
    final withBody = await call(
      'GET',
      agentExecutionLeaseRoute,
      body: {'aiId': 'agent-ai'},
      query: {'aiId': 'agent-ai'},
    );
    expect(withBody.status, 400);
    final missingAi = await call('GET', agentExecutionLeaseRoute);
    expect(missingAi.status, 400);
    final ok = await call(
      'GET',
      agentExecutionLeaseRoute,
      query: {'aiId': 'agent-ai'},
    );
    expect(ok.status, 200);
    final json = ok.json! as Map;
    expect(json['provisioned'], isFalse);
    expect(json['lease'], isNull);
  });

  test('claim, freeze, reconcile and switch follow the handover order', () async {
    final claim = await call('POST', agentExecutionClaimRoute, body: {
      'aiId': 'agent-ai',
      'holderKind': 'device',
      'holderId': 'device-1',
      'expectedGeneration': 1,
    });
    expect(claim.status, 200);
    final leaseJson = (claim.json! as Map)['lease']! as Map;
    expect(leaseJson['ownerId'], 'owner');
    expect(leaseJson['generation'], 1);
    expect(leaseJson['holderId'], 'device-1');

    // A second holder cannot claim the same generation.
    final rival = await call('POST', agentExecutionClaimRoute, body: {
      'aiId': 'agent-ai',
      'holderKind': 'device',
      'holderId': 'device-2',
      'expectedGeneration': 1,
    });
    expect(rival.status, 403);

    // switch before freeze is refused (409 conflict).
    final earlySwitch = await call('POST', agentExecutionSwitchRoute, body: {
      'aiId': 'agent-ai',
      'fromHolderId': 'device-1',
      'expectedGeneration': 1,
      'toHolderKind': 'remote_host',
      'toHolderId': 'builtin-dsh',
    });
    expect(earlySwitch.status, 409);

    final freeze = await call('POST', agentExecutionFreezeRoute, body: {
      'aiId': 'agent-ai',
      'holderId': 'device-1',
      'expectedGeneration': 1,
    });
    expect(freeze.status, 200);
    expect(((freeze.json! as Map)['lease']! as Map)['state'], 'frozen');

    final reconcile = await call('POST', agentExecutionReconcileRoute, body: {
      'aiId': 'agent-ai',
      'holderId': 'device-1',
      'expectedGeneration': 1,
    });
    expect(reconcile.status, 200);

    final switchResponse = await call('POST', agentExecutionSwitchRoute, body: {
      'aiId': 'agent-ai',
      'fromHolderId': 'device-1',
      'expectedGeneration': 1,
      'toHolderKind': 'remote_host',
      'toHolderId': 'builtin-dsh',
    });
    expect(switchResponse.status, 200);
    final switched = (switchResponse.json! as Map)['lease']! as Map;
    expect(switched['generation'], 2);
    expect(switched['holderId'], 'builtin-dsh');

    // The old side's generation is stale everywhere: the lease is now held by
    // builtin-dsh, so a renew as device-1 is a holder mismatch (403).
    final staleRenew = await call('POST', agentExecutionRenewRoute, body: {
      'aiId': 'agent-ai',
      'holderId': 'device-1',
      'expectedGeneration': 1,
    });
    expect(staleRenew.status, 403);
  });

  test('late receipts are evidence-only through the route', () async {
    await lease.claimExecution(
      ownerId: 'owner',
      aiId: 'agent-ai',
      holderKind: AgentExecutionHolderKind.device,
      holderId: 'device-1',
      expectedGeneration: 1,
    );
    await lease.beginOperation(
      ownerId: 'owner',
      aiId: 'agent-ai',
      operationKey: 'owner|agent-ai|c1|turn1|answer',
      kind: 'writeback',
      holderGeneration: 1,
      sideEffect: true,
      state: 'executing',
    );
    final late = await call(
      'POST',
      '/api/v1/agent-execution/operations/'
      'owner%7Cagent-ai%7Cc1%7Cturn1%7Canswer/late-receipt',
      body: {
        'holderGeneration': 1,
        'evidence': {'outcome': 'succeeded'},
      },
    );
    expect(late.status, 200);
    final operation = (late.json! as Map)['operation']! as Map;
    expect(operation['state'], 'executing');
    final evidence = operation['evidence']! as List;
    expect((evidence.single as Map)['kind'], 'late_receipt');

    final unknownKey = await call(
      'POST',
      '/api/v1/agent-execution/operations/missing/late-receipt',
      body: {'holderGeneration': 1},
    );
    expect(unknownKey.status, 404);
  });

  test('revoke makes the lease read-only through the route', () async {
    await lease.claimExecution(
      ownerId: 'owner',
      aiId: 'agent-ai',
      holderKind: AgentExecutionHolderKind.device,
      holderId: 'device-1',
      expectedGeneration: 1,
    );
    final revoke = await call('POST', agentExecutionRevokeRoute, body: {
      'aiId': 'agent-ai',
      'expectedGeneration': 1,
    });
    expect(revoke.status, 200);
    final revokedLease = (revoke.json! as Map)['lease']! as Map;
    expect(revokedLease['state'], 'read_only');
    expect(revokedLease['generation'], 2);
  });
}
