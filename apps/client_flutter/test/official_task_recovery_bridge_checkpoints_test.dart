// R3/G7 PR1: method-channel checkpoint port (`exportCheckpoints` /
// `importCheckpoints` / `purgeCheckpoints`) on the existing G5 recovery bridge.
//
// A fake method-call handler stands in for the Android channel; the Dart bridge
// must serialize/parse exactly the wire shapes the Kotlin channel implements.

import 'package:client_flutter/features/official_agent/official_runtime_models.dart';
import 'package:client_flutter/features/official_agent/official_task_recovery.dart';
import 'package:client_flutter/features/official_agent/official_task_recovery_bridge.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel(MethodChannelOfficialTaskRecoveryBridge.channelName);
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late List<MethodCall> calls;
  late Object? Function(MethodCall call) handler;

  setUp(() {
    calls = <MethodCall>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return handler(call);
    });
  });

  tearDown(() {
    messenger.setMockMethodCallHandler(channel, null);
  });

  test('exportCheckpoints parses native rows into checkpoints without lease fields', () async {
    handler = (call) => <Object?>[
      <String, Object?>{
        'slotId': 'slot-1',
        'accountId': 'local_dev1',
        'sessionId': 'sess-1',
        'dueAtMs': 100,
        'validUntilMs': 9000,
        'enabled': true,
        'revision': 2,
        'state': 'pending',
        'pendingReason': 'execution_unknown',
        'attemptCount': 1,
        'requiresResumeConfirmation': true,
      },
    ];
    final bridge = MethodChannelOfficialTaskRecoveryBridge();
    final checkpoints = await bridge.exportTaskCheckpoints(
      ownerAccountId: 'local_dev1',
    );
    expect(calls.single.method, 'exportCheckpoints');
    expect(calls.single.arguments, <String, Object?>{'ownerAccountId': 'local_dev1'});
    expect(checkpoints, hasLength(1));
    final checkpoint = checkpoints.single;
    expect(checkpoint.slotId, 'slot-1');
    expect(checkpoint.accountId, 'local_dev1');
    expect(checkpoint.sessionId, 'sess-1');
    expect(checkpoint.revision, 2);
    expect(checkpoint.state, OfficialTaskCheckpointStates.pending);
    expect(
      checkpoint.pendingReason,
      OfficialTaskCheckpointPendingReasons.executionUnknown,
    );
    expect(checkpoint.requiresResumeConfirmation, isTrue);
    expect(checkpoint.attemptCount, 1);
    // No execution lease / resume confirmation ever crosses the port.
    final keys = checkpoint.toJson().keys.toSet();
    expect(
      keys.intersection(<String>{
        'claimedRevision',
        'claimedRuntimeGeneration',
        'leaseUntilMs',
        'resumeConfirmed',
      }),
      isEmpty,
    );
  });

  test('exportCheckpoints accepts an empty/non-list native reply as no checkpoints', () async {
    handler = (call) => null;
    final bridge = MethodChannelOfficialTaskRecoveryBridge();
    expect(
      await bridge.exportTaskCheckpoints(ownerAccountId: 'local_dev1'),
      isEmpty,
    );
  });

  test('exportCheckpoints rejects a malformed checkpoint row (fail closed)', () async {
    handler = (call) => <Object?>[
      <String, Object?>{
        'slotId': 'slot-1',
        'accountId': 'local_dev1',
        'dueAtMs': 100,
        'validUntilMs': 9000,
        'revision': 1,
        'state': 'executing',
        'attemptCount': 0,
        'requiresResumeConfirmation': true,
      },
    ];
    final bridge = MethodChannelOfficialTaskRecoveryBridge();
    await expectLater(
      bridge.exportTaskCheckpoints(ownerAccountId: 'local_dev1'),
      throwsA(isA<FormatException>()),
    );
  });

  test('importCheckpoints sends the checkpoint JSON and returns the imported count', () async {
    handler = (call) => <String, Object?>{'imported': 1, 'existing': 0, 'invalid': 0};
    final bridge = MethodChannelOfficialTaskRecoveryBridge();
    const checkpoint = OfficialTaskCheckpoint(
      slotId: 'slot-1',
      accountId: 'local_new',
      aiProfileId: 'profile-1',
      sessionId: 'sess-1',
      dueAtMs: 100,
      validUntilMs: 9000,
      revision: 2,
      state: OfficialTaskCheckpointStates.pending,
      pendingReason: OfficialTaskCheckpointPendingReasons.executionUnknown,
      requiresResumeConfirmation: true,
      attemptCount: 1,
      generation: 7,
      updatedAtMs: 50,
    );
    final imported = await bridge.importTaskCheckpoints(
      ownerAccountId: 'local_new',
      batchId: 'g7mig-abc',
      checkpoints: <OfficialTaskCheckpoint>[checkpoint],
    );
    expect(imported, 1);
    expect(calls.single.method, 'importCheckpoints');
    final args = (calls.single.arguments as Map).cast<String, Object?>();
    expect(args['ownerAccountId'], 'local_new');
    expect(args['batchId'], 'g7mig-abc');
    final raw = (args['checkpoints']! as List).single as Map;
    expect(raw['slotId'], 'slot-1');
    expect(raw['accountId'], 'local_new');
    expect(raw['state'], 'pending');
    expect(raw['pendingReason'], 'execution_unknown');
    expect(raw['requiresResumeConfirmation'], true);
    expect(raw['revision'], 2);
    expect(raw['sessionId'], 'sess-1');
    expect(raw['aiProfileId'], 'profile-1');
    expect(raw['generation'], 7);
  });

  test('importCheckpoints accepts a bare int / missing count and falls back to the sent length', () async {
    handler = (call) => 2;
    final bridge = MethodChannelOfficialTaskRecoveryBridge();
    const first = OfficialTaskCheckpoint(
      slotId: 'a',
      accountId: 'o',
      dueAtMs: 0,
      validUntilMs: 1,
      state: OfficialTaskCheckpointStates.pending,
      requiresResumeConfirmation: true,
    );
    const second = OfficialTaskCheckpoint(
      slotId: 'b',
      accountId: 'o',
      dueAtMs: 0,
      validUntilMs: 1,
      state: OfficialTaskCheckpointStates.pending,
      requiresResumeConfirmation: true,
    );
    expect(
      await bridge.importTaskCheckpoints(
        ownerAccountId: 'o',
        batchId: 'b',
        checkpoints: <OfficialTaskCheckpoint>[first, second],
      ),
      2,
    );
    handler = (call) => null;
    expect(
      await bridge.importTaskCheckpoints(
        ownerAccountId: 'o',
        batchId: 'b',
        checkpoints: <OfficialTaskCheckpoint>[first, second],
      ),
      2,
    );
  });

  test('purgeCheckpoints sends the owner and optional AI profile', () async {
    handler = (call) => null;
    final bridge = MethodChannelOfficialTaskRecoveryBridge();
    await bridge.purgeTaskCheckpoints(ownerAccountId: 'owner-1');
    expect(calls.last.method, 'purgeCheckpoints');
    expect(calls.last.arguments, <String, Object?>{
      'ownerAccountId': 'owner-1',
      'aiProfileId': '',
    });
    await bridge.purgeTaskCheckpoints(
      ownerAccountId: 'owner-1',
      aiProfileId: 'profile-1',
    );
    expect(calls.last.arguments, <String, Object?>{
      'ownerAccountId': 'owner-1',
      'aiProfileId': 'profile-1',
    });
  });

  test('a missing native channel surfaces runtime_unavailable for the checkpoint methods', () async {
    messenger.setMockMethodCallHandler(channel, null);
    final bridge = MethodChannelOfficialTaskRecoveryBridge();
    await expectLater(
      bridge.exportTaskCheckpoints(ownerAccountId: 'owner-1'),
      throwsA(
        isA<OfficialRuntimeException>().having(
          (error) => error.code,
          'code',
          'runtime_unavailable',
        ),
      ),
    );
    await expectLater(
      bridge.importTaskCheckpoints(
        ownerAccountId: 'owner-1',
        batchId: 'b',
        checkpoints: const <OfficialTaskCheckpoint>[],
      ),
      throwsA(isA<OfficialRuntimeException>()),
    );
    await expectLater(
      bridge.purgeTaskCheckpoints(ownerAccountId: 'owner-1'),
      throwsA(isA<OfficialRuntimeException>()),
    );
  });
}
