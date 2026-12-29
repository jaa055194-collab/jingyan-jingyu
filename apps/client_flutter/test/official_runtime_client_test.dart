import 'package:client_flutter/features/official_agent/official_runtime_client.dart';
import 'package:client_flutter/features/official_agent/official_runtime_models.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:jingyu_core/jingyu_core.dart';

Map<String, Object?> _evidence({
  bool serviceStopped = true,
  bool notificationRemoved = true,
  bool processExited = true,
  bool subtasksDrained = true,
  bool portClosed = true,
  bool launchGrantRevoked = true,
  bool pageReleased = true,
}) => <String, Object?>{
  'serviceStopped': serviceStopped,
  'notificationRemoved': notificationRemoved,
  'processExited': processExited,
  'subtasksDrained': subtasksDrained,
  'portClosed': portClosed,
  'launchGrantRevoked': launchGrantRevoked,
  'pageReleased': pageReleased,
  'complete': serviceStopped &&
      notificationRemoved &&
      processExited &&
      subtasksDrained &&
      portClosed &&
      launchGrantRevoked &&
      pageReleased,
  'pending': const <String>[],
};

Map<String, Object?> _statusMap({
  String phase = 'running',
  bool desiredEnabled = true,
  String? account = 'p1',
  int generation = 1,
  int? activeGeneration = 1,
  String? installedVersion = 'runtime-1',
  String? baseUrl = 'http://127.0.0.1:4517/',
  String? launchToken = 'launch-1',
  bool pageOpen = false,
  String? pageTarget,
  Map<String, Object?>? error,
  Map<String, Object?>? exitEvidence,
  bool stopTimedOut = false,
  double? installProgress,
  int runningTasks = 0,
  int pendingApprovals = 0,
  int queuedTasks = 0,
  int updatedAtMs = 1000,
  Map<String, Object?> extra = const <String, Object?>{},
}) => <String, Object?>{
  'phase': phase,
  'desiredEnabled': desiredEnabled,
  'account': account,
  'generation': generation,
  'activeGeneration': activeGeneration,
  'installedVersion': installedVersion,
  'baseUrl': baseUrl,
  'launchToken': launchToken,
  'pageOpen': pageOpen,
  'pageTarget': pageTarget,
  'error': error,
  'exitEvidence': exitEvidence,
  'stopTimedOut': stopTimedOut,
  'installProgress': installProgress,
  'runningTasks': runningTasks,
  'pendingApprovals': pendingApprovals,
  'queuedTasks': queuedTasks,
  'updatedAtMs': updatedAtMs,
  ...extra,
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel(OfficialRuntimeClient.channelName);
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  setUp(() {
    messenger.setMockMethodCallHandler(channel, null);
  });
  tearDown(() {
    messenger.setMockMethodCallHandler(channel, null);
  });

  Future<void> pushStatus(Map<String, Object?> status) async {
    await messenger.handlePlatformMessage(
      OfficialRuntimeClient.channelName,
      const StandardMethodCodec().encodeMethodCall(
        MethodCall('onStatus', status),
      ),
      (_) {},
    );
  }

  test('setEnabled posts desired, account and close mode and returns receipt', () async {
    final calls = <MethodCall>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      if (call.method == 'setEnabled') {
        final args = (call.arguments as Map).cast<String, Object?>();
        return <String, Object?>{
          'generation': 5,
          'enabled': args['desired'] == true,
        };
      }
      return null;
    });
    final client = OfficialRuntimeClient();
    addTearDown(client.dispose);

    final enabled = await client.setEnabled(true, 'p1');
    expect(enabled.generation, 5);
    expect(enabled.enabled, isTrue);
    final firstArgs = (calls.single.arguments as Map).cast<String, Object?>();
    expect(firstArgs, <String, Object?>{
      'desired': true,
      'account': 'p1',
      'closeMode': 'save_progress',
    });

    final closed = await client.setEnabled(
      false,
      'p1',
      closeMode: OfficialCloseMode.cancelTasks,
    );
    expect(closed.generation, 5);
    expect(closed.enabled, isFalse);
    final secondArgs = (calls.last.arguments as Map).cast<String, Object?>();
    expect(secondArgs, <String, Object?>{
      'desired': false,
      'account': 'p1',
      'closeMode': 'cancel_tasks',
    });
  });

  test('implements OfficialService and separates page routing from engine control', () async {
    final calls = <MethodCall>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return <String, Object?>{'open': call.method == 'openOfficialUi'};
    });
    final client = OfficialRuntimeClient();
    addTearDown(client.dispose);
    expect(client, isA<OfficialService>());

    final opened = await client.openOfficialUi('sess-1');
    expect(opened.open, isTrue);
    expect(calls.last.method, 'openOfficialUi');
    expect(
      (calls.last.arguments as Map).cast<String, Object?>(),
      <String, Object?>{'target': 'sess-1'},
    );

    final openedRoot = await client.openOfficialUi();
    expect(openedRoot.open, isTrue);
    expect(calls.last.arguments, isNull);

    final left = await client.leaveOfficialUi();
    expect(left.open, isFalse);
    expect(calls.map((call) => call.method), <String>[
      'openOfficialUi',
      'openOfficialUi',
      'leaveOfficialUi',
    ]);
    expect(calls.any((call) => call.method == 'setEnabled'), isFalse);
  });

  test('states emits only when the settled receipt changes', () async {
    final client = OfficialRuntimeClient();
    addTearDown(client.dispose);
    final states = <ServiceReceipt>[];
    final statuses = <OfficialRuntimeStatus>[];
    client.states.listen(
      (receipt) =>
          states.add(ServiceReceipt(generation: receipt.generation, enabled: receipt.enabled)),
    );
    client.statuses.listen(statuses.add);

    // Cold enable: generation 1 starts installing, then starting, then running.
    await pushStatus(_statusMap(phase: 'installing', activeGeneration: 1));
    await pushStatus(_statusMap(phase: 'starting', activeGeneration: 1));
    await pushStatus(_statusMap(phase: 'running', activeGeneration: 1));
    // Stopping is still active until exit is verified.
    await pushStatus(
      _statusMap(
        phase: 'stopping',
        activeGeneration: 1,
        exitEvidence: _evidence(serviceStopped: false),
      ),
    );
    await pushStatus(
      _statusMap(
        phase: 'off',
        desiredEnabled: false,
        activeGeneration: null,
        baseUrl: null,
        launchToken: null,
        exitEvidence: _evidence(),
      ),
    );
    await pushStatus(
      _statusMap(
        phase: 'off',
        desiredEnabled: false,
        activeGeneration: null,
        baseUrl: null,
        launchToken: null,
        exitEvidence: _evidence(),
      ),
    );
    await Future<void>.delayed(Duration.zero);

    expect(states.map((r) => '${r.generation}:${r.enabled}').toList(), <String>[
      '1:false',
      '1:true',
      '1:false',
    ]);
    expect(statuses.length, 6);
    expect(statuses[2].phase, OfficialRuntimePhase.running);
    expect(statuses[2].receipt.enabled, isTrue);
    expect(statuses[3].phase, OfficialRuntimePhase.stopping);
    expect(statuses[3].receipt.enabled, isTrue);
    expect(statuses[4].phase, OfficialRuntimePhase.off);
    expect(statuses[4].receipt.enabled, isFalse);
    expect(client.lastStatus?.phase, OfficialRuntimePhase.off);
  });

  test('refresh decodes full status and ignores additive fields', () async {
    messenger.setMockMethodCallHandler(channel, (call) async {
      expect(call.method, 'status');
      return _statusMap(
        phase: 'stopping',
        desiredEnabled: false,
        account: 'p1',
        generation: 2,
        activeGeneration: 2,
        pageOpen: false,
        pageTarget: null,
        error: <String, Object?>{
          'code': 'stop_timeout',
          'message': '仍在停止：运行资源尚未全部释放，可重试',
        },
        exitEvidence: _evidence(
          serviceStopped: false,
          notificationRemoved: false,
          processExited: false,
          subtasksDrained: true,
          portClosed: false,
          launchGrantRevoked: false,
          pageReleased: true,
        ),
        stopTimedOut: true,
        runningTasks: 2,
        pendingApprovals: 1,
        queuedTasks: 3,
        updatedAtMs: 4242,
        extra: <String, Object?>{'futureField': 'ignored', 'nested': {'x': 1}},
      );
    });
    final client = OfficialRuntimeClient();
    addTearDown(client.dispose);
    final seen = <OfficialRuntimeStatus>[];
    client.statuses.listen(seen.add);

    final status = await client.refresh();
    expect(status.phase, OfficialRuntimePhase.stopping);
    expect(status.desiredEnabled, isFalse);
    expect(status.account, 'p1');
    expect(status.generation, 2);
    expect(status.activeGeneration, 2);
    expect(status.stopTimedOut, isTrue);
    expect(status.error?.code, 'stop_timeout');
    expect(status.error?.message, contains('可重试'));
    expect(status.exitEvidence?.complete, isFalse);
    expect(status.exitEvidence?.pending, <String>[
      'service',
      'notification',
      'process',
      'port',
      'launch_grant',
    ]);
    expect(status.runningTasks, 2);
    expect(status.pendingApprovals, 1);
    expect(status.queuedTasks, 3);
    expect(status.updatedAtMs, 4242);
    // Stopping still counts as active until the exit is verified.
    expect(status.receipt.enabled, isTrue);
    await Future<void>.delayed(Duration.zero);
    expect(seen, hasLength(1));
    expect(client.lastStatus?.generation, 2);
  });

  test('refresh rejects malformed or missing fields', () async {
    final client = OfficialRuntimeClient();
    addTearDown(client.dispose);
    final invalid = <Map<String, Object?>>[
      _statusMap()..remove('phase'),
      _statusMap(phase: 'booting'),
      _statusMap()..['generation'] = '1',
      _statusMap()..['pageOpen'] = 'yes',
      _statusMap(exitEvidence: _evidence()..remove('portClosed')),
      _statusMap(error: <String, Object?>{'code': 'x'}),
      _statusMap()..['updatedAtMs'] = 1.5,
    ];
    for (final payload in invalid) {
      messenger.setMockMethodCallHandler(channel, (call) async => payload);
      await expectLater(
        client.refresh(),
        throwsA(isA<FormatException>()),
        reason: 'payload=$payload',
      );
    }
  });

  test('platform and missing-channel errors surface as typed exceptions', () async {
    messenger.setMockMethodCallHandler(channel, (call) async {
      throw PlatformException(code: 'bad_args', message: 'account is required');
    });
    final client = OfficialRuntimeClient();
    addTearDown(client.dispose);
    await expectLater(
      client.setEnabled(true, ''),
      throwsA(
        isA<OfficialRuntimeException>()
            .having((e) => e.code, 'code', 'bad_args')
            .having((e) => e.message, 'message', 'account is required'),
      ),
    );

    messenger.setMockMethodCallHandler(channel, null);
    await expectLater(
      client.refresh(),
      throwsA(
        isA<OfficialRuntimeException>().having(
          (e) => e.code,
          'code',
          'runtime_unavailable',
        ),
      ),
    );
  });

  test('retryStop, revokeAccount and stopPhoneTask route to native', () async {
    final calls = <MethodCall>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      switch (call.method) {
        case 'retryStop':
        case 'revokeAccount':
          return <String, Object?>{'generation': 3, 'enabled': false};
        case 'stopPhoneTask':
          final id = ((call.arguments as Map).cast<String, Object?>())['taskId'];
          return id == 42;
      }
      return null;
    });
    final client = OfficialRuntimeClient();
    addTearDown(client.dispose);

    final retried = await client.retryStop();
    expect(retried.generation, 3);
    expect(retried.enabled, isFalse);

    final revoked = await client.revokeAccount('A');
    expect(revoked.generation, 3);
    expect(revoked.enabled, isFalse);
    expect(
      (calls.last.arguments as Map).cast<String, Object?>(),
      <String, Object?>{'account': 'A'},
    );

    expect(await client.stopPhoneTask(42), isTrue);
    expect(
      (calls.last.arguments as Map).cast<String, Object?>(),
      <String, Object?>{'taskId': 42},
    );
    expect(await client.stopPhoneTask(7), isFalse);
    expect(calls.map((call) => call.method), <String>[
      'retryStop',
      'revokeAccount',
      'stopPhoneTask',
      'stopPhoneTask',
    ]);

    await client.notifyNativeChanged();
    expect(calls.last.method, 'notifyNativeChanged');
  });

  test('standalone home capabilities are additive and fail closed', () async {
    final client = OfficialRuntimeClient();
    addTearDown(client.dispose);

    messenger.setMockMethodCallHandler(channel, (call) async => _statusMap());
    final legacy = await client.refresh();
    expect(legacy.standaloneHomeSupported, isFalse);
    expect(legacy.standaloneHomeDataIsolated, isFalse);

    messenger.setMockMethodCallHandler(channel, (call) async => _statusMap(
          extra: <String, Object?>{
            'capabilities': <String, Object?>{
              'standaloneHome': true,
              'standaloneHomeIsolation': true,
            },
          },
        ));
    final declared = await client.refresh();
    expect(declared.standaloneHomeSupported, isTrue);
    expect(declared.standaloneHomeDataIsolated, isTrue);

    messenger.setMockMethodCallHandler(channel, (call) async => _statusMap(
          extra: <String, Object?>{
            'capabilities': <String, Object?>{'standaloneHome': 'yes'},
          },
        ));
    await expectLater(client.refresh(), throwsA(isA<FormatException>()));
  });

  test('timeout status keeps honest stopping evidence and pending resources', () async {
    final client = OfficialRuntimeClient();
    addTearDown(client.dispose);
    final statuses = <OfficialRuntimeStatus>[];
    client.statuses.listen(statuses.add);

    await pushStatus(
      _statusMap(
        phase: 'stopping',
        desiredEnabled: false,
        generation: 1,
        activeGeneration: 1,
        stopTimedOut: true,
        error: <String, Object?>{
          'code': 'stop_timeout',
          'message': '仍在停止：运行资源尚未全部释放，可重试',
        },
        exitEvidence: _evidence(
          serviceStopped: false,
          notificationRemoved: false,
          processExited: false,
          portClosed: false,
          launchGrantRevoked: false,
        ),
      ),
    );
    await Future<void>.delayed(Duration.zero);

    final timedOut = statuses.single;
    expect(timedOut.phase, OfficialRuntimePhase.stopping);
    expect(timedOut.stopTimedOut, isTrue);
    expect(timedOut.error?.code, 'stop_timeout');
    expect(timedOut.exitEvidence?.complete, isFalse);
    expect(timedOut.exitEvidence?.pending, containsAll(<String>[
      'service',
      'notification',
      'process',
      'port',
      'launch_grant',
    ]));
    expect(timedOut.receipt.enabled, isTrue);
  });
}
